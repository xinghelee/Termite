import SwiftUI
import UniformTypeIdentifiers

/// 退出确认:有命令在跑时 ⌘Q 先弹确认(设置里的「关闭确认」总开关控制)
final class TermiteAppDelegate: NSObject, NSApplicationDelegate {
    /// 菜单栏图标在这里接管:NSStatusItem 必须等 app 启动完成后创建。
    /// 在 App.init(NSApplicationMain 之前)创建有间歇性启动卡死的风险
    func applicationDidFinishLaunching(_ notification: Notification) {
        MainActor.assumeIsolated {
            MenuBarItemController.shared.start()
        }
    }

    /// Dock 拖文件夹 / `open -a Termite <dir>`(termite CLI):在该目录开新标签
    func application(_ application: NSApplication, open urls: [URL]) {
        MainActor.assumeIsolated {
            let dirs = urls.compactMap { url -> String? in
                var isDirectory: ObjCBool = false
                guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return nil }
                // 拖的是文件就开在其所在目录
                return isDirectory.boolValue ? url.path : url.deletingLastPathComponent().path
            }
            guard !dirs.isEmpty else { return }
            let registry = SessionManagerRegistry.shared
            if registry.managers.isEmpty {
                // 冷启动:窗口还没建,排队给恢复流程消费
                registry.pendingOpenDirectories.append(contentsOf: dirs)
            } else {
                for dir in dirs {
                    registry.active.newTab(directory: dir)
                }
                NSApp.activate(ignoringOtherApps: true)
                NSApp.windows.first { $0.identifier?.rawValue.hasPrefix("main") == true }?
                    .makeKeyAndOrderFront(nil)
            }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            let confirmEnabled = UserDefaults.standard.object(forKey: SettingsKeys.confirmBeforeClosingTab) as? Bool ?? true
            let runningSessions = SessionManagerRegistry.shared.allSessions.filter(\.runningCommand)
            // 保活会话退出后照常在守护进程里跑,重启接回,无需吓唬用户
            let allSurvive = !runningSessions.isEmpty && runningSessions.allSatisfy(\.usesHostTransport)
            let running = runningSessions.count
            if !confirmEnabled || running == 0 || allSurvive {
                SessionManagerRegistry.shared.isTerminating = true
                return .terminateNow
            }
            let alert = NSAlert()
            alert.messageText = String(localized: "退出 Termite?")
            alert.informativeText = String(localized: "有 \(running) 个命令正在运行,退出会终止它们。")
            alert.alertStyle = .warning
            alert.addButton(withTitle: String(localized: "退出"))
            alert.addButton(withTitle: String(localized: "取消"))
            guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
            SessionManagerRegistry.shared.isTerminating = true
            return .terminateNow
        }
    }
}

@main
struct TermiteApp: App {
    @NSApplicationDelegateAdaptor(TermiteAppDelegate.self) private var appDelegate

    init() {
        LaunchTrace.mark("app.init")
        // 启动即强制整个 app 跟随主题深浅,避免打开时先闪一下系统浅色
        ThemeStore.shared.applyWindowChrome()
        ShellIntegration.ensureInstalled()
        QuickTerminalController.shared.registerHotKeyIfEnabled()
        RemoteAccessServer.shared.startIfEnabled()
        // 守护进程握手与首帧并发跑:原来最早的 connect 要等首帧之后的会话恢复,
        // 白白串在 UI 启动后面(冷拉起守护进程时更贵)
        PtyHostClient.prewarmForLaunch()
        // 更新检查让位启动恢复:延后几秒再发网络请求
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(5))
            UpdateChecker.shared.checkOnLaunch()
        }
        // Metal 已回归默认开启;当年"回落默认关"的一次性迁移(resetToOff.v1)已删,
        // 存量显式 false 视为用户主动关闭,予以保留
    }

    var body: some Scene {
        // 每个窗口一个 SessionManager(按窗口 key 幂等获取),⌘N 开新窗口
        WindowGroup(id: "main", for: UUID.self) { $key in
            MainWindowView(windowKey: key ?? SessionManagerRegistry.primaryWindowKey)
        }
        .commands {
            TerminalCommands()
        }

        // 会话回放:终端录像机窗口
        WindowGroup("会话回放", id: "cast-replay", for: URL.self) { $fileURL in
            if let fileURL {
                CastReplayView(fileURL: fileURL)
            }
        }
        .defaultSize(width: 960, height: 640)

        // 图形提交历史:独立窗口(可拉伸/缩放/全屏),按仓库根路径区分
        WindowGroup("提交历史", id: "git-history", for: String.self) { $repoRoot in
            if let repoRoot {
                GitHistoryGraphView(repoRoot: repoRoot)
            }
        }
        .defaultSize(width: 1180, height: 780)

        // 设置用普通 Window 而不是 Settings 场景:Settings 场景在窗口显示时会
        // 抹掉 .resizable(拉不动边角),⌘, 与菜单项改由 TerminalCommands 提供
        Window("设置", id: SettingsWindow.id) {
            SettingsView()
        }
        .windowResizability(.contentSize)
        .defaultSize(width: 820, height: 600)
        // 退出时开着设置,下次启动不该自己弹出来
        .restorationBehavior(.disabled)

        // 菜单栏图标不在这里:它是 AppKit 的 NSStatusItem,由 MenuBarItemController
        // 在启动时接管(理由见该文件顶部注释——MenuBarExtra 的 isInserted 这条路
        // 要么关不掉,要么启动死循环)
    }
}

