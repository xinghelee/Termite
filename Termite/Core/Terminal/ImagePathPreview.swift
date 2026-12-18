import AppKit
import ImageIO
import WebKit

/// 鼠标悬停在终端里的图片路径上(⌘V 贴进去的截图路径、ls/agent 输出里的 xxx.png)
/// 时,在路径下方浮出缩略图。浮层是不接收鼠标、不抢焦点的子窗口,盖在终端之上,
/// 不改动终端网格,TUI 刷新不受影响。
@MainActor
final class ImagePathPreview {
    static let shared = ImagePathPreview()

    static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "webp", "heic", "heif",
        "tif", "tiff", "bmp", "ico", "icns", "svg",
    ]

    static func isImagePath(_ path: String) -> Bool {
        imageExtensions.contains((path as NSString).pathExtension.lowercased())
    }

    /// 悬停是无点击触发、路径来自不可信的终端输出:网络挂载点上的 stat 可能卡住主线程,一律不碰。
    /// 判定在「拼 cwd + 规整 ../ 与重复斜杠」之后的绝对路径上做、不区分大小写,
    /// 且只做字符串运算,不会碰到网络挂载点
    static func isOnNetworkMount(_ path: String, cwd: String?) -> Bool {
        var absolute = (path as NSString).expandingTildeInPath
        if !absolute.hasPrefix("/") {
            guard let cwd else { return false }
            absolute = (cwd as NSString).appendingPathComponent(absolute)
        }
        // standardizingPath 遇到 /private/var/automount 前缀会查文件系统,先用折叠斜杠后的原串截住
        let mounts = ["/net", "/network", "/automount", "/var/automount", "/private/var/automount"]
        func onMount(_ p: String) -> Bool {
            let lower = p.lowercased()
            return mounts.contains { lower == $0 || lower.hasPrefix($0 + "/") }
        }
        let collapsed = absolute.split(separator: "/", omittingEmptySubsequences: true).joined(separator: "/")
        if onMount("/" + collapsed) { return true }
        return onMount((absolute as NSString).standardizingPath)
    }

    /// 超过此大小的文件不解码
    nonisolated static let maxFileBytes: Int64 = 64 * 1024 * 1024

    private let hoverDelay: TimeInterval = 0.35
    private let maxSize = NSSize(width: 420, height: 300)

    private var panel: NSPanel?
    private weak var hostWindow: NSWindow?
    /// 正在显示(或等待显示)的路径;同一路径上移动鼠标不重复触发
    private var currentPath: String?
    private var pendingShow: DispatchWorkItem?
    private var loadGeneration = 0

    private init() {
        // 所有监视器都只观察不消费
        NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { event in
            nonisolated(unsafe) let event = event
            MainActor.assumeIsolated { ImagePathPreview.shared.handleMouseMoved(event) }
            return event
        }
        NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]
        ) { event in
            MainActor.assumeIsolated { ImagePathPreview.shared.hide() }
            return event
        }
        NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { ImagePathPreview.shared.hide() }
        }
    }

    /// 让窗口收到鼠标移动事件。macOS 26 起 SwiftTerm 自己也改用 acceptsMouseMovedEvents
    /// (带 .mouseMoved 的追踪区在 Tahoe 上会合成假的左键按下);更早系统用追踪区,
    /// 避免首响应者终端收到指针在别处时的移动事件
    func enableMouseMoved(for view: TermiteTerminalView) {
        if #available(macOS 26, *) {
            view.window?.acceptsMouseMovedEvents = true
        }
    }

    private func handleMouseMoved(_ event: NSEvent) {
        guard let window = event.window,
              let contentView = window.contentView,
              let hit = contentView.hitTest(contentView.convert(event.locationInWindow, from: nil))
        else { return hide() }
        var view: NSView? = hit
        while let current = view, !(current is TermiteTerminalView) { view = current.superview }
        guard let terminal = view as? TermiteTerminalView else { return hide() }
        // 图片路径优先;否则看是不是本机服务链接(localhost:5173 之类)
        let key: String
        let anchor: NSRect
        let loader: (NSRect, NSWindow) -> Void
        if let (path, rect) = terminal.imagePathHit(atWindowPoint: event.locationInWindow) {
            key = path
            anchor = rect
            loader = { [weak self] a, w in self?.load(path: path, anchor: a, window: w) }
        } else if Self.localPreviewEnabled,
                  let (hit, rect) = terminal.localURLHit(atWindowPoint: event.locationInWindow),
                  let url = WebPageSnapshotter.origin(of: hit) {
            // 只预览站点首页:悬停是无点击触发、链接来自不可信输出,带路径/参数的 GET
            // 可能有副作用(如 /admin/delete?id=1),不能替用户去请求
            key = "url:" + url.absoluteString
            anchor = rect
            loader = { [weak self] a, w in self?.loadWeb(url: url, anchor: a, window: w) }
        } else {
            return hide()
        }
        let screenAnchor = window.convertToScreen(terminal.convert(anchor, to: nil))
        guard key != currentPath else { return }
        // 已在预览别的图:直接切换,不再等悬停延时
        let delay = panel?.isVisible == true ? 0 : hoverDelay
        hide()
        currentPath = key
        let work = DispatchWorkItem { [weak self, weak window] in
            guard let self, let window, self.currentPath == key else { return }
            loader(screenAnchor, window)
        }
        pendingShow = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func hide() {
        pendingShow?.cancel()
        pendingShow = nil
        currentPath = nil
        loadGeneration += 1
        if let panel {
            hostWindow?.removeChildWindow(panel)
            panel.orderOut(nil)
        }
        hostWindow = nil
    }

    private func load(path: String, anchor: NSRect, window: NSWindow) {
        loadGeneration += 1
        let generation = loadGeneration
        let scale = window.backingScaleFactor
        let maxPixels = Int(max(maxSize.width, maxSize.height) * scale)
        DispatchQueue.global(qos: .userInitiated).async {
            let loaded = Self.loadThumbnail(path: path, maxPixels: maxPixels)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let preview = ImagePathPreview.shared
                    guard preview.loadGeneration == generation, preview.currentPath == path,
                          let loaded else { return }
                    preview.present(loaded, path: path, anchor: anchor, window: window)
                }
            }
        }
    }

    private struct Loaded: @unchecked Sendable {
        let image: NSImage
        let pixelSize: NSSize?
        let byteCount: Int64?
    }

    nonisolated private static func loadThumbnail(path: String, maxPixels: Int) -> Loaded? {
        let url = URL(fileURLWithPath: path)
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              attrs[.type] as? FileAttributeType == .typeRegular else { return nil }
        let bytes = (attrs[.size] as? NSNumber)?.int64Value
        if let bytes, bytes > maxFileBytes { return nil }
        if let source = CGImageSourceCreateWithURL(url as CFURL, nil),
           CGImageSourceGetCount(source) > 0 {
            let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixels,
            ]
            if let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
                var pixelSize: NSSize?
                if let w = props?[kCGImagePropertyPixelWidth] as? Int,
                   let h = props?[kCGImagePropertyPixelHeight] as? Int {
                    // EXIF 方向 5–8 是转了 90°,原始宽高要对调
                    let orientation = props?[kCGImagePropertyOrientation] as? Int ?? 1
                    pixelSize = orientation >= 5 ? NSSize(width: h, height: w) : NSSize(width: w, height: h)
                }
                let image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                return Loaded(image: image, pixelSize: pixelSize, byteCount: bytes)
            }
        }
        // SVG 等 ImageIO 不认的格式交给 NSImage
        guard let image = NSImage(contentsOf: url), image.size.width > 0, image.size.height > 0 else { return nil }
        return Loaded(image: image, pixelSize: nil, byteCount: bytes)
    }

    private func present(_ loaded: Loaded, path: String, anchor: NSRect, window: NSWindow) {
        let natural = loaded.pixelSize.map { NSSize(width: $0.width / window.backingScaleFactor,
                                                     height: $0.height / window.backingScaleFactor) }
            ?? loaded.image.size
        var captionParts = [(path as NSString).lastPathComponent]
        if let px = loaded.pixelSize { captionParts.append("\(Int(px.width))×\(Int(px.height))") }
        if let bytes = loaded.byteCount {
            captionParts.append(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
        }
        present(image: loaded.image, natural: natural, caption: captionParts.joined(separator: "  ·  "),
                anchor: anchor, window: window)
    }

    // MARK: - 本机服务链接预览

    /// 设置开关(默认开)
    static var localPreviewEnabled: Bool {
        UserDefaults.standard.object(forKey: SettingsKeys.localURLPreview) as? Bool ?? true
    }

    private func loadWeb(url: URL, anchor: NSRect, window: NSWindow) {
        loadGeneration += 1
        let generation = loadGeneration
        let key = "url:" + url.absoluteString
        WebPageSnapshotter.shared.snapshot(url) { [weak self] image, title in
            guard let self, self.loadGeneration == generation, self.currentPath == key, let image else { return }
            var parts: [String] = []
            if let title, !title.isEmpty { parts.append(title) }
            parts.append((url.host ?? "") + (url.port.map { ":\($0)" } ?? "") + url.path)
            self.present(image: image, natural: image.size, caption: parts.joined(separator: "  ·  "),
                         anchor: anchor, window: window)
        }
    }

    private func present(image: NSImage, natural: NSSize, caption captionText: String, anchor: NSRect, window: NSWindow) {
        let fit = min(1, maxSize.width / natural.width, maxSize.height / natural.height)
        let imageSize = NSSize(width: max(1, (natural.width * fit).rounded()),
                               height: max(1, (natural.height * fit).rounded()))
        let caption = NSTextField(labelWithString: captionText)
        caption.font = .systemFont(ofSize: 11)
        caption.textColor = .secondaryLabelColor
        caption.lineBreakMode = .byTruncatingMiddle

        let padding: CGFloat = 8
        let captionHeight: CGFloat = 16
        let width = max(imageSize.width, 160) + padding * 2
        let height = imageSize.height + captionHeight + padding * 2 + 6

        let container = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        container.material = .popover
        container.state = .active
        container.wantsLayer = true
        container.layer?.cornerRadius = 10
        container.layer?.masksToBounds = true

        let imageView = NSImageView(frame: NSRect(
            x: ((width - imageSize.width) / 2).rounded(),
            y: padding + captionHeight + 6,
            width: imageSize.width, height: imageSize.height))
        imageView.image = image
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.wantsLayer = true
        imageView.layer?.cornerRadius = 4
        imageView.layer?.masksToBounds = true
        container.addSubview(imageView)

        caption.frame = NSRect(x: padding, y: padding, width: width - padding * 2, height: captionHeight)
        caption.alignment = .center
        container.addSubview(caption)

        let panel = self.panel ?? makePanel()
        self.panel = panel
        panel.contentView = container
        panel.setFrame(frame(for: NSSize(width: width, height: height), anchor: anchor, window: window),
                       display: true)
        window.addChildWindow(panel, ordered: .above)
        hostWindow = window
        panel.orderFront(nil)
    }

    /// 默认放在路径行下方、与路径左对齐;下方放不下就放上方,并夹在屏幕可见区内
    private func frame(for size: NSSize, anchor: NSRect, window: NSWindow) -> NSRect {
        let visible = (window.screen ?? NSScreen.main)?.visibleFrame ?? window.frame
        let gap: CGFloat = 4
        var origin = NSPoint(x: anchor.minX, y: anchor.minY - gap - size.height)
        if origin.y < visible.minY { origin.y = anchor.maxY + gap }
        origin.x = min(max(origin.x, visible.minX + 4), visible.maxX - size.width - 4)
        origin.y = min(max(origin.y, visible.minY + 4), visible.maxY - size.height - 4)
        return NSRect(origin: origin, size: size)
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.animationBehavior = .none
        return panel
    }
}

