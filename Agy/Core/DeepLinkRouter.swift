import Foundation

/// 统一 DeepLink 路由器：处理小组件、灵动岛、Siri 快捷指令与外部 URL Scheme（antigravity:// / agy://）
@MainActor
final class DeepLinkRouter: ObservableObject {
    static let shared = DeepLinkRouter()

    enum Route: Equatable {
        case open
        case newChat(prompt: String?, autoSend: Bool)
        case session(id: String)
        case voice
        case voiceSettings
        case jobs
        case skills
        case mcp
        case env
        case memory
        case quota
        case music
        case importFile(URL)
    }

    @Published var pending: Route?

    private init() {}

    func enqueue(_ route: Route) {
        pending = route
    }

    func consume() -> Route? {
        defer { pending = nil }
        return pending
    }

    /// 解析如下链接格式：
    /// - antigravity://session/<id>
    /// - antigravity://new?prompt=xxx&autosend=1
    /// - antigravity://voice
    /// - antigravity://jobs
    /// - antigravity://skills
    /// - antigravity://quota
    func handle(url: URL) {
        if url.isFileURL {
            enqueue(.importFile(url))
            return
        }
        guard let comp = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return }
        let host = (comp.host ?? "").lowercased()
        let parts = comp.path.split(separator: "/").map(String.init)
        let query = Dictionary(uniqueKeysWithValues: (comp.queryItems ?? []).map { ($0.name.lowercased(), $0.value ?? "") })

        if let sid = query["session"], !sid.isEmpty {
            enqueue(.session(id: sid))
            return
        }

        switch host {
        case "session":
            if let sid = parts.first, !sid.isEmpty {
                enqueue(.session(id: sid))
            } else {
                enqueue(.open)
            }
        case "new", "ask":
            let prompt = query["prompt"]
            let auto = query["autosend"] == "1" || query["autosend"] == "true"
            enqueue(.newChat(prompt: prompt?.isEmpty == true ? nil : prompt, autoSend: auto))
        case "voice":
            enqueue(.voice)
        case "voice-settings", "tts", "stt":
            enqueue(.voiceSettings)
        case "jobs":
            enqueue(.jobs)
        case "skills":
            enqueue(.skills)
        case "mcp":
            enqueue(.mcp)
        case "env":
            enqueue(.env)
        case "memory", "soul":
            enqueue(.memory)
        case "quota":
            enqueue(.quota)
        case "music", "player":
            enqueue(.music)
        default:
            if let prompt = query["prompt"], !prompt.isEmpty {
                let auto = query["autosend"] == "1" || query["autosend"] == "true"
                enqueue(.newChat(prompt: prompt, autoSend: auto))
            } else {
                enqueue(.open)
            }
        }
    }
}
