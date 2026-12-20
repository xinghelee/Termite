import AppKit
import Carbon.HIToolbox
import OSLog
import SwiftUI

/// 下拉终端全局热键选项(可在设置切换;⌥Space 与 Raycast/Alfred 等冲突,默认用 ⌃⌥⌘Space)
enum QuickTerminalHotkey: String, CaseIterable, Identifiable {
    case ctrlOptCmdSpace
    case optSpace
    case f12

    var id: String { rawValue }

    var label: String {
        switch self {
        case .ctrlOptCmdSpace: return "⌃⌥⌘Space"
        case .optSpace: return "⌥Space"
        case .f12: return "F12"
        }
    }

    var keyCode: UInt32 {
        switch self {
        case .ctrlOptCmdSpace, .optSpace: return UInt32(kVK_Space)
        case .f12: return UInt32(kVK_F12)
        }
    }

    var carbonModifiers: UInt32 {
        switch self {
        case .ctrlOptCmdSpace: return UInt32(controlKey | optionKey | cmdKey)
        case .optSpace: return UInt32(optionKey)
        case .f12: return 0
        }
    }

    static var current: QuickTerminalHotkey {
        UserDefaults.standard.string(forKey: SettingsKeys.quickTerminalHotkey)
            .flatMap(QuickTerminalHotkey.init(rawValue:)) ?? .ctrlOptCmdSpace
    }

    /// 主菜单「下拉终端」项显示用的快捷键
    var menuShortcut: KeyboardShortcut {
        switch self {
        case .ctrlOptCmdSpace: return KeyboardShortcut(.space, modifiers: [.control, .option, .command])
        case .optSpace: return KeyboardShortcut(.space, modifiers: .option)
        case .f12: return KeyboardShortcut(KeyEquivalent(Character(UnicodeScalar(UInt32(NSF12FunctionKey))!)), modifiers: [])
        }
    }
}

/// 下拉终端尺寸样式:顶部居中(默认)/ 顶部通栏 / 全屏
enum QuickTerminalPosition: String, CaseIterable, Identifiable {
    case top
    case topBar
    case fullScreen

    var id: String { rawValue }

    var label: String {
        switch self {
        case .top: return String(localized: "顶部居中")
        case .topBar: return String(localized: "顶部通栏")
        case .fullScreen: return String(localized: "全屏")
        }
    }

    /// 默认尺寸(占屏幕可用区的宽、高比例)
    var defaultSize: CGSize {
        switch self {
        case .top: return CGSize(width: 0.62, height: 0.45)
        case .topBar: return CGSize(width: 1, height: 0.45)
        case .fullScreen: return CGSize(width: 1, height: 1)
        }
    }

    /// 全屏不许拖;通栏只许拖高度
    var isResizable: Bool { self != .fullScreen }
    var isWidthFixed: Bool { self != .top }

    static var current: QuickTerminalPosition {
        UserDefaults.standard.string(forKey: SettingsKeys.quickTerminalPosition)
            .flatMap(QuickTerminalPosition.init(rawValue:)) ?? .top
    }

    /// 用户拖过的尺寸(比例);没拖过用默认
    var size: CGSize {
        guard isResizable,
              let parts = UserDefaults.standard.string(forKey: SettingsKeys.quickTerminalSizePrefix + rawValue)?
                .split(separator: ",").compactMap({ Double($0) }),
              parts.count == 2 else { return defaultSize }
        let width = isWidthFixed ? defaultSize.width : min(max(parts[0], 0.25), 1)
        return CGSize(width: width, height: min(max(parts[1], 0.15), 1))
    }

    func saveSize(_ fraction: CGSize) {
        UserDefaults.standard.set("\(fraction.width),\(fraction.height)",
                                  forKey: SettingsKeys.quickTerminalSizePrefix + rawValue)
    }
}

/// Quake 式下拉终端:全局热键(Carbon RegisterEventHotKey,无需辅助功能权限)
/// 从屏幕顶部滑下一块非激活浮动面板,承载一个独立于标签体系的终端会话。
@MainActor
final class QuickTerminalController: NSObject, NSWindowDelegate {
    static let shared = QuickTerminalController()
    private static let log = Logger(subsystem: "com.termite.app", category: "quickTerminal")

    private(set) var session: TerminalSession?
    private var panel: NSPanel?
    private var hotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?

