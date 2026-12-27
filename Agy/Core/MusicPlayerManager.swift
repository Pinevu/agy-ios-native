import Foundation
import AVFoundation
import MediaPlayer
import UIKit

enum VoiceAudioSource: String, Hashable {
    case realtimeVoice
    case speechRecording
    case speechTTS
    case voiceprintGate

    var usesMicrophone: Bool {
        switch self {
        case .realtimeVoice, .speechRecording, .voiceprintGate:
            return true
        case .speechTTS:
            return false
        }
    }
}

/// YouTube Music 风格内置音乐播放管理器
/// 底层采用原生 AVFoundation (AVPlayer) + MediaPlayer (锁屏/控制中心/灵动岛/耳机线控)，零第三方音频库依赖
@MainActor
final class MusicPlayerManager: ObservableObject {
    static let shared = MusicPlayerManager()

    // MARK: - 播放状态

    @Published var currentTrack: MusicTrack?
    @Published var queue: [MusicTrack] = []
    @Published var currentIndex: Int = 0
    @Published var isPlaying: Bool = false
    @Published var isBuffering: Bool = false
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0
    @Published var bufferedTime: Double = 0
    @Published var repeatMode: MusicRepeatMode = .all
    @Published var isShuffled: Bool = false
    @Published var playbackError: String?
    @Published var isFullPlayerPresented: Bool = false

    /// 语音共存模式：开启后切换至实时语音/听写时保留低音量背景音乐不断播；关闭时语音期间暂避并在结束或切回播放器时自动从原进度续播
    @Published var allowVoiceCoexistence: Bool = true {
        didSet {
            UserDefaults.standard.set(allowVoiceCoexistence, forKey: kVoiceCoexistenceKey)
            if !activeVoiceSources.isEmpty {
                if allowVoiceCoexistence {
                    resumeInCoexistenceIfNeeded(targetVolume: voiceBGMVolume)
                } else if activeVoiceSources.contains(where: \.usesMicrophone), (isPlaying || isBuffering) {
                    suspendForVoiceKeepingSnapshot()
                }
            }
        }
    }
    /// 语音通话背景音乐音量（方案 2 边聊边听默认 22%，支持在界面或实时语音里口头调大调小）
    @Published var voiceBGMVolume: Float = 0.22 {
        didSet {
            let clamped = max(0.05, min(0.85, voiceBGMVolume))
            if abs(clamped - voiceBGMVolume) > 0.001 {
                voiceBGMVolume = clamped
                return
            }
            UserDefaults.standard.set(Double(clamped), forKey: kVoiceBGMVolumeKey)
            if isDuckedForVoice, !activeVoiceSources.isEmpty {
                applyCoexistenceVolume(immediate: true)
            }
        }
    }
    /// 当前是否正处于语音暂避（结束或切回播放器会自动续播）
    @Published private(set) var isSuspendedByVoice: Bool = false
    /// 当前是否正处于与语音低音量共存混音态
    @Published private(set) var isDuckedForVoice: Bool = false
    /// 供外部语音组件判断当前是否需要保留 AVAudioSession 激活态
    var hasPendingVoiceResume: Bool {
        voiceSuspensionSnapshot?.wasPlaying == true
    }

    var isAudioSessionNeeded: Bool {
        isPlaying || isBuffering || isDuckedForVoice || hasPendingVoiceResume
    }

    // MARK: - 歌词状态

    @Published var lyricsState: MusicLyricsState = .idle
    @Published var activeLyricIndex: Int? = nil

    // MARK: - 发现页、YouTube Music 会员、多渠道、自建服务器、搜索、歌单、收藏与历史

    @Published var ytmStatus = YTMStatusInfo()
    @Published var ytmMoods: [YTMHomeMood] = []
    @Published var ytmShelves: [YTMHomeShelf] = []
    @Published var selectedYTMMoodParams: String = ""
    @Published var isLoadingYTMMood: Bool = false
    @Published var ytmLikedSongs: [MusicTrack] = []
    @Published var ytmLibraryPlaylists: [MusicPlaylist] = []
    @Published var ytmHistory: [MusicTrack] = []
    @Published var isLoadingYTMLibrary: Bool = false

    @Published var selfHostedServers: [SelfHostedMusicServer] = []
    @Published var onlineChannels: MusicOnlineChannelsConfig = MusicOnlineChannelsConfig()
    @Published var selfHostedQuickPicks: [MusicTrack] = []
    @Published var selfHostedPlaylists: [MusicPlaylist] = []
    @Published var radioStations: [MusicTrack] = []

    @Published var quickPicks: [MusicTrack] = []
    @Published var featuredPlaylists: [MusicPlaylist] = []
    @Published var audiusPlaylists: [MusicPlaylist] = []
    @Published var deezerPlaylists: [MusicPlaylist] = []
    @Published var isLoadingHome: Bool = false
    @Published var homeError: String?

    var enabledSelfHostedServers: [SelfHostedMusicServer] {
        selfHostedServers.filter(\.isEnabled)
    }

    @Published var searchQuery: String = ""
    @Published var searchFilter: MusicSearchFilter = .all
    @Published var searchResults: [MusicTrack] = []
    @Published var isSearching: Bool = false
    @Published var searchError: String?
    @Published var recentSearches: [String] = []

    @Published var history: [MusicHistoryEntry] = []
    @Published var likedTracks: [MusicTrack] = []
    @Published var customPlaylists: [MusicPlaylist] = []

    // MARK: - 内部播放器与缓存

    private var player: AVPlayer?
    private var timeObserver: Any?
    private var itemStatusObs: NSKeyValueObservation?
    private var timeControlStatusObs: NSKeyValueObservation?
    private var endObserver: NSObjectProtocol?
    private var failObserver: NSObjectProtocol?
    private var interruptionObserver: NSObjectProtocol?
    private var routeChangeObserver: NSObjectProtocol?

    private var isScrubbing: Bool = false
    private var lyricsTask: Task<Void, Never>?
    private var artworkTask: Task<Void, Never>?
    private var searchTask: Task<Void, Never>?
    private var previewUpgradeTask: Task<Void, Never>?
    private var lastYTMStatusCheckAt: Date = .distantPast
    private var lastYTMStatusBaseURL: String = ""
    private var lyricsCache: [String: MusicLyricsState] = [:]
    private var playlistTracksCache: [String: [MusicTrack]] = [:]
    private var currentNowPlayingArtwork: MPMediaItemArtwork?

    private struct VoiceSuspensionSnapshot {
        let trackId: String
        let position: Double
        let wasPlaying: Bool
    }
    private var activeVoiceSources: Set<VoiceAudioSource> = []
    private var voiceSuspensionSnapshot: VoiceSuspensionSnapshot?
    private var coexistenceNudgeTask: Task<Void, Never>?
    private var speechDeepDuckReleaseTask: Task<Void, Never>?
    private var isDeepDuckedForSpeech: Bool = false
    private var isEchoProbeDucked: Bool = false
    private var isForegroundCoexistenceVolume: Bool = false
    private var currentVoiceUsesBuiltInSpeaker: Bool = true
    private static let speechDeepDuckVolume: Float = 0.005
    private static let foregroundCoexistenceVolume: Float = 0.45

    /// 区分外放免提与耳机/蓝牙的声学混音曲线：
    /// - 耳机/AirPods 无扬声器串麦，直接采用用户设定的全额 voiceBGMVolume；
    /// - 外放免提/车载公放下保持全量程（5%–85%）单调可感知曲线（0.025–0.32），杜绝 48% 以上锁死无体感变化；
    ///   真正开口/探测瞬间仍深压至 0.005（-46 dB）防止回声误触发。
    private func effectiveCoexistenceVolume(foreground: Bool = false) -> Float {
        if foreground {
            return currentVoiceUsesBuiltInSpeaker
                ? max(0.03, min(0.36, voiceBGMVolume * 0.45))
                : Self.foregroundCoexistenceVolume
        }
        guard currentVoiceUsesBuiltInSpeaker else {
            return voiceBGMVolume
        }
        let norm = max(0.0, min(1.0, (voiceBGMVolume - 0.05) / 0.80))
        return max(0.025, min(0.32, 0.025 + powf(norm, 1.35) * 0.295))
    }

    private func applyCoexistenceVolume(immediate: Bool = true, foreground: Bool? = nil) {
        if let fg = foreground {
            isForegroundCoexistenceVolume = fg
        }
        guard let p = player else {
            syncSpeakerGateMusicState()
            return
        }
        if !isDuckedForVoice || activeVoiceSources.isEmpty {
            isForegroundCoexistenceVolume = false
            p.volume = 1.0
            syncSpeakerGateMusicState()
            return
        }
        if (isDeepDuckedForSpeech || isEchoProbeDucked) && currentVoiceUsesBuiltInSpeaker {
            p.volume = Self.speechDeepDuckVolume
        } else {
            p.volume = effectiveCoexistenceVolume(foreground: isForegroundCoexistenceVolume)
        }
        _ = immediate
        syncSpeakerGateMusicState()
    }

    /// 同步通知端侧声纹门禁与实时语音音频管线当前是否存在外放共存背景音乐及其真实输出音量
    private func syncSpeakerGateMusicState() {
        let playingInVoice = (isPlaying || isBuffering) && isDuckedForVoice && !activeVoiceSources.isEmpty
        let appliedVol: Float = playingInVoice
            ? (player?.volume ?? effectiveCoexistenceVolume(foreground: isForegroundCoexistenceVolume))
            : 0
        SpeakerVerificationManager.shared.realtimeGate.setBackgroundMusicCoexistence(
            active: playingInVoice,
            onBuiltInSpeaker: currentVoiceUsesBuiltInSpeaker
        )
        RealtimeVoiceManager.shared.updateBackgroundMusicPlaybackState(
            playing: playingInVoice,
            effectiveVolume: appliedVol,
            onOpenAirSpeaker: currentVoiceUsesBuiltInSpeaker
        )
    }

    /// 供实时语音在检测到外接耳机/蓝牙或切回外放时同步更新声学路由
    func updateVoiceAudioRoute(isBuiltInSpeaker: Bool) {
        currentVoiceUsesBuiltInSpeaker = isBuiltInSpeaker
        if !isBuiltInSpeaker {
            speechDeepDuckReleaseTask?.cancel()
            speechDeepDuckReleaseTask = nil
            isDeepDuckedForSpeech = false
            isEchoProbeDucked = false
        }
        if isDuckedForVoice && !activeVoiceSources.isEmpty {
            applyCoexistenceVolume(immediate: true)
        } else {
            syncSpeakerGateMusicState()
        }
    }

