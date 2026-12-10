import SwiftUI
import UIKit

/// 对标 OpenMinis FileBrowserView：VPS 工作区文件浏览器 + 在线编辑 + 网页/图片预览 + 一键 @引用 到对话
struct FileBrowserSheet: View {
    @EnvironmentObject var state: AppState
    @Environment(\.dismiss) private var dismiss

    var embedded: Bool = false
    var initialPath: String? = nil
    var onMentionPath: ((String) -> Void)? = nil

    @State private var currentPath: String = ""
    @State private var parentPath: String? = nil
    @State private var roots: [FSRootItem] = []
    @State private var entries: [FSEntryItem] = []
    @State private var totalCount: Int = 0
    @State private var isTruncated: Bool = false
    @State private var isCurrentDirWritable: Bool = true
    @State private var filterText: String = ""
    @State private var serverFilterQuery: String = ""
    @State private var filterSearchTask: Task<Void, Never>? = nil
    @State private var isLoading = false
    @State private var errorText: String? = nil

    @State private var editingFile: FSEntryItem? = nil
    @State private var previewImagePath: String? = nil
    @State private var webPreview: WebPreviewContent? = nil
    @State private var shareFileURL: URL? = nil
    @State private var isDownloading = false

    @State private var showNewFolderAlert = false
    @State private var newFolderName = ""
    @State private var showNewFileAlert = false
    @State private var newFileName = ""
    @State private var deletingEntry: FSEntryItem? = nil
    @ObservedObject private var appearance = AppearanceSettings.shared

    /// 最长匹配根目录高亮，避免 _uploads 同时点亮「工作区」与「上传文件」
    private var activeRootPath: String? {
        roots
            .filter { currentPath == $0.path || currentPath.hasPrefix($0.path + "/") }
            .max(by: { $0.path.count < $1.path.count })?
            .path
    }

    private func canDelete(_ entry: FSEntryItem) -> Bool {
        guard isCurrentDirWritable else { return false }
        let p = entry.path.hasSuffix("/") ? String(entry.path.dropLast()) : entry.path
        if roots.contains(where: { $0.path == p }) { return false }
        if p == "/opt/agy-web" || p.hasPrefix("/opt/agy-web/") { return false }
        if p.hasSuffix("/agy-web-run") || p.hasSuffix("/agy-web-run/_uploads") { return false }
        return true
    }

    private var filteredEntries: [FSEntryItem] {
        let kw = filterText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !kw.isEmpty else { return entries }
        return entries.filter { $0.name.lowercased().contains(kw) }
    }

