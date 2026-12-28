//
//  PowerPanel.swift
//  XLinkRemote
//
//  Remote power: lock, shut down, restart, and wake-on-LAN.
//
//  ============================ THE TWO HARD RULES ==========================
//  1. Shutdown and restart are irreversible from the user's seat — the screen
//     they are looking at disappears — so they get a confirmation *and* a
//     cancellable countdown. The countdown is not decoration: the host defers
//     the actual call by `delaySec` precisely so this window exists
//     (`power_rpc.cpp`, "reply first, act second"). Cancelling sends
//     `kCtrlCancelPower`, which the host honours until its timer fires.
//
//  2. Wake-on-LAN cannot be confirmed by anyone. The host emits the magic
//     packet on every up interface and reports *that it did*; whether the
//     machine came up is unknowable from here (`common.h:352-357`). So the
//     success copy says "已发送唤醒包（无法确认是否开机）" and nothing else.
//     "已开机" would be a claim the UI cannot support.
//
//  ============================ THREADING NOTE =============================
//  `QDSKPowerSession` is intentionally NOT `@MainActor`. A `View.init` is
//  nonisolated, so constructing a `@MainActor` object inside
//  `StateObject(wrappedValue:)` is a main-actor-isolation violation that costs
//  nothing to avoid: every entry point into the class is called from the main
//  thread (SwiftUI actions), and the one place that mutates from a background
//  task does so inside an explicit `Task { @MainActor in }`. Marking the class
//  instead would have forced `@MainActor` onto the panel's `init` too.
//

import SwiftUI
import Combine

// MARK: - Session

/// Drives the power panel's state machine and owns the countdown.
///
/// A class rather than `@State` fields because the countdown is async, and a
/// single owner makes it obvious which transitions are legal and which ones
/// race. All mutable state is `@Published` and written on the main thread.
final class QDSKPowerSession: ObservableObject {

    // MARK: Phase

    enum Phase: Equatable {
        case idle
        /// A request is on the wire and no reply has arrived yet.
        case awaitingReply(op: QDSKControlOp)
        /// The host accepted a shutdown/restart and is counting down.
        case countingDown(op: QDSKControlOp, secondsLeft: Int)
        /// Asked the host for its MAC; waiting for the 6-byte reply.
        ///
        /// Kept separate from `.awaitingReply` only because its timeout text is
        /// different ("no MAC came back" vs "no answer came back"); both are
        /// busy states waiting on one reply.
        case awaitingWakeHint
        /// The magic packet was handed to the host. Not "the machine woke".
        case wakeSent
        case failed(String)

        var isBusy: Bool {
            switch self {
            case .awaitingReply, .awaitingWakeHint, .countingDown:
                return true
            case .idle, .wakeSent, .failed:
                return false
            }
        }
    }

    // MARK: Published state

    @Published private(set) var phase: Phase = .idle
    /// One line for the status row. Set by every transition.
    @Published private(set) var statusText: String = ""
    @Published private(set) var statusIsError: Bool = false
    /// MAC the host reported, formatted for display. Empty until the host
    /// answers `kCtrlPowerOnHint`.
    @Published private(set) var reportedMAC: String = ""
    /// True once a wake packet went out, so the row can stop offering it again.
    @Published private(set) var didSendWake: Bool = false

    // MARK: Dependencies

    private let channel: QDSKChannel
    private var countdownTask: Task<Void, Never>?
    private var hintTimeoutTask: Task<Void, Never>?
    /// Guards `lock` and `wakeOnLAN`, which have no countdown to fall back on.
    /// Without it a single lost reply leaves `phase == .awaitingReply` forever,
    /// `Phase.isBusy` stays true, and every button in the panel goes grey with
    /// the status line stuck on "等待被控端确认…" -- recoverable only by closing
    /// and reopening the sheet. See `startReplyTimeout()`.
    private var replyTimeoutTask: Task<Void, Never>?
    private var pendingRequestID: UInt32 = 0

    /// Seconds requested from the host. Mirrors `PowerOptions::defaultDelaySec`
    /// (`power_rpc.h`: 5) so the client-side countdown and the host's timer
    /// start from the same number instead of the client guessing.
    private let countdownSeconds = 5