    /// 端侧音乐回声门控瞬时探测压音（Duck-Probe）：
    /// - 收到公放突增声响时立刻压低至 0.005（-46 dB）供麦克风端在 90~120ms 内证伪是否为扬声器音乐回声；
    /// - 证伪后快速平滑回升（~240ms），若确认为真人开口则无缝衔接到讲话深压态。
    func setVoiceMusicEchoProbeDuck(_ active: Bool) {
        guard currentVoiceUsesBuiltInSpeaker, isDuckedForVoice, !activeVoiceSources.isEmpty else {
            isEchoProbeDucked = false
            return
        }
        if active {
            speechDeepDuckReleaseTask?.cancel()
            speechDeepDuckReleaseTask = nil
            isEchoProbeDucked = true
            player?.volume = Self.speechDeepDuckVolume
        } else {
            guard isEchoProbeDucked else { return }
            isEchoProbeDucked = false
            guard !isDeepDuckedForSpeech else { return }
            speechDeepDuckReleaseTask?.cancel()
            speechDeepDuckReleaseTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 120_000_000)
                guard let self, !Task.isCancelled, !self.isEchoProbeDucked, !self.isDeepDuckedForSpeech else { return }
                guard self.isDuckedForVoice, !self.activeVoiceSources.isEmpty, let p = self.player else { return }
                let startVol = p.volume
                let targetVol = self.effectiveCoexistenceVolume(foreground: self.isForegroundCoexistenceVolume)
                let steps = 4
                for i in 1...steps {
                    try? await Task.sleep(nanoseconds: 50_000_000)
                    guard !Task.isCancelled, !self.isEchoProbeDucked, !self.isDeepDuckedForSpeech, self.isDuckedForVoice else { return }
                    let frac = Float(i) / Float(steps)
                    p.volume = startVol + (targetVol - startVol) * frac
                }
                self.syncSpeakerGateMusicState()
            }
        }
    }

    /// 开口即深压、说完缓回升：外放共存态下用户开口或 AI 播报时瞬时将背景乐压低至 0.005（-46 dB），
    /// 让 0.30~0.65s 声纹提取窗口与远场拾音拿到近乎纯净的人声，说完 1.1s 后平滑回升。
    func setVoiceSpeechDeepDuck(_ active: Bool) {
        guard currentVoiceUsesBuiltInSpeaker, isDuckedForVoice, !activeVoiceSources.isEmpty else {
            if !active {
                speechDeepDuckReleaseTask?.cancel()
                speechDeepDuckReleaseTask = nil
                isDeepDuckedForSpeech = false
            }
            return
        }
        if active {
            speechDeepDuckReleaseTask?.cancel()
            speechDeepDuckReleaseTask = nil
            isDeepDuckedForSpeech = true
            player?.volume = Self.speechDeepDuckVolume
        } else {
            guard isDeepDuckedForSpeech else { return }
            speechDeepDuckReleaseTask?.cancel()
            speechDeepDuckReleaseTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 1_100_000_000)
                guard let self, !Task.isCancelled else { return }
                self.isDeepDuckedForSpeech = false
                guard !self.isEchoProbeDucked else { return }
                guard self.isDuckedForVoice, !self.activeVoiceSources.isEmpty, let p = self.player else { return }
                let startVol = p.volume
                let targetVol = self.effectiveCoexistenceVolume(foreground: self.isForegroundCoexistenceVolume)
                let steps = 6
                for i in 1...steps {
                    try? await Task.sleep(nanoseconds: 60_000_000)
                    guard !Task.isCancelled, !self.isDeepDuckedForSpeech, !self.isEchoProbeDucked, self.isDuckedForVoice else { return }
                    let frac = Float(i) / Float(steps)
                    p.volume = startVol + (targetVol - startVol) * frac
                }
                self.syncSpeakerGateMusicState()
            }
        }
    }

    private let catalog = MusicCatalogService()
    private let selfHosted = MusicSelfHostedService()

    // 持久化键
    private let kHistoryKey = "agy.music.history.v1"
    private let kLikedKey = "agy.music.liked.v1"
    private let kPlaylistsKey = "agy.music.customPlaylists.v1"
    private let kRecentSearchKey = "agy.music.recentSearches.v1"
    private let kRepeatModeKey = "agy.music.repeatMode.v1"
    private let kShuffleKey = "agy.music.shuffle.v1"
    private let kVoiceCoexistenceKey = "agy.music.allowVoiceCoexistence.v1"
    private let kVoiceBGMVolumeKey = "agy.music.voiceBGMVolume.v1"
    private let kSelfHostedServersKey = "agy.music.selfHostedServers.v1"
    private let kOnlineChannelsKey = "agy.music.onlineChannels.v1"

    private init() {
        loadPersistedState()
        setupRemoteCommandCenter()
        setupAudioSessionObservers()
        seedCuratedPlaylists()
        // 启动即后台预检 YouTube Music 会员状态，确保不打开播放器、直接在实时语音里点歌也能秒命中完整版
        Task { @MainActor [weak self] in
            guard let self, APIClient.shared.token != nil else { return }
            await self.ensureYTMStatusChecked(force: true)
        }
    }

    // MARK: - 自建服务器与多渠道配置管理

    func upsertSelfHostedServer(_ server: SelfHostedMusicServer, secret: String?) {
        if let secret {
            server.saveSecret(secret)
        }
        if let idx = selfHostedServers.firstIndex(where: { $0.id == server.id }) {
            selfHostedServers[idx] = server
        } else {
            selfHostedServers.insert(server, at: 0)
        }
        playlistTracksCache.removeAll()
        savePersistedState()
        Task { await loadHomeIfNeeded(force: true) }
    }

    func deleteSelfHostedServer(id: String) {
        if let hit = selfHostedServers.first(where: { $0.id == id }) {
            hit.deleteSecret()
        }
        selfHostedServers.removeAll { $0.id == id }
        selfHostedQuickPicks.removeAll { $0.serverId == id }
        selfHostedPlaylists.removeAll { $0.serverId == id }
        playlistTracksCache.removeAll()
        savePersistedState()
    }

    func toggleSelfHostedServer(id: String, enabled: Bool) {
        guard let idx = selfHostedServers.firstIndex(where: { $0.id == id }) else { return }
        selfHostedServers[idx].isEnabled = enabled
        savePersistedState()
        Task { await loadHomeIfNeeded(force: true) }
    }

    func updateOnlineChannels(_ cfg: MusicOnlineChannelsConfig) {
        onlineChannels = cfg
        savePersistedState()
        Task { await loadHomeIfNeeded(force: true) }
    }

    func testSelfHostedServer(_ server: SelfHostedMusicServer, overrideSecret: String? = nil) async -> (ok: Bool, latencyMs: Int, message: String) {
        await selfHosted.testConnection(server: server, overrideSecret: overrideSecret)
    }

    // MARK: - YouTube Music 会员曲库接入（走本机 VPS 后端代理，完整全曲/播客/歌单/歌词）

    /// 按需刷新 YouTube Music 会员状态（切实例或冷启动后自动刷新，防止实时语音未进播放器前漏掉 YTM 完整源）
    @discardableResult
    func ensureYTMStatusChecked(force: Bool = false) async -> Bool {
        let currentBase = APIClient.shared.baseURLString
        let baseChanged = !lastYTMStatusBaseURL.isEmpty && lastYTMStatusBaseURL != currentBase
        if baseChanged {
            ytmStatus = YTMStatusInfo()
            ytmShelves = []
            playlistTracksCache.removeAll()
        }
        let elapsed = Date().timeIntervalSince(lastYTMStatusCheckAt)
        if !force && !baseChanged {
            if ytmStatus.connected && elapsed < 120 { return true }
            if !ytmStatus.connected && elapsed < 6 { return false }
        }
        lastYTMStatusBaseURL = currentBase
        lastYTMStatusCheckAt = Date()
        await refreshYTMStatus()
        return ytmStatus.connected
    }

    func refreshYTMStatus() async {
        do {
            let obj = try await APIClient.shared.requestJSONObject("api/music/ytm/status", timeout: 10)
            lastYTMStatusBaseURL = APIClient.shared.baseURLString
            lastYTMStatusCheckAt = Date()
            ytmStatus = YTMStatusInfo(
                connected: (obj["connected"] as? Bool) ?? false,
                accountName: (obj["account_name"] as? String) ?? "",
                channelHandle: (obj["channel_handle"] as? String) ?? "",
                cookieCount: (obj["cookie_count"] as? Int) ?? 0
            )
        } catch {
            // 兼容旧版尚未重启的服务端，静默降级不报错
        }
    }

    func connectYTM(rawCookies: String) async -> (ok: Bool, message: String) {
        do {
            let obj = try await APIClient.shared.requestJSONObject(
                "api/music/ytm/auth",
                method: "POST",
                jsonBody: ["cookies": rawCookies],
                timeout: 25
            )
            let ok = (obj["ok"] as? Bool) ?? false
            if ok {
                ytmStatus = YTMStatusInfo(
                    connected: true,
                    accountName: (obj["account_name"] as? String) ?? "YouTube Music 会员",
                    channelHandle: (obj["channel_handle"] as? String) ?? "",
                    cookieCount: (obj["cookie_count"] as? Int) ?? 0
                )
                playlistTracksCache.removeAll()
                await loadYTMHome(moodParams: "")
                await loadYTMLibrary(force: true)
                return (true, "已连接会员账号：\(ytmStatus.accountName)")
            }
            return (false, (obj["error"] as? String) ?? "连接失败")
        } catch {
            return (false, error.localizedDescription)
        }
    }

    func disconnectYTM() async {
        _ = try? await APIClient.shared.requestJSONObject("api/music/ytm/auth", method: "DELETE", timeout: 12)
        ytmStatus = YTMStatusInfo()
        ytmMoods = []
        ytmShelves = []
        selectedYTMMoodParams = ""
        ytmLikedSongs = []
        ytmLibraryPlaylists = []
        ytmHistory = []
        playlistTracksCache.removeAll()
    }

    func loadYTMHome(moodParams: String) async {
        guard ytmStatus.connected else { return }
        selectedYTMMoodParams = moodParams
        isLoadingYTMMood = true
        defer { isLoadingYTMMood = false }

        do {
            let qItems = moodParams.isEmpty ? nil : [URLQueryItem(name: "mood", value: moodParams)]
            let obj = try await APIClient.shared.requestJSONObject("api/music/ytm/home", queryItems: qItems, timeout: 22)
            if let moodsArr = obj["moods"] as? [[String: Any]], !moodsArr.isEmpty {
                var seenParams = Set<String>()
                ytmMoods = moodsArr.compactMap { m in
                    guard let title = m["title"] as? String,
                          let params = m["params"] as? String,
                          !params.isEmpty,
                          seenParams.insert(params).inserted else { return nil }
                    return YTMHomeMood(title: title, params: params)
                }
            }
            if let shelvesArr = obj["shelves"] as? [[String: Any]] {
                ytmShelves = shelvesArr.enumerated().compactMap { idx, sh in
                    let title = (sh["title"] as? String) ?? "为你推荐"
                    let style = YTMHomeShelfStyle(rawValue: (sh["style"] as? String) ?? "music") ?? .music
                    let rawItems = (sh["items"] as? [[String: Any]]) ?? []
                    var seenIds = Set<String>()
                    let parsed: [YTMHomeShelfItem] = rawItems.compactMap { raw in
                        guard let item = parseYTMShelfItem(raw), seenIds.insert(item.id).inserted else { return nil }
                        return item
                    }
                    guard !parsed.isEmpty else { return nil }
                    return YTMHomeShelf(id: "ytm-sh-\(idx)-\(title)", title: title, style: style, items: parsed)
                }
            }
        } catch {}
    }

    func loadYTMLibrary(force: Bool = false) async {
        guard ytmStatus.connected else { return }
        if !force && (!ytmLikedSongs.isEmpty || !ytmLibraryPlaylists.isEmpty || !ytmHistory.isEmpty) { return }
        isLoadingYTMLibrary = true
        defer { isLoadingYTMLibrary = false }

        do {
            let obj = try await APIClient.shared.requestJSONObject("api/music/ytm/library", timeout: 22)
            if let arr = obj["liked_songs"] as? [[String: Any]] {
                ytmLikedSongs = arr.compactMap(parseYTMTrack)
            }
            if let arr = obj["playlists"] as? [[String: Any]] {
                ytmLibraryPlaylists = arr.compactMap(parseYTMPlaylist)
            }
            if let arr = obj["history"] as? [[String: Any]] {
                ytmHistory = arr.compactMap(parseYTMTrack)
            }
        } catch {}
    }

    func searchYTM(query: String, filter: String = "all", limit: Int = 20) async -> [MusicTrack] {
        guard ytmStatus.connected else { return [] }
        do {
            let obj = try await APIClient.shared.requestJSONObject(
                "api/music/ytm/search",
                queryItems: [
                    URLQueryItem(name: "q", value: query),
                    URLQueryItem(name: "filter", value: filter),
                    URLQueryItem(name: "limit", value: "\(limit)")
                ],
                timeout: 18
            )
            let arr = obj["tracks"] as? [[String: Any]] ?? []
            return arr.compactMap(parseYTMTrack)
        } catch {
            return []
        }
    }

    private func fetchYTMPlaylistTracks(playlistId: String) async -> [MusicTrack] {
        guard ytmStatus.connected else { return [] }
        do {
            let obj = try await APIClient.shared.requestJSONObject(
                "api/music/ytm/playlist",
                queryItems: [URLQueryItem(name: "id", value: playlistId)],
                timeout: 22
            )
            let arr = obj["tracks"] as? [[String: Any]] ?? []
            return arr.compactMap(parseYTMTrack)
        } catch {
            return []
        }
    }

    private func fetchYTMLyrics(videoId: String, title: String = "", artist: String = "") async -> MusicLyricsState? {
        guard ytmStatus.connected, !videoId.isEmpty else { return nil }
        do {
            var qItems = [URLQueryItem(name: "video_id", value: videoId)]
            if !title.isEmpty {
                qItems.append(URLQueryItem(name: "title", value: title))
            }
            if !artist.isEmpty {
                qItems.append(URLQueryItem(name: "artist", value: artist))
            }
            let obj = try await APIClient.shared.requestJSONObject(
                "api/music/ytm/lyrics",
                queryItems: qItems,
                timeout: 15
            )
            guard (obj["has_lyrics"] as? Bool) == true else { return nil }
            if let syncedArr = obj["synced"] as? [[String: Any]], !syncedArr.isEmpty {
                let lines: [LyricLine] = syncedArr.enumerated().compactMap { idx, item in
                    guard let txt = item["text"] as? String else { return nil }
                    let sec = (item["time"] as? Double) ?? Double(item["time"] as? Int ?? 0)
                    return LyricLine(id: "ytm-lyr-\(idx)-\(Int(sec * 1000))", time: sec, text: txt.isEmpty ? "♪" : txt)
                }.sorted { $0.time < $1.time }
                if !lines.isEmpty { return .synced(lines) }
            }
            if let plain = obj["plain"] as? String, !plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let lines = plain.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                if !lines.isEmpty { return .plain(lines) }
            }
        } catch {}
        return nil
    }

    private func parseYTMShelfItem(_ item: [String: Any]) -> YTMHomeShelfItem? {
        let kind = (item["kind"] as? String) ?? ""
        if kind == "track", let t = parseYTMTrack(item) {
            return .track(t)
        }
        if kind == "playlist", let p = parseYTMPlaylist(item) {
            return .playlist(p)
        }
        return nil
    }

    private func parseYTMTrack(_ item: [String: Any]) -> MusicTrack? {
        guard let vid = item["video_id"] as? String, !vid.isEmpty,
              let title = item["title"] as? String, !title.isEmpty else { return nil }
        let artist = (item["artist"] as? String) ?? "YouTube Music"
        let album = (item["album"] as? String) ?? "YouTube Music"
        let art = item["artwork_url"] as? String
        let dur = (item["duration"] as? Double) ?? Double(item["duration"] as? Int ?? 0)
        let isWide = (item["is_wide"] as? Bool) ?? false
        let meta = item["meta_subtitle"] as? String
        return MusicTrack(
            id: "ytm-\(vid)",
            title: title,
            artist: artist,
            album: album,
            artworkURL: art,
            streamURL: APIClient.shared.ytmStreamURL(videoId: vid),
            duration: dur,
            source: .youtubeMusic,
            isPreview: false,
            serverSongId: vid,
            customHeaders: APIClient.shared.authHeaders,
            isLiveStream: false,
            isWideArtwork: isWide,
            metaSubtitle: meta
        )
    }

    private func parseYTMPlaylist(_ item: [String: Any]) -> MusicPlaylist? {
        guard let pid = item["playlist_id"] as? String, !pid.isEmpty,
              let title = item["title"] as? String, !title.isEmpty else { return nil }
        let sub = (item["subtitle"] as? String) ?? "YouTube Music 歌单"
        let curator = (item["curator"] as? String) ?? "YouTube Music"
        let art = item["artwork_url"] as? String
        let cnt = (item["track_count"] as? Int) ?? 0
        return MusicPlaylist(
            id: "ytm-pl-\(pid)",
            title: title,
            subtitle: sub,
            curator: curator,
            artworkURL: art,
            kind: .youtubeMusicRemote,
            remoteId: pid,
            trackCount: cnt,
            accentHex: "#E11D48"
        )
    }

    // MARK: - 首页发现内容加载（并行聚合 YouTube Music 会员 + 自建服务器 + 在线渠道 + 电台）

    func loadHomeIfNeeded(force: Bool = false) async {
        if !force && (!ytmShelves.isEmpty || !quickPicks.isEmpty || !selfHostedQuickPicks.isEmpty) { return }
        guard !isLoadingHome else { return }
        isLoadingHome = true
        homeError = nil
        defer { isLoadingHome = false }

        await ensureYTMStatusChecked(force: true)
        if ytmStatus.connected {
            await loadYTMHome(moodParams: selectedYTMMoodParams)
        }

        let activeServers = enabledSelfHostedServers
        let channels = onlineChannels
        let allowPreviewChannels = !channels.fullTracksOnly

        async let selfTracksTask: [MusicTrack] = fetchAllSelfHostedHomeTracks(activeServers, limit: 14)
        async let selfPlaylistsTask: [MusicPlaylist] = fetchAllSelfHostedPlaylists(activeServers)
        async let audiusTracksTask: [MusicTrack] = channels.enableAudius ? catalog.fetchAudiusTrendingTracks(limit: 16) : []
        async let deezerTracksTask: [MusicTrack] = (allowPreviewChannels && channels.enableDeezer) ? catalog.fetchDeezerChartTracks(limit: 12) : []
        async let audiusPlTask: [MusicPlaylist] = channels.enableAudius ? catalog.fetchAudiusTrendingPlaylists(limit: 8) : []
        async let deezerPlTask: [MusicPlaylist] = (allowPreviewChannels && channels.enableDeezer) ? catalog.fetchDeezerChartPlaylists(limit: 8) : []
        async let radioTask: [MusicTrack] = channels.enableRadio ? selfHosted.fetchTrendingRadio(limit: 12) : []

        let (sTracks, sPls, aTracks, dTracks, aPls, dPls, rTracks) = await (
            selfTracksTask, selfPlaylistsTask, audiusTracksTask, deezerTracksTask, audiusPlTask, deezerPlTask, radioTask
        )

        selfHostedQuickPicks = sTracks
        selfHostedPlaylists = sPls
        radioStations = rTracks

        var mergedPicks: [MusicTrack] = []
        let maxCount = max(aTracks.count, dTracks.count)
        for i in 0..<maxCount {
            if i < aTracks.count { mergedPicks.append(aTracks[i]) }
            if i < dTracks.count { mergedPicks.append(dTracks[i]) }
        }
        quickPicks = mergedPicks
        audiusPlaylists = aPls
        deezerPlaylists = dPls

        if mergedPicks.isEmpty && sTracks.isEmpty && rTracks.isEmpty {
            homeError = "当前未拉取到曲目，请检查网络或在右上角「音源」开启至少一个渠道"
        }
    }

    private func fetchAllSelfHostedHomeTracks(_ servers: [SelfHostedMusicServer], limit: Int) async -> [MusicTrack] {
        var collected: [MusicTrack] = []
        for srv in servers {
            let batch = await selfHosted.fetchHomeTracks(server: srv, limit: limit)
            collected.append(contentsOf: batch)
        }
        return collected
    }

    private func fetchAllSelfHostedPlaylists(_ servers: [SelfHostedMusicServer]) async -> [MusicPlaylist] {
        var collected: [MusicPlaylist] = []
        for srv in servers {
            let batch = await selfHosted.fetchPlaylists(server: srv)
            collected.append(contentsOf: batch)
        }
        return collected
    }

    private func searchAllSelfHosted(_ servers: [SelfHostedMusicServer], query: String, limit: Int) async -> [MusicTrack] {
        var collected: [MusicTrack] = []
        for srv in servers {
            let batch = await selfHosted.search(server: srv, query: query, limit: limit)
            collected.append(contentsOf: batch)
        }
        return collected
    }

    private func seedCuratedPlaylists() {
        featuredPlaylists = [
            MusicPlaylist(
                id: "curated-mandopop",
                title: "华语流行精选",
                subtitle: "周杰伦 · 林俊杰 · 陈奕迅 · 邓紫棋",
                curator: "Antigravity 精选",
                kind: .curatedSearch,
                searchQueries: ["周杰伦 晴天", "林俊杰 江南", "陈奕迅 十年", "邓紫棋 光年之外", "周杰伦 稻香", "毛不易 消愁"],
                trackCount: 18,
                accentHex: "#D93025"
            ),
            MusicPlaylist(
                id: "curated-lofi",
                title: "深夜专注 · Lo-Fi & Chill",
                subtitle: "适合写代码、夜读与放空的完整曲目",
                curator: "Audius 完整流",
                kind: .curatedSearch,
                searchQueries: ["audius:lofi chill", "audius:ambient study"],
                trackCount: 20,
                accentHex: "#4F46E5"
            ),
            MusicPlaylist(
                id: "curated-electronic",
                title: "霓虹律动 · Synth & Electronic",
                subtitle: "夜行驾驶与节奏感电子完整原声",
                curator: "Audius 完整流",
                kind: .curatedSearch,
                searchQueries: ["audius:synthwave", "audius:electronic chill"],
                trackCount: 20,
                accentHex: "#0891B2"
            ),
            MusicPlaylist(
                id: "curated-global",
                title: "欧美金曲热播",
                subtitle: "Coldplay · Taylor Swift · The Weeknd · Adele",
                curator: "Antigravity 精选",
                kind: .curatedSearch,
                searchQueries: ["Coldplay Viva La Vida", "The Weeknd Blinding Lights", "Taylor Swift Cruel Summer", "Adele Easy On Me"],
                trackCount: 16,
                accentHex: "#EA580C"
            )
        ]
    }

    // MARK: - 歌单曲目拉取

    func fetchTracks(for playlist: MusicPlaylist, force: Bool = false) async -> [MusicTrack] {
        if playlist.kind == .userCustom {
            return customPlaylists.first(where: { $0.id == playlist.id })?.tracks ?? playlist.tracks
        }
        if !force, let cached = playlistTracksCache[playlist.id], !cached.isEmpty {
            return cached
        }
        var fetched: [MusicTrack] = []
        switch playlist.kind {
        case .audiusRemote:
            if let rid = playlist.remoteId {
                fetched = await catalog.fetchAudiusPlaylistTracks(playlistId: rid)
            }
        case .deezerRemote:
            if let rid = playlist.remoteId {
                fetched = await catalog.fetchDeezerPlaylistTracks(playlistId: rid)
            }
        case .curatedSearch:
            await ensureYTMStatusChecked()
            let queries = playlist.searchQueries ?? [playlist.title]
            var seen = Set<String>()
            for q in queries {
                var batch: [MusicTrack] = []
                if q.hasPrefix("audius:") {
                    let kw = String(q.dropFirst("audius:".count))
                    batch = await catalog.searchAudius(query: kw, limit: 12)
                } else {
                    if ytmStatus.connected {
                        batch = await searchYTM(query: q, filter: "songs", limit: 3)
                    }
                    if batch.isEmpty && !enabledSelfHostedServers.isEmpty {
                        batch = await searchAllSelfHosted(enabledSelfHostedServers, query: q, limit: 3)
                    }
                    if batch.isEmpty && !onlineChannels.fullTracksOnly && onlineChannels.enableITunes {
                        batch = await catalog.searchITunes(query: q, limit: 4)
                    }
                }
                for item in batch where !seen.contains(item.id) {
                    if onlineChannels.fullTracksOnly && item.isPreview { continue }
                    seen.insert(item.id)
                    fetched.append(item)
                }
            }
        case .subsonicRemote, .jellyfinRemote, .vpsFolder, .m3uFeed:
            if let sid = playlist.serverId,
               let srv = selfHostedServers.first(where: { $0.id == sid }) {
                fetched = await selfHosted.fetchPlaylistTracks(server: srv, playlist: playlist)
            } else {
                fetched = playlist.tracks
            }
        case .youtubeMusicRemote:
            await ensureYTMStatusChecked()
            if let rid = playlist.remoteId {
                fetched = await fetchYTMPlaylistTracks(playlistId: rid)
            }
        case .userCustom:
            fetched = playlist.tracks
        }

        if !fetched.isEmpty {
            playlistTracksCache[playlist.id] = fetched
        }
        return fetched
    }

    // MARK: - 搜索

    func performSearch(query rawQuery: String? = nil) {
        let q = (rawQuery ?? searchQuery).trimmingCharacters(in: .whitespacesAndNewlines)
        searchQuery = q
        searchTask?.cancel()

        guard !q.isEmpty else {
            searchResults = []
            searchError = nil
            isSearching = false
            return
        }

        addRecentSearch(q)
        isSearching = true
        searchError = nil
        let filter = searchFilter

        searchTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let results = await self.searchAcrossChannels(query: q, filter: filter)
            guard !Task.isCancelled else { return }
            self.isSearching = false
            self.searchResults = results
            if results.isEmpty {
                self.searchError = "未找到「\(q)」相关可播放曲目，可以换个关键词或音源试试"
            }
        }
    }

    /// 跨多渠道统一搜索（YouTube Music 会员完整全曲 + 自建服务器完整曲目始终优先，fullTracksOnly 开启时严格剔除 30 秒试听）
    func searchAcrossChannels(query: String, filter: MusicSearchFilter, serverKindHint: SelfHostedServerKind? = nil) async -> [MusicTrack] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return [] }

        if filter == .all || filter == .youtubeMusic {
            await ensureYTMStatusChecked()
        }

        let activeServers = enabledSelfHostedServers.filter { srv in
            if let hint = serverKindHint { return srv.kind == hint }
            return true
        }
        let channels = onlineChannels
        let allowPreview = !channels.fullTracksOnly

        switch filter {
        case .youtubeMusic:
            return await searchYTM(query: q, filter: "all", limit: 25)

        case .selfHosted:
            var out: [MusicTrack] = []
            for srv in activeServers {
                let batch = await selfHosted.search(server: srv, query: q, limit: 25)
                out.append(contentsOf: batch)
            }
            return out

        case .audius:
            return await catalog.searchAudius(query: q, limit: 25)

        case .itunes:
            return await catalog.searchITunes(query: q, limit: 25)

        case .deezer:
            return await catalog.searchDeezer(query: q, limit: 25)

        case .radio:
            return await selfHosted.searchRadio(query: q, limit: 20)

        case .all:
            async let ytmRes: [MusicTrack] = ytmStatus.connected ? searchYTM(query: q, filter: "all", limit: 20) : []
            async let selfRes: [MusicTrack] = searchAllSelfHosted(activeServers, query: q, limit: 15)
            async let audiusRes: [MusicTrack] = channels.enableAudius ? catalog.searchAudius(query: q, limit: 12) : []
            async let radioRes: [MusicTrack] = channels.enableRadio ? selfHosted.searchRadio(query: q, limit: 6) : []
            async let itunesRes: [MusicTrack] = (allowPreview && channels.enableITunes) ? catalog.searchITunes(query: q, limit: 14) : []
            async let deezerRes: [MusicTrack] = (allowPreview && channels.enableDeezer) ? catalog.searchDeezer(query: q, limit: 12) : []

            let (yt, sh, au, rd, it, dz) = await (ytmRes, selfRes, audiusRes, radioRes, itunesRes, deezerRes)

            var out: [MusicTrack] = []
            var seen = Set<String>()
            func appendUnique(_ list: [MusicTrack]) {
                for t in list {
                    if channels.fullTracksOnly && t.isPreview { continue }
                    let sig = "\(t.source.rawValue)-\(t.id)"
                    if seen.insert(sig).inserted {
                        out.append(t)
                    }
                }
            }
            // 完整版音源绝对优先：YouTube Music 会员完整全曲 -> 自建曲库 -> Audius 完整曲库 -> 24/7 电台
            appendUnique(yt)
            appendUnique(sh)
            appendUnique(au)
            appendUnique(rd)
            // 仅在用户显式关闭「仅播完整版」时，才将 30 秒试听源排在最后兜底
            if allowPreview {
                appendUnique(it)
                appendUnique(dz)
            }
            return out
        }
    }

    /// 播放前自动将 30 秒试听曲目（Apple iTunes / Deezer 等）透明升级为完整版（YouTube Music 会员 -> 自建曲库 -> Audius）
    func resolveFullTrackIfPreview(_ track: MusicTrack) async -> MusicTrack? {
        if !track.isPreview {
            return track
        }
        await ensureYTMStatusChecked()
        let artistClean = track.artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let titleClean = track.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let q: String = (artistClean.isEmpty || artistClean.caseInsensitiveCompare("Unknown Artist") == .orderedSame)
            ? titleClean
            : "\(titleClean) \(artistClean)"
        guard !q.isEmpty else { return nil }

        if ytmStatus.connected {
            let ytmSongs = await searchYTM(query: q, filter: "songs", limit: 6)
            if let hit = ytmSongs.first(where: { !$0.isPreview && ($0.duration == 0 || $0.duration >= 45) }) ?? ytmSongs.first(where: { !$0.isPreview }) {
                return hit
            }
            let ytmAll = await searchYTM(query: q, filter: "all", limit: 6)
            if let hit = ytmAll.first(where: { !$0.isPreview && ($0.duration == 0 || $0.duration >= 45) }) ?? ytmAll.first(where: { !$0.isPreview }) {
                return hit
            }
        }
        if !enabledSelfHostedServers.isEmpty {
            let sh = await searchAllSelfHosted(enabledSelfHostedServers, query: q, limit: 6)
            if let hit = sh.first(where: { !$0.isPreview }) {
                return hit
            }
        }
        if onlineChannels.enableAudius {
            let au = await catalog.searchAudius(query: q, limit: 6)
            let normT = titleClean.lowercased()
            if let hit = au.first(where: { !$0.isPreview && ($0.title.lowercased().contains(normT) || normT.contains($0.title.lowercased())) }) {
                return hit
            }
        }
        return nil
    }

    func removeRecentSearch(_ q: String) {
        recentSearches.removeAll { $0 == q }
        savePersistedState()
    }

    func clearRecentSearches() {
        recentSearches.removeAll()
        savePersistedState()
    }

    private func addRecentSearch(_ q: String) {
        recentSearches.removeAll { $0.caseInsensitiveCompare(q) == .orderedSame }
        recentSearches.insert(q, at: 0)
        if recentSearches.count > 15 {
            recentSearches = Array(recentSearches.prefix(15))
        }
        savePersistedState()
    }

    // MARK: - 核心播放控制

    func play(track: MusicTrack, inQueue newQueue: [MusicTrack]? = nil) {
        clearVoiceSuspensionState()

        if let newQueue, !newQueue.isEmpty {
            if let idx = newQueue.firstIndex(where: { $0.id == track.id }) {
                queue = newQueue
                currentIndex = idx
            } else {
                queue = [track] + newQueue
                currentIndex = 0
            }
        } else if let idx = queue.firstIndex(where: { $0.id == track.id }) {
            currentIndex = idx
        } else {
            queue.insert(track, at: 0)
            currentIndex = 0
        }

        startPlayingCurrentTrack()
    }

    func playPlaylist(_ tracks: [MusicTrack], shuffle: Bool = false) {
        guard !tracks.isEmpty else { return }
        isShuffled = shuffle
        savePersistedState()
        let ordered = shuffle ? tracks.shuffled() : tracks
        play(track: ordered[0], inQueue: ordered)
    }

    func playNextInQueue(_ track: MusicTrack) {
        if queue.isEmpty || currentTrack == nil {
            play(track: track, inQueue: [track])
            return
        }
        let insertIdx = min(currentIndex + 1, queue.count)
        queue.insert(track, at: insertIdx)
    }

    func appendToQueue(_ track: MusicTrack) {
        if queue.isEmpty || currentTrack == nil {
            play(track: track, inQueue: [track])
            return
        }
        queue.append(track)
    }

    func removeFromQueue(at index: Int) {
        guard queue.indices.contains(index) else { return }
        if index == currentIndex {
            queue.remove(at: index)
            if queue.isEmpty {
                stop()
            } else {
                currentIndex = min(index, queue.count - 1)
                startPlayingCurrentTrack()
            }
        } else {
            queue.remove(at: index)
            if index < currentIndex {
                currentIndex -= 1
            }
        }
    }

    func togglePlayPause() {
        if isPlaying {
            pause()
        } else {
            resume()
        }
    }

    func pause() {
        clearVoiceSuspensionState()
        player?.pause()
        isPlaying = false
        syncSpeakerGateMusicState()
        updateNowPlayingPlaybackState()
    }

    func resume() {
        guard currentTrack != nil else { return }
        clearVoiceSuspensionState()
        if player == nil {
            startPlayingCurrentTrack()
            return
        }
        let voiceMicActive = isAnyMicVoiceActive()
        if !voiceMicActive {
            // 先停掉可能残留的朗读再激活音乐会话，避免 stopSpeaking() 反向 deactivate 刚开启的 .playback 会话
            SpeechManager.shared.stopSpeaking(deactivateAudioSession: false)
            configurePlaybackAudioSession()
            isDuckedForVoice = false
            isForegroundCoexistenceVolume = false
            player?.volume = 1.0
        } else {
            // 实时语音或录音进行中：不覆盖 .playAndRecord 会话，直接按声学曲线以安全共存音量混音播放
            isDuckedForVoice = true
            applyCoexistenceVolume(immediate: true, foreground: true)
        }
        if duration > 0 && currentTime >= max(0, duration - 0.5) {
            seek(to: 0)
        }
        player?.play()
        isPlaying = true
        playbackError = nil
        syncSpeakerGateMusicState()
        updateNowPlayingPlaybackState()
    }

    func stop() {
        clearVoiceSuspensionState()
        cleanupPlayer()
        currentTrack = nil
        isPlaying = false
        isBuffering = false
        syncSpeakerGateMusicState()
        currentTime = 0
        duration = 0
        bufferedTime = 0
        lyricsState = .idle
        activeLyricIndex = nil
        playbackError = nil
        isFullPlayerPresented = false
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    // MARK: - 语音会话音频共存与自动续播协同

    /// 兼容旧调用入口（默认视为实时语音活动）
    func pauseForVoiceActivity() {
        beginVoiceActivity(.realtimeVoice)
    }

    /// 语音会话（实时语音 / 听写 / TTS / 声纹验证）启动时调用：
    /// - TTS 朗读或已开启「语音共存」时：不中断播放，平滑压低背景音乐音量与语音混音共存；
    /// - 默认麦克风通话/录音态：精准记录曲目 ID、播放状态与当前进度后暂避，待语音结束或切回播放器时无缝续播。
    func beginVoiceActivity(_ source: VoiceAudioSource) {
        activeVoiceSources.insert(source)
        guard let track = currentTrack else { return }
        let currentlyActive = isPlaying || isBuffering

        if !source.usesMicrophone || allowVoiceCoexistence {
            guard currentlyActive || isDuckedForVoice else { return }
            if voiceSuspensionSnapshot == nil {
                voiceSuspensionSnapshot = VoiceSuspensionSnapshot(
                    trackId: track.id,
                    position: currentTime,
                    wasPlaying: true
                )
            }
            isSuspendedByVoice = false
            isDuckedForVoice = true
            applyCoexistenceVolume(immediate: true)
            if player != nil, !isPlaying {
                player?.play()
                isPlaying = true
                updateNowPlayingPlaybackState()
            }
            syncSpeakerGateMusicState()
            return
        }

        // 需要独占清晰收音的麦克风会话：记录原进度并暂停，待结束或切回播放器时自动续播
        if currentlyActive || isDuckedForVoice {
            suspendForVoiceKeepingSnapshot()
        }
    }

    /// 语音方刚完成 AVAudioSession.setCategory(.playAndRecord, options: .mixWithOthers) 与 setActive(true) 后回调：
    /// 若处于共存模式且系统在切换音频类别瞬间暂停了 AVPlayer，自动以低音量轻推恢复，杜绝静默卡住。
    func notifyVoiceAudioSessionActivated(_ source: VoiceAudioSource) {
        guard activeVoiceSources.contains(source) else { return }
        guard !source.usesMicrophone || allowVoiceCoexistence || isDuckedForVoice else { return }
        guard currentTrack != nil, let p = player else { return }
        let shouldEnsurePlaying = isPlaying || isBuffering || (voiceSuspensionSnapshot?.wasPlaying == true)
        coexistenceNudgeTask?.cancel()
        coexistenceNudgeTask = Task { @MainActor [weak self] in
            for delayNs: UInt64 in [160_000_000, 300_000_000] {
                try? await Task.sleep(nanoseconds: delayNs)
                guard let self, !Task.isCancelled else { return }
                guard !self.activeVoiceSources.isEmpty, self.isDuckedForVoice, self.currentTrack != nil else { return }
                self.applyCoexistenceVolume(immediate: true)
                if shouldEnsurePlaying && p.timeControlStatus == .paused {
                    p.play()
                    self.isPlaying = true
                    self.updateNowPlayingPlaybackState()
                }
                self.syncSpeakerGateMusicState()
            }
        }
    }

    /// 语音会话彻底结束并完成底层引擎释放后调用：恢复 Hi-Fi .playback 会话，按原进度自动续播或恢复满音量
    func endVoiceActivity(_ source: VoiceAudioSource) {
        activeVoiceSources.remove(source)
        coexistenceNudgeTask?.cancel()
        coexistenceNudgeTask = nil

        // 若仍有其他语音源（例如实时语音仍在进行），维持对应共存/暂避策略
        if !activeVoiceSources.isEmpty {
            if !activeVoiceSources.contains(where: \.usesMicrophone) && isSuspendedByVoice {
                resumeInCoexistenceIfNeeded(targetVolume: voiceBGMVolume)
            }
            return
        }
        // 双重保险：若实时语音实例已开启新一轮通话，不抢占音频会话
        if RealtimeVoiceManager.shared.isCallOngoing || SpeechManager.shared.isRecording {
            return
        }

        if isDuckedForVoice {
            speechDeepDuckReleaseTask?.cancel()
            speechDeepDuckReleaseTask = nil
            isDeepDuckedForSpeech = false
            isEchoProbeDucked = false
            isForegroundCoexistenceVolume = false
            isDuckedForVoice = false
            voiceSuspensionSnapshot = nil
            isSuspendedByVoice = false
            configurePlaybackAudioSession()
            player?.volume = 1.0
            if currentTrack != nil, let p = player, p.timeControlStatus == .paused, isPlaying {
                p.play()
            }
            syncSpeakerGateMusicState()
            updateNowPlayingPlaybackState()
            return
        }

        guard let snapshot = voiceSuspensionSnapshot, snapshot.wasPlaying else {
            clearVoiceSuspensionState()
            return
        }
        resumeFromSnapshot(snapshot, upgradeToHiFiPlayback: true)
    }

    /// 用户切回音乐播放器界面（MusicPlayerView / MusicFullPlayerSheet onAppear）时调用：
    /// 1) 语音已结束但因系统打断未续播 -> 立刻切回 .playback 并从原进度续播；
    /// 2) 实时语音仍在后台悬浮最小化 -> 不报错拦截，直接在共享 .playAndRecord(.mixWithOthers) 会话中以柔和音量自动续播，语音挂断后自动恢复满音量高音质！
    func handleReturnedToPlayerView() {
        guard currentTrack != nil else { return }
        let micActive = isAnyMicVoiceActive()

        if !micActive {
            // 清理可能残留的陈旧语音标记
            activeVoiceSources = activeVoiceSources.filter { !$0.usesMicrophone }
            if let snapshot = voiceSuspensionSnapshot, snapshot.wasPlaying {
                resumeFromSnapshot(snapshot, upgradeToHiFiPlayback: true)
            } else if isDuckedForVoice {
                isDuckedForVoice = false
                configurePlaybackAudioSession()
                player?.volume = 1.0
                if let p = player, p.timeControlStatus == .paused, isPlaying {
                    p.play()
                }
                updateNowPlayingPlaybackState()
            }
            return
        }

        // 实时语音仍在最小化运行：切回播放器直接以安全共存声学曲线恢复进度播放，不再阻断或放开外放音量炸麦
        if isSuspendedByVoice, let snapshot = voiceSuspensionSnapshot, snapshot.wasPlaying {
            resumeInCoexistenceIfNeeded(targetVolume: Self.foregroundCoexistenceVolume, preferredPosition: snapshot.position)
        } else if isDuckedForVoice {
            applyCoexistenceVolume(immediate: true, foreground: true)
        }
    }

    private func isAnyMicVoiceActive() -> Bool {
        RealtimeVoiceManager.shared.isCallOngoing
            || SpeechManager.shared.isRecording
            || activeVoiceSources.contains(where: \.usesMicrophone)
    }

    private func suspendForVoiceKeepingSnapshot() {
        guard let track = currentTrack else { return }
        let savedPos = max(0, currentTime)
        voiceSuspensionSnapshot = VoiceSuspensionSnapshot(
            trackId: track.id,
            position: savedPos,
            wasPlaying: true
        )
        isSuspendedByVoice = true
        isDuckedForVoice = false
        player?.pause()
        isPlaying = false
        isBuffering = false
        updateNowPlayingPlaybackState()
    }

    private func resumeFromSnapshot(_ snapshot: VoiceSuspensionSnapshot, upgradeToHiFiPlayback: Bool) {
        guard let track = currentTrack, track.id == snapshot.trackId else {
            clearVoiceSuspensionState()
            return
        }
        voiceSuspensionSnapshot = nil
        isSuspendedByVoice = false
        isDuckedForVoice = false

        if upgradeToHiFiPlayback {
            configurePlaybackAudioSession()
        }
        if player == nil {
            startPlayingCurrentTrack()
            if snapshot.position > 0.5 {
                seek(to: snapshot.position)
            }
            return
        }
        player?.volume = 1.0
        if snapshot.position > 0.5 && abs(currentTime - snapshot.position) > 0.5 {
            seek(to: snapshot.position)
        }
        player?.play()
        isPlaying = true
        playbackError = nil
        updateNowPlayingPlaybackState()
    }

    private func resumeInCoexistenceIfNeeded(targetVolume: Float, preferredPosition: Double? = nil) {
        guard let track = currentTrack else { return }
        let targetPos = preferredPosition ?? voiceSuspensionSnapshot?.position ?? currentTime
        isSuspendedByVoice = false
        isDuckedForVoice = true
        if voiceSuspensionSnapshot == nil {
            voiceSuspensionSnapshot = VoiceSuspensionSnapshot(trackId: track.id, position: targetPos, wasPlaying: true)
        }
        if player == nil {
            startPlayingCurrentTrack()
        }
        let isForegroundTarget = targetVolume >= Self.foregroundCoexistenceVolume - 0.01
        applyCoexistenceVolume(immediate: true, foreground: isForegroundTarget)
        if targetPos > 0.5 && abs(currentTime - targetPos) > 0.5 {
            seek(to: targetPos)
        }
        player?.play()
        isPlaying = true
        playbackError = nil
        syncSpeakerGateMusicState()
        updateNowPlayingPlaybackState()
    }

    private func clearVoiceSuspensionState() {
        coexistenceNudgeTask?.cancel()
        coexistenceNudgeTask = nil
        voiceSuspensionSnapshot = nil
        isSuspendedByVoice = false
        if activeVoiceSources.isEmpty {
            isDuckedForVoice = false
            player?.volume = 1.0
        }
    }

    func nextTrack(userInitiated: Bool = true) {
        guard !queue.isEmpty else { return }
        if !userInitiated && repeatMode == .one {
            seek(to: 0)
            player?.play()
            isPlaying = true
            updateNowPlayingPlaybackState()
            return
        }

        if isShuffled && queue.count > 1 {
            var nextIdx = Int.random(in: 0..<queue.count)
            if nextIdx == currentIndex {
                nextIdx = (currentIndex + 1) % queue.count
            }
            currentIndex = nextIdx
            startPlayingCurrentTrack()
            return
        }

        if currentIndex + 1 < queue.count {
            currentIndex += 1
            startPlayingCurrentTrack()
        } else if repeatMode == .all || userInitiated {
            currentIndex = 0
            startPlayingCurrentTrack()
        } else {
            pause()
            seek(to: 0)
        }
    }

    func previousTrack() {
        guard !queue.isEmpty else { return }
        if currentTime > 3.0 {
            seek(to: 0)
            return
        }
        if currentIndex > 0 {
            currentIndex -= 1
        } else {
            currentIndex = queue.count - 1
        }
        startPlayingCurrentTrack()
    }

    func cycleRepeatMode() {
        repeatMode = repeatMode.next
        savePersistedState()
    }

    func toggleShuffle() {
        isShuffled.toggle()
        savePersistedState()
    }

    // MARK: - 进度条拖动控制

    func beginScrubbing() {
        isScrubbing = true
    }

    func updateScrubbing(to seconds: Double) {
        let clamped = max(0, min(seconds, max(duration, 1)))
        currentTime = clamped
        syncActiveLyricLine(at: clamped)
    }

    func endScrubbing(at seconds: Double) {
        isScrubbing = false
        seek(to: seconds)
    }

    func seek(to seconds: Double) {
        guard let player else { return }
        let clamped = max(0, min(seconds, max(duration, 1)))
        let cmTime = CMTime(seconds: clamped, preferredTimescale: 600)
        currentTime = clamped
        syncActiveLyricLine(at: clamped)
        player.seek(to: cmTime, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.updateNowPlayingPlaybackState()
            }
        }
    }

    // MARK: - 收藏、历史与自定义歌单管理

    func isLiked(_ track: MusicTrack) -> Bool {
        likedTracks.contains(where: { $0.id == track.id })
    }

    func toggleLike(_ track: MusicTrack) {
        if let idx = likedTracks.firstIndex(where: { $0.id == track.id }) {
            likedTracks.remove(at: idx)
        } else {
            likedTracks.insert(track, at: 0)
        }
        savePersistedState()
    }

    func clearHistory() {
        history.removeAll()
        savePersistedState()
    }

    func removeHistoryEntry(id: String) {
        history.removeAll { $0.id == id }
        savePersistedState()
    }

    @discardableResult
    func createCustomPlaylist(title: String, subtitle: String = "") -> MusicPlaylist {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let pl = MusicPlaylist(
            id: "user-\(UUID().uuidString)",
            title: cleanTitle.isEmpty ? "新建歌单" : cleanTitle,
            subtitle: subtitle.trimmingCharacters(in: .whitespacesAndNewlines),
            curator: "我的歌单",
            kind: .userCustom,
            trackCount: 0,
            tracks: []
        )
        customPlaylists.insert(pl, at: 0)
        savePersistedState()
        return pl
    }

    func deleteCustomPlaylist(id: String) {
        customPlaylists.removeAll { $0.id == id }
        savePersistedState()
    }

    func addTrack(_ track: MusicTrack, toCustomPlaylistId playlistId: String) {
        guard let idx = customPlaylists.firstIndex(where: { $0.id == playlistId }) else { return }
        if !customPlaylists[idx].tracks.contains(where: { $0.id == track.id }) {
            customPlaylists[idx].tracks.insert(track, at: 0)
            customPlaylists[idx].trackCount = customPlaylists[idx].tracks.count
            if customPlaylists[idx].artworkURL == nil {
                customPlaylists[idx].artworkURL = track.artworkURL
            }
            savePersistedState()
        }
    }

    func removeTrack(trackId: String, fromCustomPlaylistId playlistId: String) {
        guard let idx = customPlaylists.firstIndex(where: { $0.id == playlistId }) else { return }
        customPlaylists[idx].tracks.removeAll { $0.id == trackId }
        customPlaylists[idx].trackCount = customPlaylists[idx].tracks.count
        savePersistedState()
    }

    func addAndPlayCustomStream(title: String, artist: String, urlString: String) -> Bool {
        let cleanURL = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let u = URL(string: cleanURL), let scheme = u.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            playbackError = "请输入有效的 http:// 或 https:// 音频链接"
            return false
        }
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let track = MusicTrack(
            id: "custom-\(UUID().uuidString)",
            title: cleanTitle.isEmpty ? (u.lastPathComponent.isEmpty ? "自定义音频流" : u.lastPathComponent) : cleanTitle,
            artist: cleanArtist.isEmpty ? (u.host ?? "自定义流媒体") : cleanArtist,
            album: "自定义流媒体",
            artworkURL: nil,
            streamURL: cleanURL,
            duration: 0,
            source: .custom,
            isPreview: false
        )
        play(track: track, inQueue: [track] + queue)
        return true
    }

    // MARK: - 内部播放启动与观察

    private func startPlayingCurrentTrack(allowPreviewBypass: Bool = false) {
        previewUpgradeTask?.cancel()
        previewUpgradeTask = nil
        guard queue.indices.contains(currentIndex) else { return }
        let track = queue[currentIndex]

        // 播放前自动检测 30 秒试听片段，自动升级为 YouTube Music 会员 / 自建曲库 / Audius 完整版
        if track.isPreview && !allowPreviewBypass {
            cleanupPlayer()
            currentTrack = track
            playbackError = nil
            currentTime = 0
            duration = track.duration
            bufferedTime = 0
            isBuffering = true
            isPlaying = true
            let idxSnapshot = currentIndex
            let trackIdSnapshot = track.id
            previewUpgradeTask = Task { @MainActor [weak self] in
                guard let self else { return }
                let upgraded = await self.resolveFullTrackIfPreview(track)
                guard !Task.isCancelled,
                      self.queue.indices.contains(idxSnapshot),
                      self.currentIndex == idxSnapshot,
                      self.queue[idxSnapshot].id == trackIdSnapshot else { return }
                if let full = upgraded {
                    self.queue[idxSnapshot] = full
                    self.startPlayingCurrentTrack(allowPreviewBypass: true)
                } else if self.onlineChannels.fullTracksOnly {
                    self.isBuffering = false
                    self.isPlaying = false
                    self.playbackError = "未找到「\(track.title)」的完整版音源（已开启仅播完整版，已拦截 30 秒试听）"
                    self.updateNowPlayingPlaybackState()
                } else {
                    self.startPlayingCurrentTrack(allowPreviewBypass: true)
                }
            }
            return
        }

        guard let url = URL(string: track.streamURL) else {
            playbackError = "无效的音频播放地址"
            return
        }

        cleanupPlayer()
        let micActive = isAnyMicVoiceActive()
        if !micActive {
            SpeechManager.shared.stopSpeaking(deactivateAudioSession: false)
            configurePlaybackAudioSession()
            isDuckedForVoice = false
        } else {
            isDuckedForVoice = true
        }

        currentTrack = track
        playbackError = nil
        currentTime = 0
        duration = track.duration
        bufferedTime = 0
        isBuffering = true
        isPlaying = true
        currentNowPlayingArtwork = nil

        recordHistory(track)
        loadLyrics(for: track)
        updateNowPlayingMetadata(for: track)

        var headers: [String: String] = ["User-Agent": "AntigravityMusic/1.0 (iOS)"]
        if let custom = track.customHeaders {
            for (k, v) in custom {
                headers[k] = v
            }
        }
        if track.source == .youtubeMusic || track.source == .vpsFolder {
            for (k, v) in APIClient.shared.authHeaders {
                headers[k] = v
            }
        }
        let asset = AVURLAsset(url: url, options: [
            "AVURLAssetHTTPHeaderFieldsKey": headers
        ])
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = track.isLiveStream ? 2.0 : 6.0

        let avPlayer = AVPlayer(playerItem: item)
        avPlayer.automaticallyWaitsToMinimizeStalling = true
        self.player = avPlayer
        if micActive {
            applyCoexistenceVolume(immediate: true)
        } else {
            avPlayer.volume = 1.0
            syncSpeakerGateMusicState()
        }

        itemStatusObs = item.observe(\.status, options: [.new]) { [weak self] observedItem, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch observedItem.status {
                case .readyToPlay:
                    let durSec = observedItem.duration.seconds
                    if durSec.isFinite && durSec > 0 {
                        self.duration = durSec
                        self.updateNowPlayingPlaybackState()
                    }
                    self.isBuffering = false
                case .failed:
                    self.isBuffering = false
                    self.isPlaying = false
                    self.playbackError = observedItem.error?.localizedDescription ?? "音频加载失败，请切换曲目或检查网络"
                    self.updateNowPlayingPlaybackState()
                case .unknown:
                    break
                @unknown default:
                    break
                }
            }
        }

        timeControlStatusObs = avPlayer.observe(\.timeControlStatus, options: [.new]) { [weak self] p, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch p.timeControlStatus {
                case .waitingToPlayAtSpecifiedRate:
                    self.isBuffering = true
                    self.syncSpeakerGateMusicState()
                case .playing:
                    self.isBuffering = false
                    self.isPlaying = true
                    self.syncSpeakerGateMusicState()
                    self.updateNowPlayingPlaybackState()
                case .paused:
                    self.isBuffering = false
                    self.isPlaying = false
                    self.syncSpeakerGateMusicState()
                    self.updateNowPlayingPlaybackState()
                @unknown default:
                    break
                }
            }
        }

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.nextTrack(userInitiated: false)
            }
        }

        failObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] note in
            let err = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            Task { @MainActor [weak self] in
                self?.isBuffering = false
                self?.isPlaying = false
                self?.playbackError = err?.localizedDescription ?? "音频流中断"
            }
        }

        let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
        timeObserver = avPlayer.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] cmTime in
            Task { @MainActor [weak self] in
                guard let self, !self.isScrubbing else { return }
                let sec = cmTime.seconds
                if sec.isFinite && sec >= 0 {
                    self.currentTime = sec
                    self.syncActiveLyricLine(at: sec)
                }
                if let currentItem = self.player?.currentItem {
                    let durSec = currentItem.duration.seconds
                    if durSec.isFinite && durSec > 0 && abs(self.duration - durSec) > 0.3 {
                        self.duration = durSec
                    }
                    if let range = currentItem.loadedTimeRanges.first?.timeRangeValue {
                        let end = CMTimeGetSeconds(range.start) + CMTimeGetSeconds(range.duration)
                        if end.isFinite && end >= 0 {
                            self.bufferedTime = end
                        }
                    }
                }
            }
        }

        avPlayer.play()
    }

    private func cleanupPlayer() {
        previewUpgradeTask?.cancel()
        previewUpgradeTask = nil
        if let obs = timeObserver, let p = player {
            p.removeTimeObserver(obs)
        }
        timeObserver = nil
        itemStatusObs?.invalidate()
        itemStatusObs = nil
        timeControlStatusObs?.invalidate()
        timeControlStatusObs = nil
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        if let failObserver {
            NotificationCenter.default.removeObserver(failObserver)
            self.failObserver = nil
        }
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
    }

    // MARK: - 歌词加载与实时同步

    func reloadLyrics() {
        guard let track = currentTrack else { return }
        lyricsCache.removeValue(forKey: track.id)
        loadLyrics(for: track)
    }

    private func loadLyrics(for track: MusicTrack) {
        lyricsTask?.cancel()
        activeLyricIndex = nil

        if let cached = lyricsCache[track.id] {
            lyricsState = cached
            syncActiveLyricLine(at: currentTime)
            return
        }

        lyricsState = .loading
        lyricsTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var resolved: MusicLyricsState? = nil
            if track.source == .youtubeMusic, let vid = track.serverSongId {
                resolved = await self.fetchYTMLyrics(videoId: vid, title: track.title, artist: track.artist)
            } else if track.source == .subsonic,
               let sid = track.serverId,
               let srv = self.selfHostedServers.first(where: { $0.id == sid }) {
                resolved = await self.selfHosted.fetchSubsonicLyrics(
                    server: srv,
                    songId: track.serverSongId,
                    title: track.title,
                    artist: track.artist
                )
            }
            let state: MusicLyricsState
            if let resolved {
                state = resolved
            } else if track.isLiveStream {
                state = .unavailable("电台直播流暂不提供同步歌词")
            } else {
                state = await self.catalog.fetchLyrics(trackName: track.title, artistName: track.artist)
            }
            guard !Task.isCancelled, self.currentTrack?.id == track.id else { return }
            self.lyricsCache[track.id] = state
            self.lyricsState = state
            self.syncActiveLyricLine(at: self.currentTime)
        }
    }

    private func syncActiveLyricLine(at time: Double) {
        if case .synced(let lines) = lyricsState {
            let idx = LRCParser.activeLineIndex(in: lines, at: time)
            if activeLyricIndex != idx {
                activeLyricIndex = idx
            }
        }
    }

    // MARK: - AVAudioSession 与系统锁屏控制中心

    private func configurePlaybackAudioSession() {
        // 若实时语音或听写正在占用麦克风，绝不强行切回 .playback 导致通话断麦
        guard !RealtimeVoiceManager.shared.isCallOngoing && !SpeechManager.shared.isRecording else { return }
        let session = AVAudioSession.sharedInstance()
        // 清理可能由语音通话/外放残留的扬声器强制覆盖或内置麦绑定，确保车载蓝牙 A2DP / 耳机立即接管输出
        try? session.overrideOutputAudioPort(.none)
        try? session.setPreferredInput(nil)
        do {
            try session.setCategory(.playback, mode: .default, policy: .longFormAudio, options: [])
            try session.setActive(true)
        } catch {
            do {
                try session.setCategory(.playback, mode: .default, options: [])
                try session.setActive(true)
            } catch {}
        }
    }

    private func setupAudioSessionObservers() {
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let info = note.userInfo,
                  let rawType = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }
            let rawOpts = info[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let opts = AVAudioSession.InterruptionOptions(rawValue: rawOpts)
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch type {
                case .began:
                    if self.isPlaying, let track = self.currentTrack {
                        self.voiceSuspensionSnapshot = VoiceSuspensionSnapshot(
                            trackId: track.id,
                            position: self.currentTime,
                            wasPlaying: true
                        )
                        self.isSuspendedByVoice = true
                        self.player?.pause()
                        self.isPlaying = false
                        self.updateNowPlayingPlaybackState()
                    }
                case .ended:
                    if !self.isAnyMicVoiceActive(),
                       let snap = self.voiceSuspensionSnapshot,
                       snap.wasPlaying,
                       (opts.contains(.shouldResume) || self.isSuspendedByVoice) {
                        self.resumeFromSnapshot(snap, upgradeToHiFiPlayback: true)
                    }
                @unknown default:
                    break
                }
            }
        }

        routeChangeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let rawReason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  let reason = AVAudioSession.RouteChangeReason(rawValue: rawReason) else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                if reason == .newDeviceAvailable {
                    // 新接入车载蓝牙 / 蓝牙耳机时清理可能残留的扬声器覆盖，让音乐无缝切至蓝牙播放
                    if !self.isAnyMicVoiceActive() && (self.isPlaying || self.currentTrack != nil) {
                        self.configurePlaybackAudioSession()
                    }
                    return
                }
                guard reason == .oldDeviceUnavailable else { return }
                // 实时语音通话中主动切换输出设备（例如蓝牙 <-> 扬声器/听筒）时不误暂停共存音乐
                if self.isDuckedForVoice && RealtimeVoiceManager.shared.isSwitchingAudioRoute {
                    return
                }
                if self.isPlaying == true {
                    self.pause()
                }
            }
        }
    }

    private func setupRemoteCommandCenter() {
        let cc = MPRemoteCommandCenter.shared()
        cc.playCommand.isEnabled = true
        cc.playCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in self?.resume() }
            return .success
        }
        cc.pauseCommand.isEnabled = true
        cc.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in self?.pause() }
            return .success
        }
        cc.togglePlayPauseCommand.isEnabled = true
        cc.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in self?.togglePlayPause() }
            return .success
        }
        cc.nextTrackCommand.isEnabled = true
        cc.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in self?.nextTrack(userInitiated: true) }
            return .success
        }
        cc.previousTrackCommand.isEnabled = true
        cc.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in self?.previousTrack() }
            return .success
        }
        cc.changePlaybackPositionCommand.isEnabled = true
        cc.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let posEvent = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let target = posEvent.positionTime
            Task { @MainActor [weak self] in self?.seek(to: target) }
            return .success
        }
    }

    private func updateNowPlayingMetadata(for track: MusicTrack) {
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: track.title,
            MPMediaItemPropertyArtist: track.artist,
            MPMediaItemPropertyAlbumTitle: track.album.isEmpty ? track.source.displayName : track.album,
            MPMediaItemPropertyPlaybackDuration: max(duration, track.duration),
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0
        ]
        if let art = currentNowPlayingArtwork {
            info[MPMediaItemPropertyArtwork] = art
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info

        artworkTask?.cancel()
        guard let artStr = track.artworkURL, let url = URL(string: artStr) else { return }
        let trackId = track.id
        artworkTask = Task { [weak self] in
            guard let img = await MusicArtworkLoader.load(url: url) else { return }
            let mediaArt = MPMediaItemArtwork(boundsSize: img.size) { _ in img }
            await MainActor.run { [weak self] in
                guard let self, self.currentTrack?.id == trackId else { return }
                self.currentNowPlayingArtwork = mediaArt
                self.updateNowPlayingPlaybackState()
            }
        }
    }

    private func updateNowPlayingPlaybackState() {
        guard let track = currentTrack else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        var info = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
        info[MPMediaItemPropertyTitle] = track.title
        info[MPMediaItemPropertyArtist] = track.artist
        info[MPMediaItemPropertyAlbumTitle] = track.album.isEmpty ? track.source.displayName : track.album
        info[MPMediaItemPropertyPlaybackDuration] = max(duration, track.duration)
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = currentTime
        info[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? 1.0 : 0.0
        if let art = currentNowPlayingArtwork {
            info[MPMediaItemPropertyArtwork] = art
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    // MARK: - 历史记录与本地持久化

    private func recordHistory(_ track: MusicTrack) {
        if let idx = history.firstIndex(where: { $0.track.id == track.id }) {
            var entry = history.remove(at: idx)
            entry.track = track
            entry.playedAt = Date()
            entry.playCount += 1
            history.insert(entry, at: 0)
        } else {
            let entry = MusicHistoryEntry(id: track.id, track: track, playedAt: Date(), playCount: 1)
            history.insert(entry, at: 0)
        }
        if history.count > 100 {
            history = Array(history.prefix(100))
        }
        savePersistedState()
    }

    private func loadPersistedState() {
        let ud = UserDefaults.standard
        let decoder = JSONDecoder()
        if let d = ud.data(forKey: kHistoryKey), let val = try? decoder.decode([MusicHistoryEntry].self, from: d) {
            history = val
        }
        if let d = ud.data(forKey: kLikedKey), let val = try? decoder.decode([MusicTrack].self, from: d) {
            likedTracks = val
        }
        if let d = ud.data(forKey: kPlaylistsKey), let val = try? decoder.decode([MusicPlaylist].self, from: d) {
            customPlaylists = val
        }
        if let arr = ud.stringArray(forKey: kRecentSearchKey) {
            recentSearches = arr
        }
        if let raw = ud.string(forKey: kRepeatModeKey), let mode = MusicRepeatMode(rawValue: raw) {
            repeatMode = mode
        }
        isShuffled = ud.bool(forKey: kShuffleKey)
        if ud.object(forKey: kVoiceCoexistenceKey) != nil {
            allowVoiceCoexistence = ud.bool(forKey: kVoiceCoexistenceKey)
        } else {
            allowVoiceCoexistence = true
        }
        let savedVol = ud.double(forKey: kVoiceBGMVolumeKey)
        if savedVol >= 0.05 && savedVol <= 0.85 {
            voiceBGMVolume = Float(savedVol)
        }
        if let d = ud.data(forKey: kSelfHostedServersKey),
           let val = try? decoder.decode([SelfHostedMusicServer].self, from: d) {
            selfHostedServers = val
        }
        if let d = ud.data(forKey: kOnlineChannelsKey),
           let val = try? decoder.decode(MusicOnlineChannelsConfig.self, from: d) {
            onlineChannels = val
        }
    }

    private func savePersistedState() {
        let ud = UserDefaults.standard
        let encoder = JSONEncoder()
        if let d = try? encoder.encode(history) { ud.set(d, forKey: kHistoryKey) }
        if let d = try? encoder.encode(likedTracks) { ud.set(d, forKey: kLikedKey) }
        if let d = try? encoder.encode(customPlaylists) { ud.set(d, forKey: kPlaylistsKey) }
        if let d = try? encoder.encode(selfHostedServers) { ud.set(d, forKey: kSelfHostedServersKey) }
        if let d = try? encoder.encode(onlineChannels) { ud.set(d, forKey: kOnlineChannelsKey) }
        ud.set(recentSearches, forKey: kRecentSearchKey)
        ud.set(repeatMode.rawValue, forKey: kRepeatModeKey)
        ud.set(isShuffled, forKey: kShuffleKey)
    }

    // MARK: - 实时语音音乐唤醒与控制统一入口（默认方案 2：留着语音不断 + 低音 BGM 共存）

    func handleVoiceMusicCommand(
        action rawAction: String,
        query: String? = nil,
        source rawSource: String? = nil,
        bgmVolume: Double? = nil,
        volumeDirection: String? = nil,
        keepVoice: Bool = true,
        openUI: Bool = false
    ) async -> [String: Any] {
        let action = rawAction.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let q = query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        // 每次语音音乐指令前确保 YTM 会员状态已同步，避免未打开播放器时漏走 YTM 完整曲库
        await ensureYTMStatusChecked()

        if let v = bgmVolume {
            let clamped = Float(max(0.05, min(0.85, v)))
            voiceBGMVolume = clamped
            if isPlaying || isDuckedForVoice {
                if isAnyMicVoiceActive() {
                    applyCoexistenceVolume(immediate: true)
                } else {
                    player?.volume = min(1.0, clamped)
                }
            }
        } else if let dir = volumeDirection?.lowercased() {
            if dir.contains("up") || dir.contains("loud") || dir.contains("大") || dir.contains("高") {
                voiceBGMVolume = min(0.85, voiceBGMVolume + 0.12)
            } else if dir.contains("down") || dir.contains("quiet") || dir.contains("low") || dir.contains("小") || dir.contains("低") {
                voiceBGMVolume = max(0.05, voiceBGMVolume - 0.10)
            }
            if (isPlaying || isDuckedForVoice) && !isAnyMicVoiceActive() {
                player?.volume = min(1.0, voiceBGMVolume)
            }
        }

        if openUI {
            RealtimeVoiceManager.shared.minimizeToFloating()
            DeepLinkRouter.shared.enqueue(.music)
        }

        func playInVoiceMode(track: MusicTrack, inQueue list: [MusicTrack]) async -> Bool {
            var targetTrack = track
            var targetQueue = list
            if targetTrack.isPreview {
                if let upgraded = await resolveFullTrackIfPreview(targetTrack) {
                    targetTrack = upgraded
                    if let idx = targetQueue.firstIndex(where: { $0.id == track.id }) {
                        targetQueue[idx] = upgraded
                    } else {
                        targetQueue.insert(upgraded, at: 0)
                    }
                } else if onlineChannels.fullTracksOnly {
                    return false
                }
            }
            if keepVoice {
                if !allowVoiceCoexistence { allowVoiceCoexistence = true }
                activeVoiceSources.insert(.realtimeVoice)
            }
            play(track: targetTrack, inQueue: targetQueue)
            if keepVoice {
                isDuckedForVoice = true
                applyCoexistenceVolume(immediate: true)
                syncSpeakerGateMusicState()
                notifyVoiceAudioSessionActivated(.realtimeVoice)
            }
            return true
        }

        switch action {
        case "pause":
            pause()
            return [
                "ok": true,
                "action": "pause",
                "message": "已暂停播放"
            ]

        case "resume":
            if currentTrack != nil {
                if keepVoice {
                    if !allowVoiceCoexistence { allowVoiceCoexistence = true }
                    activeVoiceSources.insert(.realtimeVoice)
                    resumeInCoexistenceIfNeeded(targetVolume: voiceBGMVolume)
                } else {
                    resume()
                }
                return trackPayload(action: "resume", keepVoice: keepVoice)
            }
            if let recent = history.first(where: { !onlineChannels.fullTracksOnly || !$0.track.isPreview }) ?? history.first {
                let played = await playInVoiceMode(track: recent.track, inQueue: history.map(\.track))
                if played { return trackPayload(action: "resume_history", keepVoice: keepVoice) }
            }
            await loadHomeIfNeeded()
            let ytmHomeTracks: [MusicTrack] = ytmShelves.flatMap { sh in
                sh.items.compactMap { if case .track(let t) = $0 { return t }; return nil }
            }
            let pool = !ytmHomeTracks.isEmpty ? ytmHomeTracks : (!selfHostedQuickPicks.isEmpty ? selfHostedQuickPicks : quickPicks.filter { !$0.isPreview })
            if let first = pool.first {
                let played = await playInVoiceMode(track: first, inQueue: pool)
                if played { return trackPayload(action: "play_recommended", keepVoice: keepVoice) }
            }
            return ["ok": false, "error": "当前没有待继续播放的完整版歌曲"]

        case "stop":
            stop()
            return ["ok": true, "action": "stop", "message": "已停止音乐播放"]

        case "next":
            if queue.isEmpty {
                await loadHomeIfNeeded()
                let ytmHomeTracks: [MusicTrack] = ytmShelves.flatMap { sh in
                    sh.items.compactMap { if case .track(let t) = $0 { return t }; return nil }
                }
                let pool = !ytmHomeTracks.isEmpty ? ytmHomeTracks : (!selfHostedQuickPicks.isEmpty ? selfHostedQuickPicks : quickPicks.filter { !$0.isPreview })
                guard let first = pool.first else {
                    return ["ok": false, "error": "当前播放队列为空"]
                }
                let played = await playInVoiceMode(track: first, inQueue: pool)
                if played { return trackPayload(action: "next", keepVoice: keepVoice) }
                return ["ok": false, "error": "未找到可播放的完整版曲目"]
            }
            nextTrack(userInitiated: true)
            if keepVoice {
                isDuckedForVoice = true
                applyCoexistenceVolume(immediate: true)
            }
            return trackPayload(action: "next", keepVoice: keepVoice)

        case "previous", "prev":
            guard !queue.isEmpty else {
                return ["ok": false, "error": "当前播放队列为空"]
            }
            previousTrack()
            if keepVoice {
                isDuckedForVoice = true
                applyCoexistenceVolume(immediate: true)
            }
            return trackPayload(action: "previous", keepVoice: keepVoice)

        case "volume":
            return [
                "ok": true,
                "action": "volume",
                "bgm_volume_percent": Int((voiceBGMVolume * 100).rounded()),
                "message": "已把语音背景音乐音量调到 \(Int((voiceBGMVolume * 100).rounded()))%"
            ]

        case "open_player":
            RealtimeVoiceManager.shared.minimizeToFloating()
            DeepLinkRouter.shared.enqueue(.music)
            return [
                "ok": true,
                "action": "open_player",
                "message": "已把语音收成悬浮球并打开音乐播放器"
            ]

        case "status":
            if let t = currentTrack {
                return [
                    "ok": true,
                    "action": "status",
                    "playing": isPlaying,
                    "title": t.title,
                    "artist": t.artist,
                    "source": t.source.displayName,
                    "is_preview": t.isPreview,
                    "elapsed": MusicTrack.formatTime(currentTime),
                    "duration": t.formattedDuration,
                    "bgm_volume_percent": Int((voiceBGMVolume * 100).rounded()),
                    "coexistence_enabled": allowVoiceCoexistence
                ]
            }
            return ["ok": true, "action": "status", "playing": false, "message": "当前没有在播放音乐"]

        case "list_sources":
            let srvSummary = selfHostedServers.map { "\($0.name)(\($0.kind.shortTag), \($0.isEnabled ? "已启用" : "已停用"))" }
            var onlineList: [String] = []
            if ytmStatus.connected { onlineList.append("YouTube Music 会员完整曲库（\(ytmStatus.accountName)）") }
            if onlineChannels.enableAudius { onlineList.append("Audius 完整曲库") }
            if !onlineChannels.fullTracksOnly && onlineChannels.enableITunes { onlineList.append("Apple 试听") }
            if !onlineChannels.fullTracksOnly && onlineChannels.enableDeezer { onlineList.append("Deezer 试听") }
            if onlineChannels.enableRadio { onlineList.append("24/7 在线电台") }
            return [
                "ok": true,
                "action": "list_sources",
                "full_tracks_only": onlineChannels.fullTracksOnly,
                "ytm_connected": ytmStatus.connected,
                "self_hosted_servers": srvSummary,
                "online_channels": onlineList
            ]

        case "play_liked":
            if ytmStatus.connected && ytmLikedSongs.isEmpty {
                await loadYTMLibrary(force: false)
            }
            let likedPool = !ytmLikedSongs.isEmpty ? ytmLikedSongs : likedTracks
            guard let first = likedPool.first else {
                return ["ok": false, "error": "你还没有收藏任何喜欢的歌曲"]
            }
            let played = await playInVoiceMode(track: first, inQueue: likedPool)
            if played { return trackPayload(action: "play_liked", keepVoice: keepVoice) }
            return ["ok": false, "error": "未找到该喜欢歌曲的完整版音源（已拦截 30 秒试听）"]

        case "play_history":
            guard let first = history.first else {
                return ["ok": false, "error": "最近还没有播放历史"]
            }
            let played = await playInVoiceMode(track: first.track, inQueue: history.map(\.track))
            if played { return trackPayload(action: "play_history", keepVoice: keepVoice) }
            return ["ok": false, "error": "未找到最近播放曲目的完整版音源（已拦截 30 秒试听）"]

        case "play_playlist":
            await loadHomeIfNeeded()
            if ytmStatus.connected && ytmLibraryPlaylists.isEmpty {
                await loadYTMLibrary(force: false)
            }
            let allPlaylists = ytmLibraryPlaylists + customPlaylists + selfHostedPlaylists + featuredPlaylists + audiusPlaylists + (onlineChannels.fullTracksOnly ? [] : deezerPlaylists)
            let targetPlaylist: MusicPlaylist?
            if q.isEmpty {
                targetPlaylist = ytmLibraryPlaylists.first ?? selfHostedPlaylists.first ?? customPlaylists.first ?? featuredPlaylists.first ?? audiusPlaylists.first
            } else {
                let lower = q.lowercased()
                targetPlaylist = allPlaylists.first(where: {
                    $0.title.lowercased().contains(lower) || $0.subtitle.lowercased().contains(lower) || $0.curator.lowercased().contains(lower)
                })
            }
            if let pl = targetPlaylist {
                let tracks = await fetchTracks(for: pl)
                if let first = tracks.first(where: { !$0.isPreview }) ?? tracks.first {
                    let played = await playInVoiceMode(track: first, inQueue: tracks)
                    if played {
                        var res = trackPayload(action: "play_playlist", keepVoice: keepVoice)
                        res["playlist"] = pl.title
                        res["queue_count"] = tracks.count
                        return res
                    }
                }
            }
            // 若没匹配到同名歌单，自动按关键词搜歌播放
            if !q.isEmpty {
                let results = await searchAcrossChannels(query: q, filter: resolveVoiceSearchFilter(rawSource).filter, serverKindHint: resolveVoiceSearchFilter(rawSource).kindHint)
                if let first = results.first(where: { !$0.isPreview }) ?? results.first {
                    let played = await playInVoiceMode(track: first, inQueue: results)
                    if played { return trackPayload(action: "play", keepVoice: keepVoice) }
                }
            }
            return ["ok": false, "error": "没有找到匹配「\(q)」的可播放完整版歌单或歌曲"]

        default:
            // "play" 或默认点播
            if q.isEmpty {
                if currentTrack != nil {
                    if keepVoice {
                        if !allowVoiceCoexistence { allowVoiceCoexistence = true }
                        activeVoiceSources.insert(.realtimeVoice)
                        resumeInCoexistenceIfNeeded(targetVolume: voiceBGMVolume)
                    } else {
                        resume()
                    }
                    return trackPayload(action: "resume", keepVoice: keepVoice)
                }
                await loadHomeIfNeeded()
                let resolved = resolveVoiceSearchFilter(rawSource)
                let ytmHomeTracks: [MusicTrack] = ytmShelves.flatMap { shelf in
                    shelf.items.compactMap { if case .track(let t) = $0 { return t }; return nil }
                }
                let pool: [MusicTrack]
                switch resolved.filter {
                case .youtubeMusic:
                    pool = !ytmHomeTracks.isEmpty ? ytmHomeTracks : ytmLikedSongs
                case .selfHosted:
                    pool = selfHostedQuickPicks
                case .radio:
                    pool = radioStations
                default:
                    pool = !ytmHomeTracks.isEmpty
                        ? ytmHomeTracks
                        : (!selfHostedQuickPicks.isEmpty ? selfHostedQuickPicks : (!quickPicks.isEmpty ? quickPicks.filter { !$0.isPreview } : radioStations))
                }
                if let first = pool.first {
                    let played = await playInVoiceMode(track: first, inQueue: pool)
                    if played { return trackPayload(action: "play_recommended", keepVoice: keepVoice) }
                }
                return ["ok": false, "error": "暂时没有拉取到完整版推荐曲目，请检查 YouTube Music 会员或音源配置"]
            }

            let resolved = resolveVoiceSearchFilter(rawSource)
            let results = await searchAcrossChannels(query: q, filter: resolved.filter, serverKindHint: resolved.kindHint)
            if let first = results.first(where: { !$0.isPreview }) ?? results.first {
                let played = await playInVoiceMode(track: first, inQueue: results)
                if played { return trackPayload(action: "play", keepVoice: keepVoice) }
                return ["ok": false, "error": "仅找到「\(q)」的 30 秒试听片段，当前已开启仅播完整版；请确认 YouTube Music 会员已连接"]
            }
            return ["ok": false, "error": "在当前完整版音源中没有搜到「\(q)」"]
        }
    }

    private func resolveVoiceSearchFilter(_ rawSource: String?) -> (filter: MusicSearchFilter, kindHint: SelfHostedServerKind?) {
        let s = (rawSource ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch s {
        case "youtube_music", "ytm", "youtube", "油管":
            return (.youtubeMusic, nil)
        case "navidrome", "subsonic":
            return (.selfHosted, .subsonic)
        case "jellyfin", "emby":
            return (.selfHosted, .jellyfin)
        case "vps", "vps_folder", "local":
            return (.selfHosted, .vpsFolder)
        case "m3u", "m3u8":
            return (.selfHosted, .m3uFeed)
        case "self_hosted", "selfhosted", "server", "自建":
            return (.selfHosted, nil)
        case "audius":
            return (.audius, nil)
        case "itunes", "apple":
            // 开启「仅播完整版」时自动重定向至综合完整版源（YTM 会员 / 自建 / Audius），绝不落入 30 秒试听
            return (onlineChannels.fullTracksOnly ? .all : .itunes, nil)
        case "deezer":
            return (onlineChannels.fullTracksOnly ? .all : .deezer, nil)
        case "radio", "电台":
            return (.radio, nil)
        default:
            return (.all, nil)
        }
    }

    private func trackPayload(action: String, keepVoice: Bool) -> [String: Any] {
        guard let t = currentTrack else {
            return ["ok": true, "action": action]
        }
        return [
            "ok": true,
            "action": action,
            "title": t.title,
            "artist": t.artist,
            "source": t.source.displayName,
            "duration": t.formattedDuration,
            "is_preview": t.isPreview,
            "is_live": t.isLiveStream,
            "keep_voice": keepVoice,
            "bgm_volume_percent": Int((voiceBGMVolume * 100).rounded()),
            "note": keepVoice
                ? "已以低音量背景音乐开始播放完整版曲目，通话保持不断。请简短自然地告诉用户正在播放哪首歌，不要念 URL。"
                : "已开始播放完整版曲目，将在你说完简短确认后自动挂断语音、恢复全音量高音质播放。"
        ]
    }
}

// MARK: - 封面异步缓存加载器（并发限流 + ImageIO 下采样 + 复用 ImageCache 内存/磁盘缓存）

private actor MusicArtworkLoadLimiter {
    static let shared = MusicArtworkLoadLimiter()
    private let maxConcurrent = 6
    private var running = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        if running < maxConcurrent {
            running += 1
            return
        }
        await withCheckedContinuation { cont in
            waiters.append(cont)
        }
    }

    func release() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.resume()
        } else {
            running = max(0, running - 1)
        }
    }
}

