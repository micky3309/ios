//
//  TerminalPanel.swift
//  XLinkRemote
//
//  A shell on the controlled machine, drawn as a scrolling text view.
//
//  ============================ WHY IT LOOKS LIKE THIS ======================
//  This is NOT a terminal emulator. There is no VT parser, no cursor
//  addressing, no scroll region: the host sends the byte stream a pty would
//  have written to a real terminal, and those bytes can carry escape sequences
//  (`host$ ` prompts are plain text, but `ls --color`, vim and anything using
//  readline all emit them). Rendering them verbatim would show `ESC[32mgreen`.
//  So the stream is stripped of the sequences that would be invisible noise and
//  kept as plain text. That is a deliberate degradation, documented in the
//  panel's footer rather than hidden: full-screen TUI programs still will not
//  render correctly, and the user deserves to know before they open vim.
//
//  ============================ THE FOUR HARD RULES =========================
//  1. `Enter` sends CR (`\r`), not LF. See `QDSKTerminalKeys.enter` — the host
//     writes into the pty with no translation, so LF alone gives a staircase.
//
//  2. Output is capped at 2000 lines AND 240 KB, trimmed from the head. Without
//     a cap a `yes` or a build log grows the string until the app is killed by
//     the system — the memory watchdog does not care that the user "just
//     opened a terminal".
//
//  3. A resize sends `kTermResize` only when the clamped column/row count
//     actually changed. Sending on every SwiftUI layout pass would flood the
//     host with no-op resizes and, worse, trigger a shell reflow on each one.
//
//  4. Without `kCapTerm` the host answers nothing at all — `kTermStart` is
//     silently dropped and counted as noise. There is no error frame to wait
//     for, so the capability has to be checked *before* showing an input field,
//     or the user types into a void that never responds and never complains.
//

import SwiftUI
import Combine
import UIKit

// MARK: - Output buffer

/// The text the terminal shows, with the caps that keep the app alive.
///
/// Kept as a value type with mutating methods so the trimming logic is testable
/// and cannot be forgotten by a caller that only wanted to append.
struct QDSKTerminalBuffer: Equatable {

    /// Two countries of thought went into these two numbers; see the android
    /// `TerminalPanel.MAX_LINES` / `MAX_CHARS` for the same pair.
    static let maxLines = 2000
    static let maxCharacters = 240 * 1024

    private(set) var text: String = ""
    /// Number of `\n` in `text`, maintained incrementally so `trim()` does not
    /// have to rescan the whole buffer on every append.
    private(set) var lineCount: Int = 0
    /// True once anything was dropped, so the UI can say "older output was
    /// trimmed" instead of pretending the buffer starts at the beginning.
    private(set) var didTrim = false

    var isEmpty: Bool { return text.isEmpty }

    mutating func append(_ chunk: String) {
        guard !chunk.isEmpty else { return }
        text.append(chunk)
        lineCount += chunk.reduce(0) { $1 == "\n" ? $0 + 1 : $0 }
        trim()
    }

    mutating func clear() {
        text = ""
        lineCount = 0
        didTrim = false
    }

    /// Drops from the front until both caps are satisfied.
    ///
    /// Trimming always happens on a line boundary. Cutting mid-line would leave
    /// a half escape sequence or half a filename as the first thing the user
    /// sees, which reads as corruption rather than truncation.
    private mutating func trim() {
        guard !text.isEmpty else { return }

        if text.utf8.count > Self.maxCharacters {
            didTrim = true
            // Drop whole lines from the head until the byte count fits. The
            // removal is by character count from a UTF-8 byte budget, so it
            // over-drops slightly rather than risking an off-by-one on a
            // multi-byte character.
            let overflow = text.utf8.count - Self.maxCharacters
            if overflow > 0 {
                var cutIndex = text.startIndex
                var removedBytes = 0
                while cutIndex < text.endIndex && removedBytes < overflow {
                    if let newline = text[cutIndex...].firstIndex(of: "\n") {
                        let next = text.index(after: newline)
                        removedBytes += text[cutIndex..<next].utf8.count
                        cutIndex = next
                    } else {
                        // No newline left in the overflow region: the buffer is
                        // one enormous line. Drop it entirely rather than show
                        // a fragment.
                        cutIndex = text.endIndex
                        removedBytes = overflow
                    }
                }
                lineCount -= text[text.startIndex..<cutIndex]
                    .reduce(0) { $1 == "\n" ? $0 + 1 : $0 }
                text.removeSubrange(text.startIndex..<cutIndex)
            }
        }

        while lineCount > Self.maxLines {
            didTrim = true
            guard let newline = text.firstIndex(of: "\n") else { break }
            let cut = text.index(after: newline)
            lineCount -= 1
            text.removeSubrange(text.startIndex..<cut)
        }
    }
}

