//
//  RemoteMenu.swift
//  XLinkRemote
//
//  The remote screen's only chrome: one floating button that expands into a
//  vertical stack of entries.
//
//  ============================ WHY ONE BUTTON ==============================
//  The product brief is blunt about this: high screen-to-body ratio, every
//  control folded into a floating button, and "do not look like UU". A
//  permanent sidebar or a toolbar strip would eat the remote picture and, on a
//  phone in landscape, eat the far side's taskbar too. So the resting state is
//  a single 44 pt circle in the bottom-right corner -- the largest thing that
//  is still unambiguously a tap target and small enough to sit over any window
//  without hiding content the user needs to click.
//
//  The expanded stack is vertical and right-aligned. A radial fan looks nicer in
//  a mockup and is unusable one-handed: the items land at unpredictable angles
//  and half of them end up under the thumb. A column keeps every row the same
//  distance from the anchor and in the same direction the thumb already travels.
//
//  ============================ DISMISSAL ==================================
//  Tapping the dimmed backdrop closes the menu, and so does choosing an entry.
//  There is no auto-collapse timer: a menu that closes while the user is
//  reading it is a menu that has to be re-opened. The backdrop is a real view
//  with `contentShape` rather than a `.onTapGesture` on the ZStack, because a
//  gesture on the container would also swallow taps meant for the framebuffer
//  underneath once the menu is closed.
//

import SwiftUI

// MARK: - Which panel is up

/// One case per destination. `Identifiable` so `.sheet(item:)` can drive the
/// presentation: with a single `Bool` per panel, two of them can try to present
/// on the same run loop turn and SwiftUI silently drops the second.
enum RemoteDestination: String, Identifiable, CaseIterable {

    case settings
    case power
    case files
    case terminal

    var id: String { return rawValue }

    var title: String {
        switch self {
        case .settings: return "设置"
        case .power: return "电源"
        case .files: return "文件"
        case .terminal: return "终端"
        }
    }

    /// Chinese caption under the title in the expanded stack.
    var subtitle: String {
        switch self {
        case .settings: return "连接、画质、剪贴板"
        case .power: return "关机、重启、唤醒"
        case .files: return "浏览、下载、上传"
        case .terminal: return "在被控端执行命令"
        }
    }

    var symbolName: String {
        switch self {
        case .settings: return "slider.horizontal.3"
        case .power: return "power"
        case .files: return "folder"
        case .terminal: return "terminal"
        }
    }

    /// Power is the only destructive-looking entry, so it gets the warning tint
    /// even while collapsed.
    var isDestructive: Bool {
        return self == .power
    }
}

// MARK: - Menu

struct RemoteMenu: View {

    /// Bound so the sheet can be dismissed by clearing it, and so the menu
    /// collapses when a panel opens.
    @Binding var destination: RemoteDestination?

    /// Whether the software keyboard is up. The keyboard row reads this to show
    /// its own state, and taps flip it.
    @Binding var isKeyboardVisible: Bool

    /// Whether the stack is showing.
    @State private var isExpanded = false

    var body: some View {
        ZStack(alignment: .bottomTrailing) {

            if isExpanded {
                // A backdrop that only exists while expanded. Clear fill, but it
                // still has to be hit-testable, so `Color.clear` is wrapped in a
                // shape with a real `contentShape`.
                Color.black.opacity(0.001)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture {
                        collapse()
                    }
                    .transition(.opacity)
            }

            VStack(alignment: .trailing, spacing: 12) {

                if isExpanded {
                    // First in the stack, so it sits closest to the anchor: the
                    // keyboard is the entry used most often and the thumb
                    // reaches the top row most comfortably.
                    keyboardRow
                        .transition(.asymmetric(
                            insertion: .move(edge: .bottom).combined(with: .opacity),
                            removal: .opacity))

                    ForEach(RemoteDestination.allCases) { item in
                        menuRow(item)
                            // The transition belongs on the ROW, not on the
                            // `ForEach`: SwiftUI applies a transition on a
                            // ForEach to the container, where it is silently
                            // dropped, so the rows would pop in with no
                            // animation at all.
                            .transition(.asymmetric(
                                insertion: .move(edge: .bottom).combined(with: .opacity),
                                removal: .opacity))
                    }
                }

                anchorButton
            }
            .padding(.trailing, 20)
            .padding(.bottom, 20)
        }
        .animation(.spring(response: 0.32, dampingFraction: 0.82), value: isExpanded)
        // No `allowsHitTesting` fiddling: the ZStack sizes itself to its
        // children, so collapsed it is exactly the 44 pt button and the touches
        // around it reach the framebuffer. The full-screen backdrop only exists
        // while expanded.
    }

    // MARK: Anchor

