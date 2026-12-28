//
//  PreferencePanel.swift
//  XLinkRemote
//
//  全应用唯一的一套设置界面，两个入口：ShellView 的「我的」→「偏好设置」，
//  以及会话里悬浮菜单的「设置」（ContentView 的 `destination == .settings`）。
//  安卓 v58 就是这样：两处入口、同一套页、同一份存储。
//
//  ============================ 两个入口, 一个面板 ==========================
//  面板渲染什么由参数决定，不由入口决定：
//  - `session != nil`（会话内）：多一张「会话」读数卡 + 三个动作
//    （发剪贴板 / 调键盘 / 断开），这是只有连着的时候才有的东西；
//  - `session == nil`（「我的」）：那几张卡整块不出现，而不是显示灰色占位，
//    因为没有连接就没有可显示的值。
//  合并之前用的是 SettingsPanel.swift（索引列表 → 推页），已删除；合并后
//  两个入口的差异只剩 `style`（见 PreferencePanelStyle）与 `session`。
//
//  ============================ 值从哪来 ====================================
//  面板只读写 AppSettings（与「我的」页、会话面板是同一份），所以在这里改
//  完立刻生效：鼠标模式影响 FramebufferView 的手势分支，灵敏度影响 look 计算。
//  配置键保持 `xlink.*` 不变——合并入口不迁移存储，两边读的是同一批 key。
//
//  ============================ 两种结构, 一份内容 ==========================
//  buildPage 只有一份：宽屏（可用宽 ≥ 400pt）走 68pt 左栏，窄屏（iPhone 竖屏）
//  走 44pt 高的顶部横条。安卓 v58 的教训是两条分支各写一份页内容，改一处就
//  只改到一半；这里 pageContent 是唯一来源。
//
//  电源、编辑按键布局、终端仍然不在这里做：那是会话里另外三个面板（悬浮菜单
//  里各有一项），不属于设置。
//

import SwiftUI

// MARK: - 一级项

/// 五个一级项，顺序与安卓 v58 一致（操控 / 按键 / 显示 / 设备 / 应用）：
/// 学到一套分法的人不该再学第二套。
///
/// 原来声明在 SettingsPanel.swift 里；那个面板删掉后挪到这里，因为它现在是
/// 唯一使用者。
enum SettingsPage: String, CaseIterable, Identifiable {
    case controls
    case keys
    case virtualKeys
    case display
    case device
    case app

    var id: String { return rawValue }

    var title: String {
        switch self {
        case .controls: return "操控"
        case .keys: return "按键"
        case .virtualKeys: return "虚拟按键"
        case .display: return "显示"
        case .device: return "设备"
        case .app: return "应用"
        }
    }

    /// 与安卓 v58 的图标语义对齐：鼠标 / 键盘 / 画面 / 读数 / 齿轮。
    var symbol: String {
        switch self {
        case .controls: return "computermouse"
        case .keys: return "keyboard"
        case .virtualKeys: return "gamecontroller"
        case .display: return "rectangle.on.rectangle"
        case .device: return "waveform.path.ecg"
        case .app: return "gearshape"
        }
    }
}

// MARK: - 会话内的那部分

/// 会话内才拿得到的东西：读数 + 三个动作。
///
/// 从「我的」进来时是 nil，面板就不渲染那几张卡。用参数注入而不是去读全局
/// 单例，是因为「这里为什么会有/没有读数」应该在入口处一眼可见。
struct PreferenceSession {
    var stats: RFBStats
    var host: String
    var connectedAt: Date?
    var onSendClipboard: () -> Void
    var onShowKeyboard: () -> Void
    var onDisconnect: () -> Void
}

/// 同一套页，两种挂载方式。
enum PreferencePanelStyle {
    /// 盖在 ShellView 上（「我的」入口）：自己画遮罩、四边留 12、底部 tab 变暗。
    case overlay
    /// 作为会话内 sheet 的内容（悬浮菜单的「设置」）：遮罩与圆角交给系统 sheet。
    case sheet
}

struct PreferencePanel: View {

    @Binding var settings: AppSettings
    /// 面板自己不做 dismiss：它挂在父层容器里，由父层决定什么时候收起
    /// （父层同时负责把底部 tab 恢复可点，两者必须成对发生）。
    let onClose: () -> Void
    /// 会话内入口才有；「我的」入口传 nil。
    var session: PreferenceSession? = nil
    var style: PreferencePanelStyle = .overlay
    /// 安全区高度由父层量好传进来，面板不读 `proxy.safeAreaInsets`。
    ///
    /// 为什么不在面板里读：面板的坐标空间可能已经被父层让出过安全区，那时
    /// `proxy.safeAreaInsets` 恒为 0，读出来的 0 既可能是「不需要留」也可能是
    /// 「已经留过了」，面板分不清，只能赌。父层在自己的层级上量、把结果传下来，
    /// 这个问题就不存在（ShellView 里那段注释给了具体做法）。
    var safeInsets: EdgeInsets = EdgeInsets()