enum MusicArtworkLoader {
    static func load(url: URL, maxPixelSize: CGFloat = 320) async -> UIImage? {
        let bucket = max(64, Int((maxPixelSize / 64.0).rounded()) * 64)
        let memKey = "music-art|\(bucket)|\(url.absoluteString)"
        let diskKey = "music-art|\(url.absoluteString)"
        if let mem = ImageCache.shared.get(key: memKey) {
            return mem
        }
        if let disk = ImageCache.shared.loadFromDisk(key: diskKey, maxPixelSize: CGFloat(bucket)) {
            ImageCache.shared.set(disk, forKey: memKey)
            return disk
        }

        await MusicArtworkLoadLimiter.shared.acquire()
        defer { Task { await MusicArtworkLoadLimiter.shared.release() } }

        if let mem = ImageCache.shared.get(key: memKey) {
            return mem
        }
        var req = URLRequest(url: url, timeoutInterval: 12)
        req.setValue("AntigravityMusic/1.0", forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let img = ImageCache.decodeDownsampled(data: data, maxPixelSize: CGFloat(bucket)) else {
            return nil
        }
        ImageCache.shared.set(img, forKey: memKey)
        ImageCache.shared.saveToDisk(data, forKey: diskKey)
        return img
    }
}

// MARK: - 多源在线曲库、歌单与同步歌词服务（Audius + iTunes + Deezer + LRCLIB）

private final class MusicCatalogService {
    private let session: URLSession

