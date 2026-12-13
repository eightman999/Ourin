import CryptoKit
import Darwin
import Foundation
import SQLite3

/// One private temporary database per ghost with overflow. On Apple SQLite,
/// opening "" can leave the whole database in memory despite a cache limit.
/// Use a disk-backed file and encrypt the suffix before SQLite sees it. The
/// per-session key never goes on disk, even if the process is killed.
final class BacklogTextStore {
    let fileURL: URL
    private let lock = NSLock()
    private var connection: OpaquePointer?
    private var key: SymmetricKey?

    init?() {
        let directory = FileManager.default.temporaryDirectory
        var template = Array(directory.appendingPathComponent("Ourin-Backlog.XXXXXX").path.utf8CString)
        let fd = mkstemp(&template)
        guard fd >= 0 else { return nil }
        let path = template.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        // mkstemp creates a unique owner-only file. Close before SQLite starts
        // taking advisory locks, since closing an unrelated fd can drop them.
        Darwin.close(fd)
        fileURL = URL(fileURLWithPath: path)
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_PRIVATECACHE
        guard sqlite3_open_v2(path, &db, flags, nil) == SQLITE_OK, let db else {
            sqlite3_close(db)
            unlink(path)
            return nil
        }
        let schema = """
        PRAGMA cache_size = -64;
        PRAGMA secure_delete = ON;
        CREATE TABLE overflow (id INTEGER PRIMARY KEY, body BLOB NOT NULL);
        """
        guard sqlite3_exec(db, schema, nil, nil, nil) == SQLITE_OK else {
            sqlite3_close(db)
            unlink(path)
            return nil
        }
        connection = db
        key = SymmetricKey(size: .bits256)
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        guard let connection else { return }
        key = nil
        sqlite3_close_v2(connection)
        self.connection = nil
        unlink(fileURL.path)
    }

    deinit { close() }

    func save(_ suffix: Substring) -> BacklogOverflow? {
        guard !suffix.isEmpty else { return nil }
        lock.lock()
        defer { lock.unlock() }
        guard let db = connection, let key,
              let sealed = try? AES.GCM.seal(Data(suffix.utf8), using: key),
              let bytes = sealed.combined else { return nil }
        return bytes.withUnsafeBytes { raw -> BacklogOverflow? in
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            // SQLITE_STATIC is safe because the statement is finalized inside
            // withUnsafeBytes. A blob preserves NUL and exact Unicode encoding.
            guard sqlite3_prepare_v2(db, "INSERT INTO overflow(body) VALUES(?)", -1, &statement, nil) == SQLITE_OK,
                  sqlite3_bind_blob64(statement, 1, raw.baseAddress, UInt64(raw.count), nil) == SQLITE_OK,
                  sqlite3_step(statement) == SQLITE_DONE else { return nil }
            let row = sqlite3_last_insert_rowid(db)
            // A late failure flushing a small temporary database must not drop
            // text. The caller still has the full string for the memory fallback.
            guard sqlite3_db_cacheflush(db) == SQLITE_OK else {
                delete(row, from: db)
                return nil
            }
            sqlite3_db_release_memory(db)
            return BacklogOverflow(store: self, row: row)
        }
    }

    fileprivate func read(_ row: Int64) -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard let db = connection, let key else { return nil }
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, "SELECT body FROM overflow WHERE id = ?", -1, &statement, nil) == SQLITE_OK,
              sqlite3_bind_int64(statement, 1, row) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_ROW,
              let pointer = sqlite3_column_blob(statement, 0) else { return nil }
        let bytes = Data(bytes: pointer, count: Int(sqlite3_column_bytes(statement, 0)))
        guard let sealed = try? AES.GCM.SealedBox(combined: bytes),
              let plaintext = try? AES.GCM.open(sealed, using: key) else { return nil }
        return String(decoding: plaintext, as: UTF8.self)
    }

    fileprivate func remove(_ row: Int64) {
        lock.lock()
        defer { lock.unlock() }
        if let db = connection { delete(row, from: db) }
    }

    private func delete(_ row: Int64, from db: OpaquePointer) {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, "DELETE FROM overflow WHERE id = ?", -1, &statement, nil) == SQLITE_OK,
              sqlite3_bind_int64(statement, 1, row) == SQLITE_OK else { return }
        sqlite3_step(statement)
    }
}

/// Copies of an entry share a row. Dropping the last entry releases its row,
/// and dropping the last overflow closes the entire temporary database.
final class BacklogOverflow {
    let store: BacklogTextStore
    private let row: Int64

    fileprivate init(store: BacklogTextStore, row: Int64) {
        self.store = store
        self.row = row
    }

    var text: String? { store.read(row) }
    deinit { store.remove(row) }
}
