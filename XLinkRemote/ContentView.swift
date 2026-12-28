//
//  ContentView.swift
//  XLinkRemote
//
//  Top-level screen and the app's single source of connection state.
//
//  ============================ WHY ONE OBJECT ==============================
//  `RFBConnection` is a class with callbacks; SwiftUI wants observable values.
//  Rather than expose the connection directly (and have callbacks fire while a
//  view is mid-update), this view owns the connection and copies what it needs
//  into `@State`. That keeps every SwiftUI read on the main actor and every
//  mutation of the connection on the connection's own queue.
//
//  The screen shown is either the connect form or the remote screen, decided by
//  `state`. There is no navigation stack around the remote screen: when it is
//  up, it should own the whole display.
//

import SwiftUI
import UIKit
import CoreGraphics

// MARK: - ContentView

struct ContentView: View {

    /// Owned here rather than inside ShellView: the tunnel needs fresh gateway
    /// tickets while the remote screen has already replaced the shell.
    @StateObject private var account = AccountModel()
    @State private var settings = SettingsStore.load()
    /// Client-side QTGW relay for an account device without a published port.
    /// The native QDSK connection only ever talks to 127.0.0.1:<localPort>.
    @State private var xtunTunnel: XtunTunnel?
    /// P4: 直连（P2P）内核是否已启动/在跑。置位后 stopTunnel 负责把它停掉。
    @State private var directKernelOn = false
    /// 每次连接/拆除自增：异步的直连启动回调只有代次一致时才允许生效。
    @State private var connectEpoch = 0
    /// 直连中断时回退 QTGW 中继所需的原始路由与签票闭包。
    @State private var fallbackRoute: XtunRoute?
    @State private var fallbackProvider: XtunTicketProvider?
    /// 直连建立后每 2 秒查询内核状态，发现内核退出/回退就切回中继。
    @State private var directWatchdog: Task<Void, Never>?
    /// 被控端是否把鼠标指针画进了视频帧（FT_CAPS 的 kCapCursorInFrame）。
    /// 为 true 时隐藏本地叠加的光标箭头，避免屏幕上出现两个鼠标。
    @State private var hostDrawsCursor = false
    @State private var connectionState: RFBConnectionState = .idle
    @State private var logLines: [String] = []
    /// Carries frames to the view outside SwiftUI state: see `FrameRelay`.
    @StateObject private var frameRelay = FrameRelay()
    @State private var framebufferSize = CGSize.zero
    @State private var clipboardMessage: String?

    /// Whether the software keyboard is up. Owned here because the menu button
    /// shows it and the picture has to make room for it; the framebuffer view
    /// reports the transitions.
    @State private var isKeyboardVisible = false
    /// 是否连接了外接键盘（GameController 检测），供菜单提示。
    @State private var hardwareKeyboardAttached = false
    /// 被控端正在显示 UAC/锁屏等安全桌面（QDSK FT_STATS paused=1），画面暂停。
    @State private var hostPaused = false
    /// 本次 QDSK 会话是否使用硬件直通显示（连接时由设置决定，会话内不切换，
    /// 避免通道与显示层不同步）。下次连接生效。
    @State private var sessionHardwareVideo = true

    /// Latest telemetry snapshot from the connection. Written only by the
    /// `onStats` callback, which `RFBConnection` always delivers on the main
    /// queue, so this is never mutated from the network queue.
    @State private var stats = RFBStats()

    /// Which panel, if any, is open. A single optional rather than one `Bool`
    /// per panel: two `Bool`s can both be true on the same run-loop turn, and
    /// SwiftUI then presents one sheet and silently drops the other.
    @State private var destination: RemoteDestination?

    /// The native QDSK transport, created on the first direct connection and
    /// kept for the life of the view.
    ///
    /// ============================ WHY THIS IS OPTIONAL ====================
    /// A VNC session has no QDSK transport at all, and building one would open a
    /// second socket to a port that is not listening. So it is created lazily on
    /// the first `remoteProtocol == .qdsk` connect and merely disconnected (not
    /// discarded) when the session ends — reusing it keeps the request-id
    /// counter monotonic across reconnects, which matters because the host
    /// correlates replies by id.
    @State private var qdskConnection: QDSKConnection?

    /// The protocol the live session is speaking, captured at connect time.
    ///
    /// Kept separate from `settings.remoteProtocol` for the same reason
    /// `connectedHost` is separate from `settings.host`: the picker stays
    /// editable while connected, and the live session must not change protocol
    /// underneath itself just because someone tapped the other option.
    @State private var activeProtocol: RemoteProtocol = .vnc

    /// QDSK state, mirroring the RFB one. Two sets rather than one shared set
    /// because the two state machines have different cases and merging them
    /// would mean a mapping function that can only lose information.
    @State private var qdskState: QDSKConnectionState = .idle
    @State private var qdskStats = QDSKStats()

    /// The address actually dialled, captured at `startConnection`. Kept apart
    /// from `settings.host` on purpose: the field is editable while a session is
    /// live, and the panel must keep naming the machine that is on screen.
    @State private var connectedHost = ""

    /// When the current session became usable, for the panel's 连接时间 row.
    /// Cleared when the session ends so a reconnect starts from zero.
    @State private var connectedAt: Date?

    /// Held in a StateObject-like box so it is created exactly once and never
    /// re-created by a SwiftUI body re-evaluation.
    @State private var connection: RFBConnection? = nil

