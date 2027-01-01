import SwiftUI
import AVFoundation
import AVKit
import UIKit

// MARK: - YouTube Music 风格内嵌音乐播放器主界面

struct MusicPlayerView: View {
    @ObservedObject private var music = MusicPlayerManager.shared
    var onClose: (() -> Void)? = nil

    enum Tab: String, CaseIterable {
        case explore = "探索"
        case search = "搜索"
        case library = "媒体库"

        var icon: String {
            switch self {
            case .explore: return "music.note.house.fill"
            case .search: return "magnifyingglass"
            case .library: return "books.vertical.fill"
            }
        }
    }

    enum LibrarySection: String, CaseIterable {
        case ytm = "YTM 会员"
        case history = "播放历史"
        case liked = "我喜欢"
        case playlists = "我的歌单"
    }

    @State private var selectedTab: Tab = .explore
    @State private var librarySection: LibrarySection = .history
    @State private var selectedMoodChip: String = "全部"
    @State private var activePlaylist: MusicPlaylist?
    @State private var trackForPlaylistPicker: MusicTrack?
    @State private var showCreatePlaylistAlert = false
    @State private var newPlaylistName = ""
    @State private var showAddStreamSheet = false
    @State private var showSourcesSheet = false
    @State private var showYTMConnectSheet = false
    @State private var customStreamTitle = ""
    @State private var customStreamArtist = ""
    @State private var customStreamURL = ""
    @State private var coexistenceNotice: String?
    @FocusState private var searchFocused: Bool

    private let moodChips = ["全部", "完整曲目", "华语精选", "Lo-Fi 专注", "电子律动"]
    private let hotKeywords = ["周杰伦", "林俊杰", "陈奕迅", "邓紫棋", "Lo-Fi Chill", "Synthwave", "Coldplay", "Piano"]