    @State private var page: SettingsPage = .controls
    /// 断开连接不可逆（会话直接没了，要重新输地址和口令），所以走一次确认。
    @State private var confirmDisconnect = false
    /// 正在布局编辑的方案 id（全屏编辑器以 cover 呈现，覆盖住当前设置面板）。
    @State private var editingProfileID: UUID?
    /// 虚拟按键方案云同步状态（单例，登录后在 ContentView 里驱动）。
    @ObservedObject private var profileSync = ProfileSync.shared

    /// 尺寸口径与安卓一致（dp 在 iOS 上按 pt 用）：面板最大 520、四边留 12；
    /// 可用宽 < 400 时顶部横条，否则左栏。
    private enum Metrics {
        static let maxWidth: CGFloat = 520
        static let margin: CGFloat = 12
        static let narrowMax: CGFloat = 400
        // 120：用户反馈 96pt 仍偏窄（按需求「设置菜单栏还可以宽一些」）。
        // 去掉 6pt×2 内边距与 7pt×2 项内边距后内容区 94pt，18pt 图标 + 间距 +
        // 四个汉字（"虚拟按键"）不再挤成省略号，点击区域也更宽裕。
        static let railWidth: CGFloat = 120
        static let stripHeight: CGFloat = 44
        static let headerHeight: CGFloat = 44
        static let rowInset: CGFloat = 14
    }

