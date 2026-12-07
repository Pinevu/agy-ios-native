import SwiftUI
import UIKit

/// 工具调用详情检查上下文（支持单条查看或在整组步骤间左右翻页）
struct ToolInspectPayload: Identifiable {
    struct Entry: Identifiable {
        let id = UUID()
        let name: String
        let input: String
        let output: String?
        let seconds: Double?
        let running: Bool
    }

    let id = UUID()
    let entries: [Entry]
    let initialIndex: Int
}

/// 对标 OpenMinis ToolLiveSheet：全屏/半屏查看完整工具参数、命令行与完整执行输出
struct ToolDetailSheet: View {
    let payload: ToolInspectPayload
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var appearance = AppearanceSettings.shared

    @State private var index: Int
    @State private var copiedKind: String? = nil

    init(payload: ToolInspectPayload) {
        self.payload = payload
        let clamped = max(0, min(payload.initialIndex, max(0, payload.entries.count - 1)))
        _index = State(initialValue: clamped)
    }

    private var current: ToolInspectPayload.Entry? {
        guard payload.entries.indices.contains(index) else { return nil }
        return payload.entries[index]
    }

    var body: some View {
        NavigationStack {
            Group {
                if let entry = current {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            // 顶部摘要卡片
                            HStack(spacing: 12) {
                                Image(systemName: ToolDescribe.icon(entry.name))
                                    .font(.system(size: 18, weight: .semibold))
                                    .foregroundStyle(entry.running ? appearance.accent : Color.primary)
                                    .frame(width: 40, height: 40)
                                    .background(
                                        (entry.running ? appearance.accent : Color.primary).opacity(0.10),
                                        in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                                    )

                                VStack(alignment: .leading, spacing: 3) {
                                    Text(ToolDescribe.title(entry.name))
                                        .font(.system(size: 16, weight: .semibold))
                                    Text(entry.name)
                                        .font(.system(size: 12, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }

                                Spacer()

                                if entry.running {
                                    HStack(spacing: 5) {
                                        ProgressView().scaleEffect(0.7)
                                        Text("执行中")
                                            .font(.system(size: 12, weight: .medium))
                                            .foregroundStyle(appearance.accent)
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(appearance.accent.opacity(0.12), in: Capsule())
                                } else if let sec = entry.seconds, sec > 0 {
                                    Text(String(format: "%.2fs", sec))
                                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 5)
                                        .background(Color(.tertiarySystemFill), in: Capsule())
                                }
                            }
                            .padding(14)
                            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))

                            // 同组多步骤导航条
                            if payload.entries.count > 1 {
                                HStack {
                                    Button {
                                        if index > 0 { index -= 1 }
                                    } label: {
                                        Label("上一步", systemImage: "chevron.left")
                                            .font(.system(size: 13, weight: .medium))
                                    }
                                    .disabled(index <= 0)

                                    Spacer()

                                    Text("步骤 \(index + 1) / \(payload.entries.count)")
                                        .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(.secondary)

                                    Spacer()

                                    Button {
                                        if index < payload.entries.count - 1 { index += 1 }
                                    } label: {
                                        HStack(spacing: 4) {
                                            Text("下一步")
                                            Image(systemName: "chevron.right")
                                        }
                                        .font(.system(size: 13, weight: .medium))
                                    }
                                    .disabled(index >= payload.entries.count - 1)
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .background(Color(.secondarySystemBackground).opacity(0.75), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                            }

                            // 输入参数区
                            codeSection(
                                title: "输入参数",
                                icon: "arrow.right.circle",
                                content: prettyJSONOrRaw(entry.input),
                                copyKey: "input"
                            )

                            // 输出结果区
                            if let out = entry.output, !out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                codeSection(
                                    title: "执行输出",
                                    icon: "terminal",
                                    content: out,
                                    copyKey: "output"
                                )
                            } else if !entry.running {
                                HStack(spacing: 6) {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(.green)
                                    Text("工具执行完成，无额外输出文本")
                                        .font(.system(size: 13))
                                        .foregroundStyle(.secondary)
                                }
                                .padding(12)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            }
                        }
                        .padding(16)
                    }
                }
            }
            .navigationTitle("工具调用详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    private func codeSection(title: String, icon: String, content: String, copyKey: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Label(title, systemImage: icon)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    UIPasteboard.general.string = content
                    copiedKind = copyKey
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                        if copiedKind == copyKey { copiedKind = nil }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: copiedKind == copyKey ? "checkmark" : "doc.on.doc")
                        Text(copiedKind == copyKey ? "已复制" : "复制")
                    }
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(copiedKind == copyKey ? Color.green : appearance.accent)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(Color.primary.opacity(0.04))

