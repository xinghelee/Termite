import AppKit
import Foundation
import Observation
import SwiftUI
import UniformTypeIdentifiers

/// 一个主窗口的会话管理:持有该窗口的 TerminalSession(会话池)与标签页(每个标签是一棵可无限嵌套的分屏树)。
/// 会话生命周期跟随本对象(每窗口一个,由 SessionManagerRegistry 跟踪),不跟随视图。
@MainActor
@Observable
final class SessionManager {
    /// 兼容单例调用:定向到 key 窗口的 manager(菜单命令/右键菜单等全局入口)
    static var shared: SessionManager { SessionManagerRegistry.shared.active }

    /// 所有活跃会话(跨全部标签的池)
    private(set) var sessions: [TerminalSession] = []
    /// 标签页(每个是一棵分屏树)
    private(set) var tabs: [PaneTab] = []
    var selectedTabID: PaneTab.ID?

    /// 有命令在跑的 pane 请求关闭时置此值,UI 弹确认框
    var pendingCloseSession: TerminalSession?
    /// 含运行中命令的标签整体请求关闭
    var pendingCloseTab: PaneTab?
    /// ⌘F:请求在当前会话打开搜索条(UI 消费后自增以触发)
    var searchRequestToken = 0
    /// 随 searchRequestToken 一起送达的预填查询(⇧⌘K 面板里输入的文字),消费后清空
    @ObservationIgnored var searchSeedQuery: String?
    /// 右侧命令时间线面板
    var isTimelineVisible = false
    /// 右侧 Git 面板(右侧面板互斥,只留一个)
    var isGitPanelVisible = false
    /// 右侧文件浏览器面板
    var isFileBrowserVisible = false

    /// 右侧检查器抽屉里的配色面板
    var isThemePanelVisible = false

    /// 右侧检查器抽屉(Xcode inspector 式):四个面板互斥,nil = 抽屉收起
    enum SidePanel: String, CaseIterable {
        case timeline, git, files, theme
    }

    var activeSidePanel: SidePanel? {
        get {
            if isTimelineVisible { return .timeline }
            if isGitPanelVisible { return .git }
            if isFileBrowserVisible { return .files }
            if isThemePanelVisible { return .theme }
            return nil
        }
        set {
            isTimelineVisible = newValue == .timeline
            isGitPanelVisible = newValue == .git
            isFileBrowserVisible = newValue == .files
            isThemePanelVisible = newValue == .theme
            if let newValue { lastSidePanel = newValue }
        }
    }

    /// 收起前最后停留的面板:标题栏开关重新展开时回到它
    @ObservationIgnored private var lastSidePanel: SidePanel = .git

    /// 标题栏抽屉开关:展开(回到上次面板)/ 整体收起
    func toggleInspector() {
        activeSidePanel = activeSidePanel == nil ? lastSidePanel : nil
    }

    /// ⌘I / ⌘G / ⇧⌘E:未打开则直达该面板,已在该面板则收起抽屉
    private func togglePanel(_ panel: SidePanel) {
        activeSidePanel = activeSidePanel == panel ? nil : panel
    }

    func toggleTimeline() { togglePanel(.timeline) }
    func toggleGitPanel() { togglePanel(.git) }
    func toggleFileBrowser() { togglePanel(.files) }

    /// 本窗口的 ⌘P 命令面板 / ⇧⌘K 快捷功能面板状态
    let palette = CommandPaletteController()
    /// 本窗口的 ⌘O 目录跳转器状态
    let directoryJumper = CommandPaletteController()
    /// 本窗口的 ⌘⇧H 命令历史搜索状态
    let historySearch = CommandPaletteController()
    /// 本窗口的 ⌥⌘F 跨会话输出搜索状态
    let outputSearch = CommandPaletteController()
    /// 输出搜索命中了已关闭的会话:弹层展示存下的输出
    var outputSnapshot: OutputSnapshot?
    /// 日报弹层
    var dailyReportPresented = false
    /// 端口管理弹层
    var portsPresented = false
    /// 克隆仓库弹层
    var cloneRepoPresented = false

    /// 窗口已关闭:置位后不再孵新会话(SwiftUI 关窗后仍可能重新求值该窗口的视图树)
    private(set) var isRetired = false

    init(registered: Bool = true) {
        if registered {
            SessionManagerRegistry.shared.register(self)
        }
    }

    /// 窗口关闭:终止本窗口全部 shell,并退役本 manager
    func shutdownAll() {
        isRetired = true
        for session in sessions { session.shutdown() }
        sessions = []
        tabs = []
        selectedTabID = nil
    }

    /// Dock 重开窗口:同 key 拿回的是退役 manager,复活它(issue #4 一/二——
    /// 退役守卫跳过建标签成死窗口,且未注册使 ⌘T 误开新窗)
    func revive() {
        isRetired = false
    }

    // MARK: - 后台活动提示

    /// 该会话当前是否「可见」:App 前台 + 本窗口是 key 窗口 + 在选中标签里(可见输出不算未读活动)
    func isSessionVisible(_ id: UUID) -> Bool {
        NSApp.isActive
            && SessionManagerRegistry.shared.active === self
            && selectedTab?.root.leafIDs().contains(id) == true
    }

    func clearActivityForSelectedTab() {
        guard let tab = selectedTab else { return }
        for id in tab.root.leafIDs() {
            session(id)?.hasUnseenActivity = false
        }
        // 注意力只在用户真正看到该 pane(聚焦)时算处理过,同标签其它 pane 的保留
        session(tab.focusedID)?.clearAttention()
    }

    var selectedTab: PaneTab? { tabs.first { $0.id == selectedTabID } }

    /// 当前聚焦会话
    var selected: TerminalSession? {
        guard let focused = selectedTab?.focusedID else { return nil }
        return sessions.first { $0.id == focused }
    }

    var selectedID: TerminalSession.ID? { selectedTab?.focusedID }

    func session(_ id: UUID) -> TerminalSession? { sessions.first { $0.id == id } }

    // MARK: - 新建

    /// ⌘T:新标签页。默认继承当前聚焦会话的工作目录(设置可关)。
    @discardableResult
    func newTab(directory: String? = nil, scrollback: String? = nil, reattach: PtyReattach? = nil) -> TerminalSession {
        let session = makeSession(directory: directory ?? inheritedDirectory(), scrollback: scrollback, reattach: reattach)
        sessions.append(session)
        let tab = PaneTab(sessionID: session.id)
        tabs.append(tab)
        selectedTabID = tab.id
        persistOpenTabs()
        return session
    }

