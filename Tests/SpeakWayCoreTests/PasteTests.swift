import AppKit
import Testing
@testable import SpeakWay
import SpeakWayCore

/// Uses private pasteboards, so the user's clipboard is never read or changed.
@MainActor struct PasteTests {
    private static let transient = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
    private let access = TextAccess()

    private func pasteboard(holding text: String) -> NSPasteboard {
        let pasteboard = NSPasteboard.withUniqueName()
        TextAccess.copy(RichTextDocument(text), to: pasteboard)
        access.pasteboard = pasteboard
        return pasteboard
    }

    private func borrow(for text: String, since change: Int? = nil, ifStill targetUnchanged: () -> Bool = { true }) -> TextAccess.NotInserted? {
        access.borrowClipboard(for: RichTextDocument(text), since: change ?? access.pasteboard.changeCount, ifStill: targetUnchanged)
    }

    @Test func aBusyAppPastesTheDictationBeforeTheOldClipboardReturns() async {
        let pasteboard = pasteboard(holding: "Old clipboard"); defer { pasteboard.releaseGlobally() }
        #expect(borrow(for: "- Dictated list") == nil)
        #expect(pasteboard.types?.contains(Self.transient) == true)
        var pastedText: String?
        // This app reads the paste 1.2 s late. The old clipboard used to return after 0.8 s.
        let app = Task { try? await Task.sleep(for: .milliseconds(1_200)); pastedText = pasteboard.string(forType: .string) }
        await access.restoreClipboard { pastedText != nil }
        await app.value
        #expect(pastedText?.contains("Dictated list") == true)
        #expect(pasteboard.string(forType: .string) == "Old clipboard")
    }

    @Test func anEditElsewhereInTheFieldDoesNotBringTheOldClipboardBackBeforeThePaste() async {
        let pasteboard = pasteboard(holding: "Old clipboard"); defer { pasteboard.releaseGlobally() }
        #expect(borrow(for: "Dictated.") == nil)
        let before = TextInputSnapshot(text: "Teh plan: ", selection: NSRange(location: 10, length: 0))
        var field = before.text, looks = 0
        await access.restoreClipboard(interval: .milliseconds(1), limit: .seconds(30)) {
            looks += 1
            // The editor corrects a word first and reads the clipboard later.
            if looks == 1 { field = "The plan: " }
            if looks == 3 { field += pasteboard.string(forType: .string) ?? ""; return true }
            return TextAccess.shows("Dictated.", replacing: before, in: field)
        }
        #expect(field == "The plan: Dictated.")
        #expect(pasteboard.string(forType: .string) == "Old clipboard")
    }

    @Test func onlyThePastedTextInPlaceOfTheSelectionCountsAsThePaste() {
        let before = TextInputSnapshot(text: "Meet on Monday 👋 at two.", selection: NSRange(location: 8, length: 6))
        func shows(_ text: String, _ now: String) -> Bool { TextAccess.shows(text, replacing: before, in: now) }
        #expect(shows("Wednesday", "Meet on Wednesday 👋 at two."))
        // Editors add their own spacing around a formatted paste.
        #expect(shows("Tasks:\n• Review\n• Book the room", "Meet on Tasks:\n\t•\tReview\n\t•\tBook the room\n 👋 at two."))
        for now in [before.text, "", "Meet on  👋 at two.", "Meet on Monday 👋 at two. Bye.", "Meet on Monday, 👋 at two.",
                    "Meet on Wednesday 👋 at three.", "We meet on Wednesday 👋 at two."] {
            #expect(!shows("Wednesday", now), "\(now)")
        }
        // Dictating the selected words again changes nothing that could be seen.
        #expect(!shows("Monday", before.text))
        let broken = TextInputSnapshot(text: "Short", selection: NSRange(location: NSNotFound, length: 3))
        #expect(!TextAccess.shows("Wednesday", replacing: broken, in: "Wednesday"))
    }

    @Test func aNewCopyIsNeverOverwrittenAndAnUnreadableFieldStillGetsTheClipboardBack() async {
        let pasteboard = pasteboard(holding: "Old clipboard"); defer { pasteboard.releaseGlobally() }
        #expect(borrow(for: "Dictated") == nil)
        TextAccess.copy(RichTextDocument("Copied by the user"), to: pasteboard)
        #expect(pasteboard.types?.contains(Self.transient) == false)
        await access.restoreClipboard(interval: .milliseconds(5)) { true }
        #expect(pasteboard.string(forType: .string) == "Copied by the user")

        #expect(borrow(for: "Dictated") == nil)
        await access.restoreClipboard(interval: .milliseconds(5), limit: .milliseconds(20)) { false }
        #expect(pasteboard.string(forType: .string) == "Copied by the user")
    }

    /// Quit calls `restoreClipboard()` while the wait for the paste is still running.
    @Test func quittingPutsTheClipboardBackAtOnceUnlessTheUserCopiedSomethingElse() {
        let pasteboard = pasteboard(holding: "**Old** clipboard"); defer { pasteboard.releaseGlobally() }
        let html = pasteboard.string(forType: .html)
        #expect(borrow(for: "First") == nil)
        access.restoreClipboard()
        #expect(pasteboard.string(forType: .string) == "Old clipboard" && pasteboard.string(forType: .html) == html)
        #expect(pasteboard.types?.contains(Self.transient) == false)

        #expect(borrow(for: "Second") == nil)
        TextAccess.copy(RichTextDocument("Copied by the user"), to: pasteboard)
        access.restoreClipboard()
        #expect(pasteboard.string(forType: .string) == "Copied by the user")
    }

