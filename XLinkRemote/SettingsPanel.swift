//
//  SettingsPanel.swift
//  XLinkRemote
//
//  The sheet that holds everything that used to live in the remote screen's
//  top strip.
//
//  ============================ WHY A SHEET =================================
//  The remote screen has exactly one job: show the other machine's pixels. The
//  old always-visible status strip (dot + state label + resolution + close) took
//  a permanent slice of that area for values nobody reads while they are working
//  -- they look at them when something feels slow, which is a deliberate act.
//
//  So the strip became a small floating button plus this sheet, laid out like
//  every other remote-desktop client's "network status" page: a label column on
//  the left, a value column on the right, monospaced digits so numbers do not
//  jitter sideways as they change.
//
//  ============================ WHY NO TIMER ================================
//  The values arrive through `RFBConnection.onStats`, which pushes a fresh
//  snapshot roughly once a second. This view does not sample anything, does not
//  own a timer, and does not poll: it renders whatever snapshot the last
//  callback handed over. When the sheet is closed nothing here runs at all.
//
//  That also means the sheet is a snapshot viewer, not a live meter -- between
//  two callbacks the numbers simply hold their value, which is exactly what a
//  once-per-second display is supposed to look like.
//

import SwiftUI
import Foundation

// MARK: - SettingsPanel

/// Remote-session settings and network telemetry, shown as a sheet.
///
/// Everything it displays is passed in: the view owns no connection, no timer
/// and no statistics of its own. That keeps it trivially previewable and stops
/// it from racing the connection's `stateQueue`.
struct SettingsPanel: View {

    /// Latest telemetry snapshot. Updated by the parent as `onStats` fires.
    let stats: RFBStats

    /// Bound straight through to `ContentView`'s `@State settings`, so a toggle
    /// here persists through the same `.onChange(of:)` path as every other
    /// preference. `RFBConnection` is not involved: clipboard behaviour and the
    /// two-finger gesture are read by the view layer at the moment of use.
    @Binding var settings: AppSettings

    /// The address that was actually dialled, not the editable text field.
    let host: String

    /// When this session reached `.connected`; nil when unknown.
    let connectedAt: Date?

    /// Push the local pasteboard to the host.
    let onSendClipboard: () -> Void

    /// Tear the session down. The parent also closes this sheet.
    let onDisconnect: () -> Void

    @Environment(\.dismiss) private var dismiss

    /// Disconnecting is the one irreversible thing on this screen, so it goes
    /// through a confirmation instead of firing on a mis-tap.
    @State private var showDisconnectConfirm = false

    /// Written out by hand rather than relying on the memberwise initializer.
    ///
    /// Swift downgrades the synthesised memberwise initializer to `private` when
    /// any stored property is `private`, and `showDisconnectConfirm` above is.
    /// `ContentView` lives in another file, so the implicit initializer would not
    /// be visible there. `SelfTestSheet` has a hand-written init for the same
    /// reason. Properties with default values (`showDisconnectConfirm`) do not
    /// need to be assigned here.
    init(stats: RFBStats,
         settings: Binding<AppSettings>,
         host: String,
         connectedAt: Date?,
         onSendClipboard: @escaping () -> Void,
         onDisconnect: @escaping () -> Void) {
        self.stats = stats
        self._settings = settings
        self.host = host
        self.connectedAt = connectedAt
        self.onSendClipboard = onSendClipboard
        self.onDisconnect = onDisconnect
    }

