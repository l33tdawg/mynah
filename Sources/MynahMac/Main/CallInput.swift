import CoreAudio
import Foundation

/// Inspect the default input without opening it or asking for recording access.
enum CallInput: Equatable {
    case missing
    case routed(AudioDeviceID, String)
    case microphone

    static func classify(device: AudioDeviceID, transport: UInt32?, name: String) -> Self {
        guard device != kAudioObjectUnknown else { return .missing }
        if transport == kAudioDeviceTransportTypeVirtual ||
            transport == kAudioDeviceTransportTypeAggregate ||
            name.lowercased().hasPrefix("blackhole") {
            return .routed(device, name)
        }
        return .microphone
    }

    func allowsCall(confirmed: Self?) -> Bool {
        switch self {
        case .missing: false
        case .routed: confirmed == self
        case .microphone: true
        }
    }

    static func current() -> Self {
        func read(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                  _ pointer: UnsafeMutableRawPointer, size: Int) -> Bool {
            var address = AudioObjectPropertyAddress(mSelector: selector,
                mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var count = UInt32(size)
            return AudioObjectGetPropertyData(object, &address, 0, nil, &count, pointer) == noErr
        }
        var device = AudioDeviceID(kAudioObjectUnknown)
        guard read(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice,
                   &device, size: MemoryLayout<AudioDeviceID>.size),
              device != kAudioObjectUnknown else { return .missing }
        var transport: UInt32 = 0
        let known = read(device, kAudioDevicePropertyTransportType, &transport, size: MemoryLayout<UInt32>.size)
        var name: Unmanaged<CFString>?
        _ = read(device, kAudioObjectPropertyName, &name, size: MemoryLayout<Unmanaged<CFString>?>.size)
        return classify(device: device, transport: known ? transport : nil,
                        name: (name?.takeRetainedValue() as String?) ?? "Selected input")
    }
}
