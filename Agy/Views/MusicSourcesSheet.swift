import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// 多渠道与自建音乐服务器管理面板
struct MusicSourcesSheet: View {
    @ObservedObject private var music = MusicPlayerManager.shared
    @Environment(\.dismiss) private var dismiss
    var onOpenAddCustomStream: (() -> Void)? = nil

    @State private var editingServer: SelfHostedMusicServer? = nil
    @State private var showAddServer = false
    @State private var showYTMConnect = false
    @State private var testingServerId: String? = nil
    @State private var testResults: [String: (ok: Bool, text: String)] = [:]

    var body: some View {
        NavigationStack {
            List {
                // MARK: YouTube Music 会员账号（完整全曲、播客、个性首页与个人曲库）
                Section {
                    if music.ytmStatus.connected {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 10) {
                                ZStack {
                                    Circle()
                                        .fill(Color(red: 0.96, green: 0.13, blue: 0.18))
                                        .frame(width: 34, height: 34)
                                    Image(systemName: "play.fill")
                                        .font(.system(size: 13, weight: .bold))
                                        .foregroundStyle(.white)
                                        .offset(x: 1)
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(music.ytmStatus.accountName.isEmpty ? "YouTube Music 会员" : music.ytmStatus.accountName)
                                            .font(.system(size: 15.5, weight: .semibold))
                                            .foregroundStyle(.white)
                                        Text("已连接")
                                            .font(.system(size: 10, weight: .bold))
                                            .foregroundStyle(.green)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(Color.green.opacity(0.18), in: Capsule())
                                    }
                                    Text(music.ytmStatus.channelHandle.isEmpty ? "完整全曲 · 播客 · 个人歌单与同步歌词已就绪" : "\(music.ytmStatus.channelHandle) · 完整全曲与播客已就绪")
                                        .font(.system(size: 12))
                                        .foregroundStyle(.secondary)
                                }
                            }

                            HStack(spacing: 14) {
                                Button("重新同步") {
                                    Task {
                                        await music.loadYTMHome(moodParams: "")
                                        await music.loadYTMLibrary(force: true)
                                    }
                                }
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(.cyan)
                                .buttonStyle(.plain)

                                Button("更新凭据") {
                                    showYTMConnect = true
                                }
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(.white.opacity(0.8))
                                .buttonStyle(.plain)

                                Spacer()

                                Button("断开连接", role: .destructive) {
                                    Task { await music.disconnectYTM() }
                                }
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(.red.opacity(0.88))
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.vertical, 4)
                    } else {
                        Button {
                            showYTMConnect = true
                        } label: {
                            HStack(spacing: 12) {
                                ZStack {
                                    Circle()
                                        .fill(Color(red: 0.96, green: 0.13, blue: 0.18))
                                        .frame(width: 34, height: 34)
                                    Image(systemName: "play.fill")
                                        .font(.system(size: 13, weight: .bold))
                                        .foregroundStyle(.white)
                                        .offset(x: 1)
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("连接我的 YouTube Music 会员")
                                        .font(.system(size: 15, weight: .semibold))
                                        .foregroundStyle(.white)
                                    Text("解锁完整 256k 无广告全曲、播客、个性化首页与你的喜欢/歌单")
                                        .font(.system(size: 12))
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.vertical, 4)
                        }
                    }
                } header: {
                    Text("YouTube Music 会员（完整全曲与播客）")
                }

                // MARK: 自建音乐服务器
                Section {
                    if music.selfHostedServers.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("暂未添加自建音乐服务器")
                                .font(.system(size: 14.5, weight: .semibold))
                                .foregroundStyle(.white)
                            Text("支持 Navidrome / Subsonic、Jellyfin / Emby、VPS 本地目录曲库和 M3U 歌单源，搜索与语音点歌时优先播放自建完整无损曲目。")
                                .font(.system(size: 12.5))
                                .foregroundStyle(.white.opacity(0.62))
                        }
                        .padding(.vertical, 6)
                    } else {
                        ForEach(music.selfHostedServers) { srv in
                            serverRow(srv)
                        }
                    }

                    Button {
                        showAddServer = true
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "plus.circle.fill")
                                .foregroundStyle(.green)
                            Text("添加自建音乐服务器 / 曲库")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(.white)
                        }
                    }

                    if let onOpenAddCustomStream {
                        Button {
                            onOpenAddCustomStream()
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "link.badge.plus")
                                    .foregroundStyle(.cyan)
                                Text("播放单个自定义音频链接")
                                    .font(.system(size: 14.5, weight: .medium))
                                    .foregroundStyle(.white.opacity(0.9))
                            }
                        }
                    }
                } header: {
                    Text("自建音乐服务器（优先匹配完整曲目）")
                }

                // MARK: 在线公开渠道
                Section {
                    Toggle(isOn: Binding(
                        get: { music.onlineChannels.enableAudius },
                        set: { val in
                            var c = music.onlineChannels
                            c.enableAudius = val
                            music.updateOnlineChannels(c)
                        }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Audius 完整曲库")
                            Text("免费独立/电子/Lo-Fi 完整原声与歌单")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Toggle(isOn: Binding(
                        get: { music.onlineChannels.enableITunes },
                        set: { val in
                            var c = music.onlineChannels
                            c.enableITunes = val
                            music.updateOnlineChannels(c)
                        }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Apple 华语与全球曲库")
                            Text("华语流行检索最全（30 秒官方试听流）")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Toggle(isOn: Binding(
                        get: { music.onlineChannels.enableDeezer },
                        set: { val in
                            var c = music.onlineChannels
                            c.enableDeezer = val
                            music.updateOnlineChannels(c)
                        }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Deezer 全球榜单")
                            Text("每日全球热歌与精选歌单（30 秒试听流）")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Toggle(isOn: Binding(
                        get: { music.onlineChannels.enableRadio },
                        set: { val in
                            var c = music.onlineChannels
                            c.enableRadio = val
                            music.updateOnlineChannels(c)
                        }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("24/7 在线音乐电台")
                            Text("全球免费音乐直播流（Radio Browser）")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text("在线音乐渠道")
                }

                // MARK: 实时语音唤醒与共存混音
                Section {
                    Toggle("语音共存（边聊边放背景音）", isOn: $music.allowVoiceCoexistence)

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("语音背景音乐音量")
                            Spacer()
                            Text("\(Int((music.voiceBGMVolume * 100).rounded()))%")
                                .font(.system(size: 13, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        Slider(
                            value: Binding(
                                get: { Double(music.voiceBGMVolume) },
                                set: { music.voiceBGMVolume = Float($0) }
                            ),
                            in: 0.05...0.85,
                            step: 0.01
                        )
                        .tint(.green)
                    }
                } header: {
                    Text("实时语音联动")
                } footer: {
                    Text("在实时语音通话中可以直接开口说“放首歌”“从自建曲库放周杰伦”“切下一首”“音乐声音大一点/小一点”或“放完歌就挂断”。")
                }
            }
            .navigationTitle("音源与自建服务器")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .sheet(isPresented: $showAddServer) {
                MusicServerEditorSheet(existing: nil)
                    .preferredColorScheme(.dark)
            }
            .sheet(item: $editingServer) { srv in
                MusicServerEditorSheet(existing: srv)
                    .preferredColorScheme(.dark)
            }
            .sheet(isPresented: $showYTMConnect) {
                YTMConnectSheet()
                    .preferredColorScheme(.dark)
            }
            .task {
                await music.refreshYTMStatus()
            }
        }
    }

    private func serverRow(_ srv: SelfHostedMusicServer) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: srv.kind.iconName)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(srv.isEnabled ? .green : .secondary)
                    .frame(width: 28, height: 28)
                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 7, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(srv.name)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Text(srv.kind.shortTag)
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.green)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Color.green.opacity(0.16), in: Capsule())
                    }
                    Text(srv.normalizedBaseURL)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                Toggle("", isOn: Binding(
                    get: { srv.isEnabled },
                    set: { music.toggleSelfHostedServer(id: srv.id, enabled: $0) }
                ))
                .labelsHidden()
            }

            HStack(spacing: 12) {
                Button {
                    testingServerId = srv.id
                    Task {
                        let res = await music.testSelfHostedServer(srv)
                        testingServerId = nil
                        testResults[srv.id] = (res.ok, "\(res.message)（\(res.latencyMs)ms）")
                    }
                } label: {
                    HStack(spacing: 4) {
                        if testingServerId == srv.id {
                            ProgressView().scaleEffect(0.65)
                        } else {
                            Image(systemName: "bolt.horizontal.circle")
                        }
                        Text("测速连通")
                    }
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.cyan)
                }
                .buttonStyle(.plain)

                Button {
                    editingServer = srv
                } label: {
                    Label("编辑", systemImage: "pencil")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.78))
                }
                .buttonStyle(.plain)

                Spacer()

                Button(role: .destructive) {
                    music.deleteSelfHostedServer(id: srv.id)
                } label: {
                    Label("删除", systemImage: "trash")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.red.opacity(0.86))
                }
                .buttonStyle(.plain)
            }

            if let r = testResults[srv.id] {
                Text(r.text)
                    .font(.system(size: 11.5))
                    .foregroundStyle(r.ok ? .green : .orange)
            }
        }
        .padding(.vertical, 4)
    }
}

