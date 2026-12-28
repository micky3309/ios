//
//  QDSKConnection.swift
//  XLinkRemote
//
//  Native QDSK transport: TCP, the client-hello handshake, capability
//  negotiation, and the inbound frame pump.
//
//  ======================== WHERE THIS SITS ================================
//  `RFBConnection` speaks VNC to `qdesk-rfb.exe:47895`. This one speaks the
//  same protocol the Android app speaks to `qdesk.exe:47891`. They are separate
//  classes on purpose: the two protocols agree on nothing, and folding them
//  together would put two state machines in one object.
//
//  The host needs NO change to accept this client. `HostSocket::AcceptClassified`
//  reads the first byte of a new connection: a leading 'R' (or 1500 ms of
//  silence) means VNC, anything else is QDSK. Our hello starts with the 'QDSK'
//  magic, whose low byte is 0x4B ('K'), so the QDSK branch is taken
//  automatically. The one thing that must never happen is connecting and then
//  sitting silent — that is exactly how a VNC client is detected.
//
//  ======================== HANDSHAKE ORDER ================================
//  Verified against qdesk/session.cpp and the working Android client, not
//  inferred:
//
//    1. We connect, then IMMEDIATELY send FT_CLIENTHELLO. Nothing is awaited.
//    2. The host validates magic2, version and the session code. On success it
//       sends FT_ACK, then FT_HELLO, then video. On failure it sends FT_BYE
//       with a reason and closes.
//    3. ONLY after FT_ACK may we send FT_CAPS. The host ignores a caps frame
//       from an unauthenticated peer (session.cpp: an `!authed_` early return),
//       so sending it up front would be silently dropped and every panel would
//       then report "not granted" against a host that would have granted
//       everything.
//    4. FT_SECHELLO is deliberately NOT sent. The secure channel needs an
//       ECDH exchange whose client half does not exist in this target yet, and
//       a host that never receives it simply stays in the clear — which is the
//       old-host path the protocol already supports. Sending a half-built
//       handshake would be worse than not having one: the host switches its
//       output to sealed the moment the exchange starts, and a client that
//       cannot finish it has bricked its own session.
//
//  ======================== CONCURRENCY MODEL ==============================
//  The same shape as `RFBConnection`, for the same reason: one serial queue
//  owns every piece of connection state, `NWConnection` is started on it, and
//  its callbacks re-enter through `stateQueue.async`. No locks around the
//  buffer, no async/await, and nothing in here is `@MainActor`. Callbacks to
//  the UI hop to the main queue at the edge.
//
//  Receive is event-driven: chunks append to `rxBuffer`, `pump()` consumes as
//  many complete frames as it can, and a partial frame leaves the buffer
//  untouched until the rest arrives.
//

import Foundation
import Network
import CoreGraphics
import VideoToolbox

// MARK: - Connection state

/// Mirrors `RFBConnectionState` so `ContentView` can treat both alike.
enum QDSKConnectionState: Equatable {
    case idle
    case connecting
    case handshaking(String)
    case connected
    case failed(String)

    var label: String {
        switch self {
        case .idle: return "未连接"
        case .connecting: return "正在连接…"
        case .handshaking(let what): return "握手：\(what)"
        case .connected: return "已连接"
        case .failed(let message): return "失败：\(message)"
        }
    }
}

// MARK: - Statistics

/// The subset of `RFBStats` the QDSK path can actually fill.
///
/// Latency and encoding are VNC concepts (request/update round trips); there is
/// no equivalent here, so they are reported as zero and the UI hides them
/// rather than showing a fake number.
struct QDSKStats: Equatable {
    var framesPerSecond: Double = 0
    var megabitsPerSecond: Double = 0
    var framesReceived: UInt64 = 0
    var bytesReceived: UInt64 = 0
    var keyframesReceived: UInt64 = 0
    var droppedFrames: UInt64 = 0
    var audioFrames: UInt64 = 0
    /// The stream's pixel size, from the last FT_HELLO.
    ///
    /// Carried here rather than read off the connection so the stats snapshot
    /// stays a value: `asRFBStats` is called from the stats panel, and reaching
    /// back into the live connection for two integers would need its lock.
    var framebufferWidth: Int = 0
    var framebufferHeight: Int = 0
    /// True while the host reports `paused=1` in FT_STATS: the PC is showing a
    /// protected desktop (UAC / Winlogon) the host cannot capture, so the last
    /// picture is being replayed. The UI explains the freeze instead of leaving
    /// the user wondering whether the link died.
    var hostPaused: Bool = false
    /// Round-trip time of an FT_CTRL `kCtrlPing` request, in milliseconds.
    ///
    /// Measured by QDSKConnection once a second: the request echoes a request
    /// id, so the reply can be paired with the moment it was sent. 0 means no
    /// completed round trip yet (the panel prints a dash for zero). This is
    /// the same field RFB uses for its "请求画面 -> 收到画面" round trip, so
    /// the stats panel shows the network latency for QDSK sessions too.
    var latencyMs: Double = 0

    /// The same numbers in the vocabulary `SettingsPanel` already renders.
    var asRFBStats: RFBStats {
        var converted = RFBStats()
        converted.framesPerSecond = framesPerSecond
        converted.kilobitsPerSecond = megabitsPerSecond * 1000.0
        converted.encodingLabel = "H.264"
        converted.latencyMs = latencyMs
        // Both counters are UInt64 upstream and Int here; clamping instead of
        // trapping keeps a pathological session from crashing the stats panel.
        converted.framesReceived = Int(min(framesReceived, UInt64(Int.max)))
        converted.bytesReceived = Int(min(bytesReceived, UInt64(Int.max)))
        converted.framebufferWidth = framebufferWidth
        converted.framebufferHeight = framebufferHeight
        return converted
    }
}

// MARK: - Configuration

struct QDSKConfiguration {
    let host: String
    let port: UInt16
    /// The session connection code the host is showing.
    let code: UInt32
    /// The 画质/帧率 preset to request once the host has granted FT_VCONF.
    /// Carried here rather than pushed afterwards so the first request goes out
    /// in the same window as the handshake, without a "change it back and forth
    /// once to make it stick" step.
    var qualityMode: QualityMode = .quality
    /// True when the transport is the QTGW relay: the requested preset is
    /// capped at `QualityMode.relayCapMbps` so the VPS path is not saturated.
    var relayCapped: Bool = false
}

// MARK: - Connection

/// Owns one QDSK session.
///
/// Conforms to `QDSKChannel` so the three panels can use it unchanged: they
/// only ever ask for a mode, a capability state, a connection flag, a send, and
/// a request id.
final class QDSKConnection: QDSKChannel {

    // MARK: Configuration

    private var config: QDSKConfiguration?

    // MARK: Transport

    private let stateQueue = DispatchQueue(label: "com.example.xlinkremote.qdsk",
                                           qos: .userInitiated)
    private var connection: NWConnection?
    private var rxBuffer = Data()
    private var isClosed = false
    private var isStopping = false

    // MARK: Handshake progress

    private var sawHello = false

    /// Guards the only mutable state the panels read from other threads.
    private let stateLock = NSLock()
    private var _capabilityState: QDSKCapabilityState = .unknown
    private var _isConnected = false
    /// Set once FT_ACK arrives. Caps may not be sent before this.
    ///
    /// Behind `stateLock`, unlike the state-queue-private flags below: it is read
    /// by `isEstablished` from whatever thread calls `write` (the panel sessions
    /// and the touch handlers do), while it is written on `stateQueue`.
    private var authenticated = false
    private var requestCounter: UInt32 = 1
    /// The bitrate preset waiting for the two things an FT_VCONF needs: an
    /// authenticated session and a granted `bitrateControl` capability. They are
    /// learned in that order, so a preset chosen before either lands is kept
    /// here rather than dropped. Cleared on send; written only on `stateQueue`.
    private var pendingQualityMode: QualityMode?
    /// Optional ceiling applied while the preset is pending (relay cap).
    private var pendingBitrateCap: Int?

    // MARK: Media

    /// Owns the VT decompression session. Touched only from `decodeQueue`:
    /// created there on demand, dropped there on a viewport change. It used to
    /// be written from the `stateQueue` in `connect` as well, which is the same
    /// object reached from two queues for no benefit — creation is cheap and
    /// the decode path already has to handle `nil`.
    private var decoder: QDSKVideoDecoder?
    /// Separate decoder for `onPreviewFrame`; untouched by the display path.
    private var previewDecoder: QDSKVideoDecoder?
    private var lastPreviewAt = Date.distantPast
    private var streamWidth = 0
    private var streamHeight = 0
    /// Video codec announced by the last FT_HELLO (0 = H.264, 1 = HEVC). The
    /// decoder needs it to pick the parameter-set numbering; it is only
    /// written on the network queue before any FT_VIDEO is dispatched.
    private var streamCodec: UInt16 = QDSKHelloInfo.codecH264

    /// Video frames are handed to the decoder here rather than on the main
    /// queue; only the finished `CGImage` crosses over.
    private let decodeQueue = DispatchQueue(label: "com.example.xlinkremote.qdsk.decode",
                                            qos: .userInteractive)

    /// Owns AAC decode + playback. Internally serialised on its own queue, so it
    /// is safe to call from the receive path and from `stateQueue` alike; the
    /// only reason it is not part of `decodeQueue` is that video decode blocks
    /// for milliseconds per frame inside
    /// `VTDecompressionSessionWaitForAsynchronousFrames`, which would stall the
    /// audio in 100 ms holes.
    ///
    /// Created eagerly and never reassigned: a connection that never receives
    /// audio simply never starts it, and the engine only allocates on
    /// `configure`/`enqueue`.
    private let audioPlayer = QDSKAudioPlayer()

    /// Latched when audio fails. Deliberately NOT folded into the connection
    /// state: a decoder failure must leave the video running, so the session
    /// stays "connected" while this records that sound is unavailable.
    ///
    /// Behind `stateLock` and not the state queue, because the audio player's
    /// own queue sets it while the main thread reads it for the status line —
    /// the same split as `_isConnected` right above, for the same reason.
    private var _audioFailed = false