    init(channel: QDSKChannel) {
        self.channel = channel
        // Subscribed, not pushed: the transport is deliberately unaware of the
        // panels. `[weak self]` because the channel lives as long as the
        // connection, while this session dies with the sheet.
        channel.setControlHandler { [weak self] message in
            guard let self = self else { return }
            DispatchQueue.main.async {
                self.receive(message)
            }
        }
    }

    deinit {
        countdownTask?.cancel()
        hintTimeoutTask?.cancel()
        replyTimeoutTask?.cancel()
    }

    // MARK: Availability

    var availability: QDSKFeatureAvailability {
        return channel.availability(for: .power)
    }

    var isAvailable: Bool {
        return availability.isAvailable
    }

    // MARK: Actions

    /// Lock is deliberately not confirmed and not counted down: it is
    /// non-destructive and the user recovers by typing their password
    /// (`common.h:345`).
    func lock() {
        guard isAvailable, !phase.isBusy else { return }
        let requestID = channel.makeRequestID()
        let frame = QDSK.controlFrame(op: .lock, requestID: requestID)
        guard handleSendResult(channel.send(frame, for: .power), op: .lock) else { return }
        pendingRequestID = requestID
        phase = .awaitingReply(op: .lock)
        statusText = "已请求锁屏，等待被控端确认…"
        statusIsError = false
        startReplyTimeout()
    }

    /// Shutdown. The caller has already shown the confirmation dialog; this
    /// only puts the request on the wire and starts the countdown.
    func powerOff() {
        sendShutdown(op: .powerOff)
    }

    func reboot() {
        sendShutdown(op: .reboot)
    }

    private func sendShutdown(op: QDSKControlOp) {
        guard isAvailable, !phase.isBusy else { return }

        let requestID = channel.makeRequestID()
        let frame = QDSK.powerFrame(op: op,
                                    requestID: requestID,
                                    delaySeconds: countdownSeconds)
        guard handleSendResult(channel.send(frame, for: .power), op: op) else { return }

        pendingRequestID = requestID
        phase = .countingDown(op: op, secondsLeft: countdownSeconds)
        statusText = op == .powerOff
            ? "已请求关机，\(countdownSeconds) 秒后执行。现在还可以取消。"
            : "已请求重启，\(countdownSeconds) 秒后执行。现在还可以取消。"
        statusIsError = false
        startCountdown(op: op)
    }

    /// Cancels the pending shutdown — both the local countdown and, via
    /// `kCtrlCancelPower`, the host's timer. Without the second half the machine
    /// would still go down after the countdown the user just dismissed.
    func cancelPending() {
        countdownTask?.cancel()
        countdownTask = nil

        // The op inside the phase is not needed: both shutdown kinds cancel the
        // same way, and the reply (not the request) decides what to tell the user.
        guard case .countingDown = phase else { return }

        let requestID = channel.makeRequestID()
        let frame = QDSK.controlFrame(op: .cancelPower, requestID: requestID)
        let result = channel.send(frame, for: .power)

        // A failed cancel is a real problem, not a cosmetic one: the host will
        // still power the machine off. Say so plainly instead of showing a
        // reassuring "已取消".
        switch result {
        case .sent:
            // ================== DO NOT SAY "已取消" HERE ==================
            // The bytes leaving this phone proves nothing about the host. If the
            // kernel already committed the shutdown, `AbortSystemShutdownW` fails
            // and the machine goes down anyway -- and this used to report that
            // outcome as a green "已取消关机。" with no error flag, which is the
            // one place in this app where the UI lies about something
            // irreversible. So: wait for the host's actual verdict, with a
            // timeout so a lost reply cannot wedge the panel in a busy state.
            pendingRequestID = requestID
            phase = .awaitingReply(op: .cancelPower)
            statusText = "已发出取消请求，正在等待被控端确认…"
            statusIsError = false
            startReplyTimeout()
        case .unavailable(let reason):
            phase = .failed(reason.message)
            statusText = "取消请求没能发出去，被控端可能仍然会按计划执行。"
            statusIsError = true
        case .wouldBlock:
            phase = .failed("网络繁忙，取消请求没有发出去。被控端可能仍然会按计划执行。")
            statusIsError = true
        case .disconnected:
            phase = .failed("连接已断开，无法取消。如果被控端仍在运行，它会照原计划执行。")
            statusIsError = true
        }
    }

