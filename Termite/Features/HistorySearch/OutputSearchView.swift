import SwiftUI

/// ⌥⌘F 跨会话搜终端输出:「上次那个 ECONNREFUSED 是在哪个标签出的」。
/// 会话还活着就跳过去并滚到那一行;会话已关或那段已被 scrollback 修剪,就在弹层里看存下的输出
struct OutputSearchView: View {
    @Environment(SessionManager.self) private var sessionManager

    @State private var query = ""
    @State private var selectionIndex = 0
    @State private var hits: [CommandHistoryStore.OutputHit] = []
    @State private var searchTask: Task<Void, Never>?

    private var controller: CommandPaletteController { sessionManager.outputSearch }

    private var savingEnabled: Bool {
        UserDefaults.standard.object(forKey: SettingsKeys.saveCommandOutput) as? Bool ?? true
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "text.magnifyingglass")
                    .foregroundStyle(.secondary)
                PaletteTextField(
                    text: $query,
                    placeholder: String(localized: "搜索所有终端的命令输出…"),
                    onMoveUp: { selectionIndex = max(selectionIndex - 1, 0) },
                    onMoveDown: { selectionIndex = min(selectionIndex + 1, max(hits.count - 1, 0)) },
                    onSubmit: { activate() },
                    onCancel: { controller.dismiss() }
                )
                .frame(height: 22)
            }
            .padding(14)

            if !hits.isEmpty {
                Divider()
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(Array(hits.enumerated()), id: \.element.id) { index, hit in
                                rowView(hit, isSelected: index == selectionIndex)
                                    .id(index)
                                    .onHover { if $0 { selectionIndex = index } }
                                    .onTapGesture { selectionIndex = index; activate() }
                            }
                        }
                        .padding(6)
                    }
                    .frame(maxHeight: 400)
                    .onChange(of: selectionIndex) { _, i in
                        withAnimation(.easeOut(duration: 0.12)) { proxy.scrollTo(i, anchor: .center) }
                    }
                }
            } else if !query.trimmingCharacters(in: .whitespaces).isEmpty {
                Divider()
                Text(savingEnabled ? "没有找到" : "「保存命令输出」已在设置中关闭")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .padding(.vertical, 14)
            }
            Divider()
            Text("回车跳到那个标签并定位到该行 · 只收录启用 shell 集成后跑完的命令")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .padding(.vertical, 6)
        }
        .frame(width: 680)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(.regularMaterial)
                .shadow(color: .black.opacity(0.35), radius: 24, y: 8)
        )
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.primary.opacity(0.1), lineWidth: 1))
        .onAppear {
            query = controller.takeSeed()
            selectionIndex = 0
            search(query)
        }
        .onChange(of: query) { _, newValue in
            selectionIndex = 0
            search(newValue)
        }
    }

    /// 输出库可能有几十 MB:后台查,输入停 150ms 再查
    private func search(_ text: String) {
        searchTask?.cancel()
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else {
            hits = []
            return
        }
        searchTask = Task {
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            let found = await Task.detached { CommandHistoryStore.shared.searchOutput(trimmed) }.value
            guard !Task.isCancelled else { return }
            hits = found
        }
    }

    @ViewBuilder
    private func rowView(_ hit: CommandHistoryStore.OutputHit, isSelected: Bool) -> some View {
        let entry = hit.entry
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: (entry.exitCode ?? 0) == 0 ? "checkmark" : "xmark")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle((entry.exitCode ?? 0) == 0 ? Color.green : Color.red)
                .frame(width: 14)
                .padding(.top, 3)
            VStack(alignment: .leading, spacing: 2) {
                highlighted(hit.line)
                    .font(.system(size: 12, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.tail)
                HStack(spacing: 6) {
                    Text("$ " + entry.command)
                        .font(.system(size: 10, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text((entry.cwd as NSString).abbreviatingWithTildeInPath)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(entry.timestamp.formatted(.relative(presentation: .named)))
                    if !isAlive(hit) {
                        Text("会话已关闭")
                    }
                }
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
            }
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background {
            if isSelected { RaisedCapsule() }
        }
        .contentShape(Rectangle())
    }

    /// 命中片段加粗着色,一眼看到关键词在哪
    private func highlighted(_ line: String) -> Text {
        let needle = query.trimmingCharacters(in: .whitespaces)
        guard !needle.isEmpty, let range = line.range(of: needle, options: .caseInsensitive) else {
            return Text(line)
        }
        var attributed = AttributedString(line)
        if let lower = AttributedString.Index(range.lowerBound, within: attributed),
           let upper = AttributedString.Index(range.upperBound, within: attributed) {
            attributed[lower..<upper].foregroundColor = ThemeStore.shared.current.accentColor
            attributed[lower..<upper].font = .system(size: 12, weight: .bold, design: .monospaced)
        }
        return Text(attributed)
    }

    private func isAlive(_ hit: CommandHistoryStore.OutputHit) -> Bool {
        guard let id = hit.sessionID else { return false }
        return SessionManagerRegistry.shared.managers.contains { $0.session(id) != nil }
    }

    private func activate() {
        guard hits.indices.contains(selectionIndex) else { return }
        let hit = hits[selectionIndex]
        controller.dismiss()
        if let id = hit.sessionID,
           let manager = SessionManagerRegistry.shared.managers.first(where: { $0.session(id) != nil }),
           let session = manager.session(id) {
            SessionManagerRegistry.shared.focusSession(id)
            if let row = hit.outputRow {
                // 等标签切换、布局落定后再滚,否则视口高度还是旧的
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    if !session.scrollTo(row: row + hit.lineIndex) {
                        manager.outputSnapshot = OutputSnapshot(hit: hit, query: query)
                    }
                }
            }
            return
        }
        sessionManager.outputSnapshot = OutputSnapshot(hit: hit, query: query)
    }
}

