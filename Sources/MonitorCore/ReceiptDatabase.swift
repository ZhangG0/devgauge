import Darwin
import Foundation
import SQLite3

struct NativeReceiptRow {
    let digest: Data
    let utcDay: String?
    let credited: Usage?
}

enum ReceiptDatabaseError: Error {
    case damaged
    case unsupportedSchema
    case database(Int32)
}

final class ReceiptDatabase {
    static let schemaVersion: Int32 = 1
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private var handle: OpaquePointer?
    private var db: OpaquePointer { handle! }
    private var lookupStatement: OpaquePointer?

    init(url: URL, create: Bool = false, readOnlySnapshot: Bool = false) throws {
        guard !create || !readOnlySnapshot else { throw ReceiptDatabaseError.damaged }
        if create {
            let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            close(fd)
        } else {
            _ = try LocalStore.stamp(at: url)
        }
        // SQLite checks every path component for symlinks. Resolve system aliases
        // such as /var without resolving the database filename itself.
        guard let parent = realpath(url.deletingLastPathComponent().path, nil) else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { free(parent) }
        let canonicalURL = URL(fileURLWithPath: String(cString: parent), isDirectory: true)
            .appendingPathComponent(url.lastPathComponent)
        var handle: OpaquePointer?
        let access = readOnlySnapshot ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE
        let code = sqlite3_open_v2(canonicalURL.path, &handle, access | SQLITE_OPEN_NOFOLLOW, nil)
        guard code == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            throw Self.error(code)
        }
        self.handle = handle
        sqlite3_busy_timeout(handle, 2_000)
        do {
            if readOnlySnapshot {
                try exec("PRAGMA query_only=ON; PRAGMA trusted_schema=OFF; BEGIN DEFERRED")
            }
            try validate(create: create, readOnlySnapshot: readOnlySnapshot)
        } catch {
            sqlite3_close(handle)
            self.handle = nil
            throw error
        }
    }

    private func validate(create: Bool, readOnlySnapshot: Bool) throws {
        if create {
            try exec("""
                CREATE TABLE usage_state(
                    id INTEGER PRIMARY KEY CHECK(id = 1),
                    revision TEXT NOT NULL,
                    payload BLOB NOT NULL
                );
                CREATE TABLE native_receipts(
                    request_key TEXT PRIMARY KEY CHECK(length(request_key) = 44),
                    digest BLOB NOT NULL CHECK(length(digest) = 32),
                    utc_day TEXT CHECK(utc_day IS NULL OR length(utc_day) = 10),
                    input INTEGER, output INTEGER, cached INTEGER, reasoning INTEGER,
                    CHECK (
                        (input IS NULL AND output IS NULL AND cached IS NULL AND reasoning IS NULL)
                        OR (utc_day IS NOT NULL AND input IS NOT NULL AND output IS NOT NULL
                            AND cached IS NOT NULL AND reasoning IS NOT NULL AND input >= 0 AND output >= 0
                            AND cached BETWEEN 0 AND input AND reasoning BETWEEN 0 AND output)
                    )
                ) WITHOUT ROWID;
                CREATE TABLE receipt_inventory(
                    id INTEGER PRIMARY KEY CHECK(id = 1),
                    receipt_count INTEGER NOT NULL CHECK(receipt_count >= 0)
                );
                INSERT INTO receipt_inventory VALUES(1, 0);
                CREATE TRIGGER increment_receipts AFTER INSERT ON native_receipts BEGIN
                    UPDATE receipt_inventory SET receipt_count = receipt_count + 1 WHERE id=1;
                END;
                CREATE TRIGGER decrement_receipts AFTER DELETE ON native_receipts BEGIN
                    UPDATE receipt_inventory SET receipt_count = receipt_count - 1 WHERE id=1;
                END;
                PRAGMA user_version=1;
                """)
            try installReceiptExportIndex()
        }
        let version = try withStatement("PRAGMA user_version") { statement in
            let code = sqlite3_step(statement)
            guard code == SQLITE_ROW else {
                throw code == SQLITE_DONE ? ReceiptDatabaseError.damaged : Self.error(code)
            }
            return sqlite3_column_int(statement, 0)
        }
        guard version == Self.schemaVersion else {
            if version == 0 { throw ReceiptDatabaseError.damaged }
            throw ReceiptDatabaseError.unsupportedSchema
        }
        if !readOnlySnapshot {
            try exec("PRAGMA trusted_schema=OFF; PRAGMA synchronous=FULL;")
        }
        // Validate the projection even when a refresh has no receipts to look up.
        try withStatement("SELECT digest, utc_day, input, output, cached, reasoning FROM native_receipts LIMIT 0") { statement in
            try finish(statement)
        }
    }

    deinit {
        if let lookupStatement { sqlite3_finalize(lookupStatement) }
        if let handle { sqlite3_close(handle) }
    }

    private static func error(_ code: Int32) -> ReceiptDatabaseError {
        switch code & 0xff {
        case SQLITE_CORRUPT, SQLITE_NOTADB, SQLITE_SCHEMA, SQLITE_ERROR: return .damaged
        default: return .database(code)
        }
    }

    private func exec(_ sql: String) throws {
        let code = sqlite3_exec(db, sql, nil, nil, nil)
        guard code == SQLITE_OK else { throw Self.error(code) }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        let code = sqlite3_prepare_v2(db, sql, -1, &statement, nil)
        guard code == SQLITE_OK, let statement else { throw Self.error(code) }
        return statement
    }

    private func withStatement<T>(_ sql: String, body: (OpaquePointer) throws -> T) throws -> T {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        return try body(statement)
    }

    private func bind(_ string: String?, at index: Int32, to statement: OpaquePointer) throws {
        let code = string.map { sqlite3_bind_text(statement, index, $0, -1, Self.transient) }
            ?? sqlite3_bind_null(statement, index)
        guard code == SQLITE_OK else { throw Self.error(code) }
    }

    private func bind(_ integer: Int64?, at index: Int32, to statement: OpaquePointer) throws {
        let code = integer.map { sqlite3_bind_int64(statement, index, $0) }
            ?? sqlite3_bind_null(statement, index)
        guard code == SQLITE_OK else { throw Self.error(code) }
    }

    private func bind(_ blob: Data, at index: Int32, to statement: OpaquePointer) throws {
        guard blob.count <= Int32.max else { throw ReceiptDatabaseError.database(SQLITE_TOOBIG) }
        let code = blob.withUnsafeBytes {
            sqlite3_bind_blob(statement, index, $0.baseAddress, Int32($0.count), Self.transient)
        }
        guard code == SQLITE_OK else { throw Self.error(code) }
    }

    private func blob(_ statement: OpaquePointer, column: Int32) throws -> Data {
        guard let start = sqlite3_column_blob(statement, column) else { throw ReceiptDatabaseError.damaged }
        return Data(bytes: start, count: Int(sqlite3_column_bytes(statement, column)))
    }

    private func finish(_ statement: OpaquePointer) throws {
        let code = sqlite3_step(statement)
        guard code == SQLITE_DONE else { throw Self.error(code) }
    }

    func begin() throws { try exec("BEGIN IMMEDIATE") }
    func commit() throws { try exec("COMMIT") }
    func rollback() { try? exec("ROLLBACK") }
    func clearReceipts() throws { try exec("DELETE FROM native_receipts") }

    func state() throws -> (revision: UInt64, payload: Data, receiptCount: Int64) {
        try withStatement("""
            SELECT state.revision, state.payload, inventory.receipt_count
            FROM usage_state AS state CROSS JOIN receipt_inventory AS inventory
            WHERE state.id=1 AND inventory.id=1
            """) { statement in
            let code = sqlite3_step(statement)
            guard code == SQLITE_ROW else {
                throw code == SQLITE_DONE ? ReceiptDatabaseError.damaged : Self.error(code)
            }
            guard let raw = sqlite3_column_text(statement, 0), let revision = UInt64(String(cString: raw)),
                  sqlite3_column_type(statement, 2) == SQLITE_INTEGER else {
                throw ReceiptDatabaseError.damaged
            }
            let count = sqlite3_column_int64(statement, 2)
            guard count >= 0 else { throw ReceiptDatabaseError.damaged }
            return (revision, try blob(statement, column: 1), count)
        }
    }

    func writeState(revision: UInt64, payload: Data) throws {
        try withStatement("INSERT OR REPLACE INTO usage_state(id, revision, payload) VALUES(1, ?, ?)") { statement in
            try bind(String(revision), at: 1, to: statement)
            try bind(payload, at: 2, to: statement)
            try finish(statement)
        }
    }

    func receiptCount() throws -> Int64 {
        try withStatement("SELECT receipt_count FROM receipt_inventory WHERE id=1") { statement in
            let code = sqlite3_step(statement)
            guard code == SQLITE_ROW, sqlite3_column_type(statement, 0) == SQLITE_INTEGER else {
                throw code == SQLITE_DONE || code == SQLITE_ROW ? ReceiptDatabaseError.damaged : Self.error(code)
            }
            let count = sqlite3_column_int64(statement, 0)
            guard count >= 0 else { throw ReceiptDatabaseError.damaged }
            return count
        }
    }

    func digest(for request: String) throws -> Data? {
        let statement: OpaquePointer
        if let lookupStatement {
            statement = lookupStatement
        } else {
            statement = try prepare("SELECT digest FROM native_receipts WHERE request_key=?")
            lookupStatement = statement
        }
        defer {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
        }
        try bind(request, at: 1, to: statement)
        switch sqlite3_step(statement) {
        case SQLITE_DONE: return nil
        case SQLITE_ROW:
            let digest = try blob(statement, column: 0)
            guard digest.count == 32 else { throw ReceiptDatabaseError.damaged }
            return digest
        case let code: throw Self.error(code)
        }
    }

    func insert(_ receipts: [String: NativeReceiptRow]) throws {
        guard !receipts.isEmpty else { return }
        try withStatement("""
            INSERT INTO native_receipts(request_key, digest, utc_day, input, output, cached, reasoning)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            """) { statement in
            for (key, receipt) in receipts {
                try bind(key, at: 1, to: statement)
                try bind(receipt.digest, at: 2, to: statement)
                try bind(receipt.utcDay, at: 3, to: statement)
                try bind(receipt.credited?.input, at: 4, to: statement)
                try bind(receipt.credited?.output, at: 5, to: statement)
                try bind(receipt.credited?.cached, at: 6, to: statement)
                try bind(receipt.credited?.reasoning, at: 7, to: statement)
                try finish(statement)
                sqlite3_reset(statement)
                sqlite3_clear_bindings(statement)
            }
        }
    }

    struct ExportRows {
        var receipts: [String: [UsageReceiptExport.Receipt]] = [:]
        var limitedDays: Set<String> = []
        var scanLimited = false
    }

    private final class ExportScanBudget {
        var remaining: Int
        init(_ remaining: Int) { self.remaining = remaining }
    }

    private static let receiptExportIndex = "native_receipts_credited_day_key"

    /// An additive index supported by both indexed and original schema v1 databases.
    func installReceiptExportIndex() throws {
        try exec("""
            CREATE INDEX IF NOT EXISTS \(Self.receiptExportIndex)
            ON native_receipts(utc_day, request_key)
            WHERE input IS NOT NULL
            """)
    }

    private func hasReceiptExportIndex() throws -> Bool {
        try withStatement("""
            SELECT 1 FROM sqlite_schema WHERE type='index' AND tbl_name='native_receipts' AND name=?
            """) { statement in
            try bind(Self.receiptExportIndex, at: 1, to: statement)
            switch sqlite3_step(statement) {
            case SQLITE_ROW: return true
            case SQLITE_DONE: return false
            case let code: throw Self.error(code)
            }
        }
    }

    static var indexedReceiptExportQuery: String {
        """
        SELECT utc_day, request_key, input, output, cached, reasoning
        FROM native_receipts INDEXED BY \(receiptExportIndex)
        WHERE utc_day = ? AND input IS NOT NULL
        ORDER BY request_key
        LIMIT ?
        """
    }

    func readExportRows(days: [String], maximumPerDay: Int, scanIntervals: Int = 4_096) throws -> ExportRows {
        guard sqlite3_db_readonly(db, "main") == 1, let first = days.first, let last = days.last,
              days.count <= 31, (1...4_096).contains(maximumPerDay), scanIntervals > 0 else {
            throw ReceiptDatabaseError.damaged
        }
        let indexed = try hasReceiptExportIndex()
        let budget = ExportScanBudget(scanIntervals)
        sqlite3_progress_handler(db, 4_096, { pointer in
            guard let pointer else { return 1 }
            let budget = Unmanaged<ExportScanBudget>.fromOpaque(pointer).takeUnretainedValue()
            budget.remaining -= 1
            return budget.remaining <= 0 ? 1 : 0
        }, Unmanaged.passUnretained(budget).toOpaque())
        defer {
            sqlite3_progress_handler(db, 0, nil, nil)
            withExtendedLifetime(budget) {}
        }

        var result = ExportRows()
        if indexed {
            // One ordered seek per day, plus a single row to detect a truncated slice.
            try withStatement(Self.indexedReceiptExportQuery) { statement in
                for day in days {
                    try bind(day, at: 1, to: statement)
                    try bind(Int64(maximumPerDay + 1), at: 2, to: statement)
                    try collectExportRows(statement, days: [day], maximumPerDay: maximumPerDay, into: &result)
                    if result.scanLimited { break }
                    sqlite3_reset(statement)
                    sqlite3_clear_bindings(statement)
                }
            }
        } else {
            // Before the next writer refresh, an original v1 database is still readable.
            try withStatement("""
                SELECT utc_day, request_key, input, output, cached, reasoning
                FROM native_receipts
                WHERE utc_day >= ? AND utc_day <= ? AND input IS NOT NULL
                ORDER BY request_key
                """) { statement in
                try bind(first, at: 1, to: statement)
                try bind(last, at: 2, to: statement)
                try collectExportRows(statement, days: Set(days), maximumPerDay: maximumPerDay, into: &result)
            }
        }
        return result
    }

    private func collectExportRows(_ statement: OpaquePointer, days: Set<String>, maximumPerDay: Int,
                                   into result: inout ExportRows) throws {
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_DONE:
                return
            case SQLITE_INTERRUPT:
                result.scanLimited = true
                return
            case SQLITE_ROW:
                guard let day = exportText(statement, column: 0, count: 10), days.contains(day) else {
                    throw ReceiptDatabaseError.damaged
                }
                if (result.receipts[day]?.count ?? 0) >= maximumPerDay {
                    result.limitedDays.insert(day)
                    continue
                }
                guard let key = exportText(statement, column: 1, count: 44),
                      let id = Data(base64Encoded: key), id.count == 32, id.base64EncodedString() == key,
                      (2...5).allSatisfy({ sqlite3_column_type(statement, $0) == SQLITE_INTEGER }) else {
                    throw ReceiptDatabaseError.damaged
                }
                let input = sqlite3_column_int64(statement, 2)
                let output = sqlite3_column_int64(statement, 3)
                let cached = sqlite3_column_int64(statement, 4)
                let reasoning = sqlite3_column_int64(statement, 5)
                guard (0...1_000_000_000_000).contains(input), (0...1_000_000_000_000).contains(output),
                      (0...input).contains(cached), (0...output).contains(reasoning) else {
                    throw ReceiptDatabaseError.damaged
                }
                result.receipts[day, default: []].append(.init(
                    id: id, utcDay: day,
                    amounts: .init(input: input, output: output, cached: cached, reasoning: reasoning)
                ))
            case let code:
                throw Self.error(code)
            }
        }
    }

    private func exportText(_ statement: OpaquePointer, column: Int32, count: Int) -> String? {
        guard sqlite3_column_type(statement, column) == SQLITE_TEXT,
              sqlite3_column_bytes(statement, column) == count,
              let bytes = sqlite3_column_text(statement, column) else { return nil }
        return String(bytes: UnsafeBufferPointer(start: bytes, count: count), encoding: .utf8)
    }

    func copyContents(to target: ReceiptDatabase) throws {
        guard let backup = sqlite3_backup_init(target.db, "main", db, "main") else {
            throw Self.error(sqlite3_errcode(target.db))
        }
        let step = sqlite3_backup_step(backup, -1)
        let finish = sqlite3_backup_finish(backup)
        guard step == SQLITE_DONE else { throw Self.error(step) }
        guard finish == SQLITE_OK else { throw Self.error(finish) }
    }
}

