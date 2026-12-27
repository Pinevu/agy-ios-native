import Foundation
import Security

// MARK: - iOS 15 专用无压缩 RFC 6455 WebSocket 客户端（基于 URLSessionStreamTask）
// 彻底绕过 Apple iOS 15.0~15.3 URLSessionWebSocketTask / NWProtocolWebSocket 强制协商
// permessage-deflate 引发的 nw_ws_parse_input_block_invoke / inflate 断连系统缺陷，
// 同时完整继承系统 Wi-Fi HTTP/SOCKS 代理、VPN、TLS SNI 与证书校验。

final class AgyRawWebSocket: NSObject, @unchecked Sendable {
    enum State {
        case connecting
        case open
        case closing
        case closed
    }

    var onOpen: (() -> Void)?
    var onHTTPStatus: ((Int) -> Void)?
    var onTextMessage: ((String) -> Void)?
    var onBinaryMessage: ((Data) -> Void)?
    var onClose: ((Int, String?) -> Void)?
    var onError: ((Error) -> Void)?

    private let url: URL
    private let headers: [String: String]
    private let maxMessageSize: Int
    private let ioQueue = DispatchQueue(label: "cc.nooh.agy.raw-ws.io", qos: .userInteractive)

    private var session: URLSession?
    private var streamTask: URLSessionStreamTask?
    private var state: State = .connecting
    private var handshakeComplete = false
    private var readBuffer = Data()

    // RFC 6455 分片重组状态
    private var fragmentedOpcode: UInt8 = 0
    private var fragmentedPayload = Data()

    // 串行写队列（带背压保护，防止弱网并发写拥塞）
    private var writeQueue: [(data: Data, completion: ((Error?) -> Void)?)] = []
    private var isWriting = false
    private let maxPendingWrites = 12

    // Ping 回调队
    private var pendingPingCallbacks: [(Error?) -> Void] = []

    // 供外部实时同步查询的关闭信息（避免异步回调竞态）
    private let metaLock = NSLock()
    private var _isOpenOrConnecting = true
    private var _lastCloseCode: Int?
    private var _lastCloseReason: String?

    var isRunning: Bool {
        metaLock.lock()
        let v = _isOpenOrConnecting
        metaLock.unlock()
        return v
    }

    var lastCloseCode: Int? {
        metaLock.lock()
        let v = _lastCloseCode
        metaLock.unlock()
        return v
    }

    var lastCloseReason: String? {
        metaLock.lock()
        let v = _lastCloseReason
        metaLock.unlock()
        return v
    }

    init(url: URL, headers: [String: String] = [:], maxMessageSize: Int = 16 * 1024 * 1024) {
        self.url = url
        self.headers = headers
        self.maxMessageSize = max(65536, maxMessageSize)
        super.init()
    }

    func connect() {
        ioQueue.async { [weak self] in
            self?.startConnectionLocked()
        }
    }

    func sendText(_ text: String, droppable: Bool = false, completion: ((Error?) -> Void)? = nil) {
        let payload = Data(text.utf8)
        let frame = Self.encodeClientFrame(opcode: 0x1, payload: payload)
        enqueueWrite(frame, droppable: droppable, completion: completion)
    }

    func sendPing(completion: ((Error?) -> Void)? = nil) {
        let nonce = Data("agy".utf8)
        let frame = Self.encodeClientFrame(opcode: 0x9, payload: nonce)
        ioQueue.async { [weak self] in
            guard let self else { return }
            guard self.state == .open else {
                completion?(NSError(domain: "AgyRawWS", code: -1005, userInfo: [NSLocalizedDescriptionKey: "WebSocket 未处于打开状态"]))
                return
            }
            if let completion {
                self.pendingPingCallbacks.append(completion)
            }
            self.enqueueWriteLocked(frame, droppable: false, completion: { [weak self] err in
                if let err {
                    self?.failPendingPingsLocked(err)
                }
            })
        }
    }