    /// 串口标签(v1,issue #6):无保活,不进会话快照;断开保留画面,由用户关闭
    func newSerialTab(device: String, baud: Int, localEcho: Bool = false) {
        guard let session = TerminalSession(serialDevice: device, baud: baud, localEcho: localEcho, manager: self) else {
            let alert = NSAlert()
            alert.messageText = String(localized: "无法打开串口设备")
            alert.informativeText = String(localized: "\(device) 可能被其他程序占用,或没有访问权限。")
            alert.addButton(withTitle: String(localized: "好"))
            alert.runModal()
            return
        }
        sessions.append(session)
        let tab = PaneTab(sessionID: session.id)
        tabs.append(tab)
        selectedTabID = tab.id
        persistOpenTabs()
    }

    /// 进会话快照的标签:纯串口标签跳过(无 shell 可恢复;
    /// 混合分屏里的串口叶子会退化成家目录 shell,可接受)
    var snapshotTabs: [PaneTab] {
        tabs.filter { tab in
            !tab.root.leafIDs().allSatisfy { session($0)?.isSerial == true }
        }
    }

    /// 侧边栏/命令面板打开项目:标签一旦绑定项目就一直复用它(即使中途 cd 走),
    /// 否则认领一个正处于该目录的旧标签,再否则在该目录开新标签。
    /// 绑定让「点一下切过去」始终成立,不会每点一次多开一个标签。
    func openProject(path: String) {
        if let tab = tabs.first(where: { $0.projectPath == path }) {
            selectTab(tab.id)
            return
        }
        if let tab = tabs.first(where: {
            $0.projectPath == nil && session($0.focusedID)?.workingDirectory == path
        }) {
            tab.projectPath = path
            selectTab(tab.id)
            return
        }
        newTab(directory: path)
        tabs.last?.projectPath = path
        // 项目带 .termite.yml:按它摆分屏、跑命令(内容没被信任过先确认)
        if let (config, digest) = ProjectLaunchConfig.load(projectPath: path), let tab = tabs.last {
            applyLaunchConfig(config, run: ProjectLaunchConfig.confirm(config, digest: digest, projectPath: path),
                              projectPath: path, to: tab)
        }
        // 绑定落定后才记得住归属(newTab 里 projectPath 还是空的)
        rememberSpaceTab()
        selected?.focusTerminal()
        persistOpenTabs()
    }

    /// 把刚建好的单 pane 标签按启动配置展开。auto:第一个在左,其余在右侧上下叠;
    /// columns / rows:依次并排 / 依次叠放。run=false 时只摆布局不跑命令
    private func applyLaunchConfig(_ config: ProjectLaunchConfig, run: Bool, projectPath: String, to tab: PaneTab) {
        guard let first = session(tab.focusedID) else { return }
        guard run else { return }
        var leaves: [TerminalSession] = [first]
        for (index, pane) in config.panes.enumerated() where index > 0 {
            let created = makeSession(directory: config.directory(of: pane, projectPath: projectPath))
            sessions.append(created)
            let anchor: TerminalSession
            let axis: SplitAxis
            switch config.layout {
            case .columns: (anchor, axis) = (leaves[leaves.count - 1], .horizontal)
            case .rows: (anchor, axis) = (leaves[leaves.count - 1], .vertical)
            case .auto: (anchor, axis) = index == 1 ? (first, .horizontal) : (leaves[leaves.count - 1], .vertical)
            }
            // 链式对半分会越分越窄:按剩余份数给比例,同一方向上的 pane 等宽/等高
            let sameAxisRemaining: Int
            switch config.layout {
            case .auto: sameAxisRemaining = index == 1 ? 2 : config.panes.count - index + 1
            default: sameAxisRemaining = config.panes.count - index + 1
            }
            tab.root = tab.root.splitting(leaf: anchor.id, into: created.id, axis: axis, branchID: UUID(),
                                          ratio: 1.0 / Double(sameAxisRemaining))
            leaves.append(created)
        }
        // 第一个 pane 的目录也按配置来(newTab 开在项目根)
        if let firstCwd = config.panes.first.map({ config.directory(of: $0, projectPath: projectPath) }),
           firstCwd != projectPath {
            first.sendText(" cd \(TermiteTerminalView.shellEscaped(firstCwd))\n")
        }
        for (pane, session) in zip(config.panes, leaves) {
            if let name = pane.name { session.customName = name }
            // 命令先进输入缓冲,shell 起来后自己读到
            if let command = pane.command { session.sendText(command + "\n") }
        }
        tab.focusedID = first.id
    }

    /// 标签的项目归属:显式绑定优先,否则聚焦会话 cwd 前缀匹配侧边栏项目
    /// (恢复来的 / CLI 开出的标签常无绑定,只认 projectPath 会漏掉它们)
    func projectGroup(of tab: PaneTab) -> String? {
        if let bound = tab.projectPath { return bound }
        guard let cwd = session(tab.focusedID)?.workingDirectory else { return nil }
        return ProjectStore.shared.projects.first { cwd == $0.path || cwd.hasPrefix($0.path + "/") }?.path
    }

    /// 标签归属的工作区(标签→项目→工作区链条);散标签为 nil
    func spaceID(of tab: PaneTab) -> UUID? {
        guard let group = projectGroup(of: tab),
              let project = ProjectStore.shared.projects.first(where: { $0.path == group }) else { return nil }
        return SpaceStore.shared.effectiveSpaceID(of: project)
    }

    /// 标签是否属于当前工作区:看归属项目的有效工作区;
    /// 散标签(不属于任何项目)没有侧边栏入口,藏起来就永远选不到,全工作区可见
    func tabInCurrentSpace(_ tab: PaneTab) -> Bool {
        guard let group = projectGroup(of: tab),
              let project = ProjectStore.shared.projects.first(where: { $0.path == group }) else { return true }
        return SpaceStore.shared.isVisible(project)
    }

    /// 每个工作区上次停留的标签(本窗口内):切回来时回到当时的项目,
    /// 而不是列表里最后一个匹配的标签。标签是窗口私有的,所以这份记忆也按窗口存
    @ObservationIgnored private var lastTabPerSpace: [UUID: PaneTab.ID] = [:]

    /// 记下「当前工作区停在哪个标签」;选标签、开项目后调用
    func rememberSpaceTab() {
        guard let tab = selectedTab, let space = spaceID(of: tab) else { return }
        lastTabPerSpace[space] = tab.id
    }

    /// 标签栏可见标签:当前工作区内、当前项目的 + 散标签
    var visibleTabs: [PaneTab] {
        let current = selectedTab.flatMap { projectGroup(of: $0) }
        return tabs.filter { tab in
            guard tabInCurrentSpace(tab) else { return false }
            let group = projectGroup(of: tab)
            return group == current || group == nil
        }
    }