// MARK: - Escape stripping

/// Removes the ANSI/VT sequences that would otherwise appear as literal text.
///
/// This is a **strip**, not a parse: colour and cursor codes are deleted and the
/// printable characters around them are kept in order. Control characters that
/// matter for layout (CR, LF, tab, backspace) survive; everything else in C0 is
/// dropped. Partial sequences at a chunk boundary are held back so a sequence
/// split across two FT_TERM frames cannot leak a stray `ESC[` into the output.
struct QDSKTerminalTextFilter {

    /// Bytes carried over from the previous chunk because they might be the
    /// start of a sequence that has not finished arriving.
    private var pending: String = ""

    mutating func feed(_ input: String) -> String {
        var working = pending + input
        pending = ""

        // Hold back a trailing ESC or an unterminated CSI so the next chunk can
        // complete it. Only a short suffix can be a live prefix, so this never
        // buffers meaningfully.
        if let lastEscape = working.lastIndex(of: "\u{1B}") {
            let tail = working[working.index(after: lastEscape)...]
            if tail.isEmpty || Self.isIncompleteCSI(tail) {
                pending = String(working[lastEscape...])
                working = String(working[..<lastEscape])
            }
        }

        var output = String()
        output.reserveCapacity(working.count)
        var index = working.startIndex

        while index < working.endIndex {
            let character = working[index]

            if character == "\u{1B}" {
                index = working.index(after: index)
                guard index < working.endIndex else { break }
                let kind = working[index]

                if kind == "[" {
                    // CSI: parameters then a final byte in 0x40...0x7E.
                    index = working.index(after: index)
                    while index < working.endIndex {
                        let scalar = working[index]
                        if let value = scalar.unicodeScalars.first?.value,
                           value >= 0x40, value <= 0x7E {
                            index = working.index(after: index)
                            break
                        }
                        index = working.index(after: index)
                    }
                } else if kind == "]" {
                    // OSC: runs to BEL or ST. Titles and hyperlinks live here.
                    index = working.index(after: index)
                    while index < working.endIndex {
                        if working[index] == "\u{07}" {
                            index = working.index(after: index)
                            break
                        }
                        if working[index] == "\u{1B}" {
                            let next = working.index(after: index)
                            if next < working.endIndex, working[next] == "\\" {
                                index = working.index(after: next)
                                break
                            }
                        }
                        index = working.index(after: index)
                    }
                } else {
                    // Two-character sequence (ESC ( B, ESC =, ESC >, ...).
                    index = working.index(after: index)
                }
                continue
            }

            // Drop the C0 controls that only confuse a plain Text view. CR and
            // backspace are handled below; BEL and the rest are noise.
            if character == "\u{07}" {
                index = working.index(after: index)
                continue
            }

            if character == "\r" {
                // Drop the CR, keep whatever follows it.
                //
                // Two cases, one rule. In `\r\n` the LF that follows already
                // ends the line, so dropping the CR gives exactly one newline.
                // A *bare* CR is a progress-bar redraw (`10%\r50%\r100%`); a
                // plain Text view cannot return to column zero, and turning it
                // into a newline would turn one updating line into a thousand
                // lines of spam. Dropping it leaves the last frame on screen,
                // which is the readable half of the two bad options.
                index = working.index(after: index)
                continue
            }

            if character == "\u{08}" {
                if !output.isEmpty { output.removeLast() }
                index = working.index(after: index)
                continue
            }

            if let value = character.unicodeScalars.first?.value,
               value < 0x20, character != "\n", character != "\t" {
                index = working.index(after: index)
                continue
            }

            output.append(character)
            index = working.index(after: index)
        }

        return output
    }

