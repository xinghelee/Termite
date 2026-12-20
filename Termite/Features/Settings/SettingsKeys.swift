import Foundation

/// @AppStorage / UserDefaults 键名统一定义
enum SettingsKeys {
    static let terminalFontSize = "terminal.fontSize"
    /// 等宽字体名(空 = 系统等宽 SF Mono)
    static let terminalFontFamily = "terminal.fontFamily"
    /// 终端字重:regular / bold(浅色主题下常规字重显细,Rex 等终端常用粗体当正文)
    static let terminalFontWeight = "terminal.fontWeight"
    /// 行高倍数(乘在字体自身行高上;1 = 字体原生行高)
    static let terminalLineSpacing = "terminal.lineSpacing"
    static let terminalTheme = "terminal.theme"
    static let cursorShape = "terminal.cursorShape"
    static let cursorBlink = "terminal.cursorBlink"
    static let copyOnSelect = "terminal.copyOnSelect"
    static let middleClickPaste = "terminal.middleClickPaste"
    /// 窗口没有标签时自动新建终端(跳过「新建标签页」空白页);默认关,保留空白引导页
    static let autoNewTabOnEmpty = "terminal.autoNewTabOnEmpty"
    static let pasteProtection = "terminal.pasteProtection"
    /// 命令输出存入本地历史库(⌥⌘F 跨会话搜输出的数据源)
    static let saveCommandOutput = "history.saveCommandOutput"
    /// 鼠标悬停 localhost 链接时预览页面缩略图
    static let localURLPreview = "terminal.localURLPreview"
    /// ⌥ 作为 Meta 键(发 ESC 前缀;关闭则输入特殊字符)
    static let optionAsMeta = "terminal.optionAsMeta"
    static let scrollbackLines = "terminal.scrollbackLines"
    /// Metal GPU 渲染(实验性)
    static let metalRenderer = "terminal.metalRenderer"
    static let confirmBeforeClosingTab = "terminal.confirmBeforeClosingTab"
    /// 自定义 shell 路径(空 = 用户登录 shell)
    static let shellPath = "shell.path"
    /// 自动注入 OSC 133/7 shell 集成(zsh/bash)
    static let shellIntegration = "shell.integration"
    /// 新标签/分屏继承当前会话的工作目录
    static let newTabInheritsCwd = "shell.newTabInheritsCwd"
    /// 后台长命令完成时系统通知
    static let notifyLongCommand = "session.notifyLongCommand"
    /// pane 注意力检测(响铃 / 持续输出后静默 → 等待输入提醒)
    static let attentionDetection = "session.attentionDetection"
    /// pane 等待输入时系统通知
    static let notifyAttention = "session.notifyAttention"
    /// 启动时恢复上次的标签页(工作目录)
    static let restoreSessions = "session.restoreOnLaunch"
    /// 退出后保留会话:shell 活在 termite-ptyhost 守护进程里,重启无缝接回(依赖启动恢复开启)
    static let sessionPersistence = "session.keepAlive"
    /// 登录时预热 shell(装 LaunchAgent 让守护进程提前起来孵好)
    static let prewarmAtLogin = "session.prewarmAtLogin"
    /// 菜单栏常驻图标
    static let menuBarExtra = "app.menuBarExtra"
    /// 下拉终端(全局热键)
    static let quickTerminal = "app.quickTerminal"
    /// 下拉终端热键选择(QuickTerminalHotkey.rawValue)
    static let quickTerminalHotkey = "app.quickTerminalHotkey"
    /// 下拉终端尺寸样式(QuickTerminalPosition.rawValue)
    static let quickTerminalPosition = "app.quickTerminalPosition"
    /// 下拉终端失去焦点时自动收起
    static let quickTerminalAutoHide = "app.quickTerminalAutoHide"
    /// 下拉终端半透明背景(毛玻璃 + 主题底色按不透明度铺一层)
    static let quickTerminalTranslucent = "app.quickTerminalTranslucent"
    /// 下拉终端背景不透明度(0.4…1)
    static let quickTerminalOpacity = "app.quickTerminalOpacity"
    /// 下拉终端用户拖出的尺寸(占屏幕可用区比例),按样式分键:前缀 + rawValue
    static let quickTerminalSizePrefix = "app.quickTerminalSize."
    /// diff 视图自动换行(关闭则横向滚动看原始排版)
    static let diffWrapLines = "diff.wrapLines"
    /// 鼠标事件上报给终端程序(vim/htop 等;按住 ⌥ 可临时用本地选择)
    static let mouseReporting = "terminal.mouseReporting"
    /// 文件浏览器「打开」用的 .app 路径(空 = 跟随系统默认程序)
    static let fileOpenAppPath = "fileBrowser.openAppPath"
    /// ⌘点击 file:line 用的编辑器 .app 路径(空 = 自动探测常见编辑器)
    static let editorAppPath = "terminal.editorAppPath"
    /// 启动时自动检查 GitHub Release 新版本(24h 至多一次)
    static let autoCheckUpdates = "app.autoCheckUpdates"
    /// chrome 带(标题栏+侧边栏)透明毛玻璃,透出桌面;默认开,设置 → 外观可关。
    /// 消费点一律 @AppStorage(切换即时生效),别再加静态便捷读取
    static let translucentChrome = "app.translucentChrome"
    /// 远程访问(手机/iPad 浏览器,LAN/Tailscale 内网):默认关
    static let remoteAccessEnabled = "remote.enabled"
    /// 远程访问监听端口(0/越界 = 默认 9280)
    static let remoteAccessPort = "remote.port"
    /// 远程访问 token(首次启用时生成,可重新生成)
    static let remoteAccessToken = "remote.token"
}
