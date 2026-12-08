//
//  RFBConnection.swift
//  XLinkRemote
//
//  TCP transport, handshake, and the client message loop.
//
//  ============================ WHY Network.framework =======================
//  NWConnection was chosen over CFStream because:
//    * CFStream in Swift means CFReadStreamCreateWithBytes... plus
//      UnsafeMutablePointer<Unmanaged<CFReadStream>> bookkeeping and
//      CFStreamClientContext C callbacks. It is all bridge-cast territory, and
//      bridge-cast mistakes are exactly the kind I cannot catch without a
//      compiler.
//    * NWConnection takes a plain closure and hands back plain `Data`.
//    * NWConnection reports per-connection state transitions (waiting / ready /
//      failed) carrying the underlying POSIX error code, which turns into a
//      useful Chinese message instead of "connection closed".
//  Tradeoff: NWConnection is iOS 12+, far below our iOS 17 floor, so
//  availability is not a concern.
//
//  ============================ CONCURRENCY MODEL ===========================
//  Deliberately boring. ONE serial DispatchQueue owns all connection state
//  (`stateQueue`). NWConnection is started on that queue, so its callbacks
//  arrive there and there are no locks around the parser. No async/await
//  anywhere: mixing await with NWConnection's completion closures invites
//  actor-isolation errors that I cannot compile-check here.
//
//  Receive is event-driven, not "read exactly N bytes recursively: every chunk
//  is appended and `pump()` parses as many complete units as it can. All
//  parsing reads through a cursor into the receive buffer and only consumes
//  when a unit is complete, so a partial message leaves the stream untouched.
//
//  ============================ WHAT THE SERVER DOES ========================
//  Verified by reading qdesk/rfb/rfb_server.cpp, not assumed from the spec:
//    * Server speaks first: "RFB 003.008\n".
//    * It offers exactly ONE security type: 2 (VNC Auth). Type 1 (None) is NOT
//      offered, so a client implementing only None can never connect.
//    * On failure it sends SecurityResult=1 and, for 3.8, a reason string.
//    * Tight is only used when we negotiated 4-byte pixels with all three
//      channel maxima at 255 -- hence the explicit SetPixelFormat.
//    * Each FramebufferUpdateRequest gets exactly one FramebufferUpdate, which
//      may contain zero rects.
//    * Update pacing is one update per request; the server's fps limiter sleeps
//      between requests, so pipelining requests would build a backlog.
//

import Foundation
import Network
import CoreGraphics

// MARK: - Connection state

enum RFBConnectionState: Equatable {
    case idle
    case connecting
    case handshaking(String)     // human-readable progress for the UI
    case authenticating
    case connected
    case failed(String)

    var label: String {
        switch self {
        case .idle: return "未连接"
        case .connecting: return "正在连接…"
        case .handshaking(let what): return "握手：\(what)"
        case .authenticating: return "正在认证…"
        case .connected: return "已连接"
        case .failed(let m): return "失败：\(m)"
        }
    }
}

// MARK: - Statistics snapshot

/// One second's worth of session telemetry, handed to the UI as a value.
///
/// ============================ WHY A PLAIN STRUCT ==========================
/// The connection object owns all of its mutable state on `stateQueue`. If the
/// settings panel read `framesReceived` / `bytesReceived` directly it would be
/// reading them off the network queue, which is a data race even for an Int
/// (and an outright crash for `Double` on 32-bit-aware paths). So the queue
/// produces an immutable snapshot and the only channel to the UI is the
/// `onStats` callback, which is always invoked on the main queue.
///
/// Every field has a default value, which gives this struct both a memberwise
/// initializer and a no-argument `RFBStats()`. That matters at the call site:
/// the counters are filled in one at a time on the network queue, and taking a
/// zeroed value first keeps the accumulation code linear and reviewable.
///
/// `Equatable` is wanted rather than required: it lets a future observer use
/// `.onChange(of: stats)` and skip redraws when nothing moved. Conformance is
/// synthesised -- every stored property is a `Double`, `Int` or `String`. The
/// settings panel does NOT rely on it: it just renders whatever snapshot the
/// last `onStats` handed over.
struct RFBStats: Equatable {
    /// Frames delivered to the UI during the elapsed second.
    var framesPerSecond: Double = 0
    /// Inbound throughput for the same window, in kilobits per second. This is
    /// the wire rate, not the decoded size: what a user cares about is how much
    /// of the Wi-Fi link the remote desktop is eating.
    var kilobitsPerSecond: Double = 0
    /// Round trip of the most recent FramebufferUpdateRequest -> FramebufferUpdate.
    var latencyMs: Double = 0
    /// Time from "the update header was parsed" to "a composited frame was
    /// handed to the UI" for the most recent update, in milliseconds. This is
    /// decode + blit + CGImage creation, i.e. everything after the bytes have
    /// arrived. It is what a user means by "the picture feels slow" when the
    /// network is fine.
    var frameLatencyMs: Double = 0
    /// Which RFB encoding the most recent rect used: "Tight" or "Raw". We only
    /// ever advertise those two, and the server picks per rect, so reporting
    /// what actually arrived is more honest than echoing our SetEncodings.
    var encodingLabel: String = "Raw"
    /// Monotonic counter since the session started.
    var framesReceived: Int = 0
    /// Monotonic byte counter since the session started (all inbound bytes, not
    /// only frame payloads: handshake and clipboard traffic are included, which
    /// is what makes the number match what a network monitor shows).
    var bytesReceived: Int = 0
    var framebufferWidth: Int = 0
    var framebufferHeight: Int = 0
}

// MARK: - Parsing phases

