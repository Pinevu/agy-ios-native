import SwiftUI
import UIKit

/// 对标 OpenMinis ChatShareSelectionView + ChatTurnScreenshot：
/// 自由勾选对话回合，使用 iOS 16 原生 ImageRenderer 生成高清品牌长图，一键保存相册或分享。
struct ChatShareCardSheet: View {
    @EnvironmentObject var state: AppState
    @Environment(\.dismiss) private var dismiss

    struct ShareTurn: Identifiable {
        let id = UUID()
        let index: Int
        let userText: String
        let assistantText: String
        let toolCount: Int
    }

    @State private var selectedIds: Set<UUID> = []
    @State private var includeBranding = true
    @State private var shareImageURL: URL? = nil
    @State private var isRendering = false
    @State private var turns: [ShareTurn] = []

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if turns.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "photo.on.rectangle.angled")
                            .font(.system(size: 32))
                            .foregroundStyle(.tertiary)
                        Text("当前会话暂无可分享的完整问答回合")
                            .font(.system(size: 14))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    // 顶部快捷操作栏
                    HStack(spacing: 8) {
                        Button("最近一轮") {
                            if let last = turns.last { selectedIds = [last.id] }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Button("全选 (\(turns.count))") {
                            selectedIds = Set(turns.map(\.id))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Spacer()

                        Toggle("显示品牌底栏", isOn: $includeBranding)
                            .labelsHidden()
                        Text("底栏")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)

                    Divider().opacity(0.4)

                    List {
                        ForEach(turns) { turn in
                            let picked = selectedIds.contains(turn.id)
                            Button {
                                if picked { selectedIds.remove(turn.id) } else { selectedIds.insert(turn.id) }
                            } label: {
                                HStack(alignment: .top, spacing: 11) {
                                    Image(systemName: picked ? "checkmark.circle.fill" : "circle")
                                        .font(.system(size: 20))
                                        .foregroundStyle(picked ? Color.accentColor : Color(.tertiaryLabel))
                                        .padding(.top, 2)

                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(turn.userText.isEmpty ? "（附件提问）" : turn.userText)
                                            .font(.system(size: 14, weight: .semibold))
                                            .foregroundStyle(.primary)
                                            .lineLimit(2)

                                        if !turn.assistantText.isEmpty {
                                            Text(turn.assistantText)
                                                .font(.system(size: 12.5))
                                                .foregroundStyle(.secondary)
                                                .lineLimit(3)
                                        }

                                        if turn.toolCount > 0 {
                                            Text("含 \(turn.toolCount) 次工具调用")
                                                .font(.system(size: 11))
                                                .foregroundStyle(.tertiary)
                                        }
                                    }
                                }
                                .padding(.vertical, 4)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .listStyle(.plain)

                    // 底部操作栏
                    HStack(spacing: 12) {
                        Button {
                            renderAndSaveToPhotos()
                        } label: {
                            Label("保存到相册", systemImage: "square.and.arrow.down")
                                .font(.system(size: 14.5, weight: .semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                        }
                        .buttonStyle(.bordered)
                        .disabled(selectedTurns.isEmpty || isRendering)

                        Button {
                            renderAndShare()
                        } label: {
                            if isRendering {
                                ProgressView().tint(.white)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 12)
                            } else {
                                Label("分享长图 (\(selectedTurns.count))", systemImage: "square.and.arrow.up")
                                    .font(.system(size: 14.5, weight: .semibold))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 12)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(selectedTurns.isEmpty || isRendering)
                    }
                    .padding(14)
                    .background(Color(.secondarySystemBackground))
                }
            }
            .navigationTitle("生成分享长图")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("关闭") { dismiss() }
                }
            }
            .onAppear {
                turns = extractTurns()
                if let last = turns.last {
                    selectedIds = [last.id]
                }
            }
            .sheet(isPresented: Binding(
                get: { shareImageURL != nil },
                set: { if !$0 { shareImageURL = nil } }
            )) {
                if let url = shareImageURL {
                    ActivityShareSheet(items: [url])
                }
            }
        }
    }

    private var selectedTurns: [ShareTurn] {
        turns.filter { selectedIds.contains($0.id) }
    }

    private func extractTurns() -> [ShareTurn] {
        var out: [ShareTurn] = []
        var curUser: String? = nil
        var curAsst: [String] = []
        var curTools = 0

        func flush() {
            guard let u = curUser else { return }
            let a = curAsst.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !u.isEmpty || !a.isEmpty {
                out.append(ShareTurn(index: out.count + 1, userText: u, assistantText: a, toolCount: curTools))
            }
            curUser = nil
            curAsst = []
            curTools = 0
        }

        for it in state.items {
            switch it.kind {
            case .user(let text, _, let paths):
                flush()
                if text.isEmpty && !paths.isEmpty {
                    curUser = "已发送 \(paths.count) 个附件"
                } else {
                    curUser = text
                }
            case .assistant(let text):
                if curUser == nil { curUser = "" }
                curAsst.append(text)
            case .tool:
                curTools += 1
            default:
                break
            }
        }
        flush()
        return out
    }

    @MainActor
    private func renderCardImage() -> UIImage? {
        let cardView = SharePosterView(
            title: state.currentSession.map { state.title(of: $0) } ?? "Antigravity 对话",
            modelName: state.currentModelName,
            turns: selectedTurns,
            includeBranding: includeBranding
        )
        let renderer = ImageRenderer(content: cardView)
        renderer.scale = 2.0
        return renderer.uiImage
    }

    private func renderAndSaveToPhotos() {
        isRendering = true
        defer { isRendering = false }
        guard let img = renderCardImage() else {
            state.showToast("长图渲染失败")
            return
        }
        UIImageWriteToSavedPhotosAlbum(img, nil, nil, nil)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        state.showToast("已保存高清长图到相册")
        dismiss()
    }

    private func renderAndShare() {
        isRendering = true
        defer { isRendering = false }
        guard let img = renderCardImage(), let png = img.pngData() else {
            state.showToast("长图渲染失败")
            return
        }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("Antigravity_Share_\(Int(Date().timeIntervalSince1970)).png")
        do {
            try png.write(to: url, options: .atomic)
            shareImageURL = url
        } catch {
            state.showToast("导出失败：\(error.localizedDescription)")
        }
    }
}

