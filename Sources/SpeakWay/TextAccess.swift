import AppKit
import ApplicationServices
import SpeakWayCore

@MainActor final class TextAccess {
    enum InsertionOutcome: Equatable { case inserted, pasteRequested, terminalSent, notInserted(NotInserted) }
    /// Why a dictation stayed out of the text field, so the status line can say what to do about it.
    enum NotInserted {
        case accessibilityOff, noWritableField, fieldChanged, pasteWaiting, clipboardChanged
        var explanation: String {
            switch self {
            case .accessibilityOff: return "Not inserted. SpeakWay needs Accessibility access: choose Enable permissions in Settings."
            case .noWritableField: return "Not inserted. SpeakWay found no text field it could write into in this app."
            case .fieldChanged: return "Not inserted. The text field or its text changed after you started."
            case .pasteWaiting: return "Not inserted. An earlier dictation is still being pasted. Choose Copy to use this one."
            case .clipboardChanged: return "Not inserted, because something else was copied at that moment. Choose Copy to use this text."
            }
        }
    }

    struct Target {
        let app: NSRunningApplication
        let element: AXUIElement
        let value: String?
        let range: CFRange?
        let selection: String
        let isCmuxTerminal: Bool
        let inputRevision: UInt64
        /// Nil when the field does not show both its text and its cursor.
        var snapshot: TextInputSnapshot? {
            guard let value, let range else { return nil }
            return TextInputSnapshot(text: value, selection: NSRange(location: range.location, length: range.length))
        }
    }

    private(set) var lastExternalApp: NSRunningApplication?
    private var observer: NSObjectProtocol?
    private var inputMonitor: Any?
    /// The clipboard that pastes and automatic copies share.
    var pasteboard = NSPasteboard.general
    /// What the user had on the clipboard while a dictation waits there for its paste.
    private var borrowed: (items: [NSPasteboardItem], change: Int)?
    /// Ends as soon as anyone copies something, so a Copy that the user clicks always wins.
    var pasteIsWaiting: Bool { borrowed?.change == pasteboard.changeCount }
    private var inputRevision: UInt64 = 0

