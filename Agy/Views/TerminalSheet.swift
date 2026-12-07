import SwiftUI
import UIKit

/// 跨 Sheet 关闭/重开保持每个实例的工作目录、历史命令与近期输出
@MainActor
private final class TerminalSessionStore {
    static let shared = TerminalSessionStore()

    struct Entry: Identifiable {
        let id = UUID()
        let cmd: String
        let cwdBefore: String
        let exitCode: Int
        let output: String
        let durationMs: Int
    }

    struct Snapshot {
        var cwd: String
        var entries: [Entry]
        var history: [String]
    }

    private var cache: [String: Snapshot] = [:]

    private func historyKey(for base: String) -> String { "agy_term_history_v1::" + base }
    private func cwdKey(for base: String) -> String { "agy_term_cwd_v1::" + base }

    func load(for base: String) -> Snapshot {
        if let hit = cache[base] { return hit }
        let savedHist = UserDefaults.standard.stringArray(forKey: historyKey(for: base)) ?? []
        let savedCwd = UserDefaults.standard.string(forKey: cwdKey(for: base)) ?? ""
        let snap = Snapshot(cwd: savedCwd, entries: [], history: savedHist)
        cache[base] = snap
        return snap
    }

    func save(for base: String, cwd: String, entries: [Entry], history: [String]) {
        let trimmedEntries = Array(entries.suffix(40))
        let trimmedHistory = Array(history.suffix(50))
        cache[base] = Snapshot(cwd: cwd, entries: trimmedEntries, history: trimmedHistory)
        UserDefaults.standard.set(trimmedHistory, forKey: historyKey(for: base))
        if !cwd.isEmpty {
            UserDefaults.standard.set(cwd, forKey: cwdKey(for: base))
        }
    }
}

/// 对标 OpenMinis ISHTerminalView：VPS 远程交互式命令终端（跨重开保持 cwd 与历史、深色输入可读、支持中断取消与一键发给 AI 分析）
struct TerminalSheet: View {
    @EnvironmentObject var state: AppState
    @Environment(\.dismiss) private var dismiss

    var embedded: Bool = false
    var onSendOutputToChat: ((String) -> Void)? = nil

    private typealias TermEntry = TerminalSessionStore.Entry

    private let quickCommands: [(label: String, cmd: String)] = [
        ("文件", "ls -la"),
        ("磁盘", "df -h"),
        ("内存", "free -h"),
        ("负载", "uptime"),
        ("Git", "git rev-parse --is-inside-work-tree >/dev/null 2>&1 && git status -sb || echo '当前目录不是 Git 仓库'"),
        ("服务", "systemctl status agy-web --no-pager | head -n 16"),
        ("进程", "ps aux --sort=-%mem | head -n 12")
    ]

    @State private var cwd: String = ""
    @State private var command: String = ""
    @State private var entries: [TermEntry] = []
    @State private var history: [String] = []
    @State private var historyIndex: Int = -1
    @State private var isRunning = false
    @State private var runningTask: Task<Void, Never>? = nil
    @State private var initialized = false
    @FocusState private var cmdFocused: Bool

    private var instanceKey: String { APIClient.shared.baseURLString }

    var body: some View {
        Group {
            if embedded {
                terminalBody
            } else {
                NavigationStack {
                    terminalBody
                        .toolbar {
                            ToolbarItem(placement: .navigationBarLeading) {
                                Button("关闭") { dismiss() }
                            }
                        }
                }
            }
        }
        .onDisappear {
            runningTask?.cancel()
            runningTask = nil
            persistState()
        }
    }

    private var terminalBody: some View {
        VStack(spacing: 0) {
            // 顶部工作目录 + 快捷命令条
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(isRunning ? Color.orange : Color.green)
                        .frame(width: 7, height: 7)
                    Text("\(state.currentInstance.name):\(cwd.isEmpty ? "~" : cwd)")
                        .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(Color.white.opacity(0.78))
                        .lineLimit(1)
                        .truncationMode(.head)
                    Spacer()
                    if cmdFocused {
                        Button {
                            cmdFocused = false
                        } label: {
                            Image(systemName: "keyboard.chevron.compact.down")
                                .font(.system(size: 13))
                                .foregroundStyle(Color.white.opacity(0.7))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 8)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(quickCommands, id: \.label) { q in
                            Button {
                                runCommand(q.cmd)
                            } label: {
                                Text(q.label)
                                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                                    .foregroundStyle(Color.white.opacity(0.9))
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 5)
                                    .background(Color.white.opacity(0.11), in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .disabled(isRunning)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 8)
                }
            }
            .background(Color(red: 0.11, green: 0.12, blue: 0.14))

            // 终端输出滚动区
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        if entries.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("Antigravity VPS 远程终端（\(state.currentInstance.name)）")
                                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(Color.green)
                                Text("支持任意 Bash 命令、cd 持续切换目录，关闭重开仍保持当前目录与历史命令。")
                                    .font(.system(size: 12, design: .monospaced))
                                    .foregroundStyle(Color.white.opacity(0.58))
                            }
                            .padding(.top, 8)
                        }