/// 把本机页面渲染成缩略图:隐形窗口里的 WKWebView 加载完再拍一张。
/// 一次只跑一个;同一 URL 15 秒内复用上次的图,鼠标来回晃不会反复加载
@MainActor
final class WebPageSnapshotter: NSObject, WKNavigationDelegate {
    static let shared = WebPageSnapshotter()

    private let viewport = NSSize(width: 1280, height: 800)
    private var cache: [URL: (image: NSImage, title: String?, at: Date)] = [:]
    private var webView: WKWebView?
    private var window: NSWindow?
    private var pending: (url: URL, completion: (NSImage?, String?) -> Void)?
    private var timeout: DispatchWorkItem?

    /// 只保留 scheme://host:port/,丢掉路径、参数、账号密码
    static func origin(of url: URL) -> URL? {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
        components.user = nil
        components.password = nil
        components.path = "/"
        components.query = nil
        components.fragment = nil
        return components.url
    }

    private static let localHosts: Set<String> = ["localhost", "127.0.0.1", "::1", "[::1]"]

    func snapshot(_ url: URL, completion: @escaping (NSImage?, String?) -> Void) {
        if let hit = cache[url], Date().timeIntervalSince(hit.at) < 15 {
            completion(hit.image, hit.title)
            return
        }
        // 换了目标:上一个直接作废
        finish(image: nil, title: nil)
        let webView = self.webView ?? makeWebView()
        pending = (url, completion)
        let timer = DispatchWorkItem { [weak self] in self?.finish(image: nil, title: nil) }
        timeout = timer
        DispatchQueue.main.asyncAfter(deadline: .now() + 6, execute: timer)
        webView.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5))
    }

    private func makeWebView() -> WKWebView {
        let config = WKWebViewConfiguration()
        // 不落 cookie / 缓存,也不影响用户浏览器里的登录态
        config.websiteDataStore = .nonPersistent()
        config.mediaTypesRequiringUserActionForPlayback = .all
        let webView = WKWebView(frame: NSRect(origin: .zero, size: viewport), configuration: config)
        webView.navigationDelegate = self
        // 必须挂在窗口上才会真正绘制:放在屏幕外、全透明、不吃鼠标
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30000, y: -30000), size: viewport),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.contentView = webView
        window.orderFrontRegardless()
        self.webView = webView
        self.window = window
        return webView
    }

    private func finish(image: NSImage?, title: String?) {
        timeout?.cancel()
        timeout = nil
        guard let pending else { return }
        self.pending = nil
        if let image { cache[pending.url] = (image, title, Date()) }
        webView?.stopLoading()
        pending.completion(image, title)
    }

    /// 只许在本机地址之间导航(挡住跳去外网或别的主机的重定向);主框架以外的跳转一律不放
    nonisolated func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                             decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        let host = navigationAction.request.url?.host?.lowercased() ?? ""
        let scheme = navigationAction.request.url?.scheme?.lowercased() ?? ""
        let allowed = Self.localHosts.contains(host) && (scheme == "http" || scheme == "https" || scheme == "about")
        MainActor.assumeIsolated { decisionHandler(allowed ? .allow : .cancel) }
    }

    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        MainActor.assumeIsolated {
            guard pending != nil else { return }
            // 前端框架 didFinish 后还要挂载一拍
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                guard let self, self.pending != nil, let webView = self.webView else { return }
                let config = WKSnapshotConfiguration()
                config.snapshotWidth = NSNumber(value: Double(self.viewport.width / 2))
                webView.takeSnapshot(with: config) { image, _ in
                    MainActor.assumeIsolated { self.finish(image: image, title: webView.title) }
                }
            }
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        MainActor.assumeIsolated { finish(image: nil, title: nil) }
    }

    nonisolated func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        MainActor.assumeIsolated { finish(image: nil, title: nil) }
    }
}