            Divider().opacity(0.35)

            ScrollView(.horizontal, showsIndicators: true) {
                Text(content)
                    .font(.system(size: 12, design: .monospaced))
                    .lineSpacing(3)
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Color(.separator).opacity(0.25), lineWidth: 0.5)
        )
    }

    private func prettyJSONOrRaw(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = trimmed.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data),
              let pretty = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
              let str = String(data: pretty, encoding: .utf8) else {
            return trimmed.isEmpty ? "(空)" : trimmed
        }
        return str
    }
}

/// 对标 OpenMinis TokenUsageSheet：当前会话统计仪表盘（轮次、工具分解、耗时与真实累计/逐轮 Token 消耗）
struct SessionUsageSheet: View {
    @EnvironmentObject var state: AppState
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var appearance = AppearanceSettings.shared

    private struct SessionStats {
        let userTurns: Int
        let assistantReplies: Int
        let toolCalls: Int
        let totalToolSecs: Double
        let toolBreakdown: [(name: String, count: Int, secs: Double)]
        let usages: [Usage]
        let inputTokens: Int
        let outputTokens: Int
        let thinkingTokens: Int
        let cacheReadTokens: Int
        let totalTokens: Int
        let totalChars: Int
    }

    private var stats: SessionStats {
        var users = 0
        var assistants = 0
        var tools = 0
        var secs = 0.0
        var byTool: [String: (count: Int, secs: Double)] = [:]
        var usages: [Usage] = []
        var inTok = 0
        var outTok = 0
        var thinkTok = 0
        var cacheTok = 0
        var totTok = 0
        var chars = 0

        for it in state.items {
            switch it.kind {
            case .user(let t, _, _):
                users += 1
                chars += t.count
            case .assistant(let t):
                assistants += 1
                chars += t.count
            case .tool(let name, _, _, let s, _):
                tools += 1
                let d = s ?? 0
                secs += d
                let cur = byTool[name] ?? (0, 0)
                byTool[name] = (cur.count + 1, cur.secs + d)
            case .usage(let u):
                usages.append(u)
                inTok += u.inputTokens ?? 0
                outTok += u.outputTokens ?? 0
                thinkTok += u.thinkingTokens ?? 0
                cacheTok += u.cacheReadTokens ?? 0
                totTok += u.effectiveTotal
            default:
                break
            }
        }
        let sorted = byTool.map { (name: $0.key, count: $0.value.count, secs: $0.value.secs) }
            .sorted { $0.count > $1.count }
        return SessionStats(
            userTurns: users,
            assistantReplies: assistants,
            toolCalls: tools,
            totalToolSecs: secs,
            toolBreakdown: sorted,
            usages: usages,
            inputTokens: inTok,
            outputTokens: outTok,
            thinkingTokens: thinkTok,
            cacheReadTokens: cacheTok,
            totalTokens: totTok,
            totalChars: chars
        )
    }

