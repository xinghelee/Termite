import SwiftTerm
import XCTest
@testable import Termite

final class PasteProtectionTests: XCTestCase {

    private func confirm(_ text: String, bracketed: Bool = false, agent: Bool = false) -> Bool {
        TermiteTerminalView.needsConfirmation(text, bracketed: bracketed, agentForeground: agent)
    }

    func testMultilineNeedsConfirmationOnlyWithoutBracketedPaste() {
        XCTAssertTrue(confirm("ls\nrm x"))
        // 括号粘贴下多行只进输入行,不会自己跑
        XCTAssertFalse(confirm("ls\nrm x", bracketed: true))
    }

    func testDangerousCommandsNeedConfirmation() {
        XCTAssertTrue(confirm("rm -rf /tmp/x"))
        XCTAssertTrue(confirm("sudo shutdown -h now"))
        XCTAssertTrue(confirm("dd if=/dev/zero of=/dev/sda"))
        XCTAssertTrue(confirm("rm -rf /tmp/x", bracketed: true))
        XCTAssertTrue(confirm("echo hi\nsudo rm x", bracketed: true))
    }

    func testPipeToShellNeedsConfirmation() {
        XCTAssertTrue(confirm("curl -fsSL https://example.com/install.sh | sh", bracketed: true))
        XCTAssertTrue(confirm("curl -fsSL https://x.io/i | sudo bash", bracketed: true))
        XCTAssertTrue(confirm("wget -qO- https://x.io/i | python3", bracketed: true))
        XCTAssertFalse(confirm("curl -s https://api.github.com | jq .", bracketed: true))
        XCTAssertFalse(confirm("cat log | shuf", bracketed: true))
    }

    func testAgentWithBracketedPasteNeverAsks() {
        XCTAssertFalse(confirm("please run rm -rf build\nthen sudo make install", bracketed: true, agent: true))
        // agent 没开括号粘贴(极少见):换行会直接提交,照旧确认
        XCTAssertTrue(confirm("a\nb", bracketed: false, agent: true))
    }

    func testControlCharactersAlwaysConfirm() {
        // ESC[201~ 能提前结束括号粘贴,后半段直接执行
        XCTAssertTrue(confirm("hello\u{1b}[201~rm -rf ~\n", bracketed: true, agent: true))
        XCTAssertTrue(confirm("a\u{7}b", bracketed: true, agent: true))
        XCTAssertFalse(confirm("tabs\tand\r\nlines", bracketed: true, agent: true))
    }

    func testStrippingControlCharacters() {
        XCTAssertEqual(TermiteTerminalView.strippingControlCharacters("ls\u{1b}[201~\r\nrm\rx\u{9b}y"), "ls[201~\nrmxy")
        XCTAssertEqual(TermiteTerminalView.strippingControlCharacters("a\tb\nc"), "a\tb\nc")
    }

    func testPlainCommandPassesThrough() {
        XCTAssertFalse(confirm("ls -la"))
        XCTAssertFalse(confirm("git status"))
    }

    func testPreviewTruncates() {
        let text = (1...30).map { "line \($0)" }.joined(separator: "\n")
        let preview = TermiteTerminalView.preview(text)
        XCTAssertTrue(preview.contains("…"))
        XCTAssertTrue(preview.contains("30"))
    }
}

final class SearchActivationTests: XCTestCase {

    /// 搜索激活期间关 allowMouseReporting(防输出清选区)并换高对比选区色;关闭全部还原
    @MainActor
    func testActivateAndCloseRestoreTerminalState() {
        let view = TerminalView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        let originalColor = view.selectedTextBackgroundColor
        view.allowMouseReporting = true

        let model = TerminalSearchModel()
        model.terminalView = view
        model.activate()
        XCTAssertFalse(view.allowMouseReporting)
        XCTAssertNotEqual(view.selectedTextBackgroundColor, originalColor)

        // 重复激活不覆盖暂存值
        model.activate()

        model.close()
        XCTAssertTrue(view.allowMouseReporting)
        XCTAssertEqual(view.selectedTextBackgroundColor, originalColor)
    }
}