    var body: some View {
        Group {
            if embedded {
                contentBody
            } else {
                NavigationStack {
                    contentBody
                        .toolbar {
                            ToolbarItem(placement: .navigationBarLeading) {
                                Button("关闭") { dismiss() }
                            }
                        }
                }
            }
        }
        .task {
            if currentPath.isEmpty {
                await loadDir(initialPath)
            }
        }
        .onChange(of: filterText) { newVal in
            guard isTruncated || !serverFilterQuery.isEmpty else { return }
            filterSearchTask?.cancel()
            let trimmed = newVal.trimmingCharacters(in: .whitespacesAndNewlines)
            filterSearchTask = Task {
                try? await Task.sleep(nanoseconds: 240_000_000)
                guard !Task.isCancelled else { return }
                await loadDir(currentPath.isEmpty ? nil : currentPath, query: trimmed.isEmpty ? nil : trimmed)
            }
        }
        .sheet(item: $editingFile) { entry in
            RemoteFileEditorSheet(
                entry: entry,
                onMentionPath: onMentionPath != nil ? { p in
                    editingFile = nil
                    onMentionPath?(p)
                    if !embedded { dismiss() }
                } : nil,
                onSaved: {
                    Task { await loadDir(currentPath, query: serverFilterQuery.isEmpty ? nil : serverFilterQuery) }
                }
            )
            .environmentObject(state)
        }
        .sheet(item: $webPreview) { content in
            WebPreviewSheet(content: content)
        }
        .sheet(isPresented: Binding(
            get: { previewImagePath != nil },
            set: { if !$0 { previewImagePath = nil } }
        )) {
            if let p = previewImagePath {
                NavigationStack {
                    GeometryReader { previewGeo in
                        ScrollView([.vertical, .horizontal]) {
                            AuthImage(
                                path: p,
                                maxWidth: max(280, previewGeo.size.width - 32),
                                maxHeight: max(360, previewGeo.size.height - 32),
                                corner: 12,
                                thumbWidth: 0
                            )
                            .padding()
                            .frame(minWidth: previewGeo.size.width, minHeight: previewGeo.size.height)
                        }
                    }
                    .navigationTitle((p as NSString).lastPathComponent)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .navigationBarLeading) {
                            Button("关闭") { previewImagePath = nil }
                        }
                        if let onMentionPath {
                            ToolbarItem(placement: .navigationBarTrailing) {
                                Button("@引用") {
                                    previewImagePath = nil
                                    onMentionPath(p)
                                    if !embedded { dismiss() }
                                }
                            }
                        }
                    }
                }
            }
        }
        .sheet(isPresented: Binding(
            get: { shareFileURL != nil },
            set: { if !$0 { shareFileURL = nil } }
        )) {
            if let url = shareFileURL {
                ActivityShareSheet(items: [url])
            }
        }
        .alert("新建文件夹", isPresented: $showNewFolderAlert) {
            TextField("文件夹名称", text: $newFolderName)
            Button("取消", role: .cancel) { newFolderName = "" }
            Button("创建") {
                let name = newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
                newFolderName = ""
                guard !name.isEmpty, !currentPath.isEmpty else { return }
                let target = (currentPath as NSString).appendingPathComponent(name)
                Task {
                    do {
                        let r = try await APIClient.shared.fsMkdir(path: target)
                        if r.ok == true {
                            state.showToast("已创建 \(name)")
                            await loadDir(currentPath)
                        } else {
                            state.showToast(r.error ?? "创建失败")
                        }
                    } catch {
                        state.showToast("创建失败：\(error.localizedDescription)")
                    }
                }
            }
        }
        .alert("新建文件", isPresented: $showNewFileAlert) {
            TextField("文件名，如 notes.md / demo.html", text: $newFileName)
            Button("取消", role: .cancel) { newFileName = "" }
            Button("创建") {
                let name = newFileName.trimmingCharacters(in: .whitespacesAndNewlines)
                newFileName = ""
                guard !name.isEmpty, !currentPath.isEmpty else { return }
                let target = (currentPath as NSString).appendingPathComponent(name)
                Task {
                    do {
                        let r = try await APIClient.shared.fsWrite(path: target, content: "", createOnly: true)
                        if r.ok == true {
                            state.showToast("已创建 \(name)")
                            await loadDir(currentPath)
                            if let created = entries.first(where: { $0.path == (r.path ?? target) || $0.name == name }) {
                                editingFile = created
                            }
                        } else {
                            state.showToast(r.error ?? "创建失败")
                        }
                    } catch {
                        state.showToast("创建失败：\(error.localizedDescription)")
                    }
                }
            }
        }
        .alert("确认删除", isPresented: Binding(
            get: { deletingEntry != nil },
            set: { if !$0 { deletingEntry = nil } }
        )) {
            Button("取消", role: .cancel) { deletingEntry = nil }
            Button("删除", role: .destructive) {
                guard let entry = deletingEntry else { return }
                deletingEntry = nil
                Task {
                    do {
                        _ = try await APIClient.shared.fsDelete(path: entry.path)
                        state.showToast("已删除 \(entry.name)")
                        await loadDir(currentPath, query: serverFilterQuery.isEmpty ? nil : serverFilterQuery)
                    } catch {
                        state.showToast("删除失败：\(error.localizedDescription)")
                    }
                }
            }
        } message: {
            Text("确定删除「\(deletingEntry?.name ?? "")」吗？此操作不可撤销。")
        }
    }

    private var contentBody: some View {
        VStack(spacing: 0) {
            // 快捷根目录切换条（最长匹配唯一高亮）
            if !roots.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(roots) { root in
                            let active = root.path == activeRootPath
                            Button {
                                filterText = ""
                                serverFilterQuery = ""
                                Task { await loadDir(root.path) }
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: root.icon ?? "folder.fill")
                                        .font(.system(size: 11.5, weight: .semibold))
                                    Text(root.name)
                                        .font(.system(size: 12.5, weight: .medium))
                                }
                                .foregroundStyle(active ? appearance.onAccent : Color.primary)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 6)
                                .background(
                                    active ? appearance.accent : Color(.secondarySystemBackground),
                                    in: Capsule()
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                }
            }

            // 当前路径栏 + 返回上级
            HStack(spacing: 8) {
                if let p = parentPath {
                    Button {
                        filterText = ""
                        serverFilterQuery = ""
                        Task { await loadDir(p) }
                    } label: {
                        Image(systemName: "arrow.up.left")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(appearance.accent)
                            .frame(width: 26, height: 26)
                            .background(appearance.accent.opacity(0.12), in: Circle())
                    }
                    .buttonStyle(.plain)
                }

                Text(currentPath.isEmpty ? "加载中…" : currentPath)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.head)

                Spacer(minLength: 4)

                if !isCurrentDirWritable {
                    Text("只读")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.orange.opacity(0.14), in: Capsule())
                }

                if isDownloading {
                    ProgressView().scaleEffect(0.72)
                }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 6)

            if isTruncated {
                HStack(spacing: 6) {
                    Image(systemName: "line.3.horizontal.decrease.circle")
                        .font(.system(size: 11.5))
                        .foregroundStyle(appearance.accent)
                    Text("目录共 \(totalCount) 项，当前展示前 \(entries.count) 项；输入关键词可服务端实时检索")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(appearance.accent.opacity(0.07))
            }

            Divider().opacity(0.4)

            if isLoading && entries.isEmpty {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("正在加载 VPS 目录…")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let err = errorText, entries.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 30))
                        .foregroundStyle(.orange)
                    Text(err)
                        .font(.system(size: 13.5))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Button("重试") {
                        Task { await loadDir(currentPath.isEmpty ? nil : currentPath) }
                    }
                    .buttonStyle(.bordered)
                }
                .padding()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if filteredEntries.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "folder")
                        .font(.system(size: 30))
                        .foregroundStyle(.tertiary)
                    Text(filterText.isEmpty ? "当前目录为空" : "没有匹配的文件")
                        .font(.system(size: 13.5))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(filteredEntries) { entry in
                        Button {
                            openEntry(entry)
                        } label: {
                            entryRow(entry)
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            if let onMentionPath {
                                Button {
                                    onMentionPath(entry.path)
                                    if !embedded { dismiss() }
                                } label: {
                                    Label("@引用到当前对话", systemImage: "at")
                                }
                            }
                            Button {
                                UIPasteboard.general.string = entry.path
                                state.showToast("已复制路径")
                            } label: {
                                Label("复制完整路径", systemImage: "doc.on.doc")
                            }
                            if entry.isHtml {
                                Button {
                                    openHTMLPreview(entry)
                                } label: {
                                    Label("渲染预览网页", systemImage: "safari")
                                }
                            }
                            if !entry.isDir {
                                Button {
                                    downloadAndShare(entry)
                                } label: {
                                    Label("下载 / 分享文件", systemImage: "square.and.arrow.up")
                                }
                            }
                            if canDelete(entry) {
                                Button(role: .destructive) {
                                    deletingEntry = entry
                                } label: {
                                    Label(entry.isSymlink == true ? "移除软链接" : "删除", systemImage: "trash")
                                }
                            }
                        }
                    }
                }
                .listStyle(.plain)
                .refreshable {
                    await loadDir(currentPath.isEmpty ? nil : currentPath, query: serverFilterQuery.isEmpty ? nil : serverFilterQuery)
                }
            }
        }
        .searchable(text: $filterText, placement: .navigationBarDrawer(displayMode: .automatic), prompt: isTruncated ? "服务端搜索当前目录文件名" : "筛选当前目录文件名")
        .navigationTitle("VPS 工作区文件")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                if isCurrentDirWritable {
                    Menu {
                        Button {
                            showNewFileAlert = true
                        } label: {
                            Label("新建文件", systemImage: "doc.badge.plus")
                        }
                        Button {
                            showNewFolderAlert = true
                        } label: {
                            Label("新建文件夹", systemImage: "folder.badge.plus")
                        }
                    } label: {
                        Image(systemName: "plus")
                    }
                }
                Button {
                    Task { await loadDir(currentPath.isEmpty ? nil : currentPath, query: serverFilterQuery.isEmpty ? nil : serverFilterQuery) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
            }
        }
    }

    private func entryRow(_ entry: FSEntryItem) -> some View {
        let icon: (symbol: String, color: Color) = entry.isDir
            ? ("folder.fill", .blue)
            : (entry.isImage ? ("photo.fill", .pink) : MessageRow.fileIconInfo(for: entry.name))
        let sizeText = entry.isDir
            ? (entry.isSymlink == true ? "文件夹链接" : "文件夹")
            : ByteCountFormatter.string(fromByteCount: Int64(max(0, entry.size)), countStyle: .file)
        let dateText = Date(timeIntervalSince1970: entry.mtime).formatted(date: .abbreviated, time: .shortened)

        return HStack(spacing: 11) {
            Image(systemName: icon.symbol)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(icon.color)
                .frame(width: 34, height: 34)
                .background(icon.color.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(entry.name)
                    .font(.system(size: 14.5, weight: entry.isDir ? .semibold : .regular))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("\(sizeText) · \(dateText)")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            if entry.isHtml {
                Button {
                    openHTMLPreview(entry)
                } label: {
                    Text("预览")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.indigo)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.indigo.opacity(0.12), in: Capsule())
                }
                .buttonStyle(.borderless)
            }

            if let onMentionPath, !entry.isDir {
                Button {
                    onMentionPath(entry.path)
                    if !embedded { dismiss() }
                } label: {
                    Text("@引用")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(appearance.accent)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(appearance.accent.opacity(0.12), in: Capsule())
                }
                .buttonStyle(.borderless)
            }

            if entry.isDir {
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 2)
    }

    private func loadDir(_ path: String?, query: String? = nil) async {
        isLoading = true
        errorText = nil
        serverFilterQuery = query ?? ""
        do {
            let r = try await APIClient.shared.fsList(path: path, query: query)
            if r.ok == true {
                currentPath = r.path ?? ""
                parentPath = r.parent
                if let rs = r.roots, !rs.isEmpty { roots = rs }
                entries = r.items ?? []
                totalCount = r.total ?? entries.count
                isTruncated = r.truncated ?? false
                if let w = r.writable {
                    isCurrentDirWritable = w
                } else {
                    isCurrentDirWritable = !(currentPath == "/opt/agy-web" || currentPath.hasPrefix("/opt/agy-web/"))
                }
            } else {
                errorText = r.error ?? "加载目录失败"
            }
        } catch {
            errorText = error.localizedDescription
        }
        isLoading = false
    }

    private func openEntry(_ entry: FSEntryItem) {
        if entry.isDir {
            filterText = ""
            serverFilterQuery = ""
            Task { await loadDir(entry.path) }
        } else if entry.isImage {
            previewImagePath = entry.path
        } else if entry.isText || entry.isHtml {
            editingFile = entry
        } else {
            downloadAndShare(entry)
        }
    }

    private func openHTMLPreview(_ entry: FSEntryItem) {
        Task {
            do {
                let r = try await APIClient.shared.fsRead(path: entry.path)
                guard let text = r.content else {
                    state.showToast(r.error ?? "无法读取文件内容")
                    return
                }
                if entry.ext.lowercased() == "svg" {
                    webPreview = .svg(code: text, title: entry.name)
                } else {
                    webPreview = .html(code: text, title: entry.name)
                }
            } catch {
                state.showToast("读取失败：\(error.localizedDescription)")
            }
        }
    }

    private func downloadAndShare(_ entry: FSEntryItem) {
        guard !isDownloading else { return }
        isDownloading = true
        Task {
            defer { isDownloading = false }
            do {
                let localURL = try await APIClient.shared.downloadRemoteFile(path: entry.path)
                shareFileURL = localURL
            } catch {
                state.showToast("下载失败：\(error.localizedDescription)")
            }
        }
    }
}

