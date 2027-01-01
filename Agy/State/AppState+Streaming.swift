import Foundation
import UIKit
import QuartzCore

/// 多任务 SSE 实时流、80ms 文本节流、断流自愈回放、工具事件处理与灵动岛同步
extension AppState {

    var isRunning: Bool { currentRunningTask != nil }
    var runningTaskId: String? { currentRunningTask?.taskId }

    var runningCount: Int {
        max(running.count, serverRunning.count)
    }

    var currentServerTask: ServerRunning? {
        let sid = activeSessionKey
        let cid = currentSession?.conversationId ?? conversationId
        return serverRunning[sid]
            ?? serverRunning.values.first(where: {
                (cid != nil && ($0.conversationId == cid || $0.sessionId == cid))
                || ($0.sessionId == sid || $0.conversationId == sid)
            })
            ?? (currentSession.flatMap { s in
                serverRunning.values.first(where: { $0.taskId == s.latestTaskId || $0.taskId == s.id })
            })
    }

    var isCurrentTaskRunning: Bool {
        currentRunningTask != nil || currentServerTask != nil
    }

    func isSessionRunning(_ s: Session) -> Bool {
        if !s.done { return true }
        if serverRunning[s.id] != nil { return true }
        if serverRunning.values.contains(where: {
            $0.sessionId == s.id
            || (s.conversationId != nil && ($0.conversationId == s.conversationId || $0.sessionId == s.conversationId))
            || $0.taskId == s.latestTaskId
        }) { return true }
        if running.values.contains(where: {
            $0.sessionId == s.id
            || (s.conversationId != nil && $0.conversationId == s.conversationId)
            || $0.taskId == s.latestTaskId
        }) { return true }
        return false
    }

    var mergedRunning: [RunningTask] {
        var out = Array(running.values)
        for (sid, sr) in serverRunning {
            if let idx = out.firstIndex(where: { $0.taskId == sr.taskId }) {
                if let tool = sr.latestToolName {
                    out[idx].latestTool = tool
                }
                if let sc = sr.subagentCount {
                    out[idx].subagentCount = max(out[idx].subagentCount, sc)
                }
                if let em = sr.accountEmail, !em.isEmpty {
                    out[idx].accountEmail = em
                }
            } else {
                let start = sr.started.map { Date(timeIntervalSince1970: $0) }
                    ?? Date().addingTimeInterval(-Double(sr.elapsed ?? 0))
                out.append(RunningTask(
                    taskId: sr.taskId,
                    sessionId: sid,
                    conversationId: sr.conversationId,
                    title: sr.title ?? "",
                    startedAt: start,
                    latestTool: sr.latestToolName,
                    subagentCount: sr.subagentCount ?? 0,
                    accountEmail: sr.accountEmail
                ))
            }
        }
        return out.sorted { $0.startedAt > $1.startedAt }
    }

    var currentRunningTask: RunningTask? {
        let sid = activeSessionKey
        if let local = running.values.first(where: { $0.sessionId == sid }) {
            return local
        }
        guard let sr = currentServerTask else { return nil }
        let start = sr.started.map { Date(timeIntervalSince1970: $0) }
            ?? Date().addingTimeInterval(-Double(sr.elapsed ?? 0))
        return RunningTask(
            taskId: sr.taskId,
            sessionId: sid,
            conversationId: sr.conversationId,
            title: sr.title ?? "",
            startedAt: start,
            latestTool: sr.latestToolName,
            subagentCount: sr.subagentCount ?? 0,
            accountEmail: sr.accountEmail
        )
    }

    // MARK: - 后台轮询与前后台恢复

