import Foundation

// MARK: - 音乐数据源与曲目模型

enum MusicSource: String, Codable, CaseIterable, Hashable {
    case youtubeMusic
    case subsonic
    case jellyfin
    case vpsFolder
    case m3uFeed
    case audius
    case deezer
    case itunes
    case radio
    case custom

    var displayName: String {
        switch self {
        case .youtubeMusic: return "YouTube Music"
        case .subsonic: return "Navidrome/Subsonic"
        case .jellyfin: return "Jellyfin/Emby"
        case .vpsFolder: return "VPS 曲库"
        case .m3uFeed: return "M3U 歌单"
        case .audius: return "Audius"
        case .deezer: return "Deezer"
        case .itunes: return "Apple"
        case .radio: return "音乐电台"
        case .custom: return "自定义"
        }
    }

    var badgeText: String {
        switch self {
        case .youtubeMusic: return "YTM"
        case .subsonic, .jellyfin: return "自建"
        case .vpsFolder: return "VPS"
        case .m3uFeed: return "自建源"
        case .audius: return "完整"
        case .deezer, .itunes: return "试听"
        case .radio: return "直播"
        case .custom: return "直链"
        }
    }

    var isSelfHosted: Bool {
        switch self {
        case .subsonic, .jellyfin, .vpsFolder, .m3uFeed:
            return true
        default:
            return false
        }
    }
}

enum MusicSearchFilter: String, CaseIterable, Identifiable {
    case all = "全部"
    case youtubeMusic = "YouTube Music"
    case selfHosted = "自建曲库"
    case audius = "完整曲目"
    case itunes = "华语/全球"
    case deezer = "Deezer"
    case radio = "音乐电台"

    var id: String { rawValue }
}

// MARK: - YouTube Music 会员状态与首页数据结构

struct YTMStatusInfo: Equatable {
    var connected: Bool = false
    var accountName: String = ""
    var channelHandle: String = ""
    var cookieCount: Int = 0
}

struct YTMHomeMood: Identifiable, Hashable {
    var id: String { params }
    let title: String
    let params: String
}

enum YTMHomeShelfStyle: String {
    case video
    case music
    case playlist
}

enum YTMHomeShelfItem: Identifiable, Hashable {
    case track(MusicTrack)
    case playlist(MusicPlaylist)

    var id: String {
        switch self {
        case .track(let t): return "t-\(t.id)"
        case .playlist(let p): return "p-\(p.id)"
        }
    }
}

struct YTMHomeShelf: Identifiable, Hashable {
    let id: String
    let title: String
    let style: YTMHomeShelfStyle
    let items: [YTMHomeShelfItem]
}

// MARK: - 自建音乐服务器与多渠道配置

enum SelfHostedServerKind: String, Codable, CaseIterable, Identifiable, Hashable {
    case subsonic
    case jellyfin
    case vpsFolder
    case m3uFeed

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .subsonic: return "Navidrome / Subsonic"
        case .jellyfin: return "Jellyfin / Emby"
        case .vpsFolder: return "VPS 本地目录曲库"
        case .m3uFeed: return "M3U / M3U8 歌单源"
        }
    }

    var shortTag: String {
        switch self {
        case .subsonic: return "Subsonic"
        case .jellyfin: return "Jellyfin"
        case .vpsFolder: return "VPS"
        case .m3uFeed: return "M3U"
        }
    }

    var iconName: String {
        switch self {
        case .subsonic: return "server.rack"
        case .jellyfin: return "tv.and.mediabox"
        case .vpsFolder: return "folder.badge.gearshape"
        case .m3uFeed: return "list.bullet.rectangle"
        }
    }

    var musicSource: MusicSource {
        switch self {
        case .subsonic: return .subsonic
        case .jellyfin: return .jellyfin
        case .vpsFolder: return .vpsFolder
        case .m3uFeed: return .m3uFeed
        }
    }

    var urlPlaceholder: String {
        switch self {
        case .subsonic: return "https://music.example.com"
        case .jellyfin: return "https://jellyfin.example.com"
        case .vpsFolder: return "/root/music"
        case .m3uFeed: return "https://example.com/playlist.m3u8"
        }
    }

    var hintText: String {
        switch self {
        case .subsonic:
            return "兼容 Navidrome、Subsonic、Airsonic、Gonic、LMS 等 OpenSubsonic 协议服务器，支持完整无损流、歌单、封面与歌词。"
        case .jellyfin:
            return "兼容 Jellyfin / Emby 媒体服务器，支持填写 API Key 或使用账号密码直连，自动同步全库曲目与歌单。"
        case .vpsFolder:
            return "直连当前已登录的 Antigravity VPS，自动扫描指定目录下的 MP3 / M4A / FLAC / WAV / AAC 音频文件，子文件夹自动成歌单。"
        case .m3uFeed:
            return "导入任意公开或自建的 M3U / M3U8 音乐/电台歌单地址，自动解析曲名、歌手与音频流。"
        }
    }
}

