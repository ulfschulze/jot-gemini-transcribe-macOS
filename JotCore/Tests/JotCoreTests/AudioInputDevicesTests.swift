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

import AVFoundation
import CoreAudio
import XCTest
@testable import JotCore

final class AudioInputDevicesTests: XCTestCase {

    func testFilterExcludesPrivateAggregatesAndHiddenDevices() {
        XCTAssertTrue(AudioInputDevices.shouldIncludeInputDevice(
            uid: "AppleUSBAudioEngine:Razer:Razer USB Sound Card:00000000:1",
            isHidden: false,
            transportType: kAudioDeviceTransportTypeUSB,
            isPrivateAggregate: false
        ))
        XCTAssertTrue(AudioInputDevices.shouldIncludeInputDevice(
            uid: "~:AMS2_Aggregate:0",
            isHidden: false,
            transportType: kAudioDeviceTransportTypeAggregate,
            isPrivateAggregate: false
        ), "user-created aggregate devices must remain selectable")
        XCTAssertFalse(AudioInputDevices.shouldIncludeInputDevice(
            uid: "CADefaultDeviceAggregate-82947-0",
            isHidden: false,
            transportType: kAudioDeviceTransportTypeAggregate,
            isPrivateAggregate: true
        ))
        XCTAssertFalse(AudioInputDevices.shouldIncludeInputDevice(
            uid: "CADefaultDeviceAggregate-82947-0",
            isHidden: false,
            transportType: nil,
            isPrivateAggregate: false
        ))
        XCTAssertFalse(AudioInputDevices.shouldIncludeInputDevice(
            uid: "com.apple.audio.HiddenDevice",
            isHidden: true,
            transportType: kAudioDeviceTransportTypeVirtual,
            isPrivateAggregate: false
        ))
    }

    func testListHidesPreparedAVAudioEnginePrivateAggregate() throws {
        try XCTSkipIf(
            AudioInputDevices.currentDefaultID() == nil,
            "No CoreAudio input device available on this host"
        )
        let engine = AVAudioEngine()
        _ = engine.inputNode.outputFormat(forBus: 0)
        engine.prepare()
        defer { engine.stop() }

        let names = AudioInputDevices.list().map(\.name)
        XCTAssertFalse(
            names.contains(where: { $0.hasPrefix("CADefaultDeviceAggregate-") }),
            "AVAudioEngine private aggregate device must not appear in Microphone picker: \(names)"
        )
    }
}
