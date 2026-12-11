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

import Foundation

/// The pure hotkey grammar:
///
///   hold ≥ 0.3s            → push-to-talk: key-up finalizes
///   hold + tap Space       → hands-free lock: press again finalizes
///   single tap             → coaching hint, session quietly cancelled
///   Esc                    → cancel
///   other key < 1s in      → accidental chord, silent abort
///
/// Recording always starts on key-down (`.begin`) so no audio is lost while
/// disambiguating hold vs tap.
public struct HotkeyProcessor {
    public enum Event: Equatable, Sendable {
        case hotkeyDown
        case hotkeyUp
        case escDown
        case otherKeyDown
        /// Space pressed while the hotkey is physically held — hands-free lock.
        case spaceLock
    }

    public enum Phase: Equatable, Sendable {
        case idle
        /// Key physically down, classification pending (hold vs tap).
        case pressed(downAt: TimeInterval, sessionStartAt: TimeInterval)
        /// Hands-free.
        case locked
    }

    public private(set) var phase: Phase = .idle

    /// Snap back to idle after the coordinator refuses a begin (secure field,
    /// busy) so a Space-lock on the phantom session cannot strand `.locked`.
    public mutating func reset() {
        phase = .idle
        swallowNextUp = false
    }

    /// True while the hotkey is physically down (the Space-lock gesture window).
    public var isKeyHeld: Bool {
        if case .pressed = phase { return true }
        return false
    }

    /// True whenever a dictation session is in flight from the hotkey's perspective.
    public var isSessionActive: Bool { phase != .idle }

    /// Swallows the trailing key-up of an already-classified press.
    private var swallowNextUp = false

    public init() {}

    public mutating func handle(_ event: Event, at now: TimeInterval) -> [HotkeyIntent] {
        switch (phase, event) {

        // MARK: idle
        case (.idle, .hotkeyDown):
            phase = .pressed(downAt: now, sessionStartAt: now)
            swallowNextUp = false
            return [.begin]

        case (.idle, .hotkeyUp):
            swallowNextUp = false
            return []

        case (.idle, _):
            return []

        // MARK: pressed (key down, disambiguating)
        case (.pressed(let downAt, _), .hotkeyUp):
            if swallowNextUp {
                swallowNextUp = false
                return []
            }
            phase = .idle
            return now - downAt >= HotkeyTuning.holdThreshold ? [.finalize] : [.shortTapHint]

        case (.pressed, .escDown):
            phase = .idle
            swallowNextUp = true
            return [.cancel]

        case (.pressed(_, let startAt), .otherKeyDown):
            if now - startAt < HotkeyTuning.interruptionWindow {
                phase = .idle
                swallowNextUp = true
                return [.abortAccidental]
            }
            return []

        case (.pressed, .spaceLock):
            phase = .locked
            swallowNextUp = true
            return [.lockIn]

        case (.pressed, .hotkeyDown):
            return []

        // MARK: locked (hands-free)
        case (.locked, .hotkeyDown):
            phase = .idle
            swallowNextUp = true
            return [.finalize]

        case (.locked, .escDown):
            phase = .idle
            return [.cancel]

        case (.locked, .hotkeyUp):
            swallowNextUp = false
            return []

        case (.locked, .otherKeyDown), (.locked, .spaceLock):
            return []
        }
    }
}
