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

import XCTest
@testable import JotCore

final class HotkeyProcessorTests: XCTestCase {
    private var processor = HotkeyProcessor()

    override func setUp() {
        super.setUp()
        processor = HotkeyProcessor()
    }

    @discardableResult
    private func send(_ event: HotkeyProcessor.Event, at t: TimeInterval) -> [HotkeyIntent] {
        processor.handle(event, at: t)
    }

    // MARK: Hold (push-to-talk)

    func testHoldSpeakRelease() {
        XCTAssertEqual(send(.hotkeyDown, at: 0), [.begin])
        XCTAssertEqual(send(.hotkeyUp, at: 2.5), [.finalize])
        XCTAssertFalse(processor.isSessionActive)
    }

    func testHoldExactlyAtThresholdIsHold() {
        send(.hotkeyDown, at: 0)
        XCTAssertEqual(send(.hotkeyUp, at: HotkeyTuning.holdThreshold), [.finalize])
    }

    // MARK: Space-while-holding → hands-free lock

    func testSpaceWhileHoldingLocks() {
        XCTAssertEqual(send(.hotkeyDown, at: 0), [.begin])
        XCTAssertEqual(send(.spaceLock, at: 0.8), [.lockIn])
        XCTAssertEqual(send(.hotkeyUp, at: 1.2), [], "fn release after Space-lock must not finalize")
        XCTAssertTrue(processor.isSessionActive)
        XCTAssertEqual(send(.hotkeyDown, at: 5), [.finalize], "press again stops")
        XCTAssertEqual(send(.hotkeyUp, at: 5.1), [], "stop release swallowed")
        XCTAssertFalse(processor.isSessionActive)
    }

    func testSpaceLockWorksEvenAfterLongHold() {
        send(.hotkeyDown, at: 0)
        XCTAssertEqual(send(.spaceLock, at: 4.0), [.lockIn])
    }

    func testSpaceInIdleAndLockedDoesNothing() {
        XCTAssertEqual(send(.spaceLock, at: 0), [])
        send(.hotkeyDown, at: 1)
        send(.spaceLock, at: 1.5)
        XCTAssertEqual(send(.spaceLock, at: 2), [])
        XCTAssertEqual(send(.otherKeyDown, at: 2.5), [], "typing while locked is allowed")
    }

    func testEscCancelsAfterSpaceLock() {
        send(.hotkeyDown, at: 0)
        send(.spaceLock, at: 0.5)
        XCTAssertEqual(send(.escDown, at: 2), [.cancel])
        XCTAssertFalse(processor.isSessionActive)
    }

    // MARK: Single short tap → coaching hint

    func testShortTapHintsImmediately() {
        send(.hotkeyDown, at: 0)
        XCTAssertEqual(send(.hotkeyUp, at: 0.1), [.shortTapHint])
        XCTAssertFalse(processor.isSessionActive)
        XCTAssertEqual(send(.hotkeyDown, at: 0.5), [.begin], "fresh session after hint")
    }

    // MARK: Esc cancels & accidental chord guard

    func testEscWhileHolding() {
        send(.hotkeyDown, at: 0)
        XCTAssertEqual(send(.escDown, at: 1), [.cancel])
        XCTAssertEqual(send(.hotkeyUp, at: 1.2), [], "release after cancel is inert")
        XCTAssertFalse(processor.isSessionActive)
    }

    func testTypingDuringEarlyHoldAborts() {
        send(.hotkeyDown, at: 0)
        XCTAssertEqual(send(.otherKeyDown, at: 0.5), [.abortAccidental])
        XCTAssertEqual(send(.hotkeyUp, at: 0.6), [], "release after abort is inert")
    }

    func testTypingAfterInterruptionWindowKeepsRecording() {
        send(.hotkeyDown, at: 0)
        XCTAssertEqual(send(.otherKeyDown, at: 1.5), [], "deliberate chording after 1s is fine")
        XCTAssertTrue(processor.isSessionActive)
        XCTAssertEqual(send(.hotkeyUp, at: 3), [.finalize])
    }

    func testStrayEventsInIdleAreInert() {
        XCTAssertEqual(send(.hotkeyUp, at: 0), [])
        XCTAssertEqual(send(.escDown, at: 1), [])
        XCTAssertEqual(send(.otherKeyDown, at: 2), [])
        XCTAssertFalse(processor.isSessionActive)
    }

    func testRepeatedDownWhilePressedIsIgnored() {
        send(.hotkeyDown, at: 0)
        XCTAssertEqual(send(.hotkeyDown, at: 0.1), [])
        XCTAssertEqual(send(.hotkeyUp, at: 1), [.finalize])
    }
}