    /// Step one of wake-on-LAN: ask the host which MAC to target.
    ///
    /// Done as a round trip rather than by looking for the address locally
    /// because the phone is normally on a different subnet than the machine that
    /// needs waking, and only the host knows its own NIC addresses.
    func requestWakeHint() {
        guard isAvailable, !phase.isBusy else { return }

        let requestID = channel.makeRequestID()
        let frame = QDSK.controlFrame(op: .powerOnHint, requestID: requestID)
        guard handleSendResult(channel.send(frame, for: .power), op: .powerOnHint) else {
            return
        }

        pendingRequestID = requestID
        phase = .awaitingWakeHint
        statusText = "正在向被控端询问网卡地址…"
        statusIsError = false
        startHintTimeout()
    }

    /// Step two: hand the MAC to the host and let it emit the packet.
    ///
    /// Note what is *not* claimed afterwards: the host's reply means the packet
    /// left its interfaces. It cannot mean the machine is awake, and neither can
    /// this app.
    func sendWake(mac: Data) {
        guard isAvailable, !phase.isBusy else { return }
        guard mac.count == 6 else {
            fail("唤醒地址必须是 6 个字节，例如 1A:2B:3C:4D:5E:6F。")
            return
        }

        let requestID = channel.makeRequestID()
        let frame = QDSK.controlFrame(op: .wakeOnLAN, requestID: requestID, tail: mac)
        guard handleSendResult(channel.send(frame, for: .power), op: .wakeOnLAN) else {
            return
        }

        pendingRequestID = requestID
        phase = .awaitingReply(op: .wakeOnLAN)
        statusText = "已请求被控端发送唤醒包…"
        statusIsError = false
        startReplyTimeout()
    }

    // MARK: Reply intake

    /// Entry point for the transport, called with every decoded FT_CTRL frame.
    ///
    /// The host answers every well-formed request exactly once, including the
    /// ones it refuses (`power_rpc.cpp:16`), so a missing reply is a real fault
    /// rather than a policy quirk worth special-casing.
    func receive(_ message: QDSKControlMessage) {
        // Only a reply to the request we are actually waiting for may change
        // state. When nothing is pending (`pendingRequestID == 0`) there is no
        // request whose answer this could be, so it is somebody else's frame --
        // a late reply, a duplicate, or a request issued by another component
        // sharing this channel. Acting on one of those used to flip the panel to
        // "已发送唤醒包" for a wake the user never asked for, so the guard is on
        // "do we have a pending id", not just "does the id match".
        guard pendingRequestID != 0, message.requestID == pendingRequestID else {
            return
        }

        // The reply arrived: stop betting on a timeout for it. Whatever the
        // fate of this request, it has now been answered.
        replyTimeoutTask?.cancel()
        replyTimeoutTask = nil

        if message.isError {
            let code = message.errorCode
            // Worth spelling out: -1 on a power op means the host's
            // `remote_allow_power` policy is off, not that anything failed.
            if code == QDSKErrorCode.denied.rawValue, message.op.isShutdownKind {
                fail("被控端没有开启远程关机权限。要在那台电脑的设置里打开之后才能用。")
                return
            }
            // kCtrlErrTooLate on a cancel is the important one: the machine is
            // already going down and no amount of retrying changes that. Say it
            // in those words instead of a bare error code, because the user is
            // about to believe the opposite.
            if code == QDSKErrorCode.tooLate.rawValue, message.op == .cancelPower {
                fail("取消得太晚了：被控端已经进入关机流程，无法再取消。")
                return
            }
            fail(QDSK.errorText(code))
            return
        }

        switch message.op {
        case .lock:
            pendingRequestID = 0
            phase = .idle
            statusText = "已锁屏。"
            statusIsError = false

        case .powerOff, .reboot:
            // Already showing the countdown; this reply confirms the host armed
            // its timer. Do not restart the local countdown — the two would
            // drift apart and the client would promise a different moment than
            // the host acts on.
            //
            // The request is answered, so its id is retired here. Leaving it set
            // would keep `pendingRequestID != 0` while the phase is no longer
            // waiting for anything, which is exactly the "idle but still matching
            // a stale reply" state the guard at the top of this function is meant
            // to rule out.
            pendingRequestID = 0
            statusText = message.op == .powerOff
                ? "被控端已接受关机请求，正在倒计时。"
                : "被控端已接受重启请求，正在倒计时。"
            statusIsError = false

        case .powerOnHint:
            hintTimeoutTask?.cancel()
            hintTimeoutTask = nil
            guard message.tail.count >= 6 else {
                // The host replies `kCtrlErrUnsupported` when it has no usable
                // NIC; an empty tail here means a host that answers but does not
                // fill the address in. Fall back to manual entry, not a dead end.
                fail("被控端没有返回可用的网卡地址，可以在下面手动填写。")
                return
            }
            let mac = message.tail.prefix(6)
            reportedMAC = QDSKPowerSession.formatMAC(Data(mac))
            LanWake.saveMAC(Data(mac))
            pendingRequestID = 0
            phase = .idle
            statusText = "已取得网卡地址，可以发送唤醒包了。"
            statusIsError = false

        case .wakeOnLAN:
            pendingRequestID = 0
            didSendWake = true
            phase = .wakeSent
            // The sentence the whole feature has to get right. The host said it
            // emitted the packet; nothing here knows whether the machine came up.
            statusText = "已发送唤醒包（无法确认是否开机）"
            statusIsError = false

        case .cancelPower:
            // Only reachable when this session really sent the cancel and the
            // host really answered success -- `cancelPending()` now waits for
            // this frame instead of trusting the write. So the sentence is a
            // statement about the host, not about the phone's send buffer.
            pendingRequestID = 0
            phase = .idle
            statusText = "被控端已取消计划中的操作。"
            statusIsError = false

        case .ping, .info:
            // Unreachable through this panel: neither is ever sent from here, so
            // neither ever sets `pendingRequestID`, and the guard at the top of
            // this function rejects their replies. Kept because the switch has
            // to cover every op; clearing `pendingRequestID` is harmless if a
            // future caller does wait on one of them.
            pendingRequestID = 0
            phase = .idle
        }
    }