                        ForEach(entries) { entry in
                            termBlock(entry)
                                .id(entry.id)
                        }

                        if isRunning {
                            HStack(spacing: 8) {
                                ProgressView()
                                    .tint(.green)
                                    .scaleEffect(0.75)
                                Text("正在执行…")
                                    .font(.system(size: 12, design: .monospaced))
                                    .foregroundStyle(Color.white.opacity(0.7))
                                Spacer()
                                Button {
                                    cancelRunning()
                                } label: {
                                    Text("取消")
                                        .font(.system(size: 11.5, weight: .semibold))
                                        .foregroundStyle(.red)
                                        .padding(.horizontal, 9)
                                        .padding(.vertical, 3)
                                        .background(Color.red.opacity(0.18), in: Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                            .id("term-running")
                        }
                    }
                    .padding(12)
                }
                .background(Color(red: 0.07, green: 0.08, blue: 0.10))
                .onChange(of: entries.count) { _ in
                    if let last = entries.last {
                        withAnimation(.easeOut(duration: 0.18)) {
                            proxy.scrollTo(last.id, anchor: .bottom)
                        }
                    }
                }
                .onChange(of: isRunning) { running in
                    if running {
                        withAnimation(.easeOut(duration: 0.15)) {
                            proxy.scrollTo("term-running", anchor: .bottom)
                        }
                    }
                }
            }

            // 底部命令输入栏
            HStack(spacing: 8) {
                Text("$")
                    .font(.system(size: 15, weight: .bold, design: .monospaced))
                    .foregroundStyle(Color.green)

                TextField("输入命令，如 ls -la", text: $command)
                    .font(.system(size: 14, design: .monospaced))
                    .foregroundStyle(.white)
                    .tint(.green)
                    .autocorrectionDisabled(true)
                    .textInputAutocapitalization(.never)
                    .submitLabel(.send)
                    .focused($cmdFocused)
                    .onSubmit {
                        runCommand(command)
                    }

                if !history.isEmpty {
                    Button {
                        stepHistory(up: true)
                    } label: {
                        Image(systemName: "chevron.up")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.78))
                            .frame(width: 24, height: 24)
                            .background(Color.white.opacity(0.12), in: Circle())
                    }
                    .buttonStyle(.plain)

