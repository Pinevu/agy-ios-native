import SwiftUI
import UIKit

private enum SettingsRoute: Hashable {
    case accounts
    case usage
    case fallbackModels
    case files
    case terminal
    case skills
    case mcp
    case env
    case memory
    case jobs
    case voice
    case voiceprint
}

/// 隔离观察语音服务状态，避免最小化实时语音通话时 30Hz audioLevel 带动整张设置表重绘
private struct SettingsVoiceRow: View {
    @ObservedObject private var speech = SpeechManager.shared
    @ObservedObject private var liveVoice = RealtimeVoiceManager.shared

    private var summaryBadge: String {
        var tags: [String] = []
        if liveVoice.isConfigured { tags.append("Live") }
        if let legacy = speech.activeVoiceSummaryBadge { tags.append(legacy) }
        return tags.isEmpty ? "系统" : tags.joined(separator: " · ")
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "waveform")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(.pink)
                .frame(width: 29, height: 29)
                .background(AgyTheme.surfacePill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(AgyTheme.hairline, lineWidth: 0.6))

            Text("语音服务")
                .font(.system(size: 15))
                .foregroundStyle(AgyTheme.textPrimary)
                .lineLimit(1)

            Spacer(minLength: 4)

            Text(summaryBadge)
                .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                .foregroundStyle(AgyTheme.textSecondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(AgyTheme.surfacePill, in: Capsule())
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.vertical, 1)
    }
}

/// 隔离观察声纹门禁状态，避免声纹测试/录制高频电平刷新整张设置页
private struct SettingsVoiceprintRow: View {
    @ObservedObject private var speakerVerify = SpeakerVerificationManager.shared

    var body: some View {
        let active = speakerVerify.isEffectivelyActive
        let badge = active ? "已开启" : (speakerVerify.isEnrolled ? "已录制" : "首次录制")
        HStack(spacing: 12) {
            Image(systemName: active ? "checkmark.shield.fill" : "person.wave.2.fill")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(active ? AgyTheme.mint : .indigo)
                .frame(width: 29, height: 29)
                .background(AgyTheme.surfacePill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(AgyTheme.hairline, lineWidth: 0.6))

            Text("机主声纹门禁")
                .font(.system(size: 15))
                .foregroundStyle(AgyTheme.textPrimary)

            Spacer(minLength: 4)

            Text(badge)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(active ? AgyTheme.mint : AgyTheme.textSecondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(active ? AgyTheme.mint.opacity(0.13) : AgyTheme.surfacePill, in: Capsule())
                .lineLimit(1)
        }
        .padding(.vertical, 1)
    }
}

/// 统一设置中心（Stitch Obsidian Studio 卡片分组 + 零主线程磁盘 I/O 与隔离观察）
struct SettingsSheet: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var appLock: AppLockManager
    @ObservedObject private var localNotify = LocalNotificationManager.shared
    @ObservedObject private var appearance = AppearanceSettings.shared
    @Environment(\.dismiss) private var dismiss

    var onClose: (() -> Void)? = nil
    var onNestedChanged: ((Bool) -> Void)? = nil
    var onOpenSession: ((String) -> Void)? = nil
    var onLogout: (() -> Void)? = nil

    @State private var selectedRoute: SettingsRoute? = nil
    @State private var showInstances = false
    @State private var cacheSizeText = ""
    @State private var backupExportURL: URL? = nil

