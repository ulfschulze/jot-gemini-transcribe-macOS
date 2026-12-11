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

import Carbon.HIToolbox
import XCTest
@testable import JotCore

@MainActor
final class KeyCodeResolverTests: XCTestCase {
    func testResolvesValidVirtualKeyCodeForV() {
        PasteInserter.warmKeyboardLayout()
        let first = KeyCodeResolver.keyCodeForV()
        let second = KeyCodeResolver.keyCodeForV()
        XCTAssertLessThan(first, 128)
        XCTAssertEqual(first, second)
    }

    func testCommandVMappingAcrossInstalledAppleLayouts() throws {
        let expected: [(String, CGKeyCode)] = [
            ("com.apple.keylayout.US", CGKeyCode(kVK_ANSI_V)),
            ("com.apple.keylayout.Dvorak", CGKeyCode(kVK_ANSI_Period)),
            ("com.apple.keylayout.DVORAK-QWERTYCMD", CGKeyCode(kVK_ANSI_V)),
            ("com.apple.keylayout.Russian", CGKeyCode(kVK_ANSI_V)),
        ]
        for (sourceID, expectedCode) in expected {
            let source = try XCTUnwrap(findLayout(id: sourceID), "missing installed layout \(sourceID)")
            XCTAssertEqual(
                KeyCodeResolver.findVKeyCode(in: source),
                expectedCode,
                "layout \(sourceID) should map ⌘V to keycode \(expectedCode)"
            )
        }
    }

    private func findLayout(id: String) -> TISInputSource? {
        let filter = [kTISPropertyInputSourceID as String: id] as CFDictionary
        guard let list = TISCreateInputSourceList(filter, true)?.takeRetainedValue() as? [TISInputSource] else {
            return nil
        }
        return list.first
    }
}