    var body: some View {
        Group {
            if isShowingRemote {
                remoteScreen
            } else {
                ShellView(
                    account: account,
                    settings: $settings,
                    state: connectionState,
                    qdskState: qdskState,
                    logLines: logLines,
                    onConnect: startConnection,
                    onCancel: stopConnection,
                    onRequestConnect: connectDirect)
            }
        }
        // 接管远程桌面时的系统界面：隐藏状态栏与底部 Home 指示条，并把屏幕边缘手势
        // 改为「二次滑动才触发」（防滑动画面时误触回主屏/多任务）。必须挂在窗口根视图
        // 这一层才会被系统采纳；离开远程画面（回到设备/登录页）自动恢复系统默认。
        .persistentSystemOverlays(isShowingRemote && settings.remoteHideSystemChrome ? .hidden : .automatic)
        .defersSystemGestures(on: isShowingRemote && settings.remoteHideSystemChrome ? .all : [])
        .onAppear {
            if connection == nil {
                connection = makeConnection()
            }
            // Seed the frozen protocol from the saved preference, so the corner
            // dot and the panel host describe the protocol the picker is on even
            // before the first connection. Without this the app would sit on the
            // `.vnc` default while the form claims QDSK.
            if !isShowingRemote {
                activeProtocol = settings.remoteProtocol
            }
        }
        .task(id: account.phase) {
            if account.phase == .signedIn {
                if let adopted = await ProfileSync.shared.syncOnSignIn(account: account,
                                                                       local: settings.virtualProfiles) {
                    applyCloudProfiles(adopted)
                }
            } else {
                ProfileSync.shared.reset()
            }
        }
        .onChange(of: settings) { oldValue, newValue in
            // Persist on every edit. Cheap (a plist write of four small values)
            // and means a crash never loses a hand-typed IP address.
            SettingsStore.save(newValue)
            // 画质与帧率 is the one setting that also acts on the live session.
            // `setQualityMode` holds the value until the host has granted the
            // capability, so calling it while disconnected just stores it.
            // 经 QTGW 中继时按上限发送（xtunTunnel 非 nil 即中继隧道）。
            qdskConnection?.setQualityMode(newValue.qualityMode,
                                          relayCapped: xtunTunnel != nil)
            // 虚拟按键方案云端同步：方案变了（本机编辑/新建/删除/重命名）就防抖上传。
            if oldValue.virtualProfiles != newValue.virtualProfiles {
                ProfileSync.shared.schedulePush(account: account, profiles: newValue.virtualProfiles)
            }
        }
    }

    // MARK: 虚拟按键方案云同步（server v6 /api/v1/profiles）

    /// 采用云端方案：替换本地方案；若当前启用的方案不在云端列表里则切到第一个。
    private func applyCloudProfiles(_ profiles: [VirtualControlProfile]) {
        guard !profiles.isEmpty else { return }
        if settings.virtualProfiles != profiles {
            settings.virtualProfiles = profiles
        }
        if !profiles.contains(where: { $0.id.uuidString == settings.activeVirtualProfileID }) {
            settings.activeVirtualProfileID = profiles.first?.id.uuidString ?? ""
        }
    }

    /// The remote screen is shown once frames are actually arriving, not merely
    /// on "connected": an authenticated but blank session is exactly the state
    /// where a user needs to still see the log.
    private var isShowingRemote: Bool {
        switch activeProtocol {
        case .vnc:
            if case .connected = connectionState { return true }
            return false
        case .qdsk:
            if case .connected = qdskState { return true }
            return false
        }
    }

    /// The channel the panels talk to.
    ///
    /// A VNC session gets `UnavailableChannel` — the panels then explain why
    /// their features need a direct connection rather than spinning. A QDSK
    /// session gets the real transport.
    private var qdskChannel: QDSKChannel {
        if activeProtocol == .qdsk, let connection = qdskConnection {
            return connection
        }
        return unavailableChannel
    }

    /// Kept as one stable instance so a panel's capability check cannot race a
    /// freshly built object.
    private static let sharedUnavailable = UnavailableChannel()
    private var unavailableChannel: QDSKChannel { return Self.sharedUnavailable }

    /// Dot colour for the current session. Both protocols funnel through one
    /// function so the corner dot cannot disagree with the panel's status line.
    private var sessionColor: Color {
        switch activeProtocol {
        case .vnc: return connectionState.color
        case .qdsk: return qdskState.color
        }
    }

    /// The numbers the settings panel shows, in whichever protocol's terms.
    ///
    /// `PreferencePanel` was written against `RFBStats`, so the direct session is
    /// converted rather than teaching that panel a second shape. Latency stays
    /// zero because QDSK has no round trip to time.
    private var panelStats: RFBStats {
        switch activeProtocol {
        case .vnc: return stats
        case .qdsk: return qdskStats.asRFBStats
        }
    }

    // MARK: Remote screen

