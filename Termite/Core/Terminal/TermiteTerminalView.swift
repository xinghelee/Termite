import AppKit
import SwiftTerm
import SwiftUI

/// 终端视图的常驻代理,其余回调原样交还给视图本身:
/// - TUI 固定网格期间截住 sizeChanged(SwiftTerm 会在像素 frame 变化时立即把新列行数转发给 PTY)
/// - 接管链接点击:LocalProcessTerminalView 没实现 requestOpenLink,协议默认实现对
///   裸路径做 URL(string:) 再 open,没有 scheme → LaunchServices 报 -50「应用无法打开」
private final class TermiteTerminalDelegateProxy: TerminalViewDelegate {
    weak var owner: TermiteTerminalView?

    init(owner: TermiteTerminalView) {
        self.owner = owner
    }

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        guard let owner else { return }
        if owner.usesSharedTUIRenderGrid {
            owner.pinSharedGridAfterLayout()
        } else {
            owner.sizeChanged(source: source, newCols: newCols, newRows: newRows)
        }
    }

    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        owner?.openTerminalLink(link)
    }

    func setTerminalTitle(source: TerminalView, title: String) {
        owner?.setTerminalTitle(source: source, title: title)
    }

    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
        owner?.hostCurrentDirectoryUpdate(source: source, directory: directory)
    }

    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        owner?.send(source: source, data: data)
    }

    func scrolled(source: TerminalView, position: Double) {
        owner?.scrolled(source: source, position: position)
    }

    func clipboardCopy(source: TerminalView, content: Data) {
        owner?.clipboardCopy(source: source, content: content)
    }

    func clipboardRead(source: TerminalView) -> Data? {
        owner?.clipboardRead(source: source)
    }

    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {
        owner?.rangeChanged(source: source, startY: startY, endY: endY)
    }
}