/// 会话已关(或那段输出已被修剪)时展示的存档输出
struct OutputSnapshot: Identifiable {
    let hit: CommandHistoryStore.OutputHit
    let query: String
    var id: Int64 { hit.id }
}

struct OutputSnapshotView: View {
    let snapshot: OutputSnapshot
    let onClose: () -> Void

    @State private var output: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("$ " + snapshot.hit.entry.command)
                        .font(.system(size: 13, weight: .semibold, design: .monospaced))
                        .lineLimit(2)
                    Text("\((snapshot.hit.entry.cwd as NSString).abbreviatingWithTildeInPath) · \(snapshot.hit.entry.timestamp.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("复制") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(output ?? "", forType: .string)
                }
                Button("关闭", action: onClose)
                    .keyboardShortcut(.cancelAction)
            }
            ScrollViewReader { proxy in
                ScrollView([.vertical, .horizontal]) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                            Text(line.isEmpty ? " " : line)
                                .font(.system(size: 11.5, design: .monospaced))
                                .textSelection(.enabled)
                                .padding(.horizontal, 4)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(index == snapshot.hit.lineIndex ? Color.accentColor.opacity(0.25) : .clear)
                                .id(index)
                        }
                    }
                    .padding(8)
                }
                .background(Color.black.opacity(0.2))
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .onChange(of: output) { _, _ in
                    DispatchQueue.main.async { proxy.scrollTo(snapshot.hit.lineIndex, anchor: .center) }
                }
            }
            Text("该会话已关闭或这段输出已滚出回滚缓冲,以下是保存时的内容")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .padding(16)
        .frame(width: 760, height: 520)
        .task {
            let id = snapshot.hit.id
            output = await Task.detached { CommandHistoryStore.shared.output(of: id) }.value ?? ""
        }
    }

    private var lines: [String] {
        (output ?? "").components(separatedBy: "\n")
    }
}