    /// 收起动画进行中(此时 isVisible 仍为 true,别把它当成「显示着」)
    private var isHiding = false
    /// 本次弹出所在的屏幕,拖尺寸时按它换算比例
    private var shownScreen: NSScreen?
    /// 卡片视图:承载终端,做滑入滑出动画
    private var cardView: QuickCardView?

    private var isVisible: Bool { (panel?.isVisible ?? false) && !isHiding }

    static let defaultOpacity = 0.45

    /// macOS 26+ 用系统 Liquid Glass(NSGlassEffectView,真实折射 + 边缘受光);旧系统回退毛玻璃
    static var usesGlass: Bool {
        if #available(macOS 26.0, *) { return true }
        return false
    }

    /// 半透明开关与不透明度(关 = 1)
    static var backgroundOpacity: CGFloat {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: SettingsKeys.quickTerminalTranslucent) as? Bool ?? true else { return 1 }
        let value = defaults.object(forKey: SettingsKeys.quickTerminalOpacity) as? Double ?? Self.defaultOpacity
        return CGFloat(min(max(value, 0.2), 1))
    }

    private var autoHideEnabled: Bool {
        UserDefaults.standard.object(forKey: SettingsKeys.quickTerminalAutoHide) as? Bool ?? true
    }

    // MARK: - 全局热键

    func registerHotKeyIfEnabled() {
        let enabled = UserDefaults.standard.object(forKey: SettingsKeys.quickTerminal) as? Bool ?? true
        guard enabled, hotKeyRef == nil else { return }

        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(
            GetEventDispatcherTarget(),
            { _, _, _ -> OSStatus in
                DispatchQueue.main.async {
                    QuickTerminalController.shared.toggle()
                }
                return noErr
            },
            1,
            &eventType,
            nil,
            &eventHandlerRef
        )

        let hotkey = QuickTerminalHotkey.current
        let hotKeyID = EventHotKeyID(signature: OSType(0x544D5445), id: 1) // "TMTE"
        RegisterEventHotKey(
            hotkey.keyCode,
            hotkey.carbonModifiers,
            hotKeyID,
            GetEventDispatcherTarget(),
            0,
            &hotKeyRef
        )
    }

    /// 设置里切换了热键:注销重注册
    func reregisterHotKey() {
        unregisterHotKey()
        registerHotKeyIfEnabled()
    }

    func unregisterHotKey() {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
            self.hotKeyRef = nil
        }
        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
            self.eventHandlerRef = nil
        }
    }

    // MARK: - 显隐

    func toggle() {
        guard let panel, isVisible else {
            Self.log.info("toggle: show (panel=\(self.panel != nil), isHiding=\(self.isHiding))")
            show()
            return
        }
        // 非激活面板的 isKeyWindow 在 app 未激活时不可靠(看着有焦点却报 false),
        // 只有关了自动收起、确实被晾在后面时才「先拿回焦点」;其余一律收起
        let isKey = panel.isKeyWindow
        Self.log.info("toggle: visible, isKey=\(isKey), appActive=\(NSApp.isActive), autoHide=\(self.autoHideEnabled)")
        if !autoHideEnabled, !isKey {
            focus(panel)
        } else {
            hide()
        }
    }

    // MARK: - 几何

    /// 卡片左右下三边给阴影留的透明边
    fileprivate static let shadowMargin: CGFloat = 36
    /// 悬浮卡片与屏幕可用区四边的间隙:卡片整块浮着,四角全圆
    fileprivate static let edgeGap: CGFloat = 8
    fileprivate static let cornerRadius: CGFloat = 20

    /// 鼠标所在的屏幕;找不到退回主屏
    private static func screenUnderMouse() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
    }

    /// 卡片能占的区域:屏幕可用区四边各让出间隙;尺寸比例以它为基准
    private static func availableRect(on screen: NSScreen) -> NSRect {
        screen.visibleFrame.insetBy(dx: edgeGap, dy: edgeGap)
    }

    /// 卡片(看得见的终端面板)的屏幕坐标:顶部留间隙、水平居中
    private func cardFrame(on screen: NSScreen, size fraction: CGSize) -> NSRect {
        let available = Self.availableRect(on: screen)
        let width = (available.width * fraction.width).rounded()
        let height = (available.height * fraction.height).rounded()
        return NSRect(x: (available.midX - width / 2).rounded(), y: available.maxY - height, width: width, height: height)
    }

    /// 窗口 = 卡片左右下外扩阴影边,上沿抬到屏幕可用区顶边(菜单栏下沿):那条线是裁剪线,
    /// 卡片从它下面钻出来,再落到间隙之下
    private func windowFrame(forCard card: NSRect) -> NSRect {
        let m = Self.shadowMargin
        let g = Self.edgeGap
        return NSRect(x: card.minX - m, y: card.minY - m, width: card.width + 2 * m, height: card.height + m + g)
    }

    private func place(_ panel: NSPanel, on screen: NSScreen, size fraction: CGSize) {
        panel.setFrame(windowFrame(forCard: cardFrame(on: screen, size: fraction)), display: true)
    }

    private func updateResizeHandles(for position: QuickTerminalPosition) {
        cardView?.setResizableEdges(
            bottom: position.isResizable,
            sides: position.isResizable && !position.isWidthFixed
        )
    }

    // MARK: - 动画(仿 Dock 自动隐藏:整块不透明地从屏幕边缘滑出,不淡入、不缩放)

    private func show() {
        let panel = ensurePanel()
        guard let screen = Self.screenUnderMouse() else { return }
        let position = QuickTerminalPosition.current
        updateResizeHandles(for: position)
        let wasOnScreen = panel.isVisible
        if !wasOnScreen {
            shownScreen = screen
            place(panel, on: screen, size: position.size)
        }
        isHiding = false
        // 先挂动画再 orderFront:同一事务提交,首帧就停在「藏在顶边之上」
        animateCard(visible: true) { _ in }
        focus(panel)
    }

    private func focus(_ panel: NSPanel) {
        panel.makeKeyAndOrderFront(nil)
        if let terminalView = session?.terminalView {
            panel.makeFirstResponder(terminalView)
        }
    }

    private func hide() {
        guard let panel, isVisible else { return }
        isHiding = true
        animateCard(visible: false) { [weak self, weak panel] finished in
            // 收起途中又被唤出:新动画顶掉了这一个,别把刚弹出的面板藏掉
            guard finished, let self, let panel, self.isHiding else { return }
            self.isHiding = false
            panel.orderOut(nil)
            self.cardView?.layer?.removeAnimation(forKey: "slide")
        }
    }

    /// 卡片层只做位移动画,模型值永远是原位(identity):动画撤掉也不会跳。
    /// 弹出 = 临界阻尼弹簧(不过冲,过冲会在顶边露缝),时长与面板大小无关,全屏也不拖沓;
    /// 收起 = 加速离场。半路反向从呈现层当前位置接着走。
    /// 「减弱动态效果」开着就只淡入淡出
    private func animateCard(visible: Bool, completion: @escaping (_ finished: Bool) -> Void) {
        guard let card = cardView, let layer = card.layer else {
            completion(true)
            return
        }
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let animation: CAAnimation
        if reduceMotion {
            let fade = CABasicAnimation(keyPath: "opacity")
            let current = layer.animation(forKey: "slide") != nil ? layer.presentation()?.opacity : nil
            fade.fromValue = current ?? (visible ? 0 : 1)
            fade.toValue = visible ? 1 : 0
            fade.duration = 0.15
            animation = fade
        } else {
            // 整块卡片 + 阴影都缩回顶边之上(窗口上沿即裁剪线)
            let hiddenY = card.bounds.height + Self.edgeGap + Self.shadowMargin
            let current = layer.animation(forKey: "slide") != nil
                ? (layer.presentation()?.value(forKeyPath: "transform.translation.y") as? CGFloat)
                : nil
            let from = current ?? (visible ? hiddenY : 0)
            if visible {
                let spring = CASpringAnimation(keyPath: "transform.translation.y")
                spring.mass = 1
                spring.stiffness = 340
                spring.damping = 2 * sqrt(spring.stiffness * spring.mass) // 临界阻尼
                spring.fromValue = from
                spring.toValue = 0
                spring.duration = spring.settlingDuration
                animation = spring
            } else {
                let slide = CABasicAnimation(keyPath: "transform.translation.y")
                slide.fromValue = from
                slide.toValue = hiddenY
                slide.duration = 0.2
                slide.timingFunction = CAMediaTimingFunction(controlPoints: 0.4, 0, 0.9, 0.55)
                animation = slide
            }
        }
        animation.fillMode = .both
        animation.isRemovedOnCompletion = false

        let token = UUID().uuidString
        animation.setValue(token, forKey: "token")
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak layer] in
            let stillCurrent = (layer?.animation(forKey: "slide")?.value(forKey: "token") as? String) == token
            completion(stillCurrent)
        }
        layer.removeAnimation(forKey: "slide")
        layer.add(animation, forKey: "slide")
        CATransaction.commit()
        if visible {
            // 弹出动画到位后撤掉(模型值本就是原位),省得 fill 一直挂着
            let duration = animation.duration
            DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.05) { [weak layer] in
                guard let layer, (layer.animation(forKey: "slide")?.value(forKey: "token") as? String) == token else { return }
                layer.removeAnimation(forKey: "slide")
            }
        }
    }

    /// 设置里换了尺寸样式:显示着就原地换到新尺寸
    func applyPosition() {
        guard let panel, isVisible, let screen = shownScreen ?? Self.screenUnderMouse() else { return }
        let position = QuickTerminalPosition.current
        updateResizeHandles(for: position)
        place(panel, on: screen, size: position.size)
    }

    // MARK: - 拖边调整尺寸(无边框面板没有系统 live resize,自己做)

    private var resizeBase: CGSize?
    private var liveFraction: CGSize?

    fileprivate func resizeBegan() {
        resizeBase = cardView?.bounds.size
    }

    fileprivate func resizeChanged(edge: QuickResizeHandle.Edge, grow: CGFloat) {
        guard let panel, let base = resizeBase, let screen = shownScreen ?? panel.screen else { return }
        let visible = Self.availableRect(on: screen)
        let position = QuickTerminalPosition.current
        var fraction = CGSize(width: base.width / visible.width, height: base.height / visible.height)
        switch edge {
        case .bottom:
            fraction.height = (base.height + grow) / visible.height
        case .left, .right:
            // 水平居中,拖一侧两侧一起长
            fraction.width = (base.width + grow * 2) / visible.width
        }
        if position.isWidthFixed { fraction.width = position.defaultSize.width }
        fraction.width = min(max(fraction.width, 0.25), 1)
        fraction.height = min(max(fraction.height, 0.15), 1)
        liveFraction = fraction
        place(panel, on: screen, size: fraction)
    }

    fileprivate func resizeEnded() {
        if let liveFraction { QuickTerminalPosition.current.saveSize(liveFraction) }
        resizeBase = nil
        liveFraction = nil
    }

    /// Esc 收起:只在 shell 停在提示符、前台没有全屏程序/TUI 时才收;
    /// vim、claude 这类程序自己要用 Esc,一律放行。没有 shell 集成判断不了,也放行
    private func handleEscape() -> Bool {
        guard let session, isVisible,
              session.isAtIntegratedPrompt, !session.requiresSharedTUILayout else { return false }
        hide()
        return true
    }

    // MARK: - NSWindowDelegate

    func windowDidResignKey(_ notification: Notification) {
        guard autoHideEnabled, isVisible, resizeBase == nil else { return }
        hide()
    }

    private func ensurePanel() -> NSPanel {
        // 会话退出过(exit)则重建
        if let session, case .exited = session.state {
            panel?.orderOut(nil)
            panel = nil
            cardView = nil
            self.session = nil
        }
        if let panel { return panel }

        let session = TerminalSession()
        session.onProcessExit = { [weak self] in
            self?.hide()
        }
        self.session = session

        // 无边框:系统窗口阴影/描边按静态窗口形状画,跟不上卡片滑动;圆角和阴影都由卡片自己画
        let initialSize = NSSize(width: 900, height: 500)
        let panel = QuickPanel(
            contentRect: NSRect(origin: .zero, size: initialSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isMovable = false
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.delegate = self
        panel.onEscape = { [weak self] in self?.handleEscape() ?? false }
        panel.appearance = NSAppearance(named: ThemeStore.shared.current.appearanceName)

        // 窗口内容 = 裁剪层(上沿即屏幕可用区顶边)→ 卡片(阴影 + 圆角)→ 终端
        let clip = NSView(frame: NSRect(origin: .zero, size: initialSize))
        clip.wantsLayer = true
        clip.layer?.masksToBounds = true
        let hosting = NSHostingView(rootView: QuickTerminalContent(session: session))
        let card = QuickCardView(content: hosting, controller: self)
        let m = Self.shadowMargin
        card.frame = NSRect(x: m, y: m, width: initialSize.width - 2 * m, height: initialSize.height - m - Self.edgeGap)
        card.autoresizingMask = [.width, .height]
        clip.addSubview(card)
        panel.contentView = clip
        cardView = card
        self.panel = panel
        applyTranslucency()
        return panel
    }

    // MARK: - 主题/字体联动

    func applyTheme() {
        guard let session else { return }
        ThemeStore.shared.apply(to: session.terminalView)
        panel?.appearance = NSAppearance(named: ThemeStore.shared.current.appearanceName)
        applyTranslucency()
    }

    /// 半透明:终端自身底色 alpha 归零(保留 RGB,反显条/暗淡字按它推算,需 fork 版 SwiftTerm),
    /// 色调只由卡片里的一层「主题底色 × 不透明度」提供,压在毛玻璃上,全卡片均匀
    func applyTranslucency() {
        let opacity = Self.backgroundOpacity
        let base = ThemeStore.shared.current.backgroundNSColor
        session?.terminalView.nativeBackgroundColor = opacity < 1 ? base.withAlphaComponent(0) : base
        cardView?.setTranslucent(opacity < 1, tint: base.withAlphaComponent(opacity))
    }

    func applyFont() {
        session?.terminalView.font = FontPrefs.font()
        if let view = session?.terminalView, view.lineSpacing != FontPrefs.lineSpacing {
            view.lineSpacing = FontPrefs.lineSpacing
        }
    }
}

/// 可成为 key window 的非激活面板(borderless/nonactivating 默认不能接收键盘)
private final class QuickPanel: NSPanel {
    /// 返回 true = Esc 已被消费(面板收起),不再交给终端
    var onEscape: (() -> Bool)?

    override var canBecomeKey: Bool { true }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, event.keyCode == 53,
           event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function]).isEmpty,
           onEscape?() == true {
            return
        }
        super.sendEvent(event)
    }
}