    @Test func aSecondPasteWaitsForACopyByTheUserOrTheEndOfTheFirst() async {
        let pasteboard = pasteboard(holding: "Old clipboard"); defer { pasteboard.releaseGlobally() }
        #expect(borrow(for: "First") == nil)
        #expect(borrow(for: "Second") == .pasteWaiting)
        #expect(pasteboard.string(forType: .string) == "First")

        // The user's copy ends the claim of the first paste. Its wait must not end the claim of the next one.
        let firstWait = Task { await access.restoreClipboard(interval: .milliseconds(20)) { false } }
        await Task.yield()
        TextAccess.copy(RichTextDocument("Copied by the user"), to: pasteboard)
        #expect(borrow(for: "Second") == nil)
        await firstWait.value
        #expect(pasteboard.string(forType: .string) == "Second" && access.pasteIsWaiting)
        await access.restoreClipboard(interval: .milliseconds(1)) { true }
        #expect(pasteboard.string(forType: .string) == "Copied by the user" && !access.pasteIsWaiting)
        #expect(borrow(for: "Third") == nil)
    }

    @Test func aCopyMadeDuringTheLastLookAtTheFieldIsKept() {
        let pasteboard = pasteboard(holding: "Old clipboard"); defer { pasteboard.releaseGlobally() }
        var copies = ["Copied once"]
        let look = {
            if !copies.isEmpty { TextAccess.copy(RichTextDocument(copies.removeFirst()), to: pasteboard) }
            return true
        }
        #expect(borrow(for: "Dictated", ifStill: look) == nil)
        #expect(pasteboard.string(forType: .string) == "Dictated")
        access.restoreClipboard()
        #expect(pasteboard.string(forType: .string) == "Copied once")

        copies = ["Copied again", "And again"]
        #expect(borrow(for: "Dictated", ifStill: look) == .clipboardChanged)
        #expect(pasteboard.string(forType: .string) == "And again" && !access.pasteIsWaiting)

        // The user copied something and moved to another field. An automatic copy may not replace it.
        copies = ["Copied last"]
        #expect(borrow(for: "Dictated", ifStill: { look() && false }) == .clipboardChanged)
        #expect(pasteboard.string(forType: .string) == "Copied last")
        // The same, but the copy came before the clipboard was needed.
        let change = pasteboard.changeCount
        TextAccess.copy(RichTextDocument("Copied first"), to: pasteboard)
        #expect(borrow(for: "Dictated", since: change, ifStill: { false }) == .clipboardChanged)
        // The same, but the field changes only at the second look.
        copies = ["Copied earlier"]; var looks = 0
        #expect(borrow(for: "Dictated", ifStill: { looks += 1; return look() && looks == 1 }) == .clipboardChanged)
        #expect(pasteboard.string(forType: .string) == "Copied earlier")
        // The user copied something, or moved on, after the dictation was put on the clipboard.
        looks = 0
        #expect(borrow(for: "Dictated", ifStill: { looks += 1; if looks == 2 { copies = ["Copied late"] }; return look() }) == .clipboardChanged)
        #expect(pasteboard.string(forType: .string) == "Copied late" && !access.pasteIsWaiting)
        looks = 0
        #expect(borrow(for: "Dictated", ifStill: { looks += 1; return looks == 1 }) == .fieldChanged)
        #expect(pasteboard.string(forType: .string) == "Copied late" && !access.pasteIsWaiting)
    }

    @Test func whatHappensWhileAnotherAppHandsOverTheOldClipboardIsNotLost() {
        let pasteboard = pasteboard(holding: ""); defer { pasteboard.releaseGlobally() }
        var hasFocus = true
        let app = SlowClipboard { hasFocus = false }
        app.copy(to: pasteboard)
        // The user moved to another window meanwhile, so nothing may be pasted.
        #expect(borrow(for: "Dictated") { hasFocus } == .fieldChanged)
        #expect(pasteboard.string(forType: .string) == "Supplied late")

        // The user copied something else meanwhile. That is the clipboard to give back.
        app.whenAsked = { TextAccess.copy(RichTextDocument("Copied meanwhile"), to: pasteboard) }
        app.copy(to: pasteboard)
        #expect(borrow(for: "Dictated") == nil)
        #expect(pasteboard.string(forType: .string) == "Dictated")
        access.restoreClipboard()
        #expect(pasteboard.string(forType: .string) == "Copied meanwhile")
    }
}

/// An app that supplies what was copied from it only when another app asks.
private final class SlowClipboard: NSObject, NSPasteboardItemDataProvider {
    var whenAsked: () -> Void
    init(whenAsked: @escaping () -> Void) { self.whenAsked = whenAsked }
    func copy(to pasteboard: NSPasteboard) {
        let item = NSPasteboardItem()
        item.setDataProvider(self, forTypes: [.string])
        pasteboard.clearContents(); pasteboard.writeObjects([item])
    }
    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        whenAsked()
        item.setString("Supplied late", forType: type)
    }
}
