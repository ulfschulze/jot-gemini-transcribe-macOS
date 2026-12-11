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

/// The settings live-audit contract: every write announces itself, so runtime
/// surfaces can re-render the moment a toggle flips (dogfood: "I turned the
/// resting indicator on and off and it didn't work").
final class SettingsLiveUpdateTests: XCTestCase {
    private let settings = SettingsStore()

    override func tearDown() {
        for key in ["showIdleIndicator", "soundsEnabled", "doubleTapLock",
                    "experimentalNoiseHandling", "smartTranscription",
                    "transcribeModelOverride", "liveModelOverride"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        LiveStats().reset()
    }

    private func expectChange(forKey key: String, during action: () -> Void) {
        let posted = expectation(description: "gtSettingDidChange(\(key))")
        let observer = NotificationCenter.default.addObserver(
            forName: .gtSettingDidChange, object: nil, queue: nil
        ) { note in
            if note.object as? String == key {
                posted.fulfill()
            }
        }
        action()
        wait(for: [posted], timeout: 1)
        NotificationCenter.default.removeObserver(observer)
    }

    func testEverySetterPostsItsKey() {
        expectChange(forKey: "showIdleIndicator") { settings.setShowIdleIndicator(false) }
        expectChange(forKey: "soundsEnabled") { settings.setSoundsEnabled(false) }
        expectChange(forKey: "smartTranscription") { settings.setSmartTranscription(false) }
        expectChange(forKey: "doubleTapLock") { settings.setDoubleTapLock(true) }
        expectChange(forKey: "hotkeyKey") { settings.setHotkeyKey(.fn) }
        expectChange(forKey: "audioRetentionDays") { settings.setAudioRetentionDays(7) }
        expectChange(forKey: "experimentalNoiseHandling") { settings.setExperimentalNoiseHandling(true) }
        expectChange(forKey: "liveModelOverride") { settings.setLiveModelOverride("gemini-transcribe-live-1") }
    }

    func testGeminiConfigDefaultsAndOverrides() throws {
        let defaults = settings.geminiConfig
        XCTAssertEqual(defaults.transcribeModel, "gemini-transcribe-1")
        XCTAssertEqual(defaults.liveModel, "gemini-transcribe-live-1")

        settings.setTranscribeModelOverride("  custom-batch  ")
        settings.setLiveModelOverride("  custom-live  ")
        let overridden = settings.geminiConfig
        XCTAssertEqual(overridden.transcribeModel, "custom-batch")
        XCTAssertEqual(overridden.liveModel, "custom-live")

        settings.setLiveModelOverride("   ")
        XCTAssertEqual(settings.geminiConfig.liveModel, "gemini-transcribe-live-1")

        let defaultFrame = try XCTUnwrap(
            JSONSerialization.jsonObject(with: LiveProtocol.setupFrame(LiveSetup())) as? [String: Any]
        )
        let defaultSetup = try XCTUnwrap(defaultFrame["setup"] as? [String: Any])
        XCTAssertEqual(defaultSetup["model"] as? String, "models/gemini-transcribe-live-1")

        let overrideFrame = try XCTUnwrap(
            JSONSerialization.jsonObject(with: LiveProtocol.setupFrame(LiveSetup(model: "custom-live"))) as? [String: Any]
        )
        let overrideSetup = try XCTUnwrap(overrideFrame["setup"] as? [String: Any])
        XCTAssertEqual(overrideSetup["model"] as? String, "models/custom-live")
    }

    func testChangingLiveModelOverrideClearsFailureStreak() {
        let stats = LiveStats()
        stats.reset()
        for _ in 0..<LiveStats.failureLimit {
            stats.recordFallback(.neverOpened)
        }
        XCTAssertTrue(stats.shouldStopTrying)

        // Saving the same effective model leaves the suppression streak intact.
        settings.setLiveModelOverride("gemini-transcribe-live-1")
        XCTAssertTrue(stats.shouldStopTrying)

        // Changing to a different live model gives streaming a fresh attempt.
        settings.setLiveModelOverride("custom-live-2")
        XCTAssertFalse(stats.shouldStopTrying)
    }
}

final class DictionaryImportTests: XCTestCase {
    private let store = DictionaryStore()

    override func setUp() {
        UserDefaults.standard.removeObject(forKey: "dictionaryEntries")
    }

    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: "dictionaryEntries")
    }

    func testHeaderRowIsDropped() {
        XCTAssertEqual(store.importCSV("term,misspelling\nKubernetes,cooper netties"), 1)
        XCTAssertEqual(store.entries().map(\.term), ["Kubernetes"])
    }

    func testHeaderlessFirstRowStartingWithTermIsKept() {
        // "terminal" hasPrefix("term") — the old sniff ate this real entry.
        XCTAssertEqual(store.importCSV("terminal,termie\nKubernetes,"), 2)
        XCTAssertEqual(store.entries().map(\.term), ["terminal", "Kubernetes"])
    }

    func testImportDedupesAgainstExistingAndItself() {
        _ = store.add(term: "Gemini")
        let count = store.importCSV("gemini,\nGemini,\nVeo,\nveo,")
        XCTAssertEqual(count, 1)
        XCTAssertEqual(store.entries().map(\.term), ["Gemini", "Veo"])
    }

    func testCSVExportImportRoundTripsStarsAndAcceptsLegacyColumns() {
        _ = store.add(term: "Kubernetes", misspelling: "cooper netties", starred: true)
        _ = store.add(term: "Jot", misspelling: nil, starred: false)

        let exported = store.exportCSV()
        XCTAssertTrue(exported.hasPrefix("term,misspelling,starred\n"))

        UserDefaults.standard.removeObject(forKey: "dictionaryEntries")
        XCTAssertEqual(store.importCSV(exported), 2)

        let restored = Dictionary(uniqueKeysWithValues: store.entries().map { ($0.term, $0) })
        XCTAssertEqual(restored["Kubernetes"]?.misspelling, "cooper netties")
        XCTAssertEqual(restored["Kubernetes"]?.starred, true)
        XCTAssertNil(restored["Jot"]?.misspelling)
        XCTAssertEqual(restored["Jot"]?.starred, false)

        UserDefaults.standard.removeObject(forKey: "dictionaryEntries")
        let mixedCSV = """
        term,misspelling,starred
        Alpha,alfa,1
        Beta,,YES
        Gamma,,*
        Delta,,false
        Epsilon,ep
        Zeta
        """
        XCTAssertEqual(store.importCSV(mixedCSV), 6)
        let imported = Dictionary(uniqueKeysWithValues: store.entries().map { ($0.term, $0) })
        XCTAssertEqual(imported["Alpha"]?.starred, true)
        XCTAssertEqual(imported["Beta"]?.starred, true)
        XCTAssertEqual(imported["Gamma"]?.starred, true)
        XCTAssertEqual(imported["Delta"]?.starred, false)
        XCTAssertEqual(imported["Epsilon"]?.starred, false)
        XCTAssertEqual(imported["Epsilon"]?.misspelling, "ep")
        XCTAssertEqual(imported["Zeta"]?.starred, false)
        XCTAssertNil(imported["Zeta"]?.misspelling)
    }
}