/// 卡片:外层画阴影(随卡片一起滑,做位移动画);里面是材质层 + 圆角裁剪的终端内容。
/// 材质:macOS 26+ = Liquid Glass(主题底色作玻璃着色),旧系统 = behind-window 毛玻璃
private final class QuickCardView: NSView {
    private let clip = NSView()
    private var glass: NSView?
    private let backdrop = NSVisualEffectView()
    private let bottomHandle = QuickResizeHandle(edge: .bottom)
    private let leftHandle = QuickResizeHandle(edge: .left)
    private let rightHandle = QuickResizeHandle(edge: .right)

    init(content: NSView, controller: QuickTerminalController) {
        super.init(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        wantsLayer = true
        layer?.masksToBounds = false
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.3
        layer?.shadowRadius = 18
        layer?.shadowOffset = CGSize(width: 0, height: -6)

        let radius = QuickTerminalController.cornerRadius
        clip.wantsLayer = true
        clip.layer?.masksToBounds = true
        clip.layer?.cornerRadius = radius
        clip.layer?.cornerCurve = .continuous

        if #available(macOS 26.0, *) {
            let glassView = NSGlassEffectView(frame: bounds)
            glassView.autoresizingMask = [.width, .height]
            glassView.cornerRadius = radius
            glassView.style = .regular
            clip.frame = glassView.bounds
            glassView.contentView = clip
            addSubview(glassView)
            glass = glassView
        } else {
            clip.frame = bounds
            clip.autoresizingMask = [.width, .height]
            addSubview(clip)
            // 状态钉死 active:非激活面板拿不到「窗口激活」,跟随会退成平底
            backdrop.frame = clip.bounds
            backdrop.autoresizingMask = [.width, .height]
            backdrop.blendingMode = .behindWindow
            backdrop.material = .hudWindow
            backdrop.state = .active
            backdrop.isHidden = true
            clip.addSubview(backdrop)
        }

        content.frame = clip.bounds
        content.autoresizingMask = [.width, .height]
        clip.addSubview(content)

        let t = QuickResizeHandle.thickness
        bottomHandle.frame = NSRect(x: radius, y: 0, width: bounds.width - 2 * radius, height: t)
        bottomHandle.autoresizingMask = [.width, .maxYMargin]
        leftHandle.frame = NSRect(x: 0, y: radius, width: t, height: bounds.height - 2 * radius)
        leftHandle.autoresizingMask = [.height, .maxXMargin]
        rightHandle.frame = NSRect(x: bounds.width - t, y: radius, width: t, height: bounds.height - 2 * radius)
        rightHandle.autoresizingMask = [.height, .minXMargin]
        for handle in [bottomHandle, leftHandle, rightHandle] {
            handle.onBegin = { [weak controller] in controller?.resizeBegan() }
            handle.onDrag = { [weak controller] edge, grow in controller?.resizeChanged(edge: edge, grow: grow) }
            handle.onEnd = { [weak controller] in controller?.resizeEnded() }
            addSubview(handle)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// tint:主题底色 × 不透明度。玻璃上它是着色;旧系统由 SwiftUI 内容层铺这层底色
    func setTranslucent(_ translucent: Bool, tint: NSColor) {
        if #available(macOS 26.0, *), let glassView = glass as? NSGlassEffectView {
            glassView.tintColor = translucent ? tint : nil
        } else {
            backdrop.isHidden = !translucent
        }
    }

    func setResizableEdges(bottom: Bool, sides: Bool) {
        bottomHandle.isHidden = !bottom
        leftHandle.isHidden = !sides
        rightHandle.isHidden = !sides
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        // 阴影路径显式给出:不让 CA 每帧按内容 alpha 推算(那才是真卡)
        layer?.shadowPath = CGPath(
            roundedRect: bounds,
            cornerWidth: QuickTerminalController.cornerRadius,
            cornerHeight: QuickTerminalController.cornerRadius,
            transform: nil
        )
    }
}

/// 卡片边缘的拖拽条:下边调高度,左右两边调宽度(居中对称)
private final class QuickResizeHandle: NSView {
    enum Edge { case bottom, left, right }
    static let thickness: CGFloat = 5

