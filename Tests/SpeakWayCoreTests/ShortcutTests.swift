import Testing
import Foundation
@testable import SpeakWayCore

@Test func fnChordsChooseOneModeAndNeverRestartAfterSending() {
    var router = FnShortcut()
    #expect(router.flags(fn: true, shift: false, recording: false) == nil)
    #expect(router.flags(fn: false, shift: false, recording: false) == .start(.dictate))
    #expect(router.flags(fn: true, shift: false, recording: true) == .finish)
    #expect(router.flags(fn: false, shift: false, recording: false) == nil)

    #expect(router.flags(fn: true, shift: false, recording: false) == nil)
    #expect(router.flags(fn: true, shift: true, recording: false) == nil)
    #expect(router.flags(fn: false, shift: true, recording: false) == .start(.translate))

    #expect(router.flags(fn: true, shift: false, recording: false) == nil)
    #expect(router.keyDown(space: true, escape: false, repeating: false, busy: false) == .start(.ask))
    #expect(router.keyDown(space: true, escape: false, repeating: true, busy: true) == nil)
    #expect(router.flags(fn: false, shift: false, recording: true) == nil)
    #expect(router.flags(fn: true, shift: true, recording: true) == .finish)
    #expect(router.flags(fn: false, shift: true, recording: false) == nil)
}

@Test func escapeCancelsWithoutLeakingAPendingFnPress() {
    var router = FnShortcut()
    _ = router.flags(fn: true, shift: false, recording: false)
    #expect(router.keyDown(space: false, escape: true, repeating: false, busy: true) == .cancel)
    #expect(router.flags(fn: false, shift: false, recording: false) == nil)
}

@Test func plainRightOptionTapStartsDictateAndTheNextTapFinishes() {
    var router = RightOptionShortcut()
    #expect(router.flags(down: true, otherModifier: false, recording: false) == nil)
    #expect(router.flags(down: false, otherModifier: false, recording: false) == .start(.dictate))

    #expect(router.flags(down: true, otherModifier: false, recording: true) == nil)
    #expect(router.flags(down: false, otherModifier: false, recording: true) == .finish)
    #expect(router.flags(down: true, otherModifier: false, recording: false) == nil)
    #expect(router.flags(down: false, otherModifier: false, recording: false) == .start(.dictate))
}

@Test func rightOptionWithAnotherKeyDoesNotStartOrFinish() {
    var router = RightOptionShortcut()
    #expect(router.flags(down: true, otherModifier: false, recording: false) == nil)
    router.otherKey()
    #expect(router.flags(down: false, otherModifier: false, recording: false) == nil)

    #expect(router.flags(down: true, otherModifier: false, recording: true) == nil)
    router.otherKey()
    #expect(router.flags(down: false, otherModifier: false, recording: true) == nil)
}

@Test func rightOptionChordsDoNotStartOrFinish() {
    var router = RightOptionShortcut()
    #expect(router.flags(down: true, otherModifier: true, recording: false) == nil)
    #expect(router.flags(down: false, otherModifier: false, recording: false) == nil)

    #expect(router.flags(down: true, otherModifier: false, recording: true) == nil)
    #expect(router.flags(down: true, otherModifier: true, recording: true) == nil)
    #expect(router.flags(down: true, otherModifier: false, recording: true) == nil)
    #expect(router.flags(down: false, otherModifier: false, recording: true) == nil)
}

@Test func rightOptionFlagMatchesOnlyTheRightKey() {
    #expect(RightOptionFlags.chord(0x40) == RightOptionChord(down: true, otherModifier: false))
    #expect(RightOptionFlags.chord(0x20) == RightOptionChord(down: false, otherModifier: true))
    #expect(RightOptionFlags.chord(0x40 | 0x20) == RightOptionChord(down: true, otherModifier: true))
    #expect(RightOptionFlags.chord(0x40 | 0x0001_0000) == RightOptionChord(down: true, otherModifier: false))
    #expect(RightOptionFlags.chord(0x40 | 0x0002_0000) == RightOptionChord(down: true, otherModifier: true))
    #expect(RightOptionFlags.chord(0x40 | 0x0004_0000) == RightOptionChord(down: true, otherModifier: true))
    #expect(RightOptionFlags.chord(0x40 | 0x0010_0000) == RightOptionChord(down: true, otherModifier: true))
    #expect(RightOptionFlags.chord(0x40 | 0x0080_0000) == RightOptionChord(down: true, otherModifier: true))
}

