import Foundation

// MARK: - 音乐数据源与曲目模型

enum MusicSource: String, Codable, CaseIterable, Hashable {
    case audius
    case deezer
    case itunes
    case custom

    var displayName: String {
        switch self {
        case .audius: return "Audius"
        case .deezer: return "Deezer"
        case .itunes: return "Apple"
        case .custom: return "自定义"
        }
    }

    var badgeText: String {
        switch self {
        case .audius: return "完整"
        case .deezer: return "试听"
        case .itunes: return "试听"
        case .custom: return "直链"
        }
    }
}

enum MusicSearchFilter: String, CaseIterable, Identifiable {
    case all = "全部"
    case audius = "完整曲目"
    case itunes = "华语/全球"
    case deezer = "Deezer"

    var id: String { rawValue }
}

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
        genre: String? = nil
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
    }

    var formattedDuration: String {
        Self.formatTime(duration)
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
}

struct MusicPlaylist: Identifiable, Codable, Hashable {
    let id: String
    var title: String
    var subtitle: String
    var curator: String
    var artworkURL: String?
    var kind: MusicPlaylistKind
    var remoteId: String?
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
        self.searchQueries = searchQueries
        self.trackCount = max(trackCount, tracks.count)
        self.tracks = tracks
        self.accentHex = accentHex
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