    mutating func reset() {
        pending = ""
    }

    /// True when `tail` (which starts just after an ESC) could still grow into a
    /// complete sequence.
    private static func isIncompleteCSI(_ tail: Substring) -> Bool {
        guard let first = tail.first else { return true }
        if first == "[" || first == "]" {
            // A CSI/OSC with no final byte yet. Look for one.
            if first == "[" {
                return !tail.dropFirst().contains { character in
                    guard let value = character.unicodeScalars.first?.value else {
                        return false
                    }
                    return value >= 0x40 && value <= 0x7E
                }
            }
            return !tail.dropFirst().contains("\u{07}")
        }
        // ESC followed by nothing is a live prefix; anything else is complete.
        return tail.count == 1 && (first == "[" || first == "]" || first == "(")
    }
}

// MARK: - Session

/// Owns the terminal state machine: capability gate, start/resize, input echo
/// suppression, and the output buffer.
///
/// Not `@MainActor` for the same reason as the other panels: `View.init` is
/// nonisolated. Mutations arrive from SwiftUI actions or `Task { @MainActor }`.
final class QDSKTerminalSession: ObservableObject {

    // MARK: Published

    @Published private(set) var buffer = QDSKTerminalBuffer()
    /// The rendered snapshot. Separate from `buffer` so a burst of frames is
    /// coalesced into one view update instead of thousands.
    @Published private(set) var renderedText: String = ""
    @Published private(set) var didTrim = false
    /// True once the inbound sequence showed a gap. Sticky for the rest of the
    /// session: the missing bytes are gone for good, so nothing later in the
    /// stream can honestly retract the warning (see `gapNotice`).
    @Published private(set) var didDropFrames = false
    @Published private(set) var isRunning = false
    @Published private(set) var columns: Int = 80
    @Published private(set) var rows: Int = 24
    @Published private(set) var statusText: String = ""
    @Published private(set) var statusIsError: Bool = false

    // MARK: Dependencies

    private let channel: QDSKChannel
    private var filter = QDSKTerminalTextFilter()
    private var utf8 = QDSKIncrementalUTF8()
    private var outboundSequence: UInt32 = 0
    /// `seq` of the last inbound `.output` frame, `nil` before the first one.
    /// The host numbers output from 1 and reseeds it on every Start
    /// (`term_host.cpp:409`), so this is only ever compared for continuity.
    private var lastInboundSeq: UInt32?
    private var lastSentCols = 0
    private var lastSentRows = 0
    private var flushScheduled = false
    private var startTimeoutTask: Task<Void, Never>?

    init(channel: QDSKChannel) {
        self.channel = channel
        // Subscribed, not pushed: the transport has no idea this object exists.
        // `[weak self]` because the channel is owned by `ContentView` and
        // outlives the sheet.
        channel.setTermHandler { [weak self] frame in
            guard let self = self else { return }
            DispatchQueue.main.async {
                self.receive(frame)
            }
        }
    }

    deinit {
        startTimeoutTask?.cancel()
    }

    // MARK: Availability

    var availability: QDSKFeatureAvailability {
        return channel.availability(for: .terminal)
    }

    var isAvailable: Bool { return availability.isAvailable }

    /// True when the buffer was trimmed, shown as a one-line notice at the top.
    var trimNotice: String? {
        return didTrim ? "较早的输出已按 2000 行 / 240 KB 上限截断" : nil
    }

