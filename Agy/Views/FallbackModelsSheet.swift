import SwiftUI
import UIKit

/// 第三方 OpenAI 通用协议备用模型配置页（主额度耗尽自动接管 + 手动直连，完整 Agent 工具执行，零影响原生 agy CLI）
struct FallbackModelsSheet: View {
    @EnvironmentObject var state: AppState
    @Environment(\.dismiss) private var dismiss
    var embedded: Bool = false

    struct ProviderItem: Identifiable, Hashable {
        var id: String
        var name: String
        var baseURL: String
        var model: String
        var enabled: Bool
        var priority: Int
        var supportsTools: Bool
        var supportsVision: Bool
        var hasAPIKey: Bool
        var apiKeyMasked: String
    }

    @State private var isLoading = true
    @State private var errorMsg: String? = nil
    @State private var autoFallbackOnQuota = true
    @State private var enableAgentTools = true
    @State private var exposeInModelPicker = true
    @State private var providers: [ProviderItem] = []

    @State private var showAddProvider = false
    @State private var editingProvider: ProviderItem? = nil
    @State private var testingId: String? = nil
    @State private var testStatusMap: [String: (ok: Bool, text: String)] = [:]

    var body: some View {
        List {
            if let errorMsg {
                Section {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(errorMsg)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section {
                Toggle("主额度耗尽时自动兜底接管", isOn: $autoFallbackOnQuota)
                    .onChange(of: autoFallbackOnQuota) { val in
                        saveGlobalToggle("auto_fallback_on_quota", value: val)
                    }

                Toggle("启用完整版 Agent 工具（读写文件/终端/搜索）", isOn: $enableAgentTools)
                    .onChange(of: enableAgentTools) { val in
                        saveGlobalToggle("enable_agent_tools", value: val)
                    }

                Toggle("在模型选择器中直接展示备用模型", isOn: $exposeInModelPicker)
                    .onChange(of: exposeInModelPicker) { val in
                        saveGlobalToggle("expose_in_model_picker", value: val)
                    }
            } header: {
                Text("兜底策略")
            } footer: {
                Text("原生 Antigravity 账号有额度时完全走原版 agy CLI，零侵入、零影响；只有主模型返回额度耗尽（429 / quota）或你手动在模型列表选择「[备用]」模型时，才切到第三方 OpenAI 协议引擎。")
            }

            Section {
                if isLoading && providers.isEmpty {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("正在加载服务端备用模型配置…")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                } else if providers.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("尚未添加第三方模型渠道")
                            .font(.system(size: 15, weight: .semibold))
                        Text("支持任意 OpenAI 通用协议（DeepSeek、OpenRouter、硅基流动、OneAPI / NewAPI 中转、xAI、本地 Ollama / vLLM），按优先级顺序自动兜底。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                } else {
                    ForEach(providers) { p in
                        providerRow(p)
                    }
                }

                Button {
                    showAddProvider = true
                } label: {
                    Label("添加第三方 OpenAI 渠道", systemImage: "plus.circle.fill")
                        .font(.system(size: 15, weight: .semibold))
                }
            } header: {
                Text("已配置渠道（按优先级顺序兜底）")
            }
        }
        .navigationTitle("备用第三方模型")
        .navigationBarTitleDisplayMode(.inline)
        .agyToolbar {
            if !embedded {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    Task { await loadConfig() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
            }
        }
        .task {
            await loadConfig()
        }
        .sheet(isPresented: $showAddProvider) {
            FallbackProviderEditorSheet(existing: nil) {
                Task {
                    await loadConfig()
                    await state.refreshModels(force: true)
                }
            }
        }
        .sheet(item: $editingProvider) { p in
            FallbackProviderEditorSheet(existing: p) {
                Task {
                    await loadConfig()
                    await state.refreshModels(force: true)
                }
            }
        }
    }

    private func providerRow(_ p: ProviderItem) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("#\(p.priority)")
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .foregroundStyle(.secondary)
                        Text(p.name)
                            .font(.system(size: 15, weight: .semibold))
                            .lineLimit(1)
                        if p.supportsTools {
                            Text("工具")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.blue)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(Color.blue.opacity(0.14), in: Capsule())
                        }
                    }
                    Text("\(p.model) · \(p.baseURL)")
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if p.hasAPIKey {
                        Text("Key: \(p.apiKeyMasked)")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.tertiary)
                    }
                }
                Spacer(minLength: 4)
                Toggle("", isOn: Binding(
                    get: { p.enabled },
                    set: { newVal in toggleProvider(p.id, enabled: newVal) }
                ))
                .labelsHidden()
            }

            HStack(spacing: 14) {
                Button {
                    testProvider(p)
                } label: {
                    HStack(spacing: 4) {
                        if testingId == p.id {
                            ProgressView().scaleEffect(0.65)
                        } else {
                            Image(systemName: "bolt.horizontal.circle")
                        }
                        Text("测速")
                    }
                    .font(.system(size: 12.5, weight: .medium))
                }
                .buttonStyle(.borderless)

                Button {
                    editingProvider = p
                } label: {
                    Label("编辑", systemImage: "pencil")
                        .font(.system(size: 12.5, weight: .medium))
                }
                .buttonStyle(.borderless)

                Spacer()

                Button(role: .destructive) {
                    deleteProvider(p.id)
                } label: {
                    Label("删除", systemImage: "trash")
                        .font(.system(size: 12.5, weight: .medium))
                }
                .buttonStyle(.borderless)
            }

            if let st = testStatusMap[p.id] {
                Text(st.text)
                    .font(.system(size: 11.5))
                    .foregroundStyle(st.ok ? .green : .orange)
            }
        }
        .padding(.vertical, 4)
    }

    private func applyConfigResponse(_ obj: [String: Any]) {
        if let v = obj["auto_fallback_on_quota"] as? Bool { autoFallbackOnQuota = v }
        if let v = obj["enable_agent_tools"] as? Bool { enableAgentTools = v }
        if let v = obj["expose_in_model_picker"] as? Bool { exposeInModelPicker = v }
        let arr = obj["providers"] as? [[String: Any]] ?? []
        providers = arr.compactMap { item in
            guard let id = item["id"] as? String else { return nil }
            return ProviderItem(
                id: id,
                name: (item["name"] as? String) ?? "备用渠道",
                baseURL: (item["base_url"] as? String) ?? "",
                model: (item["model"] as? String) ?? "",
                enabled: (item["enabled"] as? Bool) ?? true,
                priority: (item["priority"] as? Int) ?? 1,
                supportsTools: (item["supports_tools"] as? Bool) ?? true,
                supportsVision: (item["supports_vision"] as? Bool) ?? true,
                hasAPIKey: (item["has_api_key"] as? Bool) ?? false,
                apiKeyMasked: (item["api_key_masked"] as? String) ?? ""
            )
        }
    }

    private func loadConfig() async {
        isLoading = true
        errorMsg = nil
        defer { isLoading = false }
        do {
            let obj = try await APIClient.shared.requestJSONObject("api/fallback/config")
            applyConfigResponse(obj)
        } catch {
            errorMsg = "加载失败（请确认服务端已重启更新）：\(error.localizedDescription)"
        }
    }

    private func saveGlobalToggle(_ key: String, value: Bool) {
        Task {
            do {
                let obj = try await APIClient.shared.requestJSONObject(
                    "api/fallback/config",
                    method: "POST",
                    jsonBody: [key: value]
                )
                applyConfigResponse(obj)
                if key == "expose_in_model_picker" {
                    await state.refreshModels(force: true)
                }
            } catch {
                errorMsg = error.localizedDescription
            }
        }
    }

    private func toggleProvider(_ id: String, enabled: Bool) {
        Task {
            do {
                let obj = try await APIClient.shared.requestJSONObject(
                    "api/fallback/config",
                    method: "POST",
                    jsonBody: ["action": "toggle_provider", "id": id, "enabled": enabled]
                )
                applyConfigResponse(obj)
                await state.refreshModels(force: true)
            } catch {
                errorMsg = error.localizedDescription
            }
        }
    }

    private func deleteProvider(_ id: String) {
        Task {
            do {
                let obj = try await APIClient.shared.requestJSONObject(
                    "api/fallback/config",
                    method: "POST",
                    jsonBody: ["action": "delete_provider", "id": id]
                )
                applyConfigResponse(obj)
                await state.refreshModels(force: true)
            } catch {
                errorMsg = error.localizedDescription
            }
        }
    }

    private func testProvider(_ p: ProviderItem) {
        testingId = p.id
        Task {
            defer { testingId = nil }
            do {
                let obj = try await APIClient.shared.requestJSONObject(
                    "api/fallback/test",
                    method: "POST",
                    jsonBody: ["provider_id": p.id],
                    timeout: 25
                )
                let ok = (obj["ok"] as? Bool) ?? false
                let ms = (obj["latency_ms"] as? Int) ?? 0
                if ok {
                    let reply = (obj["reply"] as? String) ?? "OK"
                    testStatusMap[p.id] = (true, "连通正常（\(ms)ms）· 回复：\(reply)")
                } else {
                    testStatusMap[p.id] = (false, (obj["error"] as? String) ?? "测试失败")
                }
            } catch {
                testStatusMap[p.id] = (false, error.localizedDescription)
            }
        }
    }
}

