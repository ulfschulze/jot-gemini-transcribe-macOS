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

/// Queryable index over the session folders (which remain the source of truth —
/// meta.json per folder). The DB makes History fast to search and stats cheap.
public struct DictationRecord: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var folder: String
    public var startedAt: Date
    public var status: String
    public var targetAppName: String?
    public var targetAppBundleID: String?
    public var durationSeconds: Double?
    public var rawTranscript: String?
    public var cleanedTranscript: String?
    public var errorCode: String?
    public var errorMessage: String?
    public var pipelineSeconds: Double?

    public var displayText: String {
        cleanedTranscript ?? rawTranscript ?? ""
    }

    public var folderURL: URL {
        URL(fileURLWithPath: folder, isDirectory: true)
    }

    public init(meta: SessionMeta, folder: URL) {
        self.id = meta.id.uuidString
        self.folder = folder.path
        self.startedAt = meta.startedAt
        self.status = meta.status.rawValue
        self.targetAppName = meta.targetAppName
        self.targetAppBundleID = meta.targetAppBundleID
        self.durationSeconds = meta.audioDurationSeconds
        self.rawTranscript = meta.rawTranscript
        self.cleanedTranscript = meta.cleanedTranscript
        self.errorCode = meta.errorCode
        self.errorMessage = meta.errorMessage
        self.pipelineSeconds = meta.pipelineSeconds
    }

    fileprivate init(row: borrowing SQLiteRow, parseDate: (String) -> Date) {
        self.id = row.string(at: 0)
        self.folder = row.string(at: 1)
        self.startedAt = parseDate(row.string(at: 2))
        self.status = row.string(at: 3)
        self.targetAppName = row.optionalString(at: 4)
        self.targetAppBundleID = row.optionalString(at: 5)
        self.durationSeconds = row.optionalDouble(at: 6)
        self.rawTranscript = row.optionalString(at: 7)
        self.cleanedTranscript = row.optionalString(at: 8)
        self.errorCode = row.optionalString(at: 9)
        self.errorMessage = row.optionalString(at: 10)
        self.pipelineSeconds = row.optionalDouble(at: 11)
    }
}

public extension Notification.Name {
    /// Posted after any HistoryStore write so an open History pane refreshes as
    /// dictations land, retries drain, or rows are deleted — no polling.
    static let gtHistoryDidChange = Notification.Name("com.ulfschulze.jot.history-changed")
}

public final class HistoryStore: @unchecked Sendable {
    private static let selectColumns = """
        id, folder, startedAt, status, targetAppName, targetAppBundleID,
        durationSeconds, rawTranscript, cleanedTranscript, errorCode,
        errorMessage, pipelineSeconds
        """

    private static let visibleFilter = """
        (rawTranscript IS NOT NULL OR cleanedTranscript IS NOT NULL
         OR status IN ('failed','queuedForRetry')
         OR (status = 'cancelled' AND durationSeconds >= 10))
        AND status != 'silent'
        """

    private let dbQueue = DispatchQueue(label: "com.ulfschulze.jot.history.db")
    private let connection: SQLiteConnection
    private let dateFormatter: DateFormatter
    private let fallbackDateFormatter: DateFormatter

    private static func notifyChanged() {
        NotificationCenter.default.post(name: .gtHistoryDidChange, object: nil)
    }