    /// Shown above the output when the inbound stream had a hole.
    ///
    /// Deliberately *sticky* rather than a transient flash: the missing bytes
    /// never arrive, so clean output afterwards cannot honestly retract the
    /// claim, and the user usually notices the problem while scrolling back
    /// through the text rather than at the instant the frame was dropped. It
    /// clears in `start()` (new session, new stream) and in `clear()` (the user
    /// discarded the very output the notice is about).
    var gapNotice: String? {
        return didDropFrames ? "输出有缺失（被控端到手机的链路丢了数据），下面的内容可能不完整。" : nil
    }

    // MARK: Lifecycle

    /// Sends `kTermStart`. Safe to call twice; the second call is a no-op while
    /// a session is live.
    func start() {
        guard isAvailable, !isRunning else { return }
        outboundSequence = channel.makeRequestID()
        filter.reset()
        utf8.reset()
        buffer.clear()
        renderedText = ""
        didTrim = false
        // A new session means a new inbound stream: the host reseeds its output
        // counter to 1 on Start (`term_host.cpp:409`), so carrying the old value
        // across would report a bogus gap on the first frame of every session.
        didDropFrames = false
        lastInboundSeq = nil
        columns = QDSK.clampCols(columns)
        rows = QDSK.clampRows(rows)
        lastSentCols = columns
        lastSentRows = rows

        let frame = QDSK.termStartFrame(columns: columns, rows: rows,
                                        sequence: outboundSequence)
        switch channel.send(frame, for: .terminal) {
        case .sent:
            isRunning = true
            statusText = "已请求终端会话 \(columns)×\(rows)"
            statusIsError = false
            startStartTimeout()
        case .wouldBlock:
            statusText = "网络繁忙，终端没有开起来。"
            statusIsError = true
        case .unavailable(let reason):
            statusText = reason.message
            statusIsError = true
        case .disconnected:
            statusText = "连接已断开。"
            statusIsError = true
        }
    }

    /// Tears the session down. The host also drops it when the control channel
    /// closes, so this is politeness rather than a correctness requirement.
    func close() {
        guard isRunning else { return }
        outboundSequence &+= 1
        let frame = QDSK.termCloseFrame(sequence: outboundSequence)
        _ = channel.send(frame, for: .terminal)
        isRunning = false
        startTimeoutTask?.cancel()
        startTimeoutTask = nil
        statusText = "终端已关闭。"
        statusIsError = false
    }

    /// Called from the view when the text area's size is known or changed.
    /// Columns/rows are derived from the measured character cell, then clamped
    /// to the protocol's range, then compared against what the host last heard.
    func updateSize(columns newColumns: Int, rows newRows: Int) {
        let clampedColumns = QDSK.clampCols(newColumns)
        let clampedRows = QDSK.clampRows(newRows)
        guard clampedColumns != columns || clampedRows != rows else { return }
        columns = clampedColumns
        rows = clampedRows

        guard isRunning else { return }
        guard clampedColumns != lastSentCols || clampedRows != lastSentRows else { return }

        outboundSequence &+= 1
        let frame = QDSK.termResizeFrame(columns: clampedColumns,
                                         rows: clampedRows,
                                         sequence: outboundSequence)
        if channel.send(frame, for: .terminal).didSend {
            lastSentCols = clampedColumns
            lastSentRows = clampedRows
        }
    }

    // MARK: Input

    /// Sends raw bytes to the pty. `\r` for Enter is decided in
    /// `QDSKTerminalKeys`, not here.
    func send(_ text: String) {
        guard isAvailable else { return }
        guard isRunning else {
            statusText = "终端还没连上，先点「连接终端」。"
            statusIsError = true
            return
        }
        guard !text.isEmpty else { return }
        outboundSequence &+= 1
        let frame = QDSK.termInputFrame(sequence: outboundSequence, text: text)
        switch channel.send(frame, for: .terminal) {
        case .sent:
            statusIsError = false
        case .wouldBlock:
            statusText = "网络繁忙，按键没有发出去。"
            statusIsError = true
        case .unavailable(let reason):
            statusText = reason.message
            statusIsError = true
        case .disconnected:
            statusText = "连接已断开。"
            statusIsError = true
        }
    }

