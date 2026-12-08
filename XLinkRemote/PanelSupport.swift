//
//  PanelSupport.swift
//  XLinkRemote
//
//  Small shared views for the three QDSK panels.
//
//  ============================ WHY A SHARED FILE ===========================
//  The three panels look the same on purpose: same sheet chrome, same
//  "unavailable" placeholder, same status line. Three near-identical copies of
//  that placeholder is how the copy drifts apart and one panel ends up telling
//  the user something slightly different about the same situation.
//
//  Everything here is deliberately built from stock SwiftUI (`List`, `Form`,
//  `Label`, `.ultraThinMaterial`, semantic colours) so dark mode, Dynamic Type
//  and the iPad split-view widths all work without a single hard-coded colour.
//

import SwiftUI

// MARK: - Sheet scaffold

/// The chrome every panel shares: a `NavigationStack`, an inline title, a
/// 完成 button, and an optional trailing accessory.
///
/// Written as a wrapper rather than a `ViewModifier` because the close button
/// needs `dismiss`, and a modifier would have to re-declare the environment
/// value in its own scope — which works, but reads as if the parent could pass
/// it in.
struct PanelScaffold<Content: View>: View {

    let title: String
    let systemImage: String
    @ViewBuilder let content: () -> Content

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            content()
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .principal) {
                        Label(title, systemImage: systemImage)
                            .font(.headline)
                            .labelStyle(.titleAndIcon)
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") { dismiss() }
                    }
                }
        }
    }
}

// MARK: - Unavailable placeholder

/// What a panel shows when the feature cannot be used.
///
/// ============================ WHY THIS IS NOT A DISABLED LIST =============
/// The obvious implementation of "the feature is unavailable" is the real UI
/// with every control greyed out. It is the wrong one here: a screen full of
/// dead buttons says "something is broken", while this screen says "here is
/// what this does, here is why it is not available right now, and here is what
/// to do about it". Same information, opposite feeling.
///
/// So the placeholder keeps the *shape* of the real panel — the feature's
/// icon, its name, the list of what it would do — and replaces the controls
/// with one explanation plus one action.
struct UnavailablePlaceholder: View {

    let feature: QDSKFeature
    let availability: QDSKFeatureAvailability
    /// Short bullet list of what the feature does, shown greyed as a preview of
    /// the real panel. Keeps the sheet from being a single lonely paragraph.
    let capabilities: [String]
    /// Optional action button.
    var actionTitle: String?
    var action: (() -> Void)?

    /// The single next step, derived from *why* the feature is unavailable.
    ///
    /// This used to be a caller-supplied string, and all three panels passed
    /// the same VNC sentence unconditionally. A host that supports `kCapCtrl`
    /// but has `remote_allow_power` off therefore showed the correct reason in
    /// `explanation` ("被控端没有开启「电源操作」…") directly above a wrong next
    /// step ("现在连的是 VNC 兼容通道"), and the user was sent to fix the
    /// connection mode instead of the permission. Deriving it here makes the two
    /// halves impossible to contradict, and new reasons get a hint for free.
    var actionHint: String? {
        // Unwrapped first rather than switching over the optional: matching
        // enum cases directly against an `Optional` relies on implicit promotion
        // and reads worse than just asking for the reason.
        guard let reason = availability.reason else { return nil }
        switch reason {
        case .vncCompatibilityMode:
            return "断开当前连接，改用直连（QDSK）模式重新连接，"
                + "这一页就会变成可操作的状态。"
        case .notConnected:
            return "先连上被控端，再回到这一页。"
        case .capabilityNotGranted:
            return "在被控端那台电脑的设置里打开该权限，然后重新连接。"
        case .busy:
            // `busy` already carries a full explanation from whoever set it,
            // so a second sentence would only repeat it.
            return nil
        case .other:
            // Nothing more specific can be said than what the channel passed
            // through as `explanation`; inventing a next step would be a guess.
            return nil
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header
                explanation
                preview
                if let hint = actionHint {
                    nextStep(hint)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 24)
            .padding(.bottom, 32)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: Pieces

    private var header: some View {
        HStack(alignment: .center, spacing: 14) {
            Image(systemName: feature.symbolName)
                .font(.system(size: 26, weight: .regular))
                .foregroundStyle(.secondary)
                .frame(width: 44, height: 44)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.secondary.opacity(0.12))
                )
            VStack(alignment: .leading, spacing: 2) {
                Text(feature.title)
                    .font(.title3.weight(.semibold))
                Text(availability.shortLabel)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
    }

    private var explanation: some View {
        Text(availability.message)
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var preview: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("这一页能做什么")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
            ForEach(capabilities, id: \.self) { line in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "circle.dashed")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                    Text(line)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.secondary.opacity(0.08))
        )
    }

