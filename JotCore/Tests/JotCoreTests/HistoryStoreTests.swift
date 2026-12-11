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

import SQLite3
import XCTest
@testable import JotCore

final class HistoryStoreTests: XCTestCase {
    private var root: URL!
    private var store: HistoryStore!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("HistoryStoreTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("recordings", isDirectory: true),
            withIntermediateDirectories: true
        )
        store = try HistoryStore(databaseURL: root.appendingPathComponent("history.sqlite"))
    }

    override func tearDownWithError() throws {
        store = nil
        try? FileManager.default.removeItem(at: root)
    }

    private func makeSession(
        status: SessionMeta.Status,
        transcript: String?,
        onDisk: Bool,
        startedAt: Date = Date(),
        duration: Double? = nil,
        errorCode: String? = nil
    ) throws -> SessionMeta {
        var meta = SessionMeta(id: UUID(), startedAt: startedAt, status: status)
        meta.rawTranscript = transcript
        meta.cleanedTranscript = transcript
        meta.audioDurationSeconds = duration
        meta.errorCode = errorCode
        let folder = root
            .appendingPathComponent("recordings", isDirectory: true)
            .appendingPathComponent(meta.id.uuidString, isDirectory: true)
        if onDisk {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            meta.write(to: folder)
        }
        store.upsert(meta: meta, folder: folder)
        return meta
    }

    /// Rows whose folders vanished must be pruned even when the visibility
    /// filter hides them (silent / short-cancelled) — otherwise they linger as
    /// invisible ghosts forever and the DB stops mirroring the disk.
    func testReindexPrunesInvisibleOrphans() throws {
        let recordings = root.appendingPathComponent("recordings", isDirectory: true)
        _ = try makeSession(status: .silent, transcript: nil, onDisk: false)
        _ = try makeSession(status: .cancelled, transcript: nil, onDisk: false)
        let keptVisible = try makeSession(status: .inserted, transcript: "hello there", onDisk: true)
        let keptInvisible = try makeSession(status: .silent, transcript: nil, onDisk: true)

        store.reindex(recordingsRoot: recordings)

        let remaining = Set(store.allIDsForTesting())
        XCTAssertEqual(remaining, [keptVisible.id.uuidString, keptInvisible.id.uuidString])
    }

    func testReindexKeepsRowsWithFoldersAndSkipsUnchangedNotification() throws {
        let recordings = root.appendingPathComponent("recordings", isDirectory: true)
        let kept = try makeSession(status: .inserted, transcript: "still here", onDisk: true)

        var notifications = 0
        let token = NotificationCenter.default.addObserver(
            forName: .gtHistoryDidChange, object: nil, queue: nil
        ) { _ in notifications += 1 }
        defer { NotificationCenter.default.removeObserver(token) }

        store.reindex(recordingsRoot: recordings)
        XCTAssertEqual(store.allIDsForTesting(), [kept.id.uuidString])
        XCTAssertEqual(notifications, 0, "unchanged reindex must not rewrite or notify")
    }

    func testUpsertRoundTripsAllFieldsIncludingEmbeddedNUL() throws {
        let startedAt = Date(timeIntervalSince1970: 1_765_450_629.336)
        let id = UUID()
        let folder = root.appendingPathComponent("recordings/\(id.uuidString)", isDirectory: true)

        var meta = SessionMeta(id: id, startedAt: startedAt, status: .failed)
        meta.targetAppName = "Ghostty"
        meta.targetAppBundleID = "com.mitchellh.ghostty"
        meta.audioDurationSeconds = 12.5
        meta.rawTranscript = "left\0right tail"
        meta.cleanedTranscript = "left\0right tail"
        meta.errorCode = "network"
        meta.errorMessage = "offline"
        meta.pipelineSeconds = 0.42
        store.upsert(meta: meta, folder: folder)

        let loaded = try XCTUnwrap(store.records().first)
        XCTAssertEqual(loaded.id, id.uuidString)
        XCTAssertEqual(loaded.folder, folder.path)
        XCTAssertEqual(loaded.startedAt.timeIntervalSince1970, startedAt.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertEqual(loaded.status, "failed")
        XCTAssertEqual(loaded.targetAppName, "Ghostty")
        XCTAssertEqual(loaded.targetAppBundleID, "com.mitchellh.ghostty")
        XCTAssertEqual(loaded.durationSeconds, 12.5)
        XCTAssertEqual(loaded.rawTranscript, "left\0right tail")
        XCTAssertEqual(loaded.cleanedTranscript, "left\0right tail")
        XCTAssertEqual(loaded.errorCode, "network")
        XCTAssertEqual(loaded.errorMessage, "offline")
        XCTAssertEqual(loaded.pipelineSeconds, 0.42)
        XCTAssertEqual(store.stats().totalWords, 2)

        meta.status = .inserted
        meta.errorCode = nil
        meta.errorMessage = nil
        store.upsert(meta: meta, folder: folder)

        let updated = store.records()
        XCTAssertEqual(updated.count, 1)
        XCTAssertEqual(updated[0].status, "inserted")
        XCTAssertNil(updated[0].errorCode)
        XCTAssertNil(updated[0].errorMessage)
    }

    func testVisibilityFilterAndEscapedSearch() throws {
        let base = Date(timeIntervalSince1970: 1_765_450_000)
        _ = try makeSession(status: .silent, transcript: nil, onDisk: false, startedAt: base)
        _ = try makeSession(status: .cancelled, transcript: nil, onDisk: false, startedAt: base.addingTimeInterval(1), duration: 4)
        _ = try makeSession(status: .recording, transcript: nil, onDisk: false, startedAt: base.addingTimeInterval(2))
        let longCancel = try makeSession(status: .cancelled, transcript: nil, onDisk: false, startedAt: base.addingTimeInterval(3), duration: 12)
        let pct = try makeSession(status: .inserted, transcript: "Save 100% now", onDisk: false, startedAt: base.addingTimeInterval(4))
        let plain = try makeSession(status: .inserted, transcript: "Save 1000 now", onDisk: false, startedAt: base.addingTimeInterval(5))

        let visibleIDs = store.records().map(\.id)
        XCTAssertEqual(visibleIDs, [plain.id.uuidString, pct.id.uuidString, longCancel.id.uuidString])

        let matches = store.records(matching: "100%")
        XCTAssertEqual(matches.map(\.id), [pct.id.uuidString])
    }

    func testRetryableInterruptedDeleteAndStats() throws {
        let base = Date(timeIntervalSince1970: 1_765_450_000)
        let queued = try makeSession(status: .queuedForRetry, transcript: nil, onDisk: false, startedAt: base)
        let netFail = try makeSession(status: .failed, transcript: nil, onDisk: false, startedAt: base.addingTimeInterval(1), errorCode: "network")
        _ = try makeSession(status: .failed, transcript: nil, onDisk: false, startedAt: base.addingTimeInterval(2), errorCode: "auth")
        let inFlight = try makeSession(status: .transcribing, transcript: nil, onDisk: false, startedAt: base.addingTimeInterval(3))
        let spoken = try makeSession(status: .inserted, transcript: "one two\nthree four five six", onDisk: true, startedAt: base.addingTimeInterval(4), duration: 12)

        XCTAssertEqual(store.retryableRecords().map(\.id), [queued.id.uuidString, netFail.id.uuidString])
        XCTAssertEqual(store.interruptedRecords().map(\.id), [inFlight.id.uuidString])

        let stats = store.stats()
        XCTAssertEqual(stats.totalDictations, 1)
        XCTAssertEqual(stats.totalWords, 6)
        XCTAssertEqual(stats.averageWPM, 30)

        let spokenFolder = root.appendingPathComponent("recordings/\(spoken.id.uuidString)", isDirectory: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: spokenFolder.path))
        store.delete(id: spoken.id.uuidString, removeFolder: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: spokenFolder.path))
        XCTAssertEqual(store.stats().totalDictations, 0)
    }

    func testFreshAndMigratedDatabasesRecordGRDBMigrationMarkers() throws {
        let freshURL = root.appendingPathComponent("fresh.sqlite")
        _ = try HistoryStore(databaseURL: freshURL)
        XCTAssertEqual(try migrationMarkers(at: freshURL), ["v1", "v2-errorMessage"])

        let legacyURL = root.appendingPathComponent("legacy-v1.sqlite")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(legacyURL.path, &db), SQLITE_OK)
        let setupSQL = """
            CREATE TABLE grdb_migrations (identifier TEXT NOT NULL PRIMARY KEY);
            INSERT INTO grdb_migrations (identifier) VALUES ('v1');
            CREATE TABLE dictation (
                id TEXT PRIMARY KEY NOT NULL,
                folder TEXT NOT NULL,
                startedAt DATETIME NOT NULL,
                status TEXT NOT NULL,
                targetAppName TEXT,
                targetAppBundleID TEXT,
                durationSeconds DOUBLE,
                rawTranscript TEXT,
                cleanedTranscript TEXT,
                errorCode TEXT,
                pipelineSeconds DOUBLE
            );
            INSERT INTO dictation (id, folder, startedAt, status, cleanedTranscript, pipelineSeconds)
            VALUES ('legacy-1', '/tmp/legacy-1', '2026-12-11 11:38:17.752', 'inserted', 'hello legacy', 0.35);
            """
        XCTAssertEqual(sqlite3_exec(db, setupSQL, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)

        let migrated = try HistoryStore(databaseURL: legacyURL)
        let rows = migrated.records()
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].id, "legacy-1")
        XCTAssertEqual(rows[0].cleanedTranscript, "hello legacy")
        XCTAssertEqual(rows[0].pipelineSeconds, 0.35)
        XCTAssertNil(rows[0].errorMessage)
        XCTAssertEqual(try migrationMarkers(at: legacyURL), ["v1", "v2-errorMessage"])
    }

    func testQuarantinesCorruptDatabaseAndMovesWALSidecar() throws {
        let corruptURL = root.appendingPathComponent("corrupt.sqlite")
        try Data("not a valid sqlite file".utf8).write(to: corruptURL)
        try Data("wal bytes".utf8).write(to: URL(fileURLWithPath: corruptURL.path + "-wal"))

        let recovered = try HistoryStore(databaseURL: corruptURL)
        XCTAssertTrue(recovered.records().isEmpty)

        let files = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertTrue(files.contains { $0.contains("corrupt-") && $0.hasSuffix(".sqlite") })
        XCTAssertTrue(files.contains { $0.contains("corrupt-") && $0.hasSuffix(".sqlite-wal") })
    }

    func testLockedDatabaseThrowsInsteadOfQuarantining() throws {
        let lockedURL = root.appendingPathComponent("locked.sqlite")
        let initial = try HistoryStore(databaseURL: lockedURL)
        let meta = SessionMeta(id: UUID(), startedAt: Date(), status: .inserted)
        initial.upsert(meta: meta, folder: root.appendingPathComponent("recordings/\(meta.id.uuidString)"))

        // Hold an exclusive lock on a second connection so PRAGMA journal_mode = WAL gets SQLITE_BUSY.
        let holder = try SQLiteConnection(path: lockedURL.path)
        try holder.execute("BEGIN EXCLUSIVE")
        defer { try? holder.execute("ROLLBACK") }

        XCTAssertThrowsError(try HistoryStore(databaseURL: lockedURL))
        let files = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertFalse(files.contains { $0.contains("corrupt-") }, "a locked DB must never be quarantined")
    }

    private func migrationMarkers(at url: URL) throws -> [String] {
        let conn = try SQLiteConnection(path: url.path)
        return try conn.query("SELECT identifier FROM grdb_migrations ORDER BY identifier") { $0.string(at: 0) }
    }
}