    // MARK: Countdown

    private func startCountdown(op: QDSKControlOp) {
        countdownTask?.cancel()
        // `@MainActor` on the task closure, not on the class: the tick mutates
        // `@Published` state and every other writer is a SwiftUI action, which
        // is already on the main thread.
        countdownTask = Task { @MainActor [weak self] in
            guard let self = self else { return }
            var remaining = self.countdownSeconds - 1
            while remaining >= 0 {
                let slept = await QDSKPowerSession.sleep(seconds: 1)
                if Task.isCancelled || !slept { return }
                if Task.isCancelled { return }
                if remaining > 0 {
                    self.phase = .countingDown(op: op, secondsLeft: remaining)
                } else {
                    self.finishCountdown(op: op)
                    return
                }
                remaining -= 1
            }
        }
    }

    private func finishCountdown(op: QDSKControlOp) {
        countdownTask = nil
        // A cancel may have raced the last tick: `cancelPending()` stops this
        // task, but a tick that already passed its cancellation check can still
        // arrive here. If we are now waiting on the host's cancel verdict, that
        // verdict is the truth about whether the machine is going down, so leave
        // the phase alone instead of overwriting it with "倒计时结束".
        if case .awaitingReply(let awaiting) = phase,
           awaiting == .cancelPower,
           pendingRequestID != 0 {
            return
        }
        phase = .idle
        statusText = op == .powerOff
            ? "倒计时结束，被控端应当已经关机。画面断开是正常的。"
            : "倒计时结束，被控端应当正在重启。画面断开是正常的。"
        statusIsError = false
    }

    private func startHintTimeout() {
        hintTimeoutTask?.cancel()
        hintTimeoutTask = Task { @MainActor [weak self] in
            let slept = await QDSKPowerSession.sleep(seconds: 6)
            guard slept, let self = self else { return }
            guard case .awaitingWakeHint = self.phase else { return }
            self.hintTimeoutTask = nil
            self.fail("被控端没有回应网卡地址。可能是版本较旧，可以在下面手动填写。")
        }
    }

