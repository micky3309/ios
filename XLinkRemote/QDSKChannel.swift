//
//  QDSKChannel.swift
//  XLinkRemote
//
//  ============================ THE SEAM ====================================
//  This file is the boundary between the three panels and whatever is actually
//  moving bytes. Nothing above it knows whether that is a native QDSK socket, a
//  future second connection, or — today — nothing at all.
//
//  Why a seam instead of just calling a socket directly:
//
//    * The app currently connects with RFB (VNC), because the host classifies
//      the first byte of a connection and hands VNC clients to its RFB server.
//      RFB 3.8 has exactly six legal client-to-server message types after the
//      handshake, so FT_CTRL / FT_FILE / FT_TERM frames have nowhere to go in
//      that stream. The panels therefore have no transport to talk to yet.
//    * The panels must still be *usable and honest* in that state: open, explain
//      in plain language, show what would be there, never spin, never lie.
//    * When a QDSK transport lands, it conforms to `QDSKChannel` and every panel
//      works unchanged. That is the whole point of this file.
//
//  ======================= THE RULE THIS FILE ENFORCES =====================
//  `send(_:for:)` gates on the capability **inside the seam**. A panel cannot
//  forget the pre-check, because the only way to write bytes is a call that
//  returns `.unavailable` unless the host actually granted the capability.
//  This matters because the host silently drops gated frames — no error, no
//  timeout, no log line. Forgetting the check produces a spinner, not a bug
//  report.
//

import Foundation

// MARK: - Features

/// The three things the panels do. Each maps to exactly one capability bit.
enum QDSKFeature: String, CaseIterable, Equatable {

    case power
    case file
    case terminal

    /// The capability bit that gates it.
    var capability: QDSKCapabilities {
        switch self {
        case .power: return .control
        case .file: return .file
        case .terminal: return .terminal
        }
    }

    var title: String {
        switch self {
        case .power: return "电源操作"
        case .file: return "文件传输"
        case .terminal: return "终端"
        }
    }

    /// Icon, shared by the floating menu and the panel headers.
    var symbolName: String {
        switch self {
        case .power: return "power"
        case .file: return "folder.badge.gearshape"
        case .terminal: return "terminal"
        }
    }
}

// MARK: - Unavailability

/// Why a feature cannot be used. Every case has a user-facing sentence, because
/// the alternative — a disabled button with no explanation — is exactly the
/// failure this file exists to avoid.
enum QDSKUnavailableReason: Equatable {

    /// The session is VNC/RFB. Not a bug, not an error, just a different
    /// protocol: the host routes RFB clients to a different server.
    case vncCompatibilityMode

    /// No session at all.
    case notConnected

    /// The host is a QDSK peer but did not grant the bit.
    case capabilityNotGranted(QDSKFeature)

    /// Another operation owns the single transfer slot.
    case busy(String)

    /// Something the channel was told and wants to pass through verbatim.
    case other(String)

    /// A full sentence. Used as the body of a panel's placeholder, so it has to
    /// stand alone without a heading above it.
    ///
    /// This lives on the reason rather than on `QDSKFeatureAvailability`
    /// because most call sites hold the reason, not the availability: a panel
    /// checks availability once up front, then keeps working with whatever
    /// reason came back (a transfer that failed midway has a reason, not an
    /// availability). Putting the text here means those sites do not have to
    /// rewrap the reason in an availability just to format it.
    var message: String {
        switch self {
        case .vncCompatibilityMode:
            return "这个功能需要手机端 App 直接连接被控端，"
                + "当前是 VNC 兼容模式，连的是被控端的 VNC 服务，"
                + "两边协议不同，所以这一页现在只能看不能操作。"
        case .notConnected:
            return "还没有连上被控端。连上之后再打开这一页。"
        case .capabilityNotGranted(let feature):
            return "被控端没有开启「\(feature.title)」，"
                + "在它那台电脑的设置里打开之后重新连接就会生效。"
        case .busy(let why):
            return why
        case .other(let text):
            return text
        }
    }

    /// One short line for a row's trailing label. The long text above goes in
    /// the footer; a row cannot hold a paragraph.
    var shortLabel: String {
        switch self {
        case .vncCompatibilityMode:
            return "当前模式不支持"
        case .notConnected:
            return "未连接"
        case .capabilityNotGranted:
            return "未开启"
        case .busy:
            return "占用中"
        case .other:
            return "不可用"
        }
    }
}

