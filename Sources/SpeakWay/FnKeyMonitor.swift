import AppKit
import SpeakWayCore

@MainActor final class FnKeyMonitor {
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var router = FnShortcut()
    private var rightOption = RightOptionShortcut()
    private let systemAction = makeSystemFnKeyOverride()
    var isRecording: () -> Bool = { false }
    var isBusy: () -> Bool = { false }
    var isPopoverVisible: () -> Bool = { false }
    var onAction: (FnShortcut.Action) -> Void = { _ in }
    var connected: Bool { tap != nil }
    private(set) var suppressesSystemAction = false

    func start() {
        guard tap == nil else { return }
        let mask = (1 << CGEventType.flagsChanged.rawValue) | (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue)
        let callback: CGEventTapCallBack = { _, type, event, info in
            guard let info else { return Unmanaged.passUnretained(event) }
            return MainActor.assumeIsolated {
                Unmanaged<FnKeyMonitor>.fromOpaque(info).takeUnretainedValue().handle(type, event: event)
            }
        }
        tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                               eventsOfInterest: CGEventMask(mask), callback: callback,
                               userInfo: Unmanaged.passUnretained(self).toOpaque())
        guard let tap else { systemAction?.restore(); return }
        source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        suppressesSystemAction = systemAction?.acquire() == true
    }

    func stop() {
        if let tap { CGEvent.tapEnable(tap: tap, enable: false); CFMachPortInvalidate(tap) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        tap = nil; source = nil
        router.reset()
        rightOption.reset()
        systemAction?.restore()
        suppressesSystemAction = false
    }

    private func handle(_ type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            router.reset()
            rightOption.reset()
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        let code = event.getIntegerValueField(.keyboardEventKeycode)
        let chord = RightOptionFlags.chord(UInt64(event.flags.rawValue))
        var action: FnShortcut.Action?
        var consume = false
        if type == .flagsChanged {
            let recording = isRecording()
            let fnAction = router.flags(fn: event.flags.contains(.maskSecondaryFn), shift: event.flags.contains(.maskShift), recording: recording)
            let optionAction = rightOption.flags(down: chord.down, otherModifier: chord.otherModifier, recording: recording)
            action = fnAction ?? optionAction
            consume = code == 63
        } else if type == .keyDown {
            // Key code 61 is Right Option itself. Another key means this hold is a typing chord.
            if code != 61, rightOption.isHeld { rightOption.otherKey() }
            let fnSpace = code == 49 && router.isFnHeld
            let canDismiss = isBusy() || isPopoverVisible()
            let escape = code == 53 && canDismiss
            action = router.keyDown(space: code == 49, escape: code == 53,
                                    repeating: event.getIntegerValueField(.keyboardEventAutorepeat) != 0, busy: canDismiss)
            consume = fnSpace || escape
        } else if type == .keyUp { consume = code == 49 && router.isFnHeld }
        if let action { onAction(action) }
        return consume ? nil : Unmanaged.passUnretained(event)
    }
}