    /// True once audio has failed for this session. Cleared by `connect` and by
    /// the teardown paths.
    var audioFailed: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _audioFailed
    }

    private func setAudioFailed(_ value: Bool) {
        stateLock.lock()
        _audioFailed = value
        stateLock.unlock()
    }

    // MARK: Statistics

    private var stats = QDSKStats()
    private var statsWindowStart = Date()
    private var statsWindowFrames = 0
    private var statsWindowBytes = 0
    /// Outstanding `kCtrlPing` requests: request id -> send time. Written and
    /// read on `stateQueue` only (the same queue `pump()` and `write()` use).
    private var pendingPings: [UInt32: Date] = [:]

    // MARK: Callbacks

    /// Delivered on the main queue.
    var onStateChange: ((QDSKConnectionState) -> Void)?
    /// Delivered on the main queue.
    var onFrame: ((CGImage) -> Void)?
    /// Encoded access units (Annex-B H.264/HEVC) delivered on `decodeQueue`
    /// for the hardware display layer. When `useEncodedVideo` is true and this
    /// is set, `handleVideo` skips the CGImage decode path entirely.
    var onEncodedVideo: ((Data, Bool, UInt16) -> Void)?
    /// Low-rate preview bitmap (≈2 fps) decoded on `decodeQueue` for the
    /// virtual-button layout editor when the encoded path owns the picture.
    /// Delivered on the main queue.
    var onPreviewFrame: ((CGImage) -> Void)?
    /// Whether the caller consumes `onEncodedVideo` instead of `onFrame`.
    /// Written on the main queue before connecting; read on `decodeQueue`.
    var useEncodedVideo = false
    /// Delivered on the main queue.
    var onStats: ((QDSKStats) -> Void)?
    /// Delivered on the main queue when the host's `paused=` flag flips (UAC /
    /// secure-desktop capture pause). Only changes are reported.
    var onHostPaused: ((Bool) -> Void)?
    /// Delivered on the main queue: the host's pointer position in stream
    /// pixels (`FT_CURSOR`), sent to peers that granted `.cursorSync`.
    var onCursorSync: ((QDSK.CursorSync) -> Void)?
    /// Delivered on the main queue.
    var onLog: ((String) -> Void)?
    /// The capability bits the host granted (`FT_CAPS`), delivered on the main
    /// queue; an empty set means "not negotiated / reset". Used by the UI to
    /// hide the locally drawn cursor when the host draws it in the frames.
    var onCapabilities: ((QDSKCapabilities) -> Void)?
    /// The remote surface size in pixels, delivered on the main queue.
    ///
    /// Separate from `onFrame` because the view needs it even when a frame is
    /// dropped or fails to decode: without it `FramebufferView.imageRect` stays
    /// zero, every touch maps to nothing, and the session looks connected but
    /// does not respond. It fires once per size change, not per frame.
    var onDesktopSize: ((Int, Int) -> Void)?
    /// Inbound control/file/term bodies, still on the network queue. The panels
    /// are `ObservableObject`s and hop to the main actor themselves.
    ///
    /// Guarded by `handlerLock` because a panel registers from the main thread
    /// while the receive loop reads from `stateQueue`. One handler each: the
    /// sheets show one panel at a time, and a second registration replaces the
    /// first — which is the right outcome if a panel is closed and reopened.
    private let handlerLock = NSLock()
    private var controlHandler: ((QDSKControlMessage) -> Void)?
    private var fileHandler: ((QDSKFileFrame) -> Void)?
    private var termHandler: ((QDSKTermFrame) -> Void)?

    func setControlHandler(_ handler: ((QDSKControlMessage) -> Void)?) {
        handlerLock.lock()
        controlHandler = handler
        handlerLock.unlock()
    }

    func setFileHandler(_ handler: ((QDSKFileFrame) -> Void)?) {
        handlerLock.lock()
        fileHandler = handler
        handlerLock.unlock()
    }

    func setTermHandler(_ handler: ((QDSKTermFrame) -> Void)?) {
        handlerLock.lock()
        termHandler = handler
        handlerLock.unlock()
    }

    // MARK: QDSKChannel

    var mode: QDSKChannelMode {
        return .native
    }

    var capabilityState: QDSKCapabilityState {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _capabilityState
    }

    var isConnected: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _isConnected
    }

    func send(_ frame: Data, for feature: QDSKFeature) -> QDSKSendResult {
        // The capability gate lives here, not in the panels, so it cannot be
        // skipped by a future call site. A gated frame sent to a host that did
        // not grant it is silently dropped, which is the worst failure mode:
        // the panel waits for a reply that was never coming.
        guard capabilityState.grants(feature.capability) else {
            return .unavailable(.capabilityNotGranted(feature))
        }
        return write(frame) ? .sent : .disconnected
    }

    func makeRequestID() -> UInt32 {
        stateLock.lock()
        defer { stateLock.unlock() }
        let value = requestCounter
        requestCounter &+= 1
        if requestCounter == 0 { requestCounter = 1 }
        return value
    }

    // MARK: Bitrate

    /// Asks the host for a 画质/帧率 preset.
    ///
    /// Safe to call at any time: before the grant it only records the choice,
    /// and `sendPendingQualityMode` picks it up when the session becomes able to
    /// carry it. There is no reply to wait for — the rate the host accepted is
    /// only visible in the next FT_STATS — so this returns nothing rather than a
    /// result a caller could mistake for confirmation.
    func setQualityMode(_ mode: QualityMode, relayCapped: Bool = false) {
        stateQueue.async { [weak self] in
            guard let self = self else { return }
            self.pendingQualityMode = mode
            self.pendingBitrateCap = relayCapped ? QualityMode.relayCapMbps : nil
            self.sendPendingQualityMode()
        }
    }

    /// Sends the held preset if (and only if) the host would accept it.
    ///
    /// Both gates mirror the host, which ignores an FT_VCONF that arrives before
    /// authentication or without `kCapBitrateCtl`. Sending anyway would produce
    /// the same silence, so the client waits for the condition instead of
    /// spending a frame the user would read as "it worked".
    private func sendPendingQualityMode() {
        guard let mode = pendingQualityMode else { return }
        guard isAuthenticated, capabilityState.grants(.bitrateControl) else { return }
        pendingQualityMode = nil
        let mbps = min(mode.mbps, pendingBitrateCap ?? mode.mbps)
        pendingBitrateCap = nil
        let frame = QDSK.videoConfFrame(mbps: mbps)
        if write(frame) {
            let note = mbps < mode.mbps ? "，中继上限" : ""
            log("FT_VCONF 已发送：\(mode.title)（\(mbps) Mbps\(note)）")
        } else {
            log("FT_VCONF 未发送：连接已断开")
        }
    }

    // MARK: Lifecycle

    func connect(_ configuration: QDSKConfiguration) {
        stateQueue.async { [weak self] in
            guard let self = self else { return }
            self.closeTransport()
            self.config = configuration
            self.rxBuffer = Data()
            self.isClosed = false
            self.isStopping = false
            self.setAuthenticated(false)
            self.sawHello = false
            // A new session starts with a fresh host encoder, so the first
            // viewport of the new connection has to go out even when it matches
            // the size the previous session ended on.
            self.sentViewports.removeAll()
            // A reconnect gets a fresh host encoder that starts at the host's own
            // preset: re-ask, or the session would quietly come back at a
            // different rate than the one on the settings page.
            self.pendingQualityMode = configuration.qualityMode
            self.pendingBitrateCap = configuration.relayCapped ? QualityMode.relayCapMbps : nil
            // A reconnect must not inherit the previous session's held-button
            // state: it is diffed against the next mask, so a stale non-zero
            // value would fabricate a press — or worse, suppress a real one.
            self.lastButtonMask = 0
            self.streamWidth = 0
            self.streamHeight = 0
            self.setCapabilityState(.unknown)
            self.setConnected(false)
            // A reconnect reuses the same player object, so any engine left
            // running from the previous session has to go before the new one
            // starts — otherwise the old engine keeps the audio device and the
            // new session's first FT_AUDIOCFG silently plays into a dead mixer.
            self.setAudioFailed(false)
            self.installAudioCallbacks()
            self.stats = QDSKStats()
            self.statsWindowStart = Date()
            self.statsWindowFrames = 0
            self.statsWindowBytes = 0
            self.report(state: .connecting, log: "连接 \(configuration.host):\(configuration.port)")

            guard let port = NWEndpoint.Port(rawValue: configuration.port) else {
                self.fail("端口号无效：\(configuration.port)")
                return
            }

            let parameters = NWParameters.tcp
            if let tcp = parameters.defaultProtocolStack.internetProtocol as? NWProtocolTCP.Options {
                // Pointer motion and key events are many tiny writes; Nagle
                // coalescing turns them into visible lag.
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
            // A polite BYE beats an abrupt FIN: the host logs it as an
            // intentional departure instead of a lost peer.
            if let connection = self.connection, self.isAuthenticated {
                let body = Data("client disconnecting".utf8)
                let frame = QDSK.frame(type: .bye, body: body)
                connection.send(content: frame, completion: .contentProcessed { _ in })
            }
            self.closeTransport()
            self.isClosed = true
            self.setConnected(false)
            self.setCapabilityState(.unknown)
            self.report(state: .idle, log: "已断开")
        }
        // Outside the state queue: `stop()` hops to the player's own queue and
        // must not be waited on from here. Ordered before the idle report is not
        // required — nothing reads the player's state to build that report.
        stopAudio()
    }

    // MARK: Transport state

    private func handleTransportState(_ newState: NWConnection.State) {
        switch newState {
        case .setup, .preparing:
            // `.preparing` is the SDK 26 state between `.setup` and `.ready`
            // (DNS/route resolution). No user-facing meaning yet; the UI is on
            // "connecting" and the outcome arrives as `.ready` or `.failed`.
            break

        case .waiting(let error):
            // "waiting" is nearly always "no route to that host". Reporting and
            // closing beats retrying forever under a spinner.
            let detail = Self.describe(error)
            log("传输层等待：\(detail)")
            if !isStopping { fail(detail) }
            isClosed = true

        case .ready:
            log("TCP 已连接，发送 FT_CLIENTHELLO")
            report(state: .handshaking("发送客户端握手"), log: nil)
            startReceiving()
            sendClientHello()

        case .failed(let error):
            let detail = Self.describe(error)
            log("传输层失败：\(detail)")
            if !isStopping { fail(detail) }
            isClosed = true

        case .cancelled:
            break

        @unknown default:
            log("传输层未知状态")
        }
    }

    /// Turns a POSIX/Network error into a sentence a person can act on.
    private static func describe(_ error: NWError) -> String {
        switch error {
        case .posix(let code):
            switch code {
            case .ECONNREFUSED:
                return "连接被拒绝：被控端没在监听这个端口，或防火墙拦了"
            case .EHOSTUNREACH, .ENETUNREACH:
                return "网络不可达：iPad 和被控端不在同一个局域网？"
            case .ETIMEDOUT:
                return "连接超时：IP 或端口不对，或被控端没启动"
            case .ECONNRESET:
                return "连接被重置：被控端主动断开了"
            case .ENETDOWN:
                return "网络已断开"
            default:
                return "网络错误：代码 " + String(code.rawValue)
            }
        case .tls(let status):
            return "TLS 错误：" + String(describing: status)
        case .dns(let code):
            return "无法解析主机名：" + String(describing: code)
        default:
            return "网络错误：" + String(describing: error)
        }
    }

    // MARK: Handshake

    /// Sends the 12-byte client hello.
    ///
    /// This must be the first bytes on the wire. The host classifies a new peer
    /// by testing `probe[0] != 'R'` (`qdesk\transport.cpp`, the QDSK-vs-RFB
    /// split) — it is *not* a magic-byte match, so what matters is that we are
    /// not 'R'. Our low byte is 0x4B ('K'), which satisfies it either way; the
    /// distinction matters only if someone later "improves" the magic and
    /// assumes the check would reject it. The real cost of pausing is the
    /// 1500 ms silence window: sit in it and the peer is classified as VNC,
    /// which never answers a QDSK hello.
    private func sendClientHello() {
        guard let config = config, let connection = connection else { return }
        let frame = QDSK.clientHelloFrame(code: config.code)
        connection.send(content: frame, completion: .contentProcessed { [weak self] error in
            guard let self = self else { return }
            self.stateQueue.async {
                if let error = error {
                    self.fail("发送客户端握手失败：\(Self.describe(error))")
                    return
                }
                self.log("FT_CLIENTHELLO 已发送（12 字节）")
            }
        })
    }

    /// The capability set this client asks for.
    ///
    /// Deliberately NOT `.all`: `relativePointer` is excluded. Granting it makes
    /// the host read every `kind=0` event's x/y as a *delta* (`pointer_.MoveRel`)
    /// instead of an absolute stream position, and this client sends absolute
    /// touch coordinates — so asking for it would turn every tap into a wild
    /// cursor jump proportional to where on the screen it landed. Relative
    /// pointer is for a trackpad-style client; this is not one.
    static let requestedCapabilities: QDSKCapabilities = [
        .extendedButtons, .unicodeText, .cursorSync, .cursorImage,
        // `bitrateControl` is requested but never assumed: the host drops an
        // FT_VCONF sent without it, and the settings page reads the grant before
        // it offers the switch.
        .audio, .control, .file, .terminal, .bitrateControl,
        // qdesk DXGI frames already contain the system pointer; requesting the
        // bit lets the host confirm that, and the UI then hides its own arrow.
        .cursorInFrame
    ]

    /// Sends caps once, and only once the host has acknowledged the hello.
    private func sendCapsIfReady() {
        guard isAuthenticated else { return }
        let frame = QDSK.capsFrame(Self.requestedCapabilities)
        _ = write(frame)
        log("FT_CAPS 已发送（请求能力 0x\(String(Self.requestedCapabilities.rawValue, radix: 16))，"
            + "不含相对指针）")
    }

    // MARK: Receiving

    private func startReceiving() {
        guard let connection = connection, !isClosed else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) {
            [weak self] content, _, isComplete, error in
            guard let self = self else { return }
            self.stateQueue.async {
                if let content = content, !content.isEmpty {
                    self.stats.bytesReceived &+= UInt64(content.count)
                    self.statsWindowBytes += content.count
                    self.rxBuffer.append(content)
                    self.pump()
                    if self.isClosed { return }
                }

                if let error = error {
                    let detail = Self.describe(error)
                    if !self.isStopping { self.fail(detail) }
                    self.isClosed = true
                    return
                }

                if isComplete {
                    if !self.isStopping {
                        self.fail("被控端关闭了连接")
                    }
                    self.isClosed = true
                    return
                }

                self.startReceiving()
            }
        }
    }

    /// Consumes every complete frame in the buffer.
    ///
    /// `madeProgress` guards against an infinite loop if a branch ever fails to
    /// advance the buffer. A frame is only removed once its whole body is here,
    /// so a body split across TCP segments is simply waited for.
    private func pump() {
        var madeProgress = true
        while madeProgress && !isClosed {
            madeProgress = false

            guard rxBuffer.count >= QDSK.headerLength else { return }

            // The header is parsed from the buffer's own start index: `Data`
            // slices keep a parent's indices, and indexing from 0 would trap.
            let headerData = rxBuffer.subdata(in: rxBuffer.startIndex
                                              ..< (rxBuffer.startIndex + QDSK.headerLength))
            guard let header = QDSKFrameHeader.parse(headerData) else {
                // A bad magic means the stream is not QDSK at all — most likely
                // the user pointed the client at the VNC port. Say so instead of
                // looping on garbage.
                fail("对端不是 QDSK 服务端：收到的帧头无效。"
                     + "请确认端口填的是 \(47891)，而不是 VNC 的 47895。")
                return
            }

            let total = QDSK.headerLength + Int(header.bodyLength)
            guard rxBuffer.count >= total else { return }   // body still in flight

            let start = rxBuffer.startIndex
            let body = rxBuffer.subdata(in: (start + QDSK.headerLength)..<(start + total))
            rxBuffer.removeSubrange(start..<(start + total))
            madeProgress = true

            handle(header: header, body: body)
        }
    }

    private func handle(header: QDSKFrameHeader, body: Data) {
        switch header.type {
        case .ack:
            // Authentication accepted. Only NOW may caps be sent: the host
            // discards a caps frame from an unauthenticated peer, and a silently
            // dropped negotiation looks exactly like "the host grants nothing".
            setAuthenticated(true)
            report(state: .handshaking("等待画面参数"), log: "FT_ACK：认证通过")
            sendCapsIfReady()
            // The host drops a viewport from an unauthenticated peer, so any
            // request the UI made while the handshake was running is now safe to
            // repeat. The reference desktop client sends it at exactly this
            // point too.
            sendViewportIfKnown()

        case .hello:
            guard let info = QDSK.parseHello(body) else {
                // Name the actual size: "shorter than 12" and "garbage in the
                // middle" look the same to the user but need different fixes.
                fail("FT_HELLO 无效（应为 12 字节，收到 \(body.count) 字节）")
                return
            }
            // A second FT_HELLO means the host accepted a viewport change and is
            // restarting the encoder: the old decoder's format description no
            // longer matches, so it has to be rebuilt from the next keyframe.
            // Without this the picture stays blank after a rotation.
            //
            // The state is deliberately left alone: the session never dropped, and
            // flipping the UI back to "正在连接…" for one frame would look like a
            // disconnect to the user.
            if sawHello {
                log("FT_HELLO：被控端已按新分辨率重启编码器")
                // Rebuild on `decodeQueue`, where the decoder is actually read.
                // Writing the property from `stateQueue` would race the decode
                // that is still in flight for the previous geometry.
                decodeQueue.async { [weak self] in
                    self?.decoder = nil
                    self?.previewDecoder = nil
                }
            }
            sawHello = true
            streamWidth = Int(info.width)
            streamHeight = Int(info.height)
            // Mirror into the stats snapshot: the settings panel shows the same
            // fields for both protocols, and a zero there reads as "no picture".
            stats.framebufferWidth = streamWidth
            stats.framebufferHeight = streamHeight
            log("FT_HELLO：\(info.codecName) \(info.width)x\(info.height) @ \(info.fps)fps")
            // Announce the size before the codec check: the view needs it to map
            // touches even in the case where the codec is refused, otherwise the
            // failure screen sits behind a view that silently eats every tap.
            let width = streamWidth
            let height = streamHeight
            DispatchQueue.main.async { [weak self] in
                self?.onDesktopSize?(width, height)
            }
            guard info.isSupportedCodec else {
                // Refusing here is the honest outcome: the decoder cannot
                // build a format description for an unknown codec, and a
                // silently black screen would be blamed on the network.
                fail("被控端正在发送 \(info.codecName)，本客户端只支持 H.264 / HEVC")
                return
            }
            streamCodec = info.codec
            setConnected(true)
            setCapabilityState(capabilityState)   // re-evaluate now that we are up
            report(state: .connected, log: "已连接")
            sendViewportIfKnown()
            // Authentication is known by now, and the caps grant may already have
            // arrived — in that case this is the only chance to send the preset.
            sendPendingQualityMode()

        case .caps:
            guard let granted = QDSK.parseCaps(body) else {
                log("FT_CAPS 版本不受支持，忽略")
                return
            }
            setCapabilityState(.negotiated(granted))
            log("能力协商结果：0x\(String(granted.rawValue, radix: 16))")
            if granted.contains(.cursorInFrame) {
                log("被控端已将鼠标指针合入画面，隐藏本地光标层")
            }
            // The grant usually lands after FT_HELLO, so this is where a preset
            // chosen before connecting actually goes out.
            sendPendingQualityMode()

        case .video:
            handleVideo(header: header, body: body)

        case .stats:
            // ASCII diagnostics, monitoring only.
            if let text = String(data: body, encoding: .utf8) {
                let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
                log("主机统计：\(line)")
                let paused = QDSKConnection.hostPausedFlag(inStatsLine: line)
                if paused != stats.hostPaused {
                    stats.hostPaused = paused
                    DispatchQueue.main.async { [weak self] in
                        self?.onHostPaused?(paused)
                    }
                }
            }

        case .cursor:
            // 主机回报真实光标位置（stream 像素）：把本地指针锚点对齐过去，
            // 避免相对位移/边界钳制累计误差后“点不到看到的光标”。
            if let sync = QDSK.parseCursorSync(body) {
                DispatchQueue.main.async { [weak self] in
                    self?.onCursorSync?(sync)
                }
            }

        case .cursorImage:
            // 光标位图暂不绘制：主机把指针合入画面，或客户端用本地箭头。
            break

        case .audioConfig:
            // The codec description, sent once before the first FT_AUDIO.
            // Counting it as an audio frame would put the very first "1 frame"
            // on screen before any sound existed.
            //
            // A parse failure is logged and dropped, NOT fatal: the stream is
            // still perfectly playable, because every ADTS header repeats the
            // rate and channel count and the player can start from those.
            if let config = QDSK.parseAudioConfig(body) {
                log("FT_AUDIOCFG：\(config.summary)")
                audioPlayer.configure(config)
            } else {
                log("FT_AUDIOCFG：\(body.count) 字节，无法解析（将按 ADTS 头推断参数）")
            }

        case .audio:
            // Counted unconditionally, before any player exists: the UI uses it
            // to show that audio *is* arriving, which is exactly the thing to
            // check when there is no sound.
            stats.audioFrames &+= 1
            // The 12-byte AudioHdr is stripped here, not in the player: the
            // player owns decoding, not framing, and a body shorter than the
            // header is a protocol error the connection is better placed to
            // drop silently (it can happen once when a TCP segment is lost).
            if let frame = QDSK.parseAudioFrame(body) {
                audioPlayer.enqueue(frame.payload)
            }

        case .bye:
            let reason = String(data: body, encoding: .utf8) ?? "未知原因"
            log("FT_BYE：\(reason)")
            fail(reason)

        case .control:
            if let message = QDSK.parseControl(body) {
                if message.op == .ping {
                    handlePingReply(message)
                }
                handlerLock.lock()
                let handler = controlHandler
                handlerLock.unlock()
                handler?(message)
            }

        case .file:
            if let frame = QDSK.parseFileFrame(body) {
                handlerLock.lock()
                let handler = fileHandler
                handlerLock.unlock()
                handler?(frame)
            }

        case .term:
            if let frame = QDSK.parseTermFrame(body) {
                handlerLock.lock()
                let handler = termHandler
                handlerLock.unlock()
                handler?(frame)
            }

        case .clientHello, .input, .viewport, .text, .secHello, .secAccept,
             .videoConf:
            // Host never sends these. Ignoring is right: closing the session
            // over one stray frame would be a worse failure than dropping it.
            // `videoConf` is here for the same reason: `common.h` marks
            // `FT_VCONF` as client->host, and `QDSKFrameType.isHostToClient`
            // agrees, so it is only ever seen arriving when the two ends
            // disagree about direction.
            log("忽略方向不符的帧：\(header.type.displayName)")
        }
    }

    // MARK: Video

    private func handleVideo(header: QDSKFrameHeader, body: Data) {
        let isKeyframe = (header.auxiliary & 0x0001) != 0
        stats.framesReceived &+= 1
        statsWindowFrames += 1
        if isKeyframe { stats.keyframesReceived &+= 1 }
        publishStatsIfDue()

        // Decoding is handed off the network queue: it costs milliseconds per
        // frame and blocking the receive loop on it would stall input replies.
        decodeQueue.async { [weak self] in
            guard let self = self else { return }
            let codec = self.streamCodec
            if self.useEncodedVideo, let onEncodedVideo = self.onEncodedVideo {
                // Hardware display path: hand the Annex-B access unit straight
                // to AVSampleBufferDisplayLayer (it decodes and composites on
                // its own queues). Only a throttled thumbnail is still decoded
                // here, for the layout editor's live preview.
                onEncodedVideo(body, isKeyframe, codec)
                self.maybeDecodePreview(body: body, isKeyframe: isKeyframe, codec: codec)
                return
            }
            // Created on demand rather than only in `connect`: a viewport change
            // drops the decoder (its format description no longer matches), and
            // without this the next frame would find `nil` and return, leaving the
            // picture permanently blank until the user reconnected.
            if self.decoder == nil {
                let decoder = QDSKVideoDecoder()
                decoder.log = { [weak self] message in self?.log(message) }
                // The decoder must not nil `decoder` from its own callback: the
                // VT output handler runs on VT's queue while `decodeQueue` is
                // blocked inside `VTDecompressionSessionWaitForAsynchronousFrames`,
                // so the drop belongs here, where the next keyframe rebuilds a
                // session from that frame's parameter sets.
                decoder.onGiveUp = { [weak self] in self?.decoder = nil }
                self.decoder = decoder
            }
            guard let decoder = self.decoder else { return }
            if let image = decoder.decode(body, isKeyframe: isKeyframe, codec: codec) {
                DispatchQueue.main.async { [weak self] in
                    self?.onFrame?(image)
                }
            }
        }
    }

    /// Decode a low-rate thumbnail (≈2 fps) while the hardware layer owns the
    /// picture. Keyframe-gated like the main decoder; a failure just recreates
    /// the decoder from the next keyframe.
    private func maybeDecodePreview(body: Data, isKeyframe: Bool, codec: UInt16) {
        let now = Date()
        guard now.timeIntervalSince(lastPreviewAt) >= 0.5 else { return }
        lastPreviewAt = now
        if previewDecoder == nil {
            let decoder = QDSKVideoDecoder()
            decoder.onGiveUp = { [weak self] in self?.previewDecoder = nil }
            previewDecoder = decoder
        }
        guard let image = previewDecoder?.decode(body, isKeyframe: isKeyframe, codec: codec) else { return }
        DispatchQueue.main.async { [weak self] in
            self?.onPreviewFrame?(image)
        }
    }


    // MARK: Viewport

    /// Whether the client is allowed to ask the host to re-shape the stream.
    ///
    /// On, because the two host bugs that made a request kill the stream are
    /// fixed and the deployed `build/qdesk.exe` (2026-12-10 22:15) carries the
    /// fixes. What they were:
    ///
    ///  * The virtual-display mode table shipped `WxH@Hz` items, which the
    ///    driver parses with `ParseModes` and rejects whole (`ERR malformed
    ///    MODES`), so the virtual display never plugged and every request fell
    ///    through to encoder scaling. `BuildModeList`
    ///    (`qdesk/vdd/session_display.cpp:500-505`) now emits bare `WxH` and
    ///    lets the driver fill the 60 Hz in -- the host log reads
    ///    `modes=1280x720;960x540;1600x900;1920x1080`.
    ///  * The fallback after a failed virtual display called `Reconfigure()` on
    ///    an engine `Stop()` had already left without a thread. That call
    ///    answers true and starts nothing, so the capture loop stayed dead:
    ///    measured 2026-12-10 21:42, `keyframe sent #1` was the only frame of a
    ///    4-minute session (the "卡一帧" report). The success path already uses
    ///    `cap_.Restart(o, &ve)` (`qdesk/session.cpp:1659`); the fallback now
    ///    does too (`qdesk/session.cpp:1698-1711`).
    ///
    /// Verified against the deployed binary, not just the source: one session
    /// honoured two viewport changes -- `viewport applied 1280x720 by VIRTUAL
    /// DISPLAY` at 22:34:13 and `viewport applied 1600x900` at 22:34:38 in
    /// `build/qdesk-stderr-20261210-223342.log` -- while the capture heartbeat
    /// kept advancing afterwards (frames 103 -> 2775, fps 30-60) and
    /// `malformed MODES` appeared zero times.
    ///
    /// The coalescing below keeps a settling layout (`layoutSubviews` reports
    /// intermediate sizes while the connection comes up) from rebuilding the
    /// host encoder twice: `queueViewportSend` waits out one settle delay and
    /// drops repeats of a geometry already on the wire.
    private static let requestsViewport = true

    /// Tells the host which geometry to encode.
    ///
    /// Called by the UI when the view size settles. The host clamps the request
    /// (`kVpMinW`…`kVpMaxW`, and a 4 MP area cap) and never crops, so an
    /// over-large value is safe — it simply gets clamped.
    func updateViewport(width: CGFloat, height: CGFloat, scale: CGFloat) {
        // The host never crops: it re-shapes the stream to this box, and
        // `FramebufferView.updateImageRect` fits whatever geometry it announces
        // (`setGeometry` turns a fresh FT_HELLO into the draw rect).
        guard Self.requestsViewport else { return }
        // Request in pixels, then clamp to what the host will accept. Sending an
        // out-of-range value is not an error to the host, but it makes the log
        // harder to read for no benefit.
        let pixelWidth = Int((width * scale).rounded())
        let pixelHeight = Int((height * scale).rounded())
        guard pixelWidth > 0, pixelHeight > 0 else { return }
        let clampedWidth = UInt16(min(max(pixelWidth, 160), 3200))
        // 2048, not 1600: an iPad 10 in landscape is 1180x820 pt, which is
        // 2360x1640 px at 2x. Clamping the height at 1600 asked the host for a
        // 2360x1600 stream for a 2360x1640 screen, and `.fit` then letterboxed
        // the 40 px it was short by -- 10 pt of black at the top and bottom.
        // The host's own cap is `kVpMaxH = 2048` (`qdesk/common.h:308`), so this
        // number matches the host and the 2360x1640 request goes through
        // unclamped. The host shrinks by area if a request is too large, so
        // erring high here is safe: it scales, it never rejects.
        let clampedHeight = UInt16(min(max(pixelHeight, 120), 2048))
        // The per-axis caps alone do not keep the request legal: 3200x1600 is
        // 5.12 MP, over the host's 4 MP area cap. Shrinking both axes by the same
        // factor preserves the aspect ratio the UI just laid out.
        let area = Double(clampedWidth) * Double(clampedHeight)
        var finalWidth = clampedWidth
        var finalHeight = clampedHeight
        if area > 4_000_000 {
            let factor = (4_000_000.0 / area).squareRoot()
            finalWidth = UInt16(max(160, (Double(clampedWidth) * factor).rounded(.down)))
            finalHeight = UInt16(max(120, (Double(clampedHeight) * factor).rounded(.down)))
        }
        // Remember it before the auth gate: the UI knows the view size long
        // before `FT_ACK` allows a viewport through. The state belongs to
        // `stateQueue`, which also runs the delayed send below.
        stateQueue.async { [weak self] in
            self?.queueViewportSend(width: finalWidth, height: finalHeight)
        }
    }

    /// How long a new box has to stay put before it goes on the wire.
    ///
    /// `layoutSubviews` reports intermediate sizes while a connection is coming
    /// up (the measured session asked for 1640x1024 and then 2360x1474 three
    /// seconds later). Every distinct size is a full capture rebuild on the
    /// host, so only the settled size is worth asking for.
    private static let viewportSettleDelay: TimeInterval = 0.5

    /// Coalesce layout churn into one request for the size the view settled on.
    private func queueViewportSend(width: UInt16, height: UInt16) {
        // `layoutSubviews` fires on every layout pass, so an uncoalesced request
        // would put a frame on the wire dozens of times per rotation. Only a real
        // change is worth anything — and a repeat would restart the host's
        // encoder for the same geometry, costing a keyframe each time.
        if let previous = pendingViewport,
           previous.width == width, previous.height == height {
            return
        }
        // A genuinely new box supersedes the history: rotating A -> B -> A must
        // reach the host both times, which a record of "everything ever sent"
        // would otherwise swallow. The retry in `sendViewportIfKnown` only
        // replays the CURRENT pending size, so dropping the history here cannot
        // resurrect the old one.
        sentViewports.removeAll()
        pendingViewport = (width, height)

        viewportSendWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.sendViewportIfKnown()
        }
        viewportSendWork = work
        stateQueue.asyncAfter(deadline: .now() + Self.viewportSettleDelay,
                              execute: work)
    }

    /// True when the host already accepted this exact geometry.
    ///
    /// Records every size ever put on the wire this session, not just the last
    /// one. The host answers an accepted `FT_VIEWPORT` with a fresh `FT_HELLO`,
    /// and `.hello` calls back into the retry below; with a single-slot memory
    /// a request sequence like A, B, A re-sends A and starts the ping-pong the
    /// host-side dedupe has to absorb. Measuring here keeps the storm off the
    /// wire in the first place. A genuine A, B, A rotation still reaches the
    /// host, because `requestViewport` clears this set when the UI asks for a
    /// different box (see its `pendingViewport` change check).
    private func hasSentViewport(width: UInt16, height: UInt16) -> Bool {
        sentViewports.contains(ViewportKey(width: width, height: height))
    }

    private struct ViewportKey: Hashable {
        let width: UInt16
        let height: UInt16
    }

    private func sendViewportIfKnown() {
        // Replay the last viewport the UI asked for. `FT_VIEWPORT` is dropped by
        // the host unless the peer is authenticated, so the very first request
        // (sent from `.onAppear`, seconds before `FT_ACK`) lands in the bin. This
        // is the retry that makes the geometry actually take effect.
        guard let width = pendingViewport?.width,
              let height = pendingViewport?.height else { return }
        // Never repeat a geometry the host has already taken.
        //
        // The host answers every accepted FT_VIEWPORT with a fresh FT_HELLO
        // (it restarts the encoder), and `.hello` calls back into this method.
        // Repeating the same size therefore closes a loop: HELLO -> VIEWPORT ->
        // HELLO -> ... every ~150 ms. The encoder never finishes an access unit,
        // the capture loop is torn down and rebuilt each round (`loop exited
        // (quit=1 ...)`), the picture stays blank, and after 30 s without a
        // healthy frame the virtual-display watchdog drops the session. The
        // user sees "waiting for the first frame" and then a disconnect.
        guard !hasSentViewport(width: width, height: height) else { return }
        sentViewports.insert(ViewportKey(width: width, height: height))
        let frame = QDSK.viewportFrame(width: width, height: height, fit: true)
        _ = write(frame)
        log("FT_VIEWPORT 重发：\(width)x\(height)（FIT）")
    }

    // MARK: Input

    /// Sends a pointer move in stream pixels.
    func sendPointerMove(x: Int, y: Int) {
        _ = write(QDSK.inputFrame(kind: .move,
                                  x: Int32(x), y: Int32(y)))
    }

    /// Sends an absolute pointer move using normalized coordinates.
    ///
    /// The view reports touches in its own 0…1 space, so the conversion to
    /// stream pixels happens here where the current geometry is known.
    func sendPointerMove(normalizedX: Double, normalizedY: Double) {
        guard streamWidth > 0, streamHeight > 0 else { return }
        let x = Int((normalizedX * Double(streamWidth)).rounded())
        let y = Int((normalizedY * Double(streamHeight)).rounded())
        sendPointerMove(x: min(max(x, 0), streamWidth - 1),
                        y: min(max(y, 0), streamHeight - 1))
    }

    /// Sends a relative pointer move (`kInputMoveRel`, kind 5): `dx`/`dy` are
    /// deltas in stream pixels, not coordinates. The host injects a relative
    /// `MOUSEEVENTF_MOVE`, which is what camera-look motion needs; an absolute
    /// move to a stream coordinate would snap the desktop cursor instead.
    /// Used by 滑动控视角; the caller checks that the kernel exists before
    /// feeding deltas here.
    func sendRelativeMove(dx: Double, dy: Double) {
        let stepX = Int32(max(-32000, min(32000, dx.rounded())))
        let stepY = Int32(max(-32000, min(32000, dy.rounded())))
        guard stepX != 0 || stepY != 0 else { return }
        _ = write(QDSK.inputFrame(kind: .moveRelative, x: stepX, y: stepY))
    }

    /// Sends one button transition at `x`/`y`.
    ///
    /// The coordinates are not decoration: the host injects a button event by
    /// putting the cursor at the frame's x/y first and pressing there
    /// (`session.cpp`, a `MOUSEEVENTF_MOVE` followed by the DOWN/UP flag). A
    /// frame left at the default 0/0 therefore pressed the top-left corner of the
    /// viewport no matter where the finger was -- which is what made a single tap
    /// look like nothing happened.
    func sendPointerButton(_ button: UInt8, down: Bool, x: Int, y: Int) {
        _ = write(QDSK.inputFrame(kind: .button,
                                  x: Int32(x), y: Int32(y),
                                  a: UInt32(button),
                                  b: down ? 1 : 0))
    }

    /// `delta` is a signed wheel amount in units of 120 per notch.
    ///
    /// The horizontal flag is bit 0 of `b` (`kInputWheelHorizontal == 0x0001` on
    /// the host). It used to be written as 0x0002 here, which the host reads as
    /// "no flags" — so a horizontal swipe scrolled vertically instead.
    func sendWheel(delta: Int32, x: Int, y: Int, horizontal: Bool = false) {
        // `delta` is a Windows wheel delta: +120 is one notch forward (content
        // moves up), -120 one notch back. The host forwards it unchanged into
        // `MOUSEEVENTF_WHEEL`'s `mouseData`, so no sign fix-up is needed here.
        //
        // `horizontal` is accepted but cannot work on this connection today: the
        // host's non-relative path drops it outright (`session.cpp`: `if
        // (horizontal) break;` — "legacy wire format has no horizontal wheel"),
        // and horizontal needs `kCapRelPointer`. We deliberately do not request
        // that capability, because granting it also turns `kind == 0` into a
        // relative move, and `FramebufferView` sends absolute coordinates. So the
        // flag is correct on the wire and simply ignored on the far end; it is
        // kept so that enabling relative pointer later needs no client change.
        _ = write(QDSK.inputFrame(kind: .wheel,
                                  x: Int32(x), y: Int32(y),
                                  a: UInt32(bitPattern: delta),
                                  b: horizontal ? 0x0001 : 0))
    }

    func sendKey(virtualKey: UInt16, down: Bool) {
        _ = write(QDSK.inputFrame(kind: .key,
                                  a: UInt32(virtualKey),
                                  b: down ? 1 : 0))
    }

    // MARK: Frame-level adapters
    //
    // `FramebufferView` speaks the VNC vocabulary: a pointer arrives as one
    // 8-bit button mask (bit 0 left, bit 1 middle, bit 2 right), and a key
    // arrives as an X11 keysym. QDSK speaks a different vocabulary: discrete
    // button events carrying one button index, and Windows virtual-key codes.
    //
    // These two adapters exist so `FramebufferView` needs no branch on protocol
    // and no knowledge of either dialect. Doing the translation here also keeps
    // it next to the frame builder that has to agree with it.

    /// Existing button state, so a mask can be diffed into discrete events.
    ///
    /// A mask alone cannot say *which* button changed, and the host wants press /
    /// release per button. Diffing against the last mask is what recovers that,
    /// and it is why this is stored rather than derived.
    private var lastButtonMask: UInt8 = 0

    /// The most recent geometry the UI asked for, kept so it can be replayed
    /// once the host is willing to accept it (i.e. after `FT_ACK`).
    private var pendingViewport: (width: UInt16, height: UInt16)?

    /// The delayed send of a settled geometry (see `queueViewportSend`), kept so
    /// the next layout pass can cancel it before it reaches the host.
    private var viewportSendWork: DispatchWorkItem?

    /// Every geometry put on the wire this session. The host replies to each
    /// accepted `FT_VIEWPORT` with a new `FT_HELLO`, and `.hello` retries the
    /// pending request, so without this the two sides ping-pong forever and no
    /// frame is ever produced. A set (rather than a single slot) covers the
    /// A, B, A case. Cleared on reconnect and whenever the UI asks for a new
    /// box.
    private var sentViewports: Set<ViewportKey> = []

    /// Translates one VNC pointer event (absolute position + button mask) into a
    /// QDSK move plus any button transitions the mask implies.
    func sendPointer(buttonMask: UInt8, x: Int, y: Int) {
        sendPointerMove(x: x, y: y)

        let changed = buttonMask ^ lastButtonMask
        guard changed != 0 else { return }

        // VNC packs the three buttons into bits 0/1/2 as left/middle/right, but
        // QDSK numbers them 1=left, 2=right, 3=middle — note that right and
        // middle are swapped relative to VNC's bit order, and that 0 is not a
        // valid button. Using the bit index as the button id would send 0 for a
        // left click (undefined on the host) and report a middle click as a left
        // one. The table below is the only correct translation.
        let buttonForBit: [UInt8] = [
            1,   // bit 0: VNC left   -> QDSK 1 left
            3,   // bit 1: VNC middle -> QDSK 3 middle
            2    // bit 2: VNC right  -> QDSK 2 right
        ]

        for bitIndex in 0..<3 {
            let bit = UInt8(1) << UInt8(bitIndex)
            guard changed & bit != 0 else { continue }
            let down = buttonMask & bit != 0
            sendPointerButton(buttonForBit[bitIndex], down: down, x: x, y: y)
        }

        // Bits 3 and 4 are not buttons at all: VNC encodes a scroll notch as a
        // press of "wheel up" / "wheel down" followed by its release. QDSK has a
        // real wheel event, so the press becomes one notch and the release is
        // consumed — which is why the old code's `for 0..<3` silently threw
        // every scroll away.
        //
        // Sign: the host's absolute path copies this delta straight into
        // `MOUSEEVENTF_WHEEL`'s `mouseData`, where POSITIVE means rotated forward
        // (away from the user, content scrolls up). So VNC's wheel-up notch is
        // +120 and wheel-down is -120 — the opposite of the naive reading.
        for (bit, delta) in [(UInt8(1) << 3, Int32(120)),
                             (UInt8(1) << 4, Int32(-120))] {
            guard changed & bit != 0, buttonMask & bit != 0 else { continue }
            sendWheel(delta: delta, x: x, y: y)
        }

        lastButtonMask = buttonMask
    }

    /// Translates one X11 keysym into a Windows virtual-key code.
    ///
    /// Only the part of the keysym space an on-screen or hardware keyboard can
    /// actually produce is mapped. An unmapped keysym is dropped rather than
    /// guessed: sending a wrong virtual key types a wrong character, which is
    /// worse than a keystroke that does nothing.
    func sendKey(keysym: UInt32, down: Bool) {
        guard let virtualKey = Self.virtualKey(forKeysym: keysym) else { return }
        sendKey(virtualKey: virtualKey, down: down)
    }

    /// Maps an X11 keysym to a Windows virtual-key code.
    ///
    /// Returns nil for anything not in the table. See `sendKey(keysym:down:)`
    /// for why silence beats a guess.
    static func virtualKey(forKeysym keysym: UInt32) -> UInt16? {
        // Printable ASCII travels unchanged: X11 keysyms for 0x20…0x7E are the
        // ASCII codes, and Windows virtual-key codes for letters and digits are
        // their uppercase ASCII too. Lowercase letters must be uppercased —
        // `VK_A` is 0x41 and there is no separate lowercase code; the shift
        // state is the modifier, not the code.
        switch keysym {
        case 0x20...0x7E:
            let scalar = Character(UnicodeScalar(UInt8(keysym)))
            let upper = String(scalar).uppercased().unicodeScalars.first
            if let upper = upper, upper.value <= 0x7E, upper.value >= 0x20 {
                return UInt16(upper.value)
            }
            return UInt16(keysym)
        default:
            break
        }

        switch keysym {
        // Editing and whitespace.
        case 0xFF0D: return 0x0D   // Return
        case 0xFF09: return 0x09   // Tab
        case 0xFF1B: return 0x1B   // Escape
        case 0xFF08: return 0x08   // BackSpace
        case 0xFFFF: return 0x2E   // Delete
        case 0xFF63: return 0x2D   // Insert
        case 0xFF50: return 0x24   // Home
        case 0xFF57: return 0x23   // End
        case 0xFF55: return 0x21   // Prior / PageUp
        case 0xFF56: return 0x22   // Next / PageDown
        case 0xFF51: return 0x25   // Left
        case 0xFF52: return 0x26   // Up
        case 0xFF53: return 0x27   // Right
        case 0xFF54: return 0x28   // Down
        // Modifiers.
        case 0xFFE1, 0xFFE2: return 0x10   // Shift_L / Shift_R
        case 0xFFE3, 0xFFE4: return 0x11   // Control_L / Control_R
        case 0xFFE9, 0xFFEA: return 0x12   // Alt_L / Alt_R
        case 0xFFEB, 0xFFEC: return 0x5B   // Super_L / Super_R -> Left Win
        case 0xFFE5: return 0x14            // Caps_Lock
        case 0xFF7F: return 0x91            // Num_Lock
        case 0xFF14: return 0x91            // Scroll_Lock
        // Function keys F1…F12 are evenly spaced in the keysym range.
        case 0xFFBE...0xFFC9:
            return UInt16(0x70 + (keysym - 0xFFBE))
        // Keypad, for a numeric pad on a hardware keyboard.
        case 0xFF95: return 0x60   // KP_Home / KP_0 region
        case 0xFFB0...0xFFB9:
            return UInt16(0x60 + (keysym - 0xFFB0))
        case 0xFFAA: return 0x6A   // KP_Multiply
        case 0xFFAB: return 0x6B   // KP_Add
        case 0xFFAD: return 0x6D   // KP_Subtract
        case 0xFFAF: return 0x6F   // KP_Divide
        case 0xFF8D: return 0x0D   // KP_Enter
        case 0xFFAE: return 0x6E   // KP_Decimal
        default: return nil
        }
    }

    /// Sends a run of UTF-8 text as FT_TEXT.
    ///
    /// Gated on the unicode-text capability: the host counts an ungranted text
    /// frame as dropped and never answers, so a paste would vanish.
    func sendText(_ text: String) {
        guard capabilityState.grants(.unicodeText) else { return }
        let bytes = Array(text.utf8)
        guard !bytes.isEmpty else { return }

        // FT_TEXT carries at most 16 KiB. The Android client refuses anything
        // longer outright, but that limit belongs to its single-line input box,
        // not to the protocol: the host injects each FT_TEXT frame on its own
        // (`HandleText` → `InjectUtf8Text`), with no notion of a "whole string".
        // So splitting is legal and strictly better than dropping — pasting a
        // file used to look like the clipboard did nothing at all.
        //
        // The cut is made on a UTF-8 sequence boundary, never mid-character: each
        // chunk is decoded independently by the host, so a split multi-byte
        // character would arrive as two replacement characters. Byte value
        // 0b10xxxxxx is *only* ever a continuation byte, so walking backwards
        // while one is found lands exactly on the start of the next character.
        //
        // One side effect worth knowing: the host logs each FT_TEXT body verbatim
        // (`session.cpp`, `Log(0, ..., std::string(p, len))`). Ten chunks of a
        // pasted file are ten full copies in the host log, so this path is for
        // clipboard-sized text; bulk data belongs in the file channel.
        let limit = 16_384
        if bytes.count > limit {
            let frames = (bytes.count + limit - 1) / limit
            log("剪贴板 \(bytes.count) 字节，超过单帧 \(limit) 上限，将分 \(frames) 帧发送")
        }
        var start = 0
        while start < bytes.count {
            var end = min(start + limit, bytes.count)
            if end < bytes.count {
                while end > start, (bytes[end] & 0xC0) == 0x80 {
                    end -= 1
                }
                // A single character larger than the whole budget cannot be split
                // any further; drop it rather than sending an invalid sequence.
                if end == start { break }
            }
            _ = write(QDSK.frame(type: .text, body: Data(bytes[start..<end])))
            start = end
        }
    }

    // MARK: Writing

    /// Queues one complete frame. Returns false when the socket is gone.
    ///
    /// Called from any thread: the send itself is thread-safe on `NWConnection`.
    @discardableResult
    private func write(_ frame: Data) -> Bool {
        guard let connection = connection, isEstablished else { return false }
        connection.send(content: frame, completion: .contentProcessed { [weak self] error in
            guard let error = error, let self = self else { return }
            self.stateQueue.async {
                self.log("发送失败：\(Self.describe(error))")
            }
        })
        return true
    }

    /// Whether the socket is in a state that can carry a write.
    ///
    /// This is on the hot input path — every touch sample calls it — so it is
    /// kept to one uncontended `NSLock` acquire and no allocation. Contention is
    /// against the stats publisher only, which is not on the touch path.
    private var isEstablished: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        // `authenticated` rather than `_isConnected`: the latter only becomes
        // true on FT_HELLO, but the frames that must go out between FT_ACK and
        // FT_HELLO — FT_CAPS and the replayed FT_VIEWPORT — are exactly the ones
        // this gate used to swallow. The host is willing to accept them there
        // and is the authority on whether the session still exists.
        return _isConnected || authenticated
    }

    // MARK: State helpers

    private var isAuthenticated: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return authenticated
    }

    private func setAuthenticated(_ value: Bool) {
        stateLock.lock()
        authenticated = value
        stateLock.unlock()
    }

    private func setCapabilityState(_ state: QDSKCapabilityState) {
        stateLock.lock()
        _capabilityState = state
        stateLock.unlock()
        let granted: QDSKCapabilities
        switch state {
        case .negotiated(let caps): granted = caps
        case .unknown: granted = []
        }
        DispatchQueue.main.async { [weak self] in
            self?.onCapabilities?(granted)
        }
    }

    private func setConnected(_ connected: Bool) {
        stateLock.lock()
        _isConnected = connected
        stateLock.unlock()
    }

    private func report(state: QDSKConnectionState, log message: String?) {
        if let message = message { self.log(message) }
        DispatchQueue.main.async { [weak self] in
            self?.onStateChange?(state)
        }
    }

    private func log(_ message: String) {
        DispatchQueue.main.async { [weak self] in
            self?.onLog?(message)
        }
    }

    private func fail(_ message: String) {
        // Mark the session dead *before* tearing the socket down. `closeTransport`
        // only nils `connection`; the receive loop also guards on `isClosed` and
        // would otherwise keep re-arming itself after a fatal frame until the
        // next `startReceiving` call noticed the nil. Today that nil happens to be
        // enough, but the safety depended on argument order in three call sites --
        // setting the flag makes it independent of that.
        isClosed = true
        setConnected(false)
        report(state: .failed(message), log: nil)
        closeTransport()
        // A failed session must not leave the audio engine holding the device.
        // `fail` is reached from FT_BYE and from transport errors, both of which
        // can happen while sound is playing.
        stopAudio()
    }

    /// Tears the audio player down and forgets any latched failure.
    ///
    /// Exists so the three teardown paths (disconnect, transport failure,
    /// `fail`) say the same thing. The player is a `let`, so this stops and
    /// releases its engine rather than building a new one — the same object is
    /// reused by the next `connect`, which is why the failure latch has to be
    /// cleared here and not only in the player.
    private func stopAudio() {
        audioPlayer.stop()
        setAudioFailed(false)
    }

    /// Wires the player's reporting back into the connection's log and status.
    ///
    /// Called on every `connect` rather than once in an initialiser: the closures
    /// capture `self` weakly and are cheap, and re-installing them is how a
    /// previous session's liveness is guaranteed to be irrelevant. Assigning the
    /// same closures again is harmless because they hold no per-session state.
    ///
    /// The failure closure deliberately does nothing but log and latch. Audio is
    /// decoration on a remote-desktop stream and `fail()` would tear down the
    /// socket — turning "no sound" into "session over", which is strictly worse
    /// than no sound.
    private func installAudioCallbacks() {
        audioPlayer.onLog = { [weak self] message in
            self?.log(message)
        }
        audioPlayer.onFailure = { [weak self] message in
            guard let self = self else { return }
            self.setAudioFailed(true)
            // `report(state:)` is NOT sent: the session is still healthy. The
            // log line is the user-visible signal, and `audioFailed` lets the UI
            // put a muted badge next to the connection if it wants one.
            self.log("音频不可用（视频继续）：\(message)")
        }
    }

    private func closeTransport() {
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        connection = nil
    }

    // MARK: Statistics

    /// Reads the `paused=0|1` field out of an FT_STATS line
    /// (`fps=..|enc=..|...|paused=1`). Absent or malformed means "not paused",
    /// so an older host keeps working unchanged.
    static func hostPausedFlag(inStatsLine line: String) -> Bool {
        for field in line.split(separator: "|") {
            let parts = field.split(separator: "=", maxSplits: 1)
            if parts.count == 2, parts[0] == "paused" {
                return parts[1] == "1"
            }
        }
        return false
    }

    private func publishStatsIfDue() {
        let elapsed = Date().timeIntervalSince(statsWindowStart)
        guard elapsed >= 1.0 else { return }
        stats.framesPerSecond = Double(statsWindowFrames) / elapsed
        stats.megabitsPerSecond = Double(statsWindowBytes) * 8.0 / elapsed / 1_000_000.0
        statsWindowFrames = 0
        statsWindowBytes = 0
        statsWindowStart = Date()
        sendPingIfDue()
        let snapshot = stats
        DispatchQueue.main.async { [weak self] in
            self?.onStats?(snapshot)
        }
    }

    /// Sends one FT_CTRL ping per stats tick (about once a second) so the
    /// stats panel can show a real round-trip time for QDSK sessions. The
    /// host (power_rpc.cpp, kCtrlPing) answers with the same request id.
    private func sendPingIfDue() {
        guard isAuthenticated, capabilityState.grants(.control) else { return }
        let now = Date()
        // Replies that never arrive must not pile up: keep the table small.
        if pendingPings.count > 8 {
            pendingPings = pendingPings.filter { now.timeIntervalSince($0.value) < 5.0 }
        }
        let requestID = makeRequestID()
        if write(QDSK.controlFrame(op: .ping, requestID: requestID)) {
            pendingPings[requestID] = now
        }
    }

    private func handlePingReply(_ message: QDSKControlMessage) {
        guard message.op == .ping, message.isReply,
              let sent = pendingPings.removeValue(forKey: message.requestID) else { return }
        let rtt = Date().timeIntervalSince(sent) * 1000.0
        if rtt >= 0 { stats.latencyMs = rtt }
    }
}