    func close(code: Int = 1000, reason: String? = nil) {
        ioQueue.async { [weak self] in
            guard let self else { return }
            guard self.state != .closed else { return }
            let wasOpen = (self.state == .open)
            self.state = .closing
            self.setMetaClosed(code: code, reason: reason)
            if wasOpen, let task = self.streamTask {
                var payload = Data(capacity: 2 + (reason?.utf8.count ?? 0))
                let c = UInt16(clamping: code)
                payload.append(UInt8((c >> 8) & 0xFF))
                payload.append(UInt8(c & 0xFF))
                if let r = reason, !r.isEmpty {
                    payload.append(Data(r.utf8.prefix(120)))
                }
                let frame = Self.encodeClientFrame(opcode: 0x8, payload: payload)
                task.write(frame, timeout: 2) { [weak self] _ in
                    self?.ioQueue.async {
                        self?.teardownLocked()
                    }
                }
            } else {
                self.teardownLocked()
            }
        }
    }

    // MARK: - 连接建立与 RFC 6455 HTTP/1.1 Upgrade 握手（不含 permessage-deflate）

    private func startConnectionLocked() {
        guard let host = url.host, !host.isEmpty else {
            emitErrorAndCloseLocked(NSError(domain: "AgyRawWS", code: -1000, userInfo: [NSLocalizedDescriptionKey: "无效 WebSocket 地址"]))
            return
        }
        let scheme = (url.scheme ?? "wss").lowercased()
        let isTLS = (scheme == "wss" || scheme == "https")
        let port = url.port ?? (isTLS ? 443 : 80)

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 300
        cfg.timeoutIntervalForResource = 7200
        cfg.waitsForConnectivity = true
        cfg.shouldUseExtendedBackgroundIdleMode = true
        cfg.networkServiceType = .responsiveData
        cfg.multipathServiceType = .none

        let sess = URLSession(configuration: cfg, delegate: nil, delegateQueue: nil)
        let task = sess.streamTask(withHostName: host, port: port)
        self.session = sess
        self.streamTask = task

        if isTLS {
            task.startSecureConnection()
        }
        task.resume()

        // 构造干净的 HTTP/1.1 Upgrade 请求头（严禁附带 Sec-WebSocket-Extensions: permessage-deflate）
        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let rawPath = comps?.percentEncodedPath ?? url.path
        let pathPart = rawPath.isEmpty ? "/" : rawPath
        let queryPart = comps?.percentEncodedQuery ?? url.query
        let requestTarget = (queryPart?.isEmpty == false) ? "\(pathPart)?\(queryPart!)" : pathPart
        let formattedHost = host.contains(":") ? "[\(host)]" : host
        let hostHeader: String = {
            if let explicitPort = url.port, (isTLS && explicitPort != 443) || (!isTLS && explicitPort != 80) {
                return "\(formattedHost):\(explicitPort)"
            }
            return formattedHost
        }()
        let wsKey = Self.randomWebSocketKey()

        var lines: [String] = [
            "GET \(requestTarget) HTTP/1.1",
            "Host: \(hostHeader)",
            "Upgrade: websocket",
            "Connection: Upgrade",
            "Sec-WebSocket-Key: \(wsKey)",
            "Sec-WebSocket-Version: 13",
            "User-Agent: Agy-iOS15-WS/1.0"
        ]
        for (k, v) in headers {
            let low = k.lowercased()
            if low == "host" || low == "upgrade" || low == "connection"
                || low == "sec-websocket-key" || low == "sec-websocket-version"
                || low == "sec-websocket-extensions" {
                continue
            }
            lines.append("\(k): \(v)")
        }
        lines.append("")
        lines.append("")
        let handshakeData = Data(lines.joined(separator: "\r\n").utf8)

        task.write(handshakeData, timeout: 25) { [weak self] err in
            guard let self else { return }
            self.ioQueue.async {
                guard self.state == .connecting else { return }
                if let err {
                    self.emitErrorAndCloseLocked(err)
                    return
                }
                self.readNextChunkLocked()
            }
        }
    }

