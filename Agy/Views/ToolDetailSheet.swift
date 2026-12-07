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
                                    .foregroundStyle(entry.running ? Color.accentColor : Color.primary)
                                    .frame(width: 40, height: 40)
                                    .background(
                                        (entry.running ? Color.accentColor : Color.primary).opacity(0.10),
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
                                            .foregroundStyle(Color.accentColor)
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(Color.accentColor.opacity(0.12), in: Capsule())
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
                    .foregroundStyle(copiedKind == copyKey ? Color.green : Color.accentColor)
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

/// 对标 OpenMinis TokenUsageSheet：当前会话统计仪表盘（轮次、工具分解、耗时与 Token 记录）
struct SessionUsageSheet: View {
    @EnvironmentObject var state: AppState
    @Environment(\.dismiss) private var dismiss

    private var stats: (
        userTurns: Int,
        assistantReplies: Int,
        toolCalls: Int,
        totalToolSecs: Double,
        toolBreakdown: [(name: String, count: Int, secs: Double)],
        usageLines: [String],
        totalChars: Int
    ) {
        var users = 0
        var assistants = 0
        var tools = 0
        var secs = 0.0
        var byTool: [String: (count: Int, secs: Double)] = [:]
        var usageLines: [String] = []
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
            case .usage(let text):
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    usageLines.append(text)
                }
            default:
                break
            }
        }
        let sorted = byTool.map { (name: $0.key, count: $0.value.count, secs: $0.value.secs) }
            .sorted { $0.count > $1.count }
        return (users, assistants, tools, secs, sorted, usageLines, chars)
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
                        metricCard(title: "估算字数", value: formatCount(s.totalChars), icon: "textformat.123", color: .teal)
                    }
                    .listRowInsets(EdgeInsets(top: 10, leading: 12, bottom: 10, trailing: 12))
                    .listRowBackground(Color.clear)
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
                }

                if !s.toolBreakdown.isEmpty {
                    Section("工具调用分布") {
                        ForEach(s.toolBreakdown, id: \.name) { row in
                            HStack(spacing: 10) {
                                Image(systemName: ToolDescribe.icon(row.name))
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(Color.accentColor)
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

                if !s.usageLines.isEmpty {
                    Section("Token / 消耗明细") {
                        ForEach(Array(s.usageLines.enumerated()), id: \.offset) { idx, line in
                            HStack(alignment: .top, spacing: 8) {
                                Text("#\(idx + 1)")
                                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                Text(line)
                                    .font(.system(size: 12.5, design: .monospaced))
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
        if n >= 10000 { return String(format: "%.1f万", Double(n) / 10000.0) }
        if n >= 1000 { return String(format: "%.1fk", Double(n) / 1000.0) }
        return "\(n)"
    }
}