    private var remoteScreen: some View {
        // Nothing in a ZStack that shifts layout: the framebuffer fills the
        // display and both pieces of chrome are overlays. The old top strip is
        // gone -- connection state is now an 8pt dot in the corner, which is all
        // the remote screen needs once it is actually showing pixels.
        FramebufferRepresentable(
            frameRelay: frameRelay,
            framebufferSize: framebufferSize,
            twoFingerTapIsRightClick: settings.twoFingerTapIsRightClick,
            touchpadMode: settings.touchpadMode,
            lookOnDrag: settings.lookOnDrag,
            lookSensitivity: settings.lookSensitivity,
            trackpadSensitivity: settings.trackpadSensitivity,
            pointerScale: settings.pointerScale,
            darkPointer: settings.darkPointer,
            invertWheelScroll: settings.invertWheelScroll,
            frameZoom: settings.frameZoom,
            displayScaling: settings.displayScaling,
            isSoftwareKeyboardVisible: isKeyboardVisible,
            onSoftwareKeyboardVisibilityChanged: { visible in
                isKeyboardVisible = visible
            },
            connection: connection,
            activeProtocol: activeProtocol,
            qdskConnection: qdskConnection,
            hostDrawsCursor: hostDrawsCursor,
            virtualControlsEnabled: settings.virtualControlsEnabled,
            showVirtualJoystick: settings.showVirtualJoystick,
            showVirtualKeys: settings.showVirtualKeys,
            showKeyboardFloatButton: settings.showKeyboardFloatButton,
            virtualProfile: settings.activeVirtualProfile,
            showLookFloatButton: settings.lookOnDragButton,
            onLookButtonToggle: { settings.lookOnDrag.toggle() },
            hardwarePointerEnabled: settings.hardwarePointerEnabled,
            pointerSensitivity: settings.pointerSensitivity,
            pointerAccelerationEnabled: settings.pointerAccelerationEnabled,
            hardwareVideoDisplay: activeProtocol == .qdsk && sessionHardwareVideo,
            onHardwareKeyboardChanged: { attached in
                hardwareKeyboardAttached = attached
            },
            hostPaused: hostPaused)
            .ignoresSafeArea()
            .overlay(alignment: .topLeading) {
                // Deliberately stateless-looking: a small dot, no text, no hit
                // testing. Anything larger starts competing with the remote
                // window's own title bar, and the full status is one tap away in
                // the settings sheet.
                Circle()
                    .fill(sessionColor)
                    .frame(width: 8, height: 8)
                    .overlay(
                        Circle().stroke(Color.black.opacity(0.35), lineWidth: 0.5)
                    )
                    .padding(.leading, 10)
                    .padding(.top, 10)
                    .allowsHitTesting(false)
            }
            .overlay(alignment: .bottomTrailing) {
                // ONE control, expanding into the menu. The resting state is the
                // same 44 pt circle the settings button used to be, so the
                // remote picture loses no pixels to the new entries; they only
                // exist while the stack is open. See `RemoteMenu` for why the
                // stack grows upward in a column.
                RemoteMenu(destination: $destination,
                           isKeyboardVisible: $isKeyboardVisible,
                           settings: $settings,
                           onToggleKeyboard: { _ = frameRelay.toggleSoftwareKeyboard() },
                           hardwareKeyboardAttached: hardwareKeyboardAttached)
            }
            .overlay(alignment: .bottom) {
                if let message = clipboardMessage {
                    Text(message)
                        .font(.caption)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(.bottom, 24)
                        .transition(.opacity)
                }
            }
            .statusBarHidden(true)
            // `.sheet(item:)` rather than `.sheet(isPresented:)`: with a single
            // optional the panel identity is carried by the value, so switching
            // straight from one panel to another cannot race on a Bool.
            .sheet(item: $destination) { item in
                RemotePanelHost(
                    destination: item,
                    channel: qdskChannel,
                    stats: panelStats,
                    settings: $settings,
                    host: connectedHost,
                    connectedAt: connectedAt,
                    onSendClipboard: sendClipboardToHost,
                    onShowKeyboard: showKeyboardFromPanel,
                    onDisconnect: disconnectFromPanel,
                    // 面板自己不做 dismiss：会话内的设置是 `PreferencePanel`，
                    // 「返回 / 断开」都由它转到这里来关掉 sheet。
                    onClose: { destination = nil })
                    // Modifiers go on the sheet *content*, not on the view that
                    // presents it — on the presenter they are silently ignored.
                    // Large-only: the terminal needs the height, and a
                    // half-screen sheet would cut the pty down to a dozen rows.
                    .presentationDetents([.large])
                    .presentationDragIndicator(.visible)
            }
    }

    /// Tearing the session down from inside the sheet.
    ///
    /// A plain method reference rather than a closure literal on purpose: the
    /// sheet's `onDisconnect` is stored, i.e. escaping, and an escaping closure
    /// literal would have to spell out `self.` for every `@State` it touches.
    /// A function reference has no such requirement.
    /// Handing typing to the user from inside the 设置 sheet.
    ///
    /// The sheet has to go first: the keyboard belongs to the remote view under
    /// it, and iOS will not raise a keyboard for a view that a modal is covering.
    /// Clearing `destination` dismisses, then `isKeyboardVisible` makes
    /// `updateUIView` call `setSoftwareKeyboardVisible(true)` on the next pass.
    private func showKeyboardFromPanel() {
        destination = nil
        isKeyboardVisible = true
    }

    private func disconnectFromPanel() {
        destination = nil
        stopConnection()
    }

    // MARK: Connection wiring