// MARK: - H.264 decoder

/// Decodes one Annex-B access unit at a time.
///
/// `VTDecompressionSession` requires the format description (SPS/PPS) before it
/// will decode anything, and the host sends those in-band as part of the first
/// keyframe. So the first keyframe is scanned for parameter sets, the session is
/// created from them, and only then is that frame decoded — otherwise the
/// opening seconds are a black screen even though frames are arriving.
final class QDSKVideoDecoder {

    private var session: VTDecompressionSession?
    private var formatDescription: CMVideoFormatDescription?
    /// Codec of the stream this decoder was built for (0 = H.264, 1 = HEVC),
    /// used for parameter-set scanning and diagnostics wording.
    private var codec: UInt16 = QDSKHelloInfo.codecH264
    /// Frames decoded so far, exposed for the diagnostics line.
    private(set) var decodedCount: UInt64 = 0
    /// Failed frames in a row; cleared by any picture that comes through.
    private var consecutiveFailures = 0
    /// Set by the owner so decoder diagnostics reach the log the Settings panel
    /// shows.
    var log: ((String) -> Void)?
    /// Set by the owner: the stream cannot be decoded any more, rebuild from the
    /// next keyframe.
    var onGiveUp: (() -> Void)?
    /// Failed frames in a row before the decoder admits defeat.
    private static let maxConsecutiveFailures = 30