    private var filteredQuickPicks: [MusicTrack] {
        switch selectedMoodChip {
        case "完整曲目":
            return music.quickPicks.filter { !$0.isPreview }
        case "Lo-Fi 专注":
            return music.quickPicks.filter {
                let text = "\($0.title) \($0.genre ?? "") \($0.artist)".lowercased()
                return text.contains("lofi") || text.contains("chill") || text.contains("ambient") || !$0.isPreview
            }
        case "电子律动":
            return music.quickPicks.filter {
                let text = "\($0.title) \($0.genre ?? "")".lowercased()
                return text.contains("electronic") || text.contains("house") || text.contains("synth") || text.contains("dance") || !$0.isPreview
            }
        default:
            return music.quickPicks
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar

            if let err = music.playbackError {
                errorBanner(err)
            } else if let notice = coexistenceNotice {
                infoBanner(notice)
            }

            Group {
                switch selectedTab {
                case .explore:
                    exploreContent
                case .search:
                    searchContent
                case .library:
                    libraryContent
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            VStack(spacing: 0) {
                if let current = music.currentTrack {
                    miniPlayerBar(current)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .clipped()
            .animation(.timingCurve(0.22, 1.0, 0.36, 1.0, duration: 0.26), value: music.currentTrack?.id != nil)

            bottomTabBar
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            ambientCanvasBackground
                .ignoresSafeArea()
        }
        .preferredColorScheme(.dark)
        .onAppear {
            music.handleReturnedToPlayerView()
        }
        .task {
            await music.loadHomeIfNeeded()
        }
        .fullScreenCover(isPresented: $music.isFullPlayerPresented) {
            MusicFullPlayerSheet(
                onRequestAddToPlaylist: { track in
                    music.isFullPlayerPresented = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        trackForPlaylistPicker = track
                    }
                }
            )
            .preferredColorScheme(.dark)
        }
        .sheet(item: $activePlaylist) { playlist in
            MusicPlaylistDetailSheet(
                playlist: playlist,
                onRequestAddToPlaylist: { track in
                    trackForPlaylistPicker = track
                }
            )
            .preferredColorScheme(.dark)
        }
        .sheet(item: $trackForPlaylistPicker) { track in
            AddToPlaylistSheet(track: track)
                .preferredColorScheme(.dark)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showAddStreamSheet) {
            addCustomStreamSheet
                .preferredColorScheme(.dark)
                .presentationDetents([.medium])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showSourcesSheet) {
            MusicSourcesSheet(onOpenAddCustomStream: {
                showSourcesSheet = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    showAddStreamSheet = true
                }
            })
            .preferredColorScheme(.dark)
        }
        .sheet(isPresented: $showYTMConnectSheet) {
            YTMConnectSheet()
                .preferredColorScheme(.dark)
        }
        .alert("新建歌单", isPresented: $showCreatePlaylistAlert) {
            TextField("歌单名称（例如：晚风歌单）", text: $newPlaylistName)
            Button("取消", role: .cancel) { newPlaylistName = "" }
            Button("创建") {
                music.createCustomPlaylist(title: newPlaylistName)
                newPlaylistName = ""
            }
        } message: {
            Text("创建个人歌单，随时收藏喜欢的歌曲")
        }
    }

    // MARK: - 动态氛围背景（严格约束于屏幕几何尺寸内 + 低分辨率下采样模糊，杜绝撑宽溢出与 GPU 内存峰值）

    private var ambientCanvasBackground: some View {
        GeometryReader { geo in
            ZStack {
                Color(red: 0.015, green: 0.015, blue: 0.02)
                if let artURL = music.currentTrack?.artworkURL {
                    MusicArtworkView(urlString: artURL, cornerRadius: 0, maxPixelSize: 96)
                        .frame(width: geo.size.width, height: geo.size.height)
                        .blur(radius: 36)
                        .opacity(0.26)
                        .scaleEffect(1.18)
                        .clipped()
                } else {
                    RadialGradient(
                        colors: [Color(red: 0.72, green: 0.09, blue: 0.14).opacity(0.22), Color.clear],
                        center: .topLeading,
                        startRadius: 20,
                        endRadius: 360
                    )
                }
                LinearGradient(
                    colors: [Color.black.opacity(0.18), Color(red: 0.015, green: 0.015, blue: 0.02).opacity(0.92)],
                    startPoint: .top,
                    endPoint: .center
                )
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
        }
    }

    // MARK: - 顶部导航栏

    private var topBar: some View {
        HStack(spacing: 10) {
            if let onClose {
                Button {
                    onClose()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                        .background(Color.white.opacity(0.10), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("返回对话")
            }

            HStack(spacing: 7) {
                ZStack {
                    Circle()
                        .fill(Color(red: 0.96, green: 0.13, blue: 0.18))
                        .frame(width: 26, height: 26)
                    Image(systemName: "play.fill")
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(.white)
                        .offset(x: 1)
                }
                Text("Music")
                    .font(.system(size: 20, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .layoutPriority(2)

            Spacer(minLength: 8)

            HStack(spacing: 8) {
                Button {
                    music.allowVoiceCoexistence.toggle()
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    coexistenceNotice = music.allowVoiceCoexistence
                        ? "已开启语音共存：通话保留低音背景乐，开口说话时自动深压防干扰声纹"
                        : "已切换语音避让：语音期间暂停记录进度，结束或切回播放器自动续播"
                    let currentNotice = coexistenceNotice
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3.2) {
                        if coexistenceNotice == currentNotice {
                            withAnimation(.easeOut(duration: 0.2)) { coexistenceNotice = nil }
                        }
                    }
                } label: {
                    Image(systemName: music.allowVoiceCoexistence ? "waveform.and.mic" : "mic.slash")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(music.allowVoiceCoexistence ? Color.green : Color.white.opacity(0.72))
                        .frame(width: 34, height: 34)
                        .background(
                            music.allowVoiceCoexistence ? Color.green.opacity(0.18) : Color.white.opacity(0.08),
                            in: Circle()
                        )
                        .overlay(
                            Circle().stroke(
                                music.allowVoiceCoexistence ? Color.green.opacity(0.45) : Color.white.opacity(0.12),
                                lineWidth: 0.6
                            )
                        )
                }
                .buttonStyle(.plain)
                .accessibilityLabel(music.allowVoiceCoexistence ? "语音共存已开启，点击切换为语音避让" : "语音避让模式，点击开启语音共存")

                Button {
                    showSourcesSheet = true
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "server.rack")
                            .font(.system(size: 12.5, weight: .semibold))
                        Text(music.enabledSelfHostedServers.isEmpty ? "音源" : "自建·\(music.enabledSelfHostedServers.count)")
                            .font(.system(size: 12.5, weight: .semibold))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .foregroundStyle(music.enabledSelfHostedServers.isEmpty ? Color.white.opacity(0.90) : Color.cyan)
                    .padding(.horizontal, 11)
                    .frame(height: 34)
                    .background(
                        music.enabledSelfHostedServers.isEmpty ? Color.white.opacity(0.09) : Color.cyan.opacity(0.16),
                        in: Capsule()
                    )
                    .overlay(
                        Capsule().stroke(
                            music.enabledSelfHostedServers.isEmpty ? Color.white.opacity(0.14) : Color.cyan.opacity(0.42),
                            lineWidth: 0.6
                        )
                    )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("管理音乐渠道与自建服务器")

                Button {
                    selectedTab = .search
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                        searchFocused = true
                    }
                } label: {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(.white.opacity(0.92))
                        .frame(width: 34, height: 34)
                        .background(Color.white.opacity(0.09), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("搜索歌曲")
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 10)
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12.5))
                .foregroundStyle(.orange)
            Text(message)
                .font(.system(size: 12.5))
                .foregroundStyle(.white.opacity(0.92))
                .lineLimit(2)
            Spacer(minLength: 4)
            Button {
                music.playbackError = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.white.opacity(0.7))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.18), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Color.orange.opacity(0.35), lineWidth: 0.6))
        .padding(.horizontal, 16)
        .padding(.bottom, 6)
    }

    private func infoBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: music.allowVoiceCoexistence ? "waveform.and.mic" : "play.circle.fill")
                .font(.system(size: 12.5))
                .foregroundStyle(.green)
            Text(message)
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(0.92))
                .lineLimit(2)
            Spacer(minLength: 4)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7.5)
        .background(Color.green.opacity(0.16), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Color.green.opacity(0.32), lineWidth: 0.6))
        .padding(.horizontal, 16)
        .padding(.bottom, 6)
    }

    // MARK: - Tab 1: 探索与歌单（YouTube Music 风格）

    private var exploreContent: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 22) {
                // 顶部心情/频道胶囊：已连 YouTube Music 会员时直接展示真实 YTM 频道（播客/休闲放松/焕活能量/轻松愉悦/派对…）
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        if music.ytmStatus.connected {
                            let isHomeSelected = music.selectedYTMMoodParams.isEmpty
                            Button {
                                Task { await music.loadYTMHome(moodParams: "") }
                            } label: {
                                Text("为你推荐")
                                    .font(.system(size: 13.5, weight: isHomeSelected ? .semibold : .medium))
                                    .foregroundStyle(isHomeSelected ? Color.black : Color.white.opacity(0.9))
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 7.5)
                                    .background(
                                        isHomeSelected ? Color.white : Color.white.opacity(0.10),
                                        in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    )
                            }
                            .buttonStyle(.plain)

                            ForEach(music.ytmMoods) { mood in
                                let selected = music.selectedYTMMoodParams == mood.params
                                Button {
                                    Task { await music.loadYTMHome(moodParams: mood.params) }
                                } label: {
                                    Text(mood.title)
                                        .font(.system(size: 13.5, weight: selected ? .semibold : .medium))
                                        .foregroundStyle(selected ? Color.black : Color.white.opacity(0.9))
                                        .padding(.horizontal, 14)
                                        .padding(.vertical, 7.5)
                                        .background(
                                            selected ? Color.white : Color.white.opacity(0.10),
                                            in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                                        )
                                }
                                .buttonStyle(.plain)
                            }
                        } else {
                            ForEach(moodChips, id: \.self) { chip in
                                let selected = selectedMoodChip == chip
                                Button {
                                    selectedMoodChip = chip
                                    if chip == "华语精选", let pl = music.featuredPlaylists.first(where: { $0.id == "curated-mandopop" }) {
                                        activePlaylist = pl
                                    }
                                } label: {
                                    Text(chip)
                                        .font(.system(size: 13.5, weight: selected ? .semibold : .medium))
                                        .foregroundStyle(selected ? Color.black : Color.white.opacity(0.9))
                                        .padding(.horizontal, 14)
                                        .padding(.vertical, 7.5)
                                        .background(
                                            selected ? Color.white : Color.white.opacity(0.10),
                                            in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                                        )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                }

                // YouTube Music 会员完整首页内容（含 16:9 播客/视频大卡片、时长角标、个人推荐与分类歌单）
                if music.ytmStatus.connected {
                    if music.isLoadingYTMMood && music.ytmShelves.isEmpty {
                        HStack(spacing: 10) {
                            ProgressView().tint(.white)
                            Text("正在加载你的 YouTube Music 会员首页…")
                                .font(.system(size: 13.5))
                                .foregroundStyle(.white.opacity(0.7))
                        }
                        .padding(.horizontal, 16)
                    } else {
                        ForEach(music.ytmShelves) { shelf in
                            ytmShelfSection(shelf)
                        }
                    }
                } else {
                    Button {
                        showYTMConnectSheet = true
                    } label: {
                        HStack(spacing: 12) {
                            ZStack {
                                Circle()
                                    .fill(Color(red: 0.96, green: 0.13, blue: 0.18))
                                    .frame(width: 38, height: 38)
                                Image(systemName: "play.fill")
                                    .font(.system(size: 14, weight: .bold))
                                    .foregroundStyle(.white)
                                    .offset(x: 1)
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text("连接我的 YouTube Music 会员")
                                    .font(.system(size: 15, weight: .bold))
                                    .foregroundStyle(.white)
                                Text("解锁完整版 YouTube Music 首页、播客、256k 全曲与个人歌单")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.white.opacity(0.68))
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 4)
                            Image(systemName: "chevron.right")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.5))
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        .background(
                            LinearGradient(
                                colors: [Color(red: 0.96, green: 0.13, blue: 0.18).opacity(0.24), Color.white.opacity(0.06)],
                                startPoint: .leading,
                                endPoint: .trailing
                            ),
                            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .stroke(Color(red: 0.96, green: 0.13, blue: 0.18).opacity(0.42), lineWidth: 0.7)
                        )
                        .padding(.horizontal, 16)
                    }
                    .buttonStyle(.plain)
                }

                // 自建音乐服务器曲库与歌单（已配置时置顶展示；未配置时展示精巧接入入口）
                if !music.selfHostedQuickPicks.isEmpty || !music.selfHostedPlaylists.isEmpty {
                    if !music.selfHostedQuickPicks.isEmpty {
                        VStack(alignment: .leading, spacing: 12) {
                            HStack {
                                sectionHeader("自建曲库直连", subtitle: "完整无损 · 语音点歌优先命中")
                                Spacer()
                                Button("播放全部") {
                                    music.playPlaylist(music.selfHostedQuickPicks)
                                }
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.88))
                                .padding(.horizontal, 11)
                                .padding(.vertical, 5)
                                .background(Color.cyan.opacity(0.22), in: Capsule())
                                .padding(.trailing, 16)
                            }
                            let cols = chunkTracks(music.selfHostedQuickPicks, size: 4)
                            ScrollView(.horizontal, showsIndicators: false) {
                                LazyHStack(alignment: .top, spacing: 14) {
                                    ForEach(Array(cols.enumerated()), id: \.offset) { _, colTracks in
                                        VStack(spacing: 8) {
                                            ForEach(colTracks) { track in
                                                MusicTrackRow(
                                                    track: track,
                                                    isCurrent: music.currentTrack?.id == track.id,
                                                    isPlaying: music.isPlaying && music.currentTrack?.id == track.id,
                                                    onTap: { music.play(track: track, inQueue: music.selfHostedQuickPicks) },
                                                    onAddToPlaylist: { trackForPlaylistPicker = track }
                                                )
                                            }
                                        }
                                        .frame(width: min(UIScreen.main.bounds.width - 44, 332))
                                    }
                                }
                                .padding(.horizontal, 16)
                            }
                        }
                    }

                    if !music.selfHostedPlaylists.isEmpty {
                        VStack(alignment: .leading, spacing: 12) {
                            sectionHeader("自建服务器歌单", subtitle: "Navidrome · Jellyfin · VPS 目录 · M3U")
                            ScrollView(.horizontal, showsIndicators: false) {
                                LazyHStack(spacing: 14) {
                                    ForEach(music.selfHostedPlaylists) { pl in
                                        playlistCard(pl, width: 148)
                                    }
                                }
                                .padding(.horizontal, 16)
                            }
                        }
                    }
                } else {
                    Button {
                        showSourcesSheet = true
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "server.rack")
                                .font(.system(size: 17, weight: .semibold))
                                .foregroundStyle(.cyan)
                                .frame(width: 36, height: 36)
                                .background(Color.cyan.opacity(0.15), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            VStack(alignment: .leading, spacing: 2) {
                                Text("接入自建音乐服务器")
                                    .font(.system(size: 14.5, weight: .semibold))
                                    .foregroundStyle(.white)
                                Text("Navidrome / Subsonic · Jellyfin / Emby · VPS 目录 · M3U")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.white.opacity(0.6))
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 4)
                            Image(systemName: "chevron.right")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.4))
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 11)
                        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).stroke(Color.white.opacity(0.10), lineWidth: 0.6))
                        .padding(.horizontal, 16)
                    }
                    .buttonStyle(.plain)
                }

                // 精选策划歌单（支持一键点播华语 & 完整 Lo-Fi / 电子流）
                VStack(alignment: .leading, spacing: 12) {
                    sectionHeader("为你精选歌单", subtitle: "华语经典 · 深夜专注 · 完整原声")
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: 14) {
                            ForEach(music.featuredPlaylists) { pl in
                                playlistCard(pl, width: 158)
                            }
                        }
                        .padding(.horizontal, 16)
                    }
                }

                // 快速点播（YouTube Music 标志性 4 行横向分栏）
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        sectionHeader("快速点播", subtitle: "点击即播 · 自动串联队列")
                        Spacer()
                        if !filteredQuickPicks.isEmpty {
                            Button("播放全部") {
                                music.playPlaylist(filteredQuickPicks)
                            }
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.88))
                            .padding(.horizontal, 11)
                            .padding(.vertical, 5)
                            .background(Color.white.opacity(0.12), in: Capsule())
                            .padding(.trailing, 16)
                        }
                    }

                    if music.isLoadingHome && filteredQuickPicks.isEmpty {
                        HStack(spacing: 10) {
                            ProgressView().tint(.white)
                            Text("正在拉取热门榜单与完整曲目…")
                                .font(.system(size: 13.5))
                                .foregroundStyle(.white.opacity(0.65))
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 24)
                    } else if let err = music.homeError, filteredQuickPicks.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(err)
                                .font(.system(size: 13.5))
                                .foregroundStyle(.white.opacity(0.7))
                            Button("重新加载") {
                                Task { await music.loadHomeIfNeeded(force: true) }
                            }
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(Color.white.opacity(0.15), in: Capsule())
                        }
                        .padding(.horizontal, 16)
                    } else {
                        let cols = chunkTracks(filteredQuickPicks, size: 4)
                        ScrollView(.horizontal, showsIndicators: false) {
                            LazyHStack(alignment: .top, spacing: 14) {
                                ForEach(Array(cols.enumerated()), id: \.offset) { _, colTracks in
                                    VStack(spacing: 8) {
                                        ForEach(colTracks) { track in
                                            MusicTrackRow(
                                                track: track,
                                                isCurrent: music.currentTrack?.id == track.id,
                                                isPlaying: music.isPlaying && music.currentTrack?.id == track.id,
                                                onTap: { music.play(track: track, inQueue: filteredQuickPicks) },
                                                onAddToPlaylist: { trackForPlaylistPicker = track }
                                            )
                                        }
                                    }
                                    .frame(width: min(UIScreen.main.bounds.width - 44, 332))
                                }
                            }
                            .padding(.horizontal, 16)
                        }
                    }
                }

                // Audius 热门完整歌单
                if !music.audiusPlaylists.isEmpty {
                    VStack(alignment: .leading, spacing: 12) {
                        sectionHeader("热门完整歌单", subtitle: "Audius 社区精选 · 全曲畅听")
                        ScrollView(.horizontal, showsIndicators: false) {
                            LazyHStack(spacing: 14) {
                                ForEach(music.audiusPlaylists) { pl in
                                    playlistCard(pl, width: 148)
                                }
                            }
                            .padding(.horizontal, 16)
                        }
                    }
                }

                // Deezer 全球排行榜歌单
                if !music.deezerPlaylists.isEmpty {
                    VStack(alignment: .leading, spacing: 12) {
                        sectionHeader("全球趋势歌单", subtitle: "Deezer 每日热播榜单")
                        ScrollView(.horizontal, showsIndicators: false) {
                            LazyHStack(spacing: 14) {
                                ForEach(music.deezerPlaylists) { pl in
                                    playlistCard(pl, width: 148)
                                }
                            }
                            .padding(.horizontal, 16)
                        }
                    }
                }

                // 24/7 在线音乐电台
                if !music.radioStations.isEmpty {
                    VStack(alignment: .leading, spacing: 12) {
                        sectionHeader("24/7 在线音乐电台", subtitle: "全天免费直播 · 随时随地放背景音")
                        let cols = chunkTracks(music.radioStations, size: 3)
                        ScrollView(.horizontal, showsIndicators: false) {
                            LazyHStack(alignment: .top, spacing: 14) {
                                ForEach(Array(cols.enumerated()), id: \.offset) { _, colTracks in
                                    VStack(spacing: 8) {
                                        ForEach(colTracks) { track in
                                            MusicTrackRow(
                                                track: track,
                                                isCurrent: music.currentTrack?.id == track.id,
                                                isPlaying: music.isPlaying && music.currentTrack?.id == track.id,
                                                onTap: { music.play(track: track, inQueue: music.radioStations) },
                                                onAddToPlaylist: { trackForPlaylistPicker = track }
                                            )
                                        }
                                    }
                                    .frame(width: min(UIScreen.main.bounds.width - 44, 332))
                                }
                            }
                            .padding(.horizontal, 16)
                        }
                    }
                }

                // 最近听过快捷栏
                if !music.history.isEmpty {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            sectionHeader("最近播放", subtitle: "随时续听")
                            Spacer()
                            Button("全部") {
                                librarySection = .history
                                selectedTab = .library
                            }
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.white.opacity(0.65))
                            .padding(.trailing, 16)
                        }
                        ScrollView(.horizontal, showsIndicators: false) {
                            LazyHStack(spacing: 12) {
                                ForEach(music.history.prefix(10)) { entry in
                                    Button {
                                        music.play(track: entry.track, inQueue: music.history.map(\.track))
                                    } label: {
                                        VStack(alignment: .leading, spacing: 6) {
                                            MusicArtworkView(urlString: entry.track.artworkURL, cornerRadius: 10)
                                                .frame(width: 112, height: 112)
                                            Text(entry.track.title)
                                                .font(.system(size: 13, weight: .semibold))
                                                .foregroundStyle(.white)
                                                .lineLimit(1)
                                            Text(entry.track.artist)
                                                .font(.system(size: 11.5))
                                                .foregroundStyle(.white.opacity(0.6))
                                                .lineLimit(1)
                                        }
                                        .frame(width: 112, alignment: .leading)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.horizontal, 16)
                        }
                    }
                }
            }
            .padding(.top, 4)
            .padding(.bottom, 22)
        }
        .refreshable {
            await music.loadHomeIfNeeded(force: true)
        }
    }

    // MARK: - Tab 2: 歌曲搜索

    private var searchContent: some View {
        VStack(spacing: 10) {
            // 搜索输入框
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.white.opacity(0.6))
                TextField("搜索歌曲、歌手、专辑或风格…", text: $music.searchQuery)
                    .font(.system(size: 15.5))
                    .foregroundStyle(.white)
                    .submitLabel(.search)
                    .focused($searchFocused)
                    .onSubmit {
                        music.performSearch()
                    }
                if !music.searchQuery.isEmpty {
                    Button {
                        music.searchQuery = ""
                        music.searchResults = []
                        music.searchError = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 16))
                            .foregroundStyle(.white.opacity(0.45))
                    }
                    .buttonStyle(.plain)
                }
                Button("搜索") {
                    searchFocused = false
                    music.performSearch()
                }
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(.black)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.white, in: Capsule())
            }
            .padding(.horizontal, 13)
            .padding(.vertical, 9)
            .background(Color.white.opacity(0.11), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
            .padding(.horizontal, 16)

            // 音源筛选胶囊（开启「仅播放完整版」时隐藏 30 秒试听筛选页签）
            let visibleFilters = MusicSearchFilter.allCases.filter {
                !music.onlineChannels.fullTracksOnly || ($0 != .itunes && $0 != .deezer)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(visibleFilters) { f in
                        let selected = music.searchFilter == f
                        Button {
                            music.searchFilter = f
                            if !music.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                music.performSearch()
                            }
                        } label: {
                            Text(f.rawValue)
                                .font(.system(size: 12.5, weight: selected ? .semibold : .medium))
                                .foregroundStyle(selected ? .black : .white.opacity(0.82))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(selected ? Color.white : Color.white.opacity(0.10), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
            }

            if music.isSearching {
                VStack(spacing: 12) {
                    ProgressView().tint(.white)
                    Text("正在检索多源曲库…")
                        .font(.system(size: 13.5))
                        .foregroundStyle(.white.opacity(0.65))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if !music.searchResults.isEmpty {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        HStack {
                            Text("找到 \(music.searchResults.count) 首曲目")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(.white.opacity(0.55))
                            Spacer()
                            Button("播放全部") {
                                music.playPlaylist(music.searchResults)
                            }
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.9))
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 4)

                        ForEach(music.searchResults) { track in
                            MusicTrackRow(
                                track: track,
                                isCurrent: music.currentTrack?.id == track.id,
                                isPlaying: music.isPlaying && music.currentTrack?.id == track.id,
                                onTap: {
                                    searchFocused = false
                                    music.play(track: track, inQueue: music.searchResults)
                                },
                                onAddToPlaylist: { trackForPlaylistPicker = track }
                            )
                            .padding(.horizontal, 16)
                        }
                    }
                    .padding(.bottom, 20)
                }
                .scrollDismissesKeyboard(.interactively)
            } else if let err = music.searchError {
                VStack(spacing: 10) {
                    Image(systemName: "music.note.list")
                        .font(.system(size: 30))
                        .foregroundStyle(.white.opacity(0.35))
                    Text(err)
                        .font(.system(size: 14))
                        .foregroundStyle(.white.opacity(0.68))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 28)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        if !music.recentSearches.isEmpty {
                            VStack(alignment: .leading, spacing: 10) {
                                HStack {
                                    Text("最近搜索")
                                        .font(.system(size: 15, weight: .bold))
                                        .foregroundStyle(.white)
                                    Spacer()
                                    Button("清空") {
                                        music.clearRecentSearches()
                                    }
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(.white.opacity(0.55))
                                }
                                ForEach(music.recentSearches, id: \.self) { kw in
                                    HStack(spacing: 12) {
                                        Button {
                                            searchFocused = false
                                            music.performSearch(query: kw)
                                        } label: {
                                            HStack(spacing: 10) {
                                                Image(systemName: "clock.arrow.circlepath")
                                                    .font(.system(size: 14))
                                                    .foregroundStyle(.white.opacity(0.55))
                                                Text(kw)
                                                    .font(.system(size: 15))
                                                    .foregroundStyle(.white.opacity(0.92))
                                                Spacer()
                                            }
                                            .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)

                                        Button {
                                            music.removeRecentSearch(kw)
                                        } label: {
                                            Image(systemName: "xmark")
                                                .font(.system(size: 12, weight: .medium))
                                                .foregroundStyle(.white.opacity(0.42))
                                                .frame(width: 28, height: 28)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                    .padding(.vertical, 3)
                                }
                            }
                            .padding(.horizontal, 16)
                        }

                        VStack(alignment: .leading, spacing: 10) {
                            Text("热门搜索")
                                .font(.system(size: 15, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 16)

                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 98), spacing: 8)], spacing: 8) {
                                ForEach(hotKeywords, id: \.self) { kw in
                                    Button {
                                        searchFocused = false
                                        music.performSearch(query: kw)
                                    } label: {
                                        Text(kw)
                                            .font(.system(size: 13.5, weight: .medium))
                                            .foregroundStyle(.white.opacity(0.9))
                                            .frame(maxWidth: .infinity)
                                            .padding(.vertical, 9)
                                            .background(Color.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.horizontal, 16)
                        }
                    }
                    .padding(.top, 8)
                    .padding(.bottom, 20)
                }
                .scrollDismissesKeyboard(.interactively)
            }
        }
    }

    // MARK: - Tab 3: 播放历史、我喜欢与我的歌单

    private var libraryContent: some View {
        VStack(spacing: 12) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(LibrarySection.allCases, id: \.self) { sec in
                        let active = librarySection == sec
                        Button {
                            librarySection = sec
                            if sec == .ytm {
                                Task { await music.loadYTMLibrary() }
                            }
                        } label: {
                            Text(sec.rawValue)
                                .font(.system(size: 13.5, weight: active ? .semibold : .medium))
                                .foregroundStyle(active ? .black : .white.opacity(0.85))
                                .padding(.horizontal, 14)
                                .padding(.vertical, 7)
                                .background(active ? Color.white : Color.white.opacity(0.10), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
            }

            switch librarySection {
            case .ytm:
                ytmLibraryView
            case .history:
                historyListView
            case .liked:
                likedListView
            case .playlists:
                customPlaylistsView
            }
        }
    }

    // MARK: - YouTube Music 首页货架与会员媒体库视图

    private func ytmShelfSection(_ shelf: YTMHomeShelf) -> some View {
        let shelfTracks: [MusicTrack] = shelf.items.compactMap {
            if case .track(let t) = $0 { return t }
            return nil
        }
        return VStack(alignment: .leading, spacing: 12) {
            sectionHeader(shelf.title)
            if shelf.style == .video {
                // 16:9 宽屏视频 / 播客卡片（还原官方 YouTube Music 播客与历史/冥想大卡片风格）
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 14) {
                        ForEach(shelf.items) { item in
                            switch item {
                            case .track(let track):
                                Button {
                                    music.play(track: track, inQueue: shelfTracks)
                                } label: {
                                    VStack(alignment: .leading, spacing: 7) {
                                        ZStack(alignment: .bottomTrailing) {
                                            MusicArtworkView(urlString: track.artworkURL, cornerRadius: 11)
                                                .frame(width: 268, height: 150)
                                            if track.duration > 0 {
                                                Text(track.formattedDuration)
                                                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                                    .foregroundStyle(.white)
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 3)
                                                    .background(Color.black.opacity(0.78), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                                                    .padding(8)
                                            }
                                        }
                                        Text(track.title)
                                            .font(.system(size: 14.5, weight: .semibold))
                                            .foregroundStyle(.white)
                                            .lineLimit(2)
                                            .multilineTextAlignment(.leading)
                                        Text(track.metaSubtitle ?? track.artist)
                                            .font(.system(size: 12))
                                            .foregroundStyle(.white.opacity(0.60))
                                            .lineLimit(1)
                                    }
                                    .frame(width: 268, alignment: .leading)
                                }
                                .buttonStyle(.plain)
                            case .playlist(let pl):
                                playlistCard(pl, width: 154)
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                }
            } else if shelf.style == .playlist {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 14) {
                        ForEach(shelf.items) { item in
                            switch item {
                            case .playlist(let pl):
                                playlistCard(pl, width: 154)
                            case .track(let track):
                                Button {
                                    music.play(track: track, inQueue: shelfTracks)
                                } label: {
                                    VStack(alignment: .leading, spacing: 7) {
                                        MusicArtworkView(urlString: track.artworkURL, cornerRadius: 11)
                                            .frame(width: 148, height: 148)
                                        Text(track.title)
                                            .font(.system(size: 14, weight: .semibold))
                                            .foregroundStyle(.white)
                                            .lineLimit(1)
                                        Text(track.artist)
                                            .font(.system(size: 12))
                                            .foregroundStyle(.white.opacity(0.58))
                                            .lineLimit(1)
                                    }
                                    .frame(width: 148, alignment: .leading)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                }
            } else {
                let cols = chunkTracks(shelfTracks, size: 4)
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 14) {
                        ForEach(Array(cols.enumerated()), id: \.offset) { _, colTracks in
                            VStack(spacing: 8) {
                                ForEach(colTracks) { track in
                                    MusicTrackRow(
                                        track: track,
                                        isCurrent: music.currentTrack?.id == track.id,
                                        isPlaying: music.isPlaying && music.currentTrack?.id == track.id,
                                        onTap: { music.play(track: track, inQueue: shelfTracks) },
                                        onAddToPlaylist: { trackForPlaylistPicker = track }
                                    )
                                }
                            }
                            .frame(width: min(UIScreen.main.bounds.width - 44, 332))
                        }
                    }
                    .padding(.horizontal, 16)
                }
            }
        }
    }

    private var ytmLibraryView: some View {
        Group {
            if !music.ytmStatus.connected {
                VStack(spacing: 14) {
                    Image(systemName: "play.circle.fill")
                        .font(.system(size: 42))
                        .foregroundStyle(Color(red: 0.96, green: 0.13, blue: 0.18))
                    Text("尚未连接 YouTube Music 会员")
                        .font(.system(size: 16.5, weight: .bold))
                        .foregroundStyle(.white)
                    Text("连接后可直接同步你在 YouTube Music 里的「顶过的音乐」、个人歌单与听歌历史，并全曲无广告畅听。")
                        .font(.system(size: 13))
                        .foregroundStyle(.white.opacity(0.6))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 34)
                    Button("立即连接会员账号") {
                        showYTMConnectSheet = true
                    }
                    .font(.system(size: 14.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
                    .background(Color(red: 0.96, green: 0.13, blue: 0.18), in: Capsule())
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if music.isLoadingYTMLibrary && music.ytmLikedSongs.isEmpty && music.ytmLibraryPlaylists.isEmpty {
                VStack(spacing: 10) {
                    ProgressView().tint(.white)
                    Text("正在同步你的 YouTube Music 会员曲库…")
                        .font(.system(size: 13.5))
                        .foregroundStyle(.white.opacity(0.65))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 18) {
                        if !music.ytmLibraryPlaylists.isEmpty {
                            VStack(alignment: .leading, spacing: 10) {
                                sectionHeader("我的 YTM 歌单", subtitle: music.ytmStatus.accountName)
                                ScrollView(.horizontal, showsIndicators: false) {
                                    LazyHStack(spacing: 12) {
                                        ForEach(music.ytmLibraryPlaylists) { pl in
                                            playlistCard(pl, width: 138)
                                        }
                                    }
                                    .padding(.horizontal, 16)
                                }
                            }
                        }

                        if !music.ytmLikedSongs.isEmpty {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    sectionHeader("顶过的音乐", subtitle: "\(music.ytmLikedSongs.count) 首")
                                    Spacer()
                                    Button("播放全部") {
                                        music.playPlaylist(music.ytmLikedSongs)
                                    }
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 5)
                                    .background(Color.white.opacity(0.14), in: Capsule())
                                    .padding(.trailing, 16)
                                }
                                ForEach(music.ytmLikedSongs.prefix(30)) { track in
                                    MusicTrackRow(
                                        track: track,
                                        isCurrent: music.currentTrack?.id == track.id,
                                        isPlaying: music.isPlaying && music.currentTrack?.id == track.id,
                                        onTap: { music.play(track: track, inQueue: music.ytmLikedSongs) },
                                        onAddToPlaylist: { trackForPlaylistPicker = track }
                                    )
                                    .padding(.horizontal, 16)
                                }
                            }
                        }

                        if !music.ytmHistory.isEmpty {
                            VStack(alignment: .leading, spacing: 8) {
                                sectionHeader("YTM 云端听歌历史")
                                ForEach(music.ytmHistory.prefix(20)) { track in
                                    MusicTrackRow(
                                        track: track,
                                        isCurrent: music.currentTrack?.id == track.id,
                                        isPlaying: music.isPlaying && music.currentTrack?.id == track.id,
                                        onTap: { music.play(track: track, inQueue: music.ytmHistory) },
                                        onAddToPlaylist: { trackForPlaylistPicker = track }
                                    )
                                    .padding(.horizontal, 16)
                                }
                            }
                        }
                    }
                    .padding(.bottom, 24)
                }
                .refreshable {
                    await music.loadYTMLibrary(force: true)
                }
            }
        }
    }

    private var historyListView: some View {
        Group {
            if music.history.isEmpty {
                emptyLibraryView(
                    icon: "clock.arrow.circlepath",
                    title: "还没有播放历史",
                    subtitle: "去「探索」或「搜索」点一首歌，你的听歌足迹会自动保存在这里"
                )
            } else {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        HStack {
                            Text("共 \(music.history.count) 首最近听过")
                                .font(.system(size: 12.5))
                                .foregroundStyle(.white.opacity(0.55))
                            Spacer()
                            Button("全部播放") {
                                music.playPlaylist(music.history.map(\.track))
                            }
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.9))
                            .padding(.trailing, 10)

                            Button("清空") {
                                music.clearHistory()
                            }
                            .font(.system(size: 12.5))
                            .foregroundStyle(.red.opacity(0.88))
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 4)

                        ForEach(music.history) { entry in
                            HStack(spacing: 8) {
                                MusicTrackRow(
                                    track: entry.track,
                                    subtitleOverride: "\(entry.track.artist) · \(relativeTime(entry.playedAt)) · 听过 \(entry.playCount) 次",
                                    isCurrent: music.currentTrack?.id == entry.track.id,
                                    isPlaying: music.isPlaying && music.currentTrack?.id == entry.track.id,
                                    onTap: {
                                        music.play(track: entry.track, inQueue: music.history.map(\.track))
                                    },
                                    onAddToPlaylist: { trackForPlaylistPicker = entry.track },
                                    onRemoveFromHistory: { music.removeHistoryEntry(id: entry.id) }
                                )
                            }
                            .padding(.horizontal, 16)
                        }
                    }
                    .padding(.bottom, 22)
                }
            }
        }
    }

    private var likedListView: some View {
        Group {
            if music.likedTracks.isEmpty {
                emptyLibraryView(
                    icon: "heart",
                    title: "暂无喜欢的歌曲",
                    subtitle: "播放时轻点红心，就能把喜欢的旋律永久留在这里"
                )
            } else {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        HStack {
                            Text("共 \(music.likedTracks.count) 首收藏")
                                .font(.system(size: 12.5))
                                .foregroundStyle(.white.opacity(0.55))
                            Spacer()
                            Button("播放全部") {
                                music.playPlaylist(music.likedTracks)
                            }
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 5)
                            .background(Color.white.opacity(0.14), in: Capsule())
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 4)

                        ForEach(music.likedTracks) { track in
                            MusicTrackRow(
                                track: track,
                                isCurrent: music.currentTrack?.id == track.id,
                                isPlaying: music.isPlaying && music.currentTrack?.id == track.id,
                                onTap: { music.play(track: track, inQueue: music.likedTracks) },
                                onAddToPlaylist: { trackForPlaylistPicker = track }
                            )
                            .padding(.horizontal, 16)
                        }
                    }
                    .padding(.bottom, 22)
                }
            }
        }
    }

    private var customPlaylistsView: some View {
        ScrollView {
            LazyVStack(spacing: 10) {
                HStack(spacing: 10) {
                    Button {
                        showCreatePlaylistAlert = true
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "plus.circle.fill")
                                .font(.system(size: 17))
                            Text("新建歌单")
                                .font(.system(size: 14, weight: .semibold))
                        }
                        .foregroundStyle(.black)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(Color.white, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                    }
                    .buttonStyle(.plain)

                    Button {
                        showAddStreamSheet = true
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "link")
                                .font(.system(size: 15, weight: .semibold))
                            Text("自定义流链接")
                                .font(.system(size: 14, weight: .semibold))
                        }
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 16)
                .padding(.top, 2)

                if music.customPlaylists.isEmpty {
                    emptyLibraryView(
                        icon: "music.note.list",
                        title: "还没有自建歌单",
                        subtitle: "点击上方「新建歌单」，或在任意歌曲右侧菜单选择「加入歌单」"
                    )
                    .padding(.top, 28)
                } else {
                    ForEach(music.customPlaylists) { pl in
                        Button {
                            activePlaylist = pl
                        } label: {
                            HStack(spacing: 12) {
                                MusicArtworkView(urlString: pl.artworkURL ?? pl.tracks.first?.artworkURL, cornerRadius: 10)
                                    .frame(width: 56, height: 56)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(pl.title)
                                        .font(.system(size: 15.5, weight: .semibold))
                                        .foregroundStyle(.white)
                                        .lineLimit(1)
                                    Text("\(pl.tracks.count) 首歌曲 · 个人歌单")
                                        .font(.system(size: 12.5))
                                        .foregroundStyle(.white.opacity(0.58))
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(.white.opacity(0.4))
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 6)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            if !pl.tracks.isEmpty {
                                Button {
                                    music.playPlaylist(pl.tracks)
                                } label: {
                                    Label("播放歌单", systemImage: "play.fill")
                                }
                            }
                            Button(role: .destructive) {
                                music.deleteCustomPlaylist(id: pl.id)
                            } label: {
                                Label("删除歌单", systemImage: "trash")
                            }
                        }
                    }
                }
            }
            .padding(.bottom, 22)
        }
    }

    // MARK: - 底部悬浮迷你播放器 + 底部导航栏

    private func miniPlayerBar(_ track: MusicTrack) -> some View {
        let progress = music.duration > 0 ? min(1, max(0, music.currentTime / music.duration)) : 0
        return VStack(spacing: 0) {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Rectangle().fill(Color.white.opacity(0.14))
                    Rectangle()
                        .fill(Color(red: 0.96, green: 0.16, blue: 0.22))
                        .frame(width: geo.size.width * progress)
                }
            }
            .frame(height: 2)

            HStack(spacing: 11) {
                MusicArtworkView(urlString: track.artworkURL, cornerRadius: 7, maxPixelSize: 128)
                    .frame(width: 44, height: 44)

                VStack(alignment: .leading, spacing: 2) {
                    Text(track.title)
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(music.isSuspendedByVoice
                         ? "语音中已暂避 · 结束自动续播"
                         : (music.isDuckedForVoice ? "\(track.artist) · 语音共存低音" : track.artist))
                        .font(.system(size: 12))
                        .foregroundStyle(music.isSuspendedByVoice || music.isDuckedForVoice ? Color.green.opacity(0.9) : Color.white.opacity(0.65))
                        .lineLimit(1)
                }

                Spacer(minLength: 6)

                Button {
                    music.togglePlayPause()
                } label: {
                    Group {
                        if music.isBuffering {
                            ProgressView().tint(.white).scaleEffect(0.8)
                        } else {
                            Image(systemName: music.isPlaying ? "pause.fill" : "play.fill")
                                .font(.system(size: 19, weight: .semibold))
                                .foregroundStyle(.white)
                        }
                    }
                    .frame(width: 38, height: 38)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button {
                    music.nextTrack(userInitiated: true)
                } label: {
                    Image(systemName: "forward.end.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.9))
                        .frame(width: 34, height: 38)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Color(red: 0.11, green: 0.11, blue: 0.13).opacity(0.96))
            .contentShape(Rectangle())
            .onTapGesture {
                music.isFullPlayerPresented = true
            }
        }
    }

    private var bottomTabBar: some View {
        HStack(spacing: 0) {
            ForEach(Tab.allCases, id: \.self) { tab in
                let selected = selectedTab == tab
                Button {
                    selectedTab = tab
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: tab.icon)
                            .font(.system(size: 18, weight: selected ? .semibold : .regular))
                        Text(tab.rawValue)
                            .font(.system(size: 10.5, weight: selected ? .semibold : .medium))
                    }
                    .foregroundStyle(selected ? .white : .white.opacity(0.5))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .background(Color(red: 0.06, green: 0.06, blue: 0.075).ignoresSafeArea(edges: .bottom))
        .overlay(alignment: .top) {
            Rectangle().fill(Color.white.opacity(0.08)).frame(height: 0.5)
        }
    }

    // MARK: - 辅助组件

    private func sectionHeader(_ title: String, subtitle: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 20, weight: .bold))
                .foregroundStyle(.white)
            if let subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.white.opacity(0.56))
            }
        }
        .padding(.horizontal, 16)
    }

    private func playlistCard(_ pl: MusicPlaylist, width: CGFloat) -> some View {
        Button {
            activePlaylist = pl
        } label: {
            VStack(alignment: .leading, spacing: 7) {
                ZStack(alignment: .bottomTrailing) {
                    if let art = pl.artworkURL, !art.isEmpty {
                        MusicArtworkView(urlString: art, cornerRadius: 12)
                            .frame(width: width, height: width)
                    } else {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [colorFromHex(pl.accentHex ?? "#D93025"), Color.black.opacity(0.75)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                            .frame(width: width, height: width)
                            .overlay(alignment: .topLeading) {
                                Image(systemName: "music.quarternote.3")
                                    .font(.system(size: 32, weight: .bold))
                                    .foregroundStyle(.white.opacity(0.28))
                                    .padding(14)
                            }
                            .overlay(alignment: .bottomLeading) {
                                Text(pl.title)
                                    .font(.system(size: 15, weight: .bold))
                                    .foregroundStyle(.white)
                                    .lineLimit(2)
                                    .padding(12)
                            }
                    }

                    Circle()
                        .fill(Color.black.opacity(0.62))
                        .frame(width: 32, height: 32)
                        .overlay(
                            Image(systemName: "play.fill")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle(.white)
                                .offset(x: 1)
                        )
                        .padding(8)
                }

                Text(pl.title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text(pl.subtitle.isEmpty ? pl.curator : pl.subtitle)
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.58))
                    .lineLimit(1)
            }
            .frame(width: width, alignment: .leading)
        }
        .buttonStyle(.plain)
    }

    private func emptyLibraryView(icon: String, title: String, subtitle: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 34))
                .foregroundStyle(.white.opacity(0.32))
            Text(title)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.white.opacity(0.88))
            Text(subtitle)
                .font(.system(size: 13))
                .foregroundStyle(.white.opacity(0.55))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 36)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var addCustomStreamSheet: some View {
        NavigationStack {
            Form {
                Section("直链音频流（支持 MP3 / M4A / AAC / HLS）") {
                    TextField("歌曲名称（选填）", text: $customStreamTitle)
                    TextField("歌手 / 来源（选填）", text: $customStreamArtist)
                    TextField("https://example.com/song.mp3", text: $customStreamURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                }
                Section {
                    Button {
                        if music.addAndPlayCustomStream(
                            title: customStreamTitle,
                            artist: customStreamArtist,
                            urlString: customStreamURL
                        ) {
                            customStreamTitle = ""
                            customStreamArtist = ""
                            customStreamURL = ""
                            showAddStreamSheet = false
                        }
                    } label: {
                        Text("立即播放")
                            .frame(maxWidth: .infinity)
                            .fontWeight(.semibold)
                    }
                    .disabled(customStreamURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .navigationTitle("播放自定义音频")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showAddStreamSheet = false }
                }
            }
        }
    }

    private func chunkTracks(_ list: [MusicTrack], size: Int) -> [[MusicTrack]] {
        guard size > 0, !list.isEmpty else { return [] }
        return stride(from: 0, to: list.count, by: size).map {
            Array(list[$0..<min($0 + size, list.count)])
        }
    }

    private func relativeTime(_ date: Date) -> String {
        let fmt = RelativeDateTimeFormatter()
        fmt.locale = Locale(identifier: "zh_CN")
        fmt.unitsStyle = .short
        return fmt.localizedString(for: date, relativeTo: Date())
    }

    private func colorFromHex(_ hex: String) -> Color {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        Scanner(string: cleaned).scanHexInt64(&int)
        guard cleaned.count == 6 else { return Color(red: 0.85, green: 0.18, blue: 0.15) }
        return Color(
            red: Double((int >> 16) & 0xFF) / 255.0,
            green: Double((int >> 8) & 0xFF) / 255.0,
            blue: Double(int & 0xFF) / 255.0
        )
    }
}

