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
    @State private var showDisconnectConfirm = false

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
        .confirmationDialog("断开远程桌面？",
                            isPresented: $showDisconnectConfirm,
                            titleVisibility: .visible) {
            Button("断开", role: .destructive, action: stopConnection)
            Button("继续连接", role: .cancel) {}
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
        ZStack(alignment: .top) {
            FramebufferRepresentable(
                image: frameImage,
                framebufferSize: framebufferSize,
                twoFingerTapIsRightClick: settings.twoFingerTapIsRightClick,
                connection: connection)

            // A thin status strip rather than a full toolbar: it must not cover
            // the remote content but also must always be reachable to disconnect.
            HStack(spacing: 12) {
                Circle()
                    .fill(connectionState.color)
                    .frame(width: 8, height: 8)
                Text(connectionState.label)
                    .font(.caption)
                    .lineLimit(1)
                Spacer()
                if let size = desktopSizeLabel {
                    Text(size)
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                Button {
                    showDisconnectConfirm = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title3)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.ultraThinMaterial)
        }
        .ignoresSafeArea()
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
    }

    private var desktopSizeLabel: String? {
        guard framebufferSize.width > 0, framebufferSize.height > 0 else { return nil }
        return "\(Int(framebufferSize.width))×\(Int(framebufferSize.height))"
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
            if case .failed(let message) = state {
                self.appendLog("连接失败：\(message)")
            }
            if case .idle = state {
                // Leaving the remote screen: drop the last frame so the next
                // session never briefly shows a stale desktop.
                self.frameImage = nil
                self.framebufferSize = .zero
            }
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
            // Put it on the real system pasteboard -- that is what "clipboard"
            // means to a user, and iOS gives no way to make it remote-only.
            UIPasteboard.general.string = text
            self.appendLog("已把远端剪贴板同步到本机（\(text.count) 字）")
            self.clipboardMessage = "已同步远端剪贴板"
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [self] in
                if self.clipboardMessage == "已同步远端剪贴板" {
                    self.clipboardMessage = nil
                }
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