    /// Decodes `annexB` and returns a finished image, or nil when the frame
    /// carried no picture (a parameter-set-only keyframe) or could not decode.
    func decode(_ annexB: Data,
                isKeyframe: Bool,
                codec: UInt16 = QDSKHelloInfo.codecH264) -> CGImage? {
        if formatDescription == nil {
            guard isKeyframe,
                  let description = Self.makeFormatDescription(from: annexB, codec: codec) else {
                // Nothing decodable yet. Dropping is correct: feeding a delta
                // frame to a session that does not exist would just fail.
                return nil
            }
            self.codec = codec
            formatDescription = description
            guard makeSession(description) else { return nil }
        }

        guard let description = formatDescription, let session = session else { return nil }

        // The wire format is Annex-B: `common.h` documents `FT_VIDEO` as "one
        // encoded access unit, Annex-B" and every unit starts with a start code.
        // The format description above declares `nalUnitHeaderLength: 4`, i.e.
        // AVCC length prefixes, so the buffer has to be converted here. Handing
        // VT the raw Annex-B makes it read `00 00 00 01` as a one-byte NAL
        // length, fail every frame, and the picture stays black while
        // `framesReceived` keeps climbing.
        guard let avcc = Self.annexBToAVCC(annexB) else { return nil }

        var blockBuffer: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: avcc.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: avcc.count,
            flags: 0,
            blockBufferOut: &blockBuffer)
        guard status == kCMBlockBufferNoErr, let block = blockBuffer else { return nil }

