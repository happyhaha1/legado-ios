import Foundation
import SQLite3

/// Consistent SQLite snapshot/restore using the online backup API.
///
/// The live database is never copied at the file level: a WAL database copied
/// with `copyItem` can be torn. `sqlite3_backup` reads a consistent snapshot
/// from the source and writes the destination inside one transaction, so a
/// failed or cancelled restore leaves the destination unchanged.
enum SQLiteBackup {
    private static let busyRetryInterval: useconds_t = 10_000
    private static let maximumWait: TimeInterval = 15

    static func copy(from sourceURL: URL, to destinationURL: URL) throws {
        let fileManager = FileManager.default
        guard sourceURL.standardizedFileURL != destinationURL.standardizedFileURL else {
            throw BackupError.databaseFailure("源数据库与目标数据库相同")
        }
        guard fileManager.fileExists(atPath: sourceURL.path) else {
            throw BackupError.fileNotFound(sourceURL.path)
        }
        try fileManager.createDirectory(
            at: destinationURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        var source: OpaquePointer?
        var destination: OpaquePointer?
        let openFlags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(sourceURL.path, &source, openFlags, nil) == SQLITE_OK, let source else {
            let message = source.map { String(cString: sqlite3_errmsg($0)) } ?? "无法打开源数据库"
            if let source { sqlite3_close(source) }
            throw BackupError.databaseFailure(message)
        }
        defer { sqlite3_close(source) }
        sqlite3_busy_timeout(source, 5_000)

        let createFlags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(destinationURL.path, &destination, createFlags, nil) == SQLITE_OK, let destination else {
            let message = destination.map { String(cString: sqlite3_errmsg($0)) } ?? "无法打开目标数据库"
            if let destination { sqlite3_close(destination) }
            throw BackupError.databaseFailure(message)
        }
        defer { sqlite3_close(destination) }
        sqlite3_busy_timeout(destination, 5_000)

        guard let backup = sqlite3_backup_init(destination, "main", source, "main") else {
            throw BackupError.databaseFailure(String(cString: sqlite3_errmsg(destination)))
        }

        let deadline = Date().addingTimeInterval(maximumWait)
        var stepResult: Int32
        repeat {
            stepResult = sqlite3_backup_step(backup, -1)
            if stepResult == SQLITE_BUSY || stepResult == SQLITE_LOCKED {
                usleep(busyRetryInterval)
            }
        } while (stepResult == SQLITE_BUSY || stepResult == SQLITE_LOCKED) && Date() < deadline

        let finishResult = sqlite3_backup_finish(backup)
        guard finishResult == SQLITE_OK, stepResult == SQLITE_DONE else {
            let code = finishResult == SQLITE_OK ? stepResult : finishResult
            throw BackupError.databaseFailure("数据库快照失败（SQLite \(code)）：\(String(cString: sqlite3_errmsg(destination)))")
        }

        // Fold WAL pages back into the main file so a subsequent reader that
        // only has the main file (tests, exported diagnostics) sees the data.
        sqlite3_exec(destination, "PRAGMA wal_checkpoint(PASSIVE)", nil, nil, nil)
    }

    /// Runs a single statement against a database file. Used for the tiny
    /// `legacy_imports` bookkeeping that has no repository API.
    static func execute(_ sql: String, at url: URL) throws {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw BackupError.fileNotFound(url.path)
        }
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(url.path, &handle, flags, nil) == SQLITE_OK, let handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "无法打开数据库"
            if let handle { sqlite3_close(handle) }
            throw BackupError.databaseFailure(message)
        }
        defer { sqlite3_close(handle) }
        sqlite3_busy_timeout(handle, 5_000)
        var errorMessage: UnsafeMutablePointer<CChar>?
        let result = sqlite3_exec(handle, sql, nil, nil, &errorMessage)
        if result != SQLITE_OK {
            let message = errorMessage.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(handle))
            sqlite3_free(errorMessage)
            throw BackupError.databaseFailure(message)
        }
    }
}