    private func makeConnection() -> RFBConnection {
        let connection = RFBConnection()

        // Every closure below is stored on the connection and therefore escapes.
        // An escaping closure may not reach instance members implicitly, so each
        // one takes `[self]` and writes `self.`. Capturing a View struct by value
        // is safe here: the only things written are `@State` properties, whose
        // storage is a shared reference box, so the writes still land.
        connection.onStateChange = { [self] state in
            self.connectionState = state
            switch state {
            case .failed(let message):
                self.appendLog("连接失败：\(message)")
                self.connectedAt = nil
            case .idle:
                // Leaving the remote screen: drop the last frame so the next
                // session never briefly shows a stale desktop, and stop the
                // panel's 连接时间 clock.
                self.frameRelay.clear()
                self.framebufferSize = .zero
                self.connectedAt = nil
                self.stats = RFBStats()
                // Also closes any panel that was open: they all describe the
                // session that just ended, so leaving one up over the connect
                // form would be showing stale data for a dead connection.
                self.destination = nil
            case .connected:
                // Stamped once per session. `.connected` is only assigned on the
                // network queue and always produces exactly one callback, so this
                // is not a per-frame write.
                if self.connectedAt == nil { self.connectedAt = Date() }
            default:
                break
            }
        }

        connection.onStats = { [self] snapshot in
            // Already on the main queue -- `RFBConnection` hops before calling.
            self.stats = snapshot
        }

        connection.onFrame = { [self] image in
            // Straight to the layer, without a SwiftUI body pass per frame.
            // The CGImage is immutable and `onFrame` lands on the main thread.
            self.frameRelay.update(image)
        }

        connection.onDesktopSize = { [self] width, height in
            self.framebufferSize = CGSize(width: width, height: height)
        }

        connection.onClipboard = { [self] text in
            // The switch is the whole point of this branch: writing
            // `UIPasteboard.general` silently destroys whatever the user had
            // copied locally, which is fine by default but must be optional.
            if self.settings.syncClipboardFromHost {
                UIPasteboard.general.string = text
                self.appendLog("已把远端剪贴板同步到本机（\(text.count) 字）")
                self.showClipboardToast("已同步远端剪贴板")
            } else {
                // Still logged, so the user can tell the difference between
                // "the host sent nothing" and "I turned this off".
                self.appendLog("远端剪贴板有内容（\(text.count) 字），"
                               + "已按设置跳过写入本机")
            }
        }

        connection.onLog = { [self] message in
            self.appendLog(message)
        }

        return connection
    }

    /// Hands a resolved endpoint (device card / 6-digit code path) to the
    /// ordinary connect path.
    ///
    /// The panel hands back either a direct host/port or an XtunRoute. A direct
    /// route starts immediately as before. A tunnel route first binds a loopback
    /// listener; only when it is ready do we point the ordinary QDSK client at it.
    private func connectDirect(_ request: DirectConnectRequest) {
        if let route = request.tunnel {
            connection?.disconnect()
            qdskConnection?.disconnect()
            stopTunnel()
            connectionState = .idle
            settings.remoteProtocol = .qdsk
            activeProtocol = .qdsk
            if !request.code.isEmpty { settings.password = request.code }
            connectedHost = request.origin
            connectedAt = nil
            frameRelay.clear()
            framebufferSize = .zero
            qdskStats = QDSKStats()
            logLines.removeAll()
            qdskState = .connecting
            let accountForTickets = self.account
            let provider: XtunTicketProvider = { [accountForTickets] deviceId, serviceName in
                return try await accountForTickets.gatewayTicket(deviceId: deviceId,
                                                                 serviceName: serviceName)
            }
            fallbackRoute = route
            fallbackProvider = provider
            let epoch = connectEpoch
            if let direct = request.direct, XtunDirectKernel.isLinked {
                // P4 双轨：先试 P2P 直连（总时限 4s），失败/超时自动无感回退 QTGW 中继。
                let config = XtunDirectKernel.configJSON(route: direct)
                appendLog("正在建立 P2P 直连：" + direct.serviceName + "（失败或超时自动回退中继）")
                directKernelOn = true
                DirectKernelQueue.shared.start(config) { status in
                    // completion 已在主队列
                    guard self.connectEpoch == epoch else { return }
                    if status.isDirect, let port = status.localPort, port > 0, port <= 65535 {
                        self.settings.host = "127.0.0.1"
                        self.settings.port = UInt16(port)
                        let rtt = String(format: "%.0f", status.rttMs ?? 0)
                        self.appendLog("P2P 直连已建立：carrier=p2p，对端 " + (status.peer ?? "?")
                                       + "，RTT " + rtt + " ms，本机端口 " + String(port))
                        self.startConnection()
                        self.startDirectWatchdog(epoch: epoch)
                    } else {
                        let reason = status.error ?? ("carrier=" + status.carrier)
                        self.appendLog("P2P 直连未建立（" + reason + "），回退 QTGW 中继")
                        self.directKernelOn = false
                        DirectKernelQueue.shared.stop()
                        self.startRelayTunnel(route: route, provider: provider, reason: nil)
                    }
                }
                return
            }
            startRelayTunnel(route: route, provider: provider, reason: nil)
            return
        }
        stopTunnel()
        settings.host = request.host
        settings.port = request.port
        settings.remoteProtocol = .qdsk
        activeProtocol = .qdsk
        if !request.code.isEmpty {
            settings.password = request.code
        }
        startConnection()
    }