struct SelfHostedMusicServer: Identifiable, Codable, Hashable {
    var id: String
    var name: String
    var kind: SelfHostedServerKind
    /// Subsonic/Jellyfin 填服务地址；VPS 曲库填远端目录路径（如 /root/music）；M3U 填歌单 URL
    var baseURL: String
    var username: String
    /// Jellyfin 可选 UserId（留空时自动通过 /Users/Me 或登录获取）
    var userId: String
    var isEnabled: Bool
    /// 兼容极老版本 Subsonic（使用 hex 编码密码而非 MD5 盐值令牌）
    var useLegacySubsonicAuth: Bool

    init(
        id: String = UUID().uuidString,
        name: String,
        kind: SelfHostedServerKind,
        baseURL: String,
        username: String = "",
        userId: String = "",
        isEnabled: Bool = true,
        useLegacySubsonicAuth: Bool = false
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.baseURL = baseURL
        self.username = username
        self.userId = userId
        self.isEnabled = isEnabled
        self.useLegacySubsonicAuth = useLegacySubsonicAuth
    }

    var normalizedBaseURL: String {
        var s = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix("/") && s.count > 1 {
            s.removeLast()
        }
        return s
    }

    var keychainAccount: String {
        "agy_music_secret::\(id)"
    }

    func loadSecret() -> String {
        KeychainStore.load(account: keychainAccount) ?? ""
    }

    func saveSecret(_ secret: String) {
        let trimmed = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            KeychainStore.delete(account: keychainAccount)
        } else {
            KeychainStore.save(trimmed, account: keychainAccount)
        }
    }

    func deleteSecret() {
        KeychainStore.delete(account: keychainAccount)
    }
}

struct MusicOnlineChannelsConfig: Codable, Equatable {
    /// 仅播放完整版曲目：默认开启，禁用 30 秒试听源并在点播旧试听曲目时自动升级至 YouTube Music / 自建曲库 / Audius 完整版
    var fullTracksOnly: Bool = true
    var enableAudius: Bool = true
    var enableITunes: Bool = false
    var enableDeezer: Bool = false
    var enableRadio: Bool = true

    init(
        fullTracksOnly: Bool = true,
        enableAudius: Bool = true,
        enableITunes: Bool = false,
        enableDeezer: Bool = false,
        enableRadio: Bool = true
    ) {
        self.fullTracksOnly = fullTracksOnly
        self.enableAudius = enableAudius
        self.enableITunes = enableITunes
        self.enableDeezer = enableDeezer
        self.enableRadio = enableRadio
    }

    enum CodingKeys: String, CodingKey {
        case fullTracksOnly, enableAudius, enableITunes, enableDeezer, enableRadio
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // 旧版本配置迁移后默认开启「仅播放完整版」
        fullTracksOnly = try c.decodeIfPresent(Bool.self, forKey: .fullTracksOnly) ?? true
        enableAudius = try c.decodeIfPresent(Bool.self, forKey: .enableAudius) ?? true
        enableITunes = try c.decodeIfPresent(Bool.self, forKey: .enableITunes) ?? false
        enableDeezer = try c.decodeIfPresent(Bool.self, forKey: .enableDeezer) ?? false
        enableRadio = try c.decodeIfPresent(Bool.self, forKey: .enableRadio) ?? true
    }
}

// MARK: - 曲目模型

struct MusicTrack: Identifiable, Codable, Hashable {
    let id: String
    let title: String
    let artist: String
    let album: String
    let artworkURL: String?
    let streamURL: String
    let duration: Double
    let source: MusicSource
    let isPreview: Bool
    let genre: String?
    let serverId: String?
    let serverSongId: String?
    let customHeaders: [String: String]?
    let isLiveStream: Bool
    let isWideArtwork: Bool
    let metaSubtitle: String?