        status = avcc.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(with: base,
                                                 blockBuffer: block,
                                                 offsetIntoDestination: 0,
                                                 dataLength: avcc.count)
        }
        guard status == kCMBlockBufferNoErr else { return nil }

        var sampleBuffer: CMSampleBuffer?
        var sampleSize = avcc.count
        status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: description,
            sampleCount: 1,
            sampleTimingEntryCount: 0,
            sampleTimingArray: nil,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer)
        guard status == kCMBlockBufferNoErr, let sample = sampleBuffer else { return nil }

        var image: CGImage?
        let flags = VTDecodeFrameFlags(rawValue: 0)
        var outFlags = VTDecodeInfoFlags(rawValue: 0)
        let decoded = VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sample,
            flags: flags,
            infoFlagsOut: &outFlags) { [weak self] status, _, imageBuffer, _, _ in
                guard status == noErr, let imageBuffer = imageBuffer else {
                    self?.noteDecodeFailure(status)
                    return
                }
                var created: CGImage?
                VTCreateCGImageFromCVPixelBuffer(imageBuffer, options: nil, imageOut: &created)
                image = created
                self?.decodedCount &+= 1
                self?.consecutiveFailures = 0
            }
        guard decoded == noErr else { return nil }

        // VTDecompressionSessionDecodeFrame is asynchronous: it returns as soon
        // as the frame is queued, and the output handler runs later on VT's own
        // queue. Without this barrier `return image` below always runs first and
        // returns nil — every frame dropped, the session looking perfectly
        // healthy (handshake done, stats ticking, logs normal) while the user
        // stares at a black screen.
        //
        // Blocking here is acceptable because `decode` is only ever called from
        // `decodeQueue`, which is serial and already off the receive path. The
        // call is also what drains the pending frames: the handler above runs
        // synchronously inside it, so `image` is populated by the time it
        // returns.
        VTDecompressionSessionWaitForAsynchronousFrames(session)

        return image
    }

    // MARK: Failure handling

    /// Records one failed frame.
    ///
    /// Rate-limited on purpose: a stream that cannot be decoded fails on every
    /// frame, and one line per frame would bury the handshake lines this log
    /// exists for. After `maxConsecutiveFailures` frames in a row the owner is
    /// asked to drop the decoder, so the next keyframe rebuilds the session from
    /// its own parameter sets — a stream that lost its SPS repairs itself
    /// instead of staying black until the user reconnects.
    private func noteDecodeFailure(_ status: OSStatus) {
        consecutiveFailures += 1
        let name = codec == QDSKHelloInfo.codecHEVC ? "HEVC" : "H.264"
        if consecutiveFailures == 1 || consecutiveFailures % 30 == 0 {
            log?("\(name) 解码失败 status=\(status)，连续 \(consecutiveFailures) 帧")
        }
        guard consecutiveFailures >= Self.maxConsecutiveFailures else { return }
        consecutiveFailures = 0
        log?("\(name) 连续 \(Self.maxConsecutiveFailures) 帧解码失败，丢弃解码器等下一个 IDR")
        onGiveUp?()
    }

    // MARK: Annex-B to AVCC

    /// Rewrites Annex-B (start codes `00 00 01` / `00 00 00 01`) into the
    /// length-prefixed layout the format description declares.
    ///
    /// The host sends Annex-B (see `common.h` on `FT_VIDEO`), the parameter-set
    /// scan above already looks for start codes, and the Android client parses
    /// the same layout — only this decoder pretended otherwise by declaring
    /// `nalUnitHeaderLength: 4` while feeding the raw buffer.
    ///
    /// Returns nil when the access unit contains no NAL unit at all.
    static func annexBToAVCC(_ annexB: Data) -> Data? {
        let bytes = [UInt8](annexB)
        var out = Data(capacity: bytes.count)
        var units = 0
        var i = 0
        while i + 3 <= bytes.count {
            let startLength: Int
            if i + 4 <= bytes.count, bytes[i] == 0, bytes[i + 1] == 0,
               bytes[i + 2] == 0, bytes[i + 3] == 1 {
                startLength = 4
            } else if bytes[i] == 0, bytes[i + 1] == 0, bytes[i + 2] == 1 {
                startLength = 3
            } else {
                i += 1
                continue
            }

            let unitStart = i + startLength
            var unitEnd = bytes.count
            var j = unitStart
            while j + 3 <= bytes.count {
                if j + 4 <= bytes.count, bytes[j] == 0, bytes[j + 1] == 0,
                   bytes[j + 2] == 0, bytes[j + 3] == 1 {
                    unitEnd = j
                    break
                }
                if bytes[j] == 0, bytes[j + 1] == 0, bytes[j + 2] == 1 {
                    unitEnd = j
                    break
                }
                j += 1
            }

            let length = unitEnd - unitStart
            // A start code with nothing behind it is dropped rather than sent as
            // a zero-length NAL, which VT would reject.
            if length > 0 {
                out.append(UInt8((length >> 24) & 0xFF))
                out.append(UInt8((length >> 16) & 0xFF))
                out.append(UInt8((length >> 8) & 0xFF))
                out.append(UInt8(length & 0xFF))
                out.append(contentsOf: bytes[unitStart..<unitEnd])
                units += 1
            }
            i = unitEnd
        }
        return units > 0 ? out : nil
    }

    // MARK: Session

    private func makeSession(_ description: CMVideoFormatDescription) -> Bool {
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String:
                Int(kCVPixelFormatType_32BGRA),
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]
        // Require the hardware decoder on real devices (lower latency, no CPU
        // decode); fall back to the default decoder where that is unavailable
        // (simulator).
        let hardwareSpec: [CFString: Any] = [
            kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: true,
        ]
        var created: VTDecompressionSession?
        var status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: description,
            decoderSpecification: hardwareSpec as CFDictionary,
            imageBufferAttributes: attributes as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &created)
        if status != noErr || created == nil {
            created = nil
            status = VTDecompressionSessionCreate(
                allocator: kCFAllocatorDefault,
                formatDescription: description,
                decoderSpecification: nil,
                imageBufferAttributes: attributes as CFDictionary,
                outputCallback: nil,
                decompressionSessionOut: &created)
        }
        guard status == noErr, let created = created else { return false }
        session = created
        // Real-time hint: VideoToolbox may drop a late frame instead of
        // buffering it for output reordering. This decoder only feeds the
        // settings-panel preview (the display path uses AVSampleBufferDisplayLayer
        // and never reaches this class), so the hint is purely
        // about not letting preview work queue up.
        VTSessionSetProperty(created,
                             key: kVTDecompressionPropertyKey_RealTime,
                             value: kCFBooleanTrue)
        return true
    }

    // MARK: Parameter sets

    /// Scans an Annex-B access unit for the codec's parameter sets and builds
    /// a format description from them: SPS (7) + PPS (8) for H.264, or
    /// VPS (32) + SPS (33) + PPS (34) for HEVC.
    ///
    /// The host sends both in-band with every keyframe, so no out-of-band
    /// configuration is needed. Returns nil when either is missing — a keyframe
    /// without parameter sets cannot start a decoder.
    static func makeFormatDescription(from annexB: Data,
                                      codec: UInt16 = QDSKHelloInfo.codecH264) -> CMVideoFormatDescription? {
        let isHEVC = codec == QDSKHelloInfo.codecHEVC
        let types: [UInt8] = isHEVC ? [32, 33, 34] : [7, 8]
        var parameterSets: [[UInt8]] = []
        for type in types {
            let set = isHEVC ? findHEVCNALUnit(type: type, in: annexB)
                             : findNALUnit(type: type, in: annexB)
            if let set = set {
                parameterSets.append(set)
            }
        }
        guard parameterSets.count == types.count else { return nil }

        // The pointers handed to VideoToolbox must stay valid for the whole
        // call, so the sets are copied into ONE flat allocation and sliced
        // inside it. Taking `baseAddress` from a nested `withUnsafeBufferPointer`
        // would let the pointer escape the closure it came from, which is
        // undefined behaviour even though it usually appears to work.
        let totalBytes = parameterSets.reduce(0) { $0 + $1.count }
        let flat = UnsafeMutablePointer<UInt8>.allocate(capacity: totalBytes)
        defer { flat.deallocate() }

        var offsets: [Int] = []
        var sizes: [Int] = []
        var cursor = 0
        for set in parameterSets {
            offsets.append(cursor)
            sizes.append(set.count)
            set.withUnsafeBufferPointer { inner in
                if let base = inner.baseAddress {
                    flat.advanced(by: cursor).update(from: base, count: inner.count)
                }
            }
            cursor += set.count
        }

        // The CMVideoFormatDescriptionCreate* calls only read the parameter
        // sets, so hand them immutable views of `flat`. Converting once
        // outside the `map` keeps the per-element closure a plain pointer
        // addition instead of a fresh `UnsafePointer` rebind on every iteration.
        let readOnlyBase = UnsafePointer<UInt8>(flat)
        var pointers: [UnsafePointer<UInt8>] = offsets.map { readOnlyBase.advanced(by: $0) }

        var description: CMVideoFormatDescription?
        let status: OSStatus = pointers.withUnsafeMutableBufferPointer { pointerBuffer in
            sizes.withUnsafeBufferPointer { sizeBuffer in
                if isHEVC {
                    return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                        allocator: kCFAllocatorDefault,
                        parameterSetCount: pointerBuffer.count,
                        parameterSetPointers: pointerBuffer.baseAddress!,
                        parameterSetSizes: sizeBuffer.baseAddress!,
                        nalUnitHeaderLength: 4,
                        extensions: nil,
                        formatDescriptionOut: &description)
                }
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: pointerBuffer.count,
                    parameterSetPointers: pointerBuffer.baseAddress!,
                    parameterSetSizes: sizeBuffer.baseAddress!,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &description)
            }
        }
        guard status == noErr else { return nil }
        return description
    }

    /// Finds one NAL unit of `type` in an Annex-B buffer.
    ///
    /// Handles both 3-byte (`00 00 01`) and 4-byte (`00 00 00 01`) start codes,
    /// because encoders use either and the host does not promise one.
    static func findNALUnit(type: UInt8, in data: Data) -> [UInt8]? {
        let bytes = [UInt8](data)
        var index = 0
        while index + 3 < bytes.count {
            var headerLength = 0
            if bytes[index] == 0, bytes[index + 1] == 0, bytes[index + 2] == 1 {
                headerLength = 3
            } else if index + 4 < bytes.count,
                      bytes[index] == 0, bytes[index + 1] == 0,
                      bytes[index + 2] == 0, bytes[index + 3] == 1 {
                headerLength = 4
            }
            guard headerLength > 0 else {
                index += 1
                continue
            }
            let nalStart = index + headerLength
            guard nalStart < bytes.count else { return nil }
            let nalType = bytes[nalStart] & 0x1F
            if nalType == type {
                // The unit runs to the next start code, or to the end.
                var end = bytes.count
                var scan = nalStart + 1
                while scan + 2 < bytes.count {
                    if bytes[scan] == 0, bytes[scan + 1] == 0,
                       bytes[scan + 2] == 1 || (bytes[scan + 2] == 0
                                                && scan + 3 < bytes.count
                                                && bytes[scan + 3] == 1) {
                        end = scan
                        break
                    }
                    scan += 1
                }
                return Array(bytes[nalStart..<end])
            }
            index = nalStart
        }
        return nil
    }

    /// Finds one HEVC NAL unit of `type` (32 VPS, 33 SPS, 34 PPS) in an
    /// Annex-B buffer. HEVC encodes `nal_unit_type` in bits 1–6 of the first
    /// header byte (`forbidden_zero_bit(1) | nal_unit_type(6) | ...`), unlike
    /// H.264's low 5 bits, so this cannot reuse `findNALUnit`.
    static func findHEVCNALUnit(type: UInt8, in data: Data) -> [UInt8]? {
        let bytes = [UInt8](data)
        var index = 0
        while index + 3 < bytes.count {
            var headerLength = 0
            if bytes[index] == 0, bytes[index + 1] == 0, bytes[index + 2] == 1 {
                headerLength = 3
            } else if index + 4 < bytes.count,
                      bytes[index] == 0, bytes[index + 1] == 0,
                      bytes[index + 2] == 0, bytes[index + 3] == 1 {
                headerLength = 4
            }
            guard headerLength > 0 else {
                index += 1
                continue
            }
            let nalStart = index + headerLength
            guard nalStart < bytes.count else { return nil }
            let nalType = (bytes[nalStart] >> 1) & 0x3F
            if nalType == type {
                var end = bytes.count
                var scan = nalStart + 1
                while scan + 2 < bytes.count {
                    if bytes[scan] == 0, bytes[scan + 1] == 0,
                       bytes[scan + 2] == 1 || (bytes[scan + 2] == 0
                                                && scan + 3 < bytes.count
                                                && bytes[scan + 3] == 1) {
                        end = scan
                        break
                    }
                    scan += 1
                }
                return Array(bytes[nalStart..<end])
            }
            index = nalStart
        }
        return nil
    }
}
