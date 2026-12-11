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

/// Resolves the layout-aware virtual keycode for `'v'` (9 on QWERTY/QWERTZ,
/// 47 on Dvorak) using macOS Carbon Text Input Sources, cached until the user
/// switches keyboard input sources.
@MainActor
enum KeyCodeResolver {
    private static var cachedVKeyCode: CGKeyCode?
    private static var observingChanges = false

    static func warmUp() {
        _ = keyCodeForV()
    }

    static func keyCodeForV() -> CGKeyCode {
        registerChangeObserverIfNeeded()
        if let cachedVKeyCode {
            return cachedVKeyCode
        }
        let resolved = lookupVKeyCode()
        cachedVKeyCode = resolved
        return resolved
    }

    private static func registerChangeObserverIfNeeded() {
        guard !observingChanges else { return }
        observingChanges = true
        let name = Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String)
        DistributedNotificationCenter.default().addObserver(
            forName: name,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                cachedVKeyCode = nil
            }
        }
    }

    private static func lookupVKeyCode() -> CGKeyCode {
        if let current = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
           let code = findVKeyCode(in: current) {
            return code
        }
        if let ascii = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
           let code = findVKeyCode(in: ascii) {
            return code
        }
        return CGKeyCode(kVK_ANSI_V)
    }

    private static func findVKeyCode(in source: TISInputSource) -> CGKeyCode? {
        guard let rawProperty = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else {
            return nil
        }
        let data = Unmanaged<CFData>.fromOpaque(rawProperty).takeUnretainedValue()
        guard let bytes = CFDataGetBytePtr(data) else { return nil }
        let layout = UnsafeRawPointer(bytes).assumingMemoryBound(to: UCKeyboardLayout.self)
        let keyboardType = UInt32(LMGetKbdType())

        if producesV(keyCode: UInt16(kVK_ANSI_V), layout: layout, keyboardType: keyboardType) {
            return CGKeyCode(kVK_ANSI_V)
        }
        for keyCode in UInt16(0)..<128 where keyCode != UInt16(kVK_ANSI_V) {
            if producesV(keyCode: keyCode, layout: layout, keyboardType: keyboardType) {
                return CGKeyCode(keyCode)
            }
        }
        return nil
    }

    private static func producesV(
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
            0,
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