// MARK: - 聊天页悬浮迷你音乐控制条（边聊边听不打断）

struct ChatMusicMiniBar: View {
    @ObservedObject private var music = MusicPlayerManager.shared
    var onOpenPlayer: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            if let track = music.currentTrack {
                let progress = music.duration > 0 ? min(1, max(0, music.currentTime / music.duration)) : 0
                VStack(spacing: 0) {
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(AgyTheme.hairline)
                            Capsule()
                                .fill(AgyTheme.emberCoral)
                                .frame(width: geo.size.width * progress)
                        }
                    }
                    .frame(height: 2)
                    .padding(.horizontal, 14)

                    HStack(spacing: 10) {
                        MusicArtworkView(urlString: track.artworkURL, cornerRadius: 8, maxPixelSize: 128)
                            .frame(width: 34, height: 34)
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .stroke(AgyTheme.hairline, lineWidth: 0.6)
                            )

                        VStack(alignment: .leading, spacing: 1.5) {
                            Text(track.title)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(AgyTheme.textPrimary)
                                .lineLimit(1)
                            Text(music.isSuspendedByVoice
                                 ? "语音暂避 · 结束自动续播"
                                 : (music.isDuckedForVoice ? "\(track.artist) · 语音共存" : track.artist))
                                .font(.system(size: 11))
                                .foregroundStyle(music.isSuspendedByVoice || music.isDuckedForVoice ? AgyTheme.mint : AgyTheme.textSecondary)
                                .lineLimit(1)
                        }