    init() {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 12
        cfg.timeoutIntervalForResource = 20
        cfg.httpAdditionalHeaders = ["User-Agent": "AntigravityMusic/1.0 (iOS)"]
        self.session = URLSession(configuration: cfg)
    }

    private func fetchJSON(_ urlString: String) async -> Any? {
        guard let url = URL(string: urlString) else { return nil }
        guard let (data, resp) = try? await session.data(from: url),
              let http = resp as? HTTPURLResponse,
              (200...299).contains(http.statusCode) else { return nil }
        return try? JSONSerialization.jsonObject(with: data, options: [])
    }

    // MARK: Audius（完整免费音频流 + 热门歌单）

    func fetchAudiusTrendingTracks(limit: Int) async -> [MusicTrack] {
        guard let obj = await fetchJSON("https://api.audius.co/v1/tracks/trending?limit=\(limit)") as? [String: Any],
              let list = obj["data"] as? [[String: Any]] else { return [] }
        return list.compactMap(parseAudiusTrack)
    }

    func searchAudius(query: String, limit: Int) async -> [MusicTrack] {
        guard let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let obj = await fetchJSON("https://api.audius.co/v1/tracks/search?query=\(encoded)&limit=\(limit)") as? [String: Any],
              let list = obj["data"] as? [[String: Any]] else { return [] }
        return list.compactMap(parseAudiusTrack)
    }

