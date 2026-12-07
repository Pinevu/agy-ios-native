import SwiftUI
import UIKit

/// 对标 OpenMinis ISHTerminalView：VPS 远程交互式命令终端（支持跨命令 cwd 保持、快捷命令、历史回溯与一键发给 AI 分析）
struct TerminalSheet: View {
    @EnvironmentObject var state: AppState
    @Environment(\.dismiss) private var dismiss

    var embedded: Bool = false
    var onSendOutputToChat: ((String) -> Void)? = nil

    private struct TermEntry: Identifiable {
        let id = UUID()
        let cmd: String
        let cwdBefore: String
        let exitCode: Int
        let output: String
        let durationMs: Int
    }

    private let quickCommands: [(label: String, cmd: String)] = [
        ("文件", "ls -la"),
        ("磁盘", "df -h"),
        ("内存", "free -h"),
        ("负载", "uptime"),
        ("Git", "git status -sb"),
        ("服务", "systemctl status agy-web --no-pager | head -n 16"),
        ("进程", "ps aux --sort=-%mem | head -n 12")
    ]

    @State private var cwd: String = ""
    @State private var command: String = ""
    @State private var entries: [TermEntry] = []
    @State private var history: [String] = []
    @State private var historyIndex: Int = -1
    @State private var isRunning = false
    @FocusState private var cmdFocused: Bool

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
                        .foregroundStyle(Color.white.opacity(0.75))
                        .lineLimit(1)
                        .truncationMode(.head)
                    Spacer()
                    if cmdFocused {
                        Button {
                            cmdFocused = false
                        } label: {
                            Image(systemName: "keyboard.chevron.compact.down")
                                .font(.system(size: 13))
                                .foregroundStyle(Color.white.opacity(0.65))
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
                                Text("支持任意 Bash 命令、cd 持续切换目录，输出结果可一键复制或发给 Antigravity 排查。")
                                    .font(.system(size: 12, design: .monospaced))
                                    .foregroundStyle(Color.white.opacity(0.55))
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
                                    .foregroundStyle(Color.white.opacity(0.65))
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
                            .foregroundStyle(.white.opacity(0.75))
                            .frame(width: 24, height: 24)
                            .background(Color.white.opacity(0.1), in: Circle())
                    }
                    .buttonStyle(.plain)

                    Button {
                        stepHistory(up: false)
                    } label: {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.75))
                            .frame(width: 24, height: 24)
                            .background(Color.white.opacity(0.1), in: Circle())
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    runCommand(command)
                } label: {
                    Image(systemName: "play.fill")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.black)
                        .frame(width: 30, height: 30)
                        .background(command.trimmingCharacters(in: .whitespaces).isEmpty || isRunning ? Color.gray : Color.green, in: Circle())
                }
                .buttonStyle(.plain)
                .disabled(command.trimmingCharacters(in: .whitespaces).isEmpty || isRunning)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(Color(red: 0.12, green: 0.13, blue: 0.16))
        }
        .navigationTitle("VPS 远程终端")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.visible, for: .navigationBar)
        .task {
            if cwd.isEmpty {
                if let res = try? await APIClient.shared.fsList(path: nil), let p = res.path, !p.isEmpty {
                    cwd = p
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
                    } label: {
                        Image(systemName: "trash")
                    }
                }
            }
        }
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
                    .foregroundStyle(Color.white.opacity(0.35))
            }

            HStack(spacing: 12) {
                Button {
                    UIPasteboard.general.string = entry.output.isEmpty ? entry.cmd : entry.output
                    state.showToast("已复制输出")
                } label: {
                    Label("复制", systemImage: "doc.on.doc")
                        .font(.system(size: 11))
                        .foregroundStyle(Color.white.opacity(0.6))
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
            historyIndex = history.count - 1
        } else if up && historyIndex > 0 {
            historyIndex -= 1
        } else if !up && historyIndex < history.count - 1 {
            historyIndex += 1
        }
        command = history[historyIndex]
    }

    private func runCommand(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isRunning else { return }
        if trimmed == "clear" {
            entries.removeAll()
            command = ""
            return
        }
        command = ""
        history.append(trimmed)
        historyIndex = -1
        isRunning = true
        let curCwd = cwd

        Task {
            defer { isRunning = false }
            do {
                let res = try await APIClient.shared.terminalExec(cmd: trimmed, cwd: curCwd, timeout: 30)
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
            } catch {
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