                        Spacer(minLength: 4)

                        Button {
                            music.togglePlayPause()
                        } label: {
                            Group {
                                if music.isBuffering {
                                    ProgressView().scaleEffect(0.7)
                                } else {
                                    Image(systemName: music.isPlaying ? "pause.fill" : "play.fill")
                                        .font(.system(size: 14, weight: .semibold))
                                        .foregroundStyle(AgyTheme.textPrimary)
                                }
                            }
                            .frame(width: 32, height: 32)
                            .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(music.isPlaying ? "暂停音乐" : "继续播放")

                        Button {
                            music.nextTrack(userInitiated: true)
                        } label: {
                            Image(systemName: "forward.end.fill")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(AgyTheme.textSecondary)
                                .frame(width: 30, height: 32)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("下一首")

                        Button {
                            music.stop()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(AgyTheme.textTertiary)
                                .frame(width: 26, height: 32)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("关闭音乐条")
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                }
                .background(
                    RoundedRectangle(cornerRadius: 15, style: .continuous)
                        .fill(AgyTheme.surface)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 15, style: .continuous)
                        .stroke(AgyTheme.hairline, lineWidth: 0.75)
                )
                .padding(.horizontal, 14)
                .padding(.bottom, 6)
                .contentShape(Rectangle())
                .onTapGesture {
                    onOpenPlayer()
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .clipped()
        .animation(.timingCurve(0.22, 1.0, 0.36, 1.0, duration: 0.24), value: music.currentTrack?.id != nil)
    }
}

// MARK: - 全屏正在播放界面（YouTube Music 经典沉浸式布局：封面 / 实时歌词 / 接下来播放）

struct MusicFullPlayerSheet: View {
    @ObservedObject private var music = MusicPlayerManager.shared
    @Environment(\.dismiss) private var dismiss
    var onRequestAddToPlaylist: (MusicTrack) -> Void