    /// 启动 QTGW 中继隧道（场外中继），就绪后把普通 QDSK 客户端指到回环端口。
    /// `reason` 非空表示这是从直连回退过来的。
    private func startRelayTunnel(route: XtunRoute, provider: @escaping XtunTicketProvider, reason: String?) {
        if let reason, !reason.isEmpty {
            appendLog("正在回退 QTGW 中继 " + route.gatewayHost + ":" + String(route.gatewayPort)
                      + "（" + reason + "）")
        } else {
            appendLog("正在建立一键穿透：" + route.gatewayHost + ":" + String(route.gatewayPort))
        }
        let epoch = connectEpoch
        let tunnel = XtunTunnel(ticketProvider: provider)
        xtunTunnel = tunnel
        Task {
            do {
                let port = try await tunnel.start(route: route)
                await MainActor.run {
                    guard self.xtunTunnel === tunnel, self.connectEpoch == epoch else {
                        tunnel.stop()
                        return
                    }
                    self.settings.host = "127.0.0.1"
                    self.settings.port = port
                    self.appendLog("穿透隧道已就绪，开始连接本机回环端口 " + String(port))
                    self.startConnection()
                }
            } catch {
                await MainActor.run {
                    guard self.xtunTunnel === tunnel, self.connectEpoch == epoch else { return }
                    self.xtunTunnel = nil
                    tunnel.stop()
                    let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                    self.qdskState = .failed("一键穿透失败：" + message)
                    self.appendLog("一键穿透失败：" + message)
                }
            }
        }
    }

    /// 直连在会话进行中失效（内核退出 / carrier 不再是 p2p / QDSK 套接字失败）：
    /// 停掉直连内核，用同一连接码与原始路由重建 QTGW 中继并重连 QDSK。
    private func fallbackToRelay(reason: String) {
        guard let route = fallbackRoute, let provider = fallbackProvider else {
            stopTunnel()
            qdskState = .failed("直连中断：" + reason)
            return
        }
        directWatchdog?.cancel()
        directWatchdog = nil
        if directKernelOn {
            directKernelOn = false
            DirectKernelQueue.shared.stop()
        }
        xtunTunnel?.stop()
        xtunTunnel = nil
        appendLog("P2P 直连中断（" + reason + "），切回 QTGW 中继")
        qdskState = .connecting
        startRelayTunnel(route: route, provider: provider, reason: "直连中断")
    }