    init(
        id: String,
        title: String,
        artist: String,
        album: String = "",
        artworkURL: String? = nil,
        streamURL: String,
        duration: Double = 0,
        source: MusicSource,
        isPreview: Bool = false,
        genre: String? = nil,
        serverId: String? = nil,
        serverSongId: String? = nil,
        customHeaders: [String: String]? = nil,
        isLiveStream: Bool = false,
        isWideArtwork: Bool = false,
        metaSubtitle: String? = nil
    ) {
        self.id = id
        self.title = title
        self.artist = artist
        self.album = album
        self.artworkURL = artworkURL
        self.streamURL = streamURL
        self.duration = duration
        self.source = source
        self.isPreview = isPreview
        self.genre = genre
        self.serverId = serverId
        self.serverSongId = serverSongId
        self.customHeaders = customHeaders
        self.isLiveStream = isLiveStream
        self.isWideArtwork = isWideArtwork
        self.metaSubtitle = metaSubtitle
    }

    enum CodingKeys: String, CodingKey {
        case id, title, artist, album, artworkURL, streamURL, duration, source, isPreview, genre
        case serverId, serverSongId, customHeaders, isLiveStream, isWideArtwork, metaSubtitle
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        artist = try c.decode(String.self, forKey: .artist)
        album = try c.decodeIfPresent(String.self, forKey: .album) ?? ""
        artworkURL = try c.decodeIfPresent(String.self, forKey: .artworkURL)
        streamURL = try c.decode(String.self, forKey: .streamURL)
        duration = try c.decodeIfPresent(Double.self, forKey: .duration) ?? 0
        source = try c.decodeIfPresent(MusicSource.self, forKey: .source) ?? .custom
        isPreview = try c.decodeIfPresent(Bool.self, forKey: .isPreview) ?? false
        genre = try c.decodeIfPresent(String.self, forKey: .genre)
        serverId = try c.decodeIfPresent(String.self, forKey: .serverId)
        serverSongId = try c.decodeIfPresent(String.self, forKey: .serverSongId)
        customHeaders = try c.decodeIfPresent([String: String].self, forKey: .customHeaders)
        isLiveStream = try c.decodeIfPresent(Bool.self, forKey: .isLiveStream) ?? false
        isWideArtwork = try c.decodeIfPresent(Bool.self, forKey: .isWideArtwork) ?? false
        metaSubtitle = try c.decodeIfPresent(String.self, forKey: .metaSubtitle)
    }

    var formattedDuration: String {
        if isLiveStream { return "LIVE" }
        return Self.formatTime(duration)
    }

    static func formatTime(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "0:00" }
        let total = Int(seconds.rounded(.down))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%d:%02d", m, s)
    }
}

// MARK: - 歌单模型

enum MusicPlaylistKind: String, Codable, Hashable {
    case audiusRemote
    case deezerRemote
    case curatedSearch
    case userCustom
    case subsonicRemote
    case jellyfinRemote
    case vpsFolder
    case m3uFeed
    case youtubeMusicRemote
}

struct MusicPlaylist: Identifiable, Codable, Hashable {
    let id: String
    var title: String
    var subtitle: String
    var curator: String
    var artworkURL: String?
    var kind: MusicPlaylistKind
    var remoteId: String?
    var serverId: String?
    var searchQueries: [String]?
    var trackCount: Int
    var tracks: [MusicTrack]
    var accentHex: String?

    init(
        id: String,
        title: String,
        subtitle: String = "",
        curator: String = "Antigravity Music",
        artworkURL: String? = nil,
        kind: MusicPlaylistKind,
        remoteId: String? = nil,
        serverId: String? = nil,
        searchQueries: [String]? = nil,
        trackCount: Int = 0,
        tracks: [MusicTrack] = [],
        accentHex: String? = nil
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.curator = curator
        self.artworkURL = artworkURL
        self.kind = kind
        self.remoteId = remoteId
        self.serverId = serverId
        self.searchQueries = searchQueries
        self.trackCount = max(trackCount, tracks.count)
        self.tracks = tracks
        self.accentHex = accentHex
    }