    enum BottomPanel: String, CaseIterable {
        case player = "封面"
        case upNext = "接下来播放"
        case lyrics = "歌词"
        case history = "历史记录"
    }

    @State private var activePanel: BottomPanel = .player
    @State private var sliderValue: Double = 0
    @State private var isDraggingSlider = false

    private var effectiveDuration: Double {
        let d = max(music.duration, music.currentTrack?.duration ?? 0)
        return (d.isFinite && d > 0) ? d : 0
    }

    var body: some View {
        VStack(spacing: 0) {
            topPlayerHeader

            if activePanel == .player {
                mainPlayerBody
            } else {
                compactNowPlayingHeader
                secondaryPanelContent
            }

            bottomPanelSwitcher
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            // 严格约束于屏幕尺寸的沉浸式封面模糊背景，彻底杜绝 ZStack 被封面撑宽导致的左右裁剪
            GeometryReader { bgGeo in
                ZStack {
                    Color(red: 0.04, green: 0.04, blue: 0.06)
                    if let art = music.currentTrack?.artworkURL {
                        MusicArtworkView(urlString: art, cornerRadius: 0, maxPixelSize: 96)
                            .frame(width: bgGeo.size.width, height: bgGeo.size.height)
                            .blur(radius: 38)
                            .opacity(0.46)
                            .scaleEffect(1.2)
                            .clipped()
                    }
                    LinearGradient(
                        colors: [Color.black.opacity(0.28), Color.black.opacity(0.86)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                }
                .frame(width: bgGeo.size.width, height: bgGeo.size.height)
                .clipped()
            }
            .ignoresSafeArea()
        }
        .onAppear {
            let maxDur = max(effectiveDuration, 1)
            sliderValue = min(max(0, music.currentTime), maxDur)
            music.handleReturnedToPlayerView()
        }
        .onChange(of: music.currentTime) { val in
            if !isDraggingSlider {
                let maxDur = max(effectiveDuration, 1)
                sliderValue = min(max(0, val), maxDur)
            }
        }
        .onChange(of: music.currentTrack?.id) { _ in
            isDraggingSlider = false
            sliderValue = 0
        }
    }

    private var topPlayerHeader: some View {
        HStack(spacing: 12) {
            Button {
                dismiss()
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background(Color.white.opacity(0.14), in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("返回播放器")

            Spacer()

            // YouTube Music 顶部「歌曲 / 歌词」快速切换胶囊
            HStack(spacing: 2) {
                topModePill("歌曲", isSelected: activePanel != .lyrics) {
                    withAnimation(.timingCurve(0.22, 1.0, 0.36, 1.0, duration: 0.24)) { activePanel = .player }
                }
                topModePill("歌词", isSelected: activePanel == .lyrics) {
                    withAnimation(.timingCurve(0.22, 1.0, 0.36, 1.0, duration: 0.24)) { activePanel = .lyrics }
                }
            }
            .padding(3)
            .background(Color.white.opacity(0.12), in: Capsule())

            Spacer()

            AirPlayRoutePicker()
                .frame(width: 36, height: 36)
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 6)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 24)
                .onEnded { v in
                    if v.translation.height > 60 && abs(v.translation.height) > abs(v.translation.width) {
                        dismiss()
                    }
                }
        )
    }

    private func topModePill(_ title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(isSelected ? .white : .white.opacity(0.65))
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(isSelected ? Color.white.opacity(0.22) : Color.clear, in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private var mainPlayerBody: some View {
        GeometryReader { geo in
            let artSize = min(geo.size.width - 52, min(geo.size.height * 0.44, 340))
            VStack(spacing: 0) {
                Spacer(minLength: 8)

                // 大封面展示（带播放缩放阻尼感）
                MusicArtworkView(urlString: music.currentTrack?.artworkURL, cornerRadius: 16, maxPixelSize: 640)
                    .frame(width: max(180, artSize), height: max(180, artSize))
                    .shadow(color: .black.opacity(0.55), radius: 26, x: 0, y: 14)
                    .scaleEffect(music.isPlaying ? 1.0 : 0.94)
                    .animation(.spring(response: 0.36, dampingFraction: 0.78), value: music.isPlaying)

                Spacer(minLength: 16)

                // 歌名、歌手、收藏与加入歌单
                if let track = music.currentTrack {
                    HStack(alignment: .center, spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(track.title)
                                .font(.system(size: 22, weight: .bold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            HStack(spacing: 6) {
                                Text(track.artist)
                                    .font(.system(size: 15))
                                    .foregroundStyle(.white.opacity(0.72))
                                    .lineLimit(1)
                                Text(track.source.badgeText)
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(track.isPreview ? .orange : .green)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background((track.isPreview ? Color.orange : Color.green).opacity(0.16), in: Capsule())
                            }
                        }

                        Spacer(minLength: 8)

                        Button {
                            music.toggleLike(track)
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        } label: {
                            Image(systemName: music.isLiked(track) ? "heart.fill" : "heart")
                                .font(.system(size: 20, weight: .medium))
                                .foregroundStyle(music.isLiked(track) ? Color(red: 0.98, green: 0.22, blue: 0.32) : .white.opacity(0.85))
                                .frame(width: 38, height: 38)
                        }
                        .buttonStyle(.plain)

                        Button {
                            onRequestAddToPlaylist(track)
                        } label: {
                            Image(systemName: "text.badge.plus")
                                .font(.system(size: 18, weight: .medium))
                                .foregroundStyle(.white.opacity(0.85))
                                .frame(width: 36, height: 38)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 24)
                }

                // 可拖动进度条（直播电台自动切换为 LIVE 实时流标识）
                if music.currentTrack?.isLiveStream == true {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(Color(red: 0.96, green: 0.16, blue: 0.22))
                            .frame(width: 8, height: 8)
                        Text("LIVE 实时音频流")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.86))
                        Spacer()
                        Text("已听 \(MusicTrack.formatTime(music.currentTime))")
                            .font(.system(size: 12, weight: .medium, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.62))
                    }
                    .padding(.horizontal, 24)
                    .padding(.top, 22)
                    .padding(.bottom, 6)
                } else {
                    let dur = max(effectiveDuration, 1)
                    let sliderBinding = Binding<Double>(
                        get: { min(max(0, sliderValue), dur) },
                        set: { sliderValue = min(max(0, $0), dur) }
                    )
                    VStack(spacing: 6) {
                        Slider(
                            value: sliderBinding,
                            in: 0...dur,
                            onEditingChanged: { editing in
                                isDraggingSlider = editing
                                if editing {
                                    music.beginScrubbing()
                                } else {
                                    music.endScrubbing(at: min(max(0, sliderValue), dur))
                                }
                            }
                        )
                        .tint(.white)

                        HStack {
                            Text(MusicTrack.formatTime(isDraggingSlider ? sliderValue : music.currentTime))
                                .font(.system(size: 12, weight: .medium, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.72))
                            Spacer()
                            Text(MusicTrack.formatTime(effectiveDuration))
                                .font(.system(size: 12, weight: .medium, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.72))
                        }
                    }
                    .padding(.horizontal, 24)
                    .padding(.top, 18)
                }

                // 核心播放控制栏
                HStack(spacing: 0) {
                    Button {
                        music.toggleShuffle()
                    } label: {
                        Image(systemName: "shuffle")
                            .font(.system(size: 18, weight: .medium))
                            .foregroundStyle(music.isShuffled ? .white : .white.opacity(0.45))
                            .frame(width: 44, height: 44)
                    }
                    .buttonStyle(.plain)

                    Spacer()

                    Button {
                        music.previousTrack()
                    } label: {
                        Image(systemName: "backward.end.fill")
                            .font(.system(size: 26, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 52, height: 52)
                    }
                    .buttonStyle(.plain)

                    Spacer()

                    Button {
                        music.togglePlayPause()
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    } label: {
                        ZStack {
                            Circle()
                                .fill(Color.white)
                                .frame(width: 68, height: 68)
                            if music.isBuffering {
                                ProgressView().tint(.black)
                            } else {
                                Image(systemName: music.isPlaying ? "pause.fill" : "play.fill")
                                    .font(.system(size: 26, weight: .bold))
                                    .foregroundStyle(.black)
                                    .offset(x: music.isPlaying ? 0 : 2)
                            }
                        }
                    }
                    .buttonStyle(.plain)

                    Spacer()

                    Button {
                        music.nextTrack(userInitiated: true)
                    } label: {
                        Image(systemName: "forward.end.fill")
                            .font(.system(size: 26, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 52, height: 52)
                    }
                    .buttonStyle(.plain)

                    Spacer()

                    Button {
                        music.cycleRepeatMode()
                    } label: {
                        Image(systemName: music.repeatMode.iconName)
                            .font(.system(size: 18, weight: .medium))
                            .foregroundStyle(music.repeatMode == .off ? .white.opacity(0.45) : .white)
                            .frame(width: 44, height: 44)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 22)
                .padding(.top, 14)

                // 一行同步歌词预览条（点击即切入完整滚动歌词）
                if case .synced(let lines) = music.lyricsState,
                   let idx = music.activeLyricIndex,
                   lines.indices.contains(idx) {
                    Button {
                        withAnimation(.timingCurve(0.22, 1.0, 0.36, 1.0, duration: 0.24)) { activePanel = .lyrics }
                    } label: {
                        Text(lines[idx].text)
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(.white.opacity(0.84))
                            .lineLimit(1)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 6)
                            .background(Color.white.opacity(0.10), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 16)
                }

                Spacer(minLength: 10)
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
    }

    private var compactNowPlayingHeader: some View {
        HStack(spacing: 12) {
            MusicArtworkView(urlString: music.currentTrack?.artworkURL, cornerRadius: 8, maxPixelSize: 128)
                .frame(width: 46, height: 46)
            VStack(alignment: .leading, spacing: 2) {
                Text(music.currentTrack?.title ?? "")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text(music.currentTrack?.artist ?? "")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.white.opacity(0.68))
                    .lineLimit(1)
            }
            Spacer()
            Button {
                music.togglePlayPause()
            } label: {
                Image(systemName: music.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 38, height: 38)
                    .background(Color.white.opacity(0.14), in: Circle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .contentShape(Rectangle())
        .onTapGesture {
            withAnimation(.timingCurve(0.22, 1.0, 0.36, 1.0, duration: 0.24)) { activePanel = .player }
        }
    }

    @ViewBuilder
    private var secondaryPanelContent: some View {
        switch activePanel {
        case .player:
            EmptyView()
        case .upNext:
            upNextQueueView
        case .lyrics:
            lyricsPanelView
        case .history:
            fullPlayerHistoryView
        }
    }

    private var upNextQueueView: some View {
        ScrollView {
            LazyVStack(spacing: 6) {
                HStack {
                    Text("播放队列（\(music.queue.count) 首）")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.7))
                    Spacer()
                    Text(music.repeatMode.label)
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.55))
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 6)

                ForEach(Array(music.queue.enumerated()), id: \.offset) { idx, track in
                    HStack(spacing: 10) {
                        MusicTrackRow(
                            track: track,
                            isCurrent: idx == music.currentIndex,
                            isPlaying: idx == music.currentIndex && music.isPlaying,
                            onTap: { music.play(track: track, inQueue: music.queue) },
                            onAddToPlaylist: { onRequestAddToPlaylist(track) }
                        )
                        Button {
                            music.removeFromQueue(at: idx)
                        } label: {
                            Image(systemName: "minus.circle")
                                .font(.system(size: 16))
                                .foregroundStyle(.white.opacity(0.42))
                                .frame(width: 28, height: 34)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 18)
                }
            }
            .padding(.bottom, 16)
        }
    }

    private var lyricsPanelView: some View {
        Group {
            switch music.lyricsState {
            case .idle, .loading:
                VStack(spacing: 12) {
                    ProgressView().tint(.white)
                    Text("正在匹配时间轴同步歌词…")
                        .font(.system(size: 14))
                        .foregroundStyle(.white.opacity(0.68))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            case .synced(let lines):
                ScrollViewReader { proxy in
                    ScrollView(showsIndicators: false) {
                        LazyVStack(alignment: .leading, spacing: 18) {
                            Spacer().frame(height: 16)
                            ForEach(Array(lines.enumerated()), id: \.element.id) { idx, line in
                                let isActive = music.activeLyricIndex == idx
                                Button {
                                    music.seek(to: line.time)
                                } label: {
                                    Text(line.text)
                                        .font(.system(size: isActive ? 22 : 17, weight: isActive ? .bold : .medium))
                                        .foregroundStyle(isActive ? .white : .white.opacity(0.42))
                                        .multilineTextAlignment(.leading)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .scaleEffect(isActive ? 1.02 : 1.0, anchor: .leading)
                                        .animation(.easeOut(duration: 0.2), value: isActive)
                                }
                                .buttonStyle(.plain)
                                .id(line.id)
                            }
                            Spacer().frame(height: 90)
                        }
                        .padding(.horizontal, 24)
                    }
                    .onChange(of: music.activeLyricIndex) { newIdx in
                        guard let idx = newIdx, lines.indices.contains(idx) else { return }
                        withAnimation(.easeInOut(duration: 0.35)) {
                            proxy.scrollTo(lines[idx].id, anchor: .center)
                        }
                    }
                    .onAppear {
                        if let idx = music.activeLyricIndex, lines.indices.contains(idx) {
                            proxy.scrollTo(lines[idx].id, anchor: .center)
                        }
                    }
                }

            case .plain(let lines):
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("纯文本歌词（当前曲目暂无时间轴）")
                            .font(.system(size: 12))
                            .foregroundStyle(.white.opacity(0.45))
                            .padding(.bottom, 6)
                        ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.system(size: 17, weight: .medium))
                                .foregroundStyle(.white.opacity(0.86))
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 16)
                }

            case .unavailable(let reason):
                VStack(spacing: 12) {
                    Image(systemName: "quote.bubble")
                        .font(.system(size: 32))
                        .foregroundStyle(.white.opacity(0.38))
                    Text(reason)
                        .font(.system(size: 14.5))
                        .foregroundStyle(.white.opacity(0.7))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 36)
                    Button("重新匹配歌词") {
                        music.reloadLyrics()
                    }
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(Color.white.opacity(0.16), in: Capsule())
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private var fullPlayerHistoryView: some View {
        ScrollView {
            LazyVStack(spacing: 6) {
                ForEach(music.history) { entry in
                    MusicTrackRow(
                        track: entry.track,
                        isCurrent: music.currentTrack?.id == entry.track.id,
                        isPlaying: music.isPlaying && music.currentTrack?.id == entry.track.id,
                        onTap: { music.play(track: entry.track, inQueue: music.history.map(\.track)) },
                        onAddToPlaylist: { onRequestAddToPlaylist(entry.track) }
                    )
                    .padding(.horizontal, 18)
                }
            }
            .padding(.vertical, 8)
        }
    }

    private var bottomPanelSwitcher: some View {
        HStack(spacing: 0) {
            ForEach([BottomPanel.upNext, .lyrics, .history], id: \.self) { panel in
                let active = activePanel == panel
                Button {
                    withAnimation(.easeInOut(duration: 0.22)) {
                        activePanel = (active ? .player : panel)
                    }
                } label: {
                    VStack(spacing: 4) {
                        Text(panel.rawValue)
                            .font(.system(size: 13.5, weight: active ? .bold : .semibold))
                            .foregroundStyle(active ? .white : .white.opacity(0.62))
                        Capsule()
                            .fill(active ? Color.white : Color.clear)
                            .frame(width: 24, height: 2.5)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
        .background(Color.black.opacity(0.32).ignoresSafeArea(edges: .bottom))
    }
}

// MARK: - 歌单详情与点播 Sheet

struct MusicPlaylistDetailSheet: View {
    let playlist: MusicPlaylist
    var onRequestAddToPlaylist: (MusicTrack) -> Void

    @ObservedObject private var music = MusicPlayerManager.shared
    @Environment(\.dismiss) private var dismiss
    @State private var tracks: [MusicTrack] = []
    @State private var isLoading = true

    var body: some View {
        NavigationStack {
            ZStack {
                Color(red: 0.02, green: 0.02, blue: 0.03).ignoresSafeArea()

                ScrollView {
                    VStack(spacing: 18) {
                        // 歌单头图与操作区
                        VStack(spacing: 12) {
                            MusicArtworkView(
                                urlString: playlist.artworkURL ?? tracks.first?.artworkURL,
                                cornerRadius: 14
                            )
                            .frame(width: 184, height: 184)
                            .shadow(color: .black.opacity(0.5), radius: 18, y: 10)

                            Text(playlist.title)
                                .font(.system(size: 22, weight: .bold))
                                .foregroundStyle(.white)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 20)

                            if !playlist.subtitle.isEmpty {
                                Text(playlist.subtitle)
                                    .font(.system(size: 13.5))
                                    .foregroundStyle(.white.opacity(0.65))
                                    .multilineTextAlignment(.center)
                                    .padding(.horizontal, 24)
                            }

                            Text("\(playlist.curator) · \(tracks.isEmpty ? playlist.trackCount : tracks.count) 首")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(.white.opacity(0.5))

                            HStack(spacing: 12) {
                                Button {
                                    music.playPlaylist(tracks, shuffle: false)
                                } label: {
                                    HStack(spacing: 7) {
                                        Image(systemName: "play.fill")
                                        Text("全部播放")
                                    }
                                    .font(.system(size: 14.5, weight: .semibold))
                                    .foregroundStyle(.black)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 11)
                                    .background(Color.white, in: Capsule())
                                }
                                .buttonStyle(.plain)
                                .disabled(tracks.isEmpty)

                                Button {
                                    music.playPlaylist(tracks, shuffle: true)
                                } label: {
                                    HStack(spacing: 7) {
                                        Image(systemName: "shuffle")
                                        Text("随机播放")
                                    }
                                    .font(.system(size: 14.5, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 11)
                                    .background(Color.white.opacity(0.14), in: Capsule())
                                }
                                .buttonStyle(.plain)
                                .disabled(tracks.isEmpty)
                            }
                            .padding(.horizontal, 24)
                        }
                        .padding(.top, 10)

                        if isLoading {
                            ProgressView()
                                .tint(.white)
                                .padding(.top, 30)
                        } else if tracks.isEmpty {
                            Text("歌单暂时为空")
                                .font(.system(size: 14))
                                .foregroundStyle(.white.opacity(0.55))
                                .padding(.top, 26)
                        } else {
                            LazyVStack(spacing: 6) {
                                ForEach(tracks) { track in
                                    MusicTrackRow(
                                        track: track,
                                        isCurrent: music.currentTrack?.id == track.id,
                                        isPlaying: music.isPlaying && music.currentTrack?.id == track.id,
                                        onTap: { music.play(track: track, inQueue: tracks) },
                                        onAddToPlaylist: { onRequestAddToPlaylist(track) },
                                        onRemoveFromCustomPlaylist: playlist.kind == .userCustom ? {
                                            music.removeTrack(trackId: track.id, fromCustomPlaylistId: playlist.id)
                                            tracks.removeAll { $0.id == track.id }
                                        } : nil
                                    )
                                    .padding(.horizontal, 16)
                                }
                            }
                        }
                    }
                    .padding(.bottom, 30)
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                        .foregroundStyle(.white)
                }
            }
            .task {
                isLoading = true
                tracks = await music.fetchTracks(for: playlist)
                isLoading = false
            }
        }
    }
}

// MARK: - 加入歌单选择器

struct AddToPlaylistSheet: View {
    let track: MusicTrack
    @ObservedObject private var music = MusicPlayerManager.shared
    @Environment(\.dismiss) private var dismiss
    @State private var newName = ""

    var body: some View {
        NavigationStack {
            List {
                Section("新建并加入") {
                    HStack {
                        TextField("输入新歌单名", text: $newName)
                        Button("创建并加入") {
                            let pl = music.createCustomPlaylist(title: newName)
                            music.addTrack(track, toCustomPlaylistId: pl.id)
                            dismiss()
                        }
                        .disabled(newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                if !music.customPlaylists.isEmpty {
                    Section("我的歌单") {
                        ForEach(music.customPlaylists) { pl in
                            Button {
                                music.addTrack(track, toCustomPlaylistId: pl.id)
                                dismiss()
                            } label: {
                                HStack {
                                    Text(pl.title)
                                        .foregroundStyle(.primary)
                                    Spacer()
                                    Text("\(pl.tracks.count) 首")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("加入歌单")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
        }
    }
}

// MARK: - 通用曲目行组件

struct MusicTrackRow: View {
    let track: MusicTrack
    var subtitleOverride: String? = nil
    let isCurrent: Bool
    let isPlaying: Bool
    let onTap: () -> Void
    let onAddToPlaylist: () -> Void
    var onRemoveFromHistory: (() -> Void)? = nil
    var onRemoveFromCustomPlaylist: (() -> Void)? = nil

    @ObservedObject private var music = MusicPlayerManager.shared

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                MusicArtworkView(urlString: track.artworkURL, cornerRadius: 8, maxPixelSize: 128)
                    .frame(width: 50, height: 50)
                if isCurrent {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.black.opacity(0.45))
                        .frame(width: 50, height: 50)
                    Image(systemName: isPlaying ? "waveform" : "pause.fill")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(.white)
                }
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(track.title)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(isCurrent ? Color(red: 1.0, green: 0.34, blue: 0.38) : .white)
                        .lineLimit(1)

                    if !track.isPreview {
                        let badgeColor: Color = track.source == .youtubeMusic
                            ? Color(red: 0.96, green: 0.20, blue: 0.25)
                            : (track.source.isSelfHosted ? .cyan : (track.isLiveStream ? .pink : .green))
                        Text(track.source.badgeText)
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(badgeColor)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(badgeColor.opacity(0.16), in: Capsule())
                    }
                }

                Text(subtitleOverride ?? "\(track.artist) · \(track.formattedDuration)")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.white.opacity(0.58))
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            Menu {
                Button {
                    music.playNextInQueue(track)
                } label: {
                    Label("下一首播放", systemImage: "text.insert")
                }
                Button {
                    music.appendToQueue(track)
                } label: {
                    Label("加入播放队列", systemImage: "text.append")
                }
                Button {
                    music.toggleLike(track)
                } label: {
                    Label(music.isLiked(track) ? "取消喜欢" : "我喜欢", systemImage: music.isLiked(track) ? "heart.slash" : "heart")
                }
                Button {
                    onAddToPlaylist()
                } label: {
                    Label("加入歌单", systemImage: "text.badge.plus")
                }
                if let onRemoveFromHistory {
                    Divider()
                    Button(role: .destructive, action: onRemoveFromHistory) {
                        Label("移出播放历史", systemImage: "trash")
                    }
                }
                if let onRemoveFromCustomPlaylist {
                    Divider()
                    Button(role: .destructive, action: onRemoveFromCustomPlaylist) {
                        Label("从歌单移除", systemImage: "minus.circle")
                    }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.white.opacity(0.55))
                    .frame(width: 32, height: 36)
                    .contentShape(Rectangle())
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
    }
}

// MARK: - 缓存封面视图与 AirPlay 路由按钮

struct MusicArtworkView: View {
    let urlString: String?
    let cornerRadius: CGFloat
    var maxPixelSize: CGFloat = 320

    @State private var image: UIImage?

    var body: some View {
        Color.clear
            .overlay {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                } else {
                    ZStack {
                        LinearGradient(
                            colors: [Color(red: 0.22, green: 0.22, blue: 0.26), Color(red: 0.11, green: 0.11, blue: 0.14)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                        Image(systemName: "music.note")
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.35))
                    }
                }
            }
            .clipped()
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .task(id: "\(urlString ?? "")|\(Int(maxPixelSize))") {
                guard let urlString, let url = URL(string: urlString) else {
                    image = nil
                    return
                }
                image = await MusicArtworkLoader.load(url: url, maxPixelSize: maxPixelSize)
            }
    }
}

private struct AirPlayRoutePicker: UIViewRepresentable {
    final class Coordinator: NSObject, AVRoutePickerViewDelegate {
        func routePickerViewWillBeginPresentingRoutes(_ routePickerView: AVRoutePickerView) {
            Task { @MainActor in
                if RealtimeVoiceManager.shared.isCallOngoing {
                    RealtimeVoiceManager.shared.prepareForSystemRoutePicker()
                } else {
                    try? AVAudioSession.sharedInstance().overrideOutputAudioPort(.none)
                }
            }
        }

        func routePickerViewDidEndPresentingRoutes(_ routePickerView: AVRoutePickerView) {
            Task { @MainActor in
                if RealtimeVoiceManager.shared.isCallOngoing {
                    RealtimeVoiceManager.shared.didDismissSystemRoutePicker()
                }
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> AVRoutePickerView {
        let v = AVRoutePickerView()
        v.activeTintColor = UIColor(red: 0.96, green: 0.16, blue: 0.22, alpha: 1.0)
        v.tintColor = UIColor.white.withAlphaComponent(0.86)
        v.prioritizesVideoDevices = false
        v.delegate = context.coordinator
        return v
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}
