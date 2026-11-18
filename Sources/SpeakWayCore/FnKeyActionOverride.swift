import Foundation

/// macOS can infer an action when the preference is absent. Preserve both the
/// stored preference and the effective action instead of guessing its default.
public struct FnKeyActionState: Codable, Equatable {
    public var preference: Int?
    public var effective: Int

    public init(preference: Int?, effective: Int) {
        self.preference = preference
        self.effective = effective
    }
}

/// Owns the system Fn action only for the lifetime of a working shortcut tap.
/// The journal survives a crash so a later launch cannot back up our own override.
@MainActor public final class FnKeyActionOverride {
    private static let backupKey = "fnKeyActionBeforeSpeakWay"
    private static let disabled = FnKeyActionState(preference: 0, effective: 0)
    private let defaults: UserDefaults
    private let read: () -> FnKeyActionState
    private let write: (FnKeyActionState) -> Void
    private var active = false

    public init(defaults: UserDefaults, read: @escaping () -> FnKeyActionState,
                write: @escaping (FnKeyActionState) -> Void) {
        self.defaults = defaults
        self.read = read
        self.write = write
    }

    @discardableResult public func acquire() -> Bool {
        guard !active else { return true }
        let current = read()
        // A different setting means the user changed it since we last owned it.
        let original = current == Self.disabled ? savedState ?? current : current
        guard let data = try? JSONEncoder().encode(original) else { return false }
        defaults.set(data, forKey: Self.backupKey)
        guard defaults.synchronize() else { return false }
        write(Self.disabled)
        guard read() == Self.disabled else {
            write(original)
            if read() == original { clearBackup() }
            return false
        }
        active = true
        return true
    }

    public func restore() {
        active = false
        guard let original = savedState else { return }
        // Do not undo a subsequent change made in Keyboard settings.
        guard read() == Self.disabled else { clearBackup(); return }
        write(original)
        if read() == original { clearBackup() }
    }

    private var savedState: FnKeyActionState? {
        defaults.data(forKey: Self.backupKey).flatMap { try? JSONDecoder().decode(FnKeyActionState.self, from: $0) }
    }

    private func clearBackup() {
        defaults.removeObject(forKey: Self.backupKey)
        defaults.synchronize()
    }
}
