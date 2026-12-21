import CoreAudio
import Foundation

public struct PlaybackContext: Equatable, Sendable {
    public let isOutputActive: Bool
    public let isHeadphones: Bool

    /// Active output can reach the microphone unless it is routed to known headphones/earbuds.
    public var mayLeakIntoMicrophone: Bool { isOutputActive && !isHeadphones }

    public init(isOutputActive: Bool, isHeadphones: Bool) {
        self.isOutputActive = isOutputActive
        self.isHeadphones = isHeadphones
    }
}

public enum SystemAudioPlayback: Sendable {
    private static let unavailable = PlaybackContext(isOutputActive: false, isHeadphones: false)
    private static let headphoneKeywords = [
        "headphone", "airpods", "earpods", "headset", "earbud", "earphone", "beats", "buds"
    ]

    public static func current() -> PlaybackContext {
        guard let device = readUInt32(kAudioHardwarePropertyDefaultOutputDevice,
                                      on: AudioObjectID(kAudioObjectSystemObject)),
              device != kAudioObjectUnknown,
              let running = readUInt32(kAudioDevicePropertyDeviceIsRunningSomewhere, on: device),
              let transport = readUInt32(kAudioDevicePropertyTransportType, on: device) else {
            return unavailable
        }
        let active = running != 0
        guard active else { return PlaybackContext(isOutputActive: false, isHeadphones: false) }

        var headphones = false
        if transport == kAudioDeviceTransportTypeBuiltIn {
            let wiredHeadphones: UInt32 = 0x6864706E // 'hdpn'
            if let source = readUInt32(kAudioDevicePropertyDataSource, on: device,
                                       scope: kAudioObjectPropertyScopeOutput),
               source == wiredHeadphones {
                headphones = true
            }
        }
        if !headphones, let name = readString(kAudioObjectPropertyName, on: device)?.lowercased() {
            headphones = Self.headphoneKeywords.contains { name.contains($0) }
        }
        return PlaybackContext(isOutputActive: true, isHeadphones: headphones)
    }

    private static func readUInt32(_ selector: AudioObjectPropertySelector, on object: AudioObjectID,
                                   scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> UInt32? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope,
                                                 mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectHasProperty(object, &address) else { return nil }
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr,
              size == MemoryLayout<UInt32>.size else { return nil }
        return value
    }

    private static func readString(_ selector: AudioObjectPropertySelector, on object: AudioObjectID) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectHasProperty(object, &address) else { return nil }
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr,
              let retained = value?.takeRetainedValue() else { return nil }
        return retained as String
    }
}