    /// 直连建立后的看门狗：每 2 秒查一次 Go 内核状态，发现内核已停/不再 p2p 就回退中继。
    private func startDirectWatchdog(epoch: Int) {
        directWatchdog?.cancel()
        directWatchdog = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                if Task.isCancelled { return }
                let status: DirectKernelStatus = await withCheckedContinuation { continuation in
                    DirectKernelQueue.shared.status { continuation.resume(returning: $0) }
                }
                if Task.isCancelled { return }
                if !status.isDirect {
                    await MainActor.run {
                        guard self.connectEpoch == epoch, self.directKernelOn else { return }
                        self.fallbackToRelay(reason: status.error ?? ("carrier=" + status.carrier))
                    }
                    return
                }
            }
        }
    }

    /// Stop the relay (listener + any QDSK loopback sockets), the P2P direct
    /// kernel and drop ownership. Bumps the epoch so in-flight async starts
    /// are ignored.
    private func stopTunnel() {
        connectEpoch += 1
        directWatchdog?.cancel()
        directWatchdog = nil
        if directKernelOn {
            directKernelOn = false
            DirectKernelQueue.shared.stop()
        }
        xtunTunnel?.stop()
        xtunTunnel = nil
        fallbackRoute = nil
        fallbackProvider = nil
    }

    private func startConnection() {
        let host = settings.host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else {
            if activeProtocol == .qdsk { qdskState = .failed("请先填服务器地址") }
            else { connectionState = .failed("请先填服务器地址") }
            return
        }

        logLines.removeAll()
        appendLog("连接 \(host):\(settings.port)（\(settings.remoteProtocol.title)）")

        // Remember what was dialled, so the settings panel names the machine on
        // screen even if the user edits the address field mid-session.
        connectedHost = host
        connectedAt = nil
        // Freeze the protocol now. The picker stays editable, and a live session
        // must not change dialect underneath itself.
        activeProtocol = settings.remoteProtocol
        frameRelay.clear()
        framebufferSize = .zero

        switch activeProtocol {
        case .vnc:
            startVNC(host: host)
        case .qdsk:
            startQDSK(host: host)
        }
    }

    private func startVNC(host: String) {
        if connection == nil {
            connection = makeConnection()
        }
        guard let connection = connection else { return }

        connectionState = .connecting
        stats = RFBStats()

        let configuration = RFBConnection.Configuration(
            host: host,
            port: settings.port,
            password: settings.password)
        connection.connect(configuration)
    }

    private func startQDSK(host: String) {
        let channel = ensureQDSKConnection()

        // The connection code is what the host shows on screen. It is six digits
        // by design, but parsing accepts any decimal so a future longer code does
        // not need a client update.
        let trimmed = settings.password.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let code = UInt32(trimmed) else {
            qdskState = .failed(trimmed.isEmpty
                                ? "请填被控端显示的 6 位连接码"
                                : "连接码必须是数字（被控端屏幕上那 6 位）")
            return
        }

        qdskState = .connecting
        qdskStats = QDSKStats()

        channel.useEncodedVideo = settings.hardwareVideoDisplay
        sessionHardwareVideo = settings.hardwareVideoDisplay
        channel.connect(QDSKConfiguration(host: host,
                                          port: settings.port,
                                          code: code,
                                          qualityMode: settings.qualityMode,
                                          relayCapped: xtunTunnel != nil))
    }

    /// Returns the QDSK connection, creating and wiring it on first use.
    ///
    /// Lazily created rather than in `onAppear` because a VNC-only user should
    /// never pay for an object that would only ever sit idle.
    private func ensureQDSKConnection() -> QDSKConnection {
        if let existing = qdskConnection { return existing }

        let channel = QDSKConnection()

        channel.onStateChange = { [self] state in
            // `QDSKConnection` hops to the main queue before calling.
            self.qdskState = state
            switch state {
            case .failed(let message):
                self.appendLog("连接失败：\(message)")
                self.connectedAt = nil
                if self.directKernelOn, self.fallbackRoute != nil {
                    // P4: 直连内核上的 QDSK 会话失败（含内核退出）→ 无感回退中继重连。
                    self.fallbackToRelay(reason: message)
                } else {
                    self.stopTunnel()
                }
            case .idle:
                // 注意：这里不能再调 stopTunnel()——disconnect() 是异步回报 .idle 的，
                // 在显式重连/回退时它会把刚建立的新隧道（或新直连内核）误停掉。
                // 显式断开路径（stopConnection / connectDirect）自己会调用 stopTunnel()。
                self.frameRelay.clear()
                self.framebufferSize = .zero
                self.connectedAt = nil
                self.qdskStats = QDSKStats()
                self.destination = nil
                self.hostDrawsCursor = false
                self.hostPaused = false
            case .connected:
                if self.connectedAt == nil { self.connectedAt = Date() }
            default:
                break
            }
        }

        channel.onStats = { [self] snapshot in
            self.qdskStats = snapshot
        }

        channel.onFrame = { [self] image in
            self.frameRelay.update(image)
        }

        channel.onEncodedVideo = { [self] annexB, isKeyframe, codec in
            self.frameRelay.updateEncoded(annexB, isKeyframe: isKeyframe, codec: codec)
        }

        channel.onPreviewFrame = { [self] image in
            self.frameRelay.updatePreview(image)
        }

        channel.onDesktopSize = { [self] width, height in
            self.framebufferSize = CGSize(width: width, height: height)
        }

        channel.onLog = { [self] message in
            self.appendLog(message)
        }

        channel.onCapabilities = { [self] granted in
            // 主队列回调：被控端把指针合入画面时隐藏本地光标层。
            self.hostDrawsCursor = granted.contains(.cursorInFrame)
        }

        channel.onHostPaused = { [self] paused in
            // 主机进入 UAC/锁屏安全桌面（采集停住）时给用户一条提示。
            self.hostPaused = paused
        }

        channel.onCursorSync = { [self] sync in
            // 主机回报真实光标位置：对齐本地指针锚点，消除相对位移累计误差。
            frameRelay.syncCursorFromHost(x: sync.x, y: sync.y)
        }

        qdskConnection = channel
        return channel
    }

    private func stopConnection() {
        connection?.disconnect()
        qdskConnection?.disconnect()
        stopTunnel()
        connectionState = .idle
        qdskState = .idle
        frameRelay.clear()
        framebufferSize = .zero
        connectedAt = nil
        hostPaused = false
        stats = RFBStats()
        qdskStats = QDSKStats()
    }

    /// Push the local pasteboard to the host. This is the entry point that was
    /// missing: `sendClientCutText` existed since the first version but nothing
    /// in the UI ever called it.
    ///
    /// QDSK has a real text channel, so a direct session gets the text verbatim
    /// instead of going through the VNC cut-text path.
    private func sendClipboardToHost() {
        let text = UIPasteboard.general.string ?? ""
        guard !text.isEmpty else {
            appendLog("本机剪贴板是空的，没有可发送的内容")
            showClipboardToast("本机剪贴板是空的")
            return
        }

        if activeProtocol == .qdsk, let channel = qdskConnection {
            guard channel.capabilityState.grants(.unicodeText) else {
                appendLog("被控端没有开启文本注入能力，剪贴板未发送")
                showClipboardToast("被控端未开启文本注入")
                return
            }
            channel.sendText(text)
        } else {
            connection?.sendClientCutText(text)
        }

        appendLog("已发送本机剪贴板到远端（\(text.count) 字）")
        showClipboardToast("已发送剪贴板")
    }

    /// Transient capsule at the bottom of the remote screen.
    ///
    /// Replaces the inline `asyncAfter` that the clipboard callback used to
    /// carry: the message is now set in one place, and the clear checks against
    /// the same token it set, so a second toast that arrives inside the two
    /// seconds is not cleared early by the first one's timer.
    private func showClipboardToast(_ message: String) {
        clipboardMessage = message
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [self] in
            if self.clipboardMessage == message {
                self.clipboardMessage = nil
            }
        }
    }

    private func appendLog(_ line: String) {
        // Keep the tail only. An unbounded array behind a SwiftUI ForEach is a
        // slow leak in a long session, and old lines are never read.
        logLines.append(line)
        if logLines.count > 200 {
            logLines.removeFirst(logLines.count - 200)
        }
    }
}

// MARK: - State colour

private extension RFBConnectionState {
    var color: Color {
        switch self {
        case .idle: return .gray
        case .connecting, .handshaking, .authenticating: return .orange
        case .connected: return .green
        case .failed: return .red
        }
    }
}

/// Same palette as the RFB states, kept separate rather than mapped across: a
/// mapping function would have to invent a case for `.handshaking`'s detail
/// string, and inventing is how the two dots end up disagreeing.
private extension QDSKConnectionState {
    var color: Color {
        switch self {
        case .idle: return .gray
        case .connecting, .handshaking: return .orange
        case .connected: return .green
        case .failed: return .red
        }
    }
}

// MARK: - UIKit bridge

