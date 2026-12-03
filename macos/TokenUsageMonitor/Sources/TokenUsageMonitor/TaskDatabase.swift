import Darwin
import Foundation
import SQLite3

struct FileStamp: Equatable {
    let device: dev_t
    let inode: ino_t
    let length: off_t
    let seconds: Int
    let nanos: Int

    init?(_ path: String) {
        var info = stat()
        guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        device = info.st_dev
        inode = info.st_ino
        length = info.st_size
        seconds = info.st_mtimespec.tv_sec
        nanos = info.st_mtimespec.tv_nsec
    }
}

// Confined to taskWorker. SQLite's data_version observes committed WAL transactions.
final class TaskDatabase {
    struct Rows {
        var tasks: [TaskUsageRecord] = []
        var paths: [String: String] = [:]
    }

    private var db: OpaquePointer?
    private var identity: FileStamp?
    private var openedPath: String?
    private var version: Int64?
    deinit { sqlite3_close(db) }

    func read(_ path: String, force: Bool) throws -> Rows? {
        guard let stamp = FileStamp(path) else { throw MonitorError.invalidResponse }
        if openedPath != path || stamp.device != identity?.device || stamp.inode != identity?.inode {
            sqlite3_close(db)
            db = nil
            openedPath = nil
            version = nil
            guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { throw MonitorError.invalidResponse }
            sqlite3_busy_timeout(db, 1000)
            openedPath = path
            identity = stamp
        }
        var query: OpaquePointer?
        defer { sqlite3_finalize(query) }
        guard sqlite3_prepare_v2(db, "PRAGMA data_version", -1, &query, nil) == SQLITE_OK,
              sqlite3_step(query) == SQLITE_ROW else { throw MonitorError.invalidResponse }
        let current = sqlite3_column_int64(query, 0)
        if !force && current == version { return nil }
        sqlite3_finalize(query)
        query = nil
        if sqlite3_prepare_v2(db, TaskUsageRecord.historyQuery(withRolloutPath: true), -1, &query, nil) != SQLITE_OK {
            // Older task databases may lack a rollout_path but still provide usable totals.
            guard sqlite3_prepare_v2(db, TaskUsageRecord.historyQuery(), -1, &query, nil) == SQLITE_OK else {
                throw MonitorError.invalidResponse
            }
        }
        func string(_ column: Int32) -> String? { sqlite3_column_text(query, column).map { String(cString: $0) } }
        var rows = Rows()
        var step = sqlite3_step(query)
        while step == SQLITE_ROW {
            if let id = string(0), let title = string(1) {
                rows.tasks.append(TaskUsageRecord(id: id, title: title, tokens: Int(sqlite3_column_int64(query, 2)),
                    createdAt: Date(timeIntervalSince1970: sqlite3_column_double(query, 3)),
                    updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(query, 4)),
                    model: string(5), archived: sqlite3_column_int(query, 6) != 0))
                rows.paths[id] = string(7)
            }
            step = sqlite3_step(query)
        }
        guard step == SQLITE_DONE else { throw MonitorError.invalidResponse }
        version = current
        return rows
    }
}
