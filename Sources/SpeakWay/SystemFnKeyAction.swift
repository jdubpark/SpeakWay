import Foundation
import Darwin
import SpeakWayCore

/// The event tap cannot suppress the Globe action handled separately by macOS.
/// HIToolbox also caches this preference, so writing defaults alone is not enough.
/// These exported, undocumented entry points are resolved optionally: a future
/// macOS without them keeps working with the manual Keyboard settings fallback.
private final class SystemFnKeyAction {
    private typealias Get = @convention(c) () -> Int32
    private typealias Update = @convention(c) (Int32) -> Void
    private let handle: UnsafeMutableRawPointer
    private let get: Get
    private let update: Update
    private let domain = "com.apple.HIToolbox" as CFString
    private let key = "AppleFnUsageType" as CFString

    init?() {
        guard let handle = dlopen("/System/Library/Frameworks/Carbon.framework/Frameworks/HIToolbox.framework/HIToolbox", RTLD_LAZY) else { return nil }
        guard let get = dlsym(handle, "TISGetFnUsageType"),
              let update = dlsym(handle, "TISUpdateFnUsageType") else { dlclose(handle); return nil }
        self.handle = handle
        self.get = unsafeBitCast(get, to: Get.self)
        self.update = unsafeBitCast(update, to: Update.self)
    }

    deinit { dlclose(handle) }

    func read() -> FnKeyActionState {
        // Refresh cross-process changes made in System Settings before restoring.
        CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        let preference = CFPreferencesCopyValue(key, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? Int
        return FnKeyActionState(preference: preference, effective: Int(get()))
    }

    func write(_ state: FnKeyActionState) {
        persist(state.preference)
        update(Int32(state.effective))
        // Keep an originally absent preference absent, even if HIToolbox writes it.
        persist(state.preference)
    }

    private func persist(_ value: Int?) {
        CFPreferencesSetValue(key, value.map { NSNumber(value: $0) }, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
    }
}

@MainActor func makeSystemFnKeyOverride() -> FnKeyActionOverride? {
    guard let system = SystemFnKeyAction() else { return nil }
    return FnKeyActionOverride(defaults: .standard, read: system.read, write: system.write)
}