    var body: some View {
        NavigationStack {
            List {
                networkSection
                displaySection
                pointerSection
                actionSection
            }
            .listStyle(.insetGrouped)
            .navigationTitle("远程设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        dismiss()
                    }
                }
            }
            .confirmationDialog("断开远程桌面？",
                                isPresented: $showDisconnectConfirm,
                                titleVisibility: .visible) {
                Button("断开", role: .destructive) {
                    onDisconnect()
                }
                Button("继续连接", role: .cancel) {}
            }
        }
    }

    // MARK: - Section 1: network status

    private var networkSection: some View {
        Section {
            StatRow(label: "服务器", value: host.isEmpty ? "—" : host)
            StatRow(label: "已连接", value: uptimeText)

            // The two headline numbers, first: these are the reason the sheet is
            // opened at all.
            StatRow(label: "网络延迟", value: latencyText)
            StatRow(label: "帧率", value: fpsText)
            StatRow(label: "带宽占用", value: bandwidthText)

            // Details, below the headlines.
            StatRow(label: "单帧解码耗时", value: frameLatencyText)
            StatRow(label: "编码方式", value: stats.encodingLabel)
            StatRow(label: "已收帧数", value: "\(stats.framesReceived) 帧")
            StatRow(label: "收到流量", value: byteString(stats.bytesReceived))
            StatRow(label: "桌面分辨率", value: resolutionText)
        } header: {
            Text("网络状态")
        } footer: {
            Text("延迟是一次「请求画面 → 收到画面」的往返，"
                 + "不含远端服务器自己的绘制时间。数值每秒刷新一次。")
        }
    }

    // MARK: - Section 2: picture fitting

    private var displaySection: some View {
        Section {
            Picker("画面", selection: $settings.displayScaling) {
                ForEach(DisplayScaling.allCases) { scaling in
                    Text(scaling.title).tag(scaling)
                }
            }
            .pickerStyle(.segmented)
        } header: {
            Text("画面")
        } footer: {
            Text("两种方式都不改变画面比例。「适应」把整块桌面放进屏幕，"
                 + "上下或左右留黑边；「填充」铺满屏幕，桌面边缘会被裁掉一圈。"
                 + "切换即时生效，不重连、不重开编码器。")
        }
    }

    // MARK: - Section 2b: pointer mode

    private var pointerSection: some View {
        Section {
            Toggle("触控板模式", isOn: $settings.touchpadMode)
        } header: {
            Text("指针")
        } footer: {
            Text("关闭时手指点哪儿就在哪儿单击，拖动即按住拖动。"
                 + "打开后手指滑动只移动画面上的光标，轻点才单击；"
                 + "双指轻点 = 右键，三指轻点 = 中键，双指滑动 = 滚轮，"
                 + "长按后拖动 = 按住左键拖动。切换即时生效，不需要重连。")
        }
    }

    // MARK: - Section 3: actions

    private var actionSection: some View {
        Section {
            Toggle("双指轻点 = 右键", isOn: $settings.twoFingerTapIsRightClick)

            Toggle("把远端剪贴板同步到本机", isOn: $settings.syncClipboardFromHost)

            Button {
                onSendClipboard()
            } label: {
                Label("发送本机剪贴板到远端", systemImage: "doc.on.clipboard")
            }

            Button(role: .destructive) {
                showDisconnectConfirm = true
            } label: {
                Label("断开连接", systemImage: "rectangle.badge.xmark")
            }
        } header: {
            Text("操作")
        } footer: {
            Text("关闭同步后，远端复制的文字仍会记在连接日志里，"
                 + "但不再覆盖本机剪贴板。")
        }
    }

    // MARK: - Formatted values

    /// Round-trip time in milliseconds. A zero means no request has completed
    /// yet (typically the first second after connecting), which is different
    /// from "zero milliseconds" and should not be shown as a number.
    private var latencyText: String {
        guard stats.latencyMs > 0 else { return "—" }
        return String(format: "%.1f ms", stats.latencyMs)
    }

    /// Time from "frame complete" to "decoded and ready", in milliseconds. This
    /// is the local half of the latency number above and is the one that moves
    /// when the decoder, not the network, is the problem.
    private var frameLatencyText: String {
        guard stats.frameLatencyMs > 0 else { return "—" }
        return String(format: "%.1f ms", stats.frameLatencyMs)
    }

    private var fpsText: String {
        guard stats.framesPerSecond > 0 else { return "—" }
        return String(format: "%.1f fps", stats.framesPerSecond)
    }

    /// Switch units at 1000 kbps so a busy session reads "2.40 Mbps" instead of
    /// "2400 kbps"; both are the same measurement, the first is easier to judge.
    private var bandwidthText: String {
        guard stats.kilobitsPerSecond > 0 else { return "—" }
        if stats.kilobitsPerSecond < 1000.0 {
            return String(format: "%.0f kbps", stats.kilobitsPerSecond)
        }
        return String(format: "%.2f Mbps", stats.kilobitsPerSecond / 1000.0)
    }

    private var resolutionText: String {
        guard stats.framebufferWidth > 0, stats.framebufferHeight > 0 else { return "—" }
        return "\(stats.framebufferWidth) × \(stats.framebufferHeight)"
    }

    /// Session age, rendered once when the body is evaluated. No timer: the
    /// sheet is transient and a stale-by-a-few-seconds "已连接 5 分钟" is not
    /// worth a ticking clock. It re-renders on every stats callback anyway.
    private var uptimeText: String {
        guard let start = connectedAt else { return "—" }
        let seconds = Int(max(0, Date().timeIntervalSince(start)))
        if seconds < 60 { return "\(seconds) 秒" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes) 分 \(seconds % 60) 秒" }
        let hours = minutes / 60
        return "\(hours) 小时 \(minutes % 60) 分"
    }

    /// Hand-rolled instead of `ByteCountFormatter`: no locale surprises, and the
    /// three-way branch is obvious at a glance.
    private func byteString(_ bytes: Int) -> String {
        guard bytes > 0 else { return "—" }
        if bytes < 1024 {
            return "\(bytes) B"
        }
        let kilobytes = Double(bytes) / 1024.0
        if kilobytes < 1024.0 {
            return String(format: "%.1f KB", kilobytes)
        }
        let megabytes = kilobytes / 1024.0
        if megabytes < 1024.0 {
            return String(format: "%.2f MB", megabytes)
        }
        return String(format: "%.2f GB", megabytes / 1024.0)
    }
}

// MARK: - StatRow

/// One label/value row of the network page.
///
/// Kept as its own view rather than a `LabeledContent` because the layout needs
/// to be pinned: label on the left, value flush right in monospaced digits. With
/// proportional digits a value like "12.4 ms" visibly slides left and right as
/// it changes, which makes a status page look unstable.
private struct StatRow: View {

    let label: String
    let value: String

    var body: some View {
        HStack(spacing: 12) {
            Text(label)
                .foregroundStyle(.primary)
            Spacer(minLength: 12)
            Text(value)
                .font(.body)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
        }
    }
}

// MARK: - Previews

#if DEBUG
struct SettingsPanel_Previews: PreviewProvider {
    static var previews: some View {
        SettingsPanel(
            stats: RFBStats(),
            settings: .constant(AppSettings.makeDefault()),
            host: "192.168.1.20",
            connectedAt: Date(),
            onSendClipboard: {},
            onDisconnect: {})
    }
}
#endif