    let edge: Edge
    var onBegin: (() -> Void)?
    var onDrag: ((Edge, CGFloat) -> Void)?
    var onEnd: (() -> Void)?

    init(edge: Edge) {
        self.edge = edge
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: edge == .bottom ? .resizeUpDown : .resizeLeftRight)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        let start = NSEvent.mouseLocation
        onBegin?()
        while let next = window?.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            let point = NSEvent.mouseLocation
            let grow: CGFloat
            switch edge {
            case .bottom: grow = start.y - point.y
            case .left: grow = start.x - point.x
            case .right: grow = point.x - start.x
            }
            onDrag?(edge, grow)
            if next.type == .leftMouseUp { break }
        }
        onEnd?()
    }
}

/// 面板内容:终端 + 底部提示条
private struct QuickTerminalContent: View {
    let session: TerminalSession
    @AppStorage(SettingsKeys.quickTerminalTranslucent) private var translucent = true
    @AppStorage(SettingsKeys.quickTerminalOpacity) private var opacity = QuickTerminalController.defaultOpacity

    var body: some View {
        VStack(spacing: 0) {
            TerminalHostView(terminalView: session.terminalView)
                .padding(.horizontal, 10)
                .padding(.top, 10)
            HStack {
                Image(systemName: "rectangle.topthird.inset.filled")
                    .font(.system(size: 9))
                Text("下拉终端 · \(QuickTerminalHotkey.current.label) 收起")
                    .font(.system(size: 10))
                Spacer()
            }
            .foregroundStyle(.tertiary)
            .padding(.horizontal, 14)
            .padding(.top, 4)
            .padding(.bottom, 8)
        }
        .background(background)
    }

    /// 不透明:主题底色铺满。半透明:玻璃自己按主题色着色,这里留空;旧系统在毛玻璃上铺一层半透明底色
    private var background: Color {
        let base = ThemeStore.shared.current.backgroundNSColor
        guard translucent, opacity < 1 else { return Color(nsColor: base) }
        if QuickTerminalController.usesGlass { return .clear }
        return Color(nsColor: base.withAlphaComponent(CGFloat(min(max(opacity, 0.2), 1))))
    }
}