/// The answer a panel gets before it does anything.
enum QDSKFeatureAvailability: Equatable {

    case available
    case unavailable(QDSKUnavailableReason)

    var isAvailable: Bool {
        if case .available = self { return true }
        return false
    }

    /// The reason behind an unavailable answer, or `nil` when it is available.
    /// Lets a caller that only needs the text go straight to `reason.message`.
    var reason: QDSKUnavailableReason? {
        if case .unavailable(let reason) = self { return reason }
        return nil
    }

    /// A full sentence. Forwards to the reason; the available case needs its
    /// own wording because there is no reason to ask.
    var message: String {
        switch self {
        case .available:
            return "可以使用。"
        case .unavailable(let reason):
            return reason.message
        }
    }

    /// One short line for a row's trailing label.
    var shortLabel: String {
        switch self {
        case .available:
            return "可用"
        case .unavailable(let reason):
            return reason.shortLabel
        }
    }
}

// MARK: - Mode

/// How the current session reached the host. Purely informational — it exists
/// so the panels can say which mode they are in without guessing from a nil
/// channel.
enum QDSKChannelMode: Equatable {

    /// Plain RFB/VNC. No QDSK frames in either direction.
    case vncCompatibility

    /// A QDSK peer. Capabilities decide what is actually usable.
    case native

    var title: String {
        switch self {
        case .vncCompatibility: return "VNC 兼容模式"
        case .native: return "直连模式"
        }
    }
}

// MARK: - Send result

/// Outcome of writing one frame.
///
/// A `Bool` would have been shorter and wrong: "the socket queue is full, try
/// again" and "this session does not speak QDSK" need different UI ("重试" vs a
/// permanent explanation), and collapsing them makes the file-transfer panel
/// retry forever against a channel that will never accept a byte.
enum QDSKSendResult: Equatable {

    case sent
    /// Nothing was written and the same call may succeed shortly.
    case wouldBlock
    /// Nothing was written and the same call will never succeed.
    case unavailable(QDSKUnavailableReason)
    /// The connection is gone.
    case disconnected

    var didSend: Bool {
        if case .sent = self { return true }
        return false
    }

    /// Whether retrying the identical call could work.
    var isRetryable: Bool {
        switch self {
        case .wouldBlock:
            return true
        case .sent, .unavailable, .disconnected:
            return false
        }
    }
}

// MARK: - The protocol

/// Everything the panels need from a transport, and nothing else.
///
/// Deliberately narrow. A QDSK session implements them by handing frames to its
/// `NWConnection`; the panels never learn that `NWConnection` exists.
/// Implementations may be called from any thread; the bytes are handed off
/// synchronously and buffered by the transport.
protocol QDSKChannel: AnyObject {

    /// Which protocol the session is speaking.
    var mode: QDSKChannelMode { get }

    /// What the host granted, or `.unknown` when nothing was negotiated.
    var capabilityState: QDSKCapabilityState { get }

    /// Whether the underlying connection is up.
    var isConnected: Bool { get }

    /// Writes one complete frame (a `QDSK.frame(...)` blob, header included).
    ///
    /// Returns `.unavailable` without touching the socket when `feature` is not
    /// granted — the capability check lives here so it cannot be skipped.
    func send(_ frame: Data, for feature: QDSKFeature) -> QDSKSendResult

    /// Allocates a request id that is unique across the whole session.
    ///
    /// Shared across panels on purpose: replies are correlated by `reqId`
    /// alone, so two panels handing out the same number would misroute a reply.
    func makeRequestID() -> UInt32

    /// Registers a sink for inbound `FT_CTRL` bodies.
    ///
    /// Inbound dispatch is a subscription rather than a `receive(_:)` call on
    /// the panel's session object: the transport does not know about
    /// `ObservableObject`s, and the panel is the one that must hop to the main
    /// actor before mutating. Panels register in their `init`, so a channel can
    /// hold at most one handler per channel type — that is the real constraint
    /// here, and it matches how the sheets work (one panel open at a time).
    func setControlHandler(_ handler: ((QDSKControlMessage) -> Void)?)

    /// Registers a sink for inbound `FT_FILE` bodies.
    func setFileHandler(_ handler: ((QDSKFileFrame) -> Void)?)

    /// Registers a sink for inbound `FT_TERM` bodies.
    func setTermHandler(_ handler: ((QDSKTermFrame) -> Void)?)
}