/// 在线代码/文本查看与编辑器（>512KB / 只读目录支持流畅滚动与选区复制；编辑态带未保存修改防误关拦截）
private struct RemoteFileEditorSheet: View {
    @EnvironmentObject var state: AppState
    @Environment(\.dismiss) private var dismiss

    let entry: FSEntryItem
    var onMentionPath: ((String) -> Void)? = nil
    var onSaved: (() -> Void)? = nil

    @State private var content: String = ""
    @State private var original: String = ""
    @State private var isLoading = true
    @State private var isSaving = false
    @State private var truncated = false
    @State private var isWritable = true
    @State private var errorText: String? = nil
    @State private var webPreview: WebPreviewContent? = nil
    @State private var showDiscardAlert = false

    private var isReadOnly: Bool { truncated || !isWritable }
    private var isDirty: Bool { !isReadOnly && content != original }

    var body: some View {
        NavigationStack {
            Group {
                if isLoading {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text("正在读取 \(entry.name)…")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let err = errorText {
                    VStack(spacing: 10) {
                        Image(systemName: "doc.questionmark")
                            .font(.system(size: 30))
                            .foregroundStyle(.orange)
                        Text(err)
                            .font(.system(size: 13.5))
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .padding()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    VStack(spacing: 0) {
                        if truncated {
                            HStack(spacing: 6) {
                                Image(systemName: "info.circle.fill")
                                    .foregroundStyle(.orange)
                                Text("文件超过 512KB，仅展示前段内容（只读可滚动复制）")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                                Spacer()
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(Color.orange.opacity(0.09))
                        } else if !isWritable {
                            HStack(spacing: 6) {
                                Image(systemName: "lock.fill")
                                    .foregroundStyle(.orange)
                                Text("服务端核心目录受只读保护（支持自由滚动与复制）")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                                Spacer()
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(Color.orange.opacity(0.09))
                        }

                        if isReadOnly {
                            ScrollView {
                                Text(content)
                                    .font(.system(size: 13, design: .monospaced))
                                    .foregroundStyle(.primary)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 8)
                            }
                        } else {
                            TextEditor(text: $content)
                                .font(.system(size: 13, design: .monospaced))
                                .autocorrectionDisabled(true)
                                .textInputAutocapitalization(.never)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                        }
                    }
                }
            }
            .navigationTitle(isDirty ? "\(entry.name) •" : entry.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("关闭") {
                        if isDirty {
                            showDiscardAlert = true
                        } else {
                            dismiss()
                        }
                    }
                }
                ToolbarItemGroup(placement: .navigationBarTrailing) {
                    if entry.isHtml && !isLoading && errorText == nil {
                        Button {
                            if entry.ext.lowercased() == "svg" {
                                webPreview = .svg(code: content, title: entry.name)
                            } else {
                                webPreview = .html(code: content, title: entry.name)
                            }
                        } label: {
                            Image(systemName: "play.rectangle.fill")
                        }
                    }

                    if let onMentionPath {
                        Button {
                            onMentionPath(entry.path)
                        } label: {
                            Image(systemName: "at")
                        }
                    }

                    if !isReadOnly && !isLoading && errorText == nil {
                        Button {
                            Task { _ = await save() }
                        } label: {
                            if isSaving {
                                ProgressView().scaleEffect(0.75)
                            } else {
                                Text("保存")
                                    .fontWeight(.semibold)
                            }
                        }
                        .disabled(!isDirty || isSaving)
                    }
                }
            }
            .task {
                await load()
            }
            .sheet(item: $webPreview) { c in
                WebPreviewSheet(content: c)
            }
            .alert("放弃未保存的修改？", isPresented: $showDiscardAlert) {
                Button("继续编辑", role: .cancel) {}
                Button("保存并关闭") {
                    Task {
                        if await save() {
                            dismiss()
                        }
                    }
                }
                Button("放弃修改", role: .destructive) {
                    dismiss()
                }
            } message: {
                Text("「\(entry.name)」有尚未保存的更改。")
            }
        }
        .interactiveDismissDisabled(isDirty)
    }

    private func load() async {
        isLoading = true
        errorText = nil
        do {
            let r = try await APIClient.shared.fsRead(path: entry.path)
            if r.ok == true {
                content = r.content ?? ""
                original = content
                truncated = r.truncated ?? false
                isWritable = r.writable ?? !(entry.path == "/opt/agy-web" || entry.path.hasPrefix("/opt/agy-web/"))
            } else {
                errorText = r.error ?? "读取失败"
            }
        } catch {
            errorText = error.localizedDescription
        }
        isLoading = false
    }

    @discardableResult
    private func save() async -> Bool {
        isSaving = true
        defer { isSaving = false }
        do {
            let r = try await APIClient.shared.fsWrite(path: entry.path, content: content)
            if r.ok == true {
                original = content
                state.showToast("已保存 \(entry.name)")
                onSaved?()
                return true
            } else {
                state.showToast(r.error ?? "保存失败")
            }
        } catch {
            state.showToast("保存失败：\(error.localizedDescription)")
        }
        return false
    }
}