/// Wraps `FramebufferView` so SwiftUI can host it.
///
/// `updateUIView` runs on SwiftUI body passes only (state, settings, panels,
/// telemetry). Video frames bypass it: `FrameRelay` hands each new `CGImage`
/// to the view's layer on the main thread, so a 60 fps stream no longer
/// rebuilds this struct or re-assigns its properties sixty times a second.
private struct FramebufferRepresentable: UIViewRepresentable {

    let frameRelay: FrameRelay
    var framebufferSize: CGSize
    var twoFingerTapIsRightClick: Bool
    /// 触控板模式: a finger moves a cursor instead of clicking where it lands.
    /// Read by the view on every gesture, so a change lands on the next touch.
    var touchpadMode: Bool
    /// True when the view is cursor-driven without being a trackpad -- either
    /// trackpad mode proper, or 滑动控视角 in touch mode.
    var lookOnDrag: Bool
    var lookSensitivity: Double
    var trackpadSensitivity: Double
    var pointerScale: Double
    var darkPointer: Bool
    var invertWheelScroll: Bool
    var frameZoom: Double
    /// "适应" or "填充"; both preserve the aspect ratio.
    var displayScaling: DisplayScaling
    /// Whether the system keyboard is up. The wrapper reflects SwiftUI's value
    /// onto the view so the two never disagree about what the menu shows.
    var isSoftwareKeyboardVisible: Bool
    /// Reports keyboard transitions back up, which the view cannot do itself.
    var onSoftwareKeyboardVisibilityChanged: (Bool) -> Void
    var connection: RFBConnection?
    /// Which protocol the live session speaks.
    ///
    /// Needed here, not just on `ContentView`, because the input closures are
    /// installed from this struct and must know which of the two connections to
    /// drive. It is passed by value on every body pass, so it tracks
    /// `ContentView.activeProtocol` without the closures having to reach back
    /// into SwiftUI state (which they cannot: they escape onto UIKit callbacks).
    var activeProtocol: RemoteProtocol
    /// The direct-protocol connection, or nil for a VNC session.
    ///
    /// Both are optional and exactly one is live. They are not merged behind a
    /// protocol because their input APIs differ in kind (keysyms vs Windows
    /// virtual keys, absolute-only vs also-relative pointer moves) and a common
    /// denominator would silently drop the buttons and wheel this client needs.
    var qdskConnection: QDSKConnection?
    /// 被控端是否把指针合入画面（kCapCursorInFrame）。
    var hostDrawsCursor: Bool = false
    /// 画面上的悬浮控件开关：左右键 / 虚拟摇杆 / 虚拟按键 / 键盘悬浮钮。
    var virtualControlsEnabled: Bool = true
    var showVirtualJoystick: Bool = true
    var showVirtualKeys: Bool = true
    var showKeyboardFloatButton: Bool = true
    /// 当前启用的虚拟按键方案（布局编辑器用同一份定义）。
    var virtualProfile: VirtualControlProfile? = nil
    /// 画面上的「滑动控视角」小按钮。
    var showLookFloatButton: Bool = false
    /// 轻点小按钮 → 翻转 lookOnDrag（由 ContentView 的 settings 承接落盘）。
    var onLookButtonToggle: (() -> Void)? = nil
    /// 外接鼠标/触控板直通（硬件键鼠体验）。
    var hardwarePointerEnabled: Bool = true
    /// 外接鼠标移动速度倍率。
    var pointerSensitivity: Double = 1.0
    /// 指针加速（相对位移路径）。
    var pointerAccelerationEnabled: Bool = true
    /// 硬件直通显示（AVSampleBufferDisplayLayer）；仅本次 QDSK 会话生效。
    var hardwareVideoDisplay: Bool = true
    /// 外接键盘连接状态回调。
    var onHardwareKeyboardChanged: ((Bool) -> Void)? = nil
    /// 被控端 UAC/锁屏安全桌面暂停（FT_STATS paused=1）。
    var hostPaused: Bool = false

    func makeUIView(context: Context) -> FramebufferView {
        let view = FramebufferView(frame: .zero)
        view.placeholderText = "等待第一帧…"
        installInputClosures(on: view)
        view.hardwarePointerEnabled = hardwarePointerEnabled
        view.pointerSensitivity = pointerSensitivity
        view.pointerAccelerationEnabled = pointerAccelerationEnabled
        view.hardwareVideoDisplay = hardwareVideoDisplay
        view.onHardwareKeyboardChanged = onHardwareKeyboardChanged
        // Not installed in `installInputClosures`: that runs on every body pass,
        // and this closure has no connection to re-point at.
        view.onKeyboardVisibilityChanged = { [self] visible in
            self.onSoftwareKeyboardVisibilityChanged(visible)
        }
        frameRelay.attach(view)
        return view
    }

