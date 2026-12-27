import Foundation
import CryptoKit

/// 自建音乐服务器与多渠道统一适配层：
/// 支持 Navidrome / Subsonic (OpenSubsonic)、Jellyfin / Emby、VPS 本地目录曲库、M3U/M3U8 歌单源，以及 24/7 在线音乐电台
final class MusicSelfHostedService {
    private let session: URLSession
    private var jellyfinAuthCache: [String: (token: String, userId: String)] = [:]
    private let cacheLock = NSLock()

    private static let audioExtensions: Set<String> = [
        "mp3", "m4a", "aac", "flac", "wav", "ogg", "opus", "aiff", "aif", "caf", "alac", "mp4"
    ]

    init() {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 14
        cfg.timeoutIntervalForResource = 24
        cfg.httpAdditionalHeaders = ["User-Agent": "AntigravityMusic/1.0 (iOS)"]
        self.session = URLSession(configuration: cfg)
    }

    // MARK: - 连接测试

    func testConnection(server: SelfHostedMusicServer, overrideSecret: String? = nil) async -> (ok: Bool, latencyMs: Int, message: String) {
        let t0 = Date()
        let secret = overrideSecret ?? server.loadSecret()
        switch server.kind {
        case .subsonic:
            guard let url = buildSubsonicURL(server: server, secret: secret, endpoint: "ping.view") else {
                return (false, 0, "服务器地址格式无效，请以 http:// 或 https:// 开头")
            }
            guard let (data, resp) = try? await session.data(from: url),
                  let http = resp as? HTTPURLResponse else {
                return (false, msSince(t0), "无法连接到服务器，请检查地址与网络")
            }
            guard (200...299).contains(http.statusCode),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let sub = obj["subsonic-response"] as? [String: Any] else {
                return (false, msSince(t0), "HTTP \(http.statusCode)，响应不是有效的 Subsonic JSON")
            }
            let status = (sub["status"] as? String) ?? ""
            if status == "ok" {
                let ver = (sub["serverVersion"] as? String) ?? (sub["version"] as? String) ?? "Subsonic"
                let type = (sub["type"] as? String) ?? "OpenSubsonic"
                return (true, msSince(t0), "连接成功：\(type) (\(ver))")
            } else {
                let errMsg = (sub["error"] as? [String: Any])?["message"] as? String ?? "认证失败"
                return (false, msSince(t0), "服务端拒绝：\(errMsg)")
            }

        case .jellyfin:
            let base = server.normalizedBaseURL
            guard URL(string: base) != nil, base.hasPrefix("http") else {
                return (false, 0, "服务器地址格式无效，请以 http:// 或 https:// 开头")
            }
            guard let auth = await resolveJellyfinAuth(server: server, secret: secret, forceRefresh: true) else {
                return (false, msSince(t0), "认证失败，请核对服务器地址、API Key 或账号密码")
            }
            if let infoURL = URL(string: "\(base)/System/Info/Public"),
               let (data, resp) = try? await session.data(from: infoURL),
               let http = resp as? HTTPURLResponse,
               (200...299).contains(http.statusCode),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let srvName = (obj["ServerName"] as? String) ?? "Jellyfin"
                let ver = (obj["Version"] as? String) ?? ""
                return (true, msSince(t0), "连接成功：\(srvName) \(ver)（用户已鉴权）")
            }
            return (true, msSince(t0), "鉴权成功（UserId: \(auth.userId.prefix(8))…）")

        case .vpsFolder:
            let dir = server.normalizedBaseURL.isEmpty ? "/root/music" : server.normalizedBaseURL
            do {
                let list = try await APIClient.shared.fsList(path: dir)
                if list.ok == false {
                    return (false, msSince(t0), list.error ?? "无法读取目录 \(dir)")
                }
                let items = list.items ?? []
                let audioCount = items.filter { !$0.isDir && Self.isAudioFile($0.name, ext: $0.ext) }.count
                let dirCount = items.filter(\.isDir).count
                return (true, msSince(t0), "目录可读：找到 \(audioCount) 首音频、\(dirCount) 个子目录")
            } catch {
                return (false, msSince(t0), "访问 VPS 目录失败：\(error.localizedDescription)")
            }

        case .m3uFeed:
            let tracks = await fetchM3UTracks(server: server, secret: secret)
            if tracks.isEmpty {
                return (false, msSince(t0), "未能从该地址解析出有效音频流，请核对 M3U/M3U8 链接")
            }
            return (true, msSince(t0), "解析成功：共发现 \(tracks.count) 首曲目/频道")
        }
    }

    // MARK: - 统一首页推荐、搜索、歌单与歌词

    func fetchHomeTracks(server: SelfHostedMusicServer, limit: Int = 16) async -> [MusicTrack] {
        let secret = server.loadSecret()
        switch server.kind {
        case .subsonic:
            return await fetchSubsonicRandomSongs(server: server, secret: secret, size: limit)
        case .jellyfin:
            return await fetchJellyfinRandomSongs(server: server, secret: secret, limit: limit)
        case .vpsFolder:
            let tracks = await scanVPSFolderTracks(server: server, maxFiles: max(limit * 2, 40))
            return Array(tracks.prefix(limit))
        case .m3uFeed:
            let tracks = await fetchM3UTracks(server: server, secret: secret)
            return Array(tracks.prefix(limit))
        }
    }

    func search(server: SelfHostedMusicServer, query: String, limit: Int = 20) async -> [MusicTrack] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return [] }
        let secret = server.loadSecret()
        switch server.kind {
        case .subsonic:
            return await searchSubsonic(server: server, secret: secret, query: q, limit: limit)
        case .jellyfin:
            return await searchJellyfin(server: server, secret: secret, query: q, limit: limit)
        case .vpsFolder:
            let all = await scanVPSFolderTracks(server: server, maxFiles: 180)
            let lower = q.lowercased()
            return Array(all.filter {
                $0.title.lowercased().contains(lower)
                    || $0.artist.lowercased().contains(lower)
                    || $0.album.lowercased().contains(lower)
            }.prefix(limit))
        case .m3uFeed:
            let all = await fetchM3UTracks(server: server, secret: secret)
            let lower = q.lowercased()
            return Array(all.filter {
                $0.title.lowercased().contains(lower)
                    || $0.artist.lowercased().contains(lower)
                    || $0.album.lowercased().contains(lower)
            }.prefix(limit))
        }
    }

    func fetchPlaylists(server: SelfHostedMusicServer) async -> [MusicPlaylist] {
        let secret = server.loadSecret()
        switch server.kind {
        case .subsonic:
            return await fetchSubsonicPlaylists(server: server, secret: secret)
        case .jellyfin:
            return await fetchJellyfinPlaylists(server: server, secret: secret)
        case .vpsFolder:
            return await fetchVPSFolderPlaylists(server: server)
        case .m3uFeed:
            let tracks = await fetchM3UTracks(server: server, secret: secret)
            guard !tracks.isEmpty else { return [] }
            return [
                MusicPlaylist(
                    id: "m3u-pl-\(server.id)",
                    title: server.name,
                    subtitle: "M3U 歌单源 · \(tracks.count) 首",
                    curator: server.name,
                    artworkURL: tracks.first?.artworkURL,
                    kind: .m3uFeed,
                    remoteId: server.normalizedBaseURL,
                    serverId: server.id,
                    trackCount: tracks.count,
                    tracks: tracks,
                    accentHex: "#0F766E"
                )
            ]
        }
    }

    func fetchPlaylistTracks(server: SelfHostedMusicServer, playlist: MusicPlaylist) async -> [MusicTrack] {
        let secret = server.loadSecret()
        switch server.kind {
        case .subsonic:
            guard let rid = playlist.remoteId else { return [] }
            return await fetchSubsonicPlaylistTracks(server: server, secret: secret, playlistId: rid)
        case .jellyfin:
            guard let rid = playlist.remoteId else { return [] }
            return await fetchJellyfinPlaylistTracks(server: server, secret: secret, playlistId: rid)
        case .vpsFolder:
            let folderPath = playlist.remoteId ?? server.normalizedBaseURL
            return await scanSingleVPSDirectory(path: folderPath, server: server, albumName: playlist.title)
        case .m3uFeed:
            return await fetchM3UTracks(server: server, secret: secret)
        }
    }

    func fetchSubsonicLyrics(server: SelfHostedMusicServer, songId: String?, title: String, artist: String) async -> MusicLyricsState? {
        let secret = server.loadSecret()
        // 1. OpenSubsonic 结构化时间轴歌词 (getLyricsBySongId.view)
        if let sid = songId, !sid.isEmpty,
           let url = buildSubsonicURL(server: server, secret: secret, endpoint: "getLyricsBySongId.view", extra: [URLQueryItem(name: "id", value: sid)]),
           let obj = await fetchJSON(url) as? [String: Any],
           let sub = obj["subsonic-response"] as? [String: Any],
           let listObj = sub["lyricsList"] as? [String: Any],
           let structuredList = listObj["structuredLyrics"] as? [[String: Any]],
           let first = structuredList.first,
           let linesArr = first["line"] as? [[String: Any]], !linesArr.isEmpty {
            let isSynced = (first["synced"] as? Bool) ?? false
            if isSynced {
                let parsed: [LyricLine] = linesArr.enumerated().compactMap { idx, item in
                    guard let val = item["value"] as? String else { return nil }
                    let startMs = (item["start"] as? Double) ?? Double(item["start"] as? Int ?? 0)
                    return LyricLine(id: "sub-\(idx)-\(Int(startMs))", time: startMs / 1000.0, text: val.isEmpty ? "♪" : val)
                }.sorted { $0.time < $1.time }
                if !parsed.isEmpty { return .synced(parsed) }
            } else {
                let plain = linesArr.compactMap { ($0["value"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                if !plain.isEmpty { return .plain(plain) }
            }
        }

        // 2. 传统 Subsonic 歌词接口 (getLyrics.view)
        if let url = buildSubsonicURL(server: server, secret: secret, endpoint: "getLyrics.view", extra: [
            URLQueryItem(name: "artist", value: artist),
            URLQueryItem(name: "title", value: title)
        ]),
           let obj = await fetchJSON(url) as? [String: Any],
           let sub = obj["subsonic-response"] as? [String: Any],
           let lyr = sub["lyrics"] as? [String: Any],
           let raw = lyr["value"] as? String, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let parsed = LRCParser.parse(raw)
            if !parsed.isEmpty { return .synced(parsed) }
            let plain = raw.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            if !plain.isEmpty { return .plain(plain) }
        }
        return nil
    }

    // MARK: - Navidrome / Subsonic 实现

    private func buildSubsonicURL(
        server: SelfHostedMusicServer,
        secret: String,
        endpoint: String,
        extra: [URLQueryItem] = []
    ) -> URL? {
        let base = server.normalizedBaseURL
        guard base.hasPrefix("http://") || base.hasPrefix("https://"),
              var comp = URLComponents(string: "\(base)/rest/\(endpoint)") else { return nil }

        var items: [URLQueryItem] = [
            URLQueryItem(name: "u", value: server.username.trimmingCharacters(in: .whitespacesAndNewlines)),
            URLQueryItem(name: "v", value: "1.16.1"),
            URLQueryItem(name: "c", value: "AntigravityMusic"),
            URLQueryItem(name: "f", value: "json")
        ]
        if server.useLegacySubsonicAuth {
            let hex = Data(secret.utf8).map { String(format: "%02x", $0) }.joined()
            items.append(URLQueryItem(name: "p", value: "enc:\(hex)"))
        } else {
            let salt = Self.randomSalt(length: 10)
            let token = Self.md5Hex(secret + salt)
            items.append(URLQueryItem(name: "t", value: token))
            items.append(URLQueryItem(name: "s", value: salt))
        }
        items.append(contentsOf: extra)
        comp.queryItems = items
        return comp.url
    }

    private func fetchSubsonicRandomSongs(server: SelfHostedMusicServer, secret: String, size: Int) async -> [MusicTrack] {
        guard let url = buildSubsonicURL(server: server, secret: secret, endpoint: "getRandomSongs.view", extra: [
            URLQueryItem(name: "size", value: "\(size)")
        ]),
              let obj = await fetchJSON(url) as? [String: Any],
              let sub = obj["subsonic-response"] as? [String: Any],
              let songsObj = sub["randomSongs"] as? [String: Any],
              let list = songsObj["song"] as? [[String: Any]] else { return [] }
        return list.compactMap { parseSubsonicTrack($0, server: server, secret: secret) }
    }

    private func searchSubsonic(server: SelfHostedMusicServer, secret: String, query: String, limit: Int) async -> [MusicTrack] {
        guard let url = buildSubsonicURL(server: server, secret: secret, endpoint: "search3.view", extra: [
            URLQueryItem(name: "query", value: query),
            URLQueryItem(name: "songCount", value: "\(limit)"),
            URLQueryItem(name: "albumCount", value: "0"),
            URLQueryItem(name: "artistCount", value: "0")
        ]),
              let obj = await fetchJSON(url) as? [String: Any],
              let sub = obj["subsonic-response"] as? [String: Any],
              let sr = sub["searchResult3"] as? [String: Any],
              let list = sr["song"] as? [[String: Any]] else { return [] }
        return list.compactMap { parseSubsonicTrack($0, server: server, secret: secret) }
    }

    private func fetchSubsonicPlaylists(server: SelfHostedMusicServer, secret: String) async -> [MusicPlaylist] {
        guard let url = buildSubsonicURL(server: server, secret: secret, endpoint: "getPlaylists.view"),
              let obj = await fetchJSON(url) as? [String: Any],
              let sub = obj["subsonic-response"] as? [String: Any],
              let plsObj = sub["playlists"] as? [String: Any],
              let list = plsObj["playlist"] as? [[String: Any]] else { return [] }

        return list.compactMap { item in
            let rid = stringValue(item["id"])
            guard !rid.isEmpty, let name = item["name"] as? String, !name.isEmpty else { return nil }
            let count = (item["songCount"] as? Int) ?? 0
            let coverId = stringValue(item["coverArt"])
            let artURL = coverId.isEmpty ? nil : buildSubsonicURL(server: server, secret: secret, endpoint: "getCoverArt.view", extra: [
                URLQueryItem(name: "id", value: coverId),
                URLQueryItem(name: "size", value: "600")
            ])?.absoluteString
            let owner = (item["owner"] as? String) ?? server.name
            return MusicPlaylist(
                id: "subsonic-pl-\(server.id)-\(rid)",
                title: name,
                subtitle: "\(server.name) · \(count) 首",
                curator: owner,
                artworkURL: artURL,
                kind: .subsonicRemote,
                remoteId: rid,
                serverId: server.id,
                trackCount: count,
                accentHex: "#2563EB"
            )
        }
    }

    private func fetchSubsonicPlaylistTracks(server: SelfHostedMusicServer, secret: String, playlistId: String) async -> [MusicTrack] {
        guard let url = buildSubsonicURL(server: server, secret: secret, endpoint: "getPlaylist.view", extra: [
            URLQueryItem(name: "id", value: playlistId)
        ]),
              let obj = await fetchJSON(url) as? [String: Any],
              let sub = obj["subsonic-response"] as? [String: Any],
              let plObj = sub["playlist"] as? [String: Any],
              let list = plObj["entry"] as? [[String: Any]] else { return [] }
        return list.compactMap { parseSubsonicTrack($0, server: server, secret: secret) }
    }

    private func parseSubsonicTrack(_ item: [String: Any], server: SelfHostedMusicServer, secret: String) -> MusicTrack? {
        let sid = stringValue(item["id"])
        guard !sid.isEmpty,
              let title = item["title"] as? String, !title.isEmpty,
              let streamURL = buildSubsonicURL(server: server, secret: secret, endpoint: "stream.view", extra: [
                  URLQueryItem(name: "id", value: sid)
              ])?.absoluteString else { return nil }

        let artist = (item["artist"] as? String) ?? "Unknown Artist"
        let album = (item["album"] as? String) ?? server.name
        let genre = item["genre"] as? String
        let duration = (item["duration"] as? Double) ?? Double(item["duration"] as? Int ?? 0)
        let coverId = stringValue(item["coverArt"])
        let artURL = coverId.isEmpty ? nil : buildSubsonicURL(server: server, secret: secret, endpoint: "getCoverArt.view", extra: [
            URLQueryItem(name: "id", value: coverId),
            URLQueryItem(name: "size", value: "600")
        ])?.absoluteString

        return MusicTrack(
            id: "subsonic-\(server.id)-\(sid)",
            title: title,
            artist: artist,
            album: album,
            artworkURL: artURL,
            streamURL: streamURL,
            duration: duration,
            source: .subsonic,
            isPreview: false,
            genre: genre,
            serverId: server.id,
            serverSongId: sid
        )
    }

    // MARK: - Jellyfin / Emby 实现

    private func getCachedJellyfinAuth(_ serverId: String) -> (token: String, userId: String)? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return jellyfinAuthCache[serverId]
    }

    private func setCachedJellyfinAuth(_ serverId: String, value: (token: String, userId: String)) {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        jellyfinAuthCache[serverId] = value
    }

    private func resolveJellyfinAuth(server: SelfHostedMusicServer, secret: String, forceRefresh: Bool = false) async -> (token: String, userId: String)? {
        if !forceRefresh {
            if let cached = getCachedJellyfinAuth(server.id), !cached.token.isEmpty {
                return cached
            }
        }
        let base = server.normalizedBaseURL
        let user = server.username.trimmingCharacters(in: .whitespacesAndNewlines)
        let embyHeader = "MediaBrowser Client=\"AntigravityMusic\", Device=\"iPhone\", DeviceId=\"agy-\(server.id.prefix(12))\", Version=\"1.0\""

        // 1. 若提供了用户名且不是直接 API Key，尝试账号密码登录获取 AccessToken + UserId
        if !user.isEmpty && !secret.isEmpty, let authURL = URL(string: "\(base)/Users/AuthenticateByName") {
            var req = URLRequest(url: authURL)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue(embyHeader, forHTTPHeaderField: "X-Emby-Authorization")
            let body: [String: Any] = ["Username": user, "Pw": secret]
            req.httpBody = try? JSONSerialization.data(withJSONObject: body)
            if let (data, resp) = try? await session.data(for: req),
               let http = resp as? HTTPURLResponse,
               (200...299).contains(http.statusCode),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let tok = obj["AccessToken"] as? String, !tok.isEmpty {
                let uid = ((obj["User"] as? [String: Any])?["Id"] as? String) ?? server.userId
                if !uid.isEmpty {
                    let result = (tok, uid)
                    setCachedJellyfinAuth(server.id, value: result)
                    return result
                }
            }
        }

        // 2. 使用 API Key 直连（secret 作为 X-Emby-Token）
        guard !secret.isEmpty else { return nil }
        var resolvedUserId = server.userId.trimmingCharacters(in: .whitespacesAndNewlines)
        if resolvedUserId.isEmpty {
            if let meURL = URL(string: "\(base)/Users/Me"),
               let obj = await fetchJSON(meURL, headers: ["X-Emby-Token": secret]) as? [String: Any],
               let id = obj["Id"] as? String, !id.isEmpty {
                resolvedUserId = id
            } else if let usersURL = URL(string: "\(base)/Users"),
                      let arr = await fetchJSON(usersURL, headers: ["X-Emby-Token": secret]) as? [[String: Any]] {
                if !user.isEmpty, let match = arr.first(where: { ($0["Name"] as? String)?.caseInsensitiveCompare(user) == .orderedSame }),
                   let id = match["Id"] as? String {
                    resolvedUserId = id
                } else if let first = arr.first, let id = first["Id"] as? String {
                    resolvedUserId = id
                }
            }
        }
        guard !resolvedUserId.isEmpty else { return nil }
        let result = (secret, resolvedUserId)
        setCachedJellyfinAuth(server.id, value: result)
        return result
    }

    private func fetchJellyfinRandomSongs(server: SelfHostedMusicServer, secret: String, limit: Int) async -> [MusicTrack] {
        guard let auth = await resolveJellyfinAuth(server: server, secret: secret) else { return [] }
        let base = server.normalizedBaseURL
        let urlStr = "\(base)/Users/\(auth.userId)/Items?IncludeItemTypes=Audio&Recursive=true&SortBy=Random&Limit=\(limit)"
        guard let url = URL(string: urlStr),
              let obj = await fetchJSON(url, headers: ["X-Emby-Token": auth.token]) as? [String: Any],
              let items = obj["Items"] as? [[String: Any]] else { return [] }
        return items.compactMap { parseJellyfinTrack($0, server: server, token: auth.token) }
    }

    private func searchJellyfin(server: SelfHostedMusicServer, secret: String, query: String, limit: Int) async -> [MusicTrack] {
        guard let auth = await resolveJellyfinAuth(server: server, secret: secret),
              let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else { return [] }
        let base = server.normalizedBaseURL
        let urlStr = "\(base)/Users/\(auth.userId)/Items?SearchTerm=\(encoded)&IncludeItemTypes=Audio&Recursive=true&Limit=\(limit)"
        guard let url = URL(string: urlStr),
              let obj = await fetchJSON(url, headers: ["X-Emby-Token": auth.token]) as? [String: Any],
              let items = obj["Items"] as? [[String: Any]] else { return [] }
        return items.compactMap { parseJellyfinTrack($0, server: server, token: auth.token) }
    }

    private func fetchJellyfinPlaylists(server: SelfHostedMusicServer, secret: String) async -> [MusicPlaylist] {
        guard let auth = await resolveJellyfinAuth(server: server, secret: secret) else { return [] }
        let base = server.normalizedBaseURL
        let urlStr = "\(base)/Users/\(auth.userId)/Items?IncludeItemTypes=Playlist&Recursive=true&Limit=30"
        guard let url = URL(string: urlStr),
              let obj = await fetchJSON(url, headers: ["X-Emby-Token": auth.token]) as? [String: Any],
              let items = obj["Items"] as? [[String: Any]] else { return [] }
        return items.compactMap { item in
            guard let id = item["Id"] as? String, !id.isEmpty,
                  let name = item["Name"] as? String, !name.isEmpty else { return nil }
            let count = (item["ChildCount"] as? Int) ?? 0
            let art = "\(base)/Items/\(id)/Images/Primary?maxWidth=600&api_key=\(auth.token)"
            return MusicPlaylist(
                id: "jellyfin-pl-\(server.id)-\(id)",
                title: name,
                subtitle: "\(server.name) · \(count) 首",
                curator: server.name,
                artworkURL: art,
                kind: .jellyfinRemote,
                remoteId: id,
                serverId: server.id,
                trackCount: count,
                accentHex: "#7C3AED"
            )
        }
    }

    private func fetchJellyfinPlaylistTracks(server: SelfHostedMusicServer, secret: String, playlistId: String) async -> [MusicTrack] {
        guard let auth = await resolveJellyfinAuth(server: server, secret: secret) else { return [] }
        let base = server.normalizedBaseURL
        let urlStr = "\(base)/Playlists/\(playlistId)/Items?UserId=\(auth.userId)&Limit=100"
        guard let url = URL(string: urlStr),
              let obj = await fetchJSON(url, headers: ["X-Emby-Token": auth.token]) as? [String: Any],
              let items = obj["Items"] as? [[String: Any]] else { return [] }
        return items.compactMap { parseJellyfinTrack($0, server: server, token: auth.token) }
    }

    private func parseJellyfinTrack(_ item: [String: Any], server: SelfHostedMusicServer, token: String) -> MusicTrack? {
        guard let id = item["Id"] as? String, !id.isEmpty,
              let title = item["Name"] as? String, !title.isEmpty else { return nil }
        let base = server.normalizedBaseURL
        let artists = (item["Artists"] as? [String]) ?? []
        let artist = artists.first ?? (item["AlbumArtist"] as? String) ?? "Unknown Artist"
        let album = (item["Album"] as? String) ?? server.name
        let ticks = (item["RunTimeTicks"] as? Double) ?? Double(item["RunTimeTicks"] as? Int64 ?? 0)
        let duration = ticks > 0 ? (ticks / 10_000_000.0) : 0
        let albumId = (item["AlbumId"] as? String) ?? id
        let art = "\(base)/Items/\(albumId)/Images/Primary?maxWidth=600&api_key=\(token)"
        let streamURL = "\(base)/Audio/\(id)/stream?static=true&api_key=\(token)"
        return MusicTrack(
            id: "jellyfin-\(server.id)-\(id)",
            title: title,
            artist: artist,
            album: album,
            artworkURL: art,
            streamURL: streamURL,
            duration: duration,
            source: .jellyfin,
            isPreview: false,
            serverId: server.id,
            serverSongId: id,
            customHeaders: ["X-Emby-Token": token]
        )
    }

    // MARK: - VPS 本地目录曲库实现（复用 APIClient /api/fs/list 与 /api/file）

    private func scanVPSFolderTracks(server: SelfHostedMusicServer, maxFiles: Int) async -> [MusicTrack] {
        let rootDir = server.normalizedBaseURL.isEmpty ? "/root/music" : server.normalizedBaseURL
        guard let list = try? await APIClient.shared.fsList(path: rootDir),
              let items = list.items else { return [] }

        var tracks: [MusicTrack] = []
        let directFiles = items.filter { !$0.isDir && Self.isAudioFile($0.name, ext: $0.ext) }
        for f in directFiles {
            if let t = makeVPSTrack(entry: f, server: server, albumName: server.name) {
                tracks.append(t)
                if tracks.count >= maxFiles { return tracks }
            }
        }

        // 顺带扫描一级子目录，方便按歌手/歌单文件夹存放曲目
        let subDirs = items.filter(\.isDir).prefix(12)
        for sub in subDirs {
            let subTracks = await scanSingleVPSDirectory(path: sub.path, server: server, albumName: sub.name)
            for t in subTracks {
                tracks.append(t)
                if tracks.count >= maxFiles { return tracks }
            }
        }
        return tracks
    }

    private func fetchVPSFolderPlaylists(server: SelfHostedMusicServer) async -> [MusicPlaylist] {
        let rootDir = server.normalizedBaseURL.isEmpty ? "/root/music" : server.normalizedBaseURL
        guard let list = try? await APIClient.shared.fsList(path: rootDir),
              let items = list.items else { return [] }

        var playlists: [MusicPlaylist] = []
        let directAudio = items.filter { !$0.isDir && Self.isAudioFile($0.name, ext: $0.ext) }
        if !directAudio.isEmpty {
            playlists.append(MusicPlaylist(
                id: "vps-pl-\(server.id)-root",
                title: server.name,
                subtitle: "VPS 目录 · \(directAudio.count) 首",
                curator: "VPS 曲库",
                kind: .vpsFolder,
                remoteId: rootDir,
                serverId: server.id,
                trackCount: directAudio.count,
                accentHex: "#059669"
            ))
        }
        for dir in items.filter(\.isDir).prefix(16) {
            playlists.append(MusicPlaylist(
                id: "vps-pl-\(server.id)-\(dir.path)",
                title: dir.name,
                subtitle: "\(server.name) · 子目录歌单",
                curator: "VPS 曲库",
                kind: .vpsFolder,
                remoteId: dir.path,
                serverId: server.id,
                trackCount: 0,
                accentHex: "#0D9488"
            ))
        }
        return playlists
    }

    private func scanSingleVPSDirectory(path: String, server: SelfHostedMusicServer, albumName: String) async -> [MusicTrack] {
        guard let list = try? await APIClient.shared.fsList(path: path),
              let items = list.items else { return [] }
        return items
            .filter { !$0.isDir && Self.isAudioFile($0.name, ext: $0.ext) }
            .compactMap { makeVPSTrack(entry: $0, server: server, albumName: albumName) }
    }

    private func makeVPSTrack(entry: FSEntryItem, server: SelfHostedMusicServer, albumName: String) -> MusicTrack? {
        guard let url = APIClient.shared.imageURL(path: entry.path, width: 0) else { return nil }
        let baseName = (entry.name as NSString).deletingPathExtension
        let parsed = Self.parseArtistAndTitle(from: baseName, defaultArtist: albumName)
        var headers: [String: String]? = nil
        if let tok = APIClient.shared.token, !tok.isEmpty {
            headers = ["Authorization": "Bearer \(tok)"]
        }
        return MusicTrack(
            id: "vps-\(server.id)-\(entry.path)",
            title: parsed.title,
            artist: parsed.artist,
            album: albumName,
            artworkURL: nil,
            streamURL: url.absoluteString,
            duration: 0,
            source: .vpsFolder,
            isPreview: false,
            serverId: server.id,
            customHeaders: headers
        )
    }

    // MARK: - M3U / M3U8 歌单源实现

    private func fetchM3UTracks(server: SelfHostedMusicServer, secret: String) async -> [MusicTrack] {
        guard let url = URL(string: server.normalizedBaseURL) else { return [] }
        var req = URLRequest(url: url)
        if !secret.isEmpty {
            req.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization")
        }
        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let raw = String(data: data, encoding: .utf8) else { return [] }

        var tracks: [MusicTrack] = []
        var pendingTitle: String? = nil
        var pendingArtist: String? = nil
        var pendingDuration: Double = 0
        var pendingLogo: String? = nil

        let lines = raw.components(separatedBy: .newlines)
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            if trimmed.hasPrefix("#EXTINF:") {
                let body = String(trimmed.dropFirst("#EXTINF:".count))
                if let commaIdx = body.firstIndex(of: ",") {
                    let metaPart = String(body[..<commaIdx])
                    let titlePart = String(body[body.index(after: commaIdx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    let durToken = metaPart.split(separator: " ").first.map(String.init) ?? "0"
                    pendingDuration = max(0, Double(durToken) ?? 0)
                    pendingLogo = Self.extractM3UAttr("tvg-logo", from: metaPart)
                    let parsed = Self.parseArtistAndTitle(from: titlePart, defaultArtist: server.name)
                    pendingTitle = parsed.title
                    pendingArtist = parsed.artist
                }
            } else if !trimmed.hasPrefix("#") {
                guard let u = URL(string: trimmed), let scheme = u.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
                    pendingTitle = nil; pendingArtist = nil; pendingDuration = 0; pendingLogo = nil
                    continue
                }
                let fallbackTitle = u.lastPathComponent.isEmpty ? "音频流 \(tracks.count + 1)" : u.lastPathComponent
                let isLive = pendingDuration <= 0 && (trimmed.lowercased().contains(".m3u8") || trimmed.lowercased().contains("live") || trimmed.lowercased().contains("radio"))
                tracks.append(MusicTrack(
                    id: "m3u-\(server.id)-\(tracks.count)-\(trimmed.hashValue)",
                    title: pendingTitle ?? fallbackTitle,
                    artist: pendingArtist ?? server.name,
                    album: server.name,
                    artworkURL: pendingLogo,
                    streamURL: trimmed,
                    duration: pendingDuration,
                    source: .m3uFeed,
                    isPreview: false,
                    serverId: server.id,
                    isLiveStream: isLive
                ))
                pendingTitle = nil; pendingArtist = nil; pendingDuration = 0; pendingLogo = nil
            }
        }
        return tracks
    }

    // MARK: - 24/7 在线音乐电台（Radio Browser 公共频道）

    func fetchTrendingRadio(limit: Int = 12) async -> [MusicTrack] {
        guard let url = URL(string: "https://de1.api.radio-browser.info/json/stations/search?limit=\(limit)&order=clickcount&reverse=true&hidebroken=true&tag=music"),
              let arr = await fetchJSON(url) as? [[String: Any]] else { return [] }
        return arr.compactMap(parseRadioStation)
    }

    func searchRadio(query: String, limit: Int = 15) async -> [MusicTrack] {
        guard let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://de1.api.radio-browser.info/json/stations/search?name=\(encoded)&limit=\(limit)&order=clickcount&reverse=true&hidebroken=true"),
              let arr = await fetchJSON(url) as? [[String: Any]] else { return [] }
        let byName = arr.compactMap(parseRadioStation)
        if !byName.isEmpty { return byName }
        // 若按台名没搜到，改按标签搜（例如 lofi / jazz / pop / piano）
        guard let tagURL = URL(string: "https://de1.api.radio-browser.info/json/stations/search?tag=\(encoded)&limit=\(limit)&order=clickcount&reverse=true&hidebroken=true"),
              let tagArr = await fetchJSON(tagURL) as? [[String: Any]] else { return [] }
        return tagArr.compactMap(parseRadioStation)
    }

    private func parseRadioStation(_ item: [String: Any]) -> MusicTrack? {
        let rawName = (item["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolved = (item["url_resolved"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let uuid = (item["stationuuid"] as? String) ?? UUID().uuidString
        guard !rawName.isEmpty, !resolved.isEmpty,
              resolved.hasPrefix("http://") || resolved.hasPrefix("https://") else { return nil }
        let favicon = (item["favicon"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let country = (item["country"] as? String) ?? ""
        let tags = (item["tags"] as? String) ?? "24/7 音乐电台"
        let subtitle = [country, tags.split(separator: ",").prefix(2).joined(separator: " · ")]
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
        return MusicTrack(
            id: "radio-\(uuid)",
            title: rawName,
            artist: subtitle.isEmpty ? "24/7 音乐电台" : subtitle,
            album: "在线电台",
            artworkURL: (favicon?.isEmpty == false) ? favicon : nil,
            streamURL: resolved,
            duration: 0,
            source: .radio,
            isPreview: false,
            genre: tags,
            isLiveStream: true
        )
    }

    // MARK: - 工具方法

    private func fetchJSON(_ url: URL, headers: [String: String] = [:]) async -> Any? {
        var req = URLRequest(url: url)
        for (k, v) in headers {
            req.setValue(v, forHTTPHeaderField: k)
        }
        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200...299).contains(http.statusCode) else { return nil }
        return try? JSONSerialization.jsonObject(with: data, options: [])
    }

    private func msSince(_ t0: Date) -> Int {
        max(1, Int(Date().timeIntervalSince(t0) * 1000))
    }

    private func stringValue(_ raw: Any?) -> String {
        if let s = raw as? String { return s }
        if let n = raw as? NSNumber { return n.stringValue }
        return ""
    }

    private static func isAudioFile(_ name: String, ext: String) -> Bool {
        let e = ext.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        if !e.isEmpty && audioExtensions.contains(e) { return true }
        let inferred = (name as NSString).pathExtension.lowercased()
        return audioExtensions.contains(inferred)
    }

    private static func parseArtistAndTitle(from raw: String, defaultArtist: String) -> (artist: String, title: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for sep in [" - ", " – ", " — "] {
            if let range = trimmed.range(of: sep) {
                let left = String(trimmed[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                let right = String(trimmed[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !left.isEmpty && !right.isEmpty {
                    return (left, right)
                }
            }
        }
        return (defaultArtist, trimmed.isEmpty ? "未命名曲目" : trimmed)
    }

    private static func extractM3UAttr(_ key: String, from meta: String) -> String? {
        let pattern = "\(key)=\"([^\"]+)\""
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: meta, range: NSRange(location: 0, length: (meta as NSString).length)),
              match.numberOfRanges >= 2 else { return nil }
        return (meta as NSString).substring(with: match.range(at: 1))
    }

    private static func randomSalt(length: Int) -> String {
        let chars = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        return String((0..<length).map { _ in chars[Int.random(in: 0..<chars.count)] })
    }

    private static func md5Hex(_ input: String) -> String {
        let digest = Insecure.MD5.hash(data: Data(input.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