    /// Bounds the wait for `lock` and `wakeOnLAN`, which unlike shutdown have no
    /// countdown to end the busy state on their own.
    ///
    /// Six seconds matches the wake-hint timeout and the host's own `kCtrlInfo`
    /// latency budget on a LAN; a reply that takes longer than that is not
    /// coming. The failure has to be explicit rather than just not-busy, because
    /// the user's request ("lock the machine") came back unconfirmed and they
    /// should not walk away assuming it worked.
    private func startReplyTimeout() {
        replyTimeoutTask?.cancel()
        replyTimeoutTask = Task { @MainActor [weak self] in
            let slept = await QDSKPowerSession.sleep(seconds: 6)
            guard slept, let self = self else { return }
            // Only a still-pending `.awaitingReply` is ours; a reply may have
            // arrived and moved the phase on while we slept.
            guard case .awaitingReply(let op) = self.phase else { return }
            self.replyTimeoutTask = nil
            self.fail("被控端没有回应这次\(op.displayName)请求，"
                + "可能是版本较旧或刚才掉线了。请确认状态后再试。")
        }
    }

    // MARK: Helpers

    /// Shared handling of "we could not even put the bytes on the wire".
    /// Returns true when the caller should proceed to wait for a reply.
    @discardableResult
    private func handleSendResult(_ result: QDSKSendResult,
                                  op: QDSKControlOp) -> Bool {
        switch result {
        case .sent:
            return true
        case .wouldBlock:
            fail("网络繁忙，请求没有发出去。稍后再试。")
            return false
        case .unavailable(let reason):
            fail(reason.message)
            return false
        case .disconnected:
            fail("连接已断开。")
            return false
        }
    }

    private func fail(_ message: String) {
        pendingRequestID = 0
        // Any pending timeout belongs to the request that just failed; leaving
        // it armed would let it fire later against an unrelated phase.
        replyTimeoutTask?.cancel()
        replyTimeoutTask = nil
        phase = .failed(message)
        statusText = message
        statusIsError = true
    }

    // MARK: Static helpers

    /// One second, cancellable. Returns false when the task was cancelled.
    private static func sleep(seconds: Int) async -> Bool {
        do {
            try await Task.sleep(nanoseconds: UInt64(max(0, seconds)) * 1_000_000_000)
            return true
        } catch {
            return false
        }
    }

    /// "1A:2B:3C:4D:5E:6F" from six bytes.
    static func formatMAC(_ mac: Data) -> String {
        return mac.map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    /// Accepts `AA:BB:CC:DD:EE:FF`, `AA-BB-…`, `aabb.ccdd.eeff` and bare
    /// `AABBCCDDEEFF`, because every network tool prints it differently and a
    /// user who has the MAC in front of them should not have to reformat it.
    static func parseMAC(_ text: String) -> Data? {
        let separators = CharacterSet(charactersIn: ":-. ")
        let kept = text.unicodeScalars.filter { !separators.contains($0) }
        let cleaned = String(String.UnicodeScalarView(kept))
        guard cleaned.count == 12 else { return nil }
        guard cleaned.unicodeScalars.allSatisfy({ scalar in
            let value = scalar.value
            let isDigit = value >= 48 && value <= 57
            let isUpper = value >= 65 && value <= 70
            let isLower = value >= 97 && value <= 102
            return isDigit || isUpper || isLower
        }) else { return nil }

        var data = Data()
        var index = cleaned.startIndex
        for _ in 0..<6 {
            let next = cleaned.index(index, offsetBy: 2)
            // Failure is impossible after the count and hex checks above, but
            // this is shipped code: guard rather than force-unwrap.
            guard let byte = UInt8(cleaned[index..<next], radix: 16) else { return nil }
            data.append(byte)
            index = next
        }
        return data.count == 6 ? data : nil
    }
}

// MARK: - Panel view

struct PowerPanel: View {

    let channel: QDSKChannel

    @StateObject private var session: QDSKPowerSession
    @State private var pendingConfirmation: PendingConfirmation?
    @State private var manualMAC: String = ""
    @State private var lanWakeStatus: String?

    /// Which destructive action the confirmation dialog is asking about.
    /// `nil` means the dialog is down. `.confirmationDialog` wants a `Bool`
    /// binding, so the item is bridged through the computed binding below.
    private enum PendingConfirmation: String, Identifiable {
        case powerOff
        case reboot

        var id: String { return rawValue }

        var title: String {
            return self == .powerOff ? "确认关闭被控端？" : "确认重启被控端？"
        }

        var confirmLabel: String {
            return self == .powerOff ? "关机" : "重启"
        }