    /// Points a `FramebufferView`'s input callbacks at the currently live
    /// connection. Called from `makeUIView` and again from `updateUIView`,
    /// because the first call alone would pin the closures to whichever
    /// connection existed when the view was created.
    ///
    /// `self.` is spelled out because these closures escape: an escaping closure
    /// cannot reach a property implicitly. The struct is captured by value,
    /// which is harmless -- the only thing read is the class reference, which is
    /// shared.
    private func installInputClosures(on view: FramebufferView) {
        // Route input to whichever connection is live. Both closures hop onto
        // their connection's own queue internally, so they are safe to call from
        // the main thread on every touch move.
        view.onPointer = { [self] mask, x, y in
            // Gate on the *active* protocol, not just on the connection being
            // non-nil. `qdskConnection` is created once and never torn down, so a
            // `if let` here would keep routing input into a finished QDSK socket
            // after the user switches back to VNC — VNC would receive nothing and
            // the taps would vanish.
            if self.activeProtocol == .qdsk, let qdsk = self.qdskConnection {
                qdsk.sendPointer(buttonMask: mask, x: x, y: y)
            } else {
                self.connection?.sendPointerEvent(buttonMask: mask, x: x, y: y)
            }
        }
        view.onKey = { [self] keysym, down in
            if self.activeProtocol == .qdsk, let qdsk = self.qdskConnection {
                qdsk.sendKey(keysym: keysym, down: down)
            } else {
                self.connection?.sendKeyEvent(keysym: keysym, down: down)
            }
        }
        view.onLocalSize = { [self] size in
            // `onLocalSize` fires from `layoutSubviews`, which UIKit can call on
            // every layout pass — including inside a rotation animation. The
            // connection coalesces by "last one wins" and only sends on a real
            // change, so forwarding unconditionally is cheap.
            //
            // Only QDSK takes a viewport: RFB's geometry is the host's decision
            // and there is no resize request in that protocol at all. Gated on
            // the active protocol for the same reason as the pointer closure.
            guard self.activeProtocol == .qdsk, let qdsk = self.qdskConnection else { return }
            qdsk.updateViewport(width: size.width,
                                height: size.height,
                                scale: UIScreen.main.scale)
        }
        // 滑动控视角：直连（QDSK）时有相对位移通道，拖动直接发 kind=5；
        // VNC 没有对应消息，置 nil 让 FramebufferView 回退到绝对移动。
        if self.activeProtocol == .qdsk, let qdsk = self.qdskConnection {
            view.onRelativeMove = { [self] dx, dy in
                qdsk.sendRelativeMove(dx: dx, dy: dy)
            }
            // 软键盘文本注入：主机具备 unicodeText 能力时，输入法上屏的非 ASCII
            // 文本（中文等）走 FT_TEXT，主机按 Unicode 字符注入；否则返回 false
            // 让 FramebufferView 退回逐字符 keysym 路径。
            view.onText = { [self] text in
                guard qdsk.capabilityState.grants(.unicodeText) else { return false }
                qdsk.sendText(text)
                return true
            }
        } else {
            view.onRelativeMove = nil
            view.onText = nil
        }
    }

    func updateUIView(_ uiView: FramebufferView, context: Context) {
        // Re-install the input closures on every body pass.
        //
        // `makeUIView` is called ONCE, so the closures it installs capture a
        // snapshot of this struct from that moment. A session that starts
        // afterwards leaves those captures pointing at the old `nil` connection,
        // and input silently goes nowhere. Reassigning here is what keeps them
        // pointing at the live one.
        installInputClosures(on: uiView)

        uiView.twoFingerTapIsRightClick = twoFingerTapIsRightClick
        uiView.touchpadMode = touchpadMode
        uiView.hostDrawsCursor = hostDrawsCursor
        uiView.virtualControlsEnabled = virtualControlsEnabled
        uiView.showVirtualJoystick = showVirtualJoystick
        uiView.showVirtualKeys = showVirtualKeys
        uiView.showKeyboardFloatButton = showKeyboardFloatButton
        uiView.showLookFloatButton = showLookFloatButton
        uiView.onLookButtonToggle = onLookButtonToggle
        uiView.hardwarePointerEnabled = hardwarePointerEnabled
        uiView.pointerSensitivity = pointerSensitivity
        uiView.pointerAccelerationEnabled = pointerAccelerationEnabled
        uiView.hardwareVideoDisplay = hardwareVideoDisplay
        uiView.onHardwareKeyboardChanged = onHardwareKeyboardChanged
        uiView.hostPaused = hostPaused
        uiView.virtualProfile = virtualProfile
        uiView.lookOnDrag = lookOnDrag
        uiView.lookSensitivity = lookSensitivity
        uiView.trackpadSensitivity = trackpadSensitivity
        uiView.pointerScale = pointerScale
        uiView.darkPointer = darkPointer
        uiView.invertWheelScroll = invertWheelScroll
        uiView.frameZoom = frameZoom
        uiView.displayScaling = displayScaling
        // Idempotent, so calling it on every body pass is safe and is what makes
        // the menu's keyboard entry work at all.
        uiView.setSoftwareKeyboardVisible(isSoftwareKeyboardVisible)
        // Order matters: the size decides the layout, the image fills it.
        if uiView.framebufferSize != framebufferSize {
            uiView.framebufferSize = framebufferSize
        }
        // Replay the latest frame (or nil after a disconnect). Attaching is
        // idempotent: frames themselves now reach the view through `FrameRelay`
        // instead of through a body pass.
        frameRelay.attach(uiView)
        // A hardware keyboard only works while the view is first responder, and
        // SwiftUI can steal focus on a body pass. Skipped while the software
        // keyboard owns focus: taking first responder back would dismiss it on
        // the very next frame.
        if !uiView.isFirstResponder, !uiView.isSoftwareKeyboardVisible, uiView.window != nil {
            _ = uiView.becomeFirstResponder()
        }
    }

    static func dismantleUIView(_ uiView: FramebufferView, coordinator: ()) {
        // Leaving the screen cancels gestures without an ended phase; releasing
        // here stops the remote side seeing a permanently held button.
        uiView.releaseAllButtons()
    }
}