    enum CodingKeys: String, CodingKey {
        case id, title, subtitle, curator, artworkURL, kind, remoteId, serverId, searchQueries, trackCount, tracks, accentHex
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        subtitle = try c.decodeIfPresent(String.self, forKey: .subtitle) ?? ""
        curator = try c.decodeIfPresent(String.self, forKey: .curator) ?? "Antigravity Music"
        artworkURL = try c.decodeIfPresent(String.self, forKey: .artworkURL)
        kind = try c.decodeIfPresent(MusicPlaylistKind.self, forKey: .kind) ?? .userCustom
        remoteId = try c.decodeIfPresent(String.self, forKey: .remoteId)
        serverId = try c.decodeIfPresent(String.self, forKey: .serverId)
        searchQueries = try c.decodeIfPresent([String].self, forKey: .searchQueries)
        tracks = try c.decodeIfPresent([MusicTrack].self, forKey: .tracks) ?? []
        trackCount = max(try c.decodeIfPresent(Int.self, forKey: .trackCount) ?? 0, tracks.count)
        accentHex = try c.decodeIfPresent(String.self, forKey: .accentHex)
    }
}

// MARK: - 播放历史与循环模式

struct MusicHistoryEntry: Identifiable, Codable, Hashable {
    let id: String
    var track: MusicTrack
    var playedAt: Date
    var playCount: Int
}

enum MusicRepeatMode: String, Codable, CaseIterable {
    case off
    case all
    case one

    var next: MusicRepeatMode {
        switch self {
        case .off: return .all
        case .all: return .one
        case .one: return .off
        }
    }

    var iconName: String {
        switch self {
        case .off, .all: return "repeat"
        case .one: return "repeat.1"
        }
    }

    var label: String {
        switch self {
        case .off: return "顺序播放"
        case .all: return "列表循环"
        case .one: return "单曲循环"
        }
    }
}

// MARK: - 歌词模型与 LRC 解析器

struct LyricLine: Identifiable, Hashable {
    let id: String
    let time: Double
    let text: String
}

enum MusicLyricsState: Equatable {
    case idle
    case loading
    case synced([LyricLine])
    case plain([String])
    case unavailable(String)
}

enum LRCParser {
    private static let tagRegex = try? NSRegularExpression(
        pattern: #"\[(\d{1,2}):(\d{2})(?:[\.:](\d{1,3}))?\]"#,
        options: []
    )

    static func parse(_ raw: String) -> [LyricLine] {
        guard let regex = tagRegex else { return [] }
        var result: [LyricLine] = []
        let lines = raw.components(separatedBy: .newlines)

        for (lineIdx, rawLine) in lines.enumerated() {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let ns = trimmed as NSString
            let matches = regex.matches(in: trimmed, options: [], range: NSRange(location: 0, length: ns.length))
            guard !matches.isEmpty else { continue }

            var text = regex.stringByReplacingMatches(
                in: trimmed,
                options: [],
                range: NSRange(location: 0, length: ns.length),
                withTemplate: ""
            ).trimmingCharacters(in: .whitespacesAndNewlines)

            if text.isEmpty {
                text = "♪"
            }

            for (mIdx, m) in matches.enumerated() {
                guard m.numberOfRanges >= 3 else { continue }
                let minStr = ns.substring(with: m.range(at: 1))
                let secStr = ns.substring(with: m.range(at: 2))
                let fracRange = m.range(at: 3)
                let minutes = Double(minStr) ?? 0
                let seconds = Double(secStr) ?? 0
                var fraction: Double = 0
                if fracRange.location != NSNotFound {
                    let fStr = ns.substring(with: fracRange)
                    let val = Double(fStr) ?? 0
                    if fStr.count == 1 {
                        fraction = val / 10.0
                    } else if fStr.count == 2 {
                        fraction = val / 100.0
                    } else {
                        fraction = val / 1000.0
                    }
                }
                let t = minutes * 60.0 + seconds + fraction
                result.append(LyricLine(id: "\(lineIdx)-\(mIdx)-\(Int(t * 1000))", time: t, text: text))
            }
        }

        result.sort { $0.time < $1.time }
        return result
    }

    static func activeLineIndex(in lines: [LyricLine], at time: Double) -> Int? {
        guard !lines.isEmpty else { return nil }
        let adjusted = time + 0.18
        var low = 0
        var high = lines.count - 1
        var answer: Int? = nil
        while low <= high {
            let mid = (low + high) / 2
            if lines[mid].time <= adjusted {
                answer = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return answer
    }
}