    func clear() {
        buffer.clear()
        filter.reset()
        renderedText = ""
        didTrim = false
        // The notice describes the text that was just thrown away, so it goes
        // with it. `lastInboundSeq` deliberately survives: the stream did not
        // restart, and forgetting it would blind the very next comparison and
        // swallow a real gap right after a clear.
        didDropFrames = false
    }

    // MARK: Receive

    func receive(_ frame: QDSKTermFrame) {
        switch frame.op {
        case .output:
            // Gap detection before the bytes are touched. The host stamps every
            // output frame 1,2,3... per session (term_host.cpp:34-39) precisely
            // so a client can notice a hole: over TCP today a gap should be
            // impossible, but a backpressured or relayed future path would drop
            // frames silently, and a missing `make` error line is a wrong answer
            // the user cannot see. `&+` because the counter is a UInt32 that
            // wraps and `+` would trap there at 4 billion frames.
            if let last = lastInboundSeq, frame.sequence != last &+ 1 {
                // A jump back to exactly 1 is the host reseeding its counter in
                // Start() (term_host.cpp:409), not loss: a host process restart
                // or a reconnect can hand this client a fresh stream without the
                // client's own `start()` having run again (it early-returns while
                // `isRunning` is still true), so `lastInboundSeq` may survive
                // across it. Calling that a gap would cry wolf on every
                // reconnect, which trains the user to ignore the warning.
                //
                // The one wrap case where 1 really is a skip: after `last` hits
                // UInt32.max the next legitimate number is 0, so a 1 there means
                // frame 0 was lost. Reporting it costs nothing and keeps the
                // restart rule from hiding a real gap.
                if frame.sequence != 1 || last == UInt32.max {
                    didDropFrames = true
                }
            }
            lastInboundSeq = frame.sequence

            // Two decoders are needed, in this order, and the order matters:
            // `utf8` fixes characters split across frames, then `filter` strips
            // escape sequences. A sequence can itself straddle a boundary, so
            // the filter buffers its own partial tail.
            let text = utf8.decode(frame.payload)
            let cleaned = filter.feed(text)
            guard !cleaned.isEmpty else {
                // A frame that was entirely a split character is normal and must
                // not clear the buffer or show as "no output".
                return
            }
            buffer.append(cleaned)
            scheduleFlush()

        case .start:
            // The host echoes the geometry it actually granted. Adopt it,
            // because it is authoritative: a host with a smaller pty limit
            // clamps and the local numbers would make every resize a fight.
            isRunning = true
            startTimeoutTask?.cancel()
            startTimeoutTask = nil
            if frame.columns > 0 { columns = QDSK.clampCols(Int(frame.columns)) }
            if frame.rows > 0 { rows = QDSK.clampRows(Int(frame.rows)) }
            lastSentCols = columns
            lastSentRows = rows
            statusText = "终端已连接 \(columns)×\(rows)"
            statusIsError = false

        case .resize:
            if frame.columns > 0 { columns = QDSK.clampCols(Int(frame.columns)) }
            if frame.rows > 0 { rows = QDSK.clampRows(Int(frame.rows)) }

        case .close:
            isRunning = false
            startTimeoutTask?.cancel()
            startTimeoutTask = nil
            statusText = "被控端关闭了终端。"
            statusIsError = false

        case .input:
            // Client-to-host only; a host never sends it. Ignored rather than
            // treated as an error, so an echo from a future host is harmless.
            break
        }
    }

    // MARK: Flush

    /// Coalesces output bursts into a single published update.
    ///
    /// A `git log` or a `make` emits dozens of FT_TERM frames back to back;
    /// publishing per frame would re-layout the text view dozens of times in a
    /// row and jank the whole sheet. One run-loop hop per burst is invisible to
    /// the user and an order of magnitude cheaper.
    private func scheduleFlush() {
        guard !flushScheduled else { return }
        flushScheduled = true
        Task { @MainActor [weak self] in
            // One turn of the main queue, no fixed sleep: this yields to
            // whatever else is already queued and then renders.
            await Task.yield()
            guard let self = self else { return }
            self.flushScheduled = false
            self.renderedText = self.buffer.text
            self.didTrim = self.buffer.didTrim
        }
    }