// MARK: - 添加 / 编辑自建音乐服务器弹窗

struct MusicServerEditorSheet: View {
    let existing: SelfHostedMusicServer?

    @ObservedObject private var music = MusicPlayerManager.shared
    @Environment(\.dismiss) private var dismiss

    @State private var kind: SelfHostedServerKind = .subsonic
    @State private var name: String = ""
    @State private var baseURL: String = ""
    @State private var username: String = ""
    @State private var secret: String = ""
    @State private var userId: String = ""
    @State private var useLegacySubsonicAuth: Bool = false
    @State private var isEnabled: Bool = true

    @State private var isTesting = false
    @State private var testResult: (ok: Bool, text: String)? = nil

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("服务器协议", selection: $kind) {
                        ForEach(SelfHostedServerKind.allCases) { k in
                            Text(k.displayName).tag(k)
                        }
                    }
                    Text(kind.hintText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } header: {
                    Text("渠道类型")
                }

                Section("连接配置") {
                    TextField("显示名称（如：家里 Navidrome）", text: $name)
                    TextField(kind.urlPlaceholder, text: $baseURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(kind == .vpsFolder ? .asciiCapable : .URL)

                    if kind == .subsonic || kind == .jellyfin {
                        TextField(kind == .jellyfin ? "用户名（填 API Key 时可留空）" : "用户名", text: $username)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        SecureField(kind == .jellyfin ? "密码 或 Jellyfin API Key" : "密码（加密存于 iOS Keychain）", text: $secret)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }

                    if kind == .jellyfin {
                        TextField("UserId（可选，留空自动获取）", text: $userId)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }

                    if kind == .m3uFeed {
                        SecureField("Bearer Token（公开歌单留空即可）", text: $secret)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }

                    if kind == .subsonic {
                        Toggle("兼容旧版 Subsonic 认证（hex 密码）", isOn: $useLegacySubsonicAuth)
                    }

                    Toggle("启用此音源", isOn: $isEnabled)
                }

                Section {
                    Button {
                        runTest()
                    } label: {
                        HStack {
                            if isTesting {
                                ProgressView().padding(.trailing, 4)
                            }
                            Text(isTesting ? "正在测试连通性…" : "测试连接")
                                .fontWeight(.semibold)
                        }
                    }
                    .disabled(isTesting || baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    if let r = testResult {
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: r.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .foregroundStyle(r.ok ? .green : .orange)
                            Text(r.text)
                                .font(.footnote)
                                .foregroundStyle(r.ok ? .green : .orange)
                        }
                    }
                }
            }
            .navigationTitle(existing == nil ? "添加自建服务器" : "编辑服务器")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                        .disabled(baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onAppear {
                if let srv = existing {
                    kind = srv.kind
                    name = srv.name
                    baseURL = srv.baseURL
                    username = srv.username
                    userId = srv.userId
                    useLegacySubsonicAuth = srv.useLegacySubsonicAuth
                    isEnabled = srv.isEnabled
                    secret = srv.loadSecret()
                } else if baseURL.isEmpty && kind == .vpsFolder {
                    baseURL = "/root/music"
                }
            }
            .onChange(of: kind) { newKind in
                guard existing == nil else { return }
                if newKind == .vpsFolder && baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    baseURL = "/root/music"
                }
            }
        }
    }

    private func buildDraft() -> SelfHostedMusicServer {
        let trimmedURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let defaultName: String = {
            switch kind {
            case .subsonic: return "Navidrome 曲库"
            case .jellyfin: return "Jellyfin 曲库"
            case .vpsFolder: return "VPS 本地曲库"
            case .m3uFeed: return "M3U 歌单源"
            }
        }()
        let finalName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return SelfHostedMusicServer(
            id: existing?.id ?? UUID().uuidString,
            name: finalName.isEmpty ? defaultName : finalName,
            kind: kind,
            baseURL: trimmedURL,
            username: username.trimmingCharacters(in: .whitespacesAndNewlines),
            userId: userId.trimmingCharacters(in: .whitespacesAndNewlines),
            isEnabled: isEnabled,
            useLegacySubsonicAuth: useLegacySubsonicAuth
        )
    }

    private func runTest() {
        let draft = buildDraft()
        isTesting = true
        testResult = nil
        Task {
            let res = await music.testSelfHostedServer(draft, overrideSecret: secret)
            isTesting = false
            testResult = (res.ok, "\(res.message)（\(res.latencyMs)ms）")
        }
    }

    private func save() {
        let draft = buildDraft()
        music.upsertSelfHostedServer(draft, secret: secret)
        dismiss()
    }
}