// MARK: - 添加 / 编辑第三方 OpenAI 渠道

struct FallbackProviderEditorSheet: View {
    let existing: FallbackModelsSheet.ProviderItem?
    let onSaved: () -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var baseURL = ""
    @State private var apiKey = ""
    @State private var model = ""
    @State private var priority = 1
    @State private var enabled = true
    @State private var supportsTools = true
    @State private var supportsVision = true

    @State private var fetchedModels: [String] = []
    @State private var isFetchingModels = false
    @State private var isTesting = false
    @State private var isSaving = false
    @State private var feedback: (ok: Bool, text: String)? = nil

    private let presets: [(label: String, base: String, model: String)] = [
        ("DeepSeek", "https://api.deepseek.com/v1", "deepseek-chat"),
        ("OpenRouter", "https://openrouter.ai/api/v1", "anthropic/claude-sonnet-4"),
        ("硅基流动", "https://api.siliconflow.cn/v1", "Pro/deepseek-ai/DeepSeek-V3"),
        ("OpenAI", "https://api.openai.com/v1", "gpt-4o"),
        ("xAI Grok", "https://api.x.ai/v1", "grok-3")
    ]

    var body: some View {
        AgyNavStack {
            Form {
                if existing == nil {
                    Section("快捷预设") {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(presets, id: \.label) { preset in
                                    Button(preset.label) {
                                        name = preset.label
                                        baseURL = preset.base
                                        model = preset.model
                                    }
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(Color.accentColor.opacity(0.14), in: Capsule())
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }

                Section("接口配置") {
                    TextField("渠道名称（如：DeepSeek / 我的中转站）", text: $name)
                    TextField("Base URL（如 https://api.openai.com/v1）", text: $baseURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    SecureField(
                        existing?.hasAPIKey == true ? "API Key（留空保持已保存密钥不变）" : "API Key (sk-...)",
                        text: $apiKey
                    )
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                }

                Section("模型与能力") {
                    HStack {
                        TextField("模型 ID（如 deepseek-chat / gpt-4o）", text: $model)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Button {
                            fetchModels()
                        } label: {
                            if isFetchingModels {
                                ProgressView().scaleEffect(0.75)
                            } else {
                                Text("拉取列表")
                                    .font(.system(size: 12.5, weight: .semibold))
                            }
                        }
                        .disabled(isFetchingModels || baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    if !fetchedModels.isEmpty {
                        Picker("从接口选择模型", selection: $model) {
                            ForEach(fetchedModels, id: \.self) { mid in
                                Text(mid).tag(mid)
                            }
                        }
                    }

                    Stepper("兜底优先级：\(priority)（越小越先用）", value: $priority, in: 1...20)
                    Toggle("支持 Function Calling（读写文件/跑命令）", isOn: $supportsTools)
                    Toggle("支持识图多模态（Vision）", isOn: $supportsVision)
                    Toggle("启用该渠道", isOn: $enabled)
                }

                Section {
                    Button {
                        runTest()
                    } label: {
                        HStack {
                            if isTesting { ProgressView().padding(.trailing, 4) }
                            Text(isTesting ? "正在测试对话接口…" : "测试连通性")
                                .fontWeight(.semibold)
                        }
                    }
                    .disabled(isTesting || baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    if let fb = feedback {
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: fb.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .foregroundStyle(fb.ok ? .green : .orange)
                            Text(fb.text)
                                .font(.footnote)
                                .foregroundStyle(fb.ok ? .green : .orange)
                        }
                    }
                }
            }
            .navigationTitle(existing == nil ? "添加备用渠道" : "编辑备用渠道")
            .navigationBarTitleDisplayMode(.inline)
            .agyToolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isSaving ? "保存中…" : "保存") { save() }
                        .disabled(isSaving || baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onAppear {
                if let p = existing {
                    name = p.name
                    baseURL = p.baseURL
                    model = p.model
                    priority = p.priority
                    enabled = p.enabled
                    supportsTools = p.supportsTools
                    supportsVision = p.supportsVision
                }
            }
        }
    }

    private func fetchModels() {
        isFetchingModels = true
        feedback = nil
        Task {
            defer { isFetchingModels = false }
            do {
                var body: [String: Any] = ["base_url": baseURL.trimmingCharacters(in: .whitespacesAndNewlines)]
                let k = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
                if !k.isEmpty { body["api_key"] = k }
                if let pid = existing?.id { body["provider_id"] = pid }
                let obj = try await APIClient.shared.requestJSONObject("api/fallback/models", method: "POST", jsonBody: body, timeout: 20)
                let arr = obj["models"] as? [String] ?? []
                fetchedModels = arr
                if model.isEmpty, let first = arr.first {
                    model = first
                }
                feedback = (!arr.isEmpty, arr.isEmpty ? "接口未返回模型列表" : "已拉取 \(arr.count) 个可用模型")
            } catch {
                feedback = (false, error.localizedDescription)
            }
        }
    }

    private func runTest() {
        isTesting = true
        feedback = nil
        Task {
            defer { isTesting = false }
            do {
                var body: [String: Any] = [
                    "base_url": baseURL.trimmingCharacters(in: .whitespacesAndNewlines),
                    "model": model.trimmingCharacters(in: .whitespacesAndNewlines)
                ]
                let k = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
                if !k.isEmpty { body["api_key"] = k }
                if let pid = existing?.id { body["provider_id"] = pid }
                let obj = try await APIClient.shared.requestJSONObject("api/fallback/test", method: "POST", jsonBody: body, timeout: 25)
                let ok = (obj["ok"] as? Bool) ?? false
                let ms = (obj["latency_ms"] as? Int) ?? 0
                if ok {
                    feedback = (true, "连接成功（\(ms)ms）· 回复：\((obj["reply"] as? String) ?? "OK")")
                } else {
                    feedback = (false, (obj["error"] as? String) ?? "测试失败")
                }
            } catch {
                feedback = (false, error.localizedDescription)
            }
        }
    }

    private func save() {
        isSaving = true
        feedback = nil
        Task {
            defer { isSaving = false }
            do {
                var prov: [String: Any] = [
                    "name": name.trimmingCharacters(in: .whitespacesAndNewlines),
                    "base_url": baseURL.trimmingCharacters(in: .whitespacesAndNewlines),
                    "model": model.trimmingCharacters(in: .whitespacesAndNewlines),
                    "priority": priority,
                    "enabled": enabled,
                    "supports_tools": supportsTools,
                    "supports_vision": supportsVision
                ]
                if let pid = existing?.id { prov["id"] = pid }
                let k = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
                if !k.isEmpty { prov["api_key"] = k }
                _ = try await APIClient.shared.requestJSONObject(
                    "api/fallback/config",
                    method: "POST",
                    jsonBody: ["action": "upsert_provider", "provider": prov]
                )
                onSaved()
                dismiss()
            } catch {
                feedback = (false, error.localizedDescription)
            }
        }
    }
}