    var body: some View {
        let s = stats
        NavigationStack {
            List {
                Section("本会话概览") {
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                        metricCard(title: "对话轮次", value: "\(s.userTurns)", icon: "bubble.left.and.bubble.right.fill", color: .blue)
                        metricCard(title: "工具调用", value: "\(s.toolCalls)", icon: "wrench.and.screwdriver.fill", color: .indigo)
                        metricCard(title: "工具总耗时", value: String(format: "%.1fs", s.totalToolSecs), icon: "timer", color: .orange)
                        metricCard(
                            title: s.usages.isEmpty ? "估算字数" : "累计 Token",
                            value: formatCount(s.usages.isEmpty ? s.totalChars : s.totalTokens),
                            icon: s.usages.isEmpty ? "textformat.123" : "bolt.fill",
                            color: .teal
                        )
                    }
                    .listRowInsets(EdgeInsets(top: 10, leading: 12, bottom: 10, trailing: 12))
                    .listRowBackground(Color.clear)
                }

                if !s.usages.isEmpty {
                    Section("累计 Token 构成") {
                        tokenRow(title: "输入 Tokens", icon: "arrow.up.circle.fill", color: .blue, value: s.inputTokens)
                        tokenRow(title: "输出 Tokens", icon: "arrow.down.circle.fill", color: .green, value: s.outputTokens)
                        if s.thinkingTokens > 0 {
                            tokenRow(title: "思考 Tokens", icon: "brain.head.profile", color: .purple, value: s.thinkingTokens)
                        }
                        if s.cacheReadTokens > 0 {
                            tokenRow(title: "缓存命中 Tokens", icon: "memorychip", color: .teal, value: s.cacheReadTokens)
                        }
                        tokenRow(title: "账单总计", icon: "sum", color: appearance.accent, value: s.totalTokens, bold: true)
                    }
                }

                Section("当前上下文") {
                    LabeledContent("当前模型", value: state.currentModelName)
                    LabeledContent("执行模式", value: state.agentMode == "plan" ? "Plan（只读规划）" : "Auto（自动执行）")
                    if let eff = state.effortDisplayBadge {
                        LabeledContent("推理强度", value: eff)
                    }
                    if let acc = state.activeAccount {
                        LabeledContent("当前账号", value: acc.displayLabel)
                    }
                    LabeledContent("估算字符数", value: formatCount(s.totalChars))
                }

                if !s.toolBreakdown.isEmpty {
                    Section("工具调用分布") {
                        ForEach(s.toolBreakdown, id: \.name) { row in
                            HStack(spacing: 10) {
                                Image(systemName: ToolDescribe.icon(row.name))
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(appearance.accent)
                                    .frame(width: 24)
                                Text(ToolDescribe.title(row.name))
                                    .font(.system(size: 14))
                                Spacer()
                                if row.secs > 0 {
                                    Text(String(format: "%.1fs", row.secs))
                                        .font(.system(size: 11.5, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }
                                Text("\(row.count) 次")
                                    .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(.primary)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 2)
                                    .background(Color(.tertiarySystemFill), in: Capsule())
                            }
                        }
                    }
                }

                if !s.usages.isEmpty {
                    Section("逐次响应 Token 明细（共 \(s.usages.count) 次）") {
                        ForEach(Array(s.usages.enumerated()), id: \.offset) { idx, u in
                            HStack(alignment: .top, spacing: 8) {
                                Text("#\(idx + 1)")
                                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                Text(u.summary)
                                    .font(.system(size: 12, design: .monospaced))
                                    .foregroundStyle(.primary)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("本会话统计")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    private func tokenRow(title: String, icon: String, color: Color, value: Int, bold: Bool = false) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(color)
                .frame(width: 22)
            Text(title)
                .font(.system(size: 14, weight: bold ? .semibold : .regular))
            Spacer()
            Text(formatExact(value))
                .font(.system(size: 13.5, weight: bold ? .bold : .medium, design: .monospaced))
                .foregroundStyle(bold ? .primary : .secondary)
        }
    }

    private func metricCard(title: String, value: String, icon: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(color)
                Spacer()
            }
            Text(value)
                .font(.system(size: 22, weight: .bold, design: .rounded))
                .foregroundStyle(.primary)
            Text(title)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
    }

    private func formatCount(_ n: Int) -> String {
        if n >= 1_000_000 { return String(format: "%.2fM", Double(n) / 1_000_000.0) }
        if n >= 10000 { return String(format: "%.1f万", Double(n) / 10000.0) }
        if n >= 1000 { return String(format: "%.1fk", Double(n) / 1000.0) }
        return "\(n)"
    }

    private func formatExact(_ n: Int) -> String {
        let fmt = NumberFormatter()
        fmt.numberStyle = .decimal
        return fmt.string(from: NSNumber(value: n)) ?? "\(n)"
    }
}
