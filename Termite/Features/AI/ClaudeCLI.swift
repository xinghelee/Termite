import Foundation

/// 本机 `claude` 命令行的薄封装:用 `claude -p` 把一句大白话变成一条 shell 命令。
/// 不需要另配 API key,走用户已登录的 Claude Code
enum ClaudeCLI {
    enum Failure: LocalizedError {
        case notInstalled
        case failed(String)
        case timedOut
        case empty

        var errorDescription: String? {
            switch self {
            case .notInstalled: String(localized: "没找到 claude 命令行,请先安装 Claude Code")
            case .failed(let message): message.isEmpty ? String(localized: "claude 运行失败") : message
            case .timedOut: String(localized: "生成超时")
            case .empty: String(localized: "没有生成出命令")
            }
        }
    }

    /// GUI app 的 PATH 不含用户 shell 配的目录:按常见安装位置找,找不到再问一次登录 shell
    static func resolvePath() -> String? {
        let home = NSHomeDirectory()
        let candidates = [
            "\(home)/.local/bin/claude",
            "\(home)/.claude/local/claude",
            "/opt/homebrew/bin/claude",
            "/usr/local/bin/claude",
            "\(home)/.npm-global/bin/claude",
            "\(home)/.bun/bin/claude",
        ]
        if let found = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) {
            return found
        }
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell)
        process.arguments = ["-lc", "command -v claude"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        process.waitUntilExit()
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return out.hasPrefix("/") ? out : nil
    }

    /// 生成命令(后台线程执行,最多 60 秒)
    static func generateCommand(task: String, cwd: String?, shell: String) async throws -> String {
        try await Task.detached(priority: .userInitiated) {
            guard let path = resolvePath() else { throw Failure.notInstalled }
            let prompt = """
            You translate a request into ONE shell command for \(shell) on macOS.
            Working directory: \(cwd ?? "~")
            Request: \(task)

            Reply with only the command itself: no explanation, no markdown, no code fences.
            Prefer standard macOS / BSD tools. If several steps are needed, join them with && on one line.
            """
            // 只要一行文字,不需要任何工具或项目上下文:不在项目目录里跑(否则会加载仓库里的
            // .claude 设置与 hooks——克隆来的仓库能借此执行代码),只读用户级设置,不连 MCP,不给工具
            let locked = ["-p", prompt, "--tools", "", "--setting-sources", "user", "--strict-mcp-config"]
            // 先用最快的模型;老版本 CLI 不认 --model 别名时退回默认模型
            do {
                return try run(path: path, arguments: locked + ["--model", "haiku"])
            } catch Failure.failed {
                return try run(path: path, arguments: locked)
            }
        }.value
    }

    private static func run(path: String, arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        // 空的临时目录:工作目录只以文字形式出现在提示词里
        let neutral = FileManager.default.temporaryDirectory.appendingPathComponent("termite-claude-cli", isDirectory: true)
        try? FileManager.default.createDirectory(at: neutral, withIntermediateDirectories: true)
        process.currentDirectoryURL = neutral
        // 从 Claude 会话里启动的 Termite 会带着 CLAUDE_* 环境(见 ShellResolver):清掉,免得被当成子会话
        var env = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("CLAUDE") }
        let extra = ["\(NSHomeDirectory())/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"]
        env["PATH"] = (extra + [env["PATH"] ?? "/usr/bin:/bin"]).joined(separator: ":")
        process.environment = env
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = FileHandle.nullDevice
        try process.run()

        let deadline = DispatchTime.now() + 60
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        // 管道要边跑边读,输出大时子进程才不会卡在写管道上
        var outData = Data()
        let reader = DispatchQueue(label: "termite.claude-cli.read")
        let readDone = DispatchSemaphore(value: 0)
        reader.async {
            outData = out.fileHandleForReading.readDataToEndOfFile()
            readDone.signal()
        }
        if finished.wait(timeout: deadline) == .timedOut {
            process.terminate()
            throw Failure.timedOut
        }
        readDone.wait()
        guard process.terminationStatus == 0 else {
            let message = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            throw Failure.failed(message.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let command = clean(String(decoding: outData, as: UTF8.self))
        guard !command.isEmpty else { throw Failure.empty }
        return command
    }

    /// 剥掉模型偶尔仍会带的代码围栏、行首 `$ `
    static func clean(_ raw: String) -> String {
        var lines = raw.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n")
        lines.removeAll { $0.trimmingCharacters(in: .whitespaces).hasPrefix("```") }
        var text = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("$ ") { text.removeFirst(2) }
        return text
    }
}
