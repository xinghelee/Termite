import Foundation
import SQLite3

/// 跨会话命令历史(SQLite 落盘):⌘⇧H 全局搜索与日报的数据地基。
/// 串行队列上同步读写(库很小),线程安全。
final class CommandHistoryStore: @unchecked Sendable {
    static let shared = CommandHistoryStore()

    struct Entry: Identifiable, Equatable {
        let id: Int64
        let timestamp: Date
        let cwd: String
        let command: String
        let exitCode: Int?
        let duration: Double?
        let branch: String?
    }

    private var db: OpaquePointer?
    private let queue = DispatchQueue(label: "termite.command-history")

    convenience init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Termite", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.init(path: dir.appendingPathComponent("history.sqlite").path)
    }

    init(path: String) {
        queue.sync {
            guard sqlite3_open(path, &db) == SQLITE_OK else {
                db = nil
                return
            }
            execute("""
            CREATE TABLE IF NOT EXISTS commands(
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                ts REAL NOT NULL,
                cwd TEXT NOT NULL DEFAULT '',
                command TEXT NOT NULL,
                exit_code INTEGER,
                duration REAL,
                branch TEXT
            )
            """)
            execute("CREATE INDEX IF NOT EXISTS idx_commands_ts ON commands(ts DESC)")
            // 输出全文(跨会话搜输出):老库逐列补上,列已存在时 ALTER 报错直接忽略
            execute("ALTER TABLE commands ADD COLUMN output TEXT")
            execute("ALTER TABLE commands ADD COLUMN session_id TEXT")
            execute("ALTER TABLE commands ADD COLUMN output_row INTEGER")
        }
    }

    /// 一次输出命中:哪条命令、在哪个会话、命中行及其在已存输出里的行号
    struct OutputHit: Identifiable, Equatable {
        let entry: Entry
        let sessionID: UUID?
        /// 已存输出首行对应的 scroll-invariant 行号(会话还活着时用来滚动定位)
        let outputRow: Int?
        /// 命中行在已存输出中的行序号
        let lineIndex: Int
        /// 命中行文本(去首尾空白,过长截断)
        let line: String
        var id: Int64 { entry.id }
    }

    /// 单条命令最多存的输出(取尾部:报错几乎都在最后)
    static let maxOutputBytes = 32 * 1024
    /// 只为最近这么多条命令保留输出,更早的只留命令本身
    static let outputRetention = 3000
    private var insertsSincePrune = 0

    deinit {
        sqlite3_close(db)
    }

    /// 命令结束时落一笔(命令文本已剥提示符;空文本不记)
    func record(
        command: String, cwd: String?, exitCode: Int?, duration: Double?, branch: String?,
        output: String? = nil, sessionID: UUID? = nil, outputRow: Int? = nil
    ) {
        let cleaned = Self.stripPrompt(command)
        guard !cleaned.isEmpty else { return }
        queue.async { [self] in
            guard let db else { return }
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(
                db,
                "INSERT INTO commands(ts, cwd, command, exit_code, duration, branch, output, session_id, output_row) VALUES(?,?,?,?,?,?,?,?,?)",
                -1, &statement, nil
            ) == SQLITE_OK else { return }
            defer { sqlite3_finalize(statement) }
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            sqlite3_bind_double(statement, 1, Date().timeIntervalSince1970)
            sqlite3_bind_text(statement, 2, cwd ?? "", -1, transient)
            sqlite3_bind_text(statement, 3, cleaned, -1, transient)
            if let exitCode {
                sqlite3_bind_int(statement, 4, Int32(exitCode))
            } else {
                sqlite3_bind_null(statement, 4)
            }
            if let duration {
                sqlite3_bind_double(statement, 5, duration)
            } else {
                sqlite3_bind_null(statement, 5)
            }
            if let branch {
                sqlite3_bind_text(statement, 6, branch, -1, transient)
            } else {
                sqlite3_bind_null(statement, 6)
            }
            if let output, !output.isEmpty {
                sqlite3_bind_text(statement, 7, output, -1, transient)
            } else {
                sqlite3_bind_null(statement, 7)
            }
            if let sessionID {
                sqlite3_bind_text(statement, 8, sessionID.uuidString, -1, transient)
            } else {
                sqlite3_bind_null(statement, 8)
            }
            if let outputRow {
                sqlite3_bind_int64(statement, 9, Int64(outputRow))
            } else {
                sqlite3_bind_null(statement, 9)
            }
            sqlite3_step(statement)
            insertsSincePrune += 1
            if insertsSincePrune >= 200 {
                insertsSincePrune = 0
                pruneOutputs()
            }
        }
    }

    /// 跨会话搜输出(不区分大小写的子串),按时间倒序;每条命令只报第一处命中
    func searchOutput(_ query: String, limit: Int = 80) -> [OutputHit] {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return [] }
        return queue.sync { [self] in
            guard let db else { return [] }
            var statement: OpaquePointer?
            let sql = """
            SELECT id, ts, cwd, command, exit_code, duration, branch, output, session_id, output_row
            FROM commands WHERE output LIKE ?1 ESCAPE '\\' ORDER BY ts DESC LIMIT \(limit)
            """
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(statement) }
            let escaped = trimmed
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "%", with: "\\%")
                .replacingOccurrences(of: "_", with: "\\_")
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            sqlite3_bind_text(statement, 1, "%\(escaped)%", -1, transient)
            var hits: [OutputHit] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                let entry = entry(from: statement)
                guard let raw = sqlite3_column_text(statement, 7) else { continue }
                let output = String(cString: raw)
                let lines = output.components(separatedBy: "\n")
                guard let index = lines.firstIndex(where: { $0.range(of: trimmed, options: .caseInsensitive) != nil })
                else { continue }
                let sessionID = sqlite3_column_type(statement, 8) == SQLITE_NULL
                    ? nil : UUID(uuidString: String(cString: sqlite3_column_text(statement, 8)))
                let row = sqlite3_column_type(statement, 9) == SQLITE_NULL
                    ? nil : Int(sqlite3_column_int64(statement, 9))
                hits.append(OutputHit(
                    entry: entry, sessionID: sessionID, outputRow: row, lineIndex: index,
                    line: String(lines[index].trimmingCharacters(in: .whitespaces).prefix(300))
                ))
            }
            return hits
        }
    }

    /// 某条记录存下的完整输出(会话已关时在弹层里看)
    func output(of id: Int64) -> String? {
        queue.sync { [self] in
            guard let db else { return nil }
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT output FROM commands WHERE id = ?1", -1, &statement, nil) == SQLITE_OK
            else { return nil }
            defer { sqlite3_finalize(statement) }
            sqlite3_bind_int64(statement, 1, id)
            guard sqlite3_step(statement) == SQLITE_ROW, let raw = sqlite3_column_text(statement, 0) else { return nil }
            return String(cString: raw)
        }
    }

    /// 清空所有已存输出(设置里关掉「保存命令输出」时)
    func clearOutputs() {
        queue.async { [self] in
            execute("UPDATE commands SET output = NULL WHERE output IS NOT NULL")
        }
    }

    /// 只给最近 outputRetention 条命令留输出(在 queue 上调用)
    private func pruneOutputs() {
        execute("""
        UPDATE commands SET output = NULL WHERE output IS NOT NULL AND id NOT IN (
            SELECT id FROM commands WHERE output IS NOT NULL ORDER BY ts DESC LIMIT \(Self.outputRetention)
        )
        """)
    }

    /// 模糊搜索(命令/目录 contains),按时间倒序
    func search(_ query: String, limit: Int = 60) -> [Entry] {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        let sql: String
        if trimmed.isEmpty {
            sql = "SELECT id, ts, cwd, command, exit_code, duration, branch FROM commands ORDER BY ts DESC LIMIT \(limit)"
        } else {
            sql = "SELECT id, ts, cwd, command, exit_code, duration, branch FROM commands WHERE command LIKE ?1 OR cwd LIKE ?1 ORDER BY ts DESC LIMIT \(limit)"
        }
        return queue.sync { [self] in
            fetch(sql: sql, like: trimmed.isEmpty ? nil : "%\(trimmed)%")
        }
    }

    /// 今天 0 点以来的全部记录(日报)
    func today() -> [Entry] {
        let midnight = Calendar.current.startOfDay(for: Date()).timeIntervalSince1970
        return queue.sync { [self] in
            fetch(sql: "SELECT id, ts, cwd, command, exit_code, duration, branch FROM commands WHERE ts >= \(midnight) ORDER BY ts ASC LIMIT 5000", like: nil)
        }
    }

    /// 只留最近 5 万条
    func prune(keep: Int = 50_000) {
        queue.async { [self] in
            execute("DELETE FROM commands WHERE id NOT IN (SELECT id FROM commands ORDER BY ts DESC LIMIT \(keep))")
        }
    }

    // MARK: - 内部

    private func fetch(sql: String, like: String?) -> [Entry] {
        guard let db else { return [] }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(statement) }
        if let like {
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            sqlite3_bind_text(statement, 1, like, -1, transient)
        }
        var result: [Entry] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            result.append(entry(from: statement))
        }
        return result
    }

    /// 前 7 列(id … branch)解成 Entry
    private func entry(from statement: OpaquePointer?) -> Entry {
        Entry(
            id: sqlite3_column_int64(statement, 0),
            timestamp: Date(timeIntervalSince1970: sqlite3_column_double(statement, 1)),
            cwd: String(cString: sqlite3_column_text(statement, 2)),
            command: String(cString: sqlite3_column_text(statement, 3)),
            exitCode: sqlite3_column_type(statement, 4) == SQLITE_NULL ? nil : Int(sqlite3_column_int(statement, 4)),
            duration: sqlite3_column_type(statement, 5) == SQLITE_NULL ? nil : sqlite3_column_double(statement, 5),
            branch: sqlite3_column_type(statement, 6) == SQLITE_NULL ? nil : String(cString: sqlite3_column_text(statement, 6))
        )
    }

    private func execute(_ sql: String) {
        guard let db else { return }
        sqlite3_exec(db, sql, nil, nil, nil)
    }

    /// 剥提示符前缀:命令文本来自缓冲区提示符行,取最后一个提示符号后的内容。
    /// 多行提示符(如 `╭─ 路径 ‹分支›` / `╰─➤ 命令`)取最后一行带提示符号的那行起算
    static func stripPrompt(_ text: String) -> String {
        let lines = text.components(separatedBy: "\n")
        let markers = ["❯ ", "➜ ", "➤ ", "» ", "✗ ", "$ ", "% ", "# "]
        func command(in line: String) -> String? {
            var best: String?
            for marker in markers {
                if let range = line.range(of: marker, options: .backwards) {
                    let candidate = String(line[range.upperBound...]).trimmingCharacters(in: .whitespaces)
                    if !candidate.isEmpty, best == nil || candidate.count < best!.count {
                        best = candidate
                    }
                }
            }
            return best
        }
        // 第一行或第二行(两行式提示符)里找命令起点;再往后的行是命令本身的续行
        var startIndex = 0
        var head: String?
        for (index, line) in lines.prefix(2).enumerated() {
            if let found = command(in: line) {
                startIndex = index
                head = found
                break  // 第一行已有提示符号时,第二行是命令续行,不再往下找
            }
        }
        let rest = lines.dropFirst(startIndex + 1)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        let first = head ?? lines[startIndex].trimmingCharacters(in: .whitespaces)
        let combined = rest.isEmpty ? first : first + " " + rest
        return String(combined.prefix(500))
    }
}