    func startRunningPoller() {
        runningPoller?.cancel()
        runningPoller = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if self.isLoggedIn {
                    await self.syncRunning()
                }
                let ns: UInt64 = self.running.isEmpty && self.serverRunning.isEmpty
                    ? 8_000_000_000 : 2_000_000_000
                try? await Task.sleep(nanoseconds: ns)
            }
        }
    }

    func appBecameActive() async {
        endBackgroundGraceTask()
        guard isLoggedIn else { return }
        let epoch = instanceEpoch
        let synced = await syncRunningInternal(forceCurrentRecovery: true)
        guard epoch == instanceEpoch else { return }
        // 若当前会话任务已在后台完成（或首包 /api/running 因唤醒网络抖动暂时失败），无条件拉取权威回放并清理陈旧运行态
        if let target = replayTargetId(
            forSessionKey: activeSessionKey,
            taskId: lastActiveTaskId,
            conversationId: conversationId
        ) {
            if !synced {
                _ = await reconcile(sessionId: target, localKey: activeSessionKey)
            } else if currentServerTask == nil && currentRunningTask == nil {
                await reconcileWithRetry(targetId: target, localKey: activeSessionKey)
            }
        }
        guard epoch == instanceEpoch else { return }
        if !synced {
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard let self, self.instanceEpoch == epoch, self.isLoggedIn else { return }
                await self.syncRunning(forceCurrentRecovery: true)
            }
        }
        Task { await refreshSessions() }
        Task { await refreshAccounts(withQuota: false, force: false, forEpoch: epoch) }
        startRunningPoller()
    }

    func syncRunning(forceCurrentRecovery: Bool = false) async {
        _ = await syncRunningInternal(forceCurrentRecovery: forceCurrentRecovery)
    }

    @discardableResult
    private func syncRunningInternal(forceCurrentRecovery: Bool = false) async -> Bool {
        let epoch = instanceEpoch
        guard let snap = try? await api.runningTasks() else { return false }
        guard epoch == instanceEpoch else { return false }

        let prevServerTasks = Array(serverRunning.values)

        // 同一会话若存在旧遗留任务与最新任务，始终保留最新启动（started 最大）的那一条，避免被旧任务覆盖
        var map: [String: ServerRunning] = [:]
        for r in snap.running {
            let key = r.conversationId ?? r.sessionId ?? r.taskId
            if let existing = map[key] {
                if (r.started ?? 0) > (existing.started ?? 0) {
                    map[key] = r
                }
            } else {
                map[key] = r
            }
        }
        let changed = !sameRunningMap(serverRunning, map)
        if changed {
            serverRunning = map
            syncWidgetSnapshot()
        }

        // 同步灵动岛（优先选最新启动的运行任务）
        if let first = map.values.sorted(by: { ($0.started ?? 0) > ($1.started ?? 0) }).first {
            if liveActivityEnabled {
                let start = first.started.map { Date(timeIntervalSince1970: $0) }
                    ?? Date().addingTimeInterval(-Double(first.elapsed ?? 0))
                let step = first.latestToolName.map { ToolDescribe.title($0) } ?? "正在思考…"
                let extra = max(0, (first.subagentCount ?? 0) + max(0, map.count - 1))
                LiveActivityManager.shared.start(
                    title: (first.title?.isEmpty == false ? first.title! : "Antigravity"),
                    sessionKey: first.conversationId ?? first.sessionId ?? first.taskId,
                    step: step,
                    startedAt: start,
                    subagentCount: extra
                )
            }
        } else if running.isEmpty {
            LiveActivityManager.shared.end()
            endBackgroundGraceTask()
        }

        let serverTaskIds = Set(snap.running.map(\.taskId))
        let finishedLocalIds = Array(running.keys).filter { !serverTaskIds.contains($0) }
        for tid in finishedLocalIds {
            finish(taskId: tid, needsImmediateReconcile: true)
        }

        // 关键兜底：若上一轮在 serverRunning 里的任务本轮消失（运行中 → 已完成），即使本地未挂 SSE 也要立即回放或失效旧缓存
        let finishedLocalSet = Set(finishedLocalIds)
        let vanishedServer = prevServerTasks.filter {
            !serverTaskIds.contains($0.taskId) && !finishedLocalSet.contains($0.taskId)
        }
        for v in vanishedServer {
            let target = v.conversationId ?? v.sessionId ?? v.taskId
            if matchesActiveSession(target) {
                await reconcileWithRetry(
                    targetId: target,
                    localKey: activeSessionKey,
                    expectedFinishedTaskId: v.taskId
                )
            } else {
                sessionItems.removeValue(forKey: target)
                if let sid = v.sessionId { sessionItems.removeValue(forKey: sid) }
                reconciledTaskIds.insert(v.taskId)
            }
        }
        if !vanishedServer.isEmpty {
            Task { await refreshSessions() }
        }

        // 当前正在查看的会话（包含新建 draft 会话）有远端运行中任务时，断流/陈旧即回放自愈并重接 SSE
        if let remote = currentServerTask {
            let target = currentSession?.id ?? remote.conversationId ?? remote.sessionId ?? remote.taskId
            let local = running[remote.taskId]
            let last = lastStreamActivity[remote.taskId] ?? .distantPast
            let stale = Date().timeIntervalSince(last) > 15
            if forceCurrentRecovery || local == nil || stale {
                await reconcileRemote(targetId: target, localKey: activeSessionKey, force: forceCurrentRecovery)
            }
        }

        // 后台运行中的本地 SSE 同样巡检静默断流（超过 18s 无任何字节且服务端仍在跑 → 主动回放并重连）
        let now = Date()
        for (tid, rt) in running where serverTaskIds.contains(tid) && tid != currentServerTask?.taskId {
            let last = lastStreamActivity[tid] ?? .distantPast
            if now.timeIntervalSince(last) > 18 {
                if let target = replayTargetId(forSessionKey: rt.sessionId, taskId: tid, conversationId: rt.conversationId),
                   let events = await reconcile(sessionId: target, localKey: rt.sessionId) {
                    if hasTaskEnded(events, taskId: tid) {
                        finish(taskId: tid, needsImmediateReconcile: false)
                        continue
                    }
                    received[tid] = replayedEventCount(events, taskId: tid)
                }
                if running[tid] != nil {
                    listen(taskId: tid)
                }
            }
        }

        // 按 taskId 去重处理服务端近期完成列表（修复旧版按 sessionId 永久锁死导致第 2 轮起失效的 Bug）
        for r in snap.recent {
            guard running[r.taskId] == nil else { continue }
            guard !reconciledTaskIds.contains(r.taskId) else { continue }
            let target = r.conversationId ?? r.sessionId ?? r.taskId
            if matchesActiveSession(target) {
                await reconcileWithRetry(
                    targetId: target,
                    localKey: activeSessionKey,
                    expectedFinishedTaskId: r.taskId
                )
            } else {
                sessionItems.removeValue(forKey: target)
                if let sid = r.sessionId { sessionItems.removeValue(forKey: sid) }
                reconciledTaskIds.insert(r.taskId)
            }
        }
        return true
    }

    private func sameRunningMap(_ a: [String: ServerRunning], _ b: [String: ServerRunning]) -> Bool {
        guard a.count == b.count else { return false }
        for (key, x) in a {
            guard let y = b[key],
                  x.taskId == y.taskId,
                  x.sessionId == y.sessionId,
                  x.conversationId == y.conversationId,
                  x.title == y.title,
                  x.latestToolName == y.latestToolName,
                  x.subagentCount == y.subagentCount else { return false }
        }
        return true
    }

    // MARK: - 发送 / 编辑 / 重试 / 删除 / 停止

    static func splitPromptAttachments(_ raw: String) -> (body: String, paths: [String]) {
        var bodyLines: [String] = []
        var paths: [String] = []
        for line in raw.components(separatedBy: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("[附件]") {
                let p = t.replacingOccurrences(of: "[附件]", with: "")
                    .trimmingCharacters(in: .whitespaces)
                if !p.isEmpty { paths.append(p) }
            } else if !t.isEmpty {
                bodyLines.append(line)
            }
        }
        return (bodyLines.joined(separator: "\n"), paths)
    }

    @discardableResult
    func send(resume: Bool = false, steer: Bool = false, steerSource: String = "ios_voice") async -> Bool {
        if isUploadingAttachments { return false }
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty && attachments.isEmpty { return false }

        let pendingAttachments = attachments
        var uploadedPaths: [String] = []
        if !pendingAttachments.isEmpty {
            isUploadingAttachments = true
            uploadingProgress = 0
            uploadingDetailText = nil

            if uploadBgTaskId != .invalid {
                UIApplication.shared.endBackgroundTask(uploadBgTaskId)
                uploadBgTaskId = .invalid
            }
            uploadBgTaskId = UIApplication.shared.beginBackgroundTask(withName: "AgyAttachmentUpload") { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.activeUploadTask?.cancel()
                    if self.uploadBgTaskId != .invalid {
                        UIApplication.shared.endBackgroundTask(self.uploadBgTaskId)
                        self.uploadBgTaskId = .invalid
                    }
                }
            }
            defer {
                activeUploadTask = nil
                isUploadingAttachments = false
                uploadingStatusText = nil
                uploadingProgress = 0
                uploadingDetailText = nil
                if uploadBgTaskId != .invalid {
                    UIApplication.shared.endBackgroundTask(uploadBgTaskId)
                    uploadBgTaskId = .invalid
                }
            }

            let totalCount = pendingAttachments.count
            let totalBytesAll: Int64 = max(1, pendingAttachments.reduce(Int64(0)) { $0 + Int64(max(1, $1.fileSize)) })
            let uploadStartedAt = CACurrentMediaTime()

            let uploadJob = Task<[String]?, Never> { [weak self] in
                guard let self else { return nil }
                var paths: [String] = []
                var completedBytes: Int64 = 0

                for (idx, att) in pendingAttachments.enumerated() {
                    if Task.isCancelled { return nil }
                    let attBytes = Int64(max(1, att.fileSize))

                    if let cachedPath = att.uploadedServerPath, !cachedPath.isEmpty {
                        paths.append(cachedPath)
                        completedBytes += attBytes
                        self.uploadingProgress = min(1.0, Double(completedBytes) / Double(totalBytesAll))
                        continue
                    }

                    self.uploadingStatusText = totalCount > 1
                        ? "正在上传 \(att.name)（\(idx + 1)/\(totalCount)）"
                        : "正在上传 \(att.name)"
                    self.uploadingDetailText = "\(ByteCountFormatter.string(fromByteCount: completedBytes, countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: totalBytesAll, countStyle: .file))"

                    let baseDone = completedBytes
                    let fileStart = CACurrentMediaTime()
                    do {
                        let p = try await self.api.uploadWithProgress(
                            name: att.name,
                            data: att.data,
                            fileURL: att.fileURL,
                            onProgress: { [weak self] sent, expected in
                                let fileBytes = min(attBytes, max(0, expected > 0 ? Int64(Double(sent) / Double(expected) * Double(attBytes)) : sent))
                                let overallSent = min(totalBytesAll, baseDone + fileBytes)
                                let fraction = min(0.99, max(0.0, Double(overallSent) / Double(totalBytesAll)))
                                let elapsed = max(0.25, CACurrentMediaTime() - uploadStartedAt)
                                let fileElapsed = max(0.25, CACurrentMediaTime() - fileStart)
                                let speedBps = Double(max(fileBytes, overallSent)) / (overallSent == fileBytes ? fileElapsed : elapsed)
                                let sentStr = ByteCountFormatter.string(fromByteCount: max(0, overallSent), countStyle: .file)
                                let totalStr = ByteCountFormatter.string(fromByteCount: max(0, totalBytesAll), countStyle: .file)
                                let speedStr = ByteCountFormatter.string(fromByteCount: Int64(max(0, speedBps)), countStyle: .file) + "/s"
                                let detail = "\(sentStr) / \(totalStr) · \(speedStr)"
                                Task { @MainActor [weak self] in
                                    guard let self, self.isUploadingAttachments else { return }
                                    self.uploadingProgress = fraction
                                    self.uploadingDetailText = detail
                                }
                            },
                            onRetryHint: { [weak self] hint in
                                Task { @MainActor [weak self] in
                                    guard let self, self.isUploadingAttachments else { return }
                                    if let hint, !hint.isEmpty {
                                        self.uploadingDetailText = hint
                                    }
                                }
                            }
                        )
                        if Task.isCancelled { return nil }
                        paths.append(p)
                        if let mIdx = self.attachments.firstIndex(where: { $0.id == att.id }) {
                            self.attachments[mIdx].uploadedServerPath = p
                        }
                        completedBytes += attBytes
                        self.uploadingProgress = min(1.0, Double(completedBytes) / Double(totalBytesAll))
                        self.uploadingDetailText = "\(ByteCountFormatter.string(fromByteCount: completedBytes, countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: totalBytesAll, countStyle: .file))"
                    } catch is CancellationError {
                        self.showToast("已取消上传")
                        return nil
                    } catch let urlErr as URLError where urlErr.code == .cancelled {
                        self.showToast("已取消上传")
                        return nil
                    } catch let apiErr as APIError {
                        if case .unauthorized = apiErr {
                            self.api.setToken(nil)
                            self.isLoggedIn = false
                            self.showToast("登录已过期，请重新登录")
                        } else {
                            self.showToast("上传「\(att.name)」失败：\(apiErr.localizedDescription)")
                        }
                        return nil
                    } catch {
                        self.showToast("上传「\(att.name)」失败：\(error.localizedDescription)")
                        return nil
                    }
                }
                return paths
            }

            activeUploadTask = uploadJob
            guard let resolvedPaths = await uploadJob.value else {
                return false
            }
            uploadedPaths = resolvedPaths
        }

        var prompt = text
        if !uploadedPaths.isEmpty {
            let attachText = uploadedPaths.map { "[附件] \($0)" }.joined(separator: "\n")
            prompt = prompt.isEmpty ? attachText : prompt + "\n\n" + attachText
        }

        var steerTargetTaskId: String? = nil
        var steerTargetConvId: String? = nil
        var steerTargetSessionId: String? = nil
        if let cur = currentRunningTask {
            if !steer {
                let sid = cur.sessionId
                let existing = pendingPrompts[sid] ?? ""
                let merged = existing.isEmpty ? prompt : existing + "\n" + prompt
                pendingPrompts[sid] = merged
                draft = ""
                saveDraft("", for: currentSession?.id)
                clearAttachments()
                showToast(uploadedPaths.isEmpty ? "已排队，当前任务结束后自动发送" : "附件已上传并排队，当前任务结束后自动发送")
                return true
            }
            steerTargetTaskId = cur.taskId
            steerTargetConvId = cur.conversationId
            steerTargetSessionId = cur.sessionId
            detachRunningTaskForSteer(
                taskId: cur.taskId,
                notice: "已响应中途插话，安全中止本轮并切入新指令"
            )
        } else if steer, let sr = serverRunning[activeSessionKey] {
            steerTargetTaskId = sr.taskId
            steerTargetConvId = sr.conversationId
            steerTargetSessionId = sr.sessionId
            serverRunning = serverRunning.filter { $0.value.taskId != sr.taskId }
        }

        let localAttachments: [Data] = pendingAttachments
            .filter { $0.isImage && !$0.data.isEmpty }
            .map { $0.data }
        let parsed = Self.splitPromptAttachments(prompt)
        let fallbackTitle = parsed.body.isEmpty
            ? (pendingAttachments.first?.name ?? "附件")
            : parsed.body

        draft = ""
        saveDraft("", for: currentSession?.id)
        clearAttachments()

        let bubbleId = UUID()
        items.append(ChatItem(id: bubbleId,
                              kind: .user(text: parsed.body, attachments: localAttachments, remotePaths: parsed.paths),
                              rawText: parsed.body))
        assistantIndex = nil

        do {
            let newTaskId: String
            let returnedConvId: String?
            var didSteer = false
            if steer {
                let sr = try await api.steer(
                    prompt: prompt,
                    taskId: steerTargetTaskId,
                    model: model,
                    conversationId: conversationId ?? steerTargetConvId,
                    sessionId: currentSession?.id ?? steerTargetSessionId,
                    effort: reasoningEffort.isEmpty ? nil : reasoningEffort,
                    mode: agentMode == "auto" ? nil : agentMode,
                    source: steerSource
                )
                guard let id = sr.id else { throw APIError.server(sr.error ?? "中途插话失败") }
                newTaskId = id
                returnedConvId = sr.conversationId
                didSteer = sr.steered == true
            } else {
                let r = try await api.run(
                    prompt: prompt,
                    model: model,
                    conversationId: conversationId,
                    sessionId: currentSession?.id,
                    effort: reasoningEffort.isEmpty ? nil : reasoningEffort,
                    mode: agentMode == "auto" ? nil : agentMode,
                    resume: resume
                )
                newTaskId = r.id
                returnedConvId = r.conversationId
            }
            if let c = returnedConvId, !c.isEmpty { conversationId = c }
            rememberModel(model, forSessionId: currentSession?.id ?? returnedConvId ?? newTaskId, conversationId: returnedConvId ?? conversationId)
            lastActiveTaskId = newTaskId
            if let idx = items.firstIndex(where: { $0.id == bubbleId }) {
                items[idx].taskId = newTaskId
            }
            let sid = activeSessionKey
            let now = Date()
            if liveActivityEnabled {
                LiveActivityManager.shared.start(
                    title: displayTitleForCurrent(fallback: fallbackTitle),
                    sessionKey: (returnedConvId?.isEmpty == false ? returnedConvId! : sid),
                    step: didSteer ? "中途插话执行中…" : "正在思考…",
                    startedAt: now,
                    subagentCount: max(0, running.count)
                )
            }
            running[newTaskId] = RunningTask(
                taskId: newTaskId,
                sessionId: sid,
                conversationId: conversationId,
                title: fallbackTitle.isEmpty ? "新任务" : String(fallbackTitle.prefix(18)),
                startedAt: now,
                accountEmail: activeAccount?.email
            )
            taskBuffers[newTaskId] = items
            listen(taskId: newTaskId)
            syncWidgetSnapshot()
            if didSteer {
                showToast("已安全中止上一轮并插话继续")
            }
        } catch let apiErr as APIError {
            if case .unauthorized = apiErr {
                api.setToken(nil)
                isLoggedIn = false
                showToast("登录已过期，请重新登录")
                return true
            }
            items.append(ChatItem(kind: .error(text: apiErr.localizedDescription)))
        } catch {
            items.append(ChatItem(kind: .error(text: error.localizedDescription)))
        }
        return true
    }

    // MARK: - 中途插话辅助（定位目标会话运行任务 & 平滑脱离旧 SSE 流）

    func activeRunningTaskForBoundSession(
        expectedSessionId: String? = nil,
        expectedConversationId: String? = nil
    ) -> (taskId: String, sessionKey: String, conversationId: String?)? {
        let boundTargetSid: String? = (expectedSessionId?.isEmpty == false) ? expectedSessionId : nil
        let boundTargetCid: String? = (expectedConversationId?.isEmpty == false) ? expectedConversationId : nil
        let isViewingBoundSession = (boundTargetSid == nil) || (boundTargetSid == currentSession?.id)

        if isViewingBoundSession {
            if let cur = currentRunningTask {
                return (cur.taskId, cur.sessionId, cur.conversationId)
            }
            if let sr = serverRunning[activeSessionKey] {
                return (sr.taskId, activeSessionKey, sr.conversationId)
            }
        }
        if let sid = boundTargetSid {
            if let rt = running.values.first(where: { $0.sessionId == sid || $0.taskId == sid || (boundTargetCid != nil && $0.conversationId == boundTargetCid) }) {
                return (rt.taskId, rt.sessionId, rt.conversationId)
            }
            if let sr = serverRunning[sid] {
                return (sr.taskId, sid, sr.conversationId)
            }
        }
        if let cid = boundTargetCid {
            if let rt = running.values.first(where: { $0.conversationId == cid }) {
                return (rt.taskId, rt.sessionId, rt.conversationId)
            }
            if let sr = serverRunning.values.first(where: { $0.conversationId == cid }) {
                return (sr.taskId, sr.sessionId ?? cid, sr.conversationId)
            }
        }
        return nil
    }

    func isBoundSessionRunning(
        expectedSessionId: String? = nil,
        expectedConversationId: String? = nil
    ) -> Bool {
        activeRunningTaskForBoundSession(
            expectedSessionId: expectedSessionId,
            expectedConversationId: expectedConversationId
        ) != nil
    }

    func stopBoundSessionTask(
        expectedSessionId: String? = nil,
        expectedConversationId: String? = nil
    ) async -> Bool {
        guard let target = activeRunningTaskForBoundSession(
            expectedSessionId: expectedSessionId,
            expectedConversationId: expectedConversationId
        ) else {
            return false
        }
        detachRunningTaskForSteer(
            taskId: target.taskId,
            notice: "已根据语音指令安全停止本轮任务"
        )
        await api.stop(target.taskId)
        return true
    }

    /// 中途插话前平滑脱离旧任务流：保留已完成文本与工具记录，写入非报错提示并清理旧 Hook 避免重复播报
    func detachRunningTaskForSteer(taskId: String, notice: String) {
        commitLiveStreamIfNeeded(taskId: taskId)
        if let rt = running[taskId] {
            let sid = rt.sessionId
            let convId = rt.conversationId
            rt.stream?.cancel()

            if !(pendingText[taskId] ?? "").isEmpty {
                let chunk = pendingText[taskId] ?? ""
                pendingText[taskId] = ""
                var b = taskBuffers[taskId] ?? (activeSessionKey == sid ? items : (sessionItems[sid] ?? []))
                if let last = b.indices.last, case .assistant(let old) = b[last].kind {
                    b[last].kind = .assistant(text: old + chunk)
                } else {
                    b.append(ChatItem(kind: .assistant(text: chunk)))
                }
                taskBuffers[taskId] = b
            }

            var buf = taskBuffers[taskId] ?? (activeSessionKey == sid ? items : (sessionItems[sid] ?? []))
            finalizeRunningTools(in: &buf)
            let alreadyHasNotice: Bool = {
                if let last = buf.last, case .note(let t) = last.kind, t.contains("中途插话") || t.contains("安全停止") {
                    return true
                }
                return false
            }()
            if !alreadyHasNotice && !notice.isEmpty {
                buf.append(ChatItem(kind: .note(text: notice)))
            }

            sessionItems[sid] = buf
            if let convId, !convId.isEmpty { sessionItems[convId] = buf }
            if activeSessionKey == sid {
                items = buf
                assistantIndex = nil
                streamTick &+= 1
            }

            cancelLiveVoiceHook(taskId: taskId)
            taskBuffers.removeValue(forKey: taskId)
            pendingText.removeValue(forKey: taskId)
            flushScheduled.remove(taskId)
            reconnects.removeValue(forKey: taskId)
            received.removeValue(forKey: taskId)
            lastStreamActivity.removeValue(forKey: taskId)
            streamEpoch.removeValue(forKey: taskId)
            running.removeValue(forKey: taskId)
            pendingPrompts.removeValue(forKey: sid)
            lastRemoteReconcile.removeValue(forKey: sid)
            if let convId, !convId.isEmpty { lastRemoteReconcile.removeValue(forKey: convId) }
        } else {
            cancelLiveVoiceHook(taskId: taskId)
        }
        serverRunning = serverRunning.filter { $0.value.taskId != taskId }
        syncWidgetSnapshot()
    }

    // MARK: - 实时语音 Live 桥接执行（同步写入当前会话并支持中途插话安全中止续接）

    func executeLiveVoiceTask(
        prompt rawPrompt: String,
        expectedSessionId: String? = nil,
        expectedConversationId: String? = nil,
        forceSteer: Bool = false,
        onStep: @escaping (String) -> Void
    ) async -> String {
        let prompt = rawPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return "指令为空，未执行任何操作。" }
        // 支持用户最小化语音通话后自由浏览其他历史会话：
        // 若语音绑定的目标会话与当前屏幕正在查看的会话不同，则严格在目标会话缓冲内执行，不污染当前正在浏览的会话
        let boundTargetSid: String? = (expectedSessionId?.isEmpty == false) ? expectedSessionId : nil
        let isViewingBoundSession = (boundTargetSid == nil) || (boundTargetSid == currentSession?.id)

        if isViewingBoundSession && loadingSession != nil {
            await ensureCurrentSessionLoaded(timeoutSeconds: 3.0)
        }

        let targetSessionKey: String
        let effectiveSessionId: String?
        let effectiveConversationId: String?

        let activeTarget = activeRunningTaskForBoundSession(
            expectedSessionId: expectedSessionId,
            expectedConversationId: expectedConversationId
        )
        let shouldSteer = forceSteer || (activeTarget != nil)

        if isViewingBoundSession {
            if currentSession == nil, let expectedSid = boundTargetSid,
               let matched = sessions.first(where: { $0.id == expectedSid || $0.conversationId == expectedSid }) {
                currentSession = matched
                if conversationId == nil || conversationId?.isEmpty == true {
                    conversationId = matched.conversationId
                }
            }
            effectiveSessionId = currentSession?.id ?? boundTargetSid
            effectiveConversationId = {
                if let c = activeTarget?.conversationId, !c.isEmpty { return c }
                if let c = conversationId, !c.isEmpty { return c }
                if let c = currentSession?.conversationId, !c.isEmpty { return c }
                if let c = expectedConversationId, !c.isEmpty { return c }
                return nil
            }()
            if (conversationId == nil || conversationId?.isEmpty == true), let c = effectiveConversationId {
                conversationId = c
            }
            targetSessionKey = activeSessionKey
        } else {
            let sid = boundTargetSid!
            effectiveSessionId = sid
            let matchedSession = sessions.first(where: { $0.id == sid || $0.conversationId == sid })
            effectiveConversationId = {
                if let c = activeTarget?.conversationId, !c.isEmpty { return c }
                if let c = expectedConversationId, !c.isEmpty { return c }
                if let c = matchedSession?.conversationId, !c.isEmpty { return c }
                return nil
            }()
            targetSessionKey = sid
        }

        // 若目标会话正在执行任务，不再拒接，而是自动脱离旧流并调用 /api/steer 安全中止当前步骤并无缝继续
        if let activeTarget {
            onStep("正在安全中止上一轮并切入插话…")
            detachRunningTaskForSteer(
                taskId: activeTarget.taskId,
                notice: "已响应实时语音中途插话，安全中止本轮并切入新指令"
            )
        }

        let bubbleId = UUID()
        let userItem = ChatItem(id: bubbleId,
                                kind: .user(text: prompt, attachments: [], remotePaths: []),
                                rawText: prompt)
        if isViewingBoundSession {
            items.append(userItem)
            assistantIndex = nil
        } else {
            var targetBuf = sessionItems[targetSessionKey] ?? []
            targetBuf.append(userItem)
            sessionItems[targetSessionKey] = targetBuf
        }

        do {
            let newTaskId: String
            let returnedConvId: String?
            if shouldSteer {
                let sr = try await api.steer(
                    prompt: prompt,
                    taskId: activeTarget?.taskId,
                    model: model,
                    conversationId: effectiveConversationId,
                    sessionId: effectiveSessionId,
                    effort: reasoningEffort.isEmpty ? nil : reasoningEffort,
                    mode: agentMode == "auto" ? nil : agentMode,
                    source: "live_voice"
                )
                guard let id = sr.id else { throw APIError.server(sr.error ?? "中途插话失败") }
                newTaskId = id
                returnedConvId = sr.conversationId
            } else {
                let r = try await api.run(
                    prompt: prompt,
                    model: model,
                    conversationId: effectiveConversationId,
                    sessionId: effectiveSessionId,
                    effort: reasoningEffort.isEmpty ? nil : reasoningEffort,
                    mode: agentMode == "auto" ? nil : agentMode,
                    resume: false
                )
                newTaskId = r.id
                returnedConvId = r.conversationId
            }
            let resolvedConvId = returnedConvId ?? effectiveConversationId
            if isViewingBoundSession, let c = returnedConvId, !c.isEmpty { conversationId = c }
            rememberModel(model, forSessionId: effectiveSessionId ?? returnedConvId ?? newTaskId, conversationId: resolvedConvId)
            if isViewingBoundSession {
                lastActiveTaskId = newTaskId
                if let idx = items.firstIndex(where: { $0.id == bubbleId }) {
                    items[idx].taskId = newTaskId
                }
            } else if var targetBuf = sessionItems[targetSessionKey],
                      let idx = targetBuf.firstIndex(where: { $0.id == bubbleId }) {
                targetBuf[idx].taskId = newTaskId
                sessionItems[targetSessionKey] = targetBuf
            }
            let now = Date()
            if liveActivityEnabled {
                let activityTitle: String = {
                    if isViewingBoundSession { return displayTitleForCurrent(fallback: prompt) }
                    if let s = sessions.first(where: { $0.id == targetSessionKey }) { return title(of: s) }
                    return String(prompt.prefix(24))
                }()
                LiveActivityManager.shared.start(
                    title: activityTitle,
                    sessionKey: (resolvedConvId?.isEmpty == false ? resolvedConvId! : targetSessionKey),
                    step: shouldSteer ? "语音中途插话执行中…" : "语音任务执行中…",
                    startedAt: now,
                    subagentCount: max(0, running.count)
                )
            }
            running[newTaskId] = RunningTask(
                taskId: newTaskId,
                sessionId: targetSessionKey,
                conversationId: resolvedConvId,
                title: String(prompt.prefix(18)),
                startedAt: now,
                accountEmail: activeAccount?.email
            )
            taskBuffers[newTaskId] = isViewingBoundSession ? items : (sessionItems[targetSessionKey] ?? [userItem])
            listen(taskId: newTaskId)
            syncWidgetSnapshot()

            let taskId = newTaskId
            return await withTaskCancellationHandler {
                await withCheckedContinuation { (cont: CheckedContinuation<String, Never>) in
                    if Task.isCancelled {
                        cont.resume(returning: "")
                        return
                    }
                    liveVoiceHooks[taskId] = LiveVoiceTaskHook(
                        userBubbleId: bubbleId,
                        onStep: onStep,
                        continuation: cont
                    )
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    self?.cancelLiveVoiceHook(taskId: taskId)
                }
            }
        } catch is CancellationError {
            if isViewingBoundSession {
                items.removeAll { $0.id == bubbleId }
            } else {
                sessionItems[targetSessionKey]?.removeAll { $0.id == bubbleId }
            }
            return ""
        } catch let apiErr as APIError {
            if case .unauthorized = apiErr {
                api.setToken(nil)
                isLoggedIn = false
                return "Antigravity 登录已过期，请让用户重新登录后再试。"
            }
            if Task.isCancelled {
                if isViewingBoundSession {
                    items.removeAll { $0.id == bubbleId }
                } else {
                    sessionItems[targetSessionKey]?.removeAll { $0.id == bubbleId }
                }
                return ""
            }
            if isViewingBoundSession {
                items.append(ChatItem(kind: .error(text: apiErr.localizedDescription)))
            } else {
                sessionItems[targetSessionKey, default: []].append(ChatItem(kind: .error(text: apiErr.localizedDescription)))
            }
            return "执行失败：\(apiErr.localizedDescription)"
        } catch {
            if Task.isCancelled || (error as NSError).code == NSURLErrorCancelled {
                if isViewingBoundSession {
                    items.removeAll { $0.id == bubbleId }
                } else {
                    sessionItems[targetSessionKey]?.removeAll { $0.id == bubbleId }
                }
                return ""
            }
            if isViewingBoundSession {
                items.append(ChatItem(kind: .error(text: error.localizedDescription)))
            } else {
                sessionItems[targetSessionKey, default: []].append(ChatItem(kind: .error(text: error.localizedDescription)))
            }
            return "执行失败：\(error.localizedDescription)"
        }
    }

    func cancelLiveVoiceHook(taskId: String) {
        guard let hook = liveVoiceHooks.removeValue(forKey: taskId) else { return }
        hook.continuation.resume(returning: "")
    }

    private func hasAssistantOutputForLiveHook(taskId: String, items buf: [ChatItem]) -> Bool {
        guard let hook = liveVoiceHooks[taskId] else { return false }
        let isUserItem: (ChatItem) -> Bool = { item in
            if case .user = item.kind { return true }
            return false
        }
        let startIdx: Int?
        if let idx = buf.lastIndex(where: { $0.taskId == taskId && isUserItem($0) }) {
            startIdx = buf.index(after: idx)
        } else if let idx = buf.firstIndex(where: { $0.id == hook.userBubbleId }) {
            startIdx = buf.index(after: idx)
        } else {
            startIdx = nil
        }
        guard let s = startIdx, s < buf.endIndex else { return false }
        for item in buf[s...] {
            if case .assistant(let t) = item.kind, !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return true
            }
        }
        return false
    }

    func resolveLiveVoiceHook(taskId: String, items buf: [ChatItem]) {
        guard let hook = liveVoiceHooks.removeValue(forKey: taskId) else { return }
        // P0-8: 优先通过 taskId 定位本轮用户消息，其次查 userBubbleId，最后严格截断在最后一个 .user 之后，绝不误读上一轮历史回复
        let isUserItem: (ChatItem) -> Bool = { item in
            if case .user = item.kind { return true }
            return false
        }
        let slice: ArraySlice<ChatItem>
        if let idx = buf.lastIndex(where: { $0.taskId == taskId && isUserItem($0) }) {
            let next = buf.index(after: idx)
            slice = next < buf.endIndex ? buf[next...] : []
        } else if let idx = buf.firstIndex(where: { $0.id == hook.userBubbleId }) {
            let next = buf.index(after: idx)
            slice = next < buf.endIndex ? buf[next...] : []
        } else if let lastUser = buf.lastIndex(where: isUserItem) {
            let next = buf.index(after: lastUser)
            slice = next < buf.endIndex ? buf[next...] : []
        } else {
            slice = []
        }

        var assistantParts: [String] = []
        var noteParts: [String] = []
        var errorParts: [String] = []
        var imageCount = 0
        for item in slice {
            switch item.kind {
            case .assistant(let t):
                let clean = t.trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty { assistantParts.append(clean) }
            case .note(let t):
                let clean = t.trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty { noteParts.append(clean) }
            case .error(let t):
                let clean = t.trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty { errorParts.append(clean) }
            case .images(let arr):
                imageCount += arr.count
            default:
                break
            }
        }

        var summary = assistantParts.joined(separator: "\n\n")
        if summary.isEmpty && !noteParts.isEmpty {
            summary = noteParts.joined(separator: "\n")
        }
        if !errorParts.isEmpty {
            let errText = "执行中出现提示或错误：" + errorParts.joined(separator: "；")
            summary = summary.isEmpty ? errText : summary + "\n" + errText
        }
        if imageCount > 0 {
            let imgHint = "已生成 \(imageCount) 张图片并展示在聊天记录中。"
            summary = summary.isEmpty ? imgHint : summary + "\n" + imgHint
        }
        if summary.isEmpty {
            summary = "Antigravity 已执行完毕，详细记录已同步到当前文字会话。"
        }
        hook.continuation.resume(returning: summary)
    }

    /// 在原会话上下文中无缝续接执行（支持切换到其他有额度的模型接管）
    func resumeInterruptedSession(switchingToModel newModelId: String? = nil) async {
        guard !isCurrentTaskRunning else {
            showToast("当前会话已在执行中")
            return
        }
        var label = "继续执行未完成的任务"
        if let newModelId, !newModelId.isEmpty {
            let changed = (newModelId != model)
            setModel(newModelId)
            if changed {
                label = "已切换为 \(currentModelName)，请无缝续接继续执行未完成的任务"
            }
        }
        draft = label
        await send(resume: true)
    }

    private func turnIndex(for idx: Int) -> Int? {
        guard idx >= 0, idx < items.count else { return nil }
        var i = idx
        while i >= 0 {
            if case .user = items[i].kind { return i }
            i -= 1
        }
        return nil
    }

    func editAndResend(itemId: UUID, newText: String, keepPaths: [String] = []) async {
        guard currentRunningTask == nil else { showToast("当前会话有任务在跑，先等它结束"); return }
        guard let idx = items.firstIndex(where: { $0.id == itemId }) else { return }
        let trimmed = newText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !keepPaths.isEmpty else { return }

        let turn = turnIndex(for: idx) ?? idx
        await truncateServer(from: turn)
        items.removeSubrange(turn..<items.count)
        assistantIndex = nil

        if keepPaths.isEmpty {
            draft = trimmed
        } else {
            let attach = keepPaths.map { "[附件] \($0)" }.joined(separator: "\n")
            draft = trimmed.isEmpty ? attach : trimmed + "\n\n" + attach
        }
        await send()
    }

    func retry(itemId: UUID) async {
        guard currentRunningTask == nil else { showToast("当前会话有任务在跑，先等它结束"); return }
        guard let idx = items.firstIndex(where: { $0.id == itemId }) else { return }
        guard let turn = turnIndex(for: idx) else { return }
        guard case .user(let text, _, let paths) = items[turn].kind else { return }

        let base = items[turn].rawText ?? text
        await truncateServer(from: turn)
        items.removeSubrange(turn..<items.count)
        assistantIndex = nil
        if paths.isEmpty {
            draft = base
        } else {
            let attach = paths.map { "[附件] \($0)" }.joined(separator: "\n")
            draft = base.isEmpty ? attach : base + "\n\n" + attach
        }
        await send()
    }

    func deleteFrom(itemId: UUID) async {
        guard currentRunningTask == nil else { showToast("当前会话有任务在跑，先等它结束"); return }
        guard let idx = items.firstIndex(where: { $0.id == itemId }) else { return }
        let turn = turnIndex(for: idx) ?? idx
        await truncateServer(from: turn)
        items.removeSubrange(turn..<items.count)
        assistantIndex = nil
        showToast("已删除")
    }

    private func truncateServer(from turn: Int) async {
        guard turn >= 0, turn < items.count else { return }
        guard let tid = items[turn].taskId else { return }
        let dropped = await api.truncateFrom(tid)
        if dropped {
            conversationId = nil
            currentSession = nil
        }
    }

    func stop() async {
        guard let rt = currentRunningTask else { return }
        await stop(taskId: rt.taskId)
    }

    func stop(taskId: String) async {
        await api.stop(taskId)
        showToast("已停止")
    }

    // MARK: - SSE 监听与重连

    func listen(taskId: String) {
        // 先显式取消旧 SSE 连接，杜绝重连时泄漏旧 HTTP/2 流
        running[taskId]?.stream?.cancel()
        let from = received[taskId] ?? 0
        let epoch = (streamEpoch[taskId] ?? 0) + 1
        let instEpoch = instanceEpoch
        streamEpoch[taskId] = epoch
        lastStreamActivity[taskId] = Date()
        let task = api.stream(taskId: taskId, from: from, onActivity: { [weak self] in
            guard self?.instanceEpoch == instEpoch, self?.streamEpoch[taskId] == epoch else { return }
            self?.lastStreamActivity[taskId] = Date()
        }, onDataLine: { [weak self] in
            guard self?.instanceEpoch == instEpoch, self?.streamEpoch[taskId] == epoch else { return }
            self?.received[taskId, default: 0] += 1
        }, onEvent: { [weak self] ev in
            guard self?.instanceEpoch == instEpoch, self?.streamEpoch[taskId] == epoch else { return }
            self?.handle(ev, taskId: taskId)
        }, onClose: { [weak self] in
            guard let self, self.instanceEpoch == instEpoch, self.streamEpoch[taskId] == epoch else { return }
            await self.streamClosed(taskId: taskId)
        })
        running[taskId]?.stream = task
    }

    private func streamClosed(taskId: String) async {
        let instEpoch = instanceEpoch
        guard running[taskId] != nil else { return }
        let synced = await syncRunningInternal()
        guard instEpoch == instanceEpoch, running[taskId] != nil else { return }

        let still = !synced || serverRunning.values.contains { $0.taskId == taskId }
        if still {
            let n = (reconnects[taskId] ?? 0) + 1
            reconnects[taskId] = n
            let delay = UInt64(min(1 << min(n - 1, 3), 8)) * 1_000_000_000
            try? await Task.sleep(nanoseconds: delay)
            guard instEpoch == instanceEpoch, let rt = running[taskId] else { return }
            // 重连前先通过权威回放补齐断线期间遗漏的事件，若服务端已结束则直接落地完成态
            if let target = replayTargetId(forSessionKey: rt.sessionId, taskId: taskId, conversationId: rt.conversationId),
               let events = await reconcile(sessionId: target, localKey: rt.sessionId) {
                guard instEpoch == instanceEpoch else { return }
                if hasTaskEnded(events, taskId: taskId) {
                    finish(taskId: taskId, needsImmediateReconcile: false)
                    return
                }
                received[taskId] = replayedEventCount(events, taskId: taskId)
            }
            guard instEpoch == instanceEpoch, running[taskId] != nil else { return }
            listen(taskId: taskId)
        } else {
            reconnects.removeValue(forKey: taskId)
            finish(taskId: taskId, needsImmediateReconcile: true)
        }
    }

    private func finalizeRunningTools(in arr: inout [ChatItem]) {
        for i in arr.indices {
            if case .tool(let n, let inp, let out, let sec, true) = arr[i].kind {
                arr[i].kind = .tool(name: n, input: inp, output: out, seconds: sec, running: false)
            }
        }
    }

    /// 后台会话结束时定向消费排队提示词（不碰全局 draft / activeSessionKey，彻底避免跨会话错发）
    func sendQueuedPromptToBackgroundSession(_ prompt: String, sessionKey: String, conversationId targetConv: String?) async -> Bool {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let targetModel = sessionModels[sessionKey]
            ?? targetConv.flatMap { sessionModels[$0] }
            ?? self.model
        do {
            let r = try await api.run(
                prompt: trimmed,
                model: targetModel,
                conversationId: targetConv,
                sessionId: sessionKey.hasPrefix("draft-") ? nil : sessionKey,
                effort: reasoningEffort.isEmpty ? nil : reasoningEffort,
                mode: agentMode == "auto" ? nil : agentMode,
                resume: false
            )
            let newTaskId = r.id
            let resolvedConv = (r.conversationId?.isEmpty == false ? r.conversationId : targetConv)
            rememberModel(targetModel, forSessionId: sessionKey, conversationId: resolvedConv)
            let userBubble = ChatItem(kind: .user(text: trimmed, attachments: [], remotePaths: []), taskId: newTaskId, rawText: trimmed)
            var buf = sessionItems[sessionKey] ?? []
            buf.append(userBubble)
            sessionItems[sessionKey] = buf
            if let resolvedConv, !resolvedConv.isEmpty {
                sessionItems[resolvedConv] = buf
            }
            if activeSessionKey == sessionKey {
                items = buf
                streamTick &+= 1
            }
            let now = Date()
            if liveActivityEnabled {
                let titleText = sessions.first(where: { $0.id == sessionKey }).map { title(of: $0) } ?? String(trimmed.prefix(18))
                LiveActivityManager.shared.start(
                    title: titleText,
                    sessionKey: resolvedConv ?? sessionKey,
                    step: "排队任务执行中…",
                    startedAt: now,
                    subagentCount: max(0, running.count)
                )
            }
            running[newTaskId] = RunningTask(
                taskId: newTaskId,
                sessionId: sessionKey,
                conversationId: resolvedConv,
                title: String(trimmed.prefix(18)),
                startedAt: now,
                accountEmail: activeAccount?.email
            )
            taskBuffers[newTaskId] = buf
            listen(taskId: newTaskId)
            syncWidgetSnapshot()
            showToast("后台会话排队任务已开始执行")
            return true
        } catch {
            pendingPrompts[sessionKey] = trimmed
            showToast("排队任务自动发送失败：\(error.localizedDescription)")
            return false
        }
    }

    func finish(taskId: String, needsImmediateReconcile: Bool = false, skipReconcile: Bool = false) {
        guard let rt = running[taskId] else { return }
        let sid = rt.sessionId
        let convId = rt.conversationId
        let taskTitle = rt.title
        rt.stream?.cancel()
        commitLiveStreamIfNeeded(taskId: taskId)

        let hasTrailingError: Bool = {
            let checkArr = taskBuffers[taskId] ?? (activeSessionKey == sid ? items : [])
            if let last = checkArr.last, case .error = last.kind { return true }
            return false
        }()
        let queuedForSid = pendingPrompts[sid]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasQueuedFollowup = (queuedForSid?.isEmpty == false)
        if running.count <= 1 && serverRunning.values.allSatisfy({ $0.taskId == taskId }) {
            if !hasQueuedFollowup {
                LiveActivityManager.shared.end(step: hasTrailingError ? "任务已中断" : "已完成")
            }
            endBackgroundGraceTask()
        }
        LocalNotificationManager.shared.notifyTaskFinished(
            title: taskTitle,
            sessionId: convId ?? sid,
            isError: hasTrailingError
        )

        if !(pendingText[taskId] ?? "").isEmpty {
            let chunk = pendingText[taskId] ?? ""
            pendingText[taskId] = ""
            var b = taskBuffers[taskId] ?? (activeSessionKey == sid ? items : [])
            if let last = b.indices.last, case .assistant(let old) = b[last].kind {
                b[last].kind = .assistant(text: old + chunk)
            } else {
                b.append(ChatItem(kind: .assistant(text: chunk)))
            }
            taskBuffers[taskId] = b
        }

        var buf = taskBuffers[taskId] ?? (activeSessionKey == sid ? items : [])
        finalizeRunningTools(in: &buf)
        // v6.10.3: 仅在本地缓冲尚未收到任何正文时才延迟到 reconcileWithRetry，避免白等 600~2500ms
        let deferLiveHookToReconcile = needsImmediateReconcile
            && (liveVoiceHooks[taskId] != nil)
            && !hasAssistantOutputForLiveHook(taskId: taskId, items: buf)
        if !deferLiveHookToReconcile {
            resolveLiveVoiceHook(taskId: taskId, items: buf)
        }
        sessionItems[sid] = buf
        if let convId, !convId.isEmpty { sessionItems[convId] = buf }
        if activeSessionKey == sid {
            items = buf
            assistantIndex = nil
            streamTick &+= 1
        }

        taskBuffers.removeValue(forKey: taskId)
        pendingText.removeValue(forKey: taskId)
        flushScheduled.remove(taskId)
        reconnects.removeValue(forKey: taskId)
        received.removeValue(forKey: taskId)
        lastStreamActivity.removeValue(forKey: taskId)
        streamEpoch.removeValue(forKey: taskId)
        running.removeValue(forKey: taskId)
        serverRunning = serverRunning.filter { $0.value.taskId != taskId }
        lastRemoteReconcile.removeValue(forKey: sid)
        if let convId, !convId.isEmpty { lastRemoteReconcile.removeValue(forKey: convId) }
        syncWidgetSnapshot()

        if let queued = pendingPrompts[sid], !queued.isEmpty {
            pendingPrompts.removeValue(forKey: sid)
            if activeSessionKey == sid {
                let prevDraft = draft
                draft = queued
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let ok = await self.send()
                    if !ok && self.draft.isEmpty {
                        self.draft = prevDraft
                    }
                }
            } else {
                // 后台会话完成后按目标会话定向续发，绝不覆盖用户当前浏览会话的 draft 或误发到错误会话
                let targetConv = convId
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    _ = await self.sendQueuedPromptToBackgroundSession(
                        queued,
                        sessionKey: sid,
                        conversationId: targetConv
                    )
                }
            }
        }

        let target = replayTargetId(forSessionKey: sid, taskId: taskId, conversationId: convId)
        let instEpoch = instanceEpoch
        let fallbackBuf = buf
        // 立刻刷新会话列表与草稿绑定，不阻塞在 0.35s~4.5s 的回放核对后面
        Task { @MainActor [weak self] in
            guard let self, self.instanceEpoch == instEpoch else { return }
            await self.refreshSessions()
            guard self.instanceEpoch == instEpoch else { return }
            self.bindDraftSessionIfAvailable(conversationId: convId)
        }

        if skipReconcile {
            if deferLiveHookToReconcile && liveVoiceHooks[taskId] != nil {
                let latest = sessionItems[sid]
                    ?? (convId.flatMap { sessionItems[$0] })
                    ?? (activeSessionKey == sid ? items : fallbackBuf)
                resolveLiveVoiceHook(taskId: taskId, items: latest)
            }
            return
        }

        Task { @MainActor [weak self] in
            defer {
                if deferLiveHookToReconcile, let self, self.liveVoiceHooks[taskId] != nil {
                    let latest = self.sessionItems[sid]
                        ?? (convId.flatMap { self.sessionItems[$0] })
                        ?? (self.activeSessionKey == sid ? self.items : fallbackBuf)
                    self.resolveLiveVoiceHook(taskId: taskId, items: latest)
                }
            }
            if !needsImmediateReconcile {
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
            guard let self, self.instanceEpoch == instEpoch else { return }
            if let target, self.running[taskId] == nil {
                if needsImmediateReconcile {
                    await self.reconcileWithRetry(
                        targetId: target,
                        localKey: sid,
                        expectedFinishedTaskId: taskId
                    )
                } else if let events = await self.reconcile(sessionId: target, localKey: sid),
                          self.hasTaskEnded(events, taskId: taskId) {
                    self.reconciledTaskIds.insert(taskId)
                }
            }
            guard self.instanceEpoch == instEpoch else { return }
            if deferLiveHookToReconcile && self.liveVoiceHooks[taskId] != nil {
                let authoritative = (self.matchesActiveSession(target ?? sid, localKey: sid) ? self.items : nil)
                    ?? (convId.flatMap { self.sessionItems[$0] })
                    ?? self.sessionItems[sid]
                    ?? fallbackBuf
                self.resolveLiveVoiceHook(taskId: taskId, items: authoritative)
            }
            await self.refreshSessions()
            guard self.instanceEpoch == instEpoch else { return }
            self.bindDraftSessionIfAvailable(conversationId: convId)
        }
    }

    // MARK: - 回放自愈

    func replayTargetId(forSessionKey sid: String, taskId: String? = nil, conversationId cid: String? = nil) -> String? {
        if let c = cid, !c.isEmpty { return c }
        if !sid.isEmpty && !sid.hasPrefix("draft-") { return sid }
        if let c = conversationId, !c.isEmpty { return c }
        if let t = taskId, !t.isEmpty { return t }
        if let t = lastActiveTaskId, !t.isEmpty { return t }
        return nil
    }

    func matchesActiveSession(_ id: String, localKey: String? = nil) -> Bool {
        if let lk = localKey, lk == activeSessionKey { return true }
        if id == activeSessionKey { return true }
        if let cur = currentSession, cur.id == id || cur.conversationId == id || cur.latestTaskId == id { return true }
        if let cid = conversationId, !cid.isEmpty, cid == id { return true }
        if let tid = lastActiveTaskId, !tid.isEmpty, tid == id { return true }
        return false
    }

    func hasTaskEnded(_ events: [ChatEvent], taskId: String) -> Bool {
        var inTask = false
        for event in events {
            if event.type == "end" && event.taskId == taskId {
                return true
            }
            if event.type == "user_input" {
                if inTask { return true }
                inTask = event.taskId == taskId
                continue
            }
            if inTask && event.type == "end" {
                return true
            }
        }
        return false
    }

    func bindDraftSessionIfAvailable(conversationId cid: String?) {
        guard currentSession == nil else { return }
        let targetCid = (cid?.isEmpty == false ? cid : nil) ?? conversationId
        let targetTid = lastActiveTaskId
        guard let matched = sessions.first(where: { s in
            (targetCid != nil && (s.id == targetCid || s.conversationId == targetCid))
            || (targetTid != nil && (s.latestTaskId == targetTid || s.id == targetTid))
        }) else { return }
        let oldDraftKey = draftSessionKey
        promotedSessionId = matched.id
        currentSession = matched
        if let mc = matched.conversationId { conversationId = mc }
        rememberModel(model, forSessionId: matched.id, conversationId: matched.conversationId ?? conversationId)
        UserDefaults.standard.set(matched.id, forKey: lastSessionStorageKey)
        UserDefaults.standard.set(matched.id, forKey: "agy_last_session")
        sessionItems[matched.id] = items
        sessionItems.removeValue(forKey: oldDraftKey)
        // P0-8: 同步迁移仍在运行的草稿期任务与排队提示词，杜绝新会话第 2 轮脱绑丢流
        for (tid, rt) in running where rt.sessionId == oldDraftKey {
            running[tid]?.sessionId = matched.id
            if let mc = matched.conversationId, (rt.conversationId == nil || rt.conversationId?.isEmpty == true) {
                running[tid]?.conversationId = mc
            }
        }
        if let pending = pendingPrompts.removeValue(forKey: oldDraftKey), !pending.isEmpty {
            let existing = pendingPrompts[matched.id] ?? ""
            pendingPrompts[matched.id] = existing.isEmpty ? pending : existing + "\n" + pending
        }
        let newKey = draftStorageKey(for: nil)
        let migratedDraft = sessionDrafts.removeValue(forKey: newKey) ?? sessionDrafts.removeValue(forKey: oldDraftKey)
        if let draftText = migratedDraft, !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           (sessionDrafts[matched.id] ?? "").isEmpty {
            sessionDrafts[matched.id] = draftText
        }
    }

    func reconcileWithRetry(
        targetId: String,
        localKey: String? = nil,
        expectedFinishedTaskId: String? = nil
    ) async {
        let dedupKey = expectedFinishedTaskId ?? targetId
        guard !reconcileInFlight.contains(dedupKey) else { return }
        reconcileInFlight.insert(dedupKey)
        defer { reconcileInFlight.remove(dedupKey) }

        let instEpoch = instanceEpoch
        let backoffNs: [UInt64] = [0, 600_000_000, 1_400_000_000, 2_500_000_000]
        for delay in backoffNs {
            if delay > 0 {
                try? await Task.sleep(nanoseconds: delay)
            }
            guard instEpoch == instanceEpoch else { return }
            if let expTid = expectedFinishedTaskId, running[expTid] != nil {
                return
            }
            if let events = await reconcile(sessionId: targetId, localKey: localKey) {
                guard instEpoch == instanceEpoch else { return }
                if let expTid = expectedFinishedTaskId {
                    if hasTaskEnded(events, taskId: expTid) {
                        reconciledTaskIds.insert(expTid)
                        return
                    }
                    // 若服务端尚未把 end 写入磁盘，继续短暂重试
                    continue
                }
                return
            }
        }
    }

    @discardableResult
    func reconcile(sessionId sid: String, localKey: String? = nil) async -> [ChatEvent]? {
        let instEpoch = instanceEpoch
        guard let events = try? await api.replay(sid) else { return nil }
        guard instEpoch == instanceEpoch else { return nil }
        let isActive = matchesActiveSession(sid, localKey: localKey)
        if isActive, conversationId == nil,
           let foundCid = events.reversed().compactMap(\.conversationId).first(where: { !$0.isEmpty }) {
            conversationId = foundCid
        }
        var snapshot = buildItems(events)
        let previous = isActive ? items : (sessionItems[sid] ?? (localKey.flatMap { sessionItems[$0] } ?? []))
        snapshot = reuseIdentity(snapshot, like: previous)
        sessionItems[sid] = snapshot
        if let lk = localKey, lk != sid {
            sessionItems[lk] = snapshot
        }
        if let curId = currentSession?.id, isActive {
            sessionItems[curId] = snapshot
        }

        // 同步更新正在跑的匹配任务缓冲并清空未刷盘 pendingText / liveStream，彻底杜绝回放后正文重复拼接或切回旧缓冲
        var clearedActiveStream = false
        var endedLocalTaskIds: [String] = []
        for (tid, rt) in running {
            if rt.sessionId == sid || rt.sessionId == localKey || rt.conversationId == sid || tid == sid {
                pendingText[tid] = ""
                if liveStream.activeTaskId == tid {
                    liveStream.clearIfMatching(taskId: tid)
                    clearedActiveStream = true
                }
                taskBuffers[tid] = snapshot
                if hasTaskEnded(events, taskId: tid) {
                    endedLocalTaskIds.append(tid)
                }
            }
        }

        // 同步清除 serverRunning 中已在权威回放里包含 end 的陈旧任务，避免返回前台/切换会话时一直转圈
        var endedServerTaskIds: [String] = []
        for sr in serverRunning.values {
            let matchesTarget = (sr.sessionId == sid || sr.conversationId == sid || sr.taskId == sid
                || (localKey != nil && (sr.sessionId == localKey || sr.conversationId == localKey)))
            if matchesTarget && hasTaskEnded(events, taskId: sr.taskId) {
                endedServerTaskIds.append(sr.taskId)
            }
        }
        if !endedServerTaskIds.isEmpty {
            let endedSet = Set(endedServerTaskIds)
            serverRunning = serverRunning.filter { !endedSet.contains($0.value.taskId) }
            reconciledTaskIds.formUnion(endedSet)
            syncWidgetSnapshot()
            Task { await refreshSessions() }
        }

        if isActive {
            let contentChanged = clearedActiveStream || !sameChatItems(items, snapshot)
            if contentChanged {
                items = snapshot
                if let i = items.indices.last, case .assistant = items[i].kind {
                    assistantIndex = i
                } else {
                    assistantIndex = nil
                }
                streamTick &+= 1
            } else if !endedServerTaskIds.isEmpty {
                streamTick &+= 1
            }
        }

        for tid in endedLocalTaskIds where running[tid] != nil {
            finish(taskId: tid, needsImmediateReconcile: false, skipReconcile: true)
        }
        return events
    }

    func replayedEventCount(_ events: [ChatEvent], taskId: String) -> Int {
        var inTask = false
        var count = 0
        for event in events {
            if event.type == "user_input" {
                if inTask { break }
                inTask = event.taskId == taskId
                continue
            }
            if inTask { count += 1 }
        }
        return count
    }

    func adoptRemoteTask(_ remote: ServerRunning, sessionId sid: String,
                         receivedCount: Int, replacing: Bool = false) {
        if running[remote.taskId] != nil, !replacing { return }
        let start = remote.started.map { Date(timeIntervalSince1970: $0) }
            ?? Date().addingTimeInterval(-Double(remote.elapsed ?? 0))
        running[remote.taskId] = RunningTask(
            taskId: remote.taskId,
            sessionId: sid,
            conversationId: remote.conversationId,
            title: remote.title ?? "",
            startedAt: start,
            latestTool: remote.latestToolName,
            subagentCount: remote.subagentCount ?? 0
        )
        lastActiveTaskId = remote.taskId
        pendingText[remote.taskId] = ""
        liveStream.clearIfMatching(taskId: remote.taskId)
        taskBuffers[remote.taskId] = items
        received[remote.taskId] = receivedCount
        reconnects.removeValue(forKey: remote.taskId)
        listen(taskId: remote.taskId)
    }

    private func reconcileRemote(targetId: String, localKey: String, force: Bool = false) async {
        let now = Date()
        if !force, let last = lastRemoteReconcile[targetId], now.timeIntervalSince(last) < 1.5 { return }
        guard !remoteRecoveryInFlight.contains(targetId) else { return }
        lastRemoteReconcile[targetId] = now
        remoteRecoveryInFlight.insert(targetId)
        defer { remoteRecoveryInFlight.remove(targetId) }

        guard let events = await reconcile(sessionId: targetId, localKey: localKey),
              matchesActiveSession(targetId, localKey: localKey),
              let remote = currentServerTask else { return }

        // 若回放中已包含该任务的 end 事件，说明它刚刚结束——绝不再重新挂回运行态
        if hasTaskEnded(events, taskId: remote.taskId) {
            if running[remote.taskId] != nil {
                finish(taskId: remote.taskId, needsImmediateReconcile: false)
            } else {
                serverRunning = serverRunning.filter { $0.value.taskId != remote.taskId }
                reconciledTaskIds.insert(remote.taskId)
                syncWidgetSnapshot()
                Task { await refreshSessions() }
            }
            return
        }

        running[remote.taskId]?.stream?.cancel()
        adoptRemoteTask(remote, sessionId: localKey,
                        receivedCount: replayedEventCount(events, taskId: remote.taskId),
                        replacing: true)
    }

    func displayTitleForCurrent(fallback: String = "") -> String {
        if let s = currentSession { return title(of: s) }
        let t = (fallback.isEmpty ? draft : fallback).trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? "Antigravity" : String(t.prefix(24))
    }

    // MARK: - 文本节流与事件分发

    private func noteIndex(in arr: [ChatItem]) -> Int? {
        var i = arr.count - 1
        while i >= 0 {
            switch arr[i].kind {
            case .usage:
                i -= 1
                continue
            case .assistant(let t):
                return isNote(t) ? i : nil
            default:
                return nil
            }
        }
        return nil
    }

    private func isNote(_ t: String) -> Bool {
        let s = t.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, s.count <= 30, !s.contains("\n") else { return false }
        if s.hasPrefix("#") || s.hasPrefix("-") || s.hasPrefix("*") || s.hasPrefix("```") { return false }
        return true
    }

    private func scheduleFlush(taskId: String) {
        guard !flushScheduled.contains(taskId) else { return }
        flushScheduled.insert(taskId)
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 80_000_000)
            guard let self else { return }
            self.flushScheduled.remove(taskId)
            self.flushText(taskId: taskId)
        }
    }

    private func flushText(taskId: String) {
        guard let chunk = pendingText[taskId], !chunk.isEmpty else { return }
        pendingText[taskId] = ""

        if running[taskId] == nil {
            var buf = taskBuffers[taskId] ?? []
            if let last = buf.indices.last, case .assistant(let old) = buf[last].kind {
                buf[last].kind = .assistant(text: old + chunk)
            } else {
                buf.append(ChatItem(kind: .assistant(text: chunk)))
            }
            taskBuffers[taskId] = buf
            return
        }

        let isCurrent = activeSessionKey == running[taskId]?.sessionId
        if isCurrent {
            if let idx = assistantIndex, idx < items.count,
               case .assistant(let old) = items[idx].kind {
                items[idx].kind = .assistant(text: old + chunk)
            } else {
                items.append(ChatItem(kind: .assistant(text: chunk)))
                assistantIndex = items.count - 1
            }
            streamTick &+= 1
            taskBuffers[taskId] = items
        } else {
            var buf = taskBuffers[taskId] ?? []
            if let last = buf.indices.last, case .assistant(let old) = buf[last].kind {
                buf[last].kind = .assistant(text: old + chunk)
            } else {
                buf.append(ChatItem(kind: .assistant(text: chunk)))
            }
            taskBuffers[taskId] = buf
        }
    }

    private func applyToBuffer(_ ev: ChatEvent, taskId: String) {
        guard running[taskId] != nil else { return }
        if let c = ev.conversationId, !c.isEmpty { running[taskId]?.conversationId = c }
        if ev.type != "text", !(pendingText[taskId] ?? "").isEmpty {
            flushText(taskId: taskId)
        }
        var buf = taskBuffers[taskId] ?? []
        switch ev.type {
        case "text":
            if let t = ev.text, !t.isEmpty {
                if let last = buf.indices.last, case .assistant(let old) = buf[last].kind {
                    buf[last].kind = .assistant(text: old + t)
                } else {
                    buf.append(ChatItem(kind: .assistant(text: t)))
                }
            }
        case "thought":
            if let t = ev.text, !t.isEmpty {
                buf.append(ChatItem(kind: .thought(text: t)))
            }
        case "tool":
            if let i = noteIndex(in: buf), case .assistant(let t) = buf[i].kind {
                buf[i].kind = .note(text: t.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            if let n = ev.name {
                running[taskId]?.latestTool = n
                if n.contains("subagent") || n == "swarm" || n == "run_workflow" {
                    running[taskId]?.subagentCount += 1
                }
                liveVoiceHooks[taskId]?.onStep(ToolDescribe.title(n))
                buf.append(ChatItem(kind: .tool(name: n, input: ev.params ?? ev.text ?? "", output: nil, seconds: nil, running: true)))
            }
        case "tool_done":
            for i in stride(from: buf.count - 1, through: 0, by: -1) {
                if case .tool(let n, let inp, _, _, true) = buf[i].kind {
                    buf[i].kind = .tool(name: n, input: inp, output: ev.output, seconds: ev.secs, running: false)
                    break
                }
            }
        case "usage":
            if let u = ev.usage {
                buf.append(ChatItem(kind: .usage(u)))
            }
        case "steer_interrupted":
            if let t = ev.text, !t.isEmpty {
                buf.append(ChatItem(kind: .note(text: t)))
            }
        case "error":
            buf.append(ChatItem(kind: .error(text: ev.error ?? ev.text ?? "未知错误")))
        case "end":
            finalizeRunningTools(in: &buf)
            if let imgs = ev.images, !imgs.isEmpty {
                let fresh = filterUnshownImages(imgs, in: buf)
                if !fresh.isEmpty { buf.append(ChatItem(kind: .images(fresh), taskId: ev.taskId)) }
            }
            if let e = ev.error, !e.isEmpty { buf.append(ChatItem(kind: .error(text: e))) }
            taskBuffers[taskId] = buf
            finish(taskId: taskId, needsImmediateReconcile: false)
            return
        default:
            break
        }
        taskBuffers[taskId] = buf
        if let sid = running[taskId]?.sessionId { sessionItems[sid] = buf }
    }

    /// 将隔离流式缓冲内已揭示与待揭示的正文原子写回 items / taskBuffers / sessionItems
    func commitLiveStreamIfNeeded(taskId: String) {
        guard let committed = liveStream.consumeAll(for: taskId) else { return }
        if let idx = items.firstIndex(where: { $0.id == committed.itemId }) {
            items[idx].kind = .assistant(text: committed.text)
            assistantIndex = idx
            taskBuffers[taskId] = items
            if let sid = running[taskId]?.sessionId { sessionItems[sid] = items }
            return
        }
        if var buf = taskBuffers[taskId],
           let idx = buf.firstIndex(where: { $0.id == committed.itemId }) {
            buf[idx].kind = .assistant(text: committed.text)
            taskBuffers[taskId] = buf
            if let sid = running[taskId]?.sessionId { sessionItems[sid] = buf }
        }
    }

    func commitLiveStreamForActiveSession() {
        guard let tid = liveStream.activeTaskId else { return }
        commitLiveStreamIfNeeded(taskId: tid)
    }

    private func handle(_ ev: ChatEvent, taskId: String) {
        guard running[taskId] != nil else { return }

        let isCurrent = activeSessionKey == running[taskId]?.sessionId
        if !isCurrent {
            commitLiveStreamIfNeeded(taskId: taskId)
            applyToBuffer(ev, taskId: taskId)
            return
        }

        if let c = ev.conversationId, !c.isEmpty {
            conversationId = c
            running[taskId]?.conversationId = c
        }

        if ev.type != "text" {
            commitLiveStreamIfNeeded(taskId: taskId)
            if !(pendingText[taskId] ?? "").isEmpty {
                flushText(taskId: taskId)
            }
        }

        switch ev.type {
        case "text":
            guard let t = ev.text, !t.isEmpty else { return }
            // 若刚从后台切回且仍有未刷盘文本，先同步并入 items 再交由 60fps 隔离流式控制器推进
            if !(pendingText[taskId] ?? "").isEmpty {
                flushText(taskId: taskId)
            }
            if let idx = assistantIndex, idx < items.count,
               case .assistant(let old) = items[idx].kind {
                liveStream.enqueue(t, taskId: taskId, itemId: items[idx].id, seedText: old)
            } else {
                let newItem = ChatItem(kind: .assistant(text: ""))
                items.append(newItem)
                assistantIndex = items.count - 1
                taskBuffers[taskId] = items
                streamTick &+= 1
                liveStream.enqueue(t, taskId: taskId, itemId: newItem.id, seedText: "")
            }
            return

        case "thought":
            guard let t = ev.text, !t.isEmpty else { return }
            items.append(ChatItem(kind: .thought(text: t)))

        case "tool":
            if let i = noteIndex(in: items), case .assistant(let t) = items[i].kind {
                items[i].kind = .note(text: t.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            assistantIndex = nil
            if let n = ev.name {
                running[taskId]?.latestTool = n
                var updatedSubagentCount: Int? = nil
                if n.contains("subagent") || n == "swarm" || n == "run_workflow" {
                    let nextCount = (running[taskId]?.subagentCount ?? 0) + 1
                    running[taskId]?.subagentCount = nextCount
                    updatedSubagentCount = nextCount
                }
                liveVoiceHooks[taskId]?.onStep(ToolDescribe.title(n))
                LiveActivityManager.shared.update(
                    step: ToolDescribe.title(n),
                    subagentCount: updatedSubagentCount
                )
            }
            items.append(ChatItem(kind: .tool(
                name: ev.name ?? "tool",
                input: ev.params ?? ev.text ?? "",
                output: nil,
                seconds: nil,
                running: true
            )))

        case "tool_done":
            for i in stride(from: items.count - 1, through: 0, by: -1) {
                if case .tool(let n, let inp, _, _, true) = items[i].kind {
                    items[i].kind = .tool(name: n, input: inp, output: ev.output, seconds: ev.secs, running: false)
                    if (n.contains("subagent") || n == "swarm" || n == "run_workflow"),
                       let cur = running[taskId], cur.subagentCount > 0 {
                        let nextCount = max(0, cur.subagentCount - 1)
                        running[taskId]?.subagentCount = nextCount
                        LiveActivityManager.shared.update(subagentCount: nextCount)
                    }
                    break
                }
            }

        case "usage":
            if let u = ev.usage {
                items.append(ChatItem(kind: .usage(u)))
            }

        case "steer_interrupted":
            if let t = ev.text, !t.isEmpty {
                items.append(ChatItem(kind: .note(text: t)))
            }

        case "error":
            items.append(ChatItem(kind: .error(text: ev.error ?? ev.text ?? "未知错误")))

        case "end":
            assistantIndex = nil
            finalizeRunningTools(in: &items)
            if let imgs = ev.images, !imgs.isEmpty {
                let fresh = filterUnshownImages(imgs, in: items)
                if !fresh.isEmpty { items.append(ChatItem(kind: .images(fresh), taskId: ev.taskId)) }
            }
            if let e = ev.error, !e.isEmpty { items.append(ChatItem(kind: .error(text: e))) }
            taskBuffers[taskId] = items
            finish(taskId: taskId, needsImmediateReconcile: false)
            return

        default:
            break
        }

        streamTick &+= 1
        taskBuffers[taskId] = items
        if let sid = running[taskId]?.sessionId { sessionItems[sid] = items }
    }

    private static let markdownImageRegex = try? NSRegularExpression(pattern: #"!\[[^\]]*\]\(([^)]+)\)"#)

    private func filterUnshownImages(_ imgs: [String], in list: [ChatItem]) -> [String] {
        var shown = Set<String>()
        if let regex = Self.markdownImageRegex {
            for it in list {
                if case .assistant(let t) = it.kind {
                    let ns = t as NSString
                    let range = NSRange(location: 0, length: ns.length)
                    for m in regex.matches(in: t, range: range) where m.numberOfRanges > 1 {
                        let url = ns.substring(with: m.range(at: 1))
                        shown.insert(baseName(url))
                    }
                }
            }
        }
        return imgs.filter { !shown.contains(baseName($0)) }
    }

    private func baseName(_ p: String) -> String {
        if let i = p.lastIndex(of: "/") { return String(p[p.index(after: i)...]) }
        return p
    }

    func apply(_ events: [ChatEvent], live: Bool) {
        items = reuseIdentity(buildItems(events), like: items)
        assistantIndex = nil
    }

    private func kindTag(_ k: ChatItemKind) -> Int {
        switch k {
        case .user: return 0
        case .assistant: return 1
        case .note: return 2
        case .thought: return 3
        case .tool: return 4
        case .usage: return 5
        case .error: return 6
        case .images: return 7
        }
    }

    func reuseIdentity(_ fresh: [ChatItem], like old: [ChatItem]) -> [ChatItem] {
        guard !fresh.isEmpty, !old.isEmpty else { return fresh }
        var out = fresh
        for i in out.indices where i < old.count {
            if kindTag(out[i].kind) == kindTag(old[i].kind) {
                out[i].id = old[i].id
            }
        }
        return out
    }

    private static func enrichRawErrorHint(from rawText: String) -> String? {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("AGY_ERROR:") {
            let jsonPart = String(trimmed.dropFirst("AGY_ERROR:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if let data = jsonPart.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let short = (obj["short_error"] as? String) ?? ""
                let status = ((obj["status"] as? String) ?? "").uppercased()
                let code = obj["error_code"] as? Int
                if code == 429 || status == "RESOURCE_EXHAUSTED" || short.lowercased().contains("quota") {
                    if let r = short.range(of: #"[Rr]esets in\s+[0-9dhms\s]+"#, options: .regularExpression) {
                        let dur = short[r].replacingOccurrences(of: "Resets in", with: "", options: .caseInsensitive)
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        return "当前模型额度已耗尽（约 \(dur) 后重置），可换模型或稍后继续"
                    }
                    return "当前模型额度已耗尽，可换模型或稍后继续"
                }
                if !short.isEmpty { return String(short.prefix(240)) }
            }
        }
        if trimmed.lowercased().hasPrefix("error:") {
            let rest = String(trimmed.dropFirst(6)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !rest.isEmpty && rest.lowercased() != "interrupted" {
                return String(rest.prefix(240))
            }
        }
        return nil
    }

    func buildItems(_ events: [ChatEvent]) -> [ChatItem] {
        var out: [ChatItem] = []
        var assistant: Int? = nil
        var lastRawHint: String? = nil

        func appendAssistant(_ t: String) {
            if let i = assistant, i < out.count, case .assistant(let old) = out[i].kind {
                out[i].kind = .assistant(text: old + t)
            } else {
                out.append(ChatItem(kind: .assistant(text: t)))
                assistant = out.count - 1
            }
        }

        for ev in events {
            switch ev.type {
            case "user_input":
                lastRawHint = nil
                let raw = ev.prompt ?? ""
                let parsed = Self.splitPromptAttachments(raw)
                let paths = parsed.paths
                var shown = parsed.body
                for marker in ["【行为约定】", "【系统续接提示】", "【中途插话纠偏】"] {
                    if let r = shown.range(of: marker) {
                        let after = shown[r.lowerBound...]
                        if let end = after.range(of: "\n\n") {
                            shown = String(after[end.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                        }
                    }
                }
                out.append(ChatItem(kind: .user(text: shown, attachments: [], remotePaths: paths),
                                    taskId: ev.taskId,
                                    rawText: shown))
                assistant = nil

            case "raw":
                if let t = ev.text, let hint = Self.enrichRawErrorHint(from: t) {
                    lastRawHint = hint
                }

            case "text":
                guard let t = ev.text, !t.isEmpty else { continue }
                appendAssistant(t)

            case "thought":
                guard let t = ev.text, !t.isEmpty else { continue }
                out.append(ChatItem(kind: .thought(text: t)))

            case "tool":
                if let i = noteIndex(in: out), case .assistant(let t) = out[i].kind {
                    out[i].kind = .note(text: t.trimmingCharacters(in: .whitespacesAndNewlines))
                }
                assistant = nil
                out.append(ChatItem(kind: .tool(
                    name: ev.name ?? "tool",
                    input: ev.params ?? ev.text ?? "",
                    output: nil,
                    seconds: nil,
                    running: true
                )))

            case "tool_done":
                for i in stride(from: out.count - 1, through: 0, by: -1) {
                    if case .tool(let n, let inp, _, _, true) = out[i].kind {
                        out[i].kind = .tool(name: n, input: inp, output: ev.output, seconds: ev.secs, running: false)
                        break
                    }
                }

            case "usage":
                if let u = ev.usage {
                    out.append(ChatItem(kind: .usage(u)))
                }

            case "steer_interrupted":
                if let t = ev.text, !t.isEmpty {
                    out.append(ChatItem(kind: .note(text: t)))
                }

            case "error":
                out.append(ChatItem(kind: .error(text: ev.error ?? ev.text ?? "错误")))

            case "end":
                assistant = nil
                finalizeRunningTools(in: &out)
                if let imgs = ev.images, !imgs.isEmpty {
                    let fresh = filterUnshownImages(imgs, in: out)
                    if !fresh.isEmpty { out.append(ChatItem(kind: .images(fresh), taskId: ev.taskId)) }
                }
                if let e = ev.error, !e.isEmpty {
                    let displayErr: String
                    if e.hasPrefix("exit "), let hint = lastRawHint {
                        displayErr = hint
                    } else {
                        displayErr = e
                    }
                    // 避免旧数据中手动停止后再跟一条重复的 exit 1 错误卡片
                    if let prev = out.last, case .error(let prevTxt) = prev.kind,
                       prevTxt.contains("手动停止") && (e == "exit 1" || e == "exit -15") {
                        break
                    }
                    out.append(ChatItem(kind: .error(text: displayErr)))
                }
                lastRawHint = nil

            default:
                break
            }
        }

        return out
    }
}