    /// 切工作区后由 SpaceStore 通知:选中标签不在新工作区时,优先回到上次在这个
    /// 工作区停留的标签(每个工作区记住自己的项目),它没了才退回该工作区最近的标签;
    /// 一个都没有就清空选择,终端区回到欢迎面板(空工作区=白纸)
    func workspaceDidChange() {
        if let tab = selectedTab, tabInCurrentSpace(tab) { return }
        if let space = SpaceStore.shared.selected?.id,
           let remembered = lastTabPerSpace[space],
           let tab = tabs.first(where: { $0.id == remembered }), tabInCurrentSpace(tab) {
            selectTab(tab.id)
        } else if let candidate = tabs.last(where: { tabInCurrentSpace($0) }) {
            selectTab(candidate.id)
        } else {
            selectedTabID = nil
        }
    }

    /// 侧边栏移除项目:归属它的标签(含未绑定但 cwd 在项目下的)一起关,shell 一并终止。
    /// 手动移除必须清干净,否则漏掉的标签会随关窗存档在下次启动时复活
    func closeProjectTabs(path: String) {
        for tab in tabs where projectGroup(of: tab) == path {
            closeTab(tab)
        }
    }

    /// 该项目归属标签里有几个会话在跑命令(移除前的确认提示用)
    func runningCommandCount(inProject path: String) -> Int {
        tabs.filter { projectGroup(of: $0) == path }
            .flatMap { $0.root.leafIDs() }
            .filter { session($0)?.runningCommand == true }
            .count
    }

    private func inheritedDirectory() -> String? {
        let inherits = UserDefaults.standard.object(forKey: SettingsKeys.newTabInheritsCwd) as? Bool ?? true
        // 只认「当前工作区里看得见的」聚焦会话:选中标签有可能是别的工作区的隐形标签,
        // 从它继承目录,新标签就跟着落进别的工作区,建了也看不见
        let inheritable = selectedTab.map(tabInCurrentSpace) == true ? selected : nil
        if inherits, let cwd = inheritable?.workingDirectory { return cwd }
        // 欢迎页(没有可继承的会话)时:有项目就从当前工作区第一个项目的目录起,
        // 而不是落到 ~——侧边栏摆着项目还开进家目录反直觉。
        // 有会话但关了继承设置的场景不受影响,仍回家目录
        guard inheritable == nil else { return nil }
        return ProjectStore.shared.projects.first { SpaceStore.shared.isVisible($0) }?.path
    }

    /// 正在重建的是不是「用户马上要看到的」标签:false 时新会话的冷孵化进队列排队
    ///(恢复期由 restoreWindow 逐个标签设置,平时新建标签恒为 true)
    @ObservationIgnored private var pendingSpawnForeground = true

    private func makeSession(directory: String?, scrollback: String? = nil, reattach: PtyReattach? = nil) -> TerminalSession {
        let session = TerminalSession(workingDirectory: directory, restoreScrollback: scrollback,
                                      reattach: reattach, spawnForeground: pendingSpawnForeground,
                                      manager: self)
        session.onProcessExit = { [weak self, weak session] in
            guard let self, let session else { return }
            self.closePane(session)
        }
        return session
    }

    // MARK: - 分屏(可无限嵌套)

    /// 整屏重排的幕布过渡:Metal 内容截不了图(cacheDisplay 拿不到 MTKView 像素),
    /// 传统快照 crossfade 走不通;改为切换瞬间同事务落一层终端底色幕布,
    /// 折行重排/SIGWINCH 轻推全在幕后完成,幕布再淡出——眼睛只看到内容柔和淡入
    var relayoutVeilVisible = false
    /// 快速连按时只认最后一次切换的揭幕计划
    private var relayoutVeilGeneration = 0

    private func runRelayoutVeil(for tab: PaneTab) {
        relayoutVeilVisible = true
        relayoutVeilGeneration += 1
        let generation = relayoutVeilGeneration
        // 分档:纯 shell 布局+重绘 0.2s 内落定,幕布提前揭;
        // 备用屏 TUI 要等 nudge 的双 SIGWINCH 唤醒(0.45+0.15s),用足 0.45s
        let hasTUI = tab.root.leafIDs().contains {
            session($0)?.terminalView.getTerminal().isCurrentBufferAlternate == true
        }
        let hold = hasTUI ? 0.45 : 0.2
        DispatchQueue.main.asyncAfter(deadline: .now() + hold) { [weak self] in
            guard let self, self.relayoutVeilGeneration == generation else { return }
            withAnimation(.easeOut(duration: 0.22)) {
                self.relayoutVeilVisible = false
            }
        }
    }

    /// 指定 pane 的最大化(工具栏按钮 / 右键菜单):先把焦点交给它再放大,
    /// 免得点了 A 却放大了别处的 B
    func toggleMaximizePane(_ sessionID: UUID) {
        guard let tab = selectedTab, tab.root.leafIDs().contains(sessionID) else { return }
        if tab.maximizedID == nil, tab.focusedID != sessionID { focusPane(sessionID) }
        toggleMaximizePane()
    }

    /// ⇧⌘↩:临时最大化当前 pane / 还原分屏布局
    func toggleMaximizePane() {
        guard let tab = selectedTab, tab.root.leafIDs().count > 1 else { return }
        runRelayoutVeil(for: tab)
        tab.isCarousel = false
        tab.maximizedID = tab.maximizedID == nil ? tab.focusedID : nil
        persistOpenTabs()
        nudgePanesAfterRelayout(tab)
    }

    /// ⇧⌘\:巡视模式开关——所有 pane 等宽横排分页滑动,再按一次还原分屏布局
    func toggleCarousel() {
        guard let tab = selectedTab, tab.root.leafIDs().count > 1 else { return }
        runRelayoutVeil(for: tab)
        tab.maximizedID = nil
        tab.isCarousel.toggle()
        selected?.focusTerminal()
        nudgePanesAfterRelayout(tab)
    }