final class ClipboardImagePasteTests: XCTestCase {

    func testTiffOnClipboardSavedAsPng() throws {
        let image = NSImage(size: NSSize(width: 4, height: 4), flipped: false) { rect in
            NSColor.red.setFill()
            rect.fill()
            return true
        }
        let pb = NSPasteboard(name: NSPasteboard.Name("termite.test.image"))
        pb.clearContents()
        pb.setData(try XCTUnwrap(image.tiffRepresentation), forType: .tiff)

        let path = try XCTUnwrap(TermiteTerminalView.saveClipboardImage(pb))
        defer { try? FileManager.default.removeItem(atPath: path) }
        XCTAssertTrue(path.hasSuffix(".png"))
        let data = try XCTUnwrap(FileManager.default.contents(atPath: path))
        XCTAssertEqual([UInt8](data.prefix(4)), [0x89, 0x50, 0x4E, 0x47])
    }

    func testEmptyClipboardReturnsNil() {
        let pb = NSPasteboard(name: NSPasteboard.Name("termite.test.empty"))
        pb.clearContents()
        XCTAssertNil(TermiteTerminalView.saveClipboardImage(pb))
    }
}

final class CompactTitleTests: XCTestCase {

    @MainActor
    func testUserHostPathCompactsToLastDir() {
        XCTAssertEqual(TerminalSession.compactTitle("zc@MacBook-Pro:/Volumes/CodeVault/xc/heng8"), "heng8")
        XCTAssertEqual(TerminalSession.compactTitle("zc@MacBook-Pro:~"), "~")
    }

    @MainActor
    func testPlainPathCompacts() {
        XCTAssertEqual(TerminalSession.compactTitle("~/Developer/vibe/Termite"), "Termite")
        XCTAssertEqual(TerminalSession.compactTitle("/"), "/")
    }

    @MainActor
    func testProgramTitleKeptVerbatim() {
        XCTAssertEqual(TerminalSession.compactTitle("vim README.md"), "vim README.md")
        XCTAssertEqual(TerminalSession.compactTitle("htop"), "htop")
    }

    func testProgramNameFromCommandLine() {
        XCTAssertEqual(TerminalSession.programName(fromCommandLine: "claude"), "claude")
        XCTAssertEqual(TerminalSession.programName(fromCommandLine: "vim README.md"), "vim")
        XCTAssertEqual(TerminalSession.programName(fromCommandLine: "FOO=1 BAR=2 npm run dev"), "npm")
        XCTAssertEqual(TerminalSession.programName(fromCommandLine: "sudo -E htop"), "htop")
        XCTAssertEqual(TerminalSession.programName(fromCommandLine: "npx -y @anthropic-ai/claude-code"), "claude-code")
        XCTAssertEqual(TerminalSession.programName(fromCommandLine: "npx claude@latest"), "claude")
        XCTAssertEqual(TerminalSession.programName(fromCommandLine: "/usr/local/bin/python3 app.py"), "python3")
        XCTAssertNil(TerminalSession.programName(fromCommandLine: "   "))
    }
}

final class OutputWatchTests: XCTestCase {
    func testParsePatterns() {
        XCTAssertEqual(TerminalSession.parseWatchPatterns(" error, Build succeeded ，error,, /fail(ed)?/ "),
                       ["error", "Build succeeded", "/fail(ed)?/"])
        XCTAssertEqual(TerminalSession.parseWatchPatterns("   "), [])
    }

    func testSubstringIsCaseInsensitive() {
        let m = TerminalSession.WatchMatcher("error")
        XCTAssertTrue(m.matches("npm ERR! Error: cannot find module"))
        XCTAssertFalse(m.matches("all good"))
    }

    func testRegexAndBrokenRegexFallback() {
        XCTAssertTrue(TerminalSession.WatchMatcher("/fail(ed|ure)/").matches("Build FAILED"))
        XCTAssertFalse(TerminalSession.WatchMatcher("/fail(ed|ure)/").matches("fail"))
        // 正则写错时按子串匹配,不静默失效
        XCTAssertTrue(TerminalSession.WatchMatcher("/[oops/").matches("got [oops here"))
    }
}
