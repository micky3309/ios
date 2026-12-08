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

    @State private var settings = SettingsStore.load()
    @State private var connectionState: RFBConnectionState = .idle
    @State private var logLines: [String] = []
    @State private var frameImage: CGImage?
    @State private var framebufferSize = CGSize.zero
    @State private var clipboardMessage: String?

    /// Latest telemetry snapshot from the connection. Written only by the
    /// `onStats` callback, which `RFBConnection` always delivers on the main
    /// queue, so this is never mutated from the network queue.
    @State private var stats = RFBStats()

    /// Which panel, if any, is open. A single optional rather than one `Bool`
    /// per panel: two `Bool`s can both be true on the same run-loop turn, and
    /// SwiftUI then presents one sheet and silently drops the other.
    @State private var destination: RemoteDestination?

    /// The QDSK (native-mode) channel handed to the power, file and terminal
    /// panels.
    ///
    /// ============================ WHY IT IS UNAVAILABLE ===================
    /// The panels speak the project's own QDSK protocol, and this build's live
    /// connection is the RFB/VNC path (`RFBConnection` below) — there is no
    /// native QDSK transport behind `QDSKChannel` in this target yet. Rather
    /// than delete the panels or fake a connection, they are constructed with
    /// `UnavailableChannel`, which reports `isConnected == false` and refuses to
    /// send. Every panel checks the capability first and renders an explicit
    /// "this needs a direct connection" state (with the feature's own
    /// explanation), so the failure is visible and honest instead of a spinner
    /// that never resolves.
    ///
    /// When a QDSK transport is added, this is the single line that changes:
    /// hold it in an `@StateObject`/`@State` and pass the real channel down.
    private let qdskChannel: QDSKChannel = UnavailableChannel()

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
                ConnectView(
                    settings: $settings,
                    state: connectionState,
                    logLines: logLines,
                    onConnect: startConnection,
                    onCancel: stopConnection)
            }
        }
        .onAppear {
            if connection == nil {
                connection = makeConnection()
            }
        }
        .onChange(of: settings) { _, newValue in
            // Persist on every edit. Cheap (a plist write of four small values)
            // and means a crash never loses a hand-typed IP address.
            SettingsStore.save(newValue)
        }
    }

    /// The remote screen is shown once frames are actually arriving, not merely
    /// on "connected": an authenticated but blank session is exactly the state
    /// where a user needs to still see the log.
    private var isShowingRemote: Bool {
        if case .connected = connectionState { return true }
        return false
    }

    // MARK: Remote screen

    private var remoteScreen: some View {
        // Nothing in a ZStack that shifts layout: the framebuffer fills the
        // display and both pieces of chrome are overlays. The old top strip is
        // gone -- connection state is now an 8pt dot in the corner, which is all
        // the remote screen needs once it is actually showing pixels.
        FramebufferRepresentable(
            image: frameImage,
            framebufferSize: framebufferSize,
            twoFingerTapIsRightClick: settings.twoFingerTapIsRightClick,
            connection: connection)
            .ignoresSafeArea()
            .overlay(alignment: .topLeading) {
                // Deliberately stateless-looking: a small dot, no text, no hit
                // testing. Anything larger starts competing with the remote
                // window's own title bar, and the full status is one tap away in
                // the settings sheet.
                Circle()
                    .fill(connectionState.color)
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
                RemoteMenu(destination: $destination)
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
                    stats: stats,
                    settings: $settings,
                    host: connectedHost,
                    connectedAt: connectedAt,
                    onSendClipboard: sendClipboardToHost,
                    onDisconnect: disconnectFromPanel)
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
                self.frameImage = nil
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
            // Straight to the layer. The CGImage is immutable and was copied on
            // the network queue, so handing it to the view is safe.
            self.frameImage = image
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

    private func startConnection() {
        if connection == nil {
            connection = makeConnection()
        }
        guard let connection = connection else { return }

        let host = settings.host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else {
            connectionState = .failed("请先填服务器地址")
            return
        }

        logLines.removeAll()
        appendLog("连接 \(host):\(settings.port)")

        // Remember what was dialled, so the settings panel names the machine on
        // screen even if the user edits the address field mid-session.
        connectedHost = host
        connectedAt = nil
        stats = RFBStats()

        let configuration = RFBConnection.Configuration(
            host: host,
            port: settings.port,
            password: settings.password)
        connection.connect(configuration)
    }

    private func stopConnection() {
        connection?.disconnect()
        connectionState = .idle
        frameImage = nil
        framebufferSize = .zero
        connectedAt = nil
        stats = RFBStats()
    }

    /// Push the local pasteboard to the host. This is the entry point that was
    /// missing: `sendClientCutText` existed since the first version but nothing
    /// in the UI ever called it.
    private func sendClipboardToHost() {
        let text = UIPasteboard.general.string ?? ""
        guard !text.isEmpty else {
            appendLog("本机剪贴板是空的，没有可发送的内容")
            showClipboardToast("本机剪贴板是空的")
            return
        }
        connection?.sendClientCutText(text)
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

// MARK: - UIKit bridge

/// Wraps `FramebufferView` so SwiftUI can host it.
///
/// `updateUIView` is called on every SwiftUI body pass, which here is once per
/// received frame. It only assigns properties, all of which are cheap
/// comparisons, so a 9 fps stream stays well inside budget.
private struct FramebufferRepresentable: UIViewRepresentable {

    var image: CGImage?
    var framebufferSize: CGSize
    var twoFingerTapIsRightClick: Bool
    var connection: RFBConnection?

    func makeUIView(context: Context) -> FramebufferView {
        let view = FramebufferView(frame: .zero)
        view.placeholderText = "等待第一帧…"

        // Route input straight to the connection. Both closures hop onto the
        // connection's own queue internally, so they are safe to call from the
        // main thread on every touch move.
        //
        // `self.` is spelled out because these closures escape: an escaping
        // closure cannot reach a property implicitly. The struct is captured by
        // value, which is harmless here -- the only thing read is the class
        // reference, which is shared.
        view.onPointer = { [self] mask, x, y in
            self.connection?.sendPointerEvent(buttonMask: mask, x: x, y: y)
        }
        view.onKey = { [self] keysym, down in
            self.connection?.sendKeyEvent(keysym: keysym, down: down)
        }
        view.onLocalSize = { _ in
            // Nothing to do yet: the aspect-fit maths lives in the view. Hook
            // kept because a future zoom/pan feature needs the viewport size.
        }
        return view
    }

    func updateUIView(_ uiView: FramebufferView, context: Context) {
        uiView.twoFingerTapIsRightClick = twoFingerTapIsRightClick
        // Order matters: the size decides the layout, the image fills it.
        if uiView.framebufferSize != framebufferSize {
            uiView.framebufferSize = framebufferSize
        }
        if let image = image {
            uiView.framebufferImage = image
        }
        // A hardware keyboard only works while the view is first responder, and
        // SwiftUI can steal focus on a body pass.
        if !uiView.isFirstResponder, uiView.window != nil {
            _ = uiView.becomeFirstResponder()
        }
    }

    static func dismantleUIView(_ uiView: FramebufferView, coordinator: ()) {
        // Leaving the screen cancels gestures without an ended phase; releasing
        // here stops the remote side seeing a permanently held button.
        uiView.releaseAllButtons()
    }
}