    /// 巡视/最大化整屏重排的动画会连发中间尺寸的 SIGWINCH,部分 TUI(grok cli 等)
    /// 漏掉末次重绘停在空白。布局落定后给每个 pane 补一记尺寸轻推,强制按最终尺寸重画。
    /// 不再全量重启 Metal 渲染器:当年治的「搬家停摆」根因是孤儿态重建出死图层,
    /// 已由宿主容器回收注册表 + restartMetalRenderer 护栏根治;全量关开本身
    /// 会让每个 pane 肉眼可见地闪一下(巡视切换「抖动」反馈的元凶)
    private func nudgePanesAfterRelayout(_ tab: PaneTab) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
            guard let self else { return }
            for id in tab.root.leafIDs() {
                guard let session = self.session(id) else { continue }
                session.kickRedraw()
                session.terminalView.needsDisplay = true
            }
        }
    }

    /// 巡视模式 ⌘←→ 翻页;非巡视时不动作(菜单项吞掉按键也无副作用,终端本就不用 ⌘方向键)
    func carouselPage(_ direction: PaneDirection) {
        guard selectedTab?.isCarousel == true else {
            // 不在巡视时 ⌘←/⌘→ 还给终端:按 Ghostty/iTerm2 惯例发 ^A / ^E(行首 / 行尾)
            switch direction {
            case .left: selected?.sendText("\u{01}")
            case .right: selected?.sendText("\u{05}")
            default: break
            }
            return
        }
        focusNeighborPane(direction)
    }

    /// ⌘D / ⌘⇧D / 右键:在当前聚焦 pane 上再分出一个 pane(继承 cwd)。每次都新增,支持嵌套。
    func splitFocused(axis: SplitAxis) {
        guard let tab = selectedTab, let current = selected else { return }
        let secondary = makeSession(directory: inheritedDirectory())
        sessions.append(secondary)
        paneInsertEdge = axis == .horizontal ? .right : .bottom
        Self.animatePaneLayout {
            tab.maximizedID = nil
            tab.root = tab.root.splitting(leaf: current.id, into: secondary.id, axis: axis, branchID: UUID())
            tab.focusedID = secondary.id
        }
        persistOpenTabs()
    }

    // MARK: - 分屏布局动画

    /// 最近一次新增 pane 所在的边:新 pane 的入场方向(从分割线那侧滑入)
    @ObservationIgnored var paneInsertEdge: PaneDropEdge = .right

    static let paneLayoutAnimation = Animation.spring(response: 0.32, dampingFraction: 0.86)

    /// 分屏树的结构/比例变化都走这里:spring 动画 + 动画期间冻结终端行列,结束只 resize 一次。
    /// 系统开了「减弱动态效果」就直接跳
    static func animatePaneLayout(_ changes: () -> Void) {
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            changes()
            return
        }
        PaneResizeGate.hold()
        withAnimation(paneLayoutAnimation, completionCriteria: .logicallyComplete, changes) {
            PaneResizeGate.release()
        }
    }

    /// 右键「在新 Worktree 中分屏」:新建分支或检出已有分支,分屏进入,分屏名=分支名。
    /// 并行 agent 各占一个工作树,diff 不再互相污染
    func splitIntoWorktree(_ target: WorktreeService.Target, axis: SplitAxis) {
        guard let current = selected, let cwd = current.workingDirectory else { return }
        Task { [weak self] in
            guard let self else { return }
            do {
                let path = try await WorktreeService.add(near: cwd, target: target)
                guard let tab = self.selectedTab, self.session(current.id) != nil else { return }
                let secondary = self.makeSession(directory: path)
                secondary.customName = target.branchName
                self.sessions.append(secondary)
                self.paneInsertEdge = axis == .horizontal ? .right : .bottom
                Self.animatePaneLayout {
                    tab.maximizedID = nil
                    tab.root = tab.root.splitting(leaf: current.id, into: secondary.id,
                                                  axis: axis, branchID: UUID())
                    tab.focusedID = secondary.id
                }
                self.persistOpenTabs()
            } catch {
                Self.presentWorktreeFailure(String(localized: "Worktree 创建失败"), error)
            }
        }
    }

    /// 「清理此 Worktree」:git worktree remove 后关闭该分屏;
    /// 未提交改动会先失败,给「强制删除」的二次机会。分支保留供合并
    func removeWorktreeAndClose(_ session: TerminalSession) {
        guard let cwd = session.workingDirectory,
              let root = WorktreeService.linkedWorktreeRoot(of: cwd) else { return }
        Task { [weak self] in
            do {
                try await WorktreeService.remove(worktreePath: root, force: false)
                self?.closePane(session)
            } catch {
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = String(localized: "Worktree 清理失败")
                alert.informativeText = error.localizedDescription
                alert.addButton(withTitle: String(localized: "强制删除(丢弃未提交改动)"))
                alert.addButton(withTitle: String(localized: "取消"))
                guard alert.runModal() == .alertFirstButtonReturn else { return }
                do {
                    try await WorktreeService.remove(worktreePath: root, force: true)
                    self?.closePane(session)
                } catch {
                    Self.presentWorktreeFailure(String(localized: "Worktree 清理失败"), error)
                }
            }
        }
    }

    private static func presentWorktreeFailure(_ title: String, _ error: Error) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = error.localizedDescription
        alert.runModal()
    }

    /// 拖拽分隔条 / 切焦点等高频变化:合并持久化
    func layoutChangedSoon() {
        SessionManagerRegistry.shared.persistAllOpenTabsSoon()
    }

    /// ⌘⌥方向键:按几何位置把焦点移到相邻 pane;巡视模式下左右即翻页(横排序)
    /// ⌃⌥⌘方向键:把离焦点最近的同轴分隔条朝方向键移动 5%(巡视/最大化时不动布局)
    func resizeFocusedPane(_ direction: PaneDirection) {
        guard let tab = selectedTab, !tab.isCarousel, tab.maximizedID == nil,
              let resized = tab.root.resizing(leaf: tab.focusedID, direction: direction) else { return }
        Self.animatePaneLayout { tab.root = resized }
        layoutChangedSoon()
    }

    func focusNeighborPane(_ direction: PaneDirection) {
        guard let tab = selectedTab else { return }
        let next: UUID?
        if tab.isCarousel {
            let leaves = tab.root.leafIDs()
            guard let index = leaves.firstIndex(of: tab.focusedID) else { return }
            switch direction {
            case .left, .up: next = index > 0 ? leaves[index - 1] : nil
            case .right, .down: next = index + 1 < leaves.count ? leaves[index + 1] : nil
            }
        } else {
            next = tab.root.neighborLeaf(of: tab.focusedID, direction: direction)
        }
        guard let next else { return }
        tab.focusedID = next
        session(next)?.focusTerminal()
        session(next)?.clearAttention()
    }

    /// 双击 / 右键重命名标签:空名回落聚焦会话的自动标题
    func renameTab(_ tab: PaneTab, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        tab.customTitle = trimmed.isEmpty ? nil : trimmed
        tab.isRenaming = false
        persistOpenTabs()
    }

    /// 标签 chip 拖拽重排:把 id 移到 target 当前的位置
    func moveTab(_ id: PaneTab.ID, before targetID: PaneTab.ID) {
        guard id != targetID,
              let from = tabs.firstIndex(where: { $0.id == id }) else { return }
        let tab = tabs.remove(at: from)
        let insertAt = tabs.firstIndex(where: { $0.id == targetID }) ?? min(from, tabs.count)
        tabs.insert(tab, at: insertAt)
        persistOpenTabs()
    }

    /// 拖到目标 chip 右侧(拖排手势向右越过邻居;before 变体覆盖不了队尾)
    func moveTab(_ id: PaneTab.ID, after targetID: PaneTab.ID) {
        guard id != targetID,
              let from = tabs.firstIndex(where: { $0.id == id }) else { return }
        let tab = tabs.remove(at: from)
        let insertAt = tabs.firstIndex(where: { $0.id == targetID }).map { $0 + 1 } ?? min(from, tabs.count)
        tabs.insert(tab, at: insertAt)
        persistOpenTabs()
    }

    /// 有命令在跑的会话数(关窗/退出确认用)
    var runningCommandCount: Int {
        sessions.filter(\.runningCommand).count
    }

    /// 标签 chip 右键「移到新窗口」:把整个标签(含所有 pane 会话)交给注册表待领养,
    /// 随后由视图层 openWindow,新窗口的 manager 恢复时优先领养
    func detachTabToNewWindow(_ tab: PaneTab) {
        guard tabs.count > 1, let index = tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        let ids = tab.root.leafIDs()
        let moving = sessions.filter { ids.contains($0.id) }
        sessions.removeAll { ids.contains($0.id) }
        tabs.remove(at: index)
        if selectedTabID == tab.id { selectedTabID = tabs.last?.id }
        SessionManagerRegistry.shared.pendingAdoptTab = (tab, moving)
        persistOpenTabs()
    }

    // MARK: - 拖标签进 pane 分屏

    /// 每个 pane 在窗口里的位置(SwiftUI 全局坐标,左上原点);拖标签分屏时命中测试用
    @ObservationIgnored var paneFrames: [UUID: CGRect] = [:]
    /// 拖标签分屏进行中:被拖的标签与预览落点(pane 视图据此画半边高亮)
    var tabSplitDrag: TabSplitDrag?

    struct TabSplitDrag: Equatable {
        let sourceTabID: PaneTab.ID
        /// 拖动前选中的标签:进入分屏模式后终端区切回它,落点在它的 pane 上
        let hostTabID: PaneTab.ID
        var target: UUID?
        var edge: PaneDropEdge = .right
    }

    /// 标签被拖离标签栏:切回原先的标签作为落点宿主。没有别的标签可并入时不进入
    func beginTabSplitDrag(source: PaneTab.ID, host: PaneTab.ID?) {
        guard let host, host != source, tabs.contains(where: { $0.id == host }) else { return }
        tabSplitDrag = TabSplitDrag(sourceTabID: source, hostTabID: host)
        selectedTabID = host
    }

    /// 拖动中:windowPoint 为窗口内左上原点坐标
    func updateTabSplitDrag(windowPoint: CGPoint) {
        guard var drag = tabSplitDrag, let host = tabs.first(where: { $0.id == drag.hostTabID }) else { return }
        let hit = host.root.leafIDs().first { paneFrames[$0]?.contains(windowPoint) == true }
        drag.target = hit
        if let hit, let frame = paneFrames[hit] {
            drag.edge = PaneDropEdge.nearest(to: windowPoint, in: frame)
        }
        if drag != tabSplitDrag { tabSplitDrag = drag }
    }

    /// 松手:落在 pane 上就把被拖标签整棵树并进去;落空则还原,回到被拖的标签
    func endTabSplitDrag() {
        guard let drag = tabSplitDrag else { return }
        tabSplitDrag = nil
        guard let source = tabs.first(where: { $0.id == drag.sourceTabID }),
              let host = tabs.first(where: { $0.id == drag.hostTabID }),
              let target = drag.target else {
            selectTab(drag.sourceTabID)
            return
        }
        paneInsertEdge = drag.edge
        Self.animatePaneLayout {
            host.maximizedID = nil
            host.isCarousel = false
            host.root = host.root.inserting(source.root, at: target, edge: drag.edge)
            host.focusedID = source.focusedID
            tabs.removeAll { $0.id == source.id }
            selectedTabID = host.id
        }
        session(source.focusedID)?.focusTerminal()
        rememberSpaceTab()
        persistOpenTabs()
        layoutChangedSoon()
    }

    /// 点击某个 pane 聚焦它
    func focusPane(_ sessionID: UUID) {
        guard let tab = tabs.first(where: { $0.root.leafIDs().contains(sessionID) }) else { return }
        ShellSpawnQueue.shared.promote([sessionID])
        selectedTabID = tab.id
        tab.focusedID = sessionID
        session(sessionID)?.focusTerminal()
        clearActivityForSelectedTab()
        layoutChangedSoon()
    }

    // MARK: - 关闭

    /// ⌘W:关闭当前聚焦的 pane(有命令在跑需确认)
    func requestCloseCurrent() {
        guard let session = selected else { return }
        requestClose(session)
    }

    func requestClose(_ session: TerminalSession) {
        let needsConfirm = UserDefaults.standard.object(forKey: SettingsKeys.confirmBeforeClosingTab) as? Bool ?? true
        if session.runningCommand, needsConfirm {
            pendingCloseSession = session
        } else {
            closePane(session)
        }
    }

    /// 关闭单个 pane:从其所在标签的树里移除并塌缩;标签空了则整标签移除
    func closePane(_ session: TerminalSession) {
        // 归属组要赶在 shutdown 之前取:projectGroup 靠会话 cwd 兜底,会话移除就取不到了
        let owner = tabs.first { $0.root.leafIDs().contains(session.id) }
        let closedGroup = owner.flatMap { projectGroup(of: $0) }
        session.shutdown()
        sessions.removeAll { $0.id == session.id }
        guard let tab = owner else {
            persistOpenTabs(); return
        }
        if tab.maximizedID == session.id { tab.maximizedID = nil }
        let neighbor = tab.root.neighborLeaf(of: session.id)
        if let newRoot = tab.root.removing(leaf: session.id) {
            Self.animatePaneLayout {
                tab.root = newRoot
                if tab.focusedID == session.id { tab.focusedID = neighbor ?? newRoot.firstLeaf }
            }
            // 键盘焦点交接:firstResponder 还挂在刚拆掉的视图上,不接手就死键盘。
            // 简单布局以前能自愈是运气——树塌缩恰好让幸存视图重挂窗触发
            // viewDidMoveToWindow 抢焦点;复杂布局邻居不搬家,谁也不接
            if selectedTabID == tab.id { self.session(tab.focusedID)?.focusTerminal() }
        } else {
            tabs.removeAll { $0.id == tab.id }
            if selectedTabID == tab.id {
                selectSuccessor(closedGroup: closedGroup)
                // 后继标签的视图未挂窗时这里是空操作,viewDidMoveToWindow 兜底
                selected?.focusTerminal()
            }
        }
        persistOpenTabs()
    }

    /// 关闭选中标签后的后继:**同项目组优先**——标签条不换组,连按 ⌘W 就是
    /// 「一个一个关」;组里没有了才落到当前工作区最近的标签(换组);
    /// 工作区也空了就置空,终端区回欢迎页。⌘W(closePane)与标签 ×(closeTab)
    /// 两条关闭路径共用,谁也不许再拿 tabs.last 兜底——那会悄悄选中别的
    /// 工作区的隐形标签,标签条整组消失,像一次关掉了一串
    private func selectSuccessor(closedGroup: String?) {
        if let same = tabs.last(where: { tabInCurrentSpace($0) && projectGroup(of: $0) == closedGroup }) {
            selectedTabID = same.id
        } else {
            selectedTabID = tabs.last { tabInCurrentSpace($0) }?.id
        }
    }

    /// 整个标签关闭(标签 chip 的 ×):有命令在跑时确认后连同其所有 pane 一起关
    func requestCloseTab(_ tab: PaneTab) {
        let needsConfirm = UserDefaults.standard.object(forKey: SettingsKeys.confirmBeforeClosingTab) as? Bool ?? true
        let anyRunning = tab.root.leafIDs().contains { session($0)?.runningCommand == true }
        if anyRunning, needsConfirm {
            pendingCloseTab = tab
        } else {
            closeTab(tab)
        }
    }

    func closeTab(_ tab: PaneTab) {
        let closedGroup = projectGroup(of: tab)
        for id in tab.root.leafIDs() {
            if let s = session(id) { s.shutdown() }
            sessions.removeAll { $0.id == id }
        }
        tabs.removeAll { $0.id == tab.id }
        if selectedTabID == tab.id {
            selectSuccessor(closedGroup: closedGroup)
            selected?.focusTerminal()
        }
        persistOpenTabs()
    }

    // ⌘W 关到最后一个标签停在欢迎页,窗口与侧边栏保留(2026-08-03 改,
    // 推翻 issue #2 的关窗惯例):⌘W 是杀会话的危险键,欢迎页是安全垫;
    // 想跳过欢迎页的用户开「空窗口自动新建终端」设置

    // MARK: - 选择

    func selectTab(_ id: PaneTab.ID) {
        guard let tab = tabs.first(where: { $0.id == id }) else { return }
        // 还在排队等冷孵化的 pane:用户点开了就插队(人在等)
        ShellSpawnQueue.shared.promote(tab.root.leafIDs())
        selectedTabID = id
        rememberSpaceTab()
        selected?.focusTerminal()
        clearActivityForSelectedTab()
        layoutChangedSoon()
    }

    /// ⌘1-9(按标签栏可见顺序,与过滤后的 chips 一致)
    func select(index: Int) {
        let visible = visibleTabs
        guard visible.indices.contains(index) else { return }
        selectTab(visible[index].id)
    }

    func requestSearch(query: String? = nil) {
        guard selected != nil else { return }
        searchSeedQuery = query
        searchRequestToken += 1
    }

    /// 记录/停止记录当前会话到文件(记录时弹保存面板选路径)
    func toggleSessionLogging() {
        guard let session = selected else { return }
        if session.isLogging {
            session.stopLogging()
            return
        }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText, .log]
        let stamp = Date().formatted(.iso8601.year().month().day().dateSeparator(.dash))
        panel.nameFieldStringValue = "termite-\(session.displayTitle)-\(stamp).log"
        panel.message = String(localized: "选择会话录制文件的保存位置")
        if panel.runModal() == .OK, let url = panel.url {
            session.startLogging(to: url)
        }
    }

    // MARK: - 广播输入

    /// 焦点 pane 的键入 → 同步到同标签其它 pane(仅广播开启时)
    func broadcastInput(from sessionID: UUID, bytes: [UInt8]) {
        guard let tab = tabs.first(where: { $0.root.leafIDs().contains(sessionID) }),
              tab.isBroadcasting else { return }
        for id in tab.root.leafIDs() where id != sessionID {
            guard let target = session(id) else { continue }
            // 广播是 Mac 在操作:被远端接管的 pane 先夺回,不然广播进去了、网格还归着对方
            if target.remoteController != nil {
                RemoteSessionHub.shared.reclaimControl(sessionID: id)
            }
            target.sendRawInput(bytes)
            // 广播键入也是在回应它,注意力视为已处理
            target.clearAttention()
        }
    }

    /// 切换当前标签的广播输入(需 ≥2 个 pane 才有意义)
    func toggleBroadcast() {
        guard let tab = selectedTab, tab.root.leafIDs().count > 1 else { return }
        tab.isBroadcasting.toggle()
    }

    var isBroadcasting: Bool { selectedTab?.isBroadcasting ?? false }

    // MARK: - 工作区模板

    /// 捕获当前所有标签的布局(分屏树 + 比例 + 各 pane cwd)
    func captureWorkspaceTabs() -> [WorkspaceNode] {
        tabs.map { encodeNode($0.root, scrollbackDirectory: nil) }
    }

    /// scrollbackDirectory 非空时,顺带把各 pane 的缓冲区快照写盘并在节点上留引用
    func encodeNode(_ node: PaneNode, scrollbackDirectory: URL?) -> WorkspaceNode {
        switch node {
        case .leaf(let sid):
            let encoded = WorkspaceNode(cwd: session(sid)?.workingDirectory)
            // 保活票据:重启后凭 (会话 ID, 已消费偏移) 无缝接回守护进程里的 shell
            //(回落本地的会话沿用孤儿票据,真身才不会被下次启动当孤儿收养成重复标签)
            let ticket = session(sid)?.persistableReattach
            encoded.ptyID = ticket?.id
            encoded.ptyOffset = ticket?.offset
            encoded.ptyModes = ticket?.modes
            encoded.paneName = session(sid)?.customName
            if let scrollbackDirectory,
               let text = session(sid)?.scrollbackSnapshot() {
                let name = UUID().uuidString + ".txt"
                let url = scrollbackDirectory.appendingPathComponent(name)
                if (try? text.write(to: url, atomically: true, encoding: .utf8)) != nil {
                    encoded.scrollbackFile = name
                }
            }
            return encoded
        case .branch(_, let axis, let ratio, let a, let b):
            return WorkspaceNode(
                axis: axis == .horizontal ? "h" : "v",
                ratio: ratio,
                first: encodeNode(a, scrollbackDirectory: scrollbackDirectory),
                second: encodeNode(b, scrollbackDirectory: scrollbackDirectory)
            )
        }
    }

    /// 会话恢复用的标签快照:布局树 + 焦点/最大化 pane(按叶子 DFS 序号)
    func encodeTabState(_ tab: PaneTab, scrollbackDirectory: URL?) -> SavedTabState {
        let leaves = tab.root.leafIDs()
        return SavedTabState(
            root: encodeNode(tab.root, scrollbackDirectory: scrollbackDirectory),
            focusedLeafIndex: leaves.firstIndex(of: tab.focusedID),
            maximizedLeafIndex: tab.maximizedID.flatMap { leaves.firstIndex(of: $0) },
            projectPath: tab.projectPath,
            customTitle: tab.customTitle
        )
    }

    /// 打开工作区:逐标签重建分屏布局(目录已不存在的 pane 退回默认目录)
    func openWorkspace(_ workspace: Workspace) {
        for tabNode in workspace.tabs {
            openTab(from: tabNode)
        }
    }

    /// 从布局节点重建一个标签(工作区模板与会话恢复共用;节点带 scrollback 引用则回灌)
    func openTab(from node: WorkspaceNode) {
        let firstLeaf = node.firstLeafNode
        let first = newTab(directory: validDirectory(firstLeaf.cwd),
                           scrollback: restoredScrollback(firstLeaf),
                           reattach: reattachTicket(firstLeaf))
        first.customName = firstLeaf.paneName
        guard let tab = tabs.last, tab.root.leafIDs() == [first.id] else { return }
        buildSplits(node, existingLeaf: first.id, in: tab)
        tab.focusedID = first.id
    }

    /// 会话恢复:重建标签后按叶子序号找回焦点与最大化 pane
    /// (重建的树形状与快照一致,DFS 序号即可映射回会话)
    func openTab(from state: SavedTabState) {
        let countBefore = tabs.count
        openTab(from: state.root)
        guard tabs.count > countBefore, let tab = tabs.last else { return }
        tab.projectPath = state.projectPath
        tab.customTitle = state.customTitle
        let leaves = tab.root.leafIDs()
        if let index = state.focusedLeafIndex, leaves.indices.contains(index) {
            tab.focusedID = leaves[index]
        }
        if let index = state.maximizedLeafIndex, leaves.indices.contains(index), leaves.count > 1 {
            tab.maximizedID = leaves[index]
        }
    }

    private func reattachTicket(_ node: WorkspaceNode) -> PtyReattach? {
        guard let ptyID = node.ptyID else { return nil }
        return PtyReattach(id: ptyID, offset: node.ptyOffset ?? 0, modes: node.ptyModes)
    }

    private func restoredScrollback(_ node: WorkspaceNode) -> String? {
        guard let file = node.scrollbackFile else { return nil }
        let url = SessionManagerRegistry.restoreDirectory.appendingPathComponent(file)
        return try? String(contentsOf: url, encoding: .utf8)
    }

    /// 递归补分屏:existingLeaf 是 node 的 first-leaf 位置上已存在的会话
    private func buildSplits(_ node: WorkspaceNode, existingLeaf: UUID, in tab: PaneTab) {
        guard let axisRaw = node.axis, let a = node.first, let b = node.second else { return }
        let bLeaf = b.firstLeafNode
        let secondary = makeSession(directory: validDirectory(bLeaf.cwd),
                                    scrollback: restoredScrollback(bLeaf),
                                    reattach: reattachTicket(bLeaf))
        secondary.customName = bLeaf.paneName
        sessions.append(secondary)
        tab.root = tab.root.splitting(
            leaf: existingLeaf,
            into: secondary.id,
            axis: axisRaw == "h" ? .horizontal : .vertical,
            branchID: UUID(),
            ratio: node.ratio ?? 0.5
        )
        buildSplits(a, existingLeaf: existingLeaf, in: tab)
        buildSplits(b, existingLeaf: secondary.id, in: tab)
    }

    private func validDirectory(_ path: String?) -> String? {
        guard let path else { return nil }
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
        return (exists && isDirectory.boolValue) ? path : nil
    }

    // MARK: - 会话恢复(每标签记首 pane 的 cwd,跨窗口聚合由注册表负责)

    /// cwd 变化时(OSC 7)顺手刷新持久化
    func workingDirectoryChanged() {
        persistOpenTabs()
    }

    private func persistOpenTabs() {
        SessionManagerRegistry.shared.persistAllOpenTabs()
    }

    /// 窗口首次出现时调用。第一个窗口读档:自己恢复第一组标签,其余窗口的状态挂起到注册表,
    /// 返回它们的窗口 key 由视图层逐个 openWindow;后续窗口先认领挂起状态,没有才开默认标签。
    /// 返回值:需要视图层补开的窗口 key 列表(仅首窗口恢复多窗口状态时非空)
    @discardableResult
    func restoreOrCreateInitialTabs(windowKey: UUID? = nil) -> [UUID] {
        guard !isRetired, tabs.isEmpty else { return [] }
        // 「空窗口自动新建终端」只在窗口打开这一刻补一次。以前挂在欢迎页的
        // onAppear 上,于是关掉最后一个标签→窗口变空→欢迎页出现→立刻又补一个,
        // 标签看起来永远关不掉(issue #7)。走完下面所有分支后统一补
        defer { autoCreateTabIfNeeded() }
        let registry = SessionManagerRegistry.shared
        // 「移到新窗口」的标签优先领养
        if let adoption = registry.takePendingAdoptTab() {
            for session in adoption.sessions {
                session.manager = self
                sessions.append(session)
            }
            tabs.append(adoption.tab)
            selectedTabID = adoption.tab.id
            persistOpenTabs()
            return []
        }
        // 多窗口恢复:本窗口是首窗口 openWindow 开出来的后续窗口,认领自己那份状态
        if let windowKey, let pending = registry.takePendingWindowState(for: windowKey) {
            restoreWindow(from: pending)
            registry.windowRestoreFinished()
            return []
        }
        // 单测宿主不读用户存档:避免把真实会话在测试现场重建一遍(也不该收养孤儿)
        let isTesting = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        let enabled = (UserDefaults.standard.object(forKey: SettingsKeys.restoreSessions) as? Bool ?? true)
            && !isTesting
        guard enabled, registry.isFirst(self) else {
            // 没内容就停在欢迎页(开了「空窗口自动新建终端」的由上面的 defer 补);
            // 单测宿主保留自动建标签的旧行为,用例假定初始有一个标签
            if isTesting {
                newTab()
            }
            return []
        }
        var claimedPtyIDs: Set<UUID> = []
        var extraWindowKeys: [UUID] = []
        if let state = SessionManagerRegistry.loadSavedState(), !state.windows.isEmpty {
            // 全部窗口的保活会话都算已认领:孤儿收养不能抢走还没开出来的窗口的会话
            claimedPtyIDs = Set(state.allPtyIDs)
            for window in state.windows.dropFirst() {
                extraWindowKeys.append(registry.stashPendingWindowState(window))
            }
            restoreWindow(from: state.windows[0])
            // 上次的 key 窗口找回来(后续窗口开出后会抢走焦点,延迟纠正)
            if let active = state.activeWindowIndex, active > 0 || !extraWindowKeys.isEmpty {
                registry.scheduleActiveWindowFocus(managerIndex: active)
            }
        }
        // 存档为空不再兜底 newTab:冷启动什么都没有就是欢迎页
        // Dock 拖放 / CLI 冷启动送进来的目录,追加为新标签并选中
        for dir in SessionManagerRegistry.shared.takePendingOpenDirectories() {
            newTab(directory: validDirectory(dir))
        }
        // 守护进程里 app 状态没记到的活会话(崩溃丢状态等):收养成新标签,不留隐形僵尸
        Task { await adoptOrphanHostSessions(claimed: claimedPtyIDs) }
        return extraWindowKeys
    }

    /// 开了「空窗口自动新建终端」且这个窗口开出来确实一个标签都没有时,补一个 shell。
    /// 只在窗口打开时调用——⌘W 关到最后一个标签必须能停在欢迎页(issue #7)
    private func autoCreateTabIfNeeded() {
        guard tabs.isEmpty,
              UserDefaults.standard.bool(forKey: SettingsKeys.autoNewTabOnEmpty) else { return }
        newTab()
    }

    /// 按单个窗口的存档重建:标签 + 选中标签 + 窗口 frame(frame 挂起到 bind 时应用)
    private func restoreWindow(from state: SavedWindowState) {
        LaunchTrace.mark("restore.begin", "tabs=\(state.tabs.count)")
        SessionManagerRegistry.shared.setPendingFrame(state.frame, for: self)
        let selectedIndex = state.selectedIndex ?? 0
        // 选中标签先重建:它的 attach/create 要抢在其余标签之前发出。按存档顺序
        // 一路建下来的话,选中标签排第 24 位就得等前 23 个标签的视图与回灌做完
        let buildOrder = [selectedIndex] + state.tabs.indices.filter { $0 != selectedIndex }
        var builtTabs: [Int: UUID] = [:]
        for index in buildOrder where state.tabs.indices.contains(index) {
            // 冷孵化排队:只有选中标签(用户正盯着的)立即起,其余进队列
            // ——批量恢复时几十个 zsh 同时冷启动,连选中标签都被拖慢一倍
            pendingSpawnForeground = index == selectedIndex
            let countBefore = tabs.count
            openTab(from: state.tabs[index])
            if tabs.count > countBefore, let tab = tabs.last { builtTabs[index] = tab.id }
        }
        pendingSpawnForeground = true
        // 上面是「选中优先」的构造顺序,标签栏该按存档顺序排,这里归位
        let savedPosition = Dictionary(uniqueKeysWithValues: builtTabs.map { ($0.value, $0.key) })
        tabs.sort { (savedPosition[$0.id] ?? .max) < (savedPosition[$1.id] ?? .max) }
        selectedTabID = builtTabs[selectedIndex] ?? tabs.first?.id
        // 视图挂载后把键盘焦点交给选中终端(恢复路径没有点击事件可依赖)。
        // 挂载时机由 TermiteTerminalView.viewDidMoveToWindow 兜住,这里补两拍:
        // 视图已就位就立刻拿到焦点,再留一次延迟重试防挂载晚于这一拍
        DispatchQueue.main.async { [weak self] in self?.selected?.focusTerminal() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.selected?.focusTerminal()
        }
        LaunchTrace.mark("restore.end", "panes=\(sessions.count)")
        // 重建完成的完整布局(分屏/焦点/最大化)立即落盘:
        // newTab 触发的中途快照只有首 pane,恢复完就崩溃的话存档会退化
        persistOpenTabs()
    }

    /// 孤儿保活会话收养:LIST 守护进程 → 不在恢复名单里的活会话开新标签接回,
    /// 死会话清掉记录。守护进程没在跑就不拉起(没有守护进程自然没有孤儿)。
    private func adoptOrphanHostSessions(claimed: Set<UUID>) async {
        guard PtyHostClient.keepAliveEnabled else { return }
        let client = PtyHostClient.shared
        guard await client.ensureReady(spawnIfNeeded: false),
              let listing = await client.list() else { return }
        // 本次启动自建/已接回的会话不是孤儿:LIST 里 attached 的必然绑在本连接上
        // (守护进程单队列,无竞态);老守护进程没有 attached 字段,用本地活会话兜底,
        // 否则恢复期间自建的会话会被当孤儿二次收养(双重 ATTACH 会打断传输)
        let liveLocalIDs = Set(SessionManagerRegistry.shared.allSessions.compactMap(\.hostPtyID))
        for info in listing
        where !claimed.contains(info.id) && info.attached != true && !liveLocalIDs.contains(info.id) {
            if client.isCondemned(info.id) {
                // 上一程被 ⌘W 关掉但 kill 丢在断掉的传输里:补刀,绝不收养
                //(收养它 = 用户反馈的「关掉的标签重启后全复活」,issue #9)
                client.kill(id: info.id)
            } else if info.alive {
                newTab(directory: validDirectory(info.cwd),
                       reattach: PtyReattach(id: info.id, offset: info.headOffset))
            } else {
                client.kill(id: info.id)
            }
        }
        // 已从守护进程消失的死刑记录清掉,名单不无限膨胀
        client.pruneCondemned(listing: listing)
    }

    /// 调试:把所有会话的视图状态与缓冲区尾部导出到 /tmp(排查渲染/输入问题)
    func dumpDebugInfo() {
        var out = "== Termite debug \(Date()) ==\n"
        for (tabIndex, tab) in tabs.enumerated() {
            for sid in tab.root.leafIDs() {
                guard let session = session(sid) else { continue }
                let view = session.terminalView
                let terminal = view.getTerminal()
                out += """
                tab#\(tabIndex) selected=\(tab.id == selectedTabID) focused=\(tab.focusedID == sid)
                  cwd=\(session.workingDirectory ?? "-") state=\(session.state)
                  inWindow=\(view.window != nil) frame=\(NSStringFromRect(view.frame)) superview=\(view.superview != nil)
                  cols=\(terminal.cols) rows=\(terminal.rows) firstResponder=\(view.window?.firstResponder === view)
                --- buffer tail ---
                \(session.debugBufferTail())
                ==========

                """
            }
        }
        try? out.write(toFile: "/tmp/termite-debug-buffers.txt", atomically: true, encoding: .utf8)
    }

    /// 录制当前会话为 asciinema .cast(可用任意播放器/termite 回放)
    func toggleCastRecording() {
        guard let session = selected else { return }
        if session.isCasting {
            session.stopCasting()
            return
        }
        let panel = NSSavePanel()
        if let castType = UTType(filenameExtension: "cast") {
            panel.allowedContentTypes = [castType]
        }
        let stamp = Date().formatted(.iso8601.year().month().day().dateSeparator(.dash))
        panel.nameFieldStringValue = "termite-\(session.displayTitle)-\(stamp).cast"
        panel.message = String(localized: "选择 asciinema 录制文件的保存位置")
        if panel.runModal() == .OK, let url = panel.url {
            session.startCasting(to: url)
        }
    }
}
