// Copyright 2026 Google LLC
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     https://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

import CoreAudio
import Foundation

public extension Notification.Name {
    /// The system default input device changed (AirPods connected, headset
    /// unplugged, picker used). Anything holding device-specific state — a
    /// prewarmed capture graph, a menu checkmark — must refresh.
    static let jotDefaultInputChanged = Notification.Name("com.ulfschulze.jot.default-input-changed")
}

/// Enumerates input devices and gets/sets the SYSTEM default input.
///
/// Deliberately system-level: engine-level device pinning (AU property or
/// AUAudioUnit.setDeviceID) silently kills the AVAudioEngine tap on macOS 26 —
/// probed, do not reintroduce. Jot always records from the system default;
/// the menu's Microphone picker simply moves that default, exactly like
/// Control Center's input picker.
public enum AudioInputDevices {
    public struct Device: Identifiable, Equatable, Sendable {
        public let id: AudioDeviceID
        public let name: String
    }

    public static func list() -> [Device] {
        var address = globalAddress(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr else {
            return []
        }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr else {
            return []
        }
        return ids.compactMap { id in
            guard hasInputStreams(id),
                  !isHidden(id),
                  !isPrivateAggregate(id),
                  let name = name(of: id) else { return nil }
            return Device(id: id, name: name)
        }
    }

    static func shouldIncludeInputDevice(
        uid: String?,
        isHidden: Bool,
        transportType: UInt32?,
        isPrivateAggregate: Bool
    ) -> Bool {
        if isHidden { return false }
        if transportType == kAudioDeviceTransportTypeAggregate, isPrivateAggregate {
            return false
        }
        if let uid, uid.hasPrefix("CADefaultDeviceAggregate-") {
            return false
        }
        return true
    }

    /// Signal, never poll: CoreAudio tells us when the default input moves.
    public static func startMonitoringDefaultChanges() {
        var address = globalAddress(kAudioHardwarePropertyDefaultInputDevice)
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &address, DispatchQueue.main
        ) { _, _ in
            NotificationCenter.default.post(name: .jotDefaultInputChanged, object: nil)
        }
    }

    public static func currentDefaultID() -> AudioDeviceID? {
        var address = globalAddress(kAudioHardwarePropertyDefaultInputDevice)
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID) == noErr,
              deviceID != 0 else {
            return nil
        }
        return deviceID
    }

    /// Name of whatever the engine will actually record from right now.
    public static func currentDefaultName() -> String? {
        currentDefaultID().flatMap(name(of:))
    }

    @discardableResult
    public static func setDefault(id: AudioDeviceID) -> Bool {
        var address = globalAddress(kAudioHardwarePropertyDefaultInputDevice)
        var deviceID = id
        let status = AudioObjectSetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil,
            UInt32(MemoryLayout<AudioDeviceID>.size), &deviceID
        )
        if status != noErr {
            Log.audio.error("AudioInputDevices: set default failed (\(status))")
        }
        return status == noErr
    }

    private static func hasInputStreams(_ id: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr && size > 0
    }

    private static func globalAddress(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    private static func isHidden(_ id: AudioDeviceID) -> Bool {
        uint32Property(id, selector: kAudioDevicePropertyIsHidden) == 1
    }

    private static func isPrivateAggregate(_ id: AudioDeviceID) -> Bool {
        let uid = stringProperty(id, selector: kAudioDevicePropertyDeviceUID)
        let transport = uint32Property(id, selector: kAudioDevicePropertyTransportType)
        let privateFlag = transport == kAudioDeviceTransportTypeAggregate && isAggregatePrivate(id)
        return !shouldIncludeInputDevice(
            uid: uid,
            isHidden: false,
            transportType: transport,
            isPrivateAggregate: privateFlag
        )
    }

    private static func isAggregatePrivate(_ id: AudioDeviceID) -> Bool {
        guard let cfDict: CFDictionary = cfProperty(id, selector: kAudioAggregateDevicePropertyComposition),
              let dict = cfDict as? [String: Any] else {
            return false
        }
        let flag = dict[kAudioAggregateDeviceIsPrivateKey]
        return (flag as? Bool) == true || (flag as? NSNumber)?.intValue == 1
    }

    private static func uint32Property(_ id: AudioDeviceID, selector: AudioObjectPropertySelector) -> UInt32? {
        var address = globalAddress(selector)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    private static func cfProperty<T: AnyObject>(_ id: AudioDeviceID, selector: AudioObjectPropertySelector) -> T? {
        var address = globalAddress(selector)
        var value: Unmanaged<T>?
        var size = UInt32(MemoryLayout<Unmanaged<T>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue()
    }

    private static func stringProperty(_ id: AudioDeviceID, selector: AudioObjectPropertySelector) -> String? {
        (cfProperty(id, selector: selector) as CFString?) as String?
    }

    private static func name(of id: AudioDeviceID) -> String? {
        stringProperty(id, selector: kAudioObjectPropertyName)
    }
}