// MARK: - Capability state → availability

extension QDSKChannel {

    /// The one place that turns (mode, capability state, feature) into an
    /// answer. Panels call this; they never inspect bits themselves.
    func availability(for feature: QDSKFeature) -> QDSKFeatureAvailability {
        guard mode == .native else {
            return .unavailable(.vncCompatibilityMode)
        }
        guard isConnected else {
            return .unavailable(.notConnected)
        }
        switch capabilityState {
        case .unknown:
            // A native session that never received a caps frame is in the same
            // position as one that received an empty bitmap: nothing is granted.
            //
            // Deliberately stricter than the Android client, which uses a second
            // predicate (`caps != -1 && (caps & cap) == 0`) in the panels that are
            // "worth trying once" — power, mainly — so an old host that never
            // sends caps can still be asked. We do not copy that: our host always
            // answers FT_CAPS immediately after FT_ACK (`session.cpp`, the
            // `capDropped_` path exists precisely because it is mandatory), so
            // `.unknown` here really does mean the handshake did not finish, and
            // firing a control frame into that state would fail anyway. If a
            // non-QDSK host ever needs to be supported, this is the branch to
            // revisit.
            return .unavailable(.capabilityNotGranted(feature))
        case .negotiated:
            if capabilityState.grants(feature.capability) {
                return .available
            }
            return .unavailable(.capabilityNotGranted(feature))
        }
    }

    /// Convenience for the panels' guard statements.
    func canUse(_ feature: QDSKFeature) -> Bool {
        return availability(for: feature).isAvailable
    }
}

// MARK: - Unavailable channel

/// The channel a VNC session gets.
///
/// It refuses every write, reports `.vncCompatibility`, and never allocates a
/// socket — so opening any panel in VNC mode costs nothing and cannot fail.
/// Every `send` returns `.unavailable(.vncCompatibilityMode)` rather than
/// `.disconnected`, because the two produce different copy: one is "this will
/// never work in this mode", the other is "reconnect and try again".
final class UnavailableChannel: QDSKChannel {

    /// Injected so a panel can be exercised with the copy for a different
    /// reason — used by the SwiftUI previews to show the "not granted" state
    /// without a host that can produce it.
    private let reason: QDSKUnavailableReason?
    private let modeOverride: QDSKChannelMode?

    private let lock = NSLock()
    private var counter: UInt32

    init(reason: QDSKUnavailableReason? = nil,
         mode: QDSKChannelMode? = nil,
         startingRequestID: UInt32 = 1) {
        self.reason = reason
        self.modeOverride = mode
        self.counter = startingRequestID
    }

    var mode: QDSKChannelMode {
        return modeOverride ?? .vncCompatibility
    }

    var capabilityState: QDSKCapabilityState {
        return .unknown
    }

    var isConnected: Bool {
        // "Connected" in VNC mode is true — the remote picture is live. The
        // feature is still unavailable, and `availability(for:)` says why. If
        // this returned false the panels would all claim "未连接" while a
        // perfectly good session was on screen.
        return mode != .vncCompatibility || modeOverride == nil
    }

    func send(_ frame: Data, for feature: QDSKFeature) -> QDSKSendResult {
        if let reason = reason {
            return .unavailable(reason)
        }
        if modeOverride == .native {
            // A native channel that grants nothing: mimic the real behaviour
            // rather than the VNC copy, so the preview is faithful.
            return .unavailable(.capabilityNotGranted(feature))
        }
        return .unavailable(.vncCompatibilityMode)
    }

    func makeRequestID() -> UInt32 {
        lock.lock()
        defer { lock.unlock() }
        let value = counter
        counter &+= 1
        // 0 is a legal id but reads as "unset" in logs and in the host's
        // diagnostics, so skip it.
        if counter == 0 { counter = 1 }
        return value
    }

    // No frames ever arrive in VNC mode, so every registration is accepted and
    // dropped. A panel that registers here keeps its initial "never heard from
    // the host" state, which is exactly right: its `availability` already says
    // why it cannot work.
    func setControlHandler(_ handler: ((QDSKControlMessage) -> Void)?) {}
    func setFileHandler(_ handler: ((QDSKFileFrame) -> Void)?) {}
    func setTermHandler(_ handler: ((QDSKTermFrame) -> Void)?) {}
}
