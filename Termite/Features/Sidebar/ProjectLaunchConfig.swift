import AppKit
import CryptoKit

/// 项目根目录的 `.termite.yml`:点开项目时按它摆好分屏、各自跑起命令。
///
/// ```yaml
/// layout: auto      # auto(左一个、右边其余上下叠)| columns | rows
/// panes:
///   - name: dev
///     command: npm run dev
///   - name: agent
///     command: claude
///   - cwd: packages/web
/// ```
///
/// 只认这一小撮写法,自己解析,不引 YAML 库。文件来自仓库、可能是别人写的:
/// 内容没被信任过(或改过)就先列出要跑的命令让用户确认
struct ProjectLaunchConfig: Equatable {
    enum Layout: String {
        case auto, columns, rows
    }

    struct Pane: Equatable {
        var name: String?
        var command: String?
        var cwd: String?
    }

    var layout: Layout = .auto
    var panes: [Pane] = []

    static let fileName = ".termite.yml"
    static let maxPanes = 6

    // MARK: - 读取

    static func url(for projectPath: String) -> URL {
        URL(fileURLWithPath: projectPath).appendingPathComponent(fileName)
    }

    /// 读取并解析;没有文件或一个 pane 都没有 → nil
    static func load(projectPath: String) -> (config: ProjectLaunchConfig, digest: String)? {
        guard let data = try? Data(contentsOf: url(for: projectPath)), data.count < 64 * 1024,
              let text = String(data: data, encoding: .utf8) else { return nil }
        let config = parse(text)
        guard !config.panes.isEmpty else { return nil }
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return (config, digest)
    }

    static func parse(_ text: String) -> ProjectLaunchConfig {
        var config = ProjectLaunchConfig()
        var inPanes = false
        var current: Pane?

        func flush() {
            if let pane = current, config.panes.count < maxPanes { config.panes.append(pane) }
            current = nil
        }

        for rawLine in text.components(separatedBy: .newlines) {
            let line = stripComment(rawLine)
            guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            let indent = line.prefix { $0 == " " }.count
            var body = line.trimmingCharacters(in: .whitespaces)

            if indent == 0, !body.hasPrefix("-") {
                flush()
                inPanes = false
                guard let (key, value) = keyValue(body) else { continue }
                switch key {
                case "layout": config.layout = Layout(rawValue: value.lowercased()) ?? .auto
                case "panes": inPanes = true
                default: break
                }
                continue
            }
            guard inPanes else { continue }
            if body.hasPrefix("-") {
                flush()
                current = Pane()
                body = String(body.dropFirst()).trimmingCharacters(in: .whitespaces)
                if body.isEmpty { continue }
                // `- npm run dev` 简写:整行就是命令
                if keyValue(body) == nil {
                    current?.command = unquote(body)
                    continue
                }
            }
            guard current != nil, let (key, value) = keyValue(body) else { continue }
            switch key {
            case "name": current?.name = value.isEmpty ? nil : value
            case "command", "run": current?.command = value.isEmpty ? nil : value
            case "cwd", "dir": current?.cwd = value.isEmpty ? nil : value
            default: break
            }
        }
        flush()
        return config
    }

    /// `key: value`;key 只允许字母,避免把 `echo a: b` 这类命令简写误当键值
    private static func keyValue(_ text: String) -> (String, String)? {
        guard let colon = text.firstIndex(of: ":") else { return nil }
        let key = text[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
        guard !key.isEmpty, key.allSatisfy({ $0.isLetter }) else { return nil }
        let value = text[text.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        return (key, unquote(value))
    }

    private static func unquote(_ text: String) -> String {
        for quote in ["\"", "'"] where text.count >= 2 && text.hasPrefix(quote) && text.hasSuffix(quote) {
            return String(text.dropFirst().dropLast())
        }
        return text
    }

    /// 去掉 `#` 注释:行首的,或前面有空白且不在引号里的
    private static func stripComment(_ line: String) -> String {
        var inSingle = false
        var inDouble = false
        var previous: Character = " "
        for (offset, char) in line.enumerated() {
            switch char {
            case "'" where !inDouble: inSingle.toggle()
            case "\"" where !inSingle: inDouble.toggle()
            case "#" where !inSingle && !inDouble && previous.isWhitespace:
                return String(line.prefix(offset))
            default: break
            }
            previous = char
        }
        return line
    }

    // MARK: - 解析 pane 目录

    /// pane 的绝对目录:相对路径按项目根拼接,不许跳出项目(../ 越界则退回项目根)
    func directory(of pane: Pane, projectPath: String) -> String {
        guard let cwd = pane.cwd, !cwd.isEmpty else { return projectPath }
        let joined = ((cwd as NSString).isAbsolutePath ? cwd : (projectPath as NSString).appendingPathComponent(cwd))
        let standardized = (joined as NSString).standardizingPath
        guard standardized == projectPath || standardized.hasPrefix(projectPath + "/") else { return projectPath }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: standardized, isDirectory: &isDir), isDir.boolValue else {
            return projectPath
        }
        return standardized
    }

    // MARK: - 信任

    private static let trustKey = "launchConfig.trusted"

    private static var trusted: [String: String] {
        get { UserDefaults.standard.dictionary(forKey: trustKey) as? [String: String] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: trustKey) }
    }

    /// 是否可以按配置启动:内容与上次信任时一致直接放行,否则弹窗确认。
    /// 返回 false = 用户选了「只打开目录」
    @MainActor
    static func confirm(_ config: ProjectLaunchConfig, digest: String, projectPath: String) -> Bool {
        if trusted[projectPath] == digest { return true }
        let commands = config.panes.compactMap(\.command)
        guard !commands.isEmpty else { return true } // 只摆布局、不跑命令,无需确认
        let alert = NSAlert()
        alert.messageText = String(localized: "按 .termite.yml 启动「\((projectPath as NSString).lastPathComponent)」?")
        alert.informativeText = String(localized: "将在各分屏中运行:") + "\n\n"
            + commands.map { "• " + $0 }.joined(separator: "\n")
            + "\n\n" + String(localized: "文件内容改动后会再次询问。")
        alert.addButton(withTitle: String(localized: "运行"))
        alert.addButton(withTitle: String(localized: "只打开目录"))
        guard alert.runModal() == .alertFirstButtonReturn else { return false }
        trusted[projectPath] = digest
        return true
    }

    // MARK: - 模板

    /// 没有配置文件就写一份带注释的模板,然后用编辑器打开
    @MainActor
    static func editTemplate(projectPath: String) {
        let fileURL = url(for: projectPath)
        if !FileManager.default.fileExists(atPath: fileURL.path) {
            let template = """
            # Termite 项目启动配置:从侧边栏打开这个项目时,按下面摆好分屏并运行命令。
            # Termite launch config: panes to open (and commands to run) when you open this project.
            #
            # layout: auto(左边一个,其余在右边上下排)| columns(并排)| rows(上下叠)
            layout: auto
            panes:
              - name: dev
                command: npm run dev
              - name: agent
                command: claude
              # - name: web
              #   cwd: packages/web
              #   command: git status

            """
            try? template.write(to: fileURL, atomically: true, encoding: .utf8)
        }
        EditorLauncher.open(path: fileURL.path, line: nil, column: nil)
    }
}
