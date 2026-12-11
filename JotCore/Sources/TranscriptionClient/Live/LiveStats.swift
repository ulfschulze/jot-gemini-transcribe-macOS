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

/// Local, on-device counters for how often live transcription actually works.
///
/// Live mode cannot lose words — a bad session falls back to uploading the
/// recording. What that safety costs is *visibility*: every failure looks like a
/// slightly slower dictation, so a live path that is broken for a whole week is
/// indistinguishable from one that is merely sometimes slow. Nobody would notice,
/// and nobody could answer "is live mode good?" with a number.
///
/// This is that number. It stays on this Mac — `UserDefaults`, no network, no
/// identifiers, nothing that leaves the device. The repository's no-telemetry
/// rule is about not phoning home, not about refusing to count for the user's own
/// benefit, and the Settings footer that reads these counters is the whole point:
/// the person deciding whether to leave live mode on gets the evidence.
public struct LiveStats: @unchecked Sendable {

    /// Why a dictation did not use its live transcript. Kept coarse on purpose:
    /// these are for a human reading one line of Settings, not an analytics
    /// schema, and a long tail of near-identical reasons would obscure the
    /// distinction that matters — network, or us.
    public enum Fallback: String, Sendable, CaseIterable {
        /// The socket never opened: offline, refused, or the handshake timed out.
        case neverOpened
        /// It opened, then died, or the server ended it.
        case droppedMidSession
        /// Audio was evicted from the ring, so the transcript would be truncated.
        case truncated
        /// The server never sent a final transcript in time.
        case noFinal
    }

    private static let attemptsKey = "liveAttempts"
    private static let successesKey = "liveSuccesses"
    private static let reasonPrefix = "liveFallback_"
    private static let consecutiveKey = "liveConsecutiveFailures"
    // Serializes read-modify-write counter updates across instances sharing a suite.
    private static let lock = NSLock()

    // UserDefaults is thread-safe per Apple docs but lacks a Sendable conformance.
    private let defaults: UserDefaults
    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    public func recordSuccess() {
        Self.lock.withLock {
            defaults.set(defaults.integer(forKey: Self.attemptsKey) + 1, forKey: Self.attemptsKey)
            defaults.set(defaults.integer(forKey: Self.successesKey) + 1, forKey: Self.successesKey)
            defaults.set(0, forKey: Self.consecutiveKey)
        }
    }

    public func recordFallback(_ reason: Fallback) {
        Self.lock.withLock {
            defaults.set(defaults.integer(forKey: Self.attemptsKey) + 1, forKey: Self.attemptsKey)
            let key = Self.reasonPrefix + reason.rawValue
            defaults.set(defaults.integer(forKey: key) + 1, forKey: key)
            defaults.set(defaults.integer(forKey: Self.consecutiveKey) + 1, forKey: Self.consecutiveKey)
        }
    }

    public var attempts: Int { Self.lock.withLock { defaults.integer(forKey: Self.attemptsKey) } }
    public var successes: Int { Self.lock.withLock { defaults.integer(forKey: Self.successesKey) } }
    public var consecutiveFailures: Int { Self.lock.withLock { defaults.integer(forKey: Self.consecutiveKey) } }

    public func count(of reason: Fallback) -> Int {
        Self.lock.withLock { defaults.integer(forKey: Self.reasonPrefix + reason.rawValue) }
    }

    /// Stop opening sockets after this many failures in a row.
    ///
    /// Every failed attempt costs a handshake and then the full upload anyway, so
    /// a live path that is reliably broken makes every dictation slower than
    /// having the feature off. Three is enough to distinguish a bad afternoon
    /// from a bad build. A single success clears it, so a flaky network heals
    /// itself without the user touching anything.
    public static let failureLimit = 3

    public var shouldStopTrying: Bool { consecutiveFailures >= Self.failureLimit }

    /// Clears the streak without clearing the history — used when the user turns
    /// live mode on again, which is an explicit "try once more".
    public func clearStreak() {
        Self.lock.withLock { defaults.set(0, forKey: Self.consecutiveKey) }
    }

    public func reset() {
        Self.lock.withLock {
            defaults.removeObject(forKey: Self.attemptsKey)
            defaults.removeObject(forKey: Self.successesKey)
            defaults.removeObject(forKey: Self.consecutiveKey)
            for reason in Fallback.allCases {
                defaults.removeObject(forKey: Self.reasonPrefix + reason.rawValue)
            }
        }
    }

    /// One honest line for the Settings footer.
    ///
    /// Names the dominant failure when there is one, because "live worked 40% of
    /// the time" is not actionable while "usually because the connection dropped"
    /// tells the user whether to blame their wifi or the feature.
    public var summary: String? {
        Self.lock.withLock {
            let total = defaults.integer(forKey: Self.attemptsKey)
            guard total > 0 else { return nil }
            let wins = defaults.integer(forKey: Self.successesKey)
            let percent = Int((Double(wins) / Double(total) * 100).rounded())
            var line = "Used live for \(wins) of the last \(total) dictations (\(percent)%)."
            let worst = Fallback.allCases
                .map { ($0, defaults.integer(forKey: Self.reasonPrefix + $0.rawValue)) }
                .filter { $0.1 > 0 }
                .max { $0.1 < $1.1 }
            if let worst, wins < total {
                line += " Most fell back because \(Self.phrase(for: worst.0))."
            }
            return line
        }
    }

    static func phrase(for reason: Fallback) -> String {
        switch reason {
        case .neverOpened: return "the connection could not be opened"
        case .droppedMidSession: return "the connection dropped mid-sentence"
        case .truncated: return "audio arrived faster than it could be sent"
        case .noFinal: return "the transcript did not arrive in time"
        }
    }

    /// Maps a session's own explanation onto a coarse reason. The session's
    /// strings are for the log; these four are for the human.
    public static func classify(_ why: String) -> Fallback {
        let lowered = why.lowercased()
        if lowered.contains("truncated") || lowered.contains("dropped") { return .truncated }
        if lowered.contains("setup") || lowered.contains("connect") || lowered.contains("refused") {
            return .neverOpened
        }
        if lowered.contains("no final") || lowered.contains("empty") { return .noFinal }
        return .droppedMidSession
    }
}