    private func nextStep(_ hint: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(hint)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let actionTitle = actionTitle, let action = action {
                Button(action: action) {
                    Text(actionTitle)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Status line

/// The single line at the top of a working panel: what just happened, or what
/// is happening now. Colour carries the severity so the text does not have to
/// start with "错误：".
struct PanelStatusLine: View {

    enum Kind {
        case idle
        case working
        case success
        case failure

        var tint: Color {
            switch self {
            case .idle: return .secondary
            case .working: return .secondary
            case .success: return .green
            case .failure: return .red
            }
        }
    }

    let text: String
    let kind: Kind
    /// Shows a spinner before the text. Used for "waiting for the host's reply",
    /// never for a local operation — a spinner that resolves in the same
    /// runloop turn reads as a flicker.
    var busy: Bool = false

    var body: some View {
        HStack(spacing: 8) {
            if busy {
                ProgressView()
                    .controlSize(.small)
            }
            Text(text)
                .font(.footnote)
                .foregroundStyle(kind.tint)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Mode banner

/// A one-line notice that the session is RFB, not QDSK.
///
/// Sits at the top of every panel rather than only in the placeholder, because
/// the placeholder can be dismissed by the user's imagination ("maybe it works
/// on a different host") while the banner states the fact every time the sheet
/// opens.
struct PanelModeBanner: View {

    let mode: QDSKChannelMode

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: mode == .native
                  ? "bolt.horizontal.circle"
                  : "exclamationmark.triangle")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(mode == .native ? Color.accentColor : Color.orange)
            Text(mode == .native
                 ? "已直连被控端，以下功能按被控端开启的项目生效。"
                 : "当前是 VNC 兼容模式：画面可用，这一页的操作用不上。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(mode == .native
                      ? Color.accentColor.opacity(0.10)
                      : Color.orange.opacity(0.12))
        )
    }
}

// MARK: - Key cap

/// One key on the terminal bar.
///
/// A plain `Button` with a rounded secondary background instead of
/// `.buttonStyle(.bordered)`: the bordered style adds its own horizontal
/// padding, and nine of those in an `HStack` overflow the width on a 6.1" phone
/// in landscape. This keeps each cap at a predictable minimum size and lets the
/// enclosing `ScrollView` handle the rest.
struct KeyCap: View {

    let label: String
    var monospaced: Bool = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(label)
                .font(monospaced
                      ? .system(.footnote, design: .monospaced)
                      : .footnote)
                .fontWeight(.medium)
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .frame(minWidth: 44)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color.secondary.opacity(0.16))
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
    }
}

// MARK: - Byte formatting

/// Human-readable sizes, hand-rolled for the same reason `SettingsPanel` rolls
/// its own: `ByteCountFormatter` localises "KB" differently across regions and
/// the panels sit next to hand-written Chinese text.
enum QDSKFormat {

    static func bytes(_ value: UInt64) -> String {
        if value == 0 { return "0 B" }
        let number = Double(value)
        if number < 1024 { return "\(value) B" }
        let kilobytes = number / 1024
        if kilobytes < 1024 { return String(format: "%.1f KB", kilobytes) }
        let megabytes = kilobytes / 1024
        if megabytes < 1024 { return String(format: "%.2f MB", megabytes) }
        return String(format: "%.2f GB", megabytes / 1024)
    }

    static func percent(done: UInt64, total: UInt64) -> Double {
        guard total > 0 else { return 0 }
        let ratio = Double(done) / Double(total)
        return min(max(ratio, 0), 1)
    }

    static func date(_ date: Date?) -> String {
        guard let date = date else { return "—" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "MM-dd HH:mm"
        return formatter.string(from: date)
    }
}
