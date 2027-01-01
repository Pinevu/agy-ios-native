import Foundation
import QuartzCore
import SwiftUI

/// 隔离式 60fps 自适应流式文本控制器：
/// - 仅由当前正在输出的那一条 `StreamingAssistantView` 订阅，彻底隔离 `AppState.items`、`ChatView` 与消息列表；
/// - 仅在待揭示队列非空时启用 `CADisplayLink`（加入 `.common` 模式，滚动时也不卡顿），排空即停，空闲 0% CPU；
/// - 根据积压字符数动态调节揭示速率（小包柔和逐字、大包自动加速），消除 80ms 大块跳字与落后积压。
@MainActor
final class LiveStreamStore: ObservableObject {
    @Published private(set) var activeItemId: UUID?
    @Published private(set) var activeTaskId: String?
    @Published private(set) var text: String = ""
    /// 仅在产生换行、累计足够字符或队列排空时递增，用于驱动平滑跟底滚动
    @Published private(set) var layoutTick: Int = 0

    private var queue: String = ""
    private var displayLink: CADisplayLink?
    private var proxy: DisplayLinkProxy?
    private var lastFrameTime: CFTimeInterval = 0
    private var charAccumulator: Double = 0
    private var charsSinceLayoutTick: Int = 0

    private final class DisplayLinkProxy: NSObject {
        weak var owner: LiveStreamStore?
        init(owner: LiveStreamStore) {
            self.owner = owner
        }

        @objc func onTick(_ link: CADisplayLink) {
            guard let owner = self.owner else {
                link.invalidate()
                return
            }
            let ts = link.timestamp
            MainActor.assumeIsolated {
                owner.step(timestamp: ts)
            }
        }
    }

    var hasPendingContent: Bool {
        !queue.isEmpty
    }

    func enqueue(_ chunk: String, taskId: String, itemId: UUID, seedText: String) {
        guard !chunk.isEmpty else { return }
        if activeItemId != itemId || activeTaskId != taskId {
            stopDisplayLink()
            activeItemId = itemId
            activeTaskId = taskId
            text = seedText
            queue = ""
            charAccumulator = 0
            charsSinceLayoutTick = 0
        }
        queue += chunk
        startDisplayLinkIfNeeded()
    }

    /// 原子取出当前任务的全部文本（已揭示 + 未揭示队列）并清空流式缓冲
    func consumeAll(for taskId: String? = nil) -> (itemId: UUID, text: String)? {
        if let taskId, activeTaskId != taskId { return nil }
        guard let itemId = activeItemId else { return nil }
        stopDisplayLink()
        let full = text + queue
        activeItemId = nil
        activeTaskId = nil
        text = ""
        queue = ""
        charAccumulator = 0
        charsSinceLayoutTick = 0
        return (itemId, full)
    }

    func clearIfMatching(taskId: String) {
        guard activeTaskId == taskId else { return }
        reset()
    }

    func reset() {
        stopDisplayLink()
        activeItemId = nil
        activeTaskId = nil
        text = ""
        queue = ""
        charAccumulator = 0
        charsSinceLayoutTick = 0
    }

    private func startDisplayLinkIfNeeded() {
        guard displayLink == nil else { return }
        let p = DisplayLinkProxy(owner: self)
        let link = CADisplayLink(target: p, selector: #selector(DisplayLinkProxy.onTick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        link.add(to: .main, forMode: .common)
        proxy = p
        displayLink = link
        lastFrameTime = 0
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
        proxy = nil
        lastFrameTime = 0
    }

    private func step(timestamp: CFTimeInterval) {
        let backlog = queue.count
        guard backlog > 0 else {
            stopDisplayLink()
            return
        }

        // 积压过多（如断线补拉/极速吐字）直接一次性追齐，避免界面明显落后服务端
        if backlog > 1200 {
            text += queue
            queue = ""
            charAccumulator = 0
            charsSinceLayoutTick = 0
            layoutTick &+= 1
            stopDisplayLink()
            return
        }

        let dt: Double
        if lastFrameTime == 0 {
            dt = 1.0 / 60.0
        } else {
            dt = min(0.05, max(1.0 / 120.0, timestamp - lastFrameTime))
        }
        lastFrameTime = timestamp

        // 比例平滑控制器：31~36 字的平均块约 200~260ms 匀速吐完，小块柔和、大块自动提速
        let charsPerSec: Double
        if backlog > 240 {
            charsPerSec = max(1200.0, Double(backlog) * 8.0)
        } else if backlog > 60 {
            charsPerSec = Double(backlog) * 5.2
        } else if backlog > 12 {
            charsPerSec = max(90.0, Double(backlog) * 4.2)
        } else {
            charsPerSec = 75.0
        }

        charAccumulator += charsPerSec * dt
        let take = min(backlog, Int(charAccumulator.rounded(.down)))
        guard take > 0 else { return }
        charAccumulator -= Double(take)

        let endIdx = queue.index(queue.startIndex, offsetBy: take, limitedBy: queue.endIndex) ?? queue.endIndex
        let slice = String(queue[..<endIdx])
        queue.removeSubrange(..<endIdx)
        text += slice
        charsSinceLayoutTick += take

        let reachedNewline = slice.contains("\n")
        if reachedNewline || charsSinceLayoutTick >= 28 || queue.isEmpty {
            charsSinceLayoutTick = 0
            layoutTick &+= 1
        }

        if queue.isEmpty {
            stopDisplayLink()
        }
    }
}