    init() {
        if let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            lastExternalApp = app
        }
        observer = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.lastExternalApp?.processIdentifier != app.processIdentifier { self.inputRevision &+= 1 }
                self.lastExternalApp = app
            }
        }
    }

    static var trusted: Bool { AXIsProcessTrusted() }
    static func requestPermission() {
        AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
    }

    private func attribute(_ name: String, of element: AXUIElement) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success else { return nil }
        return result
    }

    private func focused(in app: NSRunningApplication) -> AXUIElement? {
        let application = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(application, 0.1)
        guard let value = attribute(kAXFocusedUIElementAttribute, of: application), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        let element = value as! AXUIElement
        // cmux 0.64 can report AXWindow even when its terminal owns the caret.
        // Resolve only a unique terminal in that window, on capture AND delivery.
        // Never apply this fallback to another app or a focused non-window control.
        guard app.bundleIdentifier == "com.cmuxterm.app",
              attribute(kAXRoleAttribute, of: element) as? String == kAXWindowRole else { return element }
        let deadline = Date().addingTimeInterval(0.2)
        return TerminalFocus.resolve(in: element, kind: { node in
            guard Date() < deadline else { return .otherInput }
            AXUIElementSetMessagingTimeout(node, 0.02)
            switch self.attribute(kAXRoleAttribute, of: node) as? String {
            case kAXTextAreaRole:
                return self.attribute(kAXHelpAttribute, of: node) as? String == "Terminal content area" ? .terminal : .otherInput
            case kAXWindowRole, kAXGroupRole, kAXScrollAreaRole, kAXSplitGroupRole: return .container
            case kAXTextFieldRole, kAXComboBoxRole, kAXSheetRole, "AXWebArea": return .otherInput
            // Unknown nodes cannot establish that there is no other input.
            case nil: return .otherInput
            default: return .ignored
            }
        }, children: {
            guard Date() < deadline else { return nil }
            return self.attribute(kAXChildrenAttribute, of: $0) as? [AXUIElement]
        })
    }

    private func range(of element: AXUIElement) -> CFRange? {
        guard let value = attribute(kAXSelectedTextRangeAttribute, of: element), CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        let ax = value as! AXValue
        guard AXValueGetType(ax) == .cfRange else { return nil }
        var range = CFRange(); guard AXValueGetValue(ax, .cfRange, &range) else { return nil }
        return range
    }

    private func secure(_ element: AXUIElement) -> Bool {
        let subrole = attribute(kAXSubroleAttribute, of: element) as? String
        return subrole == kAXSecureTextFieldSubrole
    }

    /// The target's field while it still has the keyboard.
    private func focusedField(of target: Target) -> AXUIElement? {
        guard !target.app.isTerminated,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == target.app.processIdentifier,
              let current = focused(in: target.app), CFEqual(current, target.element), !secure(current) else { return nil }
        return current
    }

    private func snapshot(of element: AXUIElement) -> TextInputSnapshot? {
        guard let text = attribute(kAXValueAttribute, of: element) as? String, let range = range(of: element) else { return nil }
        return TextInputSnapshot(text: text, selection: NSRange(location: range.location, length: range.length))
    }

    func capture() -> Target? {
        guard Self.trusted else { return nil }
        if inputMonitor == nil {
            inputMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]) { [weak self] _ in
                MainActor.assumeIsolated { self?.inputRevision &+= 1 }
            }
        }
        let front = NSWorkspace.shared.frontmostApplication
        let app = front?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? lastExternalApp : front
        guard let app, !app.isTerminated, let element = focused(in: app), !secure(element) else { return nil }
        AXUIElementSetMessagingTimeout(element, 0.1)
        return Target(app: app, element: element, value: attribute(kAXValueAttribute, of: element) as? String,
                      range: range(of: element), selection: attribute(kAXSelectedTextAttribute, of: element) as? String ?? "",
                      isCmuxTerminal: isCmuxTerminal(element, app: app), inputRevision: inputRevision)
    }

    private func isCmuxTerminal(_ element: AXUIElement, app: NSRunningApplication) -> Bool {
        app.bundleIdentifier == "com.cmuxterm.app"
            && attribute(kAXRoleAttribute, of: element) as? String == kAXTextAreaRole
            && attribute(kAXHelpAttribute, of: element) as? String == "Terminal content area"
    }

    func insert(_ document: RichTextDocument, into target: Target) -> InsertionOutcome {
        // The other app can take a while to answer. Something the user copies meanwhile must not be replaced.
        let clipboard = pasteboard.changeCount
        func refused(_ reason: NotInserted) -> InsertionOutcome {
            .notInserted(pasteboard.changeCount == clipboard ? reason : .clipboardChanged)
        }
        // Never write to a newly focused field or overwrite text edited while AI was working.
        guard Self.trusted else { return .notInserted(.accessibilityOff) }
        guard let current = focusedField(of: target) else { return refused(.fieldChanged) }
        if target.isCmuxTerminal {
            // cmux 0.64 exposes AXValue as append-at-cursor, not a replaceable
            // document. Never use this exception for another editor or control.
            guard inputMonitor != nil, inputRevision == target.inputRevision,
                  isCmuxTerminal(current, app: target.app), target.selection.isEmpty,
                  (attribute(kAXSelectedTextAttribute, of: current) as? String ?? "").isEmpty else { return refused(.fieldChanged) }
            var writable = DarwinBoolean(false)
            guard let text = TerminalDictation.insertionText(document.plainText),
                  AXUIElementIsAttributeSettable(current, kAXValueAttribute as CFString, &writable) == .success,
                  writable.boolValue else { return refused(.noWritableField) }
            return AXUIElementSetAttributeValue(current, kAXValueAttribute as CFString, text as CFString) == .success ? .terminalSent : refused(.noWritableField)
        }
        // A field that never showed its text and cursor cannot be checked for changes.
        guard let before = target.snapshot else { return refused(.noWritableField) }
        guard snapshot(of: current) == before else { return refused(.fieldChanged) }
        var settable = DarwinBoolean(false)
        if !document.hasFormatting, AXUIElementIsAttributeSettable(current, kAXSelectedTextAttribute as CFString, &settable) == .success, settable.boolValue {
            return AXUIElementSetAttributeValue(current, kAXSelectedTextAttribute as CFString, document.plainText as CFString) == .success ? .inserted : refused(.noWritableField)
        }
        // Some editors expose selection but only accept standard Paste. Never simulate Return.
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: 9, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: 9, keyDown: false) else { return refused(.noWritableField) }
        down.flags = .maskCommand; up.flags = .maskCommand
        let reason = borrowClipboard(for: document, since: clipboard) {
            // The key press goes to whatever has the keyboard, and reading the field took time.
            focusedField(of: target).flatMap(snapshot(of:)) == before && focusedField(of: target) != nil
        }
        if let reason { return .notInserted(reason) }
        down.post(tap: .cghidEventTap); up.post(tap: .cghidEventTap)
        Task { [self] in
            await restoreClipboard { [self] in
                (attribute(kAXValueAttribute, of: current) as? String).map { Self.shows(document.plainText, replacing: before, in: $0) } ?? false
            }
        }
        return .pasteRequested
    }

    /// Puts `document` on the clipboard for one paste and keeps what the user had there, or says why it did not.
    /// The app that was copied from and the app to paste into can both take seconds to answer. A copy made
    /// meanwhile is the user's clipboard now, so the look at the change count comes last, right before the write.
    /// The paste goes to whatever has the keyboard, so the look at the field is repeated after the write.
    /// After any copy since the change count `first`, a refusal is `clipboardChanged`, so that nothing copies the
    /// result over it.
    func borrowClipboard(for document: RichTextDocument, since first: Int, ifStill targetUnchanged: () -> Bool) -> NotInserted? {
        guard !pasteIsWaiting else { return .pasteWaiting }
        let item = Self.item(for: document)
        // This text only passes through. Keep it off the user's other devices and out of clipboard histories.
        item.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
        for _ in 1...2 {
            let change = pasteboard.changeCount
            let previous: [NSPasteboardItem] = pasteboard.pasteboardItems?.map { item in
                let copy = NSPasteboardItem()
                for type in item.types { if let data = item.data(forType: type) { copy.setData(data, forType: type) } }
                return copy
            } ?? []
            guard targetUnchanged() else { return pasteboard.changeCount == first ? .fieldChanged : .clipboardChanged }
            guard pasteboard.changeCount == change else { continue }
            borrowed = (previous, pasteboard.prepareForNewContents(with: .currentHostOnly))
            pasteboard.writeObjects([item])
            let ready = targetUnchanged()
            guard pasteIsWaiting else { borrowed = nil; return .clipboardChanged }
            guard ready else { restoreClipboard(); return change == first ? .fieldChanged : .clipboardChanged }
            return nil
        }
        return .clipboardChanged
    }

    /// Puts the user's clipboard back at once. Something the user copied since the paste stays.
    func restoreClipboard() {
        defer { borrowed = nil }
        guard pasteIsWaiting, let borrowed else { return }
        pasteboard.clearContents(); pasteboard.writeObjects(borrowed.items)
    }

    /// Puts the user's clipboard back after the field shows the paste. A busy app can take seconds to read
    /// it, and would otherwise paste the old clipboard.
    func restoreClipboard(interval: Duration = .milliseconds(250), limit: Duration = .seconds(5),
                          whenPasted pasted: @MainActor () -> Bool) async {
        guard let change = borrowed?.change else { return }
        let deadline = ContinuousClock.now + limit
        repeat { try? await Task.sleep(for: interval) }
        while pasteboard.changeCount == change && ContinuousClock.now < deadline && !pasted()
        // After a copy by the user, a later dictation can be waiting for its own paste by now.
        if borrowed?.change == change { restoreClipboard() }
    }

    /// True when the field holds the pasted text where the selection was and nothing else changed. Another edit,
    /// such as an autocorrection, does not show that the app has read the clipboard. Spacing is ignored, because
    /// editors add their own around formatted text.
    static func shows(_ text: String, replacing before: TextInputSnapshot, in now: String) -> Bool {
        let old = before.text as NSString, new = now as NSString, selection = before.selection
        guard selection.location >= 0, selection.length >= 0, selection.location <= old.length - selection.length else { return false }
        let head = old.substring(to: selection.location), tail = old.substring(from: NSMaxRange(selection))
        let length = new.length - (old.length - selection.length)
        guard length > 0, new.substring(to: selection.location) == head,
              new.substring(from: selection.location + length) == tail else { return false }
        func words(_ text: String) -> [Substring] { text.split(whereSeparator: \.isWhitespace) }
        let pasted = words(new.substring(with: NSRange(location: selection.location, length: length)))
        return pasted == words(text) && pasted != words(old.substring(with: selection))
    }

    func liveTarget(for target: Target) -> (any LiveDictationTarget)? {
        guard !target.isCmuxTerminal else { return nil }
        AXUIElementSetMessagingTimeout(target.element, 0.1)
        for name in [kAXSelectedTextAttribute, kAXSelectedTextRangeAttribute] {
            var settable = DarwinBoolean(false)
            guard AXUIElementIsAttributeSettable(target.element, name as CFString, &settable) == .success,
                  settable.boolValue else { return nil }
        }
        return LiveTarget(access: self, target: target)
    }

    private final class LiveTarget: LiveDictationTarget {
        let access: TextAccess
        let target: Target
        var initialSnapshot: TextInputSnapshot? { target.snapshot }
        init(access: TextAccess, target: Target) { self.access = access; self.target = target }

        func read() -> TextInputSnapshot? {
            guard TextAccess.trusted, let current = access.focusedField(of: target),
                  let snapshot = access.snapshot(of: current) else { return nil }
            if let selections = access.attribute(kAXSelectedTextRangesAttribute, of: current) as? [Any], selections.count > 1 { return nil }
            return snapshot
        }

        func replace(_ edit: LiveTextEdit) -> TextInputSnapshot? {
            guard read() == edit.before else { return nil }
            if edit.range != edit.before.selection, !select(edit.range) { return nil }
            // Selection and replacement are separate AX calls. Recheck the field,
            // complete value, and exact owned selection immediately before writing.
            let selected = TextInputSnapshot(text: edit.before.text, selection: edit.range)
            guard read() == selected else { return nil }
            guard AXUIElementSetAttributeValue(target.element, kAXSelectedTextAttribute as CFString, edit.text as CFString) == .success else {
                if read() == selected { _ = select(edit.before.selection) }
                return nil
            }
            return read()
        }

        private func select(_ range: NSRange) -> Bool {
            var value = CFRange(location: range.location, length: range.length)
            guard let axRange = AXValueCreate(.cfRange, &value) else { return false }
            return AXUIElementSetAttributeValue(target.element, kAXSelectedTextRangeAttribute as CFString, axRange) == .success
        }
    }

    static func copy(_ text: String) {
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
    }

    static func copy(_ document: RichTextDocument, to pasteboard: NSPasteboard = .general) {
        let item = item(for: document)
        pasteboard.clearContents(); pasteboard.writeObjects([item])
    }

    private static func item(for document: RichTextDocument) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setString(document.plainText, forType: .string)
        item.setString(document.html, forType: .html)
        return item
    }
}
