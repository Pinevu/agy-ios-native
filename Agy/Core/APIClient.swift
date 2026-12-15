import Foundation
import UIKit
import QuartzCore

enum APIError: LocalizedError {
    case unauthorized
    case badPassword
    case server(String)
    case decoding(String)

    var errorDescription: String? {
        switch self {
        case .unauthorized: return "登录已过期，请重新登录"
        case .badPassword: return "密码错误"
        case .server(let m): return m
        case .decoding(let m): return "数据解析失败：\(m)"
        }
    }
}

enum SessionCheckResult {
    case valid
    case unauthorized
    case unreachable
}

struct ErrorBody: Decodable { let error: String? }
struct EmptyResponse: Decodable {}

final class APIClient {
    static let shared = APIClient()

    /// 当前实例地址，可切换
    private(set) var baseURLString: String
    var baseURL: URL { URL(string: baseURLString) ?? URL(string: "https://agy.nooh.cc")! }
    private(set) var token: String?

    private let session: URLSession
    private let uploadSession: URLSession
    /// 事件流专用：空闲 22 秒即超时（服务端每 5 秒发心跳），避免代理/切网冻住连接导致假死
    private let streamSession: URLSession
    private let decoder: JSONDecoder

    init() {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 60
        cfg.waitsForConnectivity = false
        cfg.httpMaximumConnectionsPerHost = 16
        session = URLSession(configuration: cfg)

        let ucfg = URLSessionConfiguration.default
        ucfg.timeoutIntervalForRequest = 60
        ucfg.timeoutIntervalForResource = 900
        ucfg.waitsForConnectivity = true
        ucfg.allowsCellularAccess = true
        ucfg.allowsExpensiveNetworkAccess = true
        ucfg.allowsConstrainedNetworkAccess = true
        uploadSession = URLSession(configuration: ucfg)

        let scfg = URLSessionConfiguration.default
        scfg.timeoutIntervalForRequest = 22
        scfg.timeoutIntervalForResource = 3600
        scfg.waitsForConnectivity = false
        streamSession = URLSession(configuration: scfg)

        decoder = JSONDecoder()
        baseURLString = UserDefaults.standard.string(forKey: "agy_base_url") ?? "https://agy.nooh.cc"
        token = KeychainStore.loadOrMigrateToken(for: Self.tokenKey(for: baseURLString))
    }

    static func tokenKey(for base: String) -> String { "agy_token::" + base }

    static func hasStoredToken(for base: String) -> Bool {
        KeychainStore.loadOrMigrateToken(for: tokenKey(for: base))?.isEmpty == false
    }

    var isLoggedIn: Bool { (token?.isEmpty == false) }

    /// 切到另一个实例：换地址 + 换该实例自己的令牌（Keychain 存储）
    func setBase(_ urlString: String) {
        let clean = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/+$", with: "", options: .regularExpression)
        guard !clean.isEmpty else { return }
        baseURLString = clean
        UserDefaults.standard.set(clean, forKey: "agy_base_url")
        token = KeychainStore.loadOrMigrateToken(for: Self.tokenKey(for: clean))
    }

    func setToken(_ t: String?) {
        token = t
        let k = Self.tokenKey(for: baseURLString)
        UserDefaults.standard.removeObject(forKey: k)
        if let t, !t.isEmpty {
            KeychainStore.save(t, account: k)
        } else {
            KeychainStore.delete(account: k)
        }
    }

    // MARK: - 基础请求