/// Where the parser expects to be in the server's byte stream.
private enum ParsePhase {
    case version
    case securityTypeCount
    case securityTypes(count: Int)
    case challenge               // 16-byte DES challenge
    case securityResult          // 4-byte pass/fail after we answer
    case serverInitFixed
    case serverInitName(length: Int)
    case messageType
    case updateHeader            // pad + number-of-rectangles
    case rectHeader(remaining: Int)
    case rectPayload(header: RFBRectHeader, remaining: Int)
    case cutTextHeader
    case cutTextBody(length: Int)
}

// MARK: - Connection

final class RFBConnection {

    struct Configuration {
        var host: String
        var port: UInt16
        var password: String
    }

    // MARK: Callbacks (all delivered on the main queue)

    var onStateChange: ((RFBConnectionState) -> Void)?
    var onFrame: ((CGImage) -> Void)?
    var onClipboard: ((String) -> Void)?
    var onDesktopSize: ((Int, Int) -> Void)?
    var onLog: ((String) -> Void)?
    /// Session telemetry, emitted at most about once per second. Always called
    /// on the main queue with a fully-formed value -- see `RFBStats`.
    var onStats: ((RFBStats) -> Void)?

    // MARK: Observable state

    private(set) var state: RFBConnectionState = .idle {
        didSet {
            let snapshot = state
            DispatchQueue.main.async { [weak self] in
                self?.onStateChange?(snapshot)
            }
        }
    }

    private(set) var desktopWidth = 0
    private(set) var desktopHeight = 0

    // MARK: Transport

    private let stateQueue = DispatchQueue(label: "com.example.xlinkremote.rfb",
                                          qos: .userInitiated)
    private var connection: NWConnection?
    private var config: Configuration?

    /// Receive buffer plus the read cursor. Bytes before `cursor` are consumed.
    private var rxBuffer = Data()
    private var cursor = 0

    private var phase: ParsePhase = .version
    private var framebuffer: RFBFramebuffer?

    /// True between sending a FramebufferUpdateRequest and receiving its reply.
    private var awaitingUpdate = false
    private var isStopping = false
    private var isClosed = false

    private var framesReceived = 0
    private var bytesReceived = 0

    // MARK: Statistics (stateQueue only)

    /// When the outstanding `FramebufferUpdateRequest` was sent, if one is out.
    ///
    /// A single optional is sufficient because `awaitingUpdate` already enforces
    /// one request in flight: the parser only clears that flag when it has the
    /// reply whose header it is about to read, so a second request can never be
    /// in flight while this is set.
    private var pendingRequestDate: Date?

    /// Start of the current one-second accounting window.
    private var statsWindowStart = Date()
    /// Frames delivered inside the current window (not the session total).
    private var statsWindowFrames = 0
    /// Bytes received inside the current window (not the session total).
    private var statsWindowBytes = 0
    /// Round trip of the last completed request/reply, kept until the next one so
    /// a second that happens to contain no reply still reports the last value
    /// instead of dropping to zero.
    private var lastLatencyMs: Double = 0
    /// When the update body started arriving, used for `frameLatencyMs`.
    private var updateStartDate: Date?
    private var lastFrameLatencyMs: Double = 0
    /// "Tight" or "Raw", latched from the last decoded rect.
    private var lastEncodingLabel = "Raw"

    // MARK: Lifecycle

    func connect(_ configuration: Configuration) {
        stateQueue.async { [weak self] in
            guard let self = self else { return }
            self.closeTransport()
            self.config = configuration
            self.rxBuffer = Data()
            self.cursor = 0
            self.phase = .version
            self.awaitingUpdate = false
            self.isStopping = false
            self.isClosed = false
            self.framesReceived = 0
            self.bytesReceived = 0
            // Statistics start clean on every session: a rate carried over from
            // the previous connection would show a phantom first second.
            self.pendingRequestDate = nil
            self.statsWindowStart = Date()
            self.statsWindowFrames = 0
            self.statsWindowBytes = 0
            self.lastLatencyMs = 0
            self.updateStartDate = nil
            self.lastFrameLatencyMs = 0
            self.lastEncodingLabel = "Raw"
            self.framebuffer = nil
            self.desktopWidth = 0
            self.desktopHeight = 0
            self.state = .connecting

            guard let port = NWEndpoint.Port(rawValue: configuration.port) else {
                self.state = .failed("端口号无效：\(configuration.port)")
                return
            }

            let parameters = NWParameters.tcp
            if let tcp = parameters.defaultProtocolStack.internetProtocol
                as? NWProtocolTCP.Options {
                // Cursor drags are many tiny writes; Nagle coalescing adds
                // visible lag to pointer movement.
                tcp.noDelay = true
                tcp.connectionTimeout = 10
            }

            let connection = NWConnection(host: NWEndpoint.Host(configuration.host),
                                          port: port,
                                          using: parameters)
            self.connection = connection
            connection.stateUpdateHandler = { [weak self] newState in
                guard let self = self else { return }
                self.stateQueue.async { self.handleTransportState(newState) }
            }
            connection.start(queue: self.stateQueue)
        }
    }

    func disconnect() {
        stateQueue.async { [weak self] in
            guard let self = self else { return }
            self.isStopping = true
            self.closeTransport()
            self.isClosed = true
            self.pendingRequestDate = nil
            self.state = .idle
        }
    }

    // MARK: Transport state