    private func startStartTimeout() {
        startTimeoutTask?.cancel()
        startTimeoutTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: 6 * 1_000_000_000)
            } catch {
                return
            }
            guard let self = self, !self.isRunning || self.buffer.isEmpty else { return }
            self.startTimeoutTask = nil
            // The likeliest cause is a host that has the capability bit off and
            // therefore dropped `kTermStart` without a word.
            self.statusText = "被控端 6 秒没有回应，可能没有开启终端权限。"
            self.statusIsError = true
        }
    }
}

// MARK: - Panel view

struct TerminalPanel: View {

    let channel: QDSKChannel

    @StateObject private var session: QDSKTerminalSession
    @State private var input: String = ""
    @FocusState private var inputFocused: Bool

    init(channel: QDSKChannel) {
        self.channel = channel
        _session = StateObject(wrappedValue: QDSKTerminalSession(channel: channel))
    }

    var body: some View {
        PanelScaffold(title: "终端", systemImage: "terminal") {
            Group {
                if session.isAvailable {
                    terminal
                } else {
                    UnavailablePlaceholder(
                        feature: .terminal,
                        availability: session.availability,
                        capabilities: [
                            "执行：在被控端开一个 shell，输出实时滚上来。",
                            "键位：Esc、Tab、Ctrl+C／D／Z、方向键、回车。",
                            "尺寸：窗口变化时通知被控端调整 pty。"
                        ],
                        actionTitle: nil,
                        action: nil)
                }
            }
        }
    }

    // MARK: Terminal

