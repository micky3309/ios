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

    /// 虚拟按键方案的读写入口：菜单里的「虚拟按键」行直接切换激活方案。
    @Binding var settings: AppSettings

    /// Whether the stack is showing.
    @State private var isExpanded = false
    /// 展开后是否显示方案列表。
    @State private var showProfiles = false
    /// 菜单锚点相对默认位置（右 20 / 下 20）的偏移，可拖动并记住。
    @State private var anchorOffset: CGSize = .zero
    @State private var dragStartOffset: CGSize?
    @State private var dragMoved = false
    @State private var hasLoadedAnchorOffset = false

    var body: some View {
        GeometryReader { geometry in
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

                        profileSwitcher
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
                // 拖动后的偏移：锚点离开默认右下角，展开的菜单行跟着走。
                .offset(x: anchorOffset.width, y: anchorOffset.height)
            }
            .frame(width: geometry.size.width, height: geometry.size.height,
                   alignment: .bottomTrailing)
            .onAppear { loadAnchorOffsetIfNeeded() }
            .animation(.spring(response: 0.32, dampingFraction: 0.82), value: isExpanded)
            .onChange(of: isExpanded) { _, expanded in
                if !expanded { showProfiles = false }
            }
        }
        // No `allowsHitTesting` fiddling: the ZStack sizes itself to its
        // children, so collapsed it is exactly the 44 pt button and the touches
        // around it reach the framebuffer. The full-screen backdrop only exists
        // while expanded.
    }

    // MARK: Anchor

    private var anchorButton: some View {
        // 轻点 = 展开/收起；按住拖动 = 移动菜单锚点（位置记在 UserDefaults）。
        // 用单个 DragGesture 同时承载两者：位移超过阈值就进入拖动，松手时若没拖过
        // 阈值则当作轻点切换，避免 Button 与拖动手势打架。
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
            .contentShape(Circle())
            .gesture(anchorGesture)
        .accessibilityLabel(isExpanded ? "收起菜单" : "打开菜单")
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("轻点打开或收起菜单，按住拖动可移动位置")
        .accessibilityAction {
            isExpanded.toggle()
        }
    }

    private var anchorGesture: some Gesture {
        // 必须用 `.global`：`.offset` 平移的是视图本身，`.local` 坐标系会跟着视图
        // 一起移动，导致位移只生效一半（手指与按钮越拖越脱节）并来回闪动。
        DragGesture(minimumDistance: 0, coordinateSpace: .global)
            .onChanged { value in
                if dragStartOffset == nil {
                    dragStartOffset = anchorOffset
                    dragMoved = false
                }
                let translation = value.translation
                if !dragMoved {
                    guard (translation.width * translation.width
                           + translation.height * translation.height).squareRoot() >= 6 else { return }
                    dragMoved = true
                }
                let start = dragStartOffset ?? anchorOffset
                anchorOffset = clampAnchor(CGSize(width: start.width + translation.width,
                                                  height: start.height + translation.height))
            }
            .onEnded { _ in
                let wasDrag = dragMoved
                dragStartOffset = nil
                dragMoved = false
                if wasDrag {
                    saveAnchorOffset()
                } else {
                    isExpanded.toggle()
                }
            }
    }

    // MARK: Anchor position

    private static let anchorOffsetKey = "xlink.remoteMenuOffset"

    private func loadAnchorOffsetIfNeeded() {
        guard !hasLoadedAnchorOffset else { return }
        hasLoadedAnchorOffset = true
        if let raw = UserDefaults.standard.string(forKey: Self.anchorOffsetKey) {
            let parts = raw.split(separator: ",")
            if parts.count == 2,
               let x = Double(parts[0].trimmingCharacters(in: .whitespaces)),
               let y = Double(parts[1].trimmingCharacters(in: .whitespaces)) {
                anchorOffset = clampAnchor(CGSize(width: x, height: y))
            }
        }
    }

    /// 锚点圆心保持在屏幕内（至少 26pt 边距），默认圆心在右下角 (w-42, h-42)。
    private func clampAnchor(_ offset: CGSize) -> CGSize {
        let size = UIScreen.main.bounds.size
        guard size.width > 0, size.height > 0 else { return offset }
        let defaultCenter = CGPoint(x: size.width - 20 - 22, y: size.height - 20 - 22)
        let centerX = min(max(defaultCenter.x + offset.width, 26), size.width - 26)
        let centerY = min(max(defaultCenter.y + offset.height, 26), size.height - 26)
        return CGSize(width: centerX - defaultCenter.x, height: centerY - defaultCenter.y)
    }

    private func saveAnchorOffset() {
        UserDefaults.standard.set("\(Int(anchorOffset.width)),\(Int(anchorOffset.height))",
                                  forKey: Self.anchorOffsetKey)
    }

    // MARK: Rows

    /// 「虚拟按键」入口：与键盘/设置/电源/文件/终端并列，点开后直接列出所有方案。
    private var profileSwitcher: some View {
        VStack(alignment: .trailing, spacing: 8) {
            if showProfiles {
                ForEach(settings.virtualProfiles) { profile in
                    let active = settings.activeVirtualProfileID == profile.id.uuidString
                    Button {
                        settings.activeVirtualProfileID = profile.id.uuidString
                        showProfiles = false
                        collapse()
                    } label: {
                        HStack(spacing: 8) {
                            Text(profile.name)
                                .font(.subheadline.weight(active ? .semibold : .regular))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            Image(systemName: active ? "largecircle.fill.circle" : "circle")
                                .font(.system(size: 15))
                                .foregroundStyle(active ? Color.accentColor : .white.opacity(0.7))
                                .frame(width: 34, height: 34)
                                .background(Circle().fill(Color.white.opacity(0.14)))
                        }
                        .modifier(MenuRowCapsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("切换到虚拟按键方案 \(profile.name)")
                }
            }
            Button {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                    showProfiles.toggle()
                }
            } label: {
                HStack(spacing: 10) {
                    VStack(alignment: .trailing, spacing: 1) {
                        Text("虚拟按键")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                        Text("\(settings.activeVirtualProfile.name) · 点按切换方案")
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.65))
                            .lineLimit(1)
                    }

                    Image(systemName: showProfiles ? "chevron.down" : "square.grid.2x2")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                        .background(Circle().fill(Color.white.opacity(0.14)))
                }
                .modifier(MenuRowCapsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("虚拟按键方案，当前 \(settings.activeVirtualProfile.name)")
            .accessibilityHint("轻点展开或收起方案列表")
        }
    }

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