/// 终端快捷键。绝不占用 Ctrl 组合键(留给 shell),只用 ⌘。
struct TerminalCommands: Commands {
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            if let update = UpdateChecker.shared.available {
                Button("升级到 Termite \(update.version)…") {
                    UpdateChecker.shared.openDownload()
                }
            } else {
                Button("检查更新…") {
                    UpdateChecker.shared.checkInteractively()
                }
            }
        }

        // Settings 场景换成 Window 后,「设置…」与 ⌘, 由这里接上
        CommandGroup(replacing: .appSettings) {
            Button("设置…") {
                openWindow(id: SettingsWindow.id)
            }
            .keyboardShortcut(",", modifiers: .command)
        }

        // 「前往」:命令面板、跳转、历史、日报、端口——原来全挤在「文件」菜单里
        CommandMenu("前往") {
            Button("命令面板…") {
                SessionManager.shared.palette.toggle()
            }
            .keyboardShortcut("p", modifiers: .command)

            Button("快捷功能…") {
                SessionManager.shared.palette.toggle(mode: .quick)
            }
            .keyboardShortcut("k", modifiers: [.command, .shift])

            Button("跳转目录…") {
                SessionManager.shared.directoryJumper.toggle()
            }
            .keyboardShortcut("o", modifiers: .command)

            Button("搜索命令历史…") {
                SessionManager.shared.historySearch.toggle()
            }
            .keyboardShortcut("h", modifiers: [.command, .shift])

            Button("搜索终端输出…") {
                SessionManager.shared.outputSearch.toggle()
            }
            .keyboardShortcut("f", modifiers: [.command, .option])

            Button("生成今日工作日报…") {
                SessionManager.shared.dailyReportPresented = true
            }

            Button("端口管理…") {
                SessionManager.shared.portsPresented = true
            }

            Button("从 GitHub 克隆仓库…") {
                SessionManager.shared.cloneRepoPresented = true
            }
        }

        CommandGroup(replacing: .newItem) {
            Button("新建窗口") {
                openWindow(id: "main", value: UUID())
            }
            .keyboardShortcut("n", modifiers: .command)

            Button("新建标签页") {
                // 没有任何窗口时 ⌘T 落到开新窗口,避免在不可见的临时 manager 里孵 shell
                if SessionManagerRegistry.shared.managers.isEmpty {
                    openWindow(id: "main", value: UUID())
                } else {
                    SessionManager.shared.newTab()
                }
            }
            .keyboardShortcut("t", modifiers: .command)

            Button("新建串口会话…") {
                // 没有窗口时 SessionManager.shared 是临时 manager,标签会建进幽灵窗口:
                // 先开窗,下一拍再弹选择框
                if SessionManagerRegistry.shared.managers.isEmpty {
                    openWindow(id: "main", value: UUID())
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                        SerialPrompt.present()
                    }
                } else {
                    SerialPrompt.present()
                }
            }

            Button("关闭分屏 / 标签页") {
                let manager = SessionManager.shared
                if manager.selected != nil {
                    manager.requestCloseCurrent()
                } else {
                    NSApp.keyWindow?.performClose(nil)
                }
            }
            .keyboardShortcut("w", modifiers: .command)

            Divider()

            ForEach(1..<10) { index in
                Button("标签页 \(index)") {
                    SessionManager.shared.select(index: index - 1)
                }
                .keyboardShortcut(KeyEquivalent(Character("\(index)")), modifiers: .command)
            }
        }

        CommandGroup(after: .textEditing) {
            Button("在终端中查找") {
                SessionManager.shared.requestSearch()
            }
            .keyboardShortcut("f", modifiers: .command)

            Button("清空回滚缓冲") {
                SessionManager.shared.selected?.clearBuffer()
            }
            .keyboardShortcut("k", modifiers: .command)

            Button("上一条命令") {
                SessionManager.shared.selected?.jumpToPreviousCommand()
            }
            .keyboardShortcut(.upArrow, modifiers: .command)

            Button("下一条命令") {
                SessionManager.shared.selected?.jumpToNextCommand()
            }
            .keyboardShortcut(.downArrow, modifiers: .command)

            Button("复制上条命令输出") {
                SessionManager.shared.selected?.copyLastCommandOutput()
            }
            .keyboardShortcut("c", modifiers: [.command, .shift])
        }

        CommandMenu("终端") {
            Button("命令时间线") {
                SessionManager.shared.toggleTimeline()
            }
            .keyboardShortcut("i", modifiers: .command)

            Button("Git 面板") {
                SessionManager.shared.toggleGitPanel()
            }
            .keyboardShortcut("g", modifiers: .command)

            Button("文件浏览器") {
                SessionManager.shared.toggleFileBrowser()
            }
            .keyboardShortcut("e", modifiers: [.command, .shift])

            Divider()

            Button("左右分屏") {
                SessionManager.shared.splitFocused(axis: .horizontal)
            }
            .keyboardShortcut("d", modifiers: .command)

            Button("上下分屏") {
                SessionManager.shared.splitFocused(axis: .vertical)
            }
            .keyboardShortcut("d", modifiers: [.command, .shift])

            Button("最大化 / 还原当前分屏") {
                SessionManager.shared.toggleMaximizePane()
            }
            .keyboardShortcut(.return, modifiers: [.command, .shift])

            Button("巡视分屏(等宽横排滑动)") {
                SessionManager.shared.toggleCarousel()
            }
            .keyboardShortcut("\\", modifiers: [.command, .shift])

            Button("编辑命令行(浮层)…") {
                SessionManager.shared.selected?.beginComposeCommand()
            }
            .keyboardShortcut("e", modifiers: .command)

            Button("巡视:上一屏") {
                SessionManager.shared.carouselPage(.left)
            }
            .keyboardShortcut(.leftArrow, modifiers: .command)

            Button("巡视:下一屏") {
                SessionManager.shared.carouselPage(.right)
            }
            .keyboardShortcut(.rightArrow, modifiers: .command)

            Button("广播输入到所有分屏") {
                SessionManager.shared.toggleBroadcast()
            }
            .keyboardShortcut("b", modifiers: [.command, .option])

            Divider()

            Button("聚焦左侧分屏") {
                SessionManager.shared.focusNeighborPane(.left)
            }
            .keyboardShortcut(.leftArrow, modifiers: [.command, .option])

            Button("聚焦右侧分屏") {
                SessionManager.shared.focusNeighborPane(.right)
            }
            .keyboardShortcut(.rightArrow, modifiers: [.command, .option])

            Button("聚焦上方分屏") {
                SessionManager.shared.focusNeighborPane(.up)
            }
            .keyboardShortcut(.upArrow, modifiers: [.command, .option])

            Button("聚焦下方分屏") {
                SessionManager.shared.focusNeighborPane(.down)
            }
            .keyboardShortcut(.downArrow, modifiers: [.command, .option])

            Divider()

            Button("分隔条左移") { SessionManager.shared.resizeFocusedPane(.left) }
                .keyboardShortcut(.leftArrow, modifiers: [.control, .option, .command])
            Button("分隔条右移") { SessionManager.shared.resizeFocusedPane(.right) }
                .keyboardShortcut(.rightArrow, modifiers: [.control, .option, .command])
            Button("分隔条上移") { SessionManager.shared.resizeFocusedPane(.up) }
                .keyboardShortcut(.upArrow, modifiers: [.control, .option, .command])
            Button("分隔条下移") { SessionManager.shared.resizeFocusedPane(.down) }
                .keyboardShortcut(.downArrow, modifiers: [.control, .option, .command])

            Divider()

            Button("聚焦等待输入的分屏") {
                SessionManagerRegistry.shared.focusNextAttention()
            }
            .keyboardShortcut("j", modifiers: .command)

            Divider()

            Button("上一个工作区") {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                    SpaceStore.shared.selectAdjacent(-1)
                }
            }
            .keyboardShortcut(.leftArrow, modifiers: [.control, .option])

            Button("下一个工作区") {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                    SpaceStore.shared.selectAdjacent(1)
                }
            }
            .keyboardShortcut(.rightArrow, modifiers: [.control, .option])

            Button("新建工作区…") {
                SpacePrompt.create()
            }

            Divider()

            // 菜单里显示的快捷键与全局热键一致(菜单栏、命令面板写的都是全局热键);
            // 全局热键先于菜单拦截,这里只是标注,不会重复触发
            Button("下拉终端") {
                QuickTerminalController.shared.toggle()
            }
            .keyboardShortcut(QuickTerminalHotkey.current.menuShortcut)

            Divider()

            Button(SessionManager.shared.selected?.isLogging == true ? "停止记录会话" : "记录会话到文件…") {
                SessionManager.shared.toggleSessionLogging()
            }

            Button(SessionManager.shared.selected?.isCasting == true ? "停止录制(asciinema)" : "录制会话(asciinema)…") {
                SessionManager.shared.toggleCastRecording()
            }

            // 排查用,平时注释;需要时放开 → 导出 /tmp/termite-debug-buffers.txt
            // Button("导出调试信息") {
            //     SessionManager.shared.dumpDebugInfo()
            // }

            Button("回放录制文件…") {
                let panel = NSOpenPanel()
                panel.allowsMultipleSelection = false
                if let castType = UTType(filenameExtension: "cast") {
                    panel.allowedContentTypes = [castType, .json, .plainText]
                }
                guard panel.runModal() == .OK, let url = panel.url else { return }
                openWindow(id: "cast-replay", value: url)
            }
        }
    }
}
