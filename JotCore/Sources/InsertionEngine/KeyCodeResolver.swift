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
import Foundation

/// Resolves the layout-aware virtual keycode for `⌘V` (9 on QWERTY/QWERTZ,
/// Dvorak – QWERTY ⌘, and non-Latin layouts; 47 on ordinary Dvorak) using
/// macOS Carbon Text Input Sources.
@MainActor
enum KeyCodeResolver {
    private static let commandModifierState = UInt32((cmdKey >> 8) & 0xFF)

    static func warmUp() {
        _ = keyCodeForV()
    }

    static func keyCodeForV() -> CGKeyCode {
        guard let current = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let code = findVKeyCode(in: current) else {
            return CGKeyCode(kVK_ANSI_V)
        }
        return code
    }

    static func findVKeyCode(in source: TISInputSource) -> CGKeyCode? {
        guard let rawProperty = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else {
            return nil
        }
        let data = Unmanaged<CFData>.fromOpaque(rawProperty).takeUnretainedValue()
        guard let bytes = CFDataGetBytePtr(data) else { return nil }
        let layout = UnsafeRawPointer(bytes).assumingMemoryBound(to: UCKeyboardLayout.self)
        let keyboardType = UInt32(LMGetKbdType())

        if producesCommandV(keyCode: UInt16(kVK_ANSI_V), layout: layout, keyboardType: keyboardType) {
            return CGKeyCode(kVK_ANSI_V)
        }
        for keyCode in UInt16(0)..<128 where keyCode != UInt16(kVK_ANSI_V) {
            if producesCommandV(keyCode: keyCode, layout: layout, keyboardType: keyboardType) {
                return CGKeyCode(keyCode)
            }
        }
        return nil
    }

    private static func producesCommandV(
        keyCode: UInt16,
        layout: UnsafePointer<UCKeyboardLayout>,
        keyboardType: UInt32
    ) -> Bool {
        var deadKeyState: UInt32 = 0
        var length = 0
        var chars = [UniChar](repeating: 0, count: 4)
        let status = UCKeyTranslate(
            layout,
            keyCode,
            UInt16(kUCKeyActionDisplay),
            commandModifierState,
            keyboardType,
            OptionBits(kUCKeyTranslateNoDeadKeysMask),
            &deadKeyState,
            chars.count,
            &length,
            &chars
        )
        guard status == noErr, length == 1 else { return false }
        return chars[0] == 0x76 || chars[0] == 0x56 // 'v' or 'V'
    }
}
