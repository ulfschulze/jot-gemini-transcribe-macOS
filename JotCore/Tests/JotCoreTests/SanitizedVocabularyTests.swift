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

final class SanitizedVocabularyTests: XCTestCase {
    private let store = DictionaryStore()

    override func setUp() { UserDefaults.standard.removeObject(forKey: "dictionaryEntries") }
    override func tearDown() { UserDefaults.standard.removeObject(forKey: "dictionaryEntries") }

    func testStripsNewlinesAndCapsLength() {
        _ = store.add(term: "Kuber\nnetes", misspelling: nil)
        _ = store.add(term: String(repeating: "x", count: 80), misspelling: nil)
        let vocabulary = store.sanitizedVocabulary()
        XCTAssertFalse(vocabulary.contains { $0.contains("\n") })
        XCTAssertTrue(vocabulary.allSatisfy { $0.count <= 60 })
    }

    func testByteCeilingKeepsStarredTerms() {
        for index in 0..<60 { _ = store.add(term: "term-number-\(index)", misspelling: nil) }
        _ = store.add(term: "Kubernetes", misspelling: nil)
        if let starred = store.entries().first(where: { $0.term == "Kubernetes" }) {
            store.toggleStar(id: starred.id)
        }
        let vocabulary = store.sanitizedVocabulary(maxBytes: 60)
        XCTAssertTrue(vocabulary.contains("Kubernetes"), "starred terms must survive the trim")
        XCTAssertLessThanOrEqual(vocabulary.joined(separator: ", ").utf8.count, 60)
    }

    func testCarriesOnlyCorrectTermsNeverMisspellings() {
        _ = store.add(term: "Kubernetes", misspelling: "cooper netties")
        let vocabulary = store.sanitizedVocabulary()
        XCTAssertTrue(vocabulary.contains("Kubernetes"))
        XCTAssertFalse(vocabulary.contains("cooper netties"))
    }

    func testTranscriptionVocabularyScalesTo1000AndRespectsByteCap() {
        var entries = (0..<1_050).map {
            DictionaryEntry(term: String(format: "custom-term-%04d-vocab", $0))
        }
        entries[0].starred = true
        store.save(entries)

        let vocabulary = store.sanitizedVocabulary()
        XCTAssertEqual(vocabulary.count, DictionaryStore.transcriptionVocabularyLimit)
        XCTAssertEqual(vocabulary.first, "custom-term-0000-vocab")
        let joinedBytes = vocabulary.joined(separator: ", ").utf8.count
        XCTAssertGreaterThan(joinedBytes, 2_048)
        XCTAssertLessThanOrEqual(joinedBytes, DictionaryStore.transcriptionVocabularyMaxBytes)

        var longEntries = (0..<1_000).map {
            DictionaryEntry(term: String(format: "long-vocabulary-entry-%04d-abcdefghijklmnopqrstuv", $0))
        }
        longEntries[0].starred = true
        store.save(longEntries)
        let trimmed = store.sanitizedVocabulary()
        XCTAssertEqual(trimmed.first, longEntries[0].term)
        XCTAssertLessThan(trimmed.count, 1_000)
        XCTAssertLessThanOrEqual(trimmed.joined(separator: ", ").utf8.count,
                                 DictionaryStore.transcriptionVocabularyMaxBytes)
    }
}