        var explanation: String {
            switch self {
            case .powerOff:
                // The third sentence is not boilerplate: the host passes
                // `bForceAppsClosed = TRUE` (power_rpc.cpp:487-490) on purpose,
                // because an unsaved-document dialog on an unattended machine
                // turns a requested shutdown into a shutdown that silently never
                // happens. The user's unsaved work in Word or an editor is
                // therefore discarded with no prompt, and on a phone there is no
                // other cue to warn them.
                return "被控端会在 5 秒后关机，这段时间里可以取消。"
                    + "那台电脑上未保存的文档会被直接关闭，不会弹出保存提示。"
                    + "关机后画面会断开，需要有唤醒功能或有人在现场才能再开机。"
            case .reboot:
                return "被控端会在 5 秒后重启，这段时间里可以取消。"
                    + "那台电脑上未保存的文档会被直接关闭，不会弹出保存提示。"
                    + "重启期间画面会断开，开机后重新连接即可。"
            }
        }
    }

    init(channel: QDSKChannel) {
        self.channel = channel
        _session = StateObject(wrappedValue: QDSKPowerSession(channel: channel))
    }

    var body: some View {
        PanelScaffold(title: "电源", systemImage: "power") {
            Group {
                if session.isAvailable {
                    controlForm
                } else {
                    UnavailablePlaceholder(
                        feature: .power,
                        availability: session.availability,
                        capabilities: [
                            "锁屏：把被控端锁上，正在运行的程序不受影响。",
                            "关机 / 重启：先确认，再有 5 秒可取消的倒计时。",
                            "唤醒：让被控端代为发出唤醒包（是否真的开机由网卡决定）。"
                        ],
                        actionTitle: nil,
                        action: nil)
                }
            }
        }
        .confirmationDialog(
            pendingConfirmation?.title ?? "确认操作",
            isPresented: confirmationPresented,
            titleVisibility: .visible,
            presenting: pendingConfirmation
        ) { confirmation in
            Button(confirmation.confirmLabel, role: .destructive) {
                run(confirmation)
            }
            Button("取消", role: .cancel) {
                pendingConfirmation = nil
            }
        } message: { confirmation in
            Text(confirmation.explanation)
        }
    }

    // MARK: Form