/// 终端视图子类(内嵌本地 PTY):
/// - 粘贴保护:多行或含危险命令(sudo/rm -rf/dd/mkfs 等)先弹预览确认,设置可关
/// - 粘贴文件→转义完整路径;粘贴截图→落盘临时 PNG 贴路径(codex/claude 靠路径附图)
/// - 右键菜单(复制/粘贴/分屏/查找/复制上条输出)
/// - 选中即复制(默认开)/ 中键粘贴(默认关)
/// - 拦截 PTY 输出交给会话做 OSC 133 命令跟踪与录制
final class TermiteTerminalView: LocalProcessTerminalView {
    /// 所属会话(命令跟踪/广播回调);由 TerminalSession 创建时注入
    weak var session: TerminalSession?
    /// 回放视图用:没有子进程,吞掉一切用户输入
    var inputEnabled = true
    /// Metal 只在视图挂进窗口后启用一次(离窗启用会渲染不刷新)
    private var metalConfigured = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        configureMetalIfReady()
        runPendingMetalRestartIfReady()
        // 标签切换时视图此刻才挂进窗口:selectTab 里的 makeFirstResponder 那时 window 还是 nil,
        // 在这里把键盘焦点接过来(修「恢复后切标签无法输入」)
        if window != nil, let session, session.manager?.selected === session {
            session.focusTerminal()
        }
        observeWindowKeyState()
        syncPtyWindowSize()
        if window != nil { ImagePathPreview.shared.enableMouseMoved(for: self) }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        syncPtyWindowSize()
        // Metal 下列数重算可能被排到下一渲染帧,补一次延迟同步兜底
        DispatchQueue.main.async { [weak self] in self?.syncPtyWindowSize() }
    }

    override func layout() {
        super.layout()
        configureMetalIfReady()
        runPendingMetalRestartIfReady()
        syncPtyWindowSize()
    }

    /// Metal 只在「已挂窗 + 拿到真实尺寸」后启用一次:巡视模式滚动容器里
    /// 首挂载的视图初始 frame 可能为零,此刻建 Metal 渲染器绘制层是废的,
    /// 之后标脏也画不出来(表现:缓冲区有内容却永远空白)。没就位就等下一次布局
    private func configureMetalIfReady() {
        guard window != nil, !metalConfigured, bounds.width > 10, bounds.height > 10 else { return }
        metalConfigured = true
        // 默认开;设置可关,切换即时生效
        if UserDefaults.standard.object(forKey: SettingsKeys.metalRenderer) as? Bool ?? true {
            try? setUseMetal(true)
        }
    }

    /// 布局切换的转场里视图可能正处于孤儿态(离窗/零尺寸),此刻重建渲染器
    /// 必得一个死图层(巡视模式焦点页空白的帮凶);挂起等挂窗+有尺寸后补做
    private var pendingMetalRestart = false

    /// 巡视/最大化布局切换后由 SessionManager 调用:视图在容器间搬家可能让
    /// Metal 渲染器停摆(缓冲区有内容、光标在,正文空白),关开一轮强制重建
    func restartMetalRenderer() {
        guard metalConfigured,
              UserDefaults.standard.object(forKey: SettingsKeys.metalRenderer) as? Bool ?? true else { return }
        guard window != nil, bounds.width > 10, bounds.height > 10 else {
            pendingMetalRestart = true
            return
        }
        pendingMetalRestart = false
        try? setUseMetal(false)
        try? setUseMetal(true)
        needsDisplay = true
    }

    /// 视图重新就位(挂窗/布局)后补做挂起的渲染器重建
    private func runPendingMetalRestartIfReady() {
        guard pendingMetalRestart, window != nil, bounds.width > 10, bounds.height > 10 else { return }
        restartMetalRenderer()
    }

    /// Metal 渲染路径下引擎不再回调 sizeChanged,PTY winsize 滞留在启动值
    /// (表现:视图 126 列而 ls 只看到 84 列 → 单列输出)。尺寸稳定后手动同步,按列行数去重。
    private var lastSyncedGrid = (cols: 0, rows: 0)
    /// TUI 的语义网格进入时冻结；Mac 只通过临时字号把它适配到当前窗口。
    private var sharedTUIGrid: (cols: Int, rows: Int)?
    private var naturalGrid = (cols: 80, rows: 24)
    private var naturalFont: NSFont?
    private lazy var delegateProxy = TermiteTerminalDelegateProxy(owner: self)

    var usesSharedTUIRenderGrid: Bool { sharedTUIGrid != nil }

    var localViewportGrid: (cols: Int, rows: Int) {
        if sharedTUIGrid != nil { return naturalGrid }
        let terminal = getTerminal()
        return (terminal.cols, terminal.rows)
    }

    func setSharedTUIRenderGrid(_ grid: (Int, Int)?) {
        let terminal = getTerminal()
        if sharedTUIGrid == nil, grid != nil {
            naturalGrid = (terminal.cols, terminal.rows)
            naturalFont = font
        }
        sharedTUIGrid = grid.map { (cols: $0.0, rows: $0.1) }
        if sharedTUIGrid != nil {
            fitSharedGridToViewport()
            return
        }

        if let naturalFont,
           font.fontName != naturalFont.fontName || abs(font.pointSize - naturalFont.pointSize) > 0.01 {
            font = naturalFont
        }
        self.naturalFont = nil
        naturalGrid = (terminal.cols, terminal.rows)
        lastSyncedGrid = (0, 0)
        syncPtyWindowSize()
    }

    fileprivate func pinSharedGridAfterLayout() {
        guard let sharedTUIGrid else { return }
        let terminal = getTerminal()
        if terminal.cols != sharedTUIGrid.cols || terminal.rows != sharedTUIGrid.rows {
            terminal.resize(cols: sharedTUIGrid.cols, rows: sharedTUIGrid.rows)
            needsDisplay = true
        }
    }

    /// 保持 TUI 的列行语义不变，仅调整 Mac 本地字号以装入当前窗口。
    private func fitSharedGridToViewport() {
        guard sharedTUIGrid != nil, bounds.width > 10, bounds.height > 10 else {
            pinSharedGridAfterLayout()
            return
        }
        pinSharedGridAfterLayout()
        let content = getOptimalFrameSize().size
        guard content.width > 0, content.height > 0 else { return }
        let ratio = min(bounds.width / content.width, bounds.height / content.height)
        let baseSize = naturalFont?.pointSize ?? font.pointSize
        let desiredSize = min(max(font.pointSize * ratio, 8), baseSize * 1.6)
        guard abs(desiredSize - font.pointSize) > 0.15 else { return }
        let descriptor = (naturalFont ?? font).fontDescriptor
        if let fitted = NSFont(descriptor: descriptor, size: desiredSize) {
            font = fitted
            pinSharedGridAfterLayout()
        }
    }

    func syncPtyWindowSize() {
        let terminal = getTerminal()
        if sharedTUIGrid != nil {
            // 只更新本地适配；代理已截断 SwiftTerm 默认的 PTY resize 回调。
            fitSharedGridToViewport()
            return
        }
        naturalGrid = (terminal.cols, terminal.rows)
        guard terminal.cols != lastSyncedGrid.cols || terminal.rows != lastSyncedGrid.rows else { return }
        if let session, session.usesHostTransport {
            // 保活模式:LocalProcessTerminalView.sizeChanged 会因 process 未运行直接 return,
            // winsize 经协议发给守护进程
            lastSyncedGrid = (terminal.cols, terminal.rows)
            session.hostResize(cols: terminal.cols, rows: terminal.rows)
            return
        }
        guard process?.running == true else { return }
        lastSyncedGrid = (terminal.cols, terminal.rows)
        sizeChanged(source: self, newCols: terminal.cols, newRows: terminal.rows)
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        terminalDelegate = delegateProxy
        registerForDraggedTypes([.fileURL])
        // SwiftTerm 默认 .overlay:独立 NSScroller 脱离 NSScrollView 后 overlay 滑块
        // 永远不会绘制(显隐动画由 NSScrollView 私有管理),但宽度仍被预留,
        // 表现为右侧空白条且看不到滚动位置。legacy 样式可正常绘制(同 Berth #8)
        scrollerStyle = .legacy
        subdueScroller()
        addGestureRecognizer(NSMagnificationGestureRecognizer(target: self, action: #selector(handleMagnify(_:))))
        _ = Self.smoothScrollMonitor
        installImageHoverTracking()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        terminalDelegate = delegateProxy
        registerForDraggedTypes([.fileURL])
        scrollerStyle = .legacy
        subdueScroller()
        addGestureRecognizer(NSMagnificationGestureRecognizer(target: self, action: #selector(handleMagnify(_:))))
        _ = Self.smoothScrollMonitor
        installImageHoverTracking()
    }

    /// legacy 滑块跟随 appearance 画成亮灰,深色主题近黑背景下太扎眼,整体压暗融入正文
    private func subdueScroller() {
        subviews.first { $0 is NSScroller }?.alphaValue = 0.35
    }

    // MARK: - 捏合进出巡视模式(Safari 标签概览惯例:捏合=摊平总览,张开=还原)

    /// 一次手势只触发一次(阈值处切换,不等抬手,跟手感更好)
    private var magnifyTriggered = false

    @objc private func handleMagnify(_ recognizer: NSMagnificationGestureRecognizer) {
        switch recognizer.state {
        case .began:
            magnifyTriggered = false
        case .changed:
            guard !magnifyTriggered, let manager = session?.manager, let tab = manager.selectedTab else { return }
            if recognizer.magnification < -0.15, !tab.isCarousel, tab.root.leafIDs().count > 1 {
                magnifyTriggered = true
                withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { manager.toggleCarousel() }
            } else if recognizer.magnification > 0.15, tab.isCarousel {
                magnifyTriggered = true
                withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { manager.toggleCarousel() }
            }
        default:
            break
        }
    }

    deinit {
        windowKeyObservers.forEach { NotificationCenter.default.removeObserver($0) }
    }

    // MARK: - 平滑滚动(触控板像素级累计)

    /// SwiftTerm 的 scrollWheel 用粗粒度 deltaY 套 1/3/10/20 行的速度阶梯,
    /// 触控板轻扫也整块整块跳,且它是 public override,模块外不可再覆写。
    /// 走 NSEvent 局部监视器在分发前截获(标题栏 PressDragLayer 同思路):
    /// 精确增量设备(触控板/妙控鼠标)按像素累计 scrollingDeltaY,每满一个单元格
    /// 高度折算一行,余量跨事件保留——手指位移与滚动量 1:1,惯性(momentum)
    /// 事件流自然连续(Ghostty/Kitty 同款策略)。传统滚轮(无精确增量)仍走原路径。
    private var scrollPixelAccumulator: CGFloat = 0

    /// 进程内只装一次:命中终端视图(或其子视图,如 MTKView/滚动条)的滚轮事件
    /// 交给平滑滚动处理,其余(侧边栏/设置页等)原样放行
    private static let smoothScrollMonitor: Void = {
        NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
            // 局部监视器总在主线程回调;NSEvent 非 Sendable,只让 Bool 跨隔离边界
            nonisolated(unsafe) let event = event
            let consumed = MainActor.assumeIsolated { () -> Bool in
                guard let window = event.window,
                      let hit = window.contentView?.hitTest(event.locationInWindow) else { return false }
                var view: NSView? = hit
                while let current = view {
                    if let terminal = current as? TermiteTerminalView {
                        return terminal.handleSmoothScroll(event)
                    }
                    view = current.superview
                }
                return false
            }
            return consumed ? nil : event
        }
    }()

    /// 返回 true 表示事件已消费(精确增量一律吞掉,防 SwiftTerm 原逻辑二次滚动);
    /// false 放行给 SwiftTerm 原 scrollWheel(传统滚轮)
    private func handleSmoothScroll(_ event: NSEvent) -> Bool {
        guard event.hasPreciseScrollingDeltas else {
            scrollPixelAccumulator = 0
            return false
        }
        // 新手势落指清掉上次残余,不让旧余量偷走第一行的行程
        if event.phase == .began || event.phase == .mayBegin {
            scrollPixelAccumulator = 0
        }
        let cellHeight = caretFrame.height
        guard cellHeight > 0 else { return false }
        scrollPixelAccumulator += event.scrollingDeltaY
        let lines = Int(scrollPixelAccumulator / cellHeight)
        if lines != 0 {
            scrollPixelAccumulator -= CGFloat(lines) * cellHeight
            deliverScroll(lines: lines, event: event)
        }
        return true
    }

    /// 与 SwiftTerm 原版 scrollWheel 相同的三分支(鼠标上报 TUI / 备用屏方向键 /
    /// 普通缓冲区回滚),只是行数来自像素累计而非速度阶梯
    private func deliverScroll(lines: Int, event: NSEvent) {
        let terminal = getTerminal()
        let up = lines > 0
        let count = abs(lines)
        let shiftBypasses = event.modifierFlags.contains(.shift) && !terminal.mouseShiftCapture
        if allowMouseReporting, !shiftBypasses, terminal.mouseMode != .off {
            guard inputEnabled else { return }
            let cell = caretFrame.size
            guard cell.width > 0, cell.height > 0 else { return }
            let point = convert(event.locationInWindow, from: nil)
            let col = max(0, min(terminal.cols - 1, Int(point.x / cell.width)))
            let row = max(0, min(terminal.rows - 1, Int((frame.height - point.y) / cell.height)))
            let flags = event.modifierFlags
            let buttonFlags = terminal.encodeButton(
                button: up ? 4 : 5, release: false,
                shift: flags.contains(.shift), meta: flags.contains(.option), control: flags.contains(.control))
            let pixelX = Int(min(max(point.x, 0), bounds.width))
            let pixelY = Int(bounds.height - min(max(point.y, 0), bounds.height))
            for _ in 0..<count {
                terminal.sendEvent(buttonFlags: buttonFlags, x: col, y: row, pixelX: pixelX, pixelY: pixelY)
            }
        } else if terminal.isCurrentBufferAlternate {
            guard inputEnabled else { return }
            let arrow = up
                ? (terminal.applicationCursor ? "\u{1b}OA" : "\u{1b}[A")
                : (terminal.applicationCursor ? "\u{1b}OB" : "\u{1b}[B")
            send(txt: String(repeating: arrow, count: count))
        } else if up {
            scrollUp(lines: count)
        } else {
            scrollDown(lines: count)
        }
    }

    // MARK: - ⌥点击定位光标(iTerm 惯例;issue #3 的 80/20 之一)

    /// 提示符下 ⌥点击把 zle 光标移到点击处:按与当前光标的格距发送 ←/→。
    /// 仅普通缓冲区且无鼠标上报时生效(vim/TUI 不受影响);折行命令按列数折算,
    /// 点过命令边界的多余方向键由 zle 自行截停
    override func mouseDown(with event: NSEvent) {
        // 远端接管中:点击是明确的夺回意图(遮罩没吃到这一下时的兜底路径)。
        // 只夺回,不把这一下当终端点击传下去
        if let session, inputEnabled, session.remoteController != nil {
            RemoteSessionHub.shared.reclaimControl(sessionID: session.id)
            session.manager?.focusPane(session.id)
            return
        }
        // 点 pane 聚焦在 AppKit 层自己做:macOS 15 上 SwiftUI 的 onTapGesture
        // 收不到被 NSView 消费的点击(标签拖动同款事件路径差异),
        // 模型焦点(focusedID)与键盘焦点(firstResponder)在这里一起接管
        if let session, inputEnabled,
           session.manager?.selectedID != session.id || window?.firstResponder !== self {
            session.manager?.focusPane(session.id)
        }
        if event.modifierFlags.contains(.option), event.clickCount == 1,
           inputEnabled, session != nil, moveCursorToClick(event) {
            // 不走 super 就不会清旧选区,mouseUp 的选中即复制会把旧选区再写一次剪贴板
            selectNone()
            return
        }
        super.mouseDown(with: event)
    }

    private func moveCursorToClick(_ event: NSEvent) -> Bool {
        let terminal = getTerminal()
        guard !terminal.isCurrentBufferAlternate, terminal.mouseMode == .off,
              terminal.cols > 0, terminal.rows > 0 else { return false }
        let optimal = getOptimalFrameSize()
        let cellWidth = optimal.width / CGFloat(terminal.cols)
        let cellHeight = optimal.height / CGFloat(terminal.rows)
        guard cellWidth > 0, cellHeight > 0 else { return false }
        let point = convert(event.locationInWindow, from: nil)
        let col = max(0, min(terminal.cols - 1, Int(point.x / cellWidth)))
        let row = max(0, min(terminal.rows - 1, Int((bounds.height - point.y) / cellHeight)))
        // buffer.y 是光标在活动屏内的行号;回滚浏览历史时不换算、不动手
        let buffer = terminal.buffer
        let delta = (row - buffer.y) * terminal.cols + (col - buffer.x)
        guard delta != 0 else { return true }
        let arrow = delta > 0
            ? (terminal.applicationCursor ? "\u{1b}OC" : "\u{1b}[C")
            : (terminal.applicationCursor ? "\u{1b}OD" : "\u{1b}[D")
        session?.sendRawInput(Array(String(repeating: arrow, count: min(abs(delta), 500)).utf8))
        return true
    }

    // MARK: - 拖文件进终端:插入 shell 转义后的路径

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        sender.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: nil) ? .copy : []
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL],
              !urls.isEmpty else { return false }
        let text = urls.map { Self.shellEscaped($0.path) }.joined(separator: " ")
        session?.sendText(text + " ")
        window?.makeFirstResponder(self)
        return true
    }

    /// 路径 shell 转义:安全字符集内原样,否则单引号包裹(内部 ' → '\'')
    static func shellEscaped(_ path: String) -> String {
        let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789/._-+=:@%~")
        if path.unicodeScalars.allSatisfy({ safe.contains($0) }) { return path }
        return "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // MARK: - PTY 数据拦截

    override func dataReceived(slice: ArraySlice<UInt8>) {
        if let session {
            // 会话负责扫描 OSC 133 标记并分段回喂,保证标记与光标状态对齐
            session.processOutput(slice)
        } else {
            super.dataReceived(slice: slice)
        }
    }

    /// 独立 BEL(SwiftTerm 解析器只在 C0 响铃时回调,OSC 终止符不算):
    /// TUI 主动请求注意 → pane 注意力系统
    override func bell(source: Terminal) {
        super.bell(source: source)
        session?.bellReceived()
    }

    override func send(source: TerminalView, data: ArraySlice<UInt8>) {
        guard inputEnabled else { return }
        // 远端接管中一律不入 PTY(手机正输的命令里不能插进 Mac 的半截输入)。
        // 夺回只认「真敲了键」:TUI 开着鼠标上报时,鼠标划过 pane 也会走到这条路,
        // 按输入算就成了「挪个鼠标就自己 take over」。keyDown 在 SwiftTerm 里非 open
        // 不能覆写,改看此刻正在派发的事件是不是按键
        if let session, session.remoteController != nil {
            if NSApp.currentEvent?.type == .keyDown {
                RemoteSessionHub.shared.reclaimControl(sessionID: session.id)
            }
            return
        }
        pauseCursorBlinkForInput()
        if let session {
            // 输入统一交给会话路由:保活走协议、本地走 LocalProcess,
            // 传输未就绪时先缓冲(直接 super.send 会打进未启动的进程丢掉)
            session.sendRawInput(Array(data))
            session.didSendUserInput(Array(data))
        } else {
            super.send(source: source, data: data)
        }
    }

    // MARK: - 输入时暂停光标闪烁

    /// Metal 光标闪烁是渲染器里自由运转的 0.7s 定时器,按键不重置相位:
    /// 左右键移动光标时若恰逢"灭"半周期,光标要过大半秒才在新位置亮起,看着像闪没了。
    /// (打字没这问题,是因为回显重绘常伴随 DECTCEM 隐/显光标,顺带重置了定时器。)
    /// 仿 xterm/iTerm:有输入就把闪烁样式临时换成同形状的稳定样式(常亮),
    /// 停止输入一段时间后换回,闪烁从"亮"相位重启。CG 与 Metal 两条渲染路径同时生效。
    var blinkResumeDelay: TimeInterval = 0.7
    private var blinkRestoreWork: DispatchWorkItem?
    private var blinkStyleToRestore: CursorStyle?

    private func pauseCursorBlinkForInput() {
        let terminal = getTerminal()
        let current = terminal.options.cursorStyle
        if let saved = blinkStyleToRestore, Self.steadyVariant(of: saved) != current {
            // 暂停期间样式被外部改过(TUI 的 DECSCUSR 或设置面板),放弃旧值按当前样式重新判断
            blinkStyleToRestore = nil
        }
        if blinkStyleToRestore == nil {
            guard let steady = Self.steadyVariant(of: current) else {
                blinkRestoreWork?.cancel()
                blinkRestoreWork = nil
                return
            }
            blinkStyleToRestore = current
            terminal.setCursorStyle(steady)
        }
        blinkRestoreWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.resumeCursorBlink() }
        blinkRestoreWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + blinkResumeDelay, execute: work)
    }

    private func resumeCursorBlink() {
        blinkRestoreWork = nil
        guard let blink = blinkStyleToRestore else { return }
        blinkStyleToRestore = nil
        let terminal = getTerminal()
        // 只在样式仍是我们换上的稳定样式时才换回;期间被外部改过就不抢
        guard terminal.options.cursorStyle == Self.steadyVariant(of: blink) else { return }
        terminal.setCursorStyle(blink)
    }

    private static func steadyVariant(of style: CursorStyle) -> CursorStyle? {
        switch style {
        case .blinkBlock: return .steadyBlock
        case .blinkUnderline: return .steadyUnderline
        case .blinkBar: return .steadyBar
        default: return nil
        }
    }

    // MARK: - 只有聚焦 pane 的光标闪烁

    /// SwiftTerm 失焦时画空心光标,但闪烁定时器不看焦点,「灭」相位连空心框
    /// 一起消失——多分屏时满屏光标齐闪。失焦把样式换成同形状常亮(Metal 的
    /// 闪烁定时器随样式停掉),聚焦时还原。
    private var focusStyleToRestore: CursorStyle?
    /// becomeFirstResponder 在 SwiftTerm 里是 public 不可再覆写,
    /// 改为 KVO 窗口 firstResponder(SwiftTerm 的 override 先跑,hasFocus 已就绪)
    private var firstResponderObservation: NSKeyValueObservation?

    /// internal 供测试直接驱动(单测里视图不在真实响应者链上)
    func applyFocusCursorStyle(focused: Bool) {
        let terminal = getTerminal()
        // 两套「临时常亮」机制不叠加:焦点切换时先结清输入暂停态,
        // 真正的闪烁样式若被暂停机制存着,从那里取回
        blinkRestoreWork?.cancel()
        blinkRestoreWork = nil
        let pausedBlink = blinkStyleToRestore
        blinkStyleToRestore = nil
        if focused {
            guard let saved = focusStyleToRestore else { return }
            focusStyleToRestore = nil
            // 失焦期间样式被外部(TUI 的 DECSCUSR)改过就不抢
            if terminal.options.cursorStyle == Self.steadyVariant(of: saved) {
                terminal.setCursorStyle(saved)
            }
        } else {
            let current = pausedBlink ?? terminal.options.cursorStyle
            guard let steady = Self.steadyVariant(of: current) else { return }
            focusStyleToRestore = current
            terminal.setCursorStyle(steady)
        }
    }

    /// 光标偏好变更后重新按当前焦点态整形(CursorPrefs.applyToAllSessions 调用)
    func reassertCursorFocusState() {
        focusStyleToRestore = nil
        applyFocusCursorStyle(focused: hasFocus)
    }

    /// 把光标形状/闪烁交还给用户偏好,再按当前焦点态整形(失焦 pane 仍是同形状常亮)。
    /// vim/fzf/nvim 退出时常留下一枚 DECSCUSR 常亮方块,回到提示符也不还,聚焦后
    /// 就是个不闪的死方块——明明能打字,看着像没激活。
    /// 有程序在驱动终端(备用屏 / 内联 TUI / 鼠标上报)时不抢:那时的光标形状
    /// 是程序的语义(vi 模式指示等)。返回是否由本方法接管了整形。
    @discardableResult
    func restoreCursorPreference() -> Bool {
        guard session?.requiresSharedTUILayout != true else { return false }
        let preferred = CursorPrefs.resolved()
        let steady = Self.steadyVariant(of: preferred)
        // 两套「临时常亮」记账一并结清,免得回头把旧样式再顶回来
        blinkRestoreWork?.cancel()
        blinkRestoreWork = nil
        blinkStyleToRestore = nil
        let target: CursorStyle
        if hasFocus {
            focusStyleToRestore = nil
            target = preferred
        } else {
            focusStyleToRestore = steady == nil ? nil : preferred
            target = steady ?? preferred
        }
        let terminal = getTerminal()
        if terminal.options.cursorStyle != target { terminal.setCursorStyle(target) }
        return true
    }

    /// 焦点进出的统一整形入口:聚焦到闲着的 pane(没有 TUI 在管)时顺手把光标
    /// 交还用户偏好,「点中分屏 = 可编辑的闪烁光标」永远成立
    private func syncCursorOnFocusChange() {
        if hasFocus, restoreCursorPreference() { return }
        applyFocusCursorStyle(focused: hasFocus)
    }

    /// 窗口失去/夺回 key 时同样只让聚焦 pane 闪(hasFocus 已含 isKeyWindow 判断)
    private var windowKeyObservers: [NSObjectProtocol] = []

    private func observeWindowKeyState() {
        windowKeyObservers.forEach { NotificationCenter.default.removeObserver($0) }
        windowKeyObservers = []
        firstResponderObservation = nil
        guard let window else { return }
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            let token = NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.syncCursorOnFocusChange()
                }
            }
            windowKeyObservers.append(token)
        }
        // 挂窗时先按当前焦点态整形一次:视图在容器间搬家(分屏/巡视/最大化切换)
        // 期间观察停摆,错过的焦点进出会留下「失焦还在闪 / 聚焦不闪」的僵尸状态
        syncCursorOnFocusChange()
        firstResponderObservation = window.observe(\.firstResponder, options: [.old, .new]) { [weak self] _, change in
            MainActor.assumeIsolated {
                guard let self else { return }
                // 只关心涉及本视图的焦点进出
                let old = change.oldValue ?? nil
                let new = change.newValue ?? nil
                guard old === self || new === self else { return }
                self.syncCursorOnFocusChange()
            }
        }
    }

    // MARK: - 右键菜单

    // macOS 15 起系统把 ⌃↩(用户可改)定义为「键盘呼出右键菜单」,在 keyDown 之前截走;
    // 终端里这个键要交给 TUI(Claude Code 里 ⌃↩ 发送/换行),不走系统菜单,鼠标右键不受影响
    override func contextMenuKeyDown(_ event: NSEvent) {
        keyDown(with: event)
    }

    /// 右键菜单里由我们自己建的项;willOpenMenu 时据此剔除系统塞进来的「Ask Siri / AutoFill」等
    private var ownMenuItems: Set<ObjectIdentifier> = []

    override func menu(for event: NSEvent) -> NSMenu? {
        // 右键点在哪个 pane,菜单就作用于哪个 pane:先把它设为焦点
        // (右键不走 mouseDown,不聚焦的话「关闭此分屏」会关掉别的 pane)
        MainActor.assumeIsolated {
            if let session, inputEnabled, session.manager?.selectedID != session.id {
                session.manager?.focusPane(session.id)
            }
        }

        let menu = NSMenu()
        // SwiftTerm 未实现菜单校验,自动校验会把自定义项判为禁用;这里手动管理启用态
        menu.autoenablesItems = false
        if #available(macOS 15.2, *) { menu.automaticallyInsertsWritingToolsItems = false }

        func add(_ title: String, _ action: Selector, symbol: String,
                 key: String = "", modifiers: NSEvent.ModifierFlags = .command) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = modifiers
            item.target = self
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            menu.addItem(item)
            return item
        }

        // 右键点在 file:line 引用上:首项直达编辑器
        if let (path, match) = fileLink(at: event) {
            pendingFileLink = (path, match.line, match.column)
            let display = (path as NSString).lastPathComponent + (match.line.map { ":\($0)" } ?? "")
            _ = add(String(localized: "在编辑器中打开 \(display)"), #selector(termiteOpenFileLink), symbol: "arrow.up.forward.app")
            menu.addItem(.separator())
        }

        // 编辑
        let copyItem = add(String(localized: "复制"), #selector(copy(_:)), symbol: "doc.on.doc", key: "c")
        _ = add(String(localized: "粘贴"), #selector(paste(_:)), symbol: "doc.on.clipboard", key: "v")
        let copyOutputItem = add(String(localized: "复制上条命令输出"), #selector(termiteCopyLastOutput),
                                 symbol: "text.viewfinder", key: "c", modifiers: [.command, .shift])
        menu.addItem(.separator())
        _ = add(String(localized: "查找…"), #selector(termiteFind), symbol: "magnifyingglass", key: "f")
        _ = add(String(localized: "清空回滚缓冲"), #selector(termiteClearBuffer), symbol: "eraser", key: "k")
        menu.addItem(.separator())

        // 分屏
        _ = add(String(localized: "左右分屏"), #selector(termiteSplitHorizontal), symbol: "rectangle.split.2x1", key: "d")
        _ = add(String(localized: "上下分屏"), #selector(termiteSplitVertical), symbol: "rectangle.split.1x2",
                key: "d", modifiers: [.command, .shift])
        let worktreeItem = add(String(localized: "在新 Worktree 中分屏…"), #selector(termiteSplitWorktree), symbol: "arrow.triangle.branch")
        // cwd 在链接 worktree 里才出现清理项
        if let cwd = session?.workingDirectory, WorktreeService.linkedWorktreeRoot(of: cwd) != nil {
            _ = add(String(localized: "清理此 Worktree(移除并关闭)…"), #selector(termiteCleanupWorktree), symbol: "trash")
        }
        // 多 pane 才有意义:放大 = 占满终端区,再点一次还原
        if let session, let tab = session.manager?.selectedTab, tab.root.leafIDs().count > 1 {
            let maximized = tab.maximizedID != nil
            _ = add(maximized ? String(localized: "还原分屏布局") : String(localized: "最大化此分屏"),
                    #selector(termiteToggleMaximize),
                    symbol: maximized ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                    key: "\r", modifiers: [.command, .shift])
        }
        menu.addItem(.separator())

        // 这个 pane
        _ = add(String(localized: "重命名分屏…"), #selector(termiteRenamePane), symbol: "pencil")
        let watchCount = MainActor.assumeIsolated { session?.watchPatterns.count ?? 0 }
        _ = add(watchCount > 0 ? String(localized: "监听输出(\(watchCount) 条)…") : String(localized: "监听输出…"),
                #selector(termiteEditWatch), symbol: watchCount > 0 ? "eye.fill" : "eye")
        _ = add(String(localized: "在 Finder 中显示"), #selector(termiteRevealInFinder), symbol: "folder")
        menu.addItem(.separator())
        // 标签里只有这一个 pane 时,关掉它等于关掉整个标签:措辞跟着说实话
        let soleLeaf = MainActor.assumeIsolated { (session?.manager?.selectedTab?.root.leafIDs().count ?? 1) <= 1 }
        _ = add(soleLeaf ? String(localized: "关闭标签页") : String(localized: "关闭此分屏"),
                #selector(termiteClosePane), symbol: "xmark", key: "w")

        menu.items.forEach { $0.isEnabled = true }
        copyItem.isEnabled = !(getSelection() ?? "").isEmpty
        MainActor.assumeIsolated {
            // 无可复制输出时禁用该项
            copyOutputItem.isEnabled = session?.hasCommandOutput ?? false
            // 不在 git 仓库里没有 worktree 可分
            worktreeItem.isEnabled = session?.gitBranch != nil
        }
        ownMenuItems = Set(menu.items.map(ObjectIdentifier.init))
        return menu
    }

    /// AppKit 在 menu(for:) 之后给文本输入类视图追加「Ask Siri」「AutoFill」等系统项,
    /// 跟终端无关且没有公开开关;打开前剔掉非自建项,再收拾首尾/连续分隔线
    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        guard !ownMenuItems.isEmpty else { return }
        for item in menu.items.reversed() where !ownMenuItems.contains(ObjectIdentifier(item)) {
            menu.removeItem(item)
        }
        var previousWasSeparator = true
        for item in menu.items {
            if item.isSeparatorItem, previousWasSeparator { menu.removeItem(item); continue }
            previousWasSeparator = item.isSeparatorItem
        }
        while let last = menu.items.last, last.isSeparatorItem { menu.removeItem(last) }
    }

    private var menuTargetSession: TerminalSession? {
        MainActor.assumeIsolated { session ?? SessionManager.shared.selected }
    }

    @objc private func termiteCopyLastOutput() {
        MainActor.assumeIsolated { _ = menuTargetSession?.copyLastCommandOutput() }
    }

    @objc private func termiteClearBuffer() {
        MainActor.assumeIsolated { menuTargetSession?.clearBuffer() }
    }

    @objc private func termiteRevealInFinder() {
        MainActor.assumeIsolated {
            let dir = session?.workingDirectory ?? FileManager.default.homeDirectoryForCurrentUser.path
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: dir)])
        }
    }

    @objc private func termiteSplitHorizontal() {
        MainActor.assumeIsolated { (session?.manager ?? SessionManager.shared).splitFocused(axis: .horizontal) }
    }

    @objc private func termiteSplitVertical() {
        MainActor.assumeIsolated { (session?.manager ?? SessionManager.shared).splitFocused(axis: .vertical) }
    }

    @objc private func termiteClosePane() {
        MainActor.assumeIsolated {
            if let session {
                (session.manager ?? SessionManager.shared).requestClose(session)
            } else {
                SessionManager.shared.requestCloseCurrent()
            }
        }
    }

    /// 输出哨兵:关键词 / 正则命中就提醒(横幅 + 看不见时系统通知)
    @objc private func termiteEditWatch() {
        MainActor.assumeIsolated {
            guard let session else { return }
            let alert = NSAlert()
            alert.messageText = String(localized: "监听这个分屏的输出")
            alert.informativeText = String(localized: "输出里出现这些内容就提醒你。多个用逗号分隔,/…/ 写正则,不区分大小写。留空即停止监听。")
            let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
            field.cell?.usesSingleLineMode = true
            field.cell?.isScrollable = true
            field.placeholderString = String(localized: "如:error, Build succeeded, /fail(ed|ure)/")
            field.stringValue = session.watchPatterns.joined(separator: ", ")
            alert.accessoryView = field
            alert.addButton(withTitle: String(localized: "确定"))
            alert.addButton(withTitle: String(localized: "取消"))
            alert.window.initialFirstResponder = field
            if alert.runModal() == .alertFirstButtonReturn {
                session.setWatchPatterns(field.stringValue)
            }
            window?.makeFirstResponder(self)
        }
    }

    /// 右键「最大化此分屏 / 还原」:带上自己的 id,右键点在哪个 pane 就放大哪个
    @objc private func termiteToggleMaximize() {
        MainActor.assumeIsolated {
            guard let session else { return }
            (session.manager ?? SessionManager.shared).toggleMaximizePane(session.id)
        }
    }

    /// 在新 worktree 中分屏:呼出 pane 内浮层(输入分支名 + 方向,回车即建)
    @objc private func termiteSplitWorktree() {
        MainActor.assumeIsolated {
            guard let session, session.gitBranch != nil else { return }
            session.worktreePromptPresented = true
        }
    }

    /// 清理当前 worktree:确认后 git worktree remove + 关闭分屏(分支保留)
    @objc private func termiteCleanupWorktree() {
        MainActor.assumeIsolated {
            guard let session else { return }
            let alert = NSAlert()
            alert.messageText = String(localized: "移除此 Worktree?")
            alert.informativeText = String(localized: "将运行 git worktree remove 并关闭该分屏;分支保留,合并后可自行删除。有未提交改动时会先失败。")
            alert.addButton(withTitle: String(localized: "移除并关闭"))
            alert.addButton(withTitle: String(localized: "取消"))
            guard alert.runModal() == .alertFirstButtonReturn else {
                window?.makeFirstResponder(self)
                return
            }
            SessionManager.shared.removeWorktreeAndClose(session)
        }
    }

    /// 重命名分屏(reddit 用户建议):同目录多 agent 靠名字区分,
    /// 名字流经 chip / 菜单栏等待列表 / 系统通知 / 巡视徽标所有出口
    @objc private func termiteRenamePane() {
        MainActor.assumeIsolated {
            guard let session else { return }
            let alert = NSAlert()
            alert.messageText = String(localized: "重命名分屏")
            alert.informativeText = String(localized: "留空恢复自动标题(目录 / 程序名)。")
            let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
            field.stringValue = session.customName ?? ""
            field.placeholderString = session.displayTitle
            alert.accessoryView = field
            alert.addButton(withTitle: String(localized: "确定"))
            alert.addButton(withTitle: String(localized: "取消"))
            alert.window.initialFirstResponder = field
            if alert.runModal() == .alertFirstButtonReturn {
                session.setCustomName(field.stringValue)
            }
            window?.makeFirstResponder(self)
        }
    }

    @objc private func termiteFind() {
        MainActor.assumeIsolated { SessionManager.shared.requestSearch() }
    }

    // MARK: - file:line 点击跳转

    private var pendingFileLink: (path: String, line: Int?, column: Int?)?

    @objc private func termiteOpenFileLink() {
        guard let link = pendingFileLink else { return }
        EditorLauncher.open(path: link.path, line: link.line, column: link.column)
    }

    /// SwiftTerm 识别出的链接(OSC 8 或隐式匹配):带 scheme 的交给系统;
    /// file:// 与裸路径(/abs、~/x、./rel,可带 :行:列)解析后走 EditorLauncher,目录交 Finder
    fileprivate func openTerminalLink(_ link: String) {
        if let url = URL(string: link), let scheme = url.scheme, scheme != "file", !scheme.isEmpty {
            NSWorkspace.shared.open(url)
            return
        }
        let raw = URL(string: link).flatMap { $0.scheme == "file" ? $0.path : nil } ?? link
        let cwd = MainActor.assumeIsolated { session?.workingDirectory }
        if let match = FileLinkDetector.match(in: raw, column: 0),
           let path = FileLinkDetector.resolve(match, cwd: cwd) {
            EditorLauncher.open(path: path, line: match.line, column: match.column)
            return
        }
        var path = (raw as NSString).expandingTildeInPath
        if !path.hasPrefix("/"), let cwd { path = (cwd as NSString).appendingPathComponent(path) }
        if FileManager.default.fileExists(atPath: path) {
            NSWorkspace.shared.open(URL(fileURLWithPath: path))
        }
    }

    /// 屏幕点 → (终端列, 可视区行)。SwiftTerm 未公开 cellDimension,借 caretFrame 的尺寸(恒等于单元格)
    private func hitCell(_ event: NSEvent) -> (col: Int, row: Int)? {
        let cell = caretFrame.size
        guard cell.width > 0, cell.height > 0 else { return nil }
        let point = convert(event.locationInWindow, from: nil)
        let col = Int(point.x / cell.width)
        let row = Int((frame.height - point.y) / cell.height)
        guard col >= 0, row >= 0 else { return nil }
        return (col, row)
    }

    /// 事件位置命中 file:line 且文件真实存在时返回(绝对路径, 匹配)
    private func fileLink(at event: NSEvent) -> (path: String, match: FileLinkDetector.Match)? {
        guard let (col, row) = hitCell(event),
              let line = getTerminal().getLine(row: row) else { return nil }
        let text = line.translateToString(trimRight: true)
        guard let match = FileLinkDetector.match(in: text, column: col) else { return nil }
        let cwd = MainActor.assumeIsolated { session?.workingDirectory }
        return FileLinkDetector.resolve(match, cwd: cwd).map { ($0, match) }
    }

    @discardableResult
    private func handleFileLinkClick(_ event: NSEvent) -> Bool {
        guard let (path, match) = fileLink(at: event) else { return false }
        EditorLauncher.open(path: path, line: match.line, column: match.column)
        return true
    }

    // MARK: - 悬停预览图片路径

    /// 追踪区只为让鼠标移动事件流进来(真正处理在 ImagePathPreview 的全局监视器里)
    /// 和出界时收起预览。macOS 26 上不带 .mouseMoved,改由窗口 acceptsMouseMovedEvents 供给
    private lazy var imageHoverResponder = ImageHoverTrackingResponder()

    private func installImageHoverTracking() {
        var options: NSTrackingArea.Options = [.activeAlways, .mouseEnteredAndExited, .inVisibleRect]
        if #unavailable(macOS 26) { options.insert(.mouseMoved) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: options, owner: imageHoverResponder, userInfo: nil))
    }

    /// 本机服务链接:localhost / 127.0.0.1 / 0.0.0.0 / [::1],可带端口与路径
    private static let localURLPattern = try! NSRegularExpression(
        pattern: #"https?://(?:localhost|127\.0\.0\.1|0\.0\.0\.0|\[::1\])(?::\d{1,5})?(?:/[^\s'"<>()\[\]{}]*)?"#,
        options: [.caseInsensitive]
    )

    /// 窗口坐标处若是一个本机服务链接(dev server 打印的 http://localhost:5173 之类),
    /// 返回(可访问的 URL, 视图坐标里链接所在行的矩形)。0.0.0.0 换成 localhost 才连得上
    func localURLHit(atWindowPoint windowPoint: NSPoint) -> (url: URL, anchor: NSRect)? {
        let cell = caretFrame.size
        guard cell.width > 0, cell.height > 0 else { return nil }
        let point = convert(windowPoint, from: nil)
        guard bounds.contains(point) else { return nil }
        let col = Int(point.x / cell.width)
        let row = Int((frame.height - point.y) / cell.height)
        let terminal = getTerminal()
        guard col >= 0, col < terminal.cols, row >= 0, row < terminal.rows,
              let line = terminal.getLine(row: row) else { return nil }
        // 按列取字符:宽字符后的占位格补空格,列号与字符下标一一对应
        let text = line.translateToString(trimRight: true, skipNullCellsFollowingWide: false)
            .replacingOccurrences(of: "\u{0}", with: " ")
        let characters = Array(text)
        guard col < characters.count else { return nil }
        let nsText = String(characters) as NSString
        for match in Self.localURLPattern.matches(in: nsText as String, range: NSRange(location: 0, length: nsText.length)) {
            // 只含 ASCII,NSString 下标即列号
            guard match.range.location <= col, col < match.range.location + match.range.length else { continue }
            var raw = nsText.substring(with: match.range)
            // 句末标点不算链接
            while let last = raw.last, ".,;:!?".contains(last) { raw.removeLast() }
            raw = raw.replacingOccurrences(of: "0.0.0.0", with: "localhost")
            guard let url = URL(string: raw) else { return nil }
            let anchor = NSRect(x: CGFloat(match.range.location) * cell.width,
                                y: frame.height - CGFloat(row + 1) * cell.height,
                                width: CGFloat(max(match.range.length, 1)) * cell.width,
                                height: cell.height)
            return (url, anchor)
        }
        return nil
    }

    /// 窗口坐标处若是一个真实存在的图片文件路径,返回(绝对路径, 视图坐标里该路径所在行的矩形)。
    /// 先按「整行写满就续到相邻行」拼出软折行的长路径(截图临时路径常常一行放不下),
    /// 拼错了也只是文件不存在,再退回单行识别
    func imagePathHit(atWindowPoint windowPoint: NSPoint) -> (path: String, anchor: NSRect)? {
        let cell = caretFrame.size
        guard cell.width > 0, cell.height > 0 else { return nil }
        let point = convert(windowPoint, from: nil)
        guard bounds.contains(point) else { return nil }
        let col = Int(point.x / cell.width)
        let row = Int((frame.height - point.y) / cell.height)
        let terminal = getTerminal()
        let cols = terminal.cols
        guard col >= 0, col < cols, row >= 0, row < terminal.rows,
              let line = terminal.getLine(row: row) else { return nil }
        let cwd = MainActor.assumeIsolated { session?.workingDirectory }

        func isFull(_ r: Int) -> Bool {
            guard let l = terminal.getLine(row: r) else { return false }
            return l.translateToString(trimRight: true).count >= cols
        }
        func find(in text: String, column: Int) -> (String, Range<Int>)? {
            guard let match = FileLinkDetector.match(in: text, column: column),
                  ImagePathPreview.isImagePath(match.path),
                  !ImagePathPreview.isOnNetworkMount(match.path, cwd: cwd),
                  let path = FileLinkDetector.resolve(match, cwd: cwd) else { return nil }
            return (path, match.columns)
        }

        var first = row
        while first > 0, first > row - 8, isFull(first - 1) { first -= 1 }
        var last = row
        while last < terminal.rows - 1, last < row + 8, isFull(last) { last += 1 }
        var found: (String, Range<Int>)?
        var offset = 0
        if first != row || last != row {
            var joined = ""
            for r in first...last {
                joined += terminal.getLine(row: r)?.translateToString(trimRight: r == last) ?? ""
            }
            offset = (row - first) * cols
            found = find(in: joined, column: offset + col)
        }
        if found == nil {
            offset = 0
            found = find(in: line.translateToString(trimRight: true), column: col)
        }
        guard let (path, columns) = found else { return nil }
        // 锚点取路径落在当前行的那一段
        let startCol = max(columns.lowerBound - offset, 0)
        let endCol = min(columns.upperBound - offset, cols)
        let anchor = NSRect(x: CGFloat(startCol) * cell.width,
                            y: frame.height - CGFloat(row + 1) * cell.height,
                            width: CGFloat(max(endCol - startCol, 1)) * cell.width,
                            height: cell.height)
        return (path, anchor)
    }

    // MARK: - IME 组词期间隐藏光标

    /// 中文等输入法组词时,SwiftTerm 在光标处叠加拼音预览浮层,但光标仍留在原地:
    /// CG 路径是 CaretView 子视图,Metal 路径画在 MTKView 纹理里,TUI(如 Claude Code)
    /// 还会自绘反色块。拼音浮层比单元格矮几像素,光标会从浮层上下两端露出。
    /// 组词期间隐藏 CaretView,并用背景色遮罩盖住整个光标格,提交/取消后恢复。
    private var imeComposing = false

    /// 盖在光标格上的背景色遮罩:Metal 自绘光标和 TUI 反色块不是 AppKit 视图,
    /// 藏不掉,只能在拼音浮层之下压一层背景色,连同浮层盖不到的上下边缘一起遮住
    private lazy var imeCursorCover: NSView = {
        let v = NSView()
        v.identifier = NSUserInterfaceItemIdentifier("imeCursorCover")
        v.wantsLayer = true
        return v
    }()

    /// 只在组词状态切换时对已挂载的 caret 生效;TUI 每帧都会经 DECTCEM 隐藏/显示光标,
    /// caret 被反复 removeFromSuperview/addSubview,组词开始那一刻它可能不在视图树里,
    /// 所以还需要 addSubview 兜底同步。
    private func applyCompositionCaretState() {
        // Metal 渲染时 AppKit caret 本来就是隐藏的(光标由 Metal 画),
        // 组词结束在这里解除隐藏会变成双光标,不能碰
        if !isUsingMetalRenderer {
            for sub in subviews where String(describing: type(of: sub)) == "CaretView" {
                sub.isHidden = imeComposing
            }
        }
        updateCursorCover()
    }

    private func updateCursorCover() {
        guard imeComposing else {
            imeCursorCover.removeFromSuperview()
            return
        }
        // 半透明背景(下拉终端)时底色 alpha 为 0,遮罩必须不透明才挡得住光标
        imeCursorCover.layer?.backgroundColor = nativeBackgroundColor.withAlphaComponent(1).cgColor
        imeCursorCover.frame = caretFrame
        // 压在拼音浮层之下、其余一切(MTKView/CaretView/CG 内容)之上
        if let overlay = subviews.first(where: { $0 is NSTextField }) {
            addSubview(imeCursorCover, positioned: .below, relativeTo: overlay)
        } else {
            addSubview(imeCursorCover, positioned: .above, relativeTo: nil)
        }
    }

    override func addSubview(_ view: NSView) {
        super.addSubview(view)
        guard !isUsingMetalRenderer else { return }
        if String(describing: type(of: view)) == "CaretView" {
            view.isHidden = imeComposing
        }
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        imeComposing = hasMarkedText()
        applyCompositionCaretState()
        // 拼音浮层默认 90% 透明背景,TUI 自绘的反色块光标会从底下透出来,改成不透明
        if imeComposing,
           let overlay = subviews.first(where: { $0 is NSTextField }) as? NSTextField,
           let bg = overlay.backgroundColor {
            overlay.backgroundColor = bg.withAlphaComponent(1)
        }
    }

    override func unmarkText() {
        super.unmarkText()
        imeComposing = false
        applyCompositionCaretState()
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        // kitty 键盘协议下(Claude Code 申请 disambiguate|reportAlternates),SwiftTerm 把输入法
        // 上屏的字按物理键编成 CSI-u,上屏文字被丢:中文模式下 ，被吞、Shift 标点变半角。
        // 规范里不带 Ctrl/Alt 的出字键在非 report-all-keys 模式下本就该发原文,这里直接发
        let flags = getTerminal().keyboardEnhancementFlags
        if !flags.isEmpty, !flags.contains(.reportAllKeys),
           let text = (string as? String) ?? (string as? NSAttributedString)?.string,
           !text.isEmpty,
           !text.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }),
           NSApp.currentEvent?.modifierFlags.contains(.control) != true {
            unmarkText()
            send(txt: text)
            return
        }
        super.insertText(string, replacementRange: replacementRange)
        imeComposing = false
        applyCompositionCaretState()
    }

    // MARK: - 选中即复制 / 中键粘贴

    override func mouseUp(with event: NSEvent) {
        super.mouseUp(with: event)
        // ⌘点击输出里的 file:line(如 src/main.swift:42、traceback)→ 编辑器打开;
        // 放在 super 之后:URL 链接点击已被 SwiftTerm 消费,这里只处理它不认识的文件引用
        if event.modifierFlags.contains(.command), handleFileLinkClick(event) { return }
        // 选中即复制(Unix 习惯,默认开):拖选结束后有选区就写入剪贴板
        let enabled = UserDefaults.standard.object(forKey: SettingsKeys.copyOnSelect) as? Bool ?? true
        guard enabled, let text = getSelection(), !text.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        session?.flashCopyToast()
    }

    override func otherMouseUp(with event: NSEvent) {
        // 中键粘贴(默认关):粘贴剪贴板内容,仍走粘贴保护
        if event.buttonNumber == 2,
           UserDefaults.standard.bool(forKey: SettingsKeys.middleClickPaste) {
            paste(self)
            return
        }
        super.otherMouseUp(with: event)
    }

    // MARK: - 粘贴(文件路径 / 图片 / 文本+粘贴保护)

    override func paste(_ sender: Any) {
        let pb = NSPasteboard.general
        // Finder 复制的文件:贴 shell 转义后的完整路径(Ghostty 同款),
        // codex/claude 等 TUI 靠粘贴进来的图片路径识别并附加图片
        if pb.availableType(from: [.fileURL]) != nil,
           let urls = pb.readObjects(forClasses: [NSURL.self],
                                     options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty {
            sendAsPaste(urls.map { Self.shellEscaped($0.path) }.joined(separator: " "))
            return
        }
        // 裸图片(截图/浏览器复制的图)没有文字形态,SwiftTerm 默认粘贴会静默失败;
        // 落盘临时 PNG 后贴路径,Cmd+V 直接可用(Ghostty 至今只支持 Ctrl+V 由 TUI 自己读剪贴板)
        if pb.string(forType: .string) == nil, let path = Self.saveClipboardImage(pb) {
            sendAsPaste(Self.shellEscaped(path))
            return
        }
        let enabled = UserDefaults.standard.object(forKey: SettingsKeys.pasteProtection) as? Bool ?? true
        // 括号粘贴模式是输出可以随手打开的开关,单凭它不可信:只有前台确认是 agent,
        // 或停在注入过集成脚本的 shell 提示符上时,才把它当作「多行不会自己执行」
        let (agentForeground, atPrompt) = MainActor.assumeIsolated {
            (session?.isAgentProgram ?? false, session?.isAtIntegratedPrompt ?? false)
        }
        let bracketed = getTerminal().bracketedPasteMode && (agentForeground || atPrompt)
        guard enabled,
              let text = pb.string(forType: .string),
              Self.needsConfirmation(text, bracketed: bracketed, agentForeground: agentForeground) else {
            super.paste(sender)
            return
        }
        let alert = NSAlert()
        alert.messageText = String(localized: "确认粘贴到终端?")
        alert.informativeText = Self.preview(text)
        alert.alertStyle = .warning
        alert.addButton(withTitle: String(localized: "粘贴"))
        alert.addButton(withTitle: String(localized: "取消"))
        if alert.runModal() == .alertFirstButtonReturn {
            super.paste(sender)
        }
    }

    /// 路径粘贴不走 super.paste(那条路只认字符串),按终端当前括号粘贴模式自己包
    private func sendAsPaste(_ text: String) {
        guard inputEnabled else { return }
        let payload = getTerminal().bracketedPasteMode
            ? "\u{1b}[200~\(text)\u{1b}[201~" : text
        if let session {
            session.sendText(payload)
        } else {
            send(txt: payload)
        }
    }

    /// 剪贴板图片落盘成临时 PNG(TIFF 转码),返回文件路径;没有图片返回 nil
    static func saveClipboardImage(_ pb: NSPasteboard) -> String? {
        var data = pb.data(forType: .png)
        if data == nil, let tiff = pb.data(forType: .tiff) {
            data = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:])
        }
        guard let data else { return nil }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("termite-clipboard-\(UUID().uuidString.prefix(8)).png")
        guard (try? data.write(to: url)) != nil else { return nil }
        return url.path
    }

    /// 什么时候要先确认:
    /// - 前台是 Claude Code 等 agent 且开了括号粘贴:贴的是给 AI 的文字,什么都不会被执行,不打扰;
    /// - 开了括号粘贴(zsh 默认):多行也只是进输入行、要再按回车才跑,只拦高危命令;
    /// - 没开括号粘贴:换行就等于回车,多行一律确认
    static func needsConfirmation(_ text: String, bracketed: Bool, agentForeground: Bool) -> Bool {
        // 带 ESC 等控制字符:可能藏着 ESC[201~ 提前结束括号粘贴,后半段直接执行。永远先确认
        if containsControlCharacters(text) { return true }
        if bracketed && agentForeground { return false }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !bracketed, trimmed.contains("\n") { return true }
        return isDangerous(trimmed)
    }

    /// 除换行、回车、Tab 以外的 C0 / DEL / C1 控制字符
    static func containsControlCharacters(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            let v = scalar.value
            return (v < 0x20 && v != 0x0A && v != 0x0D && v != 0x09) || v == 0x7F || (0x80...0x9F).contains(v)
        }
    }

    /// 剥掉控制字符(保留换行、Tab):程序自己往终端里贴的文字(AI 生成的命令、报错交接)一律先过这里
    static func strippingControlCharacters(_ text: String) -> String {
        String(String.UnicodeScalarView(text.replacingOccurrences(of: "\r\n", with: "\n").unicodeScalars.filter { scalar in
            let v = scalar.value
            return v == 0x0A || v == 0x09 || !(v < 0x20 || v == 0x7F || (0x80...0x9F).contains(v))
        }))
    }

    /// 高危命令片段:sudo、rm -rf、格式化磁盘、fork 炸弹、把网上下载的脚本直接喂给 shell
    static func isDangerous(_ text: String) -> Bool {
        let lower = text.lowercased()
        let lines = lower.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        if lines.contains(where: { $0.hasPrefix("sudo ") }) { return true }
        let dangerous = ["rm -rf", "rm -fr", "mkfs", "dd if=", "shutdown", "reboot", ":(){", "> /dev/sd", "chmod -r 777 /"]
        if dangerous.contains(where: { lower.contains($0) }) { return true }
        // curl … | sh / wget … | sudo bash / … | python3:管道进解释器
        return lower.range(
            of: #"(curl|wget)[^|\n]*\|\s*(sudo\s+)?(ba|z|fi|da|k)?sh\b|(curl|wget)[^|\n]*\|\s*(sudo\s+)?(python3?|ruby|perl|node)\b"#,
            options: .regularExpression
        ) != nil
    }

    static func preview(_ text: String) -> String {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        var shown = lines.prefix(12).joined(separator: "\n")
        if lines.count > 12 {
            shown += "\n…"
        }
        let header = lines.count > 1 ? String(localized: "共 \(lines.count) 行:\n\n") : ""
        return String((header + shown).prefix(1200))
    }
}

/// 悬停预览追踪区的 owner:移动事件由全局监视器处理,这里只负责出界收起
private final class ImageHoverTrackingResponder: NSResponder {
    override func mouseMoved(with event: NSEvent) {}
    override func mouseEntered(with event: NSEvent) {}
    override func mouseExited(with event: NSEvent) {
        MainActor.assumeIsolated { ImagePathPreview.shared.hide() }
    }
}