    private func readNextChunkLocked() {
        guard state == .connecting || state == .open, let task = streamTask else { return }
        let readTimeout: TimeInterval = handshakeComplete ? 300 : 20
        task.readData(ofMinLength: 1, maxLength: 65536, timeout: readTimeout) { [weak self] data, atEOF, err in
            guard let self else { return }
            self.ioQueue.async {
                guard self.state == .connecting || self.state == .open else { return }

                if let data, !data.isEmpty {
                    self.readBuffer.append(data)
                    if !self.handshakeComplete {
                        if !self.tryParseHandshakeLocked() {
                            return
                        }
                    }
                    if self.handshakeComplete {
                        if !self.drainFramesLocked() {
                            return
                        }
                    }
                }

                if let err {
                    let ns = err as NSError
                    // 纯 300s 读超时但连接未 EOF 时不误杀，直接续读
                    if self.handshakeComplete && !atEOF && ns.domain == NSURLErrorDomain && ns.code == NSURLErrorTimedOut {
                        self.readNextChunkLocked()
                        return
                    }
                    self.emitErrorAndCloseLocked(err)
                    return
                }

                if atEOF {
                    let code = self.lastCloseCode ?? 1006
                    let reason = self.lastCloseReason
                    let eofErr = NSError(
                        domain: "AgyRawWS",
                        code: code,
                        userInfo: [NSLocalizedDescriptionKey: reason ?? "对端已关闭连接 (EOF)"]
                    )
                    self.emitErrorAndCloseLocked(eofErr)
                    return
                }

                self.readNextChunkLocked()
            }
        }
    }

    /// 返回 false 表示握手失败且已终止连接；返回 true 表示等待更多字节或握手已完成
    private func tryParseHandshakeLocked() -> Bool {
        let delimiter = Data([0x0D, 0x0A, 0x0D, 0x0A]) // \r\n\r\n
        guard let range = readBuffer.range(of: delimiter) else {
            if readBuffer.count > 32768 {
                emitErrorAndCloseLocked(NSError(domain: "AgyRawWS", code: -1011, userInfo: [NSLocalizedDescriptionKey: "WebSocket 握手响应头过大"]))
                return false
            }
            return true
        }

        let headerData = readBuffer.subdata(in: readBuffer.startIndex..<range.lowerBound)
        readBuffer.removeSubrange(readBuffer.startIndex..<range.upperBound)

        guard let headerStr = String(data: headerData, encoding: .utf8) ?? String(data: headerData, encoding: .ascii) else {
            emitErrorAndCloseLocked(NSError(domain: "AgyRawWS", code: -1011, userInfo: [NSLocalizedDescriptionKey: "无法解析握手响应头"]))
            return false
        }

        let firstLine = headerStr.components(separatedBy: "\r\n").first ?? ""
        let parts = firstLine.split(separator: " ")
        let statusCode = parts.count >= 2 ? Int(parts[1]) : nil

        guard let code = statusCode else {
            emitErrorAndCloseLocked(NSError(domain: "AgyRawWS", code: -1011, userInfo: [NSLocalizedDescriptionKey: "无效 HTTP 响应：\(firstLine)"]))
            return false
        }

        onHTTPStatus?(code)
        guard code == 101 else {
            emitErrorAndCloseLocked(NSError(
                domain: "AgyRawWS",
                code: code,
                userInfo: [NSLocalizedDescriptionKey: "WebSocket 握手被拒（HTTP \(code)）"]
            ))
            return false
        }

        handshakeComplete = true
        state = .open
        onOpen?()
        return true
    }

    // MARK: - RFC 6455 帧解码状态机（零压缩、支持任意分片/粘包/64位长度/自动回 Pong）