    private func handleTransportState(_ newState: NWConnection.State) {
        switch newState {
        case .setup, .preparing:
            // `.preparing` is the SDK 26 state between `.setup` and `.ready`
            // (DNS/route resolution in progress). Nothing to report: the UI is
            // already showing "connecting", and failing here would race the
            // real outcome.
            break
        case .waiting(let error):
            // "waiting" almost always means no route to the host. Reporting and
            // closing beats letting NWConnection retry forever while the UI
            // sits on "connecting" with no explanation.
            let detail = Self.describe(error)
            if !isStopping {
                self.state = .failed(detail)
            }
            log("传输层等待：\(detail)")
            closeTransport()
            isClosed = true
        case .ready:
            log("TCP 已连接，等待服务端版本横幅")
            state = .handshaking("等待服务端版本")
            startReceiving()
        case .failed(let error):
            let detail = Self.describe(error)
            if !isStopping {
                self.state = .failed(detail)
            }
            log("传输层失败：\(detail)")
            closeTransport()
            isClosed = true
        case .cancelled:
            break
        @unknown default:
            log("传输层未知状态")
        }
    }

    /// Turn a POSIX/Network error into something a person can act on. Showing
    /// `POSIXErrorCode(rawValue: 61)` would waste the user's evening.
    private static func describe(_ error: NWError) -> String {
        switch error {
        case .posix(let code):
            switch code {
            case .ECONNREFUSED:
                return "连接被拒绝：服务端没在监听这个端口，或防火墙拦了"
            case .EHOSTUNREACH, .ENETUNREACH:
                return "网络不可达：iPad 和服务端不在同一个局域网？"
            case .ETIMEDOUT:
                return "连接超时：IP 或端口不对，或服务端没启动"
            case .ECONNRESET, .EPIPE:
                return "连接被对方重置：服务端关了会话，或被新客户端顶替"
            case .EADDRNOTAVAIL:
                return "地址不可用：本机没有这个网段"
            default:
                return "网络错误 \(code.rawValue)"
            }
        case .dns(let code):
            return "域名解析失败（\(code)）"
        case .tls(let status):
            return "TLS 错误 \(status)（本客户端不使用 TLS）"
        // `NWError.wifiAware` (iOS 26+, the Wi-Fi Aware / NAN peer-to-peer radio)
        // is deliberately NOT matched here. This file deploys to iOS 17, and
        // naming a case that is newer than the deployment target is an
        // availability error, not a warning — it would turn a cosmetic
        // exhaustiveness warning into a build failure. `@unknown default` below
        // covers it, and its message is already specific enough to be actionable.
        @unknown default:
            return "网络错误：\(error.localizedDescription)"
        }
    }

    private func closeTransport() {
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        connection = nil
    }

    // MARK: Receiving

