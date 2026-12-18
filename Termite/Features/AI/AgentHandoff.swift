import AppKit

/// 命令失败一键交给 AI:把命令、退出码、输出尾部、目录整理成一段话,
/// 贴进同标签里开着的 Claude Code(没有就在旁边分屏起一个)。只贴不回车,发不发由用户定
@MainActor
enum AgentHandoff {
    /// 交给 agent 的输出最多带这么多行 / 字符(报错在尾部)
    private static let maxLines = 150
    private static let maxChars = 8000

    /// 会话最近一条失败的命令(没有 / 最近一条成功了 → nil)
    static func failedRecord(in session: TerminalSession) -> CommandRecord? {
        guard !session.runningCommand, let last = session.commandHistory.last, !last.succeeded,
              // 130 = 用户 ⌃C 中断,不是报错
              last.exitCode != 130 else { return nil }
        return last
    }

    static func prompt(for record: CommandRecord, in session: TerminalSession) -> String {
        let command = CommandHistoryStore.stripPrompt(record.commandText)
        let cwd = session.workingDirectory.map { ($0 as NSString).abbreviatingWithTildeInPath } ?? "?"
        let code = record.exitCode.map(String.init) ?? "?"
        var output = session.outputText(of: record) ?? ""
        let lines = output.components(separatedBy: "\n")
        if lines.count > maxLines { output = lines.suffix(maxLines).joined(separator: "\n") }
        if output.count > maxChars { output = String(output.suffix(maxChars)) }
        var text = String(localized: "我在 \(cwd) 运行的命令失败了(退出码 \(code)):") + "\n\n$ \(command)\n"
        if !output.isEmpty {
            text += "\n" + String(localized: "输出末尾:") + "\n```\n\(output)\n```\n"
        }
        text += "\n" + String(localized: "请分析原因并帮我修复。")
        return text
    }

    /// 交接:优先贴给同标签里的 Claude Code / 其他 agent;没有就右侧分屏起 claude 再贴
    static func handOff(_ record: CommandRecord, from session: TerminalSession, in manager: SessionManager) {
        let text = prompt(for: record, in: session)
        if let agent = agentPane(near: session, in: manager) {
            paste(text, into: agent)
            manager.focusPane(agent.id)
            return
        }
        manager.focusPane(session.id)
        manager.splitFocused(axis: .horizontal)
        guard let fresh = manager.selected, fresh.id != session.id else { return }
        fresh.sendText("claude\n")
        waitForAgent(fresh, attempts: 0) { ready in
            guard ready else {
                // 没起来(没装 claude / 太慢):退回剪贴板,不丢内容
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                let alert = NSAlert()
                alert.messageText = String(localized: "Claude Code 没有启动")
                alert.informativeText = String(localized: "报错已复制到剪贴板,可以手动粘贴给任意 AI。")
                alert.addButton(withTitle: String(localized: "好"))
                alert.runModal()
                return
            }
            paste(text, into: fresh)
            fresh.focusTerminal()
        }
    }

    /// 同标签的 agent 分屏优先(Claude 优先于其他 agent),再看同项目的其他标签
    private static func agentPane(near session: TerminalSession, in manager: SessionManager) -> TerminalSession? {
        func rank(_ s: TerminalSession) -> Int? {
            guard s.id != session.id, s.isAgentProgram else { return nil }
            return s.runningProgram?.lowercased().hasPrefix("claude") == true ? 0 : 1
        }
        let tab = manager.tabs.first { $0.root.leafIDs().contains(session.id) }
        let sameTab = (tab?.root.leafIDs() ?? []).compactMap(manager.session)
        if let best = sameTab.compactMap({ s in rank(s).map { (s, $0) } }).min(by: { $0.1 < $1.1 }) {
            return best.0
        }
        guard let tab, let group = manager.projectGroup(of: tab) else { return nil }
        let sameProject = manager.tabs
            .filter { $0.id != tab.id && manager.projectGroup(of: $0) == group }
            .flatMap { $0.root.leafIDs() }
            .compactMap(manager.session)
        return sameProject.compactMap({ s in rank(s).map { (s, $0) } }).min(by: { $0.1 < $1.1 })?.0
    }

    /// 等新分屏里的 claude 跑起来并打开括号粘贴(它的输入框就绪的信号),最多 20 秒
    private static func waitForAgent(_ session: TerminalSession, attempts: Int, done: @escaping (Bool) -> Void) {
        if session.isAgentProgram, session.terminalView.getTerminal().bracketedPasteMode {
            // 输入框刚画出来时还在初始化,稍等再贴
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { done(true) }
            return
        }
        guard attempts < 80 else { return done(false) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            waitForAgent(session, attempts: attempts + 1, done: done)
        }
    }

    /// 按目标终端的括号粘贴模式贴入(多行不会被当成回车提交)
    static func paste(_ text: String, into session: TerminalSession) {
        // 终端输出与模型回复都可能夹带 ESC[201~ 之类的序列:剥光控制字符再包括号粘贴
        let text = TermiteTerminalView.strippingControlCharacters(text)
        let bracketed = session.terminalView.getTerminal().bracketedPasteMode
        session.sendText(bracketed ? "\u{1b}[200~\(text)\u{1b}[201~" : text.replacingOccurrences(of: "\n", with: " "))
    }
}