@Test func unrelatedFnChordsDoNotStartRecordingOnRelease() {
    var router = FnShortcut()
    _ = router.flags(fn: true, shift: false, recording: false)
    #expect(router.keyDown(space: false, escape: false, repeating: false, busy: false) == nil)
    #expect(router.flags(fn: false, shift: false, recording: false) == nil)
}

@MainActor @Test(arguments: [
    FnKeyActionState(preference: nil, effective: 1),
    FnKeyActionState(preference: nil, effective: 2),
    FnKeyActionState(preference: 0, effective: 0),
    FnKeyActionState(preference: 1, effective: 1),
    FnKeyActionState(preference: 2, effective: 2),
    FnKeyActionState(preference: 3, effective: 3)
]) func fnSystemActionIsDisabledOnlyWhileOwned(original: FnKeyActionState) {
    let system = FnSystemFixture(original)
    let session = system.session()
    #expect(session.acquire())
    #expect(system.state == FnKeyActionState(preference: 0, effective: 0))
    #expect(session.acquire()) // Permission polling must not replace the backup.
    session.restore()
    #expect(system.state == original)
    system.state = FnKeyActionState(preference: 3, effective: 3)
    session.restore() // Repeated shutdown must not replay an obsolete backup.
    #expect(system.state.effective == 3)
}

@MainActor @Test func fnSystemActionRecoversTheOriginalAfterAnUnexpectedExit() {
    let original = FnKeyActionState(preference: nil, effective: 1)
    let system = FnSystemFixture(original)
    #expect(system.session().acquire()) // This owner exits without restoring.
    let relaunched = system.session()
    #expect(relaunched.acquire())
    #expect(system.state.effective == 0)
    relaunched.restore()
    #expect(system.state == original)

    #expect(system.session().acquire())
    // A relaunch without shortcut permission must still recover the old setting.
    system.session().restore()
    #expect(system.state == original)
}

@MainActor @Test func fnSystemActionPreservesALaterManualChoice() {
    let system = FnSystemFixture(FnKeyActionState(preference: nil, effective: 1))
    let session = system.session()
    #expect(session.acquire())
    let manualChoice = FnKeyActionState(preference: 2, effective: 2)
    system.state = manualChoice
    session.restore()
    #expect(system.state == manualChoice)

    // A stale backup after a crash must not replace that manual choice either.
    #expect(session.acquire())
    system.state = FnKeyActionState(preference: 3, effective: 3)
    let relaunched = system.session()
    #expect(relaunched.acquire())
    relaunched.restore()
    #expect(system.state == FnKeyActionState(preference: 3, effective: 3))
}

@MainActor @Test func fnSystemActionDoesNotReportSuppressionIfTheSystemRejectsIt() {
    let original = FnKeyActionState(preference: nil, effective: 1)
    let system = FnSystemFixture(original)
    let session = FnKeyActionOverride(defaults: system.defaults, read: { system.state }, write: { _ in })
    #expect(!session.acquire())
    #expect(system.state == original)
    system.state = FnKeyActionState(preference: 0, effective: 0)
    system.session().restore()
    #expect(system.state.effective == 0) // A failed acquisition left no stale backup.
}

/// The platform boundary is an in-memory system setting; the recovery journal
/// uses real, isolated UserDefaults stores reopened by each simulated launch.
@MainActor private final class FnSystemFixture {
    var state: FnKeyActionState
    private let suite = "SpeakWay.FnKeyTests.\(UUID().uuidString)"
    var defaults: UserDefaults { UserDefaults(suiteName: suite)! }
    init(_ state: FnKeyActionState) { self.state = state }
    deinit { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
    func session() -> FnKeyActionOverride {
        FnKeyActionOverride(defaults: defaults, read: { self.state }, write: { self.state = $0 })
    }
}