    private func startReceiving() {
        guard let connection = connection, !isClosed else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) {
            [weak self] content, _, isComplete, error in
            guard let self = self else { return }
            self.stateQueue.async {
                if let content = content, !content.isEmpty {
                    self.bytesReceived += content.count
                    self.statsWindowBytes += content.count
                    self.rxBuffer.append(content)
                    self.pump()
                    // pump() may have closed us (protocol/decoding failure), or
                    // may have replaced the connection; check before recursing.
                    if self.isClosed { return }
                }

                if let error = error {
                    let detail = Self.describe(error)
                    if !self.isStopping {
                        self.state = .failed(detail)
                    }
                    self.closeTransport()
                    self.isClosed = true
                    return
                }

                if isComplete {
                    if !self.isStopping {
                        self.state = .failed("服务端关闭了连接")
                    }
                    self.closeTransport()
                    self.isClosed = true
                    return
                }

                self.startReceiving()
            }
        }
    }

    // MARK: Sending

    private func send(_ data: Data, label: String) {
        guard let connection = connection else {
            log("发送 \(label) 失败：连接已关闭")
            return
        }
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            guard let error = error, let self = self else { return }
            self.stateQueue.async {
                let detail = Self.describe(error)
                self.log("发送 \(label) 失败：\(detail)")
                if !self.isStopping {
                    self.state = .failed("发送失败：\(detail)")
                }
            }
        })
    }

    // MARK: Buffer access

    /// Bytes available for parsing.
    private var available: Int { return rxBuffer.count - cursor }

    /// Byte at `offset` from the cursor. Caller must have checked `available`.
    private func byte(at offset: Int) -> UInt8 {
        return rxBuffer[rxBuffer.startIndex + cursor + offset]
    }

    private func u16(at offset: Int) -> UInt16 {
        return (UInt16(byte(at: offset)) << 8) | UInt16(byte(at: offset + 1))
    }

    private func u32(at offset: Int) -> UInt32 {
        return (UInt32(byte(at: offset)) << 24)
            | (UInt32(byte(at: offset + 1)) << 16)
            | (UInt32(byte(at: offset + 2)) << 8)
            | UInt32(byte(at: offset + 3))
    }

    private func i32(at offset: Int) -> Int32 {
        return Int32(bitPattern: u32(at: offset))
    }

    /// Consume `count` bytes from the cursor and return a detached copy.
    private func take(_ count: Int) -> Data {
        let start = rxBuffer.startIndex + cursor
        let copy = Data(rxBuffer[start..<(start + count)])
        cursor += count
        compactIfNeeded()
        return copy
    }

    private func skip(_ count: Int) {
        cursor += count
        compactIfNeeded()
    }

    /// Drop consumed bytes so long sessions do not grow the buffer forever.
    /// Only compacts once a meaningful amount is wasted, because `removeFirst`
    /// on every small read is O(n) each time.
    private func compactIfNeeded() {
        guard cursor > 256 * 1024 else { return }
        rxBuffer.removeFirst(cursor)
        cursor = 0
    }

    // MARK: Main parser

    private func pump() {
        // Loop until we run out of complete units. `madeProgress` guards against
        // spinning forever if a branch forgets to advance the cursor or phase.
        var madeProgress = true
        while madeProgress && !isClosed {
            madeProgress = false

            switch phase {
            // ---------------------------------------------------------------- version
            case .version:
                guard available >= RFBProto.versionLength else { return }
                let versionData = take(RFBProto.versionLength)
                let version = String(data: versionData, encoding: .ascii) ?? ""
                log("服务端版本：\(version.trimmingCharacters(in: .whitespacesAndNewlines))")
                guard version.hasPrefix("RFB 003.") else {
                    failProtocol("对端不是 RFB 服务端：期待 \"RFB 003.xxx\"，"
                                 + "实际收到 \(version.debugDescription)。"
                                 + "请确认端口填的是 VNC 端口，而不是这个程序的其他端口。")
                    return
                }
                send(Data(RFBProto.versionString.utf8), label: "版本横幅")
                phase = .securityTypeCount
                madeProgress = true

            // ------------------------------------------------------- security types
            case .securityTypeCount:
                guard available >= 1 else { return }
                let count = Int(byte(at: 0))
                if count == 0 {
                    failProtocol("服务端拒绝了连接，没有提供任何安全类型")
                    return
                }
                skip(1)
                phase = .securityTypes(count: count)
                madeProgress = true

            case .securityTypes(let count):
                guard available >= count else { return }
                var types = [UInt8]()
                for i in 0..<count { types.append(byte(at: i)) }
                skip(count)
                log("服务端支持的安全类型："
                    + types.map { String($0) }.joined(separator: ","))
                guard types.contains(RFBSecurityType.vncAuth.rawValue) else {
                    failProtocol("服务端没有提供 VNC 认证（类型 2），只提供了 "
                                 + types.map { String($0) }.joined(separator: ",")
                                 + "。本客户端只支持 VNC 认证。")
                    return
                }
                var writer = RFBByteWriter()
                writer.u8(RFBSecurityType.vncAuth.rawValue)
                send(writer.data, label: "选择认证方式(2)")
                state = .authenticating
                phase = .challenge
                madeProgress = true

            // ------------------------------------------------------------ challenge
            case .challenge:
                guard available >= 16 else { return }
                let challenge = take(16)
                guard let config = config else {
                    failProtocol("内部错误：连接配置丢失")
                    return
                }
                let response: Data
                do {
                    response = try VNCAuth.response(password: config.password,
                                                    challenge: challenge)
                } catch {
                    failProtocol(Self.message(for: error))
                    return
                }
                send(response, label: "认证应答")
                phase = .securityResult
                madeProgress = true

            // ------------------------------------------------------ security result
            case .securityResult:
                guard available >= 4 else { return }
                let status = u32(at: 0)
                skip(4)
                if status == 0 {
                    log("认证通过")
                    // ClientInit is a single byte and is NOT optional: the server
                    // blocks waiting for it and will never send ServerInit until
                    // it arrives. Sending 1 means "shared", which is what we want
                    // -- a second client must not disconnect whatever else is
                    // attached to the desktop.
                    var initWriter = RFBByteWriter()
                    initWriter.u8(1)
                    send(initWriter.data, label: "ClientInit(shared=1)")
                    phase = .serverInitFixed
                } else {
                    // 3.8 appends a reason string. Read it if it is already here
                    // so the message names the real cause; otherwise fall back to
                    // the most likely one for this server.
                    var reason = ""
                    if available >= 4 {
                        let length = Int(u32(at: 0))
                        if length > 0, length <= 1_048_576, available >= 4 + length {
                            skip(4)
                            reason = String(data: take(length), encoding: .utf8) ?? ""
                        }
                    }
                    let detail = reason.isEmpty
                        ? "口令不对。这个服务端的口令是主机界面上显示的 6 位连接码，"
                          + "不是 Windows 登录密码。"
                        : "\(reason)（口令是主机界面上的 6 位连接码）"
                    failProtocol(detail)
                    return
                }
                madeProgress = true

            // --------------------------------------------------------- server init
            case .serverInitFixed:
                guard available >= 24 else { return }
                let width = Int(u16(at: 0))
                let height = Int(u16(at: 2))
                let formatBytes = [UInt8](rxBuffer[
                    (rxBuffer.startIndex + cursor + 4)..<(rxBuffer.startIndex + cursor + 20)])
                let nameLength = Int(u32(at: 20))
                skip(24)

                guard width > 0, height > 0, width <= 16384, height <= 16384 else {
                    failProtocol("服务端报告的画面尺寸不合理：\(width)x\(height)")
                    return
                }
                desktopWidth = width
                desktopHeight = height
                if let format = RFBPixelFormat.deserialize(formatBytes) {
                    log("服务端像素格式：\(format.bitsPerPixel)bpp depth=\(format.depth) "
                        + "max=(\(format.redMax),\(format.greenMax),\(format.blueMax)) "
                        + "shift=(\(format.redShift),\(format.greenShift),\(format.blueShift))")
                }
                framebuffer = RFBFramebuffer(width: width, height: height)
                log("远程桌面尺寸：\(width)x\(height)")

                let announcedWidth = width
                let announcedHeight = height
                DispatchQueue.main.async { [weak self] in
                    self?.onDesktopSize?(announcedWidth, announcedHeight)
                }

                phase = .serverInitName(length: nameLength)
                madeProgress = true

            case .serverInitName(let length):
                // Cap the name so a corrupt length cannot park us waiting for
                // gigabytes. 1 MiB is far above any real desktop name.
                guard length <= 1_048_576 else {
                    failProtocol("服务端桌面名长度异常：\(length) 字节")
                    return
                }
                guard available >= length else { return }
                if length > 0 {
                    let nameData = take(length)
                    let name = String(data: nameData, encoding: .utf8)
                        ?? String(data: nameData, encoding: .isoLatin1)
                        ?? "<无法解码>"
                    log("桌面名：\(name)")
                }

                // Handshake complete. Send the three messages that decide
                // whether this session is actually usable, in the order real
                // clients use: pixel format, encodings, first full update.
                sendSetPixelFormat()
                sendSetEncodings()
                requestUpdate(incremental: false)
                state = .connected
                phase = .messageType
                madeProgress = true

            // ------------------------------------------------------- message types
            case .messageType:
                guard available >= 1 else { return }
                let typeByte = byte(at: 0)
                skip(1)
                switch typeByte {
                case RFBServerMessageType.framebufferUpdate.rawValue:
                    phase = .updateHeader
                    madeProgress = true
                case RFBServerMessageType.bell.rawValue:
                    log("服务端响铃")
                    madeProgress = true
                case RFBServerMessageType.serverCutText.rawValue:
                    phase = .cutTextHeader
                    madeProgress = true
                case RFBServerMessageType.setColourMapEntries.rawValue:
                    // Only legal for non-true-colour formats. We always request
                    // true colour, so this means the server ignored our
                    // SetPixelFormat. Unrecoverable; say so plainly instead of
                    // guessing at the length and desynchronising.
                    failProtocol("服务端发来了调色板消息（SetColourMapEntries），"
                                 + "说明它没有接受我们的真彩色像素格式。"
                                 + "这通常意味着不支持 32bpp 真彩色。")
                    return
                default:
                    failProtocol(String(format: "未知的服务端消息类型 %u（0x%02X）",
                                        typeByte, typeByte))
                    return
                }

            // ----------------------------------------------------- update header
            case .updateHeader:
                guard available >= 3 else { return }
                // ---- latency sample -------------------------------------
                // This is the earliest point at which a reply is unambiguously
                // identified: the 1-byte message type has already been consumed
                // by `.messageType`, and these 3 bytes are the pad plus rect
                // count that only a FramebufferUpdate carries. Measuring here
                // rather than after the rects keeps the number a network round
                // trip instead of a round trip plus decode time.
                if let requested = pendingRequestDate {
                    lastLatencyMs = Date().timeIntervalSince(requested) * 1000.0
                    if lastLatencyMs < 0 { lastLatencyMs = 0 }
                    pendingRequestDate = nil
                }
                let rectCount = Int(u16(at: 1))
                skip(3)
                // A static desktop answers with zero rects and therefore emits
                // no frame; ticking here keeps fps/bandwidth/latency advancing
                // at ~1 Hz even when nothing is being drawn.
                publishStatsIfDue()
                if rectCount == 0 {
                    // Legal "nothing changed". Ask again immediately so the
                    // request/reply loop keeps its cadence.
                    awaitingUpdate = false
                    updateStartDate = nil
                    requestUpdate(incremental: true)
                    phase = .messageType
                } else {
                    // Body of a non-empty update: start the frame-latency clock.
                    updateStartDate = Date()
                    phase = .rectHeader(remaining: rectCount)
                }
                madeProgress = true

            case .rectHeader(let remaining):
                guard available >= 12 else { return }
                let header = RFBRectHeader(
                    x: Int(u16(at: 0)),
                    y: Int(u16(at: 2)),
                    width: Int(u16(at: 4)),
                    height: Int(u16(at: 6)),
                    encoding: i32(at: 8))
                skip(12)
                phase = .rectPayload(header: header, remaining: remaining)
                madeProgress = true

            case .rectPayload(let header, let remaining):
                if header.encoding == RFBEncoding.desktopSize {
                    // Pseudo-rect: no payload, just a size change. This server
                    // only sends it in reply to a client SetDesktopSize, which we
                    // never send; handled anyway so a size change cannot desync.
                    log("服务端把画面尺寸改为 \(header.width)x\(header.height)")
                    framebuffer?.resize(width: header.width, height: header.height)
                    desktopWidth = header.width
                    desktopHeight = header.height
                    advanceRect(remaining: remaining)
                    madeProgress = true
                    break
                }

                switch header.encoding {
                case RFBEncoding.raw:
                    lastEncodingLabel = "Raw"
                    let needed = header.width * header.height * 4
                    guard available >= needed else { return }
                    guard let framebuffer = framebuffer else {
                        failProtocol("内部错误：画面缓冲不存在")
                        return
                    }
                    let payload = take(needed)
                    do {
                        try payload.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                            guard let base = raw.baseAddress?
                                .assumingMemoryBound(to: UInt8.self) else { return }
                            try framebuffer.blitBGRA(base,
                                                     rectX: header.x, rectY: header.y,
                                                     rectW: header.width,
                                                     rectH: header.height)
                        }
                    } catch {
                        failProtocol(Self.message(for: error))
                        return
                    }
                    advanceRect(remaining: remaining)
                    madeProgress = true

                case RFBEncoding.tight:
                    lastEncodingLabel = "Tight"
                    guard let framebuffer = framebuffer else {
                        failProtocol("内部错误：画面缓冲不存在")
                        return
                    }
                    // Returns the number of bytes consumed, or nil when the tile
                    // is not fully buffered yet.
                    let result: TightTileResult
                    do {
                        result = try decodeTightTile(header: header,
                                                     framebuffer: framebuffer)
                    } catch {
                        failProtocol(Self.message(for: error))
                        return
                    }
                    switch result {
                    case .incomplete:
                        return           // wait for more bytes
                    case .consumed(let bytes):
                        skip(bytes)
                        advanceRect(remaining: remaining)
                        madeProgress = true
                    }

                default:
                    failProtocol(String(format: "服务端用了本客户端不支持的编码 %d"
                                        + "（只实现了 Raw=0 / Tight=7）", header.encoding))
                    return
                }

            // ---------------------------------------------------------- cut text
            case .cutTextHeader:
                guard available >= 7 else { return }
                let length = Int(u32(at: 3))
                skip(7)
                guard length >= 0, length <= 4 * 1_048_576 else {
                    failProtocol("服务端剪贴板数据长度异常：\(length) 字节")
                    return
                }
                phase = .cutTextBody(length: length)
                madeProgress = true

            case .cutTextBody(let length):
                guard available >= length else { return }
                let payload = take(length)
                deliverClipboard(payload)
                phase = .messageType
                madeProgress = true
            }
        }
    }

    /// Called after a rect is fully handled. Emits the frame and requests the
    /// next update when the last rect of an update has been consumed.
    private func advanceRect(remaining: Int) {
        let left = remaining - 1
        if left > 0 {
            phase = .rectHeader(remaining: left)
            return
        }
        awaitingUpdate = false
        publishFrame()
        requestUpdate(incremental: true)
        phase = .messageType
    }

    // MARK: Tight tile decoding

    private enum TightTileResult {
        case incomplete
        case consumed(Int)
    }

    /// Decode one Tight rect starting at the cursor.
    ///
    /// Non-destructive: every read is bounds-checked against `available` and the
    /// caller only advances the cursor once a whole tile is present. That is why
    /// this returns a byte count instead of taking from the buffer itself.
    private func decodeTightTile(header: RFBRectHeader,
                                 framebuffer: RFBFramebuffer) throws -> TightTileResult {
        let tileWidth = header.width
        let tileHeight = header.height
        guard tileWidth > 0, tileHeight > 0 else { return .consumed(0) }
        guard available >= 1 else { return .incomplete }

        let control = byte(at: 0)
        let subencoding = (control >> 4) & 0x0F

        // ---- fill: 3 raw bytes, never compressed --------------------------
        if subencoding == 0x08 {
            guard available >= 4 else { return .incomplete }
            let red = byte(at: 1)
            let green = byte(at: 2)
            let blue = byte(at: 3)
            try framebuffer.fill(rectX: header.x, rectY: header.y,
                                 rectW: tileWidth, rectH: tileHeight,
                                 r: red, g: green, b: blue)
            return .consumed(4)
        }

        // ---- copy (0x0) or explicit filter (0x4) ---------------------------
        guard subencoding == 0x00 || subencoding == 0x04 else {
            throw RFBDecodeError.unsupportedSubencoding(subencoding)
        }

        var offset = 1
        var numColors = 0
        var palette = [UInt8]()

        if subencoding == 0x04 {
            guard available >= offset + 2 else { return .incomplete }
            let filterID = byte(at: offset)
            offset += 1
            guard filterID == 0x01 else {
                throw RFBDecodeError.unsupportedFilter(filterID)
            }
            numColors = Int(byte(at: offset)) + 1
            offset += 1
            guard available >= offset + numColors * 3 else { return .incomplete }
            for i in 0..<(numColors * 3) {
                palette.append(byte(at: offset + i))
            }
            offset += numColors * 3
        }

        // Expected uncompressed size -- this is what makes the "no length
        // prefix when < 12 bytes" rule decodeable at all.
        let expected: Int
        if subencoding == 0x00 {
            expected = tileWidth * tileHeight * 3
        } else if numColors <= 2 {
            expected = ((tileWidth + 7) / 8) * tileHeight
        } else {
            expected = tileWidth * tileHeight
        }

        let section: [UInt8]
        switch try readFilteredSection(from: offset, expected: expected) {
        case .incomplete:
            return .incomplete
        case .ok(let bytes, let consumed):
            section = bytes
            offset += consumed
        }

        // ---- expand -------------------------------------------------------
        if subencoding == 0x00 {
            try framebuffer.blitRGB(section,
                                    rectX: header.x, rectY: header.y,
                                    rectW: tileWidth, rectH: tileHeight)
        } else if numColors <= 2 {
            try expandPackedPalette(section, width: tileWidth, height: tileHeight,
                                    palette: palette, numColors: numColors,
                                    framebuffer: framebuffer, header: header)
        } else {
            try expandIndexedPalette(section, width: tileWidth, height: tileHeight,
                                     palette: palette, numColors: numColors,
                                     framebuffer: framebuffer, header: header)
        }
        return .consumed(offset)
    }

    private enum SectionResult {
        case incomplete
        case ok(bytes: [UInt8], consumed: Int)
    }

    /// Read a Tight "filtered" section: inline when the uncompressed size is
    /// under 12 bytes, otherwise a compact length plus a complete zlib stream.
    ///
    /// The threshold comes straight from the server's encoder (kMinToCompress
    /// in rfb_tight.cpp). It is not in the RFB spec, and guessing it wrong
    /// desynchronises the entire byte stream.
    private func readFilteredSection(from offset: Int, expected: Int) throws
        -> SectionResult {
        if expected < 12 {
            guard available >= offset + expected else { return .incomplete }
            var bytes = [UInt8]()
            bytes.reserveCapacity(expected)
            for i in 0..<expected {
                bytes.append(byte(at: offset + i))
            }
            return .ok(bytes: bytes, consumed: expected)
        }

        // Compact length: 1-3 bytes, low 7 bits first.
        guard available > offset else { return .incomplete }
        var lengthByteCount = 1
        if byte(at: offset) & 0x80 != 0 {
            lengthByteCount = 2
            guard available > offset + 1 else { return .incomplete }
            if byte(at: offset + 1) & 0x80 != 0 {
                lengthByteCount = 3
                guard available > offset + 2 else { return .incomplete }
            }
        }

        var value = Int(byte(at: offset) & 0x7F)
        if lengthByteCount >= 2 {
            value |= Int(byte(at: offset + 1) & 0x7F) << 7
        }
        if lengthByteCount >= 3 {
            value |= Int(byte(at: offset + 2)) << 14
        }
        let compressedLength = value
        guard compressedLength > 0, compressedLength <= 8 * 1_048_576 else {
            throw RFBDecodeError.badZlib("Tight 块长度不合理：\(compressedLength)")
        }

        let total = lengthByteCount + compressedLength
        guard available >= offset + total else { return .incomplete }

        var compressed = [UInt8]()
        compressed.reserveCapacity(compressedLength)
        for i in 0..<compressedLength {
            compressed.append(byte(at: offset + lengthByteCount + i))
        }
        let inflated = try ZlibInflate.inflate(compressed, expected: expected)
        return .ok(bytes: inflated, consumed: total)
    }

    /// 1-bit-per-pixel palette (numColors <= 2): MSB first, each row padded out
    /// to a whole byte.
    private func expandPackedPalette(_ indices: [UInt8], width: Int, height: Int,
                                     palette: [UInt8], numColors: Int,
                                     framebuffer: RFBFramebuffer,
                                     header: RFBRectHeader) throws {
        let bytesPerRow = (width + 7) / 8
        // Rebuild an RGB block and reuse the single blit path, so the pixel
        // layout is defined in exactly one place.
        var rgb = [UInt8](repeating: 0, count: width * height * 3)
        for row in 0..<height {
            for col in 0..<width {
                let byteIndex = row * bytesPerRow + col / 8
                guard byteIndex < indices.count else {
                    throw RFBDecodeError.shortPayload(
                        "调色板索引数据不足（需要 \(bytesPerRow * height) 字节，"
                        + "实际 \(indices.count)）")
                }
                let bit = Int((indices[byteIndex] >> UInt8(7 - (col % 8))) & 1)
                guard bit < numColors else { continue }   // stays black
                let base = bit * 3
                let dst = (row * width + col) * 3
                if base + 2 < palette.count {
                    rgb[dst + 0] = palette[base + 0]
                    rgb[dst + 1] = palette[base + 1]
                    rgb[dst + 2] = palette[base + 2]
                }
            }
        }
        try framebuffer.blitRGB(rgb, rectX: header.x, rectY: header.y,
                                rectW: width, rectH: height)
    }

    /// 8-bit palette (3..256 colours): one byte per pixel.
    private func expandIndexedPalette(_ indices: [UInt8], width: Int, height: Int,
                                      palette: [UInt8], numColors: Int,
                                      framebuffer: RFBFramebuffer,
                                      header: RFBRectHeader) throws {
        let pixelCount = width * height
        guard indices.count >= pixelCount else {
            throw RFBDecodeError.shortPayload(
                "调色板索引 \(indices.count) 字节，需要 \(pixelCount)")
        }
        var rgb = [UInt8](repeating: 0, count: pixelCount * 3)
        for i in 0..<pixelCount {
            let index = Int(indices[i])
            guard index < numColors else { continue }     // stays black
            let base = index * 3
            if base + 2 < palette.count {
                rgb[i * 3 + 0] = palette[base + 0]
                rgb[i * 3 + 1] = palette[base + 1]
                rgb[i * 3 + 2] = palette[base + 2]
            }
        }
        try framebuffer.blitRGB(rgb, rectX: header.x, rectY: header.y,
                                rectW: width, rectH: height)
    }

    // MARK: Client messages

    private func sendSetPixelFormat() {
        var writer = RFBByteWriter()
        writer.u8(RFBClientMessageType.setPixelFormat.rawValue)
        writer.zeros(3)
        writer.raw(RFBPixelFormat.bgra32.serialized())
        send(writer.data, label: "SetPixelFormat(32bpp)")
        log("请求像素格式 32bpp BGRA —— 这是让服务端启用 Tight 的前提条件")
    }

    private func sendSetEncodings() {
        // Advertise only what can actually be decoded. Advertising an encoding
        // we mishandle is worse than not advertising it: the server would choose
        // it and we would desynchronise.
        let encodings: [Int32] = [RFBEncoding.tight, RFBEncoding.raw]
        var writer = RFBByteWriter()
        writer.u8(RFBClientMessageType.setEncodings.rawValue)
        writer.u8(0)
        writer.u16(UInt16(encodings.count))
        for encoding in encodings {
            writer.i32(encoding)
        }
        send(writer.data, label: "SetEncodings")
        log("声明编码：Tight(7) 与 Raw(0)")
    }

    private func requestUpdate(incremental: Bool) {
        guard connection != nil, !isClosed else { return }
        // One outstanding request at a time: lets the server's fps pacing mean
        // something and stops a slow client building a backlog of stale frames.
        if awaitingUpdate { return }
        guard desktopWidth > 0, desktopHeight > 0 else { return }
        var writer = RFBByteWriter()
        writer.u8(RFBClientMessageType.framebufferUpdateRequest.rawValue)
        writer.u8(incremental ? 1 : 0)
        writer.u16(0)
        writer.u16(0)
        writer.u16(UInt16(clamping: desktopWidth))
        writer.u16(UInt16(clamping: desktopHeight))
        awaitingUpdate = true
        // Start of the round trip measured by `.updateHeader`. Set immediately
        // before `send` rather than after, so the write itself is inside the
        // measurement -- it is a few bytes to an already-open socket, so the
        // difference is noise, but being on the correct side costs nothing.
        pendingRequestDate = Date()
        send(writer.data, label: incremental ? "更新请求(增量)" : "更新请求(全量)")
    }

    // MARK: Input

    func sendPointerEvent(buttonMask: UInt8, x: Int, y: Int) {
        stateQueue.async { [weak self] in
            guard let self = self, self.connection != nil else { return }
            let clampedX = max(0, min(x, max(0, self.desktopWidth - 1)))
            let clampedY = max(0, min(y, max(0, self.desktopHeight - 1)))
            var writer = RFBByteWriter()
            writer.u8(RFBClientMessageType.pointerEvent.rawValue)
            writer.u8(buttonMask)
            writer.u16(UInt16(clamping: clampedX))
            writer.u16(UInt16(clamping: clampedY))
            self.send(writer.data, label: "PointerEvent")
        }
    }

    func sendKeyEvent(keysym: UInt32, down: Bool) {
        stateQueue.async { [weak self] in
            guard let self = self, self.connection != nil else { return }
            var writer = RFBByteWriter()
            writer.u8(RFBClientMessageType.keyEvent.rawValue)
            writer.u8(down ? 1 : 0)
            writer.zeros(2)
            writer.u32(keysym)
            self.send(writer.data, label: "KeyEvent")
        }
    }

    func sendClientCutText(_ text: String) {
        stateQueue.async { [weak self] in
            guard let self = self, self.connection != nil else { return }
            // UTF-8 outbound. The server accepts both Latin-1 and UTF-8 and logs
            // what it received as hex; UTF-8 is the only choice that can carry
            // the text a Chinese-locale user actually copies.
            let payload = Data(String(text.prefix(262_144)).utf8)
            var writer = RFBByteWriter()
            writer.u8(RFBClientMessageType.clientCutText.rawValue)
            writer.zeros(3)
            writer.u32(UInt32(payload.count))
            writer.raw(payload)
            self.send(writer.data, label: "ClientCutText(\(payload.count)B)")
        }
    }

    // MARK: Inbound text

    private func deliverClipboard(_ payload: Data) {
        guard !payload.isEmpty else { return }
        // The server sends UTF-8, but other clients send Latin-1 and it accepts
        // both. Decode strictly as UTF-8 first and fall back to Latin-1 only when
        // that fails, so non-ASCII text is never silently mangled.
        let text = String(data: payload, encoding: .utf8)
            ?? String(data: payload, encoding: .isoLatin1)
            ?? ""
        guard !text.isEmpty else { return }
        log("收到远端剪贴板 \(payload.count) 字节")
        DispatchQueue.main.async { [weak self] in
            self?.onClipboard?(text)
        }
    }

    // MARK: Publishing

    private func publishFrame() {
        guard let framebuffer = framebuffer, let image = framebuffer.makeImage() else {
            return
        }
        // Everything after the bytes landed: decode into the buffer, blit, and
        // the CGImage copy above. Measured before the main-queue hop so the
        // number describes our work, not SwiftUI's scheduling.
        if let started = updateStartDate {
            lastFrameLatencyMs = Date().timeIntervalSince(started) * 1000.0
            if lastFrameLatencyMs < 0 { lastFrameLatencyMs = 0 }
            updateStartDate = nil
        }
        framesReceived += 1
        statsWindowFrames += 1
        DispatchQueue.main.async { [weak self] in
            self?.onFrame?(image)
        }
        if framesReceived % 120 == 0 {
            log("已收到 \(framesReceived) 帧，累计 \(bytesReceived / 1024) KB")
        }
        // Also tick here, so a stream that sends frames but whose update headers
        // were somehow not sampled still produces a rate. `publishStatsIfDue`
        // is time-gated, so calling it from both places cannot double-emit.
        publishStatsIfDue()
    }

    // MARK: Statistics

    /// Emit an `RFBStats` when at least one second of wall clock has gone by.
    ///
    /// ============================ WHY NO TIMER ==============================
    /// A `DispatchSourceTimer` would need its own lifetime management (cancel on
    /// disconnect, cancel on deinit, cancel before re-creating) and every one of
    /// those is a leak or a double-fire waiting to happen. The connection already
    /// has a natural heartbeat -- one request/reply pair per frame, plus the
    /// zero-rect replies a static desktop still produces -- so checking elapsed
    /// time at those points gives a >=1 Hz sample with no extra object. When the
    /// session is genuinely silent (no reply at all) there is nothing to report
    /// anyway, and the panel keeps showing the last snapshot.
    ///
    /// Always called on `stateQueue`.
    private func publishStatsIfDue() {
        let now = Date()
        let elapsed = now.timeIntervalSince(statsWindowStart)
        // 0.95 rather than 1.0: replies arrive at irregular intervals, and
        // requiring a full second of slack would make the panel update at
        // 0.5 Hz whenever the natural cadence is just under a second.
        guard elapsed >= 0.95 else { return }

        var snapshot = RFBStats()
        snapshot.framesPerSecond = Double(statsWindowFrames) / elapsed
        // bytes * 8 / 1000, not / 1024: "kbps" is conventionally decimal.
        snapshot.kilobitsPerSecond = Double(statsWindowBytes) * 8.0 / elapsed / 1000.0
        snapshot.latencyMs = lastLatencyMs
        snapshot.frameLatencyMs = lastFrameLatencyMs
        snapshot.encodingLabel = lastEncodingLabel
        snapshot.framesReceived = framesReceived
        snapshot.bytesReceived = bytesReceived
        snapshot.framebufferWidth = desktopWidth
        snapshot.framebufferHeight = desktopHeight

        statsWindowStart = now
        statsWindowFrames = 0
        statsWindowBytes = 0

        DispatchQueue.main.async { [weak self] in
            self?.onStats?(snapshot)
        }
    }

    private func log(_ message: String) {
        DispatchQueue.main.async { [weak self] in
            self?.onLog?(message)
        }
    }

    /// Report a failure and close. Every error path funnels through here so a
    /// half-parsed connection is never left running: that would surface as a
    /// confusing mix of stale frames and fresh errors.
    private func failProtocol(_ message: String) {
        state = .failed(message)
        isClosed = true
        closeTransport()
    }

    private static func message(for error: Error) -> String {
        if let localized = error as? LocalizedError,
           let description = localized.errorDescription {
            return description
        }
        return error.localizedDescription
    }
}
