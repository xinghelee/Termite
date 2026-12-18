import SwiftUI

/// ⌘P 全局命令面板:模糊搜索「终端动作」+「主题切换」,回车执行。
/// ⇧⌘K 快捷功能模式:空查询时按分组列常用功能;输入文字后首选「带着这段文字去搜」
/// (终端回滚 / 命令历史 / 目录),其后才是匹配的命令。
struct CommandPaletteView: View {
    @Environment(SessionManager.self) private var sessionManager

    @State private var query = ""
    @State private var selectionIndex = 0
    @State private var themeStore = ThemeStore.shared
    /// ⇧⌘K「用 AI 生成命令」的进行态;非 nil 时面板只显示它的结果
    @State private var aiPhase: AIPhase?
    @State private var aiTask: Task<Void, Never>?

    enum AIPhase: Equatable {
        case loading(String)
        case done(task: String, command: String)
        case failed(task: String, message: String)
    }

    /// 本窗口的面板控制器(多窗口下各自独立)
    private var controller: CommandPaletteController { sessionManager.palette }

    // MARK: - 命令清单

    private var commands: [PaletteCommand] {
        let m = sessionManager
        let hasSession = m.selected != nil
        var list: [PaletteCommand] = [
            PaletteCommand(id: "new-tab", title: String(localized: "新建标签页"), subtitle: "⌘T", icon: "plus.square") {
                m.newTab()
            },
            PaletteCommand(id: "split-h", title: String(localized: "左右分屏"), subtitle: "⌘D", icon: "rectangle.split.2x1", isEnabled: hasSession) {
                m.splitFocused(axis: .horizontal)
            },
            PaletteCommand(id: "split-v", title: String(localized: "上下分屏"), subtitle: "⌘⇧D", icon: "rectangle.split.1x2", isEnabled: hasSession) {
                m.splitFocused(axis: .vertical)
            },
            PaletteCommand(id: "close-pane", title: String(localized: "关闭当前分屏"), subtitle: "⌘W", icon: "xmark.rectangle", isEnabled: hasSession) {
                m.requestCloseCurrent()
            },
            PaletteCommand(
                id: "broadcast",
                title: m.isBroadcasting ? String(localized: "停止广播输入") : String(localized: "广播输入到所有分屏"),
                subtitle: "⌘⌥B",
                icon: "dot.radiowaves.left.and.right",
                isEnabled: (m.selectedTab?.root.leafIDs().count ?? 0) > 1
            ) {
                m.toggleBroadcast()
            },
            PaletteCommand(id: "find", title: String(localized: "在终端中查找"), subtitle: "⌘F", icon: "magnifyingglass", isEnabled: hasSession) {
                m.requestSearch()
            },
            PaletteCommand(
                id: "focus-attention",
                title: String(localized: "聚焦等待输入的分屏"),
                subtitle: "⌘J",
                icon: "bell.badge",
                isEnabled: SessionManagerRegistry.shared.hasAttentionSessions
            ) {
                SessionManagerRegistry.shared.focusNextAttention()
            },
            PaletteCommand(
                id: "timeline",
                title: m.isTimelineVisible ? String(localized: "关闭命令时间线") : String(localized: "打开命令时间线"),
                subtitle: "⌘I",
                icon: "clock.arrow.circlepath",
                isEnabled: hasSession
            ) {
                m.toggleTimeline()
            },
            PaletteCommand(
                id: "git-panel",
                title: m.isGitPanelVisible ? String(localized: "关闭 Git 面板") : String(localized: "打开 Git 面板"),
                subtitle: "⌘G",
                icon: "arrow.trianglehead.branch",
                isEnabled: hasSession
            ) {
                m.toggleGitPanel()
            },
            PaletteCommand(
                id: "file-browser",
                title: m.isFileBrowserVisible ? String(localized: "关闭文件浏览器") : String(localized: "打开文件浏览器"),
                subtitle: "⌘⇧E",
                icon: "folder",
                isEnabled: hasSession
            ) {
                m.toggleFileBrowser()
            },
            PaletteCommand(id: "clear", title: String(localized: "清空回滚缓冲"), subtitle: "⌘K", icon: "eraser", isEnabled: hasSession) {
                m.selected?.clearBuffer()
            },
            PaletteCommand(id: "copy-output", title: String(localized: "复制上条命令输出"), subtitle: "⌘⇧C", icon: "text.viewfinder", isEnabled: m.selected?.hasCommandOutput ?? false) {
                m.selected?.copyLastCommandOutput()
            },
            PaletteCommand(
                id: "log",
                title: m.selected?.isLogging == true ? String(localized: "停止记录会话") : String(localized: "记录会话到文件…"),
                icon: "record.circle",
                isEnabled: hasSession
            ) {
                m.toggleSessionLogging()
            },
            PaletteCommand(id: "history-search", title: String(localized: "搜索命令历史(跨会话)"), subtitle: "⌘⇧H", icon: "clock.arrow.circlepath") {
                m.historySearch.toggle()
            },
            PaletteCommand(id: "output-search", title: String(localized: "搜索终端输出(跨会话)"), subtitle: "⌥⌘F", icon: "text.magnifyingglass") {
                m.outputSearch.toggle()
            },
            PaletteCommand(
                id: "handoff",
                title: String(localized: "把上条报错交给 Claude"),
                icon: "sparkles",
                isEnabled: m.selected.flatMap(AgentHandoff.failedRecord) != nil
            ) {
                if let session = m.selected, let record = AgentHandoff.failedRecord(in: session) {
                    AgentHandoff.handOff(record, from: session, in: m)
                }
            },
            PaletteCommand(
                id: "launch-config",
                title: String(localized: "编辑项目启动配置(.termite.yml)"),
                icon: "play.rectangle",
                isEnabled: ProjectStore.shared.current(for: m) != nil
            ) {
                if let project = ProjectStore.shared.current(for: m) {
                    ProjectLaunchConfig.editTemplate(projectPath: project.path)
                }
            },
            PaletteCommand(id: "jump-dir", title: String(localized: "跳转目录"), subtitle: "⌘O", icon: "arrow.turn.down.right", isEnabled: hasSession) {
                m.directoryJumper.toggle()
            },
            PaletteCommand(id: "all-commands", title: String(localized: "所有命令"), subtitle: "⌘P", icon: "command") {
                m.palette.toggle(mode: .commands)
            },
            PaletteCommand(id: "daily-report", title: String(localized: "生成今日工作日报"), icon: "doc.text") {
                m.dailyReportPresented = true
            },
            PaletteCommand(id: "ports", title: String(localized: "端口管理(谁占了 3000)"), icon: "network") {
                m.portsPresented = true
            },
            PaletteCommand(id: "clone-repo", title: String(localized: "从 GitHub 克隆仓库"), icon: "arrow.down.circle") {
                m.cloneRepoPresented = true
            },
            PaletteCommand(id: "quick-terminal", title: String(localized: "下拉终端"), subtitle: QuickTerminalHotkey.current.label, icon: "rectangle.topthird.inset.filled") {
                QuickTerminalController.shared.toggle()
            },
            PaletteCommand(id: "reveal-cwd", title: String(localized: "在 Finder 中打开工作目录"), icon: "folder", isEnabled: m.selected?.workingDirectory != nil) {
                if let dir = m.selected?.workingDirectory {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: dir)])
                }
            },
        ]
        // 工作区模板一键恢复(入口随 WorkspaceStore.isEnabled 隐藏)
        for workspace in WorkspaceStore.shared.workspaces where WorkspaceStore.isEnabled {
            list.append(PaletteCommand(
                id: "workspace." + workspace.id.uuidString,
                title: String(localized: "工作区:\(workspace.name)"),
                subtitle: String(localized: "\(workspace.tabs.count) 标签"),
                icon: "square.grid.2x2"
            ) {
                m.openWorkspace(workspace)
            })
        }
        // 项目快速切换(与侧边栏同源)
        for project in ProjectStore.shared.projects {
            list.append(PaletteCommand(
                id: "project." + project.id.uuidString,
                title: String(localized: "项目:\(project.name)"),
                subtitle: (project.path as NSString).abbreviatingWithTildeInPath,
                icon: "folder"
            ) {
                // 项目可能在别的工作区(当前标签栏把它藏起来)或开在别的窗口:与侧边栏重复添加同一套定位
                SidebarActions.reveal(existingProject: project.path, from: m)
            })
        }
        // 主题切换命令
        for theme in TerminalTheme.builtIn {
            list.append(PaletteCommand(
                id: "theme." + theme.id,
                title: String(localized: "主题:\(theme.name)"),
                subtitle: themeStore.current.id == theme.id ? String(localized: "当前") : nil,
                icon: "paintpalette"
            ) {
                themeStore.select(id: theme.id)
            })
        }
        return list
    }

    private var isQuick: Bool { controller.mode == .quick }

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespaces) }

    /// ⇧⌘K 空查询时的分组(按 id 从命令清单里取,清单是唯一事实来源)
    private static let quickGroups: [(title: LocalizedStringResource, ids: [String])] = [
        ("搜索", ["find", "output-search", "history-search", "jump-dir", "all-commands"]),
        ("面板", ["file-browser", "git-panel", "timeline", "focus-attention"]),
        ("标签与分屏", ["new-tab", "split-h", "split-v", "broadcast", "quick-terminal"]),
        ("工具", ["handoff", "copy-output", "clear", "launch-config", "ports", "daily-report", "clone-repo", "reveal-cwd"]),
    ]

    /// 带着输入的文字去各处搜(只在快捷模式出现)
    private func searchCommands(for text: String) -> [PaletteCommand] {
        let m = sessionManager
        let hasSession = m.selected != nil
        return [
            PaletteCommand(id: "q.find", title: String(localized: "在终端中查找「\(text)」"), subtitle: "⌘F", icon: "magnifyingglass", isEnabled: hasSession) {
                m.requestSearch(query: text)
            },
            PaletteCommand(id: "q.history", title: String(localized: "在命令历史中搜索「\(text)」"), subtitle: "⌘⇧H", icon: "clock.arrow.circlepath") {
                m.historySearch.present(seed: text)
            },
            PaletteCommand(id: "q.output", title: String(localized: "在所有终端输出中搜索「\(text)」"), subtitle: "⌥⌘F", icon: "text.magnifyingglass") {
                m.outputSearch.present(seed: text)
            },
            PaletteCommand(id: "q.dir", title: String(localized: "跳转到匹配「\(text)」的目录"), subtitle: "⌘O", icon: "arrow.turn.down.right", isEnabled: hasSession) {
                m.directoryJumper.present(seed: text)
            },
            PaletteCommand(id: "q.ai", title: String(localized: "用 AI 生成命令:「\(text)」"), subtitle: "claude -p", icon: "sparkles", isEnabled: hasSession, keepsOpen: true) {
                startAI(text)
            },
        ]
    }

    // MARK: - AI 生成命令

    private var aiSection: [PaletteCommand] {
        guard let aiPhase else { return [] }
        switch aiPhase {
        case .loading(let task):
            return [PaletteCommand(id: "ai.loading", title: String(localized: "正在生成:\(task)…"), icon: "sparkles", isEnabled: false) {}]
        case .done(let task, let command):
            return [
                PaletteCommand(id: "ai.insert", title: command, subtitle: String(localized: "回车插入(不执行)"), icon: "arrow.down.to.line") {
                    insertGenerated(command)
                },
                PaletteCommand(id: "ai.copy", title: String(localized: "复制命令"), icon: "doc.on.doc") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(command, forType: .string)
                },
                PaletteCommand(id: "ai.retry", title: String(localized: "重新生成"), icon: "arrow.clockwise", keepsOpen: true) {
                    startAI(task)
                },
            ]
        case .failed(let task, let message):
            return [
                PaletteCommand(id: "ai.error", title: message, icon: "exclamationmark.triangle", isEnabled: false) {},
                PaletteCommand(id: "ai.retry", title: String(localized: "重试"), icon: "arrow.clockwise", keepsOpen: true) {
                    startAI(task)
                },
            ]
        }
    }

    private func startAI(_ task: String) {
        aiTask?.cancel()
        aiPhase = .loading(task)
        selectionIndex = 0
        let cwd = sessionManager.selected?.workingDirectory
        let shell = ((ProcessInfo.processInfo.environment["SHELL"] ?? "zsh") as NSString).lastPathComponent
        aiTask = Task {
            do {
                let command = try await ClaudeCLI.generateCommand(task: task, cwd: cwd, shell: shell)
                guard !Task.isCancelled else { return }
                aiPhase = .done(task: task, command: command)
            } catch {
                guard !Task.isCancelled else { return }
                aiPhase = .failed(task: task, message: error.localizedDescription)
            }
            selectionIndex = 0
        }
    }

    /// 插入当前终端但不回车:shell 提示符下先 ^U 清掉半截输入;前台是 TUI 时按粘贴贴进去
    private func insertGenerated(_ raw: String) {
        guard let session = sessionManager.selected else { return }
        // 模型回复是不可信文本:\r 会直接回车执行、ESC 能注入终端序列,先剥掉
        let command = TermiteTerminalView.strippingControlCharacters(raw)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty else { return }
        if session.runningCommand {
            AgentHandoff.paste(command, into: session)
        } else if command.contains("\n") {
            session.sendText("\u{15}")
            AgentHandoff.paste(command, into: session)
        } else {
            session.sendText("\u{15}" + command)
        }
        session.focusTerminal()
    }

    /// 分段后的结果;标题为 nil 的段不画段头
    private var sections: [(title: String?, commands: [PaletteCommand])] {
        if aiPhase != nil {
            return [(String(localized: "AI 生成的命令"), aiSection)]
        }
        let all = commands
        let trimmed = trimmedQuery
        if trimmed.isEmpty {
            if isQuick {
                let byID = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
                return Self.quickGroups.map { group in
                    (String(localized: group.title), group.ids.compactMap { byID[$0] })
                }
            }
            return [(nil, Array(all.prefix(9)))]
        }
        let scored: [(PaletteCommand, Int)] = all.compactMap { c in
            guard let s = FuzzyMatcher.bestScore(query: trimmed, fields: [c.title, c.subtitle]) else { return nil }
            return (c, s)
        }
        let matched = scored.sorted { $0.1 > $1.1 }.prefix(12).map(\.0)
        if isQuick {
            // 有命中(如项目名)时它才是用户要去的地方,排在前面;「带着文字去搜」作兜底
            var result: [(title: String?, commands: [PaletteCommand])] = []
            if !matched.isEmpty { result.append((String(localized: "命令"), matched)) }
            result.append((String(localized: "搜索"), searchCommands(for: trimmed)))
            return result
        }
        return [(nil, matched)]
    }

    private var rows: [PaletteCommand] { sections.flatMap(\.commands) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: isQuick ? "bolt" : "command")
                    .foregroundStyle(.secondary)
                PaletteTextField(
                    text: $query,
                    placeholder: isQuick
                        ? String(localized: "输入关键词:查找终端内容、命令历史、目录,或搜索功能…")
                        : String(localized: "搜索命令或主题…"),
                    onMoveUp: { selectionIndex = max(selectionIndex - 1, 0) },
                    onMoveDown: { selectionIndex = min(selectionIndex + 1, max(rows.count - 1, 0)) },
                    onSubmit: { activate() },
                    onCancel: { controller.dismiss() }
                )
                .frame(height: 22)
            }
            .padding(14)

            if !rows.isEmpty {
                Divider()
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            let groups = sections
                            ForEach(Array(groups.enumerated()), id: \.offset) { groupIndex, group in
                                if let title = group.title {
                                    Text(title)
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.tertiary)
                                        .padding(.horizontal, 12)
                                        .padding(.top, groupIndex == 0 ? 4 : 10)
                                        .padding(.bottom, 2)
                                }
                                let offset = groups[..<groupIndex].reduce(0) { $0 + $1.commands.count }
                                ForEach(Array(group.commands.enumerated()), id: \.element.id) { i, command in
                                    let index = offset + i
                                    rowView(command, isSelected: index == selectionIndex)
                                        .id(index)
                                        .onHover { if $0 { selectionIndex = index } }
                                        .onTapGesture { selectionIndex = index; activate() }
                                }
                            }
                        }
                        .padding(6)
                    }
                    .frame(maxHeight: isQuick ? 460 : 360)
                    .onChange(of: selectionIndex) { _, i in
                        withAnimation(.easeOut(duration: 0.12)) { proxy.scrollTo(i, anchor: .center) }
                    }
                }
            }
        }
        .frame(width: 580)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(.regularMaterial)
                .shadow(color: .black.opacity(0.35), radius: 24, y: 8)
        )
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.primary.opacity(0.1), lineWidth: 1))
        .onAppear { query = ""; selectionIndex = 0 }
        .onChange(of: query) { _, _ in
            selectionIndex = 0
            // 改了文字就回到搜索结果,丢弃进行中的生成
            if aiPhase != nil {
                aiTask?.cancel()
                aiPhase = nil
            }
        }
        .onDisappear {
            aiTask?.cancel()
            aiPhase = nil
        }
        // 面板开着时在 ⌘P / ⇧⌘K 间切换:视图不重建,手动清场
        .onChange(of: controller.mode) { _, _ in query = ""; selectionIndex = 0 }
    }

    @ViewBuilder
    private func rowView(_ command: PaletteCommand, isSelected: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: command.icon)
                .frame(width: 18)
                .foregroundStyle(command.isEnabled ? .primary : .tertiary)
            Text(command.title)
                .foregroundStyle(command.isEnabled ? .primary : .tertiary)
            Spacer()
            if let sub = command.subtitle {
                Text(sub).font(.caption2).foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background {
            if isSelected { RaisedCapsule() }
        }
        .contentShape(Rectangle())
    }

    private func activate() {
        guard rows.indices.contains(selectionIndex) else { return }
        let command = rows[selectionIndex]
        guard command.isEnabled else { return }
        if !command.keepsOpen { controller.dismiss() }
        command.run()
    }
}