    private var appVersionText: String {
        let ver = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "6.5.0"
        let bld = (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? ""
        return bld.isEmpty ? "v\(ver)" : "v\(ver) (\(bld))"
    }

    private func refreshCacheSize() {
        Task.detached(priority: .utility) {
            let bytes = ImageCache.shared.diskCacheSizeBytes()
            let formatted: String
            if bytes < 1024 {
                formatted = "0 KB"
            } else {
                let fmt = ByteCountFormatter()
                fmt.countStyle = .file
                formatted = fmt.string(fromByteCount: Int64(bytes))
            }
            await MainActor.run {
                cacheSizeText = formatted
            }
        }
    }

    private func closeSelf() {
        if let onClose { onClose() } else { dismiss() }
    }

    private var memoryActiveBadge: String? {
        (!state.globalMemory.isEmpty || !state.memoryFiles.isEmpty || !state.agentSoul.rules.isEmpty) ? "已生效" : nil
    }

    private var appearanceModeLabel: String {
        switch state.appearanceMode {
        case "light": return "浅色"
        case "dark": return "深色"
        default: return "跟随系统"
        }
    }

    private var accountSummaryBadge: String? {
        guard let acc = state.activeAccount else { return nil }
        if state.accounts.count > 1 {
            return "\(acc.displayLabel) · \(state.accounts.count)个"
        }
        return acc.displayLabel
    }

    @ViewBuilder
    private func destinationView(for route: SettingsRoute) -> some View {
        switch route {
        case .accounts:
            AccountsSheet(embedded: true)
        case .usage:
            QuotaSheet(embedded: true)
        case .fallbackModels:
            FallbackModelsSheet(embedded: true)
        case .files:
            FileBrowserSheet(embedded: true)
        case .terminal:
            TerminalSheet(embedded: true)
        case .skills:
            SkillsSheet(embedded: true)
        case .mcp:
            MCPSheet(embedded: true)
        case .env:
            EnvVarsSheet(embedded: true)
        case .memory:
            AgentMemorySheet(embedded: true)
        case .jobs:
            JobsSheet(embedded: true, onOpenSession: { sid in
                onOpenSession?(sid)
            })
        case .voice:
            VoiceSettingsSheet(embedded: true)
        case .voiceprint:
            VoiceSettingsSheet(embedded: true, standaloneVoiceprint: true)
        }
    }

    private func settingsNavLink<Label: View>(route: SettingsRoute, @ViewBuilder label: () -> Label) -> some View {
        NavigationLink(destination: destinationView(for: route), tag: route, selection: $selectedRoute) {
            label()
        }
    }

    var body: some View {
        AgyNavStack {
            List {
                // 1. 当前实例与配额
                Section("实例与用量") {
                    Button {
                        showInstances = true
                    } label: {
                        HStack(spacing: 12) {
                            AgyBrandMark(size: 38, style: .badge)

                            VStack(alignment: .leading, spacing: 2.5) {
                                HStack(spacing: 6) {
                                    Text(state.currentInstance.name)
                                        .font(.system(size: 15.5, weight: .semibold))
                                        .foregroundStyle(AgyTheme.textPrimary)
                                    Circle()
                                        .fill(AgyTheme.mint)
                                        .frame(width: 6.5, height: 6.5)
                                }
                                Text(state.currentInstance.url.replacingOccurrences(of: "https://", with: ""))
                                    .font(.system(size: 12, design: .monospaced))
                                    .foregroundStyle(AgyTheme.textSecondary)
                                    .lineLimit(1)
                            }

                            Spacer(minLength: 4)

                            Text("切换")
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(AgyTheme.textPrimary)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 5.5)
                                .background(AgyTheme.surfacePill, in: Capsule())
                                .overlay(Capsule().stroke(AgyTheme.hairlineStrong, lineWidth: 0.6))
                        }
                        .padding(.vertical, 3)
                    }
                    .buttonStyle(.borderless)

                    settingsNavLink(route: .accounts) {
                        settingsRow(
                            title: "Antigravity 账号",
                            icon: "person.crop.circle.badge.checkmark",
                            tint: .indigo,
                            badge: accountSummaryBadge
                        )
                    }

                    settingsNavLink(route: .usage) {
                        settingsRow(
                            title: "用量与配额",
                            icon: "gauge.with.needle",
                            tint: .green,
                            badge: state.lastQuotaSnapshot?.plan
                        )
                    }

                    settingsNavLink(route: .fallbackModels) {
                        settingsRow(
                            title: "备用第三方模型",
                            icon: "arrow.triangle.branch",
                            tint: .orange,
                            badge: "兜底"
                        )
                    }
                }

                // 2. AI Agent 扩展功能
                Section("AI Agent 功能") {
                    settingsNavLink(route: .files) {
                        settingsRow(
                            title: "VPS 工作区文件",
                            icon: "folder.fill",
                            tint: .blue
                        )
                    }

                    settingsNavLink(route: .terminal) {
                        settingsRow(
                            title: "VPS 远程终端",
                            icon: "terminal.fill",
                            tint: .gray
                        )
                    }

                    settingsNavLink(route: .skills) {
                        settingsRow(
                            title: "技能商店",
                            icon: "square.grid.2x2",
                            tint: .teal,
                            badge: state.skills.isEmpty ? nil : "\(state.skills.count)"
                        )
                    }

                    settingsNavLink(route: .mcp) {
                        settingsRow(
                            title: "MCP 服务器",
                            icon: "point.3.connected.trianglepath.dotted",
                            tint: .blue,
                            badge: state.mcpServers.isEmpty ? nil : "\(state.enabledMCPCount)/\(state.mcpServers.count)"
                        )
                    }

                    settingsNavLink(route: .env) {
                        settingsRow(
                            title: "环境变量",
                            icon: "key.radiowaves.forward",
                            tint: .orange,
                            badge: state.envVars.isEmpty ? nil : "\(state.enabledEnvCount)"
                        )
                    }

                    settingsNavLink(route: .memory) {
                        settingsRow(
                            title: "记忆与设定",
                            icon: "brain.head.profile",
                            tint: .purple,
                            badge: memoryActiveBadge
                        )
                    }

                    settingsNavLink(route: .jobs) {
                        settingsRow(
                            title: "定时任务",
                            icon: "clock.badge.checkmark",
                            tint: .indigo,
                            badge: state.jobs.isEmpty ? nil : "\(state.jobs.count)"
                        )
                    }
                }

                // 3. 语音与外观
                Section("语音与外观") {
                    settingsNavLink(route: .voice) {
                        SettingsVoiceRow()
                    }

                    HStack(spacing: 8) {
                        settingsRow(
                            title: "外观主题",
                            icon: state.isDarkEffective ? "moon.fill" : "sun.max.fill",
                            tint: .orange
                        )
                        Menu {
                            ForEach([("system", "跟随系统"), ("light", "浅色"), ("dark", "深色")], id: \.0) { value, label in
                                Button {
                                    state.appearanceMode = value
                                } label: {
                                    if state.appearanceMode == value {
                                        Label(label, systemImage: "checkmark")
                                    } else {
                                        Text(label)
                                    }
                                }
                            }
                        } label: {
                            AgyMenuPillLabel(text: appearanceModeLabel)
                        }
                        .buttonStyle(.borderless)
                    }

                    HStack(spacing: 8) {
                        settingsRow(
                            title: "聊天字号",
                            icon: "textformat.size",
                            tint: .blue
                        )
                        Menu {
                            ForEach(FontScaleLevel.allCases) { lv in
                                Button {
                                    appearance.fontScale = lv
                                } label: {
                                    if appearance.fontScale == lv {
                                        Label(lv.label, systemImage: "checkmark")
                                    } else {
                                        Text(lv.label)
                                    }
                                }
                            }
                        } label: {
                            AgyMenuPillLabel(text: appearance.fontScale.label)
                        }
                        .buttonStyle(.borderless)
                    }

                    VStack(alignment: .leading, spacing: 12) {
                        settingsRow(
                            title: "主题强调色",
                            icon: "paintpalette.fill",
                            tint: appearance.accentTheme.color,
                            badge: appearance.accentTheme.label
                        )

                        HStack(spacing: 0) {
                            ForEach(AccentTheme.allCases) { theme in
                                let selected = appearance.accentTheme == theme
                                Button {
                                    appearance.accentTheme = theme
                                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                } label: {
                                    ZStack {
                                        Circle()
                                            .fill(theme.color)
                                            .frame(width: 28, height: 28)
                                        if selected {
                                            Image(systemName: "checkmark")
                                                .font(.system(size: 11.5, weight: .bold))
                                                .foregroundStyle(theme == .graphite ? AgyTheme.canvas : .white)
                                        }
                                    }
                                    .padding(3)
                                    .overlay(
                                        Circle().stroke(
                                            selected ? theme.color : Color.clear,
                                            lineWidth: 2
                                        )
                                    )
                                    .frame(maxWidth: .infinity)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(theme.label)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    .padding(.vertical, 4)
                }

                // 4. 通知与隐私安全（iOS 15.1.1 不支持灵动岛，自动隐藏灵动岛与组件剥离提示）
                Section {
                    if #available(iOS 16.1, *) {
                        Toggle(isOn: $state.liveActivityEnabled) {
                            settingsRow(
                                title: "任务灵动岛",
                                icon: "capsule.inset.filled",
                                tint: .blue,
                                badge: AgySharedStore.hasEmbeddedWidgetExtension ? nil : "当前包已剥离"
                            )
                        }

                        Toggle(isOn: $state.liveActivityPrivacyMode) {
                            settingsRow(
                                title: "锁屏隐私模式",
                                icon: "eye.slash.fill",
                                tint: .gray
                            )
                        }
                    }

                    Toggle(isOn: Binding(
                        get: { localNotify.isEnabled },
                        set: { target in
                            Task {
                                let ok = await localNotify.setEnabled(target)
                                if target && !ok {
                                    state.showToast("请在系统设置中允许通知权限")
                                } else {
                                    state.showToast(target ? "已开启任务完成通知" : "已关闭任务完成通知")
                                }
                            }
                        }
                    )) {
                        settingsRow(
                            title: AgySharedStore.provisioningInfo.hasTimeSensitiveNotifications
                                ? "任务完成通知（时效）"
                                : "任务完成通知",
                            icon: "bell.badge.fill",
                            tint: .red
                        )
                    }

                    Toggle(isOn: Binding(
                        get: { appLock.isEnabled },
                        set: { target in
                            Task {
                                let ok = await appLock.setEnabled(target)
                                if ok {
                                    state.showToast(target ? "已开启 \(appLock.biometryTitle) 应用锁" : "已关闭应用锁")
                                } else if let e = appLock.errorText {
                                    state.showToast(e)
                                }
                            }
                        }
                    )) {
                        settingsRow(
                            title: "\(appLock.biometryTitle) 应用锁",
                            icon: appLock.biometryIcon,
                            tint: .green
                        )
                    }

                    if !VoiceprintEnrollmentPhrase.defaults.isEmpty {
                        settingsNavLink(route: .voiceprint) {
                            SettingsVoiceprintRow()
                        }
                    }
                } header: {
                    if #available(iOS 16.1, *) {
                        Text("灵动岛与隐私安全")
                    } else {
                        Text("通知与隐私安全")
                    }
                } footer: {
                    if #available(iOS 16.1, *), !AgySharedStore.hasEmbeddedWidgetExtension {
                        Text("当前安装的签名包未包含 Widget 扩展（个人单包签名已剥离 PlugIns），灵动岛与桌面小组件不可用；本地任务完成通知与生物识别应用锁可正常使用。")
                            .font(.system(size: 11.5))
                    }
                }

                // 5. 版本、缓存与签名诊断
                Section("版本与签名状态") {
                    let info = AgySharedStore.provisioningInfo
                    HStack {
                        Text("应用版本")
                            .font(.system(size: 14))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(appVersionText)
                            .font(.system(size: 13, design: .monospaced))
                            .foregroundStyle(.primary)
                    }

                    Button {
                        exportConfigBackup()
                    } label: {
                        HStack {
                            Text("导出客户端配置备份")
                                .font(.system(size: 14))
                                .foregroundStyle(.primary)
                            Spacer()
                            Text("JSON")
                                .font(.system(size: 12.5, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.borderless)

                    Button {
                        importConfigBackup()
                    } label: {
                        HStack {
                            Text("导入恢复配置备份")
                                .font(.system(size: 14))
                                .foregroundStyle(.primary)
                            Spacer()
                            Text("从文件选择")
                                .font(.system(size: 12.5))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.borderless)

                    Button {
                        ImageCache.shared.clearAll()
                        cacheSizeText = "0 KB"
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        state.showToast("已清理本地图片缓存")
                    } label: {
                        HStack {
                            Text("清理图片缓存")
                                .font(.system(size: 14))
                                .foregroundStyle(.primary)
                            Spacer()
                            Text(cacheSizeText.isEmpty ? "计算中…" : cacheSizeText)
                                .font(.system(size: 13, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.borderless)

                    HStack {
                        Text("Bundle ID")
                            .font(.system(size: 14))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(info.bundleId)
                            .font(.system(size: 13, design: .monospaced))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                    }

                    if let team = info.teamName ?? info.teamId {
                        HStack {
                            Text("签名团队")
                                .font(.system(size: 14))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text(info.teamId != nil && info.teamName != nil ? "\(team) (\(info.teamId!))" : team)
                                .font(.system(size: 13))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                        }
                    }

                    if let exp = info.expirationDate {
                        HStack {
                            Text("证书到期")
                                .font(.system(size: 14))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text(AgyDateFormat.numericDate(exp))
                                .font(.system(size: 13, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }

                    HStack {
                        Text("共享容器")
                            .font(.system(size: 14))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(AgySharedStore.activeAppGroupDisplay)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(AgySharedStore.resolvedAppGroupId != nil ? Color.green : Color.secondary)
                            .lineLimit(1)
                    }

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            if #available(iOS 16.1, *) {
                                capTag("灵动岛扩展", active: AgySharedStore.hasEmbeddedWidgetExtension)
                            }
                            capTag("App Group", active: AgySharedStore.resolvedAppGroupId != nil)
                            capTag("大内存上限", active: info.hasIncreasedMemory)
                            capTag("时效通知", active: info.hasTimeSensitiveNotifications)
                            capTag("Siri", active: info.hasSiri)
                            capTag(info.isWildcard ? "通配符描述" : "显式描述", active: info.appIdentifier != nil)
                        }
                        .padding(.vertical, 2)
                    }
                }

                // 6. 账户操作
                Section {
                    Button(role: .destructive) {
                        state.logout()
                        closeSelf()
                        onLogout?()
                    } label: {
                        HStack {
                            Spacer()
                            Label("退出登录", systemImage: "rectangle.portrait.and.arrow.right")
                                .font(.system(size: 15.5, weight: .medium))
                            Spacer()
                        }
                    }
                    .buttonStyle(.borderless)
                }
            }
            .listStyle(.insetGrouped)
            .agyScrollContentBackgroundHidden()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(AgyTheme.canvasGrouped.ignoresSafeArea())
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button {
                        closeSelf()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 15, weight: .semibold))
                            Text("返回")
                        }
                    }
                }
            }
            .onChange(of: selectedRoute) { route in
                onNestedChanged?(route != nil)
            }
            .onAppear {
                refreshCacheSize()
            }
            .onDisappear {
                onNestedChanged?(false)
            }
            .sheet(isPresented: $showInstances) {
                InstancesSheet()
                    .agyPresentationDetents([.medium, .large])
                    .agyDragIndicatorVisible()
            }
            .sheet(isPresented: Binding(
                get: { backupExportURL != nil },
                set: {
                    if !$0 {
                        if let tmp = backupExportURL {
                            try? FileManager.default.removeItem(at: tmp)
                        }
                        backupExportURL = nil
                    }
                }
            )) {
                if let url = backupExportURL {
                    ActivityShareSheet(items: [url])
                }
            }
        }
    }

    private func exportConfigBackup() {
        let rt = RealtimeVoiceManager.shared.config
        let speech = SpeechManager.shared
        let tts = speech.ttsConfig
        let stt = speech.sttConfig
        let payload: [String: Any] = [
            "exported_at": ISO8601DateFormatter().string(from: Date()),
            "app_version": appVersionText,
            "appearance_mode": state.appearanceMode,
            "font_scale": appearance.fontScale.rawValue,
            "accent_theme": appearance.accentTheme.rawValue,
            "live_activity_enabled": state.liveActivityEnabled,
            "live_activity_privacy": state.liveActivityPrivacyMode,
            "current_instance_id": state.currentInstanceId,
            "instances": state.instances.map { ["id": $0.id, "name": $0.name, "url": $0.url] },
            "speech_locale": speech.localeId,
            "custom_tts": [
                "mode": tts.mode.rawValue,
                "base_url": tts.baseURL,
                "model": tts.model,
                "voice": tts.voice,
                "speed": tts.speed,
                "response_format": tts.responseFormat,
                "instructions": tts.instructions,
                "fallback_to_system": tts.fallbackToSystem
            ],
            "custom_stt": [
                "mode": stt.mode.rawValue,
                "base_url": stt.baseURL,
                "model": stt.model,
                "language": stt.language,
                "prompt": stt.prompt
            ],
            "realtime_voice": [
                "base_url": rt.baseURL,
                "model": rt.model,
                "voice": rt.voice,
                "sample_rate": rt.sampleRate,
                "routing_mode": rt.routingMode.rawValue,
                "confirm_before_dispatch": rt.confirmBeforeDispatch,
                "vad_threshold": rt.vadThreshold,
                "silence_duration_ms": rt.silenceDurationMs,
                "show_captions": rt.showCaptionsByDefault,
                "prefer_speaker": rt.preferSpeaker,
                "custom_instructions": rt.customInstructions
            ]
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) else {
            state.showToast("导出备份失败")
            return
        }
        let dst = FileManager.default.temporaryDirectory
            .appendingPathComponent("Antigravity_Config_\(Int(Date().timeIntervalSince1970)).json")
        do {
            try data.write(to: dst, options: .atomic)
            backupExportURL = dst
        } catch {
            state.showToast("导出失败：\(error.localizedDescription)")
        }
    }

    private func normalizedInstanceURL(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/+$", with: "", options: .regularExpression)
        guard !trimmed.isEmpty,
              let parsed = URL(string: trimmed),
              let scheme = parsed.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = parsed.host, !host.isEmpty else {
            return nil
        }
        return trimmed
    }

    private func importConfigBackup() {
        NativeDocumentPicker.shared.present(allowsMultipleSelection: false) { urls in
            guard let url = urls.first else { return }
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            do {
                let data = try Data(contentsOf: url)
                guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    state.showToast("备份文件格式无效")
                    return
                }
                var restoredSettings = 0
                var addedInstances = 0
                let validModes: Set<String> = ["system", "light", "dark"]
                if let mode = obj["appearance_mode"] as? String, validModes.contains(mode) {
                    state.appearanceMode = mode
                    restoredSettings += 1
                }
                if let fs = obj["font_scale"] as? Int, let lv = FontScaleLevel(rawValue: fs) {
                    appearance.fontScale = lv
                    restoredSettings += 1
                }
                if let at = obj["accent_theme"] as? String, let th = AccentTheme(rawValue: at) {
                    appearance.accentTheme = th
                    restoredSettings += 1
                }
                if let la = obj["live_activity_enabled"] as? Bool {
                    state.liveActivityEnabled = la
                    restoredSettings += 1
                }
                if let lp = obj["live_activity_privacy"] as? Bool {
                    state.liveActivityPrivacyMode = lp
                    restoredSettings += 1
                }
                if let loc = obj["speech_locale"] as? String, (loc == "zh-CN" || loc == "en-US") {
                    SpeechManager.shared.localeId = loc
                    restoredSettings += 1
                }
                if let ttsObj = obj["custom_tts"] as? [String: Any] {
                    var cfg = SpeechManager.shared.ttsConfig
                    var changed = false
                    if let m = ttsObj["mode"] as? String, let mode = VoiceProviderMode(rawValue: m) { cfg.mode = mode; changed = true }
                    if let u = ttsObj["base_url"] as? String { cfg.baseURL = u; changed = true }
                    if let m = ttsObj["model"] as? String { cfg.model = m; changed = true }
                    if let v = ttsObj["voice"] as? String { cfg.voice = v; changed = true }
                    if let sp = ttsObj["speed"] as? Double, sp >= 0.5 && sp <= 2.0 { cfg.speed = sp; changed = true }
                    if let fmt = ttsObj["response_format"] as? String, !fmt.isEmpty { cfg.responseFormat = fmt; changed = true }
                    if let ins = ttsObj["instructions"] as? String { cfg.instructions = ins; changed = true }
                    if let fb = ttsObj["fallback_to_system"] as? Bool { cfg.fallbackToSystem = fb; changed = true }
                    if changed {
                        SpeechManager.shared.ttsConfig = cfg
                        restoredSettings += 1
                    }
                }
                if let sttObj = obj["custom_stt"] as? [String: Any] {
                    var cfg = SpeechManager.shared.sttConfig
                    var changed = false
                    if let m = sttObj["mode"] as? String, let mode = VoiceProviderMode(rawValue: m) { cfg.mode = mode; changed = true }
                    if let u = sttObj["base_url"] as? String { cfg.baseURL = u; changed = true }
                    if let m = sttObj["model"] as? String { cfg.model = m; changed = true }
                    if let lang = sttObj["language"] as? String, !lang.isEmpty { cfg.language = lang; changed = true }
                    if let pr = sttObj["prompt"] as? String { cfg.prompt = pr; changed = true }
                    if changed {
                        SpeechManager.shared.sttConfig = cfg
                        restoredSettings += 1
                    }
                }
                if let rtObj = obj["realtime_voice"] as? [String: Any] {
                    var cfg = RealtimeVoiceManager.shared.config
                    let oldBase = cfg.trimmedBaseURL.lowercased()
                    var rtChanged = false
                    if let u = rtObj["base_url"] as? String {
                        cfg.baseURL = u
                        if cfg.trimmedBaseURL.lowercased() != oldBase {
                            cfg.cachedModels = []
                        }
                        rtChanged = true
                    }
                    if let m = rtObj["model"] as? String { cfg.model = m; rtChanged = true }
                    if let v = rtObj["voice"] as? String, !v.isEmpty { cfg.voice = v; rtChanged = true }
                    if let sr = rtObj["sample_rate"] as? Int, (sr == 16000 || sr == 24000) { cfg.sampleRate = sr; rtChanged = true }
                    if let rm = rtObj["routing_mode"] as? String, let parsed = RealtimeRoutingMode(rawValue: rm) { cfg.routingMode = parsed; rtChanged = true }
                    if let cbd = rtObj["confirm_before_dispatch"] as? Bool { cfg.confirmBeforeDispatch = cbd; rtChanged = true }
                    if let vt = rtObj["vad_threshold"] as? Double, vt >= 0.20 && vt <= 0.95 { cfg.vadThreshold = vt; rtChanged = true }
                    if let sd = rtObj["silence_duration_ms"] as? Int, sd >= 200 && sd <= 2000 { cfg.silenceDurationMs = sd; rtChanged = true }
                    if let sc = rtObj["show_captions"] as? Bool { cfg.showCaptionsByDefault = sc; rtChanged = true }
                    if let ps = rtObj["prefer_speaker"] as? Bool { cfg.preferSpeaker = ps; rtChanged = true }
                    if let ci = rtObj["custom_instructions"] as? String { cfg.customInstructions = ci; rtChanged = true }
                    if rtChanged {
                        RealtimeVoiceManager.shared.config = cfg
                        RealtimeVoiceManager.shared.syncRuntimePreferencesFromConfig()
                        restoredSettings += 1
                    }
                }
                if let rawInsts = obj["instances"] as? [[String: Any]] {
                    var existingNorm = Set(state.instances.compactMap { normalizedInstanceURL($0.url)?.lowercased() })
                    var existingIds = Set(state.instances.map(\.id))
                    for item in rawInsts {
                        guard let rawUrl = item["url"] as? String,
                              let normUrl = normalizedInstanceURL(rawUrl) else { continue }
                        let key = normUrl.lowercased()
                        guard !existingNorm.contains(key) else { continue }
                        let rawName = (item["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        let name = rawName.isEmpty ? (URL(string: normUrl)?.host ?? normUrl) : rawName
                        var candId = (item["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        if candId.isEmpty || existingIds.contains(candId) {
                            candId = UUID().uuidString
                        }
                        state.instances.append(AppState.Instance(id: candId, name: name, url: normUrl))
                        existingNorm.insert(key)
                        existingIds.insert(candId)
                        addedInstances += 1
                    }
                }
                if let targetInstId = obj["current_instance_id"] as? String,
                   let matched = state.instances.first(where: { $0.id == targetInstId }) {
                    restoredSettings += 1
                    if matched.id != state.currentInstanceId {
                        Task { await state.switchInstance(matched) }
                    }
                }
                if url.path.contains("/tmp/") {
                    try? FileManager.default.removeItem(at: url)
                }
                let total = restoredSettings + addedInstances
                if total == 0 {
                    state.showToast("备份文件中未检测到可恢复的有效项")
                } else if addedInstances > 0 {
                    state.showToast("已恢复 \(restoredSettings) 项设置并新增 \(addedInstances) 个实例")
                } else {
                    state.showToast("已恢复 \(restoredSettings) 项客户端设置")
                }
            } catch {
                state.showToast("导入备份失败：\(error.localizedDescription)")
            }
        }
    }

    private func capTag(_ title: String, active: Bool) -> some View {
        HStack(spacing: 4.5) {
            Circle()
                .fill(active ? AgyTheme.mint : AgyTheme.textTertiary.opacity(0.45))
                .frame(width: 6, height: 6)
            Text(title)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(active ? AgyTheme.textPrimary : AgyTheme.textSecondary)
        }
        .padding(.horizontal, 9.5)
        .padding(.vertical, 4.5)
        .background(AgyTheme.surfacePill, in: Capsule())
        .overlay(Capsule().stroke(AgyTheme.hairline, lineWidth: 0.6))
    }

    private func settingsRow(title: String, icon: String, tint: Color, iconColor: Color? = nil, badge: String? = nil) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(iconColor ?? tint)
                .frame(width: 29, height: 29)
                .background(AgyTheme.surfacePill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(AgyTheme.hairline, lineWidth: 0.6)
                )

            Text(title)
                .font(.system(size: 15))
                .foregroundStyle(AgyTheme.textPrimary)
                .lineLimit(1)

            Spacer(minLength: 4)

            if let badge, !badge.isEmpty, badge != "-" {
                Text(badge)
                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(AgyTheme.textSecondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(AgyTheme.surfacePill, in: Capsule())
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
        .padding(.vertical, 1)
    }
}
