import XCTest
@testable import Termite

final class ProjectLaunchConfigTests: XCTestCase {

    func testParsesPanesAndLayout() {
        let config = ProjectLaunchConfig.parse("""
        # comment
        layout: columns
        panes:
          - name: dev   # trailing comment
            command: npm run dev
          - name: "agent"
            command: 'claude'
          - cwd: packages/web
          - git status
        """)
        XCTAssertEqual(config.layout, .columns)
        XCTAssertEqual(config.panes, [
            .init(name: "dev", command: "npm run dev", cwd: nil),
            .init(name: "agent", command: "claude", cwd: nil),
            .init(name: nil, command: nil, cwd: "packages/web"),
            .init(name: nil, command: "git status", cwd: nil),
        ])
    }

    func testHashInsideQuotesIsNotAComment() {
        let config = ProjectLaunchConfig.parse("""
        panes:
          - command: "echo '#1' # real comment"
        """)
        XCTAssertEqual(config.panes.first?.command, "echo '#1' # real comment")
    }

    func testCommandShorthandWithColonIsNotKey() {
        let config = ProjectLaunchConfig.parse("""
        panes:
        - python -m http.server 8000
        - echo a: b
        """)
        XCTAssertEqual(config.panes.map(\.command), ["python -m http.server 8000", "echo a: b"])
        XCTAssertEqual(config.layout, .auto)
    }

    func testCapsPaneCount() {
        let text = "panes:\n" + (1...10).map { "  - command: echo \($0)" }.joined(separator: "\n")
        XCTAssertEqual(ProjectLaunchConfig.parse(text).panes.count, ProjectLaunchConfig.maxPanes)
    }

    func testDirectoryStaysInsideProject() throws {
        let root = NSTemporaryDirectory() + "termite-launch-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: root + "/web", withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: root) }
        let project = (root as NSString).standardizingPath
        let config = ProjectLaunchConfig()
        XCTAssertEqual(config.directory(of: .init(cwd: "web"), projectPath: project), project + "/web")
        XCTAssertEqual(config.directory(of: .init(cwd: "../.."), projectPath: project), project)
        XCTAssertEqual(config.directory(of: .init(cwd: "missing"), projectPath: project), project)
        XCTAssertEqual(config.directory(of: .init(cwd: "/etc"), projectPath: project), project)
    }
}

final class ClaudeCLICleanTests: XCTestCase {
    func testStripsFencesAndPrompt() {
        XCTAssertEqual(ClaudeCLI.clean("```bash\nlsof -ti :3000 | xargs kill\n```\n"), "lsof -ti :3000 | xargs kill")
        XCTAssertEqual(ClaudeCLI.clean("$ ls -la"), "ls -la")
        XCTAssertEqual(ClaudeCLI.clean("  du -sh * | sort -h  "), "du -sh * | sort -h")
    }
}

final class LocalPreviewOriginTests: XCTestCase {
    @MainActor
    func testOriginDropsPathQueryAndCredentials() {
        XCTAssertEqual(WebPageSnapshotter.origin(of: URL(string: "http://localhost:8080/admin/delete?id=1#x")!)?.absoluteString,
                       "http://localhost:8080/")
        XCTAssertEqual(WebPageSnapshotter.origin(of: URL(string: "http://u:p@127.0.0.1:3000/a")!)?.absoluteString,
                       "http://127.0.0.1:3000/")
        XCTAssertNil(WebPageSnapshotter.origin(of: URL(string: "file:///etc/passwd")!))
    }
}