/// 离屏渲染的精美长图海报布局（纯 SwiftUI，无需 UIKit 异步布局）
private struct SharePosterView: View {
    let title: String
    let modelName: String
    let turns: [ChatShareCardSheet.ShareTurn]
    let includeBranding: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            // 顶部卡片标题头
            HStack(spacing: 10) {
                Image("AppLogo")
                    .resizable()
                    .scaledToFill()
                    .frame(width: 34, height: 34)
                    .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(Color(red: 0.10, green: 0.11, blue: 0.14))
                        .lineLimit(2)
                    Text(modelName)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Color(red: 0.45, green: 0.47, blue: 0.52))
                }
                Spacer()
            }

            Divider().opacity(0.35)

            ForEach(turns) { turn in
                VStack(alignment: .leading, spacing: 12) {
                    if !turn.userText.isEmpty {
                        HStack {
                            Spacer(minLength: 36)
                            Text(turn.userText)
                                .font(.system(size: 14.5, weight: .medium))
                                .lineSpacing(3)
                                .foregroundStyle(Color(red: 0.08, green: 0.12, blue: 0.22))
                                .padding(.horizontal, 14)
                                .padding(.vertical, 10)
                                .background(
                                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                                        .fill(Color.blue.opacity(0.11))
                                )
                        }
                    }

                    if !turn.assistantText.isEmpty {
                        let clipped = turn.assistantText.count > 4000
                            ? String(turn.assistantText.prefix(4000)) + "\n\n……（内容较长已节选）"
                            : turn.assistantText
                        Text(clipped)
                            .font(.system(size: 14.5))
                            .lineSpacing(5)
                            .foregroundStyle(Color(red: 0.14, green: 0.15, blue: 0.18))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                if turn.id != turns.last?.id {
                    Divider().opacity(0.25)
                }
            }

            if includeBranding {
                Divider().opacity(0.35)
                HStack {
                    Text("Generated with Antigravity")
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .foregroundStyle(Color(red: 0.46, green: 0.48, blue: 0.54))
                    Spacer()
                    Text(Date().formatted(date: .abbreviated, time: .shortened))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Color(red: 0.54, green: 0.56, blue: 0.62))
                }
            }
        }
        .padding(22)
        .frame(width: 410)
        .background(Color.white)
    }
}