                    Button {
                        stepHistory(up: false)
                    } label: {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.78))
                            .frame(width: 24, height: 24)
                            .background(Color.white.opacity(0.12), in: Circle())
                    }
                    .buttonStyle(.plain)
                }

                if isRunning {
                    Button {
                        cancelRunning()
                    } label: {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 30, height: 30)
                            .background(Color.red, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("取消当前命令")
                } else {
                    Button {
                        runCommand(command)
                    } label: {
                        Image(systemName: "play.fill")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(.black)
                            .frame(width: 30, height: 30)
                            .background(command.trimmingCharacters(in: .whitespaces).isEmpty ? Color.gray : Color.green, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(command.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(Color(red: 0.12, green: 0.13, blue: 0.16))
        }
        // 强制暗色配色方案，保证系统浅色模式下黑色终端内输入框 placeholder 与控件对比度清晰
        .environment(\.colorScheme, .dark)
        .navigationTitle("VPS 远程终端")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.visible, for: .navigationBar)
        .task {
            guard !initialized else { return }
            initialized = true
            let snap = TerminalSessionStore.shared.load(for: instanceKey)
            cwd = snap.cwd
            entries = snap.entries
            history = snap.history
            if cwd.isEmpty {
                if let res = try? await APIClient.shared.fsList(path: nil), let p = res.path, !p.isEmpty {
                    cwd = p
                    persistState()
                } else {
                    cwd = "/root/workspace"
                }
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                if !entries.isEmpty {
                    Button {
                        entries.removeAll()
                        persistState()
                    } label: {
                        Image(systemName: "trash")
                    }
                }
            }
        }
    }

    private func persistState() {
        TerminalSessionStore.shared.save(for: instanceKey, cwd: cwd, entries: entries, history: history)
    }

    private func termBlock(_ entry: TermEntry) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("$ \(entry.cmd)")
                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Color.cyan)
                    .textSelection(.enabled)
                Spacer(minLength: 4)
                Text(entry.exitCode == 0 ? "0 · \(entry.durationMs)ms" : "exit \(entry.exitCode)")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(entry.exitCode == 0 ? Color.green : Color.red)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background((entry.exitCode == 0 ? Color.green : Color.red).opacity(0.16), in: Capsule())
            }

            if !entry.output.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    Text(entry.output)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(Color.white.opacity(0.88))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                Text("(无输出)")
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.38))
            }

            HStack(spacing: 12) {
                Button {
                    UIPasteboard.general.string = entry.output.isEmpty ? entry.cmd : entry.output
                    state.showToast("已复制输出")
                } label: {
                    Label("复制", systemImage: "doc.on.doc")
                        .font(.system(size: 11))
                        .foregroundStyle(Color.white.opacity(0.62))
                }
                .buttonStyle(.plain)

                if let onSendOutputToChat {
                    Button {
                        let snippet = """
                        我在 VPS（\(entry.cwdBefore)）执行了命令：
                        ```bash
                        \(entry.cmd)
                        ```
                        输出（exit \(entry.exitCode)）：
                        ```
                        \(String(entry.output.prefix(3500)))
                        ```
                        请帮我分析一下。
                        """
                        onSendOutputToChat(snippet)
                        if !embedded { dismiss() }
                    } label: {
                        Label("发给 AI 分析", systemImage: "sparkles")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Color.orange)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.top, 2)
        }
        .padding(10)
        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.white.opacity(0.08), lineWidth: 0.6)
        )
    }

    private func stepHistory(up: Bool) {
        guard !history.isEmpty else { return }
        if historyIndex < 0 {
            guard up else { return }
            historyIndex = history.count - 1
            command = history[historyIndex]
        } else if up {
            if historyIndex > 0 { historyIndex -= 1 }
            command = history[historyIndex]
        } else {
            if historyIndex < history.count - 1 {
                historyIndex += 1
                command = history[historyIndex]
            } else {
                historyIndex = -1
                command = ""
            }
        }
    }

    private func cancelRunning() {
        guard isRunning else { return }
        runningTask?.cancel()
        runningTask = nil
        isRunning = false
        state.showToast("已取消等待命令返回")
    }

    private func runCommand(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isRunning else { return }
        if trimmed == "clear" {
            entries.removeAll()
            command = ""
            persistState()
            return
        }
        command = ""
        if history.last != trimmed {
            history.append(trimmed)
        }
        historyIndex = -1
        isRunning = true
        let curCwd = cwd
        persistState()

        runningTask = Task {
            defer {
                isRunning = false
                runningTask = nil
                persistState()
            }
            do {
                let res = try await APIClient.shared.terminalExec(cmd: trimmed, cwd: curCwd, timeout: 30)
                if Task.isCancelled { return }
                if let nextCwd = res.cwd, !nextCwd.isEmpty {
                    cwd = nextCwd
                }
                entries.append(TermEntry(
                    cmd: trimmed,
                    cwdBefore: curCwd,
                    exitCode: res.exitCode ?? (res.ok == true ? 0 : 1),
                    output: res.output ?? res.error ?? "",
                    durationMs: res.durationMs ?? 0
                ))
            } catch is CancellationError {
                entries.append(TermEntry(
                    cmd: trimmed,
                    cwdBefore: curCwd,
                    exitCode: 130,
                    output: "[已在客户端取消等待]",
                    durationMs: 0
                ))
            } catch {
                if Task.isCancelled { return }
                entries.append(TermEntry(
                    cmd: trimmed,
                    cwdBefore: curCwd,
                    exitCode: 1,
                    output: "请求失败：\(error.localizedDescription)",
                    durationMs: 0
                ))
            }
        }
    }
}