    public init(databaseURL: URL) throws {
        try FileManager.default.createDirectory(
            at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        self.dateFormatter = Self.makeUTCFormatter("yyyy-MM-dd HH:mm:ss.SSS")
        self.fallbackDateFormatter = Self.makeUTCFormatter("yyyy-MM-dd HH:mm:ss")
        self.connection = try Self.openOrRecreate(at: databaseURL)
        try migrate()
    }

    private static func makeUTCFormatter(_ format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = format
        return formatter
    }

    /// A corrupt index must not disable history/recovery forever — the folders
    /// are the source of truth, so quarantine and rebuild (audit L6).
    private static func configure(_ db: SQLiteConnection) throws {
        // WAL + NORMAL: folders are the source of truth and reindex() rebuilds
        // the index from them, avoiding rollback-journal fsync stalls on launch.
        try db.execute("PRAGMA busy_timeout = 500")
        try db.execute("PRAGMA journal_mode = WAL")
        try db.execute("PRAGMA synchronous = NORMAL")
        _ = try db.query("PRAGMA schema_version") { $0.string(at: 0) }
    }

    private static func openOrRecreate(at databaseURL: URL) throws -> SQLiteConnection {
        do {
            let db = try SQLiteConnection(path: databaseURL.path)
            try configure(db)
            return db
        } catch let error as SQLiteError where error.isCorruption {
            Log.history.error("HistoryStore: corrupt index (\(error)) — quarantining and recreating")
            quarantineCorruptFiles(at: databaseURL)
            let db = try SQLiteConnection(path: databaseURL.path)
            try configure(db)
            return db
        }
    }

    private static func quarantineCorruptFiles(at databaseURL: URL) {
        let fm = FileManager.default
        let quarantine = databaseURL.deletingPathExtension()
            .appendingPathExtension("corrupt-\(Int(Date().timeIntervalSince1970)).sqlite")
        try? fm.moveItem(at: databaseURL, to: quarantine)
        // Move WAL/SHM alongside the main file so forensics survive and no stale
        // WAL replays onto the freshly created index.
        for suffix in ["-wal", "-shm"] {
            let source = URL(fileURLWithPath: databaseURL.path + suffix)
            let destination = URL(fileURLWithPath: quarantine.path + suffix)
            if fm.fileExists(atPath: source.path) {
                try? fm.moveItem(at: source, to: destination)
            }
        }
    }

    public static func standard() throws -> HistoryStore {
        try HistoryStore(databaseURL: FileLayout.appSupportRoot.appendingPathComponent("history.sqlite"))
    }

    private func migrate() throws {
        try dbQueue.sync {
            try connection.inTransaction {
                try connection.execute("""
                    CREATE TABLE IF NOT EXISTS dictation (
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
                        pipelineSeconds DOUBLE,
                        errorMessage TEXT
                    )
                    """)
                let columns = try connection.query("PRAGMA table_info(dictation)") { $0.string(at: 1) }
                if !columns.contains("errorMessage") {
                    try connection.execute("ALTER TABLE dictation ADD COLUMN errorMessage TEXT")
                }
                try connection.execute("CREATE INDEX IF NOT EXISTS dictation_on_startedAt ON dictation(startedAt)")
                try connection.execute("CREATE INDEX IF NOT EXISTS dictation_on_status ON dictation(status)")
                // Preserve GRDB migration markers so rolling back to an older build
                // does not fail trying to re-create existing tables or columns.
                try connection.execute("CREATE TABLE IF NOT EXISTS grdb_migrations (identifier TEXT NOT NULL PRIMARY KEY)")
                try connection.execute("""
                    INSERT OR IGNORE INTO grdb_migrations (identifier)
                    VALUES ('v1'), ('v2-errorMessage')
                    """)
            }
        }
    }

    // MARK: - Writes

    public func upsert(meta: SessionMeta, folder: URL) {
        let record = DictationRecord(meta: meta, folder: folder)
        do {
            try dbQueue.sync {
                try writeRecord(record)
            }
            Self.notifyChanged()
        } catch {
            Log.history.error("HistoryStore: upsert failed: \(error)")
        }
    }

    public func delete(id: String, removeFolder: Bool) {
        do {
            let record = try dbQueue.sync { () -> DictationRecord? in
                let existing = try fetchRecords(whereClause: "id = ?", bindings: [.text(id)], orderBy: "startedAt DESC", limit: 1).first
                try connection.run("DELETE FROM dictation WHERE id = ?", bindings: [.text(id)])
                return existing
            }
            if removeFolder, let record {
                try? FileManager.default.removeItem(at: record.folderURL)
            }
            Self.notifyChanged()
        } catch {
            Log.history.error("HistoryStore: delete failed: \(error)")
        }
    }

    public func deleteAll(removeFolders: Bool, sparing activeFolder: URL? = nil) {
        do {
            try dbQueue.sync {
                try connection.run("DELETE FROM dictation")
            }
            Self.notifyChanged()
        } catch {
            Log.history.error("HistoryStore: deleteAll failed: \(error)")
        }
        if removeFolders {
            removeAllRecordingFolders(sparing: activeFolder)
        }
    }

    private func removeAllRecordingFolders(sparing activeFolder: URL?) {
        // Sweep the DIRECTORY, not the query — the visible-records filter hides
        // cancelled sessions whose audio would otherwise survive (audit #5).
        // The live session's folder is spared (audit L7).
        let folders = (try? FileManager.default.contentsOfDirectory(
            at: FileLayout.recordingsRoot, includingPropertiesForKeys: nil
        )) ?? []
        for folder in folders where folder.hasDirectoryPath {
            if let activeFolder, folder.standardizedFileURL == activeFolder.standardizedFileURL {
                continue
            }
            try? FileManager.default.removeItem(at: folder)
        }
    }

    /// Rebuild the index from the folders on disk (launch reconciliation).
    /// Folders are the source of truth: rows whose folders vanished (external
    /// cleanup, Finder deletion) are pruned, never shown as ghosts.
    public func reindex(recordingsRoot: URL = FileLayout.recordingsRoot) {
        let folders = (try? FileManager.default.contentsOfDirectory(
            at: recordingsRoot, includingPropertiesForKeys: nil
        )) ?? []
        let diskRecords: [DictationRecord] = folders
            .filter(\.hasDirectoryPath)
            .compactMap { folder in
                SessionMeta.read(from: folder).map { DictationRecord(meta: $0, folder: folder) }
            }

        do {
            let changed = try dbQueue.sync { () throws -> Bool in
                let existing = try fetchRecords(whereClause: nil, bindings: [], orderBy: "startedAt DESC", limit: nil)
                let existingByID = Dictionary(uniqueKeysWithValues: existing.map { ($0.id, $0) })
                let toWrite = diskRecords.filter { record in
                    guard let current = existingByID[record.id] else { return true }
                    return !recordsMatch(current, record)
                }
                let orphans = existing.filter { !FileManager.default.fileExists(atPath: $0.folder) }
                guard !toWrite.isEmpty || !orphans.isEmpty else { return false }

                try connection.inTransaction {
                    for record in toWrite {
                        try writeRecord(record)
                    }
                    for orphan in orphans {
                        try connection.run("DELETE FROM dictation WHERE id = ?", bindings: [.text(orphan.id)])
                    }
                }
                if !orphans.isEmpty {
                    Log.history.info("reindex pruned \(orphans.count) orphaned row(s)")
                }
                return true
            }
            if changed {
                Self.notifyChanged()
            }
        } catch {
            Log.history.error("HistoryStore: reindex failed: \(error)")
        }
    }

    // MARK: - Reads

    public func records(matching query: String? = nil, limit: Int = 500) -> [DictationRecord] {
        // History shows transcripts, retryable failures, offline-queued items,
        // and recoverable long cancels (>= 10s); in-flight rows stay hidden so
        // launch recovery normalizes them via interruptedRecords().
        return (try? dbQueue.sync {
            if let query, !query.trimmingCharacters(in: .whitespaces).isEmpty {
                // Escape LIKE wildcards so "100%" finds "100%" (audit L28).
                let escaped = query
                    .replacingOccurrences(of: "\\", with: "\\\\")
                    .replacingOccurrences(of: "%", with: "\\%")
                    .replacingOccurrences(of: "_", with: "\\_")
                let pattern = "%\(escaped)%"
                return try fetchRecords(
                    whereClause: "(rawTranscript LIKE ? ESCAPE '\\' OR cleanedTranscript LIKE ? ESCAPE '\\' OR targetAppName LIKE ? ESCAPE '\\') AND \(Self.visibleFilter)",
                    bindings: [.text(pattern), .text(pattern), .text(pattern)],
                    orderBy: "startedAt DESC",
                    limit: limit
                )
            }
            return try fetchRecords(
                whereClause: Self.visibleFilter,
                bindings: [],
                orderBy: "startedAt DESC",
                limit: limit
            )
        }) ?? []
    }

    /// Every row id, visibility filter bypassed — test-only observability.
    func allIDsForTesting() -> [String] {
        (try? dbQueue.sync {
            try connection.query("SELECT id FROM dictation ORDER BY startedAt") { $0.string(at: 0) }
        }) ?? []
    }

    /// Sessions the RetryQueue should drain: offline-queued plus transient failures.
    public func retryableRecords() -> [DictationRecord] {
        (try? dbQueue.sync {
            try fetchRecords(
                whereClause: "status = ? OR (status = ? AND errorCode IN (?, ?, ?))",
                bindings: [
                    .text(SessionMeta.Status.queuedForRetry.rawValue),
                    .text(SessionMeta.Status.failed.rawValue),
                    .text("network"), .text("timeout"), .text("rate_limit"),
                ],
                orderBy: "startedAt ASC",
                limit: nil
            )
        }) ?? []
    }

    /// Non-terminal sessions found at launch = the app died mid-flight.
    public func interruptedRecords() -> [DictationRecord] {
        (try? dbQueue.sync {
            try fetchRecords(
                whereClause: "status IN (?, ?, ?)",
                bindings: [
                    .text(SessionMeta.Status.recording.rawValue),
                    .text(SessionMeta.Status.recorded.rawValue),
                    .text(SessionMeta.Status.transcribing.rawValue),
                ],
                orderBy: "startedAt DESC",
                limit: nil
            )
        }) ?? []
    }

    public struct Stats: Equatable, Sendable {
        public var totalWords: Int
        public var totalDictations: Int
        public var averageWPM: Int

        public init(totalWords: Int, totalDictations: Int, averageWPM: Int) {
            self.totalWords = totalWords
            self.totalDictations = totalDictations
            self.averageWPM = averageWPM
        }
    }

    public func stats() -> Stats {
        (try? dbQueue.sync {
            let rows = try connection.query("""
                SELECT cleanedTranscript, durationSeconds FROM dictation
                WHERE cleanedTranscript IS NOT NULL
                """) { ($0.string(at: 0), $0.optionalDouble(at: 1)) }
            var words = 0
            var timedWords = 0
            var speech = 0.0
            for (text, duration) in rows {
                let count = text.split(whereSeparator: \.isWhitespace).count
                words += count
                if let duration, duration > 0 {
                    timedWords += count
                    speech += duration
                }
            }
            let wpm = speech > 10 ? Int(Double(timedWords) / (speech / 60)) : 0
            return Stats(totalWords: words, totalDictations: rows.count, averageWPM: wpm)
        }) ?? Stats(totalWords: 0, totalDictations: 0, averageWPM: 0)
    }

    // MARK: - Internal helpers (called on dbQueue)

    private func writeRecord(_ record: DictationRecord) throws {
        try connection.run("""
            INSERT OR REPLACE INTO dictation (
                \(Self.selectColumns)
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, bindings: bindings(for: record))
    }

    private func recordsMatch(_ lhs: DictationRecord, _ rhs: DictationRecord) -> Bool {
        // SessionMeta.write encodes startedAt with ISO-8601 whole-second precision,
        // so tolerate sub-second timestamp differences (and symlinked folder paths
        // such as /var vs /private/var) to avoid rewriting unchanged rows on reindex.
        guard abs(lhs.startedAt.timeIntervalSince(rhs.startedAt)) < 1.0,
              lhs.folderURL.resolvingSymlinksInPath().path == rhs.folderURL.resolvingSymlinksInPath().path else {
            return false
        }
        var normalizedLHS = lhs
        var normalizedRHS = rhs
        normalizedLHS.startedAt = Date(timeIntervalSince1970: 0)
        normalizedRHS.startedAt = Date(timeIntervalSince1970: 0)
        normalizedLHS.folder = ""
        normalizedRHS.folder = ""
        return normalizedLHS == normalizedRHS
    }

    private func fetchRecords(
        whereClause: String?,
        bindings: [SQLiteValue],
        orderBy: String,
        limit: Int?
    ) throws -> [DictationRecord] {
        var sql = "SELECT \(Self.selectColumns) FROM dictation"
        if let whereClause { sql += " WHERE \(whereClause)" }
        sql += " ORDER BY \(orderBy)"
        var allBindings = bindings
        if let limit {
            sql += " LIMIT ?"
            allBindings.append(.int(Int64(limit)))
        }
        return try connection.query(sql, bindings: allBindings) { row in
            DictationRecord(row: row, parseDate: parseDate)
        }
    }

    private func bindings(for record: DictationRecord) -> [SQLiteValue] {
        [
            .text(record.id),
            .text(record.folder),
            .text(dateFormatter.string(from: record.startedAt)),
            .text(record.status),
            .optionalText(record.targetAppName),
            .optionalText(record.targetAppBundleID),
            .optionalDouble(record.durationSeconds),
            .optionalText(record.rawTranscript),
            .optionalText(record.cleanedTranscript),
            .optionalText(record.errorCode),
            .optionalText(record.errorMessage),
            .optionalDouble(record.pipelineSeconds),
        ]
    }

    private func parseDate(_ raw: String) -> Date {
        if let date = dateFormatter.date(from: raw) { return date }
        if let date = fallbackDateFormatter.date(from: raw) { return date }
        return Date(timeIntervalSince1970: 0)
    }
}