    private func drainFramesLocked() -> Bool {
        while true {
            let count = readBuffer.count
            guard count >= 2 else { return true }

            let b0 = readBuffer[readBuffer.startIndex]
            let b1 = readBuffer[readBuffer.startIndex + 1]
            let fin = (b0 & 0x80) != 0
            let rsv = (b0 & 0x70)
            let opcode = b0 & 0x0F
            let masked = (b1 & 0x80) != 0
            var payloadLen = UInt64(b1 & 0x7F)
            var cursor = 2

            if rsv != 0 {
                emitErrorAndCloseLocked(NSError(domain: "AgyRawWS", code: 1002, userInfo: [NSLocalizedDescriptionKey: "收到未协商扩展标志帧 (RSV=\(rsv >> 4))"]))
                return false
            }

            if payloadLen == 126 {
                guard count >= cursor + 2 else { return true }
                let hi = UInt64(readBuffer[readBuffer.startIndex + cursor])
                let lo = UInt64(readBuffer[readBuffer.startIndex + cursor + 1])
                payloadLen = (hi << 8) | lo
                cursor += 2
            } else if payloadLen == 127 {
                guard count >= cursor + 8 else { return true }
                var v: UInt64 = 0
                for i in 0..<8 {
                    v = (v << 8) | UInt64(readBuffer[readBuffer.startIndex + cursor + i])
                }
                payloadLen = v
                cursor += 8
            }

            if payloadLen > UInt64(maxMessageSize) {
                emitErrorAndCloseLocked(NSError(domain: "AgyRawWS", code: 1009, userInfo: [NSLocalizedDescriptionKey: "单帧长度超限 (\(payloadLen) bytes)"]))
                return false
            }

            var maskKey: [UInt8] = []
            if masked {
                guard count >= cursor + 4 else { return true }
                maskKey = [
                    readBuffer[readBuffer.startIndex + cursor],
                    readBuffer[readBuffer.startIndex + cursor + 1],
                    readBuffer[readBuffer.startIndex + cursor + 2],
                    readBuffer[readBuffer.startIndex + cursor + 3]
                ]
                cursor += 4
            }

            let totalFrameBytes = cursor + Int(payloadLen)
            guard count >= totalFrameBytes else { return true }

            var payload = readBuffer.subdata(in: (readBuffer.startIndex + cursor)..<(readBuffer.startIndex + totalFrameBytes))
            readBuffer.removeSubrange(readBuffer.startIndex..<(readBuffer.startIndex + totalFrameBytes))
            if readBuffer.isEmpty && readBuffer.capacity > 262_144 {
                readBuffer = Data()
            }

            if masked && !payload.isEmpty {
                payload.withUnsafeMutableBytes { buf in
                    guard let ptr = buf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                    for i in 0..<buf.count {
                        ptr[i] ^= maskKey[i & 3]
                    }
                }
            }

            // 控制帧 (0x8...0xF) 允许穿插在分片数据帧中间
            switch opcode {
            case 0x8: // Close
                var closeCode = 1005
                var reasonText: String? = nil
                if payload.count >= 2 {
                    closeCode = (Int(payload[payload.startIndex]) << 8) | Int(payload[payload.startIndex + 1])
                    if payload.count > 2 {
                        let rData = payload.subdata(in: (payload.startIndex + 2)..<payload.endIndex)
                        reasonText = String(data: rData, encoding: .utf8)
                    }
                }
                setMetaClosed(code: closeCode, reason: reasonText)
                onClose?(closeCode, reasonText)
                let closeErr = NSError(
                    domain: "AgyRawWS",
                    code: closeCode,
                    userInfo: [NSLocalizedDescriptionKey: reasonText?.isEmpty == false ? reasonText! : "对端关闭 (\(closeCode))"]
                )
                emitErrorAndCloseLocked(closeErr)
                return false

            case 0x9: // Ping -> 立即自动回 Pong
                let pongFrame = Self.encodeClientFrame(opcode: 0xA, payload: payload)
                enqueueWriteLocked(pongFrame, droppable: false, completion: nil)

            case 0xA: // Pong
                let cbs = pendingPingCallbacks
                pendingPingCallbacks.removeAll()
                for cb in cbs { cb(nil) }

            case 0x1, 0x2: // Text / Binary
                if fin {
                    deliverDataMessage(opcode: opcode, data: payload)
                } else {
                    fragmentedOpcode = opcode
                    fragmentedPayload = payload
                }

            case 0x0: // Continuation
                if fragmentedOpcode != 0 {
                    if fragmentedPayload.count + payload.count > maxMessageSize {
                        emitErrorAndCloseLocked(NSError(domain: "AgyRawWS", code: 1009, userInfo: [NSLocalizedDescriptionKey: "分片消息体积超限"]))
                        return false
                    }
                    fragmentedPayload.append(payload)
                    if fin {
                        let op = fragmentedOpcode
                        let full = fragmentedPayload
                        fragmentedOpcode = 0
                        fragmentedPayload = Data()
                        deliverDataMessage(opcode: op, data: full)
                    }
                }

            default:
                break
            }
        }
    }

    private func deliverDataMessage(opcode: UInt8, data: Data) {
        if opcode == 0x1 {
            if let str = String(data: data, encoding: .utf8) {
                onTextMessage?(str)
            }
        } else if opcode == 0x2 {
            onBinaryMessage?(data)
        }
    }

    // MARK: - 串行掩码写队列

    private func enqueueWrite(_ frameData: Data, droppable: Bool, completion: ((Error?) -> Void)?) {
        ioQueue.async { [weak self] in
            self?.enqueueWriteLocked(frameData, droppable: droppable, completion: completion)
        }
    }