// MARK: - YouTube Music 会员凭据连接弹窗（支持导入 cookies.txt 或粘贴浏览器 Cookie / 请求头）

struct YTMConnectSheet: View {
    @ObservedObject private var music = MusicPlayerManager.shared
    @Environment(\.dismiss) private var dismiss

    @State private var rawCookies: String = ""
    @State private var isConnecting: Bool = false
    @State private var showFileImporter: Bool = false
    @State private var statusBanner: (ok: Bool, text: String)? = nil

    var body: some View {
        NavigationStack {
            Form {
                Section("如何导出你的 YouTube Music 会员 Cookie") {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("1. 在电脑或手机浏览器登录 music.youtube.com（确认右上角是你的会员账号）。")
                        Text("2. 方式 A：用浏览器扩展（如 Get cookies.txt LOCALLY）导出 youtube.com 的 cookies.txt，点下方「导入 cookies.txt 文件」。")
                        Text("3. 方式 B：在浏览器开发者工具（F12 → Network）点任意 music.youtube.com 请求，复制 Request Headers 或 Cookie 字符串粘贴到下方。")
                        Text("凭据仅以 0600 权限加密保存在你自己的 VPS 上，绝不上传任何第三方。")
                            .foregroundStyle(.green)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                Section("导入方式") {
                    Button {
                        showFileImporter = true
                    } label: {
                        Label("从「文件」导入 cookies.txt", systemImage: "doc.badge.plus")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.cyan)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("或直接粘贴 Cookie / Request Headers")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextEditor(text: $rawCookies)
                            .font(.system(size: 12, design: .monospaced))
                            .frame(minHeight: 130)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                    }
                }

                Section {
                    Button {
                        connect()
                    } label: {
                        HStack {
                            if isConnecting { ProgressView().padding(.trailing, 4) }
                            Text(isConnecting ? "正在验证 YouTube Music 会员…" : "验证并同步我的 YouTube Music 曲库")
                                .fontWeight(.semibold)
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .disabled(isConnecting || rawCookies.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    if let b = statusBanner {
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: b.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .foregroundStyle(b.ok ? .green : .orange)
                            Text(b.text)
                                .font(.footnote)
                                .foregroundStyle(b.ok ? .green : .orange)
                        }
                    }
                }
            }
            .navigationTitle("连接 YouTube Music 会员")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: [.plainText, .data],
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls):
                    guard let url = urls.first else { return }
                    let accessed = url.startAccessingSecurityScopedResource()
                    defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                    if let content = try? String(contentsOf: url, encoding: .utf8), !content.isEmpty {
                        rawCookies = content
                        statusBanner = (true, "已读取 \(url.lastPathComponent)，点击下方按钮验证连接")
                    } else {
                        statusBanner = (false, "读取文件失败，请确认是 UTF-8 文本格式")
                    }
                case .failure(let err):
                    statusBanner = (false, "选择文件失败：\(err.localizedDescription)")
                }
            }
        }
    }

    private func connect() {
        let trimmed = rawCookies.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        isConnecting = true
        statusBanner = nil
        Task {
            let res = await music.connectYTM(rawCookies: trimmed)
            isConnecting = false
            statusBanner = (res.ok, res.message)
            if res.ok {
                try? await Task.sleep(nanoseconds: 700_000_000)
                dismiss()
            }
        }
    }
}