    private var anchorButton: some View {
        Button {
            isExpanded.toggle()
        } label: {
            Image(systemName: isExpanded ? "xmark" : "slider.horizontal.3")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .background(
                    Circle()
                        .fill(Color.black.opacity(0.45))
                        .overlay(
                            Circle().stroke(Color.white.opacity(0.12), lineWidth: 0.5)
                        )
                )
                // Rotation is cosmetic but it is the only cue that the same
                // button now means "close"; the glyph swap alone is too subtle
                // under a finger.
                .rotationEffect(.degrees(isExpanded ? 90 : 0))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isExpanded ? "收起菜单" : "打开菜单")
        .accessibilityAddTraits(.isButton)
    }

    // MARK: Rows

    private func menuRow(_ item: RemoteDestination) -> some View {
        Button {
            // Collapse first so the stack is gone before the sheet starts its
            // presentation slide; doing it after leaves the rows floating over
            // the sheet's dimming layer for a frame.
            collapse()
            destination = item
        } label: {
            HStack(spacing: 10) {
                VStack(alignment: .trailing, spacing: 1) {
                    Text(item.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                    Text(item.subtitle)
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.65))
                }

                Image(systemName: item.symbolName)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(item.isDestructive ? Color.orange : .white)
                    .frame(width: 34, height: 34)
                    .background(
                        Circle().fill(Color.white.opacity(0.14))
                    )
            }
            .padding(.leading, 12)
            .padding(.trailing, 5)
            .padding(.vertical, 5)
            .modifier(MenuRowCapsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(item.title)，\(item.subtitle)")
    }

    /// The software-keyboard entry. Deliberately not a `RemoteDestination`:
    /// nothing presents here. It toggles the system keyboard over the picture,
    /// so it belongs to the picture and not to the sheet machinery.
    private var keyboardRow: some View {
        Button {
            collapse()
            isKeyboardVisible.toggle()
        } label: {
            HStack(spacing: 10) {
                VStack(alignment: .trailing, spacing: 1) {
                    Text(isKeyboardVisible ? "收起键盘" : "键盘")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                    Text("本机打字，按键逐个发给远端")
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.65))
                }

                Image(systemName: isKeyboardVisible ? "keyboard.chevron.compact.down" : "keyboard")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 34)
                    .background(
                        Circle().fill(Color.white.opacity(0.14))
                    )
            }
            .modifier(MenuRowCapsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isKeyboardVisible ? "收起键盘" : "键盘")
        .accessibilityAddTraits(.isButton)
    }

    /// The capsule every row in the stack sits in.
    private struct MenuRowCapsule: ViewModifier {
        func body(content: Content) -> some View {
            content
                .padding(.leading, 12)
                .padding(.trailing, 5)
                .padding(.vertical, 5)
                .background(
                    Capsule().fill(Color.black.opacity(0.55))
                )
                .overlay(
                    Capsule().stroke(Color.white.opacity(0.10), lineWidth: 0.5)
                )
                .contentShape(Capsule())
        }
    }

    // MARK: Helpers

    private func collapse() {
        isExpanded = false
    }
}

// MARK: - Panel host

/// Presents the right panel for a destination.
///
/// Kept apart from `RemoteMenu` so the menu has no opinion about what a panel
/// needs. Everything takes the same `QDSKChannel`, which is `UnavailableChannel`
/// until the native QDSK transport is wired in — every panel already renders an
/// honest "this needs a direct connection" state for that case rather than
/// pretending to work.
struct RemotePanelHost: View {

    let destination: RemoteDestination
    let channel: QDSKChannel

    let stats: RFBStats
    @Binding var settings: AppSettings
    let host: String
    let connectedAt: Date?
    let onSendClipboard: () -> Void
    /// Close this sheet and put the software keyboard up, so 按键 can hand the
    /// user somewhere to type instead of only describing the keyboard.
    let onShowKeyboard: () -> Void
    let onDisconnect: () -> Void
    /// 收起 sheet。会话内的设置现在也是 `PreferencePanel`，它自己不做 dismiss，
    /// 所以「断开 / 返回」都得由这里把 `destination` 清掉。
    let onClose: () -> Void

    var body: some View {
        switch destination {
        case .settings:
            // 与「我的」→「偏好设置」是同一个面板：同一套页、同一份存储。
            // 差别只在 `session`（会话内才有的读数与动作）和 `style`（挂在 sheet 里）。
            PreferencePanel(settings: $settings,
                            onClose: onClose,
                            session: PreferenceSession(stats: stats,
                                                       host: host,
                                                       connectedAt: connectedAt,
                                                       onSendClipboard: onSendClipboard,
                                                       onShowKeyboard: onShowKeyboard,
                                                       onDisconnect: onDisconnect),
                            style: .sheet)

        case .power:
            PowerPanel(channel: channel)

        case .files:
            FileTransferPanel(channel: channel)

        case .terminal:
            TerminalPanel(channel: channel)
        }
    }
}