    private var controlForm: some View {
        List {
            Section {
                PanelModeBanner(mode: channel.mode)
            }

            if !session.statusText.isEmpty {
                Section {
                    PanelStatusLine(text: session.statusText,
                                    kind: statusKind,
                                    busy: session.phase.isBusy)
                }
            }

            if case .countingDown(let op, let secondsLeft) = session.phase {
                Section {
                    countdownRow(op: op, secondsLeft: secondsLeft)
                }
            }

            Section {
                Button {
                    session.lock()
                } label: {
                    Label("锁屏", systemImage: "lock")
                }
                .disabled(session.phase.isBusy)

                Button {
                    pendingConfirmation = .reboot
                } label: {
                    Label("重启", systemImage: "arrow.clockwise")
                }
                .disabled(session.phase.isBusy)

                Button(role: .destructive) {
                    pendingConfirmation = .powerOff
                } label: {
                    Label("关机", systemImage: "power.circle")
                }
                .disabled(session.phase.isBusy)
            } header: {
                Text("电源")
            } footer: {
                Text("关机与重启都会先弹出确认，确认后还有 5 秒可以取消。"
                     + "被控端要在设置里打开远程电源权限，否则会直接拒绝。")
            }

            Section {
                if session.reportedMAC.isEmpty {
                    Button {
                        session.requestWakeHint()
                    } label: {
                        Label("读取被控端网卡地址", systemImage: "network")
                    }
                    .disabled(session.phase.isBusy)
                } else {
                    HStack {
                        Text("网卡地址")
                        Spacer()
                        Text(session.reportedMAC)
                            .font(.system(.body, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }

                TextField("手动填写，例如 1A:2B:3C:4D:5E:6F", text: $manualMAC)
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled(true)
                    .font(.system(.body, design: .monospaced))
                    .keyboardType(.asciiCapable)

                Button {
                    wakeUsingBestAddress()
                } label: {
                    Label("发送唤醒包", systemImage: "bolt.horizontal")
                }
                .disabled(session.phase.isBusy || wakeAddress == nil)

                Button {
                    sendLanWake()
                } label: {
                    Label("局域网广播唤醒（本机直接发）", systemImage: "dot.radiowaves.left.and.right")
                }
                .disabled(wakeAddress == nil)

                if let lanWakeStatus {
                    Text(lanWakeStatus)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if session.didSendWake {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "questionmark.circle")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                        Text("已发送唤醒包（无法确认是否开机）。"
                             + "被控端网卡收到包之后才会开机，"
                             + "有些机器要等十几秒，取决于网络和设备。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("唤醒")
            } footer: {
                Text("唤醒包由被控端代为发出，因为手机通常不在同一网段。"
                     + "「局域网广播唤醒」由本机直接发，只有 iPad 与电脑在同一 Wi-Fi/子网时有效，"
                     + "不会跨路由器；跨网需要路由器转发 UDP 9 定向广播或局域网内常开设备代发。"
                     + "发出之后没有任何办法确认机器是否真的开机，"
                     + "所以这里只会说「已发送」，不会说「已开机」。")
            }
        }
        .listStyle(.insetGrouped)
        .onAppear {
            if manualMAC.isEmpty, let cached = LanWake.cachedMAC() {
                manualMAC = QDSKPowerSession.formatMAC(cached)
            }
        }
    }

    private func countdownRow(op: QDSKControlOp, secondsLeft: Int) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: op == .powerOff ? "power.circle" : "arrow.clockwise")
                    .font(.system(size: 20))
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text(op == .powerOff
                         ? "\(secondsLeft) 秒后关机"
                         : "\(secondsLeft) 秒后重启")
                        .font(.headline)
                        .monospacedDigit()
                    Text("被控端已经接受请求，点下面的按钮还可以取消。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }

            Button(role: .cancel) {
                session.cancelPending()
            } label: {
                Text(op == .powerOff ? "取消关机" : "取消重启")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(.orange)
        }
        .padding(.vertical, 4)
    }

    // MARK: Wiring

    /// Bridges `Identifiable?` to the `Bool` that `.confirmationDialog` wants.
    private var confirmationPresented: Binding<Bool> {
        return Binding(
            get: { pendingConfirmation != nil },
            set: { isPresented in
                if !isPresented { pendingConfirmation = nil }
            }
        )
    }

    private var statusKind: PanelStatusLine.Kind {
        if session.statusIsError { return .failure }
        if session.phase.isBusy { return .working }
        return .success
    }

    /// Whatever the user typed wins; the host-reported MAC is the fallback.
    /// Both paths end in the same 6-byte `kCtrlWol` tail.
    private var wakeAddress: Data? {
        let typed = manualMAC.trimmingCharacters(in: .whitespacesAndNewlines)
        if !typed.isEmpty {
            return QDSKPowerSession.parseMAC(typed)
        }
        if !session.reportedMAC.isEmpty {
            return QDSKPowerSession.parseMAC(session.reportedMAC)
        }
        return nil
    }

    private func wakeUsingBestAddress() {
        // Silent on nil on purpose: the button is already disabled when both
        // sources are empty or unparseable, so reaching that branch means the
        // state changed under the tap and there is nothing useful to say.
        guard let address = wakeAddress else { return }
        session.sendWake(mac: address)
    }

    private func sendLanWake() {
        guard let address = wakeAddress else { return }
        let sent = LanWake.send(mac: address)
        if sent > 0 {
            lanWakeStatus = "已从本机向局域网广播 \(sent) 个唤醒包（需与电脑同一网络；无法确认是否开机）。"
        } else {
            lanWakeStatus = "没有发出去：本机没有可用的局域网 IPv4 接口（或未授权本地网络）。请在 Wi-Fi 下重试。"
        }
    }

    private func run(_ confirmation: PendingConfirmation) {
        pendingConfirmation = nil
        switch confirmation {
        case .powerOff:
            session.powerOff()
        case .reboot:
            session.reboot()
        }
    }
}

// MARK: - Previews

#if DEBUG
struct PowerPanel_Previews: PreviewProvider {

    static var previews: some View {
        Group {
            // The state the app actually ships in today: VNC session, no QDSK.
            PowerPanel(channel: UnavailableChannel())
                .previewDisplayName("VNC 兼容模式")

            // A native session that did not grant control — the "host has not
            // turned it on" copy, which is a different sentence from the above.
            PowerPanel(channel: UnavailableChannel(
                reason: .capabilityNotGranted(.power),
                mode: .native))
                .previewDisplayName("未开启电源权限")
        }
    }
}
#endif