/// Holds both SQL transactions open only while a refresh has changes to commit.
final class NativeReceiptBatch {
    private let primary: ReceiptDatabase
    private let mirror: ReceiptDatabase
    private var started = false

    init(primary: ReceiptDatabase, mirror: ReceiptDatabase) {
        self.primary = primary
        self.mirror = mirror
    }

    deinit {
        primary.rollback()
        mirror.rollback()
    }

    private func begin() throws {
        guard !started else { return }
        try primary.begin()
        try mirror.begin()
        started = true
    }

    func digest(for request: String) throws -> Data? { try primary.digest(for: request) }

    func receiptCount() throws -> Int64 {
        let count = try primary.receiptCount()
        guard count == (try mirror.receiptCount()) else { throw ReceiptDatabaseError.damaged }
        return count
    }

    func stage(_ receipts: [String: NativeReceiptRow]) throws {
        guard !receipts.isEmpty else { return }
        try begin()
        try primary.insert(receipts)
        try mirror.insert(receipts)
    }

    func clear() throws {
        try begin()
        try primary.clearReceipts()
        try mirror.clearReceipts()
    }

    func commit(revision: UInt64, payload: Data) throws {
        try begin()
        try primary.writeState(revision: revision, payload: payload)
        try mirror.writeState(revision: revision, payload: payload)
        // A process or power failure here leaves one independently complete newer copy.
        try mirror.commit()
        try primary.commit()
    }
}