    func fetchAudiusTrendingPlaylists(limit: Int) async -> [MusicPlaylist] {
        guard let obj = await fetchJSON("https://api.audius.co/v1/playlists/trending?limit=\(limit)") as? [String: Any],
              let list = obj["data"] as? [[String: Any]] else { return [] }
        return list.compactMap { item in
            guard let id = item["id"] as? String,
                  let name = item["playlist_name"] as? String, !name.isEmpty else { return nil }
            let user = item["user"] as? [String: Any]
            let curator = (user?["name"] as? String) ?? "Audius"
            let desc = (item["description"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let art = pickAudiusArtwork(item["artwork"] as? [String: Any])
            let count = (item["track_count"] as? Int)
                ?? (item["playlist_contents"] as? [[String: Any]])?.count
                ?? 0
            return MusicPlaylist(
                id: "audius-pl-\(id)",
                title: name,
                subtitle: desc.isEmpty ? "Audius 热门完整歌单" : desc,
                curator: curator,
                artworkURL: art,
                kind: .audiusRemote,
                remoteId: id,
                trackCount: count
            )
        }
    }

    func fetchAudiusPlaylistTracks(playlistId: String) async -> [MusicTrack] {
        guard let obj = await fetchJSON("https://api.audius.co/v1/playlists/\(playlistId)/tracks") as? [String: Any],
              let list = obj["data"] as? [[String: Any]] else { return [] }
        return list.compactMap(parseAudiusTrack)
    }

    private func parseAudiusTrack(_ item: [String: Any]) -> MusicTrack? {
        if let streamable = item["is_streamable"] as? Bool, !streamable { return nil }
        if let gated = item["is_stream_gated"] as? Bool, gated { return nil }
        guard let id = item["id"] as? String, !id.isEmpty,
              let title = item["title"] as? String, !title.isEmpty else { return nil }
        let user = item["user"] as? [String: Any]
        let artist = (user?["name"] as? String) ?? "Unknown Artist"
        let duration = (item["duration"] as? Double) ?? Double(item["duration"] as? Int ?? 0)
        let genre = item["genre"] as? String
        let artwork = pickAudiusArtwork(item["artwork"] as? [String: Any])
        return MusicTrack(
            id: "audius-\(id)",
            title: title,
            artist: artist,
            album: genre ?? "Audius",
            artworkURL: artwork,
            streamURL: "https://api.audius.co/v1/tracks/\(id)/stream",
            duration: duration,
            source: .audius,
            isPreview: false,
            genre: genre
        )
    }

    private func pickAudiusArtwork(_ dict: [String: Any]?) -> String? {
        guard let dict else { return nil }
        return (dict["480x480"] as? String)
            ?? (dict["1000x1000"] as? String)
            ?? (dict["150x150"] as? String)
    }

    // MARK: Deezer（全球排行榜与精选歌单）

    func fetchDeezerChartTracks(limit: Int) async -> [MusicTrack] {
        guard let obj = await fetchJSON("https://api.deezer.com/chart/0/tracks?limit=\(limit)") as? [String: Any],
              let list = obj["data"] as? [[String: Any]] else { return [] }
        return list.compactMap(parseDeezerTrack)
    }

    func fetchDeezerChartPlaylists(limit: Int) async -> [MusicPlaylist] {
        guard let obj = await fetchJSON("https://api.deezer.com/chart/0/playlists?limit=\(limit)") as? [String: Any],
              let list = obj["data"] as? [[String: Any]] else { return [] }
        return list.compactMap { item in
            guard let idNum = item["id"] as? NSNumber,
                  let title = item["title"] as? String, !title.isEmpty else { return nil }
            let user = item["user"] as? [String: Any]
            let curator = (user?["name"] as? String) ?? "Deezer"
            let art = (item["picture_big"] as? String)
                ?? (item["picture_xl"] as? String)
                ?? (item["picture_medium"] as? String)
            let nb = item["nb_tracks"] as? Int ?? 0
            let rid = idNum.stringValue
            return MusicPlaylist(
                id: "deezer-pl-\(rid)",
                title: title,
                subtitle: "Deezer 热门歌单 · \(nb) 首",
                curator: curator,
                artworkURL: art,
                kind: .deezerRemote,
                remoteId: rid,
                trackCount: nb
            )
        }
    }

    func fetchDeezerPlaylistTracks(playlistId: String) async -> [MusicTrack] {
        guard let obj = await fetchJSON("https://api.deezer.com/playlist/\(playlistId)/tracks?limit=40") as? [String: Any],
              let list = obj["data"] as? [[String: Any]] else { return [] }
        return list.compactMap(parseDeezerTrack)
    }

    func searchDeezer(query: String, limit: Int) async -> [MusicTrack] {
        guard let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let obj = await fetchJSON("https://api.deezer.com/search?q=\(encoded)&limit=\(limit)") as? [String: Any],
              let list = obj["data"] as? [[String: Any]] else { return [] }
        return list.compactMap(parseDeezerTrack)
    }

    private func parseDeezerTrack(_ item: [String: Any]) -> MusicTrack? {
        guard let idNum = item["id"] as? NSNumber,
              let title = item["title"] as? String, !title.isEmpty,
              let preview = item["preview"] as? String, !preview.isEmpty else { return nil }
        let artist = (item["artist"] as? [String: Any])?["name"] as? String ?? "Unknown Artist"
        let albumObj = item["album"] as? [String: Any]
        let albumTitle = albumObj?["title"] as? String ?? ""
        let art = (albumObj?["cover_big"] as? String)
            ?? (albumObj?["cover_xl"] as? String)
            ?? (albumObj?["cover_medium"] as? String)
        return MusicTrack(
            id: "deezer-\(idNum.stringValue)",
            title: title,
            artist: artist,
            album: albumTitle,
            artworkURL: art,
            streamURL: preview,
            duration: 30,
            source: .deezer,
            isPreview: true
        )
    }

    // MARK: iTunes Search API（丰富华语与全球曲库）

    func searchITunes(query: String, limit: Int) async -> [MusicTrack] {
        guard let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else { return [] }
        let hasCJK = query.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }
        let country = hasCJK ? "tw" : "us"
        let urlStr = "https://itunes.apple.com/search?term=\(encoded)&media=music&entity=song&country=\(country)&limit=\(limit)"
        guard let obj = await fetchJSON(urlStr) as? [String: Any],
              let list = obj["results"] as? [[String: Any]] else { return [] }

        return list.compactMap { item in
            guard let idNum = item["trackId"] as? NSNumber,
                  let title = item["trackName"] as? String, !title.isEmpty,
                  let preview = item["previewUrl"] as? String, !preview.isEmpty else { return nil }
            let artist = item["artistName"] as? String ?? "Unknown Artist"
            let album = item["collectionName"] as? String ?? ""
            let genre = item["primaryGenreName"] as? String
            let rawArt = item["artworkUrl100"] as? String
            let hiResArt = rawArt?.replacingOccurrences(of: "100x100bb", with: "600x600bb")
            return MusicTrack(
                id: "itunes-\(idNum.stringValue)",
                title: title,
                artist: artist,
                album: album,
                artworkURL: hiResArt,
                streamURL: preview,
                duration: 30,
                source: .itunes,
                isPreview: true,
                genre: genre
            )
        }
    }

    // MARK: LRCLIB 时间轴同步歌词

    func fetchLyrics(trackName: String, artistName: String) async -> MusicLyricsState {
        let cleanTitle = sanitizeTrackQuery(trackName)
        let cleanArtist = sanitizeTrackQuery(artistName)

        // 1. 优先精确匹配 /api/get
        var comp = URLComponents(string: "https://lrclib.net/api/get")
        comp?.queryItems = [
            URLQueryItem(name: "track_name", value: cleanTitle),
            URLQueryItem(name: "artist_name", value: cleanArtist)
        ]
        if let u = comp?.url?.absoluteString,
           let obj = await fetchJSON(u) as? [String: Any],
           let state = extractLyricsState(from: obj) {
            return state
        }

        // 2. 降级模糊搜索 /api/search（歌名 + 歌手）
        var searchComp = URLComponents(string: "https://lrclib.net/api/search")
        searchComp?.queryItems = [URLQueryItem(name: "q", value: "\(cleanTitle) \(cleanArtist)")]
        if let u = searchComp?.url?.absoluteString,
           let arr = await fetchJSON(u) as? [[String: Any]] {
            if let bestSynced = arr.first(where: { !((($0["syncedLyrics"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) }),
               let state = extractLyricsState(from: bestSynced) {
                return state
            }
            if let first = arr.first, let state = extractLyricsState(from: first) {
                return state
            }
        }

        // 3. 仅按歌名二次兜底（适配部分独立/翻唱曲目）
        if !cleanTitle.isEmpty {
            var titleComp = URLComponents(string: "https://lrclib.net/api/search")
            titleComp?.queryItems = [URLQueryItem(name: "track_name", value: cleanTitle)]
            if let u = titleComp?.url?.absoluteString,
               let arr = await fetchJSON(u) as? [[String: Any]] {
                if let bestSynced = arr.first(where: { !((($0["syncedLyrics"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) }),
                   let state = extractLyricsState(from: bestSynced) {
                    return state
                }
                if let first = arr.first, let state = extractLyricsState(from: first) {
                    return state
                }
            }
        }

        return .unavailable("这首歌暂未匹配到歌词，可能是纯音乐或独立新曲")
    }

    private func extractLyricsState(from obj: [String: Any]) -> MusicLyricsState? {
        if let synced = obj["syncedLyrics"] as? String, !synced.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let parsed = LRCParser.parse(synced)
            if !parsed.isEmpty {
                return .synced(parsed)
            }
        }
        if let plain = obj["plainLyrics"] as? String, !plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let lines = plain
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            if !lines.isEmpty {
                return .plain(lines)
            }
        }
        if let inst = obj["instrumental"] as? Bool, inst {
            return .unavailable("纯音乐，请静心欣赏旋律 ♪")
        }
        return nil
    }

    private func sanitizeTrackQuery(_ text: String) -> String {
        var s = text
        let patterns = [
            #"\s*[\(\[（【][^)\]）】]*[\)\]）】]"#,
            #"\s*[-–—|/]\s*(?:live|dj|remix|cover|official.*|完整版|女声版|男声版|粤语版|纯享版).*$"#
        ]
        for pat in patterns {
            if let regex = try? NSRegularExpression(pattern: pat, options: [.caseInsensitive]) {
                s = regex.stringByReplacingMatches(in: s, options: [], range: NSRange(location: 0, length: (s as NSString).length), withTemplate: "")
            }
        }
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? text.trimmingCharacters(in: .whitespacesAndNewlines) : trimmed
    }
}