    private var terminal: some View {
        VStack(spacing: 0) {
            header
            output
            Divider()
            keyBar
            inputBar
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .task {
            if !session.isRunning && session.buffer.isEmpty {
                session.start()
            }
        }
    }

    private var header: some View {
        VStack(spacing: 6) {
            PanelModeBanner(mode: channel.mode)

            HStack(spacing: 8) {
                Text("\(session.columns)×\(session.rows)")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                if session.isRunning {
                    Button {
                        session.close()
                    } label: {
                        Text("关闭终端")
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                } else {
                    Button {
                        session.start()
                    } label: {
                        Text("连接终端")
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                }
                Button {
                    session.clear()
                } label: {
                    Text("清屏")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .disabled(session.buffer.isEmpty)
            }

            if !session.statusText.isEmpty {
                PanelStatusLine(text: session.statusText,
                                kind: session.statusIsError ? .failure : .idle,
                                busy: !session.isRunning)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color(uiColor: .systemBackground))
    }

    private var output: some View {
        GeometryReader { geometry in
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        if let notice = session.trimNotice {
                            Text(notice)
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(.tertiary)
                                .padding(.bottom, 4)
                        }

                        // Above the text rather than in the status line: the
                        // status line answers "what is happening now" and is
                        // rewritten by every send/receive, while this claim is
                        // about output already on screen and must survive that.
                        if let notice = session.gapNotice {
                            Text(notice)
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(.orange)
                                .padding(.bottom, 4)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        Text(session.renderedText.isEmpty
                             ? "（还没有输出）"
                             : session.renderedText)
                            .font(.system(.body, design: .monospaced))
                            .foregroundStyle(session.renderedText.isEmpty
                                             ? Color.secondary
                                             : Color.primary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .id("terminal-bottom")
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                }
                .onChange(of: session.renderedText) { _, _ in
                    // Follow the tail. `withAnimation` is deliberately avoided:
                    // on a fast stream it queues animations faster than it runs
                    // them and the view lags behind the data.
                    proxy.scrollTo("terminal-bottom", anchor: .bottom)
                }
            }
            .background(Color(uiColor: .systemBackground))
            .onAppear {
                updateSize(from: geometry.size)
            }
            .onChange(of: geometry.size) { _, newSize in
                updateSize(from: newSize)
            }
        }
    }

    private var keyBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                KeyCap(label: "Esc") { session.send(QDSKTerminalKeys.escape) }
                KeyCap(label: "Tab") { session.send(QDSKTerminalKeys.tab) }
                KeyCap(label: "Ctrl+C") { session.send(QDSKTerminalKeys.controlC) }
                KeyCap(label: "Ctrl+D") { session.send(QDSKTerminalKeys.controlD) }
                KeyCap(label: "Ctrl+Z") { session.send(QDSKTerminalKeys.controlZ) }

                Divider().frame(height: 20)

                KeyCap(label: "←") { session.send(QDSKTerminalKeys.arrowLeft) }
                KeyCap(label: "↑") { session.send(QDSKTerminalKeys.arrowUp) }
                KeyCap(label: "↓") { session.send(QDSKTerminalKeys.arrowDown) }
                KeyCap(label: "→") { session.send(QDSKTerminalKeys.arrowRight) }

                Divider().frame(height: 20)

                // CR — see QDSKTerminalKeys.enter. Never "\n".
                KeyCap(label: "Enter") { session.send(QDSKTerminalKeys.enter) }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .background(Color(uiColor: .secondarySystemGroupedBackground))
    }

    private var inputBar: some View {
        HStack(spacing: 8) {
            // A real text field, not a fake one: the IME stays available, so
            // Chinese input into a remote `cat` works the way it does locally.
            TextField("输入命令…", text: $input)
                .textFieldStyle(.roundedBorder)
                .font(.system(.body, design: .monospaced))
                .autocorrectionDisabled(true)
                .textInputAutocapitalization(.never)
                .submitLabel(.send)
                .focused($inputFocused)
                .onSubmit(sendInput)

            Button(action: sendInput) {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 26))
            }
            .buttonStyle(.borderless)
            .disabled(!session.isRunning || input.isEmpty)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Color(uiColor: .systemBackground))
    }

    // MARK: Actions

    /// Sends the field's contents plus a CR.
    ///
    /// The CR is appended here rather than relying on the keyboard's Return: the
    /// field is a one-line editor whose submit does not emit anything into the
    /// remote pty, and `submitLabel` only changes the key's glyph.
    private func sendInput() {
        guard !input.isEmpty else { return }
        session.send(input + QDSKTerminalKeys.enter)
        input = ""
    }

    /// Derives the pty geometry from the available pixels and the monospaced
    /// font's metrics.
    ///
    /// Approximation on purpose: a real terminal measures the cell with
    /// CoreText. `body` monospaced on iOS is 17 pt, and its advance is close
    /// enough to 0.6 em that the host's pty reflows sanely; being off by a
    /// column matters far less than resizing on every frame.
    private func updateSize(from size: CGSize) {
        let fontSize: CGFloat = 17
        let lineHeight = UIFont.monospacedSystemFont(ofSize: fontSize,
                                                     weight: .regular).lineHeight
        let advance = fontSize * 0.6

        guard size.width > 0, size.height > 0 else { return }
        let usableWidth = max(0, size.width - 28)   // minus the horizontal padding
        let usableHeight = max(0, size.height - 20) // minus the vertical padding

        let cols = Int(usableWidth / max(advance, 1))
        let rowCount = Int(usableHeight / max(lineHeight, 1))
        session.updateSize(columns: cols, rows: rowCount)
    }
}

// MARK: - Previews

#if DEBUG
struct TerminalPanel_Previews: PreviewProvider {

    static var previews: some View {
        Group {
            TerminalPanel(channel: UnavailableChannel())
                .previewDisplayName("VNC 兼容模式")

            TerminalPanel(channel: UnavailableChannel(
                reason: .capabilityNotGranted(.terminal),
                mode: .native))
                .previewDisplayName("未开启终端权限")
        }
    }
}
#endif