    private func makeRequest(
        _ path: String,
        queryItems: [URLQueryItem]? = nil,
        method: String = "GET",
        body: Data? = nil,
        timeout: TimeInterval? = nil
    ) -> URLRequest {
        let url: URL
        if let queryItems, !queryItems.isEmpty,
           var comp = URLComponents(url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false) {
            comp.queryItems = queryItems
            url = comp.url ?? baseURL.appendingPathComponent(path)
        } else {
            url = baseURL.appendingPathComponent(path)
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        if let timeout {
            req.timeoutInterval = timeout
        }
        if body != nil {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if let t = token, !t.isEmpty {
            req.setValue("Bearer \(t)", forHTTPHeaderField: "Authorization")
        }
        req.httpBody = body
        return req
    }

    private func sendRaw(
        _ path: String,
        queryItems: [URLQueryItem]? = nil,
        method: String = "GET",
        body: Data? = nil,
        timeout: TimeInterval? = nil
    ) async throws -> (Data, HTTPURLResponse) {
        let req = makeRequest(path, queryItems: queryItems, method: method, body: body, timeout: timeout)
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse else { throw APIError.server("无响应") }
        if http.statusCode == 401 {
            if path == "api/login" { throw APIError.badPassword }
            throw APIError.unauthorized
        }
        if http.statusCode >= 400 {
            let friendly = (try? decoder.decode(ErrorBody.self, from: data))?.error
            let msg = friendly ?? String(data: data, encoding: .utf8) ?? ""
            throw APIError.server(msg.isEmpty ? "HTTP \(http.statusCode)" : msg)
        }
        return (data, http)
    }

    private func send<T: Decodable>(
        _ path: String,
        queryItems: [URLQueryItem]? = nil,
        method: String = "GET",
        body: Data? = nil,
        timeout: TimeInterval? = nil,
        as type: T.Type
    ) async throws -> T {
        let (data, _) = try await sendRaw(path, queryItems: queryItems, method: method, body: body, timeout: timeout)
        do {
            return try decoder.decode(T.self, from: data)
        } catch {
            throw APIError.decoding(error.localizedDescription)
        }
    }

    // MARK: - 登录

    func login(password: String) async throws -> String {
        let body = try JSONSerialization.data(withJSONObject: ["password": password])
        struct Resp: Decodable { let token: String?; let error: String? }
        let r = try await send("api/login", method: "POST", body: body, as: Resp.self)
        guard let t = r.token else { throw APIError.server(r.error ?? "密码错误") }
        setToken(t)
        return t
    }

    func checkSession() async -> Bool {
        await checkSessionStatus() == .valid
    }

    /// 带独立短超时的登录态探测：严格区分「真 401 失效」与「网络抖动/超时」，避免电梯切网误删 Keychain Token
    func checkSessionStatus(timeout: TimeInterval = 8, overrideToken: String? = nil) async -> SessionCheckResult {
        struct Resp: Decodable { let ok: Bool? }
        let useToken = overrideToken ?? token
        guard let useToken, !useToken.isEmpty else { return .unauthorized }
        var req = makeRequest("api/session")
        req.timeoutInterval = timeout
        req.setValue("Bearer \(useToken)", forHTTPHeaderField: "Authorization")
        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse else { return .unreachable }
            if http.statusCode == 401 { return .unauthorized }
            guard http.statusCode == 200 else { return .unreachable }
            let r = try? decoder.decode(Resp.self, from: data)
            return r?.ok == true ? .valid : .unauthorized
        } catch {
            return .unreachable
        }
    }

    // MARK: - 会话 & 元数据 & 全文搜索 & 导出

    func tasks() async throws -> [Session] {
        try await send("api/tasks", as: [Session].self)
    }

    func replay(_ id: String) async throws -> [ChatEvent] {
        try await send("api/replay/\(id)", as: [ChatEvent].self)
    }

    func run(
        prompt: String,
        model: String?,
        conversationId: String?,
        sessionId: String?,
        effort: String? = nil,
        mode: String? = nil,
        resume: Bool = false,
        accountId: String? = nil
    ) async throws -> (id: String, conversationId: String?) {
        var payload: [String: Any] = ["prompt": prompt]
        if let m = model { payload["model"] = m }
        if let c = conversationId { payload["conversation_id"] = c }
        if let s = sessionId { payload["session_id"] = s }
        if let e = effort, !e.isEmpty { payload["effort"] = e }
        if let md = mode, !md.isEmpty, md != "auto" { payload["mode"] = md }
        if resume { payload["resume"] = true }
        if let aid = accountId, !aid.isEmpty { payload["account_id"] = aid }
        let body = try JSONSerialization.data(withJSONObject: payload)
        let r = try await send("api/run", method: "POST", body: body, as: RunResponse.self)
        guard let id = r.id else { throw APIError.server(r.error ?? "任务创建失败") }
        return (id, r.conversationId)
    }

    func steer(
        prompt: String,
        taskId: String? = nil,
        model: String,
        conversationId: String?,
        sessionId: String?,
        effort: String? = nil,
        mode: String? = nil,
        accountId: String? = nil,
        source: String = "ios_voice",
        waitToolBoundaryMs: Int = 3000
    ) async throws -> SteerResponse {
        var payload: [String: Any] = [
            "prompt": prompt,
            "model": model,
            "source": source,
            "wait_tool_boundary_ms": waitToolBoundaryMs
        ]
        if let tid = taskId, !tid.isEmpty { payload["task_id"] = tid }
        if let c = conversationId, !c.isEmpty { payload["conversation_id"] = c }
        if let s = sessionId, !s.isEmpty { payload["session_id"] = s }
        if let e = effort, !e.isEmpty { payload["effort"] = e }
        if let md = mode, !md.isEmpty, md != "auto" { payload["mode"] = md }
        if let aid = accountId, !aid.isEmpty { payload["account_id"] = aid }
        let body = try JSONSerialization.data(withJSONObject: payload)
        let r = try await send("api/steer", method: "POST", body: body, as: SteerResponse.self)
        guard let id = r.id, !id.isEmpty else {
            throw APIError.server(r.error ?? "中途插话失败")
        }
        return r
    }

    func stop(_ taskId: String) async {
        _ = try? await send("api/tasks/\(taskId)/stop", method: "POST", body: Data("{}".utf8), as: EmptyResponse.self)
    }

    func deleteSession(_ id: String) async {
        _ = try? await send("api/tasks/\(id)", method: "DELETE", as: EmptyResponse.self)
    }

    func batchDeleteSessions(ids: [String]) async throws -> Int {
        let body = try JSONSerialization.data(withJSONObject: ["ids": ids])
        let r = try await send("api/tasks/batch-delete", method: "POST", body: body, as: BatchDeleteResponse.self)
        return r.deleted ?? ids.count
    }

    func truncateFrom(_ taskId: String) async -> Bool {
        struct Resp: Decodable { let ok: Bool?; let dropped_conversation: Bool? }
        guard let r = try? await send("api/tasks/\(taskId)/from", method: "DELETE", as: Resp.self) else { return false }
        return r.dropped_conversation == true
    }

    func getSessionsMeta() async throws -> SessionMeta {
        try await send("api/sessions/meta", as: SessionMeta.self)
    }

    @discardableResult
    func updateSessionMeta(_ payload: [String: Any]) async throws -> SessionMeta {
        let body = try JSONSerialization.data(withJSONObject: payload)
        let r = try await send("api/sessions/meta", method: "POST", body: body, as: SessionMetaMutationResponse.self)
        return r.meta ?? .empty
    }

    func searchSessions(query: String, limit: Int = 30) async throws -> [SearchResultItem] {
        let q = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "limit", value: "\(limit)")
        ]
        let r = try await send("api/search", queryItems: q, as: SearchResponse.self)
        return r.results
    }

    /// 导出会话为 Markdown 或 JSON 文件并写入临时目录供系统分享
    func exportSessionToTempFile(sessionId: String, format: String = "md", suggestedTitle: String) async throws -> URL {
        let q = [URLQueryItem(name: "format", value: format)]
        let (data, _) = try await sendRaw("api/export/\(sessionId)", queryItems: q)
        let ext = format == "json" ? "json" : "md"
        let cleanTitle = suggestedTitle
            .replacingOccurrences(of: #"[^\w\u4e00-\u9fff.-]+"#, with: "_", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        let base = cleanTitle.isEmpty ? sessionId : String(cleanTitle.prefix(40))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(base).\(ext)")
        try data.write(to: url, options: .atomic)
        return url
    }

    // MARK: - 运行态 / 配额 / 模型

    func runningTasks() async throws -> RunningSnapshot {
        try await send("api/running", as: RunningSnapshot.self)
    }

    func quota(force: Bool = false) async throws -> QuotaResponse {
        let q = force ? [URLQueryItem(name: "force", value: "1")] : nil
        return try await send("api/quota", queryItems: q, as: QuotaResponse.self)
    }

    func models(force: Bool = false) async throws -> [ModelInfo] {
        struct Resp: Decodable { let models: [ModelInfo] }
        let q = force ? [URLQueryItem(name: "force", value: "1")] : nil
        let r = try await send("api/models", queryItems: q, as: Resp.self)
        return r.models
    }

    // MARK: - 技能与社区市场

    func skills() async throws -> [Skill] {
        try await send("api/skills", as: [Skill].self)
    }

    func skillDetail(_ name: String) async throws -> SkillDetail {
        let safe = name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? name
        return try await send("api/skills/\(safe)", as: SkillDetail.self)
    }

    func installSkill(name: String? = nil, url: String? = nil, content: String? = nil) async throws -> SkillInstallResponse {
        var payload: [String: Any] = [:]
        if let name, !name.isEmpty { payload["name"] = name }
        if let url, !url.isEmpty { payload["url"] = url }
        if let content, !content.isEmpty { payload["content"] = content }
        let body = try JSONSerialization.data(withJSONObject: payload)
        return try await send("api/skills/install", method: "POST", body: body, as: SkillInstallResponse.self)
    }

    func skillsCatalog(force: Bool = false) async throws -> SkillCatalogResponse {
        let q = force ? [URLQueryItem(name: "force", value: "1")] : nil
        return try await send("api/skills/catalog", queryItems: q, as: SkillCatalogResponse.self)
    }

    func deleteSkill(_ name: String) async {
        let safe = name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? name
        _ = try? await send("api/skills/\(safe)", method: "DELETE", as: EmptyResponse.self)
    }

    // MARK: - 定时任务（Scheduled Cron Jobs）

    func jobs() async throws -> [ScheduledJob] {
        let r = try await send("api/jobs", as: JobsListResponse.self)
        return r.jobs
    }

    func upsertJob(
        id: String? = nil,
        name: String,
        cron: String,
        prompt: String,
        model: String?,
        enabled: Bool = true
    ) async throws -> ScheduledJob {
        var payload: [String: Any] = [
            "name": name,
            "cron": cron,
            "prompt": prompt,
            "enabled": enabled,
            "notify": true
        ]
        if let id, !id.isEmpty { payload["id"] = id }
        if let model, !model.isEmpty { payload["model"] = model }
        let body = try JSONSerialization.data(withJSONObject: payload)
        let r = try await send("api/jobs", method: "POST", body: body, as: JobMutationResponse.self)
        guard let job = r.job else { throw APIError.server(r.error ?? "保存定时任务失败") }
        return job
    }

    func runJob(_ id: String) async throws -> String {
        let r = try await send("api/jobs/\(id)/run", method: "POST", body: Data("{}".utf8), as: JobRunResponse.self)
        guard let tid = r.taskId else { throw APIError.server(r.error ?? "触发失败") }
        return tid
    }

    func toggleJob(_ id: String) async throws -> ScheduledJob {
        let r = try await send("api/jobs/\(id)/toggle", method: "POST", body: Data("{}".utf8), as: JobMutationResponse.self)
        guard let job = r.job else { throw APIError.server(r.error ?? "切换状态失败") }
        return job
    }

    func deleteJob(_ id: String) async throws {
        _ = try await send("api/jobs/\(id)", method: "DELETE", as: EmptyResponse.self)
    }

    // MARK: - 环境变量 / MCP 服务器 / Agent 记忆设定

    func envVars() async throws -> EnvVarsResponse {
        try await send("api/env", as: EnvVarsResponse.self)
    }

    func postEnv(_ payload: [String: Any]) async throws -> EnvVarsResponse {
        let body = try JSONSerialization.data(withJSONObject: payload)
        return try await send("api/env", method: "POST", body: body, as: EnvVarsResponse.self)
    }

    func deleteEnv(_ idOrKey: String) async throws -> EnvVarsResponse {
        let safe = idOrKey.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? idOrKey
        return try await send("api/env/\(safe)", method: "DELETE", as: EnvVarsResponse.self)
    }

    func mcpList() async throws -> MCPListResponse {
        try await send("api/mcp", as: MCPListResponse.self)
    }

    func upsertMCP(_ payload: [String: Any]) async throws -> MCPListResponse {
        let body = try JSONSerialization.data(withJSONObject: payload)
        return try await send("api/mcp", method: "POST", body: body, as: MCPListResponse.self)
    }

    func importMCPJSON(_ rawJSON: String) async throws -> MCPListResponse {
        let body = try JSONSerialization.data(withJSONObject: ["json": rawJSON])
        return try await send("api/mcp/import", method: "POST", body: body, as: MCPListResponse.self)
    }

    func toggleMCP(_ id: String) async throws -> MCPListResponse {
        let safe = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        return try await send("api/mcp/\(safe)/toggle", method: "POST", body: Data("{}".utf8), as: MCPListResponse.self)
    }

    func deleteMCP(_ id: String) async throws -> MCPListResponse {
        let safe = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        return try await send("api/mcp/\(safe)", method: "DELETE", as: MCPListResponse.self)
    }

    func probeMCP(_ id: String) async throws -> MCPProbeResponse {
        let safe = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        return try await send("api/mcp/\(safe)/test", method: "POST", body: Data("{}".utf8), timeout: 30, as: MCPProbeResponse.self)
    }

    func agentMemory() async throws -> AgentMemoryResponse {
        try await send("api/agent/memory", as: AgentMemoryResponse.self)
    }

    func saveAgentMemory(_ payload: [String: Any]) async throws -> AgentMemoryResponse {
        let body = try JSONSerialization.data(withJSONObject: payload)
        return try await send("api/agent/memory", method: "POST", body: body, as: AgentMemoryResponse.self)
    }

    func deleteAgentMemoryFile(_ name: String) async throws -> AgentMemoryResponse {
        let safe = name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? name
        return try await send("api/agent/memory/\(safe)", method: "DELETE", as: AgentMemoryResponse.self)
    }

    // MARK: - Antigravity 多账号管理

    func accounts(withQuota: Bool = true, force: Bool = false) async throws -> AccountsListResponse {
        var items = [URLQueryItem(name: "with_quota", value: withQuota ? "1" : "0")]
        if force { items.append(URLQueryItem(name: "force", value: "1")) }
        return try await send("api/accounts", queryItems: items, timeout: withQuota ? 30 : 12, as: AccountsListResponse.self)
    }

    func switchAccount(_ id: String) async throws -> AccountMutationResponse {
        let body = try JSONSerialization.data(withJSONObject: ["id": id])
        return try await send("api/accounts/switch", method: "POST", body: body, as: AccountMutationResponse.self)
    }

    func renameAccount(id: String, label: String) async throws -> AccountMutationResponse {
        let body = try JSONSerialization.data(withJSONObject: ["id": id, "label": label])
        return try await send("api/accounts/rename", method: "POST", body: body, as: AccountMutationResponse.self)
    }

    func deleteAccount(_ id: String) async throws -> AccountMutationResponse {
        let safe = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        return try await send("api/accounts/\(safe)", method: "DELETE", as: AccountMutationResponse.self)
    }

    func importAccountToken(_ tokenJSON: String, label: String? = nil, switchAfter: Bool = true) async throws -> AccountMutationResponse {
        var payload: [String: Any] = ["token_json": tokenJSON, "switch": switchAfter]
        if let l = label?.trimmingCharacters(in: .whitespacesAndNewlines), !l.isEmpty {
            payload["label"] = l
        }
        let body = try JSONSerialization.data(withJSONObject: payload)
        return try await send("api/accounts/import", method: "POST", body: body, timeout: 35, as: AccountMutationResponse.self)
    }

    func startOAuthLogin() async throws -> OAuthStartResponse {
        try await send("api/accounts/oauth/start", method: "POST", body: Data("{}".utf8), timeout: 20, as: OAuthStartResponse.self)
    }

    func finishOAuthLogin(sessionId: String, code: String, label: String? = nil, switchAfter: Bool = true) async throws -> AccountMutationResponse {
        var payload: [String: Any] = [
            "session_id": sessionId,
            "code": code,
            "switch": switchAfter
        ]
        if let l = label?.trimmingCharacters(in: .whitespacesAndNewlines), !l.isEmpty {
            payload["label"] = l
        }
        let body = try JSONSerialization.data(withJSONObject: payload)
        return try await send("api/accounts/oauth/finish", method: "POST", body: body, timeout: 35, as: AccountMutationResponse.self)
    }

    func cancelOAuthLogin(sessionId: String) async {
        guard let body = try? JSONSerialization.data(withJSONObject: ["session_id": sessionId]) else { return }
        _ = try? await send("api/accounts/oauth/cancel", method: "POST", body: body, as: EmptyResponse.self)
    }

    // MARK: - 上传（分片断点续传 + 实时字节进度 + 弱网自动重试 + 兼容单次流式与旧版 JSON 服务端）

    private final class UploadProgressDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var lastEmit: CFTimeInterval = 0
        private let onProgress: @Sendable (Int64, Int64) -> Void

        init(onProgress: @escaping @Sendable (Int64, Int64) -> Void) {
            self.onProgress = onProgress
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            didSendBodyData bytesSent: Int64,
            totalBytesSent: Int64,
            totalBytesExpectedToSend: Int64
        ) {
            let now = CACurrentMediaTime()
            let done = totalBytesExpectedToSend > 0 && totalBytesSent >= totalBytesExpectedToSend
            lock.lock()
            let shouldEmit = done || (now - lastEmit >= 0.065)
            if shouldEmit {
                lastEmit = now
            }
            lock.unlock()
            if shouldEmit {
                onProgress(totalBytesSent, totalBytesExpectedToSend)
            }
        }
    }

    private struct ChunkInitResponse: Decodable {
        let upload_id: String?
        let chunk_size: Int?
        let offset: Int64?
        let error: String?
    }

    private struct ChunkWriteResponse: Decodable {
        let ok: Bool?
        let offset: Int64?
        let size: Int64?
        let error: String?
    }

    private enum ChunkProtocolError: Error {
        case unsupportedEndpoint
        case offsetMismatch(Int64)
        case sessionExpired
    }

    private static func isRetryableUploadError(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        if let apiErr = error as? APIError {
            switch apiErr {
            case .unauthorized, .badPassword, .decoding:
                return false
            case .server(let msg):
                if msg.contains("超过") || msg.contains("最大支持") || msg.contains("内容为空") || msg.contains("缺少文件") {
                    return false
                }
                return msg.contains("中断") || msg.contains("超时") || msg.contains("502") || msg.contains("503") || msg.contains("504") || msg.contains("HTTP 5")
            }
        }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            switch ns.code {
            case NSURLErrorCancelled:
                return false
            case NSURLErrorTimedOut,
                 NSURLErrorCannotFindHost,
                 NSURLErrorCannotConnectToHost,
                 NSURLErrorNetworkConnectionLost,
                 NSURLErrorDNSLookupFailed,
                 NSURLErrorNotConnectedToInternet,
                 NSURLErrorDataNotAllowed,
                 NSURLErrorInternationalRoamingOff,
                 NSURLErrorCallIsActive,
                 NSURLErrorSecureConnectionFailed:
                return true
            default:
                return true
            }
        }
        return false
    }

    private static func readFileSlice(url: URL, offset: Int64, length: Int) throws -> Data {
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        try fh.seek(toOffset: UInt64(offset))
        return (try fh.read(upToCount: length)) ?? Data()
    }

    private func makeBinaryUploadRequest(name: String, timeout: TimeInterval = 180) -> URLRequest {
        var req = makeRequest(
            "api/upload",
            queryItems: [URLQueryItem(name: "name", value: name)],
            method: "POST",
            body: nil,
            timeout: timeout
        )
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let encodedName = name.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "upload.bin"
        req.setValue(encodedName, forHTTPHeaderField: "X-File-Name")
        return req
    }

    private func parseUploadResponse(data respData: Data, response resp: URLResponse) throws -> String {
        guard let http = resp as? HTTPURLResponse else { throw APIError.server("无响应") }
        if http.statusCode == 401 { throw APIError.unauthorized }
        if http.statusCode == 413 {
            let msg = (try? decoder.decode(ErrorBody.self, from: respData))?.error
            throw APIError.server(msg ?? "单文件超过服务器大小限制（最大 100MB）")
        }
        if http.statusCode >= 400 {
            let msg = (try? decoder.decode(ErrorBody.self, from: respData))?.error ?? "HTTP \(http.statusCode)"
            throw APIError.server(msg)
        }
        let r = try decoder.decode(UploadResponse.self, from: respData)
        guard let p = r.path else { throw APIError.server(r.error ?? "上传失败") }
        return p
    }

    private func uploadLegacyBase64(name: String, data: Data) async throws -> String {
        let b64 = data.base64EncodedString()
        let payload: [String: Any] = ["name": name, "data": "data:application/octet-stream;base64,\(b64)"]
        let body = try JSONSerialization.data(withJSONObject: payload)
        let req = makeRequest("api/upload", method: "POST", body: body, timeout: 120)
        let (respData, resp) = try await uploadSession.data(for: req)
        return try parseUploadResponse(data: respData, response: resp)
    }

    /// 统一上传入口：
    /// - >2MB 大文件优先走 2MB 分片断点续传（/api/upload/init + chunk + finish），单片断网自动重传最多 4 次零进度丢失；
    /// - 若服务端暂未启用分片接口（404）或小文件（<=2MB），自动无缝回退单次原生二进制流式上传 + 实时字节进度 + 弱网自动重试 3 次。
    func uploadWithProgress(
        name: String,
        data: Data,
        fileURL: URL?,
        onProgress: @escaping @Sendable (Int64, Int64) -> Void,
        onRetryHint: (@Sendable (String?) -> Void)? = nil
    ) async throws -> String {
        let totalSize: Int64
        if let url = fileURL {
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            totalSize = (attrs[.size] as? NSNumber)?.int64Value ?? Int64(data.count)
        } else {
            totalSize = Int64(data.count)
        }
        guard totalSize > 0 else {
            throw APIError.server("文件内容为空")
        }

        let chunkThreshold: Int64 = 2 * 1024 * 1024
        if totalSize > chunkThreshold {
            do {
                return try await uploadChunkedResumable(
                    name: name,
                    data: data,
                    fileURL: fileURL,
                    totalSize: totalSize,
                    onProgress: onProgress,
                    onRetryHint: onRetryHint
                )
            } catch ChunkProtocolError.unsupportedEndpoint {
                // 旧版或尚未重启的后端自动无缝回退到单次流式上传（仍保留实时进度条与自动重试）
                onRetryHint?(nil)
            }
        }

        return try await uploadSingleShotWithRetry(
            name: name,
            data: data,
            fileURL: fileURL,
            totalSize: totalSize,
            onProgress: onProgress,
            onRetryHint: onRetryHint
        )
    }

    private func uploadChunkedResumable(
        name: String,
        data: Data,
        fileURL: URL?,
        totalSize: Int64,
        onProgress: @escaping @Sendable (Int64, Int64) -> Void,
        onRetryHint: (@Sendable (String?) -> Void)?
    ) async throws -> String {
        let defaultChunkSize = 2 * 1024 * 1024
        var sessionResets = 0

        while true {
            try Task.checkCancellation()
            // 1. 初始化分片会话
            let initBody = try JSONSerialization.data(withJSONObject: [
                "name": name,
                "size": totalSize,
                "chunk_size": defaultChunkSize
            ])
            let initReq = makeRequest("api/upload/init", method: "POST", body: initBody, timeout: 30)
            let (initData, initResp) = try await uploadSession.data(for: initReq)
            guard let initHttp = initResp as? HTTPURLResponse else {
                throw APIError.server("初始化上传无响应")
            }
            if initHttp.statusCode == 401 { throw APIError.unauthorized }
            if initHttp.statusCode == 404 || initHttp.statusCode == 405 {
                throw ChunkProtocolError.unsupportedEndpoint
            }
            if initHttp.statusCode == 413 {
                let msg = (try? decoder.decode(ErrorBody.self, from: initData))?.error
                throw APIError.server(msg ?? "单文件超过服务器大小限制（最大 100MB）")
            }
            if initHttp.statusCode >= 400 {
                let msg = (try? decoder.decode(ErrorBody.self, from: initData))?.error ?? "HTTP \(initHttp.statusCode)"
                throw APIError.server(msg)
            }
            let initObj = try decoder.decode(ChunkInitResponse.self, from: initData)
            guard let uploadId = initObj.upload_id, !uploadId.isEmpty else {
                throw ChunkProtocolError.unsupportedEndpoint
            }
            let chunkSize = max(256 * 1024, initObj.chunk_size ?? defaultChunkSize)
            var offset: Int64 = max(0, initObj.offset ?? 0)
            onProgress(offset, totalSize)

            // 2. 逐片上传，单片独立重试最多 4 次，断网不丢已完成分片
            var needResetSession = false
            while offset < totalSize {
                try Task.checkCancellation()
                let sliceLen = Int(min(Int64(chunkSize), totalSize - offset))
                let sliceData: Data
                if let url = fileURL {
                    sliceData = try Self.readFileSlice(url: url, offset: offset, length: sliceLen)
                } else {
                    let startIdx = Int(offset)
                    sliceData = data.subdata(in: startIdx..<(startIdx + sliceLen))
                }
                guard !sliceData.isEmpty else {
                    throw APIError.server("读取本地文件分片失败")
                }

                let totalChunks = max(1, Int((totalSize + Int64(chunkSize) - 1) / Int64(chunkSize)))
                let currentChunkIdx = min(totalChunks, Int(offset / Int64(chunkSize)) + 1)

                var attempt = 0
                let maxChunkAttempts = 5
                var chunkAdvanced = false
                while attempt < maxChunkAttempts && !chunkAdvanced {
                    try Task.checkCancellation()
                    attempt += 1
                    var req = makeRequest(
                        "api/upload/chunk",
                        queryItems: [
                            URLQueryItem(name: "upload_id", value: uploadId),
                            URLQueryItem(name: "offset", value: "\(offset)")
                        ],
                        method: "POST",
                        body: nil,
                        timeout: 60
                    )
                    req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
                    let baseOffset = offset
                    let delegate = UploadProgressDelegate { sent, _ in
                        let clamped = min(totalSize, baseOffset + sent)
                        onProgress(clamped, totalSize)
                    }

                    do {
                        let (cData, cResp) = try await uploadSession.upload(for: req, from: sliceData, delegate: delegate)
                        guard let cHttp = cResp as? HTTPURLResponse else {
                            throw APIError.server("分片上传无响应")
                        }
                        if cHttp.statusCode == 401 { throw APIError.unauthorized }
                        if cHttp.statusCode == 404 {
                            throw ChunkProtocolError.sessionExpired
                        }
                        if cHttp.statusCode == 409 {
                            let parsed = try? decoder.decode(ChunkWriteResponse.self, from: cData)
                            if let srvOff = parsed?.offset, srvOff >= 0 && srvOff <= totalSize {
                                offset = srvOff
                                onProgress(offset, totalSize)
                                chunkAdvanced = true
                                onRetryHint?(nil)
                                break
                            }
                            throw ChunkProtocolError.sessionExpired
                        }
                        if cHttp.statusCode >= 400 {
                            let msg = (try? decoder.decode(ErrorBody.self, from: cData))?.error ?? "HTTP \(cHttp.statusCode)"
                            throw APIError.server(msg)
                        }
                        let parsed = try? decoder.decode(ChunkWriteResponse.self, from: cData)
                        offset = min(totalSize, max(offset + Int64(sliceData.count), parsed?.offset ?? (offset + Int64(sliceData.count))))
                        onProgress(offset, totalSize)
                        onRetryHint?(nil)
                        chunkAdvanced = true
                    } catch ChunkProtocolError.sessionExpired {
                        needResetSession = true
                        break
                    } catch {
                        if attempt < maxChunkAttempts && Self.isRetryableUploadError(error) {
                            let delays: [UInt64] = [800_000_000, 1_600_000_000, 3_000_000_000, 5_000_000_000]
                            let ns = delays[min(attempt - 1, delays.count - 1)]
                            onRetryHint?("网络波动，正在自动续传第 \(currentChunkIdx)/\(totalChunks) 分片（第 \(attempt) 次重试）…")
                            try await Task.sleep(nanoseconds: ns)
                            continue
                        }
                        throw error
                    }
                }

                if needResetSession {
                    break
                }
            }

            if needResetSession {
                sessionResets += 1
                if sessionResets <= 1 {
                    onRetryHint?("上传会话已重建，正在重新传输…")
                    continue
                }
                throw APIError.server("上传会话已过期，请重试")
            }

            // 3. 合并落盘（最多重试 2 次防网络闪断）
            onRetryHint?("分片已传完，正在校验合并…")
            let finBody = try JSONSerialization.data(withJSONObject: ["upload_id": uploadId])
            var finAttempt = 0
            while true {
                try Task.checkCancellation()
                finAttempt += 1
                let finReq = makeRequest("api/upload/finish", method: "POST", body: finBody, timeout: 60)
                do {
                    let (fData, fResp) = try await uploadSession.data(for: finReq)
                    onProgress(totalSize, totalSize)
                    onRetryHint?(nil)
                    return try parseUploadResponse(data: fData, response: fResp)
                } catch {
                    if finAttempt < 3 && Self.isRetryableUploadError(error) {
                        try await Task.sleep(nanoseconds: 1_000_000_000)
                        continue
                    }
                    throw error
                }
            }
        }
    }

    private func uploadSingleShotWithRetry(
        name: String,
        data: Data,
        fileURL: URL?,
        totalSize: Int64,
        onProgress: @escaping @Sendable (Int64, Int64) -> Void,
        onRetryHint: (@Sendable (String?) -> Void)?
    ) async throws -> String {
        let maxAttempts = 3
        var attempt = 0
        while true {
            try Task.checkCancellation()
            attempt += 1
            let req = makeBinaryUploadRequest(name: name, timeout: 180)
            let delegate = UploadProgressDelegate { sent, expected in
                let exp = expected > 0 ? expected : totalSize
                onProgress(min(exp, sent), exp)
            }
            do {
                let (respData, resp): (Data, URLResponse)
                if let url = fileURL {
                    (respData, resp) = try await uploadSession.upload(for: req, fromFile: url, delegate: delegate)
                } else {
                    (respData, resp) = try await uploadSession.upload(for: req, from: data, delegate: delegate)
                }
                onProgress(totalSize, totalSize)
                onRetryHint?(nil)
                return try parseUploadResponse(data: respData, response: resp)
            } catch APIError.server(let msg) where msg.lowercased().contains("bad json") {
                if totalSize > 20 * 1024 * 1024 {
                    throw APIError.server("当前服务端版本较旧，单文件限 20MB，请升级服务端")
                }
                let raw = try fileURL.map { try Data(contentsOf: $0) } ?? data
                return try await uploadLegacyBase64(name: name, data: raw)
            } catch {
                if attempt < maxAttempts && Self.isRetryableUploadError(error) {
                    let ns: UInt64 = attempt == 1 ? 1_000_000_000 : 2_500_000_000
                    onRetryHint?("网络波动，正在自动重试（第 \(attempt)/\(maxAttempts - 1) 次）…")
                    onProgress(0, totalSize)
                    try await Task.sleep(nanoseconds: ns)
                    continue
                }
                throw error
            }
        }
    }

    func upload(name: String, data: Data) async throws -> String {
        try await uploadWithProgress(name: name, data: data, fileURL: nil, onProgress: { _, _ in })
    }

    func uploadFile(name: String, fileURL: URL) async throws -> String {
        try await uploadWithProgress(name: name, data: Data(), fileURL: fileURL, onProgress: { _, _ in })
    }

    // MARK: - 图片（统一走有界 ImageCache）

    /// 规范化 Markdown / 附件图片目标：剥离首尾空白、尖括号、可选标题及本地 file:// URI 前缀
    static func normalizeImageTarget(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("<"), s.hasSuffix(">"), s.count >= 2 {
            s = String(s.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        } else if let quoteRange = s.range(of: #" (?:"[^"]*"|'[^']*')$"#, options: .regularExpression) {
            s = String(s[..<quoteRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let low = s.lowercased()
        if low.hasPrefix("file://") {
            if let url = URL(string: s), url.isFileURL,
               (url.host == nil || url.host == "" || url.host?.lowercased() == "localhost"),
               !url.path.isEmpty {
                return url.path
            }
            if low.hasPrefix("file:///") {
                var tail = String(s.dropFirst("file://".count))
                if let cut = tail.firstIndex(where: { $0 == "#" || $0 == "?" }) {
                    tail = String(tail[..<cut])
                }
                return tail.removingPercentEncoding ?? tail
            }
            if low.hasPrefix("file://localhost/") {
                var tail = String(s.dropFirst("file://localhost".count))
                if let cut = tail.firstIndex(where: { $0 == "#" || $0 == "?" }) {
                    tail = String(tail[..<cut])
                }
                return tail.removingPercentEncoding ?? tail
            }
        }
        return s
    }

    /// 解析 http(s):// 远端图片 URL（兼容含未编码非 ASCII 字符的地址）
    static func remoteHTTPURL(from raw: String) -> URL? {
        let low = raw.lowercased()
        guard low.hasPrefix("https://") || low.hasPrefix("http://") else { return nil }
        if let u = URL(string: raw), u.host != nil { return u }
        var allowed = CharacterSet.urlQueryAllowed
        allowed.formUnion(.urlPathAllowed)
        allowed.insert(charactersIn: ":/?#[]@!$&'()*+,;=%")
        if let encoded = raw.addingPercentEncoding(withAllowedCharacters: allowed),
           let u = URL(string: encoded), u.host != nil {
            return u
        }
        return nil
    }

    private func isSameOriginAsBase(_ url: URL) -> Bool {
        guard let s1 = url.scheme?.lowercased(),
              let s2 = baseURL.scheme?.lowercased(),
              s1 == s2,
              let h1 = url.host?.lowercased(),
              let h2 = baseURL.host?.lowercased(),
              h1 == h2 else {
            return false
        }
        let p1 = url.port ?? (s1 == "https" ? 443 : 80)
        let p2 = baseURL.port ?? (s2 == "https" ? 443 : 80)
        return p1 == p2
    }

    func imageURL(path: String, width: Int = 0) -> URL? {
        let normalized = Self.normalizeImageTarget(path)
        guard !normalized.isEmpty else { return nil }
        if let remote = Self.remoteHTTPURL(from: normalized) {
            return remote
        }
        var comp = URLComponents(url: baseURL.appendingPathComponent("api/file"), resolvingAgainstBaseURL: false)
        var items = [URLQueryItem(name: "path", value: normalized)]
        if width > 0 { items.append(URLQueryItem(name: "w", value: "\(width)")) }
        comp?.queryItems = items
        return comp?.url
    }

    func taskFileURL(taskId: String, name: String, width: Int = 0) -> URL? {
        var comp = URLComponents(url: baseURL.appendingPathComponent("api/file"), resolvingAgainstBaseURL: false)
        var items = [
            URLQueryItem(name: "id", value: taskId),
            URLQueryItem(name: "name", value: name)
        ]
        if width > 0 { items.append(URLQueryItem(name: "w", value: "\(width)")) }
        comp?.queryItems = items
        return comp?.url
    }

    func loadTaskImage(taskId: String, name: String, width: Int = 0) async -> UIImage? {
        let cacheKey = "\(baseURLString)|\(taskId)/\(name)/\(width)"
        if let hit = ImageCache.shared.get(key: cacheKey) { return hit }
        if let disk = ImageCache.shared.loadFromDisk(key: cacheKey) {
            ImageCache.shared.set(disk, forKey: cacheKey)
            return disk
        }
        guard let url = taskFileURL(taskId: taskId, name: name, width: width) else { return nil }
        var req = URLRequest(url: url)
        if let t = token { req.setValue("Bearer \(t)", forHTTPHeaderField: "Authorization") }
        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse, http.statusCode == 200,
              let img = UIImage(data: data) else { return nil }
        ImageCache.shared.set(img, forKey: cacheKey)
        ImageCache.shared.saveToDisk(data, forKey: cacheKey)
        return img
    }

    func loadImage(path: String, width: Int = 0) async -> UIImage? {
        let normalized = Self.normalizeImageTarget(path)
        guard !normalized.isEmpty else { return nil }
        let remoteURL = Self.remoteHTTPURL(from: normalized)
        let cacheKey = remoteURL != nil
            ? "url|\(remoteURL!.absoluteString)|\(width)"
            : "\(baseURLString)|\(normalized)|\(width)"
        let downsamplePx: CGFloat? = (remoteURL != nil && width > 0) ? CGFloat(max(width * 2, 1200)) : nil
        if let hit = ImageCache.shared.get(key: cacheKey) { return hit }
        if let disk = ImageCache.shared.loadFromDisk(key: cacheKey, maxPixelSize: downsamplePx) {
            ImageCache.shared.set(disk, forKey: cacheKey)
            return disk
        }
        guard let url = remoteURL ?? imageURL(path: normalized, width: width) else { return nil }
        var req = URLRequest(url: url)
        // 仅对本服务 /api/file 或同源地址附带鉴权头，避免向第三方外链泄露 Bearer Token
        if (remoteURL == nil || isSameOriginAsBase(url)), let t = token, !t.isEmpty {
            req.setValue("Bearer \(t)", forHTTPHeaderField: "Authorization")
        }
        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return nil }
        let img: UIImage?
        if let px = downsamplePx {
            img = ImageCache.decodeDownsampled(data: data, maxPixelSize: px)
        } else {
            img = UIImage(data: data)
        }
        guard let img else { return nil }
        ImageCache.shared.set(img, forKey: cacheKey)
        ImageCache.shared.saveToDisk(data, forKey: cacheKey)
        return img
    }

    // MARK: - SSE

    func stream(
        taskId: String,
        from: Int = 0,
        onActivity: @escaping @MainActor () -> Void = {},
        onDataLine: @escaping @MainActor () -> Void = {},
        onEvent: @escaping @MainActor (ChatEvent) -> Void,
        onClose: @escaping @MainActor () async -> Void
    ) -> Task<Void, Never>? {
        guard var comp = URLComponents(url: baseURL.appendingPathComponent("api/stream/\(taskId)"), resolvingAgainstBaseURL: false) else { return nil }
        var items: [URLQueryItem] = []
        if let t = token { items.append(URLQueryItem(name: "token", value: t)) }
        if from > 0 { items.append(URLQueryItem(name: "from", value: "\(from)")) }
        if !items.isEmpty { comp.queryItems = items }
        guard let url = comp.url else { return nil }

        var req = URLRequest(url: url)
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        req.cachePolicy = .reloadIgnoringLocalCacheData

        return Task { [weak self] in
            guard let self else { return }
            do {
                let (bytes, resp) = try await self.streamSession.bytes(for: req)
                guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
                    if !Task.isCancelled { await onClose() }
                    return
                }
                let lineDecoder = JSONDecoder()
                for try await line in bytes.lines {
                    if Task.isCancelled { return }
                    await onActivity()
                    guard line.hasPrefix("data:") else { continue }
                    await onDataLine()
                    let json = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                    guard let data = json.data(using: .utf8) else { continue }
                    if let ev = try? lineDecoder.decode(ChatEvent.self, from: data) {
                        await onEvent(ev)
                        if ev.type == "end" { break }
                    }
                }
            } catch {
                // 网络中断或取消，由上层退避重连与回放自愈
            }
            if !Task.isCancelled {
                await onClose()
            }
        }
    }

    // MARK: - VPS 工作区文件管理 & 远程终端（v2.8.0）

    func fsList(path: String? = nil, query: String? = nil) async throws -> FSListResponse {
        var q: [URLQueryItem] = []
        if let path, !path.isEmpty {
            q.append(URLQueryItem(name: "path", value: path))
        }
        if let query, !query.isEmpty {
            q.append(URLQueryItem(name: "q", value: query))
        }
        return try await send("api/fs/list", queryItems: q.isEmpty ? nil : q, timeout: 15, as: FSListResponse.self)
    }

    func fsRead(path: String) async throws -> FSReadResponse {
        return try await send(
            "api/fs/read",
            queryItems: [URLQueryItem(name: "path", value: path)],
            timeout: 20,
            as: FSReadResponse.self
        )
    }

    func fsWrite(path: String, content: String, createOnly: Bool = false) async throws -> FSWriteResponse {
        var payload: [String: Any] = ["path": path, "content": content]
        if createOnly { payload["create_only"] = true }
        let body = try JSONSerialization.data(withJSONObject: payload)
        return try await send("api/fs/write", method: "POST", body: body, timeout: 25, as: FSWriteResponse.self)
    }

    func fsMkdir(path: String) async throws -> FSWriteResponse {
        let body = try JSONSerialization.data(withJSONObject: ["path": path])
        return try await send("api/fs/mkdir", method: "POST", body: body, timeout: 15, as: FSWriteResponse.self)
    }

    func fsDelete(path: String) async throws -> EmptyResponse {
        let body = try JSONSerialization.data(withJSONObject: ["path": path])
        return try await send("api/fs/delete", method: "POST", body: body, timeout: 20, as: EmptyResponse.self)
    }

    func fsSearch(query: String, root: String? = nil) async throws -> [FSSearchHit] {
        var items = [URLQueryItem(name: "q", value: query)]
        if let root, !root.isEmpty {
            items.append(URLQueryItem(name: "root", value: root))
        }
        let r = try await send("api/fs/search", queryItems: items, timeout: 10, as: FSSearchResponse.self)
        return r.items ?? []
    }

    /// 流式下载远端文件至临时磁盘文件（零整文件内存缓冲，安全支持百兆大文件）
    func downloadRemoteFile(path: String) async throws -> URL {
        let normalized = Self.normalizeImageTarget(path)
        let isRemote = Self.remoteHTTPURL(from: normalized) != nil
        guard let url = imageURL(path: normalized, width: 0) else {
            throw APIError.server("无效文件路径")
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 180
        if (!isRemote || isSameOriginAsBase(url)), let t = token, !t.isEmpty {
            req.setValue("Bearer \(t)", forHTTPHeaderField: "Authorization")
        }
        let (tempURL, resp) = try await uploadSession.download(for: req)
        let fm = FileManager.default
        guard let http = resp as? HTTPURLResponse else {
            try? fm.removeItem(at: tempURL)
            throw APIError.server("无响应")
        }
        if http.statusCode == 401 {
            try? fm.removeItem(at: tempURL)
            throw APIError.unauthorized
        }
        if http.statusCode >= 400 {
            let errData = (try? Data(contentsOf: tempURL)) ?? Data()
            try? fm.removeItem(at: tempURL)
            let msg = (try? decoder.decode(ErrorBody.self, from: errData))?.error ?? "HTTP \(http.statusCode)"
            throw APIError.server(msg)
        }
        let name = (path as NSString).lastPathComponent.isEmpty ? "download.bin" : (path as NSString).lastPathComponent
        let dest = fm.temporaryDirectory
            .appendingPathComponent("agy_dl_\(UUID().uuidString.prefix(6))_\(name)")
        try? fm.removeItem(at: dest)
        try fm.moveItem(at: tempURL, to: dest)
        return dest
    }

    func terminalExec(cmd: String, cwd: String? = nil, timeout: Int = 30) async throws -> TerminalExecResponse {
        var payload: [String: Any] = ["cmd": cmd, "timeout": timeout]
        if let cwd, !cwd.isEmpty { payload["cwd"] = cwd }
        let body = try JSONSerialization.data(withJSONObject: payload)
        return try await send(
            "api/terminal/exec",
            method: "POST",
            body: body,
            timeout: TimeInterval(timeout + 10),
            as: TerminalExecResponse.self
        )
    }

    // MARK: - 通用 JSON 鉴权请求（供备用 OpenAI 模型管理与 YouTube Music 会员曲库使用）

    var authHeaders: [String: String] {
        guard let t = token, !t.isEmpty else { return [:] }
        return ["Authorization": "Bearer \(t)"]
    }

    func ytmStreamURL(videoId: String) -> String {
        var comp = URLComponents(url: baseURL.appendingPathComponent("api/music/ytm/stream"), resolvingAgainstBaseURL: false)
        comp?.queryItems = [URLQueryItem(name: "video_id", value: videoId)]
        return comp?.url?.absoluteString ?? "\(baseURLString)/api/music/ytm/stream?video_id=\(videoId)"
    }

    func requestJSONObject(
        _ path: String,
        method: String = "GET",
        queryItems: [URLQueryItem]? = nil,
        jsonBody: [String: Any]? = nil,
        timeout: TimeInterval = 25
    ) async throws -> [String: Any] {
        var comp = URLComponents(url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)
        if let queryItems, !queryItems.isEmpty {
            comp?.queryItems = queryItems
        }
        guard let url = comp?.url else {
            throw APIError.server("无效请求地址")
        }
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = method
        if let t = token, !t.isEmpty {
            req.setValue("Bearer \(t)", forHTTPHeaderField: "Authorization")
        }
        if let jsonBody {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: jsonBody)
        }
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw APIError.server("无网络响应")
        }
        if http.statusCode == 401 {
            throw APIError.unauthorized
        }
        let parsed = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        if http.statusCode >= 400 {
            let msg = (parsed["error"] as? String) ?? "HTTP \(http.statusCode)"
            throw APIError.server(msg)
        }
        return parsed
    }
}
