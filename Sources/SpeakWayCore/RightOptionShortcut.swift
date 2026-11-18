import Foundation

/// A plain tap of the right-hand Option key starts Dictate when the key is released.
/// The same plain tap finishes a recording on release, so a hold combined with
/// another key still reaches the focused app. Left Option does not match.
public struct RightOptionShortcut {
    private var held = false
    private var consumed = false
    public init() {}

    public mutating func flags(down: Bool, otherModifier: Bool, recording: Bool) -> FnShortcut.Action? {
        if down && !held {
            held = true
            consumed = otherModifier
        } else if down && held {
            if otherModifier { consumed = true }
        } else if !down && held {
            held = false
            let plain = !consumed && !otherModifier
            consumed = false
            if plain { return recording ? .finish : .start(.dictate) }
        }
        return nil
    }

    /// A non-modifier key arrived while Right Option was down. The tap must not start or finish.
    public mutating func otherKey() {
        if held { consumed = true }
    }

    public var isHeld: Bool { held }
    public mutating func reset() { self = Self() }
}

public struct RightOptionChord: Equatable, Sendable {
    public var down: Bool
    public var otherModifier: Bool
    public init(down: Bool, otherModifier: Bool) {
        self.down = down
        self.otherModifier = otherModifier
    }
}

public enum RightOptionFlags {
    /// Device-dependent modifier bits from IOLLEvent.h. Either-option `maskAlternate`
    /// is intentionally unused: the left Option key must not start Dictate.
    public static func chord(_ rawFlags: UInt64) -> RightOptionChord {
        let rightOption = 0x40
        let leftOption = 0x20
        let shift = 0x0002_0000
        let control = 0x0004_0000
        let command = 0x0010_0000
        let fn = 0x0080_0000
        let down = rawFlags & UInt64(rightOption) != 0
        let other = rawFlags & UInt64(leftOption | shift | control | command | fn) != 0
        return RightOptionChord(down: down, otherModifier: other)
    }
}