    var body: some View {
        GeometryReader { proxy in
            let available = max(proxy.size.width - Metrics.margin * 2, 0)
            let width = min(Metrics.maxWidth, available)
            let narrow = available < Metrics.narrowMax

            ZStack(alignment: style == .sheet ? .center : .trailing) {
                if style == .overlay {
                    scrim
                }

                panel(width: width, narrow: narrow)
                    .frame(width: width)
                    .frame(maxHeight: .infinity)
                    .padding(.trailing, style == .sheet ? 0 : Metrics.margin)
                    // 面板要贴住页面区（刘海/底部手势条之外），否则 12pt 的外边距
                    // 会从物理屏幕边算起，面板顶部被挖孔咬掉一块。安全区高度是
                    // 父层量的（见 safeInsets 的注释），面板只负责把它加上去。
                    .padding(.top, Metrics.margin + safeInsets.top)
                    .padding(.bottom, Metrics.margin + safeInsets.bottom)
                    .transition(.move(edge: .trailing).combined(with: .opacity))

            }
        }
        .onAppear { page = .controls }
        .accessibilityAddTraits(.isModal)
        .fullScreenCover(item: Binding(
            get: { editingProfileID.map { EditingTarget(id: $0) } },
            set: { editingProfileID = $0?.id }
        )) { target in
            if let index = settings.virtualProfiles.firstIndex(where: { $0.id == target.id }) {
                VirtualLayoutEditor(profile: $settings.virtualProfiles[index])
            }
        }
        .confirmationDialog("断开当前连接？", isPresented: $confirmDisconnect, titleVisibility: .visible) {
            Button("断开连接", role: .destructive) { session?.onDisconnect() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("断开后要重新填地址和口令才能再连。")
        }
    }

    private struct EditingTarget: Identifiable {
        let id: UUID
    }

    // MARK: - Chrome

    private var scrim: some View {
        Color.black.opacity(0.45)
            .ignoresSafeArea()
            .contentShape(Rectangle())
            .onTapGesture { onClose() }
            .accessibilityHidden(true)
    }

    private func panel(width: CGFloat, narrow: Bool) -> some View {
        VStack(spacing: 0) {
            header
            hairline

            if narrow {
                tabStrip(width: width)
                    .frame(height: Metrics.stripHeight)
                hairline
                pageContent
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack(spacing: 0) {
                    rail
                        .frame(width: Metrics.railWidth)
                    Rectangle()
                        .fill(XTheme.separator.opacity(0.5))
                        .frame(width: 0.5)
                    pageContent
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .frame(maxHeight: .infinity)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: XTheme.Radius.card, style: .continuous)
                .fill(.regularMaterial)
        )
        .overlay(
            RoundedRectangle(cornerRadius: XTheme.Radius.card, style: .continuous)
                .strokeBorder(XTheme.separator.opacity(0.6), lineWidth: 0.5)
        )
        .clipShape(RoundedRectangle(cornerRadius: XTheme.Radius.card, style: .continuous))
        .shadow(color: .black.opacity(0.22), radius: 22, x: 0, y: 10)
    }

    private var hairline: some View {
        Rectangle()
            .fill(XTheme.separator.opacity(0.5))
            .frame(height: 0.5)
    }

    private var header: some View {
        HStack(spacing: XTheme.Space.s) {
            Button(action: onClose) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(XTheme.textPrimary)
                    .frame(width: 28, height: 28)
                    .background(
                        Circle().fill(XTheme.textPrimary.opacity(0.08))
                    )
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("返回")

            Text("偏好设置")
                .font(.system(size: 18, weight: .bold))
                .foregroundStyle(XTheme.textPrimary)

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .frame(height: Metrics.headerHeight)
    }

    // MARK: - Two structures

    /// 宽屏：左栏五个一级项，等分高度（安卓 v53 的坑：竖排 icon 在上、字在下的
    /// 项在横屏 ~250pt 可用高时会被切掉，所以这里一律横排 icon + 13pt 字）。
    private var rail: some View {
        VStack(spacing: 4) {
            ForEach(SettingsPage.allCases) { item in
                railItem(item)
                    .frame(maxHeight: .infinity)
            }
        }
        .padding(6)
    }

    private func railItem(_ item: SettingsPage) -> some View {
        let selected = item == page
        return Button {
            guard !selected else { return }
            page = item
        } label: {
            HStack(spacing: 6) {
                Image(systemName: item.symbol)
                    .font(.system(size: 16, weight: .medium))
                    .frame(width: 18)
                    .opacity(selected ? 1 : 0.8)
                Text(item.title)
                    .font(.system(size: 13, weight: selected ? .bold : .regular))
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(selected ? XTheme.accent.opacity(0.18) : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(selected ? XTheme.accent.opacity(0.4) : Color.clear,
                                  lineWidth: 1)
            )
            .foregroundStyle(selected ? XTheme.accent : XTheme.textSecondary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    /// 窄屏：顶部横条，五项各占 1/5（最窄 56pt），可横向滚动兜住大字号。
    private func tabStrip(width: CGFloat) -> some View {
        let itemWidth = max(56, width / CGFloat(SettingsPage.allCases.count))
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 0) {
                ForEach(SettingsPage.allCases) { item in
                    tabItem(item)
                        .frame(width: itemWidth)
                }
            }
            .padding(.horizontal, 8)
        }
    }

    private func tabItem(_ item: SettingsPage) -> some View {
        let selected = item == page
        return Button {
            guard !selected else { return }
            page = item
        } label: {
            VStack(spacing: 2) {
                Image(systemName: item.symbol)
                    .font(.system(size: 17, weight: .medium))
                    .frame(height: 20)
                    .opacity(selected ? 1 : 0.8)
                Text(item.title)
                    .font(.system(size: 11, weight: selected ? .bold : .regular))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .padding(.vertical, 3)
            .padding(.horizontal, 2)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(selected ? XTheme.accent.opacity(0.18) : Color.clear)
                    .padding(.horizontal, 2)
                    .padding(.vertical, 3)
            )
            .foregroundStyle(selected ? XTheme.accent : XTheme.textSecondary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    // MARK: - Page content (唯一来源)

    private var pageContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: XTheme.Space.s) {
                switch page {
                case .controls: controlsPage
                case .keys: keysPage
                case .virtualKeys: virtualKeysPage
                case .display: displayPage
                case .device: devicePage
                case .app: appPage
                }
            }
            .padding(XTheme.Space.l)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollDismissesKeyboard(.interactively)
    }

    // MARK: 操控

    private var controlsPage: some View {
        VStack(spacing: XTheme.Space.s) {
            card {
                valueRow("鼠标模式",
                         subtitle: "触控板 = 手指滑动移指针；触屏 = 点哪去哪",
                         value: settings.mouseMode.title) {
                    settings.mouseMode = settings.mouseMode == .trackpad ? .touchScreen : .trackpad
                }
                rowDivider
                toggleRow("滑动控视角",
                          subtitle: "只在触屏模式生效：单指拖动 = 转视角，轻点 = 左键",
                          isOn: $settings.lookOnDrag)
                rowDivider
                toggleRow("滑动控视角按钮",
                          subtitle: "开启后画面底部出现可拖动的小圆钮：轻点即可开关「滑动控视角」（与上面的开关同步）",
                          isOn: $settings.lookOnDragButton)
                rowDivider
                sliderRow("视角灵敏度",
                          value: valueText(settings.lookSensitivity, format: "%.1f×"),
                          binding: $settings.lookSensitivity,
                          range: 0.5...4.0,
                          step: 0.1)
                rowDivider
                sliderRow("触控板灵敏度",
                          value: valueText(settings.trackpadSensitivity, format: "%.1f×"),
                          binding: $settings.trackpadSensitivity,
                          range: 0.5...4.0,
                          step: 0.1)
                rowDivider
                toggleRow("反转滚轮",
                          subtitle: "向下滚 = 内容上移（自然滚动相反）",
                          isOn: $settings.invertWheelScroll)
            }

            card {
                sliderRow("指针大小",
                          value: valueText(settings.pointerScale, format: "%.2f×"),
                          binding: $settings.pointerScale,
                          range: 0.5...2.0,
                          step: 0.05)
                rowDivider
                toggleRow("深色指针",
                          subtitle: "关（默认）= 跟随被控端原样；开 = 压成深色，浅色桌面上更清楚",
                          isOn: $settings.darkPointer)
            }

            card {
                toggleRow("键盘悬浮按钮",
                          subtitle: "画面上的半透明小圆钮：轻点调起/收起系统键盘，拖动可移动位置",
                          isOn: $settings.showKeyboardFloatButton)
                rowDivider
                noteRow("虚拟摇杆与虚拟按键在「虚拟按键」页按方案管理（位置、大小、映射键都可编辑）。")
            }

            card {
                toggleRow("外接鼠标 / 触控板",
                          subtitle: "用 iPad 配对的鼠标、触控板直接控制远端：移动、左/右/中键、滚轮直通，画面只显示被控端光标",
                          isOn: $settings.hardwarePointerEnabled)
                rowDivider
                sliderRow("鼠标速度",
                          value: valueText(settings.pointerSensitivity, format: "%.1f×"),
                          binding: $settings.pointerSensitivity,
                          range: 0.3...3.0,
                          step: 0.1)
                rowDivider
                toggleRow("指针加速",
                          subtitle: "移动越快倍率越高（模拟桌面鼠标手感）；关闭后按固定灵敏度移动",
                          isOn: $settings.pointerAccelerationEnabled)
                rowDivider
                toggleRow("硬件直通显示",
                          subtitle: "编码帧直接交给显示层解码（零拷贝、主线程不做解码），降低解码延迟；切换后下次连接生效",
                          isOn: $settings.hardwareVideoDisplay)
                rowDivider
                toggleRow("接管时隐藏系统界面",
                          subtitle: "全屏画面时隐藏状态栏与底部 Home 指示条，屏幕边缘手势改为需二次滑动才触发（防误触回主屏）；关掉后恢复系统默认",
                          isOn: $settings.remoteHideSystemChrome)
                rowDivider
                noteRow("外接键盘/鼠标由 iPadOS 系统设置或直接插入配对（蓝牙、USB、妙控键盘/触控板），本 App 无需额外连接步骤。外接键盘连接后直接打字即走系统输入法（拼音候选、中文经远端文本通道上屏，无需先弹出软键盘）；箭头、Ctrl/Alt/⌘ 快捷键按物理键转发；画面上的键盘按钮或菜单里的「键盘」可随时弹出/收起软键盘。")
            }
        }
    }

    // MARK: 按键

    private var keysPage: some View {
        VStack(spacing: XTheme.Space.s) {
            card {
                toggleRow("两指轻点 = 右键",
                          subtitle: "触屏模式下两指轻点发送右键事件",
                          isOn: $settings.twoFingerTapIsRightClick)
            }

            card {
                toggleRow("按键映射总开关",
                          subtitle: "开：使用虚拟摇杆与虚拟按键（默认方案自带鼠标左/右键）。关：隐藏虚拟控件，触控板模式下显示旧版固定的左/右键按钮",
                          isOn: $settings.virtualControlsEnabled)
                rowDivider
                noteRow("关闭总开关后：触控板模式会显示左/右两个固定鼠标按钮（可按住拖动调位置）；触屏模式点哪按哪，不需要额外鼠标键。虚拟控件的布局、形状、组合键与鼠标映射在「虚拟按键」页的方案里编辑。")
            }
        }
    }

    // MARK: 虚拟按键

    private var virtualKeysPage: some View {
        VStack(spacing: XTheme.Space.s) {
            card {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("云同步")
                            .font(.system(size: 15))
                            .foregroundStyle(XTheme.textPrimary)
                        Text(profileSync.statusText)
                            .font(.system(size: 12))
                            .foregroundStyle(XTheme.textSecondary)
                            .lineLimit(2)
                    }
                    Spacer(minLength: 8)
                    Button("立即同步") {
                        Task { @MainActor in
                            if let adopted = await ProfileSync.shared.syncNow(profiles: settings.virtualProfiles) {
                                applySyncedProfiles(adopted)
                            }
                        }
                    }
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(profileSync.canSync ? XTheme.accent : XTheme.textSecondary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Capsule().fill(XTheme.accent.opacity(profileSync.canSync ? 0.15 : 0.06)))
                    .disabled(!profileSync.canSync)
                }
                .padding(.horizontal, Metrics.rowInset)
                .padding(.vertical, 10)
                .frame(minHeight: 44)
                if profileSync.status == .conflict {
                    rowDivider
                    HStack(spacing: 8) {
                        Button("采用云端方案") {
                            if let adopted = profileSync.adoptCloudProfiles() {
                                applySyncedProfiles(adopted)
                            }
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(XTheme.accent)
                        Spacer(minLength: 0)
                        Button("用本地覆盖云端") {
                            profileSync.overwriteCloud(profiles: settings.virtualProfiles)
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(XTheme.accent)
                    }
                    .padding(.horizontal, Metrics.rowInset)
                    .padding(.vertical, 10)
                }
                rowDivider
                noteRow("虚拟按键方案按账号保存在云端：编辑方案后自动上传，登录后自动拉取；多台设备同时修改时在此选择保留哪一份。")
            }

            card {
                toggleRow("虚拟摇杆",
                          subtitle: "画面上的摇杆：按住拖动，按所在扇区发送对应方向键并高亮该扇区",
                          isOn: $settings.showVirtualJoystick)
                rowDivider
                toggleRow("虚拟按键",
                          subtitle: "画面上的虚拟按键，数量、位置、大小、形状与映射（键盘单键 / 组合键 / 鼠标键）由当前方案决定",
                          isOn: $settings.showVirtualKeys)
            }

            card {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("当前启用方案")
                            .font(.system(size: 15))
                            .foregroundStyle(XTheme.textPrimary)
                        Text("\(settings.activeVirtualProfile.name) · \(settings.activeVirtualProfile.summary)")
                            .font(.system(size: 12))
                            .foregroundStyle(XTheme.textSecondary)
                            .lineLimit(2)
                    }
                    Spacer(minLength: 8)
                    Button("编辑布局") {
                        editingProfileID = settings.activeVirtualProfile.id
                    }
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(XTheme.accent)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Capsule().fill(XTheme.accent.opacity(0.15)))
                }
                .padding(.horizontal, Metrics.rowInset)
                .padding(.vertical, 10)
                .frame(minHeight: 44)
                rowDivider
                noteRow("布局编辑：远程画面可见但只读。拖动按键/摇杆移动位置；拖右下角圆点缩放（矩形可分别拖动调宽高）；点右上角 × 删除；点按键打开「按键设置」：换形状（方形/圆形/矩形）、映射键盘单键或组合键（如 Alt+1）或鼠标左/右/中键。顶栏可添加按键/摇杆，底栏切换摇杆映射（WASD / 方向键）。")
            }

            card {
                ForEach(settings.virtualProfiles) { profile in
                    profileRow(profile)
                    if profile.id != settings.virtualProfiles.last?.id {
                        rowDivider
                    }
                }
                rowDivider
                Button {
                    addProfile()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "plus.circle.fill")
                        Text("新建方案")
                            .font(.system(size: 15, weight: .semibold))
                        Spacer(minLength: 0)
                    }
                    .foregroundStyle(XTheme.accent)
                    .padding(.horizontal, Metrics.rowInset)
                    .padding(.vertical, 10)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    /// 采用云端方案：替换本地方案；若当前启用的方案不在云端列表里则切到第一个。
    private func applySyncedProfiles(_ profiles: [VirtualControlProfile]) {
        guard !profiles.isEmpty else { return }
        if settings.virtualProfiles != profiles {
            settings.virtualProfiles = profiles
        }
        if !profiles.contains(where: { $0.id.uuidString == settings.activeVirtualProfileID }) {
            settings.activeVirtualProfileID = profiles.first?.id.uuidString ?? ""
        }
    }

    private func profileRow(_ profile: VirtualControlProfile) -> some View {
        let isActive = settings.activeVirtualProfileID == profile.id.uuidString
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Button {
                    settings.activeVirtualProfileID = profile.id.uuidString
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: isActive ? "largecircle.fill.circle" : "circle")
                            .font(.system(size: 18))
                            .foregroundStyle(isActive ? XTheme.accent : XTheme.textSecondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(profile.name)
                                .font(.system(size: 15, weight: isActive ? .semibold : .regular))
                                .foregroundStyle(XTheme.textPrimary)
                                .lineLimit(1)
                            Text((isActive ? "使用中 · " : "") + profile.summary)
                                .font(.system(size: 12))
                                .foregroundStyle(XTheme.textSecondary)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Spacer(minLength: 6)
                Button("编辑") {
                    editingProfileID = profile.id
                }
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(XTheme.accent)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule().fill(XTheme.accent.opacity(0.12)))
                .buttonStyle(.plain)
            }
            HStack(spacing: 10) {
                Button {
                    RenamePrompt.present(title: "重命名方案",
                                         message: "给这套虚拟按键方案起个名字",
                                         current: profile.name,
                                         placeholder: "方案名称") { name in
                        if let index = settings.virtualProfiles.firstIndex(where: { $0.id == profile.id }) {
                            settings.virtualProfiles[index].name = String(name.prefix(24))
                        }
                    }
                } label: {
                    Label("重命名", systemImage: "pencil")
                        .font(.system(size: 12))
                        .foregroundStyle(XTheme.textSecondary)
                }
                .buttonStyle(.plain)
                Spacer(minLength: 0)
                Button {
                    deleteProfile(profile)
                } label: {
                    Label("删除", systemImage: "trash")
                        .font(.system(size: 12))
                        .foregroundStyle(settings.virtualProfiles.count > 1 ? Color.red.opacity(0.85) : XTheme.textSecondary.opacity(0.4))
                }
                .buttonStyle(.plain)
                .disabled(settings.virtualProfiles.count <= 1)
            }
        }
        .padding(.horizontal, Metrics.rowInset)
        .padding(.vertical, 10)
    }

    private func addProfile() {
        var copy = settings.activeVirtualProfile
        copy.id = UUID()
        copy.name = "方案 \(settings.virtualProfiles.count + 1)"
        settings.virtualProfiles.append(copy)
        settings.activeVirtualProfileID = copy.id.uuidString
    }

    private func deleteProfile(_ profile: VirtualControlProfile) {
        guard settings.virtualProfiles.count > 1 else { return }
        settings.virtualProfiles.removeAll { $0.id == profile.id }
        if settings.activeVirtualProfileID == profile.id.uuidString,
           let first = settings.virtualProfiles.first {
            settings.activeVirtualProfileID = first.id.uuidString
        }
    }

    // MARK: 显示

    private var displayPage: some View {
        VStack(spacing: XTheme.Space.s) {
            card {
                HStack(spacing: XTheme.Space.s) {
                    Text("画面缩放")
                        .font(.system(size: 15))
                        .foregroundStyle(XTheme.textPrimary)
                    Spacer(minLength: XTheme.Space.s)
                    Picker("画面缩放", selection: $settings.displayScaling) {
                        ForEach(DisplayScaling.allCases, id: \.self) { item in
                            Text(item.title).tag(item)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 160)
                }
                .padding(.horizontal, Metrics.rowInset)
                .padding(.vertical, 10)
                .frame(minHeight: 44)

                rowDivider

                sliderRow("画面缩放系数",
                          value: valueText(settings.frameZoom, format: "%.2f×"),
                          binding: $settings.frameZoom,
                          range: 0.5...1.5,
                          step: 0.05)

                rowDivider

                HStack(spacing: XTheme.Space.s) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("画质")
                            .font(.system(size: 15))
                            .foregroundStyle(XTheme.textPrimary)
                        Text("画质优先吃带宽，帧率优先压码率")
                            .font(.system(size: 12))
                            .foregroundStyle(XTheme.textSecondary)
                    }
                    Spacer(minLength: XTheme.Space.s)
                    Picker("画质", selection: $settings.qualityMode) {
                        ForEach(QualityMode.allCases, id: \.self) { item in
                            Text(item.title).tag(item)
                        }
                    }
                    .pickerStyle(.menu)
                    .tint(XTheme.accent)
                }
                .padding(.horizontal, Metrics.rowInset)
                .padding(.vertical, 10)
                .frame(minHeight: 44)
            }

            card {
                statRow("分辨率", value: "跟随被控端")
                rowDivider
                statRow("指针外观", value: "见「操控」页")
                rowDivider
                noteRow("电源、文件传输、终端在会话里的悬浮菜单打开，设置面板不管这些。")
            }
        }
    }

    // MARK: 设备

    private var devicePage: some View {
        VStack(spacing: XTheme.Space.s) {
            if let session = session {
                card {
                    statRow("服务器", value: session.host.isEmpty ? "—" : session.host)
                    rowDivider
                    statRow("已连接", value: uptimeText(session.connectedAt))
                    rowDivider
                    statRow("网络延迟", value: latencyText(session.stats))
                    rowDivider
                    statRow("帧率", value: fpsText(session.stats))
                    rowDivider
                    statRow("带宽占用", value: bandwidthText(session.stats))
                    rowDivider
                    statRow("编码方式", value: session.stats.encodingLabel)
                    rowDivider
                    statRow("已收帧数", value: "\(session.stats.framesReceived) 帧")
                    rowDivider
                    statRow("收到流量", value: byteString(session.stats.bytesReceived))
                    rowDivider
                    statRow("桌面分辨率", value: resolutionText(session.stats))
                }
            }

            card {
                statRow("默认协议", value: settings.remoteProtocol.title)
                rowDivider
                statRow("上次连接",
                        value: settings.host.isEmpty
                            ? "还没连过"
                            : "\(settings.host):\(String(settings.port))")
                rowDivider
                statRow("记住口令", value: settings.rememberPassword ? "开" : "关")
                rowDivider
                statRow("版本", value: appVersion)
            }

            if session == nil {
                card {
                    noteRow("帧率、带宽、延迟这些读数连着的时候才有；"
                            + "从这里进来时没有会话，所以不显示猜的数字。")
                }
            }
        }
    }

    // MARK: 应用

    private var appPage: some View {
        VStack(spacing: XTheme.Space.s) {
            card {
                toggleRow("同步剪贴板",
                          subtitle: "连上后双向同步文本剪贴板",
                          isOn: $settings.syncClipboardFromHost)
                rowDivider
                toggleRow("记住口令（存入钥匙串）",
                          isOn: $settings.rememberPassword)
            }

            if let session = session {
                card {
                    actionRow("发送本机剪贴板到远端", symbol: "doc.on.clipboard") {
                        session.onSendClipboard()
                    }
                    rowDivider
                    actionRow("调出系统键盘", symbol: "keyboard") {
                        session.onShowKeyboard()
                    }
                    rowDivider
                    actionRow("断开连接", symbol: "rectangle.badge.xmark", destructive: true) {
                        confirmDisconnect = true
                    }
                }
            }

            card {
                statRow("XLink 远程", value: appVersion)
                rowDivider
                noteRow("iOS 客户端：VNC 兼容模式与直连（QDSK）共用同一个界面。")
            }
        }
    }

    // MARK: - 会话读数（格式）

    /// 延迟是一次「请求画面 → 收到画面」的往返；0 表示这一秒还没有完成的往返，
    /// 与「0 毫秒」是两件事，所以显示破折号而不是数字。
    private func latencyText(_ stats: RFBStats) -> String {
        guard stats.latencyMs > 0 else { return "—" }
        return String(format: "%.1f ms", stats.latencyMs)
    }

    private func fpsText(_ stats: RFBStats) -> String {
        guard stats.framesPerSecond > 0 else { return "—" }
        return String(format: "%.1f fps", stats.framesPerSecond)
    }

    /// 过了 1000 kbps 换成 Mbps：同样的量，「2.40 Mbps」比「2400 kbps」好判断。
    private func bandwidthText(_ stats: RFBStats) -> String {
        guard stats.kilobitsPerSecond > 0 else { return "—" }
        if stats.kilobitsPerSecond < 1000.0 {
            return String(format: "%.0f kbps", stats.kilobitsPerSecond)
        }
        return String(format: "%.2f Mbps", stats.kilobitsPerSecond / 1000.0)
    }

    private func resolutionText(_ stats: RFBStats) -> String {
        guard stats.framebufferWidth > 0, stats.framebufferHeight > 0 else { return "—" }
        return "\(stats.framebufferWidth) × \(stats.framebufferHeight)"
    }

    /// 手写而不是 `ByteCountFormatter`：没有本地化惊喜，三段分支一眼能看懂。
    private func byteString(_ bytes: Int) -> String {
        guard bytes > 0 else { return "—" }
        if bytes < 1024 { return "\(bytes) B" }
        let kilobytes = Double(bytes) / 1024.0
        if kilobytes < 1024.0 { return String(format: "%.1f KB", kilobytes) }
        let megabytes = kilobytes / 1024.0
        if megabytes < 1024.0 { return String(format: "%.2f MB", megabytes) }
        return String(format: "%.2f GB", megabytes / 1024.0)
    }

    /// 会话时长，在 body 求值时算一次。没有计时器：面板是临时界面，
    /// 每秒都在收 stats 回调，本来就会重绘。
    private func uptimeText(_ startedAt: Date?) -> String {
        guard let start = startedAt else { return "—" }
        let seconds = Int(max(0, Date().timeIntervalSince(start)))
        if seconds < 60 { return "\(seconds) 秒" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes) 分 \(seconds % 60) 秒" }
        let hours = minutes / 60
        return "\(hours) 小时 \(minutes % 60) 分"
    }

    // MARK: - Rows

    /// 只有会话内才出现的「做一件事」的行（发剪贴板 / 调键盘 / 断开）。
    /// 与 `valueRow` 的区别：整行是一个动作，右侧没有值也没有箭头。
    private func actionRow(_ title: String,
                           symbol: String,
                           destructive: Bool = false,
                           action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: XTheme.Space.s) {
                Image(systemName: symbol)
                    .font(.system(size: 14, weight: .medium))
                    .frame(width: 20)
                Text(title)
                    .font(.system(size: 15))
                Spacer(minLength: XTheme.Space.s)
            }
            .foregroundStyle(destructive ? Color.red : XTheme.textPrimary)
            .padding(.horizontal, Metrics.rowInset)
            .padding(.vertical, 10)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func card<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: XTheme.Radius.control, style: .continuous)
                .fill(XTheme.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: XTheme.Radius.control, style: .continuous)
                .strokeBorder(XTheme.separator.opacity(0.45), lineWidth: 0.5)
        )
    }

    private var rowDivider: some View {
        Rectangle()
            .fill(XTheme.separator.opacity(0.35))
            .frame(height: 0.5)
            .padding(.leading, Metrics.rowInset)
    }

    /// 标题（+ 可选副标题）左、值右，整行可点。安卓 v58 的 valueRow：
    /// 值用等宽字，右边再跟一个 › 表示「点一下会变」。
    private func valueRow(_ title: String,
                          subtitle: String? = nil,
                          value: String,
                          action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: XTheme.Space.s) {
                titleBlock(title, subtitle: subtitle)
                Spacer(minLength: XTheme.Space.s)
                Text(value)
                    .font(.system(size: 13, weight: .medium, design: .monospaced))
                    .foregroundStyle(XTheme.accent)
                    .lineLimit(1)
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(XTheme.textTertiary)
            }
            .padding(.horizontal, Metrics.rowInset)
            .padding(.vertical, 10)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func toggleRow(_ title: String,
                           subtitle: String? = nil,
                           isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            titleBlock(title, subtitle: subtitle)
        }
        .tint(XTheme.accent)
        .padding(.horizontal, Metrics.rowInset)
        .padding(.vertical, 10)
        .frame(minHeight: 44)
    }

    /// 拖动过程中就写 AppSettings（与「我的」页其它滑杆一致）。安卓那边等到松手
    /// 才提交，是因为要点一次远端 RPC；iOS 这里是本地值，没有往返可省。
    private func sliderRow(_ title: String,
                           value: String,
                           binding: Binding<Double>,
                           range: ClosedRange<Double>,
                           step: Double) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: XTheme.Space.s) {
                Text(title)
                    .font(.system(size: 15))
                    .foregroundStyle(XTheme.textPrimary)
                Spacer(minLength: XTheme.Space.s)
                Text(value)
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundStyle(XTheme.textSecondary)
            }
            Slider(value: binding, in: range, step: step) {
                Text(title)
            }
            .tint(XTheme.accent)
        }
        .padding(.horizontal, Metrics.rowInset)
        .padding(.vertical, 10)
        .frame(minHeight: 60)
    }

    private func disabledRow(_ title: String, why: String) -> some View {
        HStack(spacing: XTheme.Space.s) {
            titleBlock(title, subtitle: why)
            Spacer(minLength: XTheme.Space.s)
            Text("暂不支持")
                .font(.system(size: 13, design: .monospaced))
                .foregroundStyle(XTheme.textTertiary)
                .lineLimit(1)
        }
        .padding(.horizontal, Metrics.rowInset)
        .padding(.vertical, 10)
        .frame(minHeight: 44)
        .opacity(0.6)
    }

    private func statRow(_ label: String, value: String) -> some View {
        HStack(spacing: XTheme.Space.s) {
            Text(label)
                .font(.system(size: 15))
                .foregroundStyle(XTheme.textPrimary)
            Spacer(minLength: XTheme.Space.s)
            Text(value)
                .font(.system(size: 13, design: .monospaced))
                .foregroundStyle(XTheme.textTertiary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.horizontal, Metrics.rowInset)
        .padding(.vertical, 10)
        .frame(minHeight: 44)
    }

    private func noteRow(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(XTheme.textTertiary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Metrics.rowInset)
            .padding(.vertical, 10)
    }

    private func titleBlock(_ title: String, subtitle: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 15))
                .foregroundStyle(XTheme.textPrimary)
            if let subtitle {
                Text(subtitle)
                    .font(.system(size: 12))
                    .foregroundStyle(XTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.leading)
            }
        }
    }

    // MARK: - Helpers

    private func valueText(_ value: Double, format: String) -> String {
        String(format: format, value)
    }

    private var appVersion: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(short) (\(build))"
    }
}