    private func enqueueWriteLocked(_ frameData: Data, droppable: Bool, completion: ((Error?) -> Void)?) {
        guard state == .open, streamTask != nil else {
            completion?(NSError(domain: "AgyRawWS", code: -1005, userInfo: [NSLocalizedDescriptionKey: "WebSocket 已关闭"]))
            return
        }
        if droppable && writeQueue.count >= maxPendingWrites {
            // 仅对高频音频帧启用背压丢弃，控制帧/Pong 永远不丢
            completion?(nil)
            return
        }
        writeQueue.append((frameData, completion))
        pumpWriteQueueLocked()
    }

    private func pumpWriteQueueLocked() {
        guard !isWriting, state == .open, let task = streamTask, !writeQueue.isEmpty else { return }
        isWriting = true
        let next = writeQueue.removeFirst()
        task.write(next.data, timeout: 30) { [weak self] err in
            guard let self else { return }
            self.ioQueue.async {
                self.isWriting = false
                next.completion?(err)
                if let err {
                    if self.state == .open {
                        self.emitErrorAndCloseLocked(err)
                    }
                    return
                }
                self.pumpWriteQueueLocked()
            }
        }
    }

    // MARK: - 清理与编码辅助

    private func setMetaClosed(code: Int?, reason: String?) {
        metaLock.lock()
        _isOpenOrConnecting = false
        if let code { _lastCloseCode = code }
        if let reason, !reason.isEmpty { _lastCloseReason = reason }
        metaLock.unlock()
    }

    private func failPendingPingsLocked(_ err: Error) {
        let cbs = pendingPingCallbacks
        pendingPingCallbacks.removeAll()
        for cb in cbs { cb(err) }
    }

    private func emitErrorAndCloseLocked(_ err: Error) {
        guard state != .closed else { return }
        let wasClosing = (state == .closing)
        setMetaClosed(code: nil, reason: nil)
        failPendingPingsLocked(err)
        let pendingWrites = writeQueue
        writeQueue.removeAll()
        for item in pendingWrites { item.completion?(err) }
        teardownLocked()
        if !wasClosing {
            onError?(err)
        }
    }

    private func teardownLocked() {
        state = .closed
        setMetaClosed(code: nil, reason: nil)
        streamTask?.closeRead()
        streamTask?.closeWrite()
        streamTask?.cancel()
        streamTask = nil
        session?.invalidateAndCancel()
        session = nil
        readBuffer.removeAll(keepingCapacity: false)
        fragmentedPayload.removeAll(keepingCapacity: false)
        writeQueue.removeAll(keepingCapacity: false)
    }

    private static func randomWebSocketKey() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess {
            for i in 0..<bytes.count { bytes[i] = UInt8.random(in: 0...255) }
        }
        return Data(bytes).base64EncodedString()
    }

    static func encodeClientFrame(opcode: UInt8, payload: Data) -> Data {
        let len = payload.count
        var headerLen = 2 + 4
        if len >= 65536 {
            headerLen += 8
        } else if len >= 126 {
            headerLen += 2
        }

        var out = Data(capacity: headerLen + len)
        out.append(0x80 | (opcode & 0x0F)) // FIN = 1, RSV = 0
        if len < 126 {
            out.append(0x80 | UInt8(len))
        } else if len < 65536 {
            out.append(0x80 | 126)
            out.append(UInt8((len >> 8) & 0xFF))
            out.append(UInt8(len & 0xFF))
        } else {
            out.append(0x80 | 127)
            let u64 = UInt64(len)
            for shift in stride(from: 56, through: 0, by: -8) {
                out.append(UInt8((u64 >> shift) & 0xFF))
            }
        }

        let r = UInt32.random(in: UInt32.min...UInt32.max)
        let m0 = UInt8((r >> 24) & 0xFF)
        let m1 = UInt8((r >> 16) & 0xFF)
        let m2 = UInt8((r >> 8) & 0xFF)
        let m3 = UInt8(r & 0xFF)
        out.append(contentsOf: [m0, m1, m2, m3])

        if len > 0 {
            let mask: [UInt8] = [m0, m1, m2, m3]
            var masked = [UInt8](repeating: 0, count: len)
            payload.withUnsafeBytes { src in
                guard let ptr = src.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                for i in 0..<len {
                    masked[i] = ptr[i] ^ mask[i & 3]
                }
            }
            out.append(contentsOf: masked)
        }
        return out
    }
}
