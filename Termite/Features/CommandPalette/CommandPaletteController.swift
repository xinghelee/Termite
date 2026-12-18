import Foundation
import Observation

/// ⌘P 全局命令面板 / ⇧⌘K 快捷功能面板的显隐状态
/// (目录跳转、历史搜索也复用它管显隐)
@MainActor
@Observable
final class CommandPaletteController {
    static let shared = CommandPaletteController()

    enum Mode {
        /// ⌘P:全部命令,按清单顺序
        case commands
        /// ⇧⌘K:快捷功能,按分组呈现,输入的文字可直接带去搜索
        case quick
    }

    var isPresented = false
    private(set) var mode: Mode = .commands
    /// 打开时预填的查询(由快捷面板转交),视图出现时取走一次
    @ObservationIgnored private var seedQuery: String?

    func toggle() { toggle(mode: .commands) }

    /// 同模式再按一次关闭;另一模式开着时直接切过去
    func toggle(mode: Mode) {
        if isPresented && self.mode == mode {
            isPresented = false
        } else {
            self.mode = mode
            isPresented = true
        }
    }

    func present(seed: String?) {
        seedQuery = seed
        isPresented = true
    }

    func takeSeed() -> String {
        defer { seedQuery = nil }
        return seedQuery ?? ""
    }

    func dismiss() { isPresented = false }
}

/// 一条可执行命令(动作/主题切换等)
@MainActor
struct PaletteCommand: Identifiable {
    let id: String
    let title: String
    var subtitle: String?
    let icon: String
    /// 是否当前可用(如「分屏」需有活跃会话)
    var isEnabled: Bool = true
    /// 执行后面板不关(如 AI 生成命令:结果还要在面板里确认)
    var keepsOpen: Bool = false
    let run: () -> Void
}
