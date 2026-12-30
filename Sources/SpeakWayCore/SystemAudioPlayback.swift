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
    private static let headphoneKeywords = [
        "headphone", "airpods", "earpods", "headset", "earbud", "earphone", "beats", "buds"
    ]

    /// Playback by other apps. SpeakWay's own voice processing keeps the output running while it records.
    /// A state that cannot be read counts as playback, because another voice may then be in the recording.
    @Sendable public static func current() -> PlaybackContext {
        guard let device = readUInt32(kAudioHardwarePropertyDefaultOutputDevice,
                                      on: AudioObjectID(kAudioObjectSystemObject)) else {
            return PlaybackContext(isOutputActive: true, isHeadphones: false)
        }
        guard device != kAudioObjectUnknown, readUInt32(kAudioDevicePropertyDeviceIsRunningSomewhere, on: device) != 0,
              mayPlay(processes(), besides: getpid()) else {
            return PlaybackContext(isOutputActive: false, isHeadphones: false)
        }

        var headphones = false
        if readUInt32(kAudioDevicePropertyTransportType, on: device) == kAudioDeviceTransportTypeBuiltIn {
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

    typealias AudioProcess = (pid: UInt32?, runsOutput: UInt32?)

    /// Nil for `processes` means that the list cannot be read.
    static func mayPlay(_ processes: [AudioProcess]?, besides own: pid_t) -> Bool {
        processes?.contains { $0.runsOutput != 0 && $0.pid != UInt32(bitPattern: own) } ?? true
    }

    private static func processes() -> [AudioProcess]? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        let system = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return nil }
        var objects = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &objects) == noErr else { return nil }
        return objects.prefix(Int(size) / MemoryLayout<AudioObjectID>.size).map {
            (readUInt32(kAudioProcessPropertyPID, on: $0), readUInt32(kAudioProcessPropertyIsRunningOutput, on: $0))
        }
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
