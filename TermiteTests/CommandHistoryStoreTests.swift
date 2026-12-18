import XCTest
@testable import Termite

final class CommandHistoryStoreTests: XCTestCase {

    private var store: CommandHistoryStore!
    private var path: String!

    override func setUp() {
        path = NSTemporaryDirectory() + "termite-test-\(UUID().uuidString).sqlite"
        store = CommandHistoryStore(path: path)
    }

    override func tearDown() {
        store = nil
        try? FileManager.default.removeItem(atPath: path)
    }

    private func flush() {
        // record 是异步入库,用一次同步查询把队列排干
        _ = store.search("")
    }

    func testRecordAndSearch() {
        store.record(command: "git status", cwd: "/tmp/repo", exitCode: 0, duration: 0.2, branch: "main")
        store.record(command: "npm run build", cwd: "/tmp/web", exitCode: 1, duration: 12, branch: nil)
        flush()
        let all = store.search("")
        XCTAssertEqual(all.count, 2)
        XCTAssertEqual(all.first?.command, "npm run build") // 时间倒序

        let git = store.search("git")
        XCTAssertEqual(git.count, 1)
        XCTAssertEqual(git.first?.branch, "main")
        XCTAssertEqual(git.first?.exitCode, 0)

        let byDir = store.search("web")
        XCTAssertEqual(byDir.count, 1)
    }

    func testTodayIncludesFreshEntries() {
        store.record(command: "ls", cwd: "/", exitCode: 0, duration: nil, branch: nil)
        flush()
        XCTAssertEqual(store.today().count, 1)
    }

    func testEmptyCommandNotRecorded() {
        store.record(command: "   ", cwd: "/", exitCode: 0, duration: nil, branch: nil)
        flush()
        XCTAssertEqual(store.search("").count, 0)
    }

    func testStripPrompt() {
        XCTAssertEqual(CommandHistoryStore.stripPrompt("➜ Termite git:(main) ✗ ls -la"), "ls -la")
        XCTAssertEqual(CommandHistoryStore.stripPrompt("zc@host ~ % echo hi"), "echo hi")
        XCTAssertEqual(CommandHistoryStore.stripPrompt("❯ make build"), "make build")
        XCTAssertEqual(CommandHistoryStore.stripPrompt("plaincmd"), "plaincmd")
        // 两行式提示符:首行是路径 + 中文分支,命令在第二行
        XCTAssertEqual(CommandHistoryStore.stripPrompt("╭─zc@mbp ~/repo ‹feature/重构-2933›\n╰─➤  git status"), "git status")
        // 首行已有命令时,续行照常拼接,续行里的 % 不被当成提示符
        XCTAssertEqual(CommandHistoryStore.stripPrompt("❯ echo a \\\n  && echo 5% done"), "echo a \\ && echo 5% done")
    }
}

final class PortMonitorTests: XCTestCase {

    func testParseLsofOutput() {
        let sample = """
        COMMAND   PID USER   FD   TYPE             DEVICE SIZE/OFF NODE NAME
        node    41234   zc   23u  IPv4 0xabcdef      0t0  TCP 127.0.0.1:5173 (LISTEN)
        node    41234   zc   24u  IPv6 0xabcdf0      0t0  TCP [::1]:5173 (LISTEN)
        python3 52345   zc   3u   IPv4 0xabcdf1      0t0  TCP *:8000 (LISTEN)
        """
        let entries = PortMonitor.parse(sample)
        XCTAssertEqual(entries.count, 2) // IPv4/IPv6 去重
        XCTAssertEqual(entries[0].port, 5173)
        XCTAssertEqual(entries[0].command, "node")
        XCTAssertEqual(entries[1].port, 8000)
        XCTAssertEqual(entries[1].address, "*")
    }
}

final class CommandOutputSearchTests: XCTestCase {

    private var store: CommandHistoryStore!
    private var path: String!

    override func setUp() {
        path = NSTemporaryDirectory() + "termite-output-\(UUID().uuidString).sqlite"
        store = CommandHistoryStore(path: path)
    }

    override func tearDown() {
        store = nil
        try? FileManager.default.removeItem(atPath: path)
    }

    func testFindsOutputLineAndLocation() {
        let session = UUID()
        store.record(command: "npm run dev", cwd: "/tmp/web", exitCode: 1, duration: 3, branch: nil,
                     output: "starting\nError: connect ECONNREFUSED 127.0.0.1:5432\nbye",
                     sessionID: session, outputRow: 120)
        store.record(command: "ls", cwd: "/tmp", exitCode: 0, duration: 0.1, branch: nil,
                     output: "a\nb", sessionID: session, outputRow: 200)
        let hits = store.searchOutput("econnrefused")
        XCTAssertEqual(hits.count, 1)
        XCTAssertEqual(hits.first?.entry.command, "npm run dev")
        XCTAssertEqual(hits.first?.sessionID, session)
        XCTAssertEqual(hits.first?.outputRow, 120)
        XCTAssertEqual(hits.first?.lineIndex, 1)
        XCTAssertEqual(hits.first?.line, "Error: connect ECONNREFUSED 127.0.0.1:5432")
        XCTAssertEqual(store.output(of: hits[0].id), "starting\nError: connect ECONNREFUSED 127.0.0.1:5432\nbye")
    }

    func testLikeWildcardsAreLiteral() {
        store.record(command: "echo", cwd: nil, exitCode: 0, duration: nil, branch: nil, output: "100% done")
        store.record(command: "echo", cwd: nil, exitCode: 0, duration: nil, branch: nil, output: "1000 done")
        XCTAssertEqual(store.searchOutput("0% d").count, 1)
        XCTAssertEqual(store.searchOutput("a_b").count, 0)
    }

    func testCommandsWithoutOutputAreNotHits() {
        store.record(command: "git status", cwd: nil, exitCode: 0, duration: nil, branch: nil)
        XCTAssertTrue(store.searchOutput("git").isEmpty)
        XCTAssertTrue(store.searchOutput("   ").isEmpty)
    }

    func testClearOutputs() {
        store.record(command: "x", cwd: nil, exitCode: 0, duration: nil, branch: nil, output: "secret token")
        store.clearOutputs()
        XCTAssertTrue(store.searchOutput("secret").isEmpty)
        XCTAssertEqual(store.search("x").count, 1) // 命令本身还在
    }
}
