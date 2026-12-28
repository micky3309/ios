//
//  Settings.swift
//  XLinkRemote
//
//  Persisted connection settings.
//
//  ============================ PASSWORD POLICY ==============================
//  The host and port are stored in UserDefaults -- they are not secret and
//  retyping an IP on an iPad keyboard every time is the kind of friction that
//  makes an app go unused.
//
//  The password is NOT written to disk by default. This client authenticates
//  with a 6-digit session code that the host shows on screen and that changes
//  between sessions, so there is little value in keeping it, and UserDefaults is
//  an unencrypted plist inside the app container. If the user explicitly turns
//  on "记住口令", it is stored in the Keychain (kSecClassGenericPassword,
//  kSecAttrAccessibleWhenUnlockedThisDeviceOnly) and never in UserDefaults.
//
//  The Keychain call is wrapped so that a failure to save simply means "not
//  remembered" -- it must never break connecting.
//

import Foundation
import Security

// MARK: - Settings model

/// Which protocol a session speaks.
///
/// The two ports belong to two different servers on the same machine: VNC is
/// `qdesk-rfb.exe` and QDSK is `qdesk.exe`. They are not two modes of one
/// server, which is why this is a user-visible choice and not auto-detected —
/// pointing either client at the other's port fails in a way that looks like a
/// network fault.
enum RemoteProtocol: String, CaseIterable, Identifiable {
    case vnc
    case qdsk

    var id: String { return rawValue }

    var title: String {
        switch self {
        case .vnc: return "VNC 兼容"
        case .qdsk: return "直连（完整功能）"
        }
    }

    /// Explanation shown under the picker. Worth the space: the difference is
    /// the whole reason the three panels exist.
    var detail: String {
        switch self {
        case .vnc:
            return "走 VNC 协议，画面和鼠标键盘可用；电源、文件、终端三个面板会显示为不可用。"
        case .qdsk:
            return "走原生 QDSK 协议，画面、鼠标键盘、电源、文件传输和终端都可以用。"
        }
    }

    var defaultPort: UInt16 {
        switch self {
        case .vnc: return 5900
        case .qdsk: return 47891
        }
    }
}

/// How the remote picture is fitted into the tablet's screen.
///
/// Both modes scale x and y by the SAME factor, and that is the whole point of
/// the type: stretching one axis to fill the glass flattens the Windows taskbar
/// and widens every glyph, which is worse than either black bars or a little
/// cropping. The choice is only about what happens to the leftover space.
enum DisplayScaling: String, CaseIterable, Identifiable {
    /// Whole desktop visible, letterboxed.
    case fit
    /// Whole screen used, edges cropped, still uniform scale.
    case fill

    var id: String { return rawValue }

    var title: String {
        switch self {
        case .fit: return "适应 · 留黑边"
        case .fill: return "填充 · 裁边"
        }
    }

    var detail: String {
        switch self {
        case .fit:
            return "完整显示整个桌面，屏幕比例不一致时上下或左右留黑边。"
        case .fill:
            return "画面等比放大到铺满屏幕，超出部分被裁掉，适合只关心中间区域时使用。"
        }
    }
}

/// How a finger on the remote picture drives the pointer.
///
/// This is the Android client's 「鼠标模式」 value row (触控板 / 触屏) turned
/// into a type. Two behaviours, not four: the gestures on top of them (two
/// fingers = wheel, two-finger tap = right click) are the same either way.
enum MouseMode: String, CaseIterable, Identifiable {
    /// A finger slides the cursor; a tap clicks wherever it was left.
    case trackpad
    /// A finger clicks and drags exactly where it lands (absolute touch).
    case touchScreen

    var id: String { return rawValue }

    var title: String {
        switch self {
        case .trackpad: return "触控板"
        case .touchScreen: return "触屏"
        }
    }

    var detail: String {
        switch self {
        case .trackpad:
            return "手指滑动只移动光标，轻点才单击；长按后拖动 = 按住左键拖动。"
        case .touchScreen:
            return "手指点哪儿就单击哪儿，拖动即按住拖动。"
        }
    }
}

/// The Android client's 「画质与帧率」 row, as a type.
///
/// Both modes are bitrate-only, and that is not a shortcut: the host cannot
/// change the H.264 quality knob or the frame rate on a live session
/// (`NeedsCaptureRestart` includes `fps`, the encoder exposes no MinQP), so the
/// only field an FT_VCONF carries is the average bitrate. The two values are the
/// ones the Android client sends (`QualityMode.java`), so choosing the same row
/// on either client asks the host for the same number.
enum QualityMode: String, CaseIterable, Identifiable {
    /// Bitrate ceiling for the QTGW relay path. The campus→VPS link measured
    /// ~50 Mbps up / ~85 Mbps down on 2026-12-26; asking for 200 Mbps saturated
    /// it and the picture collapsed to ~30 fps. 20 Mbps carried a 1080p60
    /// session cleanly, so the relay caps every preset here.
    static let relayCapMbps = 20

    /// `VCONF_MAX_MBPS`: spend the bandwidth, keep the detail.
    case quality
    /// The host's lowest preset (`kRates[2]`): fewer bits so frames keep up.
    case frame

    var id: String { return rawValue }

    var title: String {
        switch self {
        case .quality: return "画质优先"
        case .frame: return "帧率优先"
        }
    }

    /// The `mbps` field of FT_VCONF. Matches `Protocol.VCONF_MIN_MBPS` …
    /// `VCONF_MAX_MBPS` (1 … 200); the host clamps anything outside its own
    /// ceiling anyway, and reports the rate it actually granted in FT_STATS.
    var mbps: Int {
        switch self {
        case .quality: return 200
        case .frame: return 8
        }
    }

    var detail: String {
        switch self {
        case .quality:
            return "直连时把平均码率顶到协议上限（200 Mbps）。经 QTGW 中继时自动限制为 20 Mbps，避免中继带宽被占满导致掉帧。"
        case .frame:
            return "把平均码率压到 8 Mbps，画面变化大时更跟得上，细节会明显变少。"
        }
    }
}

/// Connection settings shared between the UI and the connection object.
///
/// `Equatable` is not decoration: `ContentView` persists on
/// `.onChange(of: settings)`, and that modifier only exists for `Equatable`
/// values. Without the conformance the whole file fails to compile.
struct AppSettings: Equatable {

    var host: String
    var port: UInt16
    var password: String
    var rememberPassword: Bool
    /// Which protocol to speak. Defaults to QDSK because that is the one with
    /// every feature; VNC stays available for an older host.
    var remoteProtocol: RemoteProtocol
    /// Preferred behaviour for a two-finger tap. Kept as a stored property rather
    /// than a global so it survives app restarts with the rest of the settings.
    var twoFingerTapIsRightClick: Bool
    /// Whether text the host puts on the remote clipboard is copied into the
    /// local `UIPasteboard`. Defaults to on because that is the behaviour every
    /// remote desktop client has, but it is genuinely surprising to some users
    /// (it silently replaces whatever they had copied), so it is switchable.
    var syncClipboardFromHost: Bool
    /// How the remote picture is fitted into this device's screen. Defaults to
    /// "适应" -- a remote desktop whose taskbar is off the bottom edge reads as a
    /// broken picture, while black bars read as "a wider desktop than this
    /// screen", which is exactly what is happening.
    var displayScaling: DisplayScaling
    /// How a finger drives the pointer. See `MouseMode`: this is the one switch
    /// the Android client exposes as 「鼠标模式 · 触控板/触屏」.
    ///
    /// It lives with the other preferences rather than in the connection because
    /// it belongs to the person, not to the session, and must outlive a reconnect.
    var mouseMode: MouseMode
    /// Let a one-finger drag turn the camera instead of dragging at the touch
    /// point. Only meaningful in `touchScreen` mode.
    var lookOnDrag: Bool
    /// 画面上的「滑动控视角」小按钮是否显示。开启后出现一个可拖动的小圆钮，
    /// 轻点即可开关 `lookOnDrag`（与「操控」页的开关同步）。
    var lookOnDragButton: Bool
    /// Multiplier applied to finger travel while `lookOnDrag` is turning a view.
    /// Games differ wildly in sensitivity, so this has to be adjustable.
    var lookSensitivity: Double
    /// Multiplier applied to finger travel in `trackpad` mode.
    var trackpadSensitivity: Double
    /// Size of the locally drawn cursor arrow, as a multiplier of 1.0 (24 pt).
    var pointerScale: Double
    /// Draw the overlay cursor in dark colours, for bright desktops.
    var darkPointer: Bool
    /// Flip the sign of the two-finger scroll wheel.
    var invertWheelScroll: Bool
    /// Magnification applied on top of the fit/fill scale, 0.5 … 1.5.
    var frameZoom: Double
    /// Which end of the 画质/帧率 trade-off to ask the host for. Persisted like
    /// every other preference because it belongs to the person, not the session:
    /// reconnecting re-sends it, which is the whole point of remembering it.
    var qualityMode: QualityMode
    /// 按键映射总开关。
    ///
    /// 打开（默认）：画面上的虚拟摇杆/虚拟按键（含方案里的鼠标左右键）生效。
    /// 关闭：虚拟控件隐藏，触控板模式下显示旧版固定的左/右鼠标按钮。
    var virtualControlsEnabled: Bool
    /// 左下角虚拟摇杆（映射 WASD）是否显示。
    var showVirtualJoystick: Bool
    /// 右侧六个虚拟按键（Tab/Esc/F/E/回车/空格）是否显示。
    var showVirtualKeys: Bool
    /// 画面上的半透明键盘悬浮钮是否显示（轻点调起/收起系统键盘，可拖动）。
    var showKeyboardFloatButton: Bool
    /// 虚拟按键方案列表（虚拟按键 + 可选摇杆），默认给两套；在「设置 → 虚拟按键」
    /// 里选择、添加、重命名、删除，并在布局编辑界面里调整位置/大小/映射键。
    var virtualProfiles: [VirtualControlProfile]
    /// 当前启用的方案 id（`UUID.uuidString` 形式，方便持久化）。
    var activeVirtualProfileID: String
    /// 外接鼠标/触控板直通：用 GameController 读取鼠标移动、左右中键、滚轮，
    /// 隐藏系统指针并把事件直接发给远端（iPad 配对键鼠后的「电脑式」体验）。
    var hardwarePointerEnabled: Bool = true
    /// 外接鼠标移动速度倍率（0.3–3.0）。
    var pointerSensitivity: Double = 1.0
    /// 指针加速：相对位移路径上，移动越快倍率越高（模拟桌面鼠标手感）。
    var pointerAccelerationEnabled: Bool = true
    /// 硬件直通显示：编码帧交给 AVSampleBufferDisplayLayer 直接解码显示
    /// （零拷贝、主线程不做解码）。关闭后回到原来的 CGImage 路径。
    var hardwareVideoDisplay: Bool = true
    /// 接管远程桌面时隐藏系统界面（状态栏 + 底部 Home 指示条），并把屏幕边缘手势
    /// 改为需要二次滑动才触发，避免滑动画面时误触回主屏/调出多任务。
    var remoteHideSystemChrome: Bool = true

    /// 当前启用的方案；找不到时回退到第一套（理论上不会发生，防御损坏数据）。
    var activeVirtualProfile: VirtualControlProfile {
        if let id = UUID(uuidString: activeVirtualProfileID),
           let match = virtualProfiles.first(where: { $0.id == id }) {
            return match
        }
        return virtualProfiles.first ?? VirtualControlProfile.makeDefault()
    }

    /// Bridge for call sites that only care whether the pointer is
    /// cursor-driven. Kept because `MouseMode` is the only stored form: a second
    /// stored boolean would be able to disagree with it.
    var touchpadMode: Bool {
        return mouseMode == .trackpad
    }

    static let defaultHost = ""
    static let defaultPort: UInt16 = 47891

    static func makeDefault() -> AppSettings {
        return AppSettings(host: defaultHost,
                           port: defaultPort,
                           password: "",
                           rememberPassword: false,
                           remoteProtocol: .qdsk,
                           twoFingerTapIsRightClick: true,
                           syncClipboardFromHost: true,
                            displayScaling: .fit,
                            mouseMode: .touchScreen,
                            lookOnDrag: false,
                            lookOnDragButton: false,
                            lookSensitivity: 1.0,
                           trackpadSensitivity: 1.0,
                           pointerScale: 1.0,
                           darkPointer: false,
                           invertWheelScroll: false,
                           frameZoom: 1.0,
                           qualityMode: .quality,
                            virtualControlsEnabled: true,
                           showVirtualJoystick: true,
                           showVirtualKeys: true,
                           showKeyboardFloatButton: true,
                           virtualProfiles: [VirtualControlProfile.makeDefault(),
                                              VirtualControlProfile.makeArrows()],
                           activeVirtualProfileID: VirtualControlProfile.makeDefault().id.uuidString)
    }
}

// MARK: - Store

/// Loads and saves `AppSettings`.
///
/// Deliberately tiny and synchronous: it is called once at launch and on every
/// field edit. No background queue, no Combine, nothing that can fail quietly.
enum SettingsStore {

    private static let hostKey = "xlink.host"
    private static let portKey = "xlink.port"
    private static let rememberKey = "xlink.rememberPassword"
    private static let twoFingerKey = "xlink.twoFingerRightClick"
    private static let syncClipboardKey = "xlink.syncClipboardFromHost"
    private static let protocolKey = "xlink.remoteProtocol"
    private static let displayScalingKey = "xlink.displayScaling"
    /// The pointer behaviour. Written as the enum's raw value; the OLD boolean
    /// key the Android client shares (`hud_touchpad`) is still read as a
    /// migration source so an install that had 触控板模式 on does not silently
    /// go back to absolute touch.
    private static let mouseModeKey = "xlink.mouseMode"
    private static let legacyTouchpadKey = "hud_touchpad"
    private static let lookOnDragKey = "xlink.lookOnDrag"
    private static let lookOnDragButtonKey = "xlink.lookOnDragButton"
    private static let hardwarePointerEnabledKey = "xlink.hardwarePointerEnabled"
    private static let pointerSensitivityKey = "xlink.pointerSensitivity"
    private static let pointerAccelerationEnabledKey = "xlink.pointerAccelerationEnabled"
    private static let hardwareVideoDisplayKey = "xlink.hardwareVideoDisplay"
    private static let remoteHideSystemChromeKey = "xlink.remoteHideSystemChrome"
    private static let lookSensitivityKey = "xlink.lookSensitivity"
    private static let trackpadSensitivityKey = "xlink.trackpadSensitivity"
    private static let pointerScaleKey = "xlink.pointerScale"
    private static let darkPointerKey = "xlink.darkPointer"
    private static let invertWheelKey = "xlink.invertWheelScroll"
    private static let frameZoomKey = "xlink.frameZoom"
    /// The 画质/帧率 preset, as the enum's raw value. Absent means "never chosen",
    /// and the default is 画质优先 — the same default as the Android client.
    private static let qualityModeKey = "xlink.qualityMode"
    private static let virtualControlsEnabledKey = "xlink.virtualControlsEnabled"
    /// 旧版「显示左键/右键按钮」的 key，作为总开关的迁移来源，同时写回以兼容降级。
    private static let legacyShowMouseButtonsKey = "xlink.showMouseButtons"
    private static let showVirtualJoystickKey = "xlink.showVirtualJoystick"
    private static let showVirtualKeysKey = "xlink.showVirtualKeys"
    private static let showKeyboardFloatButtonKey = "xlink.showKeyboardFloatButton"
    private static let virtualProfilesKey = "xlink.virtualProfiles"
    private static let activeVirtualProfileKey = "xlink.activeVirtualProfileID"

    // Keychain coordinates for the optional saved password.
    private static let keychainService = "com.example.xlinkremote.password"
    private static let keychainAccount = "vnc"

    static func load() -> AppSettings {
        let defaults = UserDefaults.standard
        var settings = AppSettings.makeDefault()

        if let host = defaults.string(forKey: hostKey) {
            settings.host = host
        }
        let storedPort = defaults.integer(forKey: portKey)
        if storedPort > 0 && storedPort <= 65535 {
            settings.port = UInt16(storedPort)
        }
        settings.rememberPassword = defaults.bool(forKey: rememberKey)
        // Absent means "never chosen", and the default is QDSK. Falling back to
        // VNC would have been the conservative choice, but it would also have
        // silently downgraded every existing install to the protocol whose
        // three panels do not work.
        if let raw = defaults.string(forKey: protocolKey),
           let chosen = RemoteProtocol(rawValue: raw) {
            settings.remoteProtocol = chosen
        }
        // `bool(forKey:)` returns false when absent, which matches the default.
        // The two-finger preference defaults to TRUE, so it needs a marker to
        // distinguish "never set" from "explicitly turned off".
        if defaults.object(forKey: twoFingerKey) != nil {
            settings.twoFingerTapIsRightClick = defaults.bool(forKey: twoFingerKey)
        }
        // Same marker trick as the two-finger preference: this one also defaults
        // to TRUE, so a plain `bool(forKey:)` would read "never set" as "off" and
        // silently disable clipboard sync for every existing install.
        if defaults.object(forKey: syncClipboardKey) != nil {
            settings.syncClipboardFromHost = defaults.bool(forKey: syncClipboardKey)
        }
        if settings.rememberPassword {
            settings.password = loadPassword() ?? ""
        }
        // `fit` is the default, so an absent key needs no marker trick: falling
        // back to it is what a fresh install should show anyway.
        if let raw = defaults.string(forKey: displayScalingKey),
           let chosen = DisplayScaling(rawValue: raw) {
            settings.displayScaling = chosen
        }
        // `touchScreen` (absolute) is the default, so an absent key needs no
        // marker trick. Migration order matters: the new key wins, and the old
        // shared `hud_touchpad` boolean is only consulted when it is absent.
        if let raw = defaults.string(forKey: mouseModeKey),
           let chosen = MouseMode(rawValue: raw) {
            settings.mouseMode = chosen
        } else if defaults.object(forKey: legacyTouchpadKey) != nil {
            settings.mouseMode = defaults.bool(forKey: legacyTouchpadKey) ? .trackpad : .touchScreen
        }
        if defaults.object(forKey: lookOnDragKey) != nil {
            settings.lookOnDrag = defaults.bool(forKey: lookOnDragKey)
        }
        if let value = defaults.object(forKey: lookSensitivityKey) as? Double {
            settings.lookSensitivity = clamp(value, lower: 0.5, upper: 4.0)
        }
        if let value = defaults.object(forKey: trackpadSensitivityKey) as? Double {
            settings.trackpadSensitivity = clamp(value, lower: 0.5, upper: 4.0)
        }
        if let value = defaults.object(forKey: pointerScaleKey) as? Double {
            settings.pointerScale = clamp(value, lower: 0.5, upper: 2.0)
        }
        if defaults.object(forKey: darkPointerKey) != nil {
            settings.darkPointer = defaults.bool(forKey: darkPointerKey)
        }
        if defaults.object(forKey: invertWheelKey) != nil {
            settings.invertWheelScroll = defaults.bool(forKey: invertWheelKey)
        }
        if let value = defaults.object(forKey: frameZoomKey) as? Double {
            settings.frameZoom = clamp(value, lower: 0.5, upper: 1.5)
        }
        // `quality` is the default, so an absent key needs no marker trick: a
        // fresh install showing 画质优先 is exactly what the default is for.
        if let raw = defaults.string(forKey: qualityModeKey),
           let chosen = QualityMode(rawValue: raw) {
            settings.qualityMode = chosen
        }
        if defaults.object(forKey: virtualControlsEnabledKey) != nil {
            settings.virtualControlsEnabled = defaults.bool(forKey: virtualControlsEnabledKey)
        } else if defaults.object(forKey: legacyShowMouseButtonsKey) != nil {
            // 旧版关掉左右键按钮的用户，升级后保持「总开关关闭、回到固定左右键」。
            settings.virtualControlsEnabled = defaults.bool(forKey: legacyShowMouseButtonsKey)
        }
        if defaults.object(forKey: showVirtualJoystickKey) != nil {
            settings.showVirtualJoystick = defaults.bool(forKey: showVirtualJoystickKey)
        }
        if defaults.object(forKey: showVirtualKeysKey) != nil {
            settings.showVirtualKeys = defaults.bool(forKey: showVirtualKeysKey)
        }
        if defaults.object(forKey: showKeyboardFloatButtonKey) != nil {
            settings.showKeyboardFloatButton = defaults.bool(forKey: showKeyboardFloatButtonKey)
        }
        if defaults.object(forKey: lookOnDragButtonKey) != nil {
            settings.lookOnDragButton = defaults.bool(forKey: lookOnDragButtonKey)
        }
        if defaults.object(forKey: hardwarePointerEnabledKey) != nil {
            settings.hardwarePointerEnabled = defaults.bool(forKey: hardwarePointerEnabledKey)
        }
        if defaults.object(forKey: pointerSensitivityKey) != nil {
            settings.pointerSensitivity = defaults.double(forKey: pointerSensitivityKey)
        }
        if defaults.object(forKey: pointerAccelerationEnabledKey) != nil {
            settings.pointerAccelerationEnabled = defaults.bool(forKey: pointerAccelerationEnabledKey)
        }
        if defaults.object(forKey: hardwareVideoDisplayKey) != nil {
            settings.hardwareVideoDisplay = defaults.bool(forKey: hardwareVideoDisplayKey)
        }
        if defaults.object(forKey: remoteHideSystemChromeKey) != nil {
            settings.remoteHideSystemChrome = defaults.bool(forKey: remoteHideSystemChromeKey)
        }
        // 一次性迁移（c43097e 及更早保存的方案没有鼠标左右键）：首次加载时给所有
        // 方案（即使被改过名）补上左/右键按钮；之后不再自动补，用户在编辑器里
        // 删掉鼠标按钮就保持删掉。用独立标记而不是靠方案名判断——旧做法每轮启动
        // 都会给「默认…」方案重新补回鼠标按钮，用户根本删不掉。
        let mouseMigrationKey = "xlink.virtualMouseButtonsMigrated"
        let needsMouseMigration = defaults.object(forKey: mouseMigrationKey) == nil
        if let data = defaults.data(forKey: virtualProfilesKey),
           let decoded = try? JSONDecoder().decode([VirtualControlProfile].self, from: data),
           !decoded.isEmpty,
           needsMouseMigration {
            var migrated = false
            settings.virtualProfiles = decoded.map { original in
                var profile = original
                let arrowsStyle = profile.name.hasPrefix("方向键")
                if profile.ensureMouseButtons(defaultsStyle: arrowsStyle) {
                    migrated = true
                }
                return profile
            }
            if migrated, let encoded = try? JSONEncoder().encode(settings.virtualProfiles) {
                defaults.set(encoded, forKey: virtualProfilesKey)
            }
        }
        if needsMouseMigration {
            defaults.set(true, forKey: mouseMigrationKey)
        }
        if let id = defaults.string(forKey: activeVirtualProfileKey),
           settings.virtualProfiles.contains(where: { $0.id.uuidString == id }) {
            settings.activeVirtualProfileID = id
        } else if let first = settings.virtualProfiles.first {
            settings.activeVirtualProfileID = first.id.uuidString
        }
        return settings
    }

    /// Keep a stored slider value inside the range the UI offers. A value written
    /// by an older build that had a wider range must not make the slider itself
    /// render nonsense.
    private static func clamp(_ value: Double, lower: Double, upper: Double) -> Double {
        return min(max(value, lower), upper)
    }

    static func save(_ settings: AppSettings) {
        let defaults = UserDefaults.standard
        defaults.set(settings.host, forKey: hostKey)
        defaults.set(Int(settings.port), forKey: portKey)
        defaults.set(settings.rememberPassword, forKey: rememberKey)
        defaults.set(settings.twoFingerTapIsRightClick, forKey: twoFingerKey)
        defaults.set(settings.syncClipboardFromHost, forKey: syncClipboardKey)
        defaults.set(settings.remoteProtocol.rawValue, forKey: protocolKey)
        defaults.set(settings.displayScaling.rawValue, forKey: displayScalingKey)
        defaults.set(settings.mouseMode.rawValue, forKey: mouseModeKey)
        // Kept in sync with the old shared key so a downgrade to a build that
        // still reads `hud_touchpad` lands on the same behaviour instead of
        // silently reverting to absolute touch.
        defaults.set(settings.mouseMode == .trackpad, forKey: legacyTouchpadKey)
        defaults.set(settings.lookOnDrag, forKey: lookOnDragKey)
        defaults.set(settings.lookOnDragButton, forKey: lookOnDragButtonKey)
        defaults.set(settings.hardwarePointerEnabled, forKey: hardwarePointerEnabledKey)
        defaults.set(settings.pointerSensitivity, forKey: pointerSensitivityKey)
        defaults.set(settings.pointerAccelerationEnabled, forKey: pointerAccelerationEnabledKey)
        defaults.set(settings.hardwareVideoDisplay, forKey: hardwareVideoDisplayKey)
        defaults.set(settings.remoteHideSystemChrome, forKey: remoteHideSystemChromeKey)
        defaults.set(settings.lookSensitivity, forKey: lookSensitivityKey)
        defaults.set(settings.trackpadSensitivity, forKey: trackpadSensitivityKey)
        defaults.set(settings.pointerScale, forKey: pointerScaleKey)
        defaults.set(settings.darkPointer, forKey: darkPointerKey)
        defaults.set(settings.invertWheelScroll, forKey: invertWheelKey)
        defaults.set(settings.frameZoom, forKey: frameZoomKey)
        defaults.set(settings.qualityMode.rawValue, forKey: qualityModeKey)
        defaults.set(settings.virtualControlsEnabled, forKey: virtualControlsEnabledKey)
        // 写回旧 key，降级到旧版本时行为保持一致（旧版把它当「显示左右键按钮」）。
        defaults.set(settings.virtualControlsEnabled, forKey: legacyShowMouseButtonsKey)
        defaults.set(settings.showVirtualJoystick, forKey: showVirtualJoystickKey)
        defaults.set(settings.showVirtualKeys, forKey: showVirtualKeysKey)
        defaults.set(settings.showKeyboardFloatButton, forKey: showKeyboardFloatButtonKey)
        if let data = try? JSONEncoder().encode(settings.virtualProfiles) {
            defaults.set(data, forKey: virtualProfilesKey)
        }
        defaults.set(settings.activeVirtualProfileID, forKey: activeVirtualProfileKey)

        if settings.rememberPassword {
            savePassword(settings.password)
        } else {
            deletePassword()
        }
    }

    // MARK: Keychain

    /// Save (or replace) the stored password.
    ///
    /// Returns false on failure, but callers ignore the result on purpose: a
    /// device with a locked keychain should still be able to connect using the
    /// password the user just typed in this session.
    @discardableResult
    static func savePassword(_ password: String) -> Bool {
        guard !password.isEmpty else {
            deletePassword()
            return true
        }
        guard let data = password.data(using: .utf8) else { return false }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount
        ]
        // Delete-then-add instead of SecItemUpdate: it is one fewer branch, and
        // it also recovers from a half-written item left by an older build.
        SecItemDelete(query as CFDictionary)

        var insert = query
        insert[kSecValueData as String] = data
        // ThisDeviceOnly: the item never syncs to iCloud or migrates to a new
        // device with a restore, which is right for a machine password.
        insert[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let status = SecItemAdd(insert as CFDictionary, nil)
        return status == errSecSuccess
    }

    static func loadPassword() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func deletePassword() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount
        ]
        SecItemDelete(query as CFDictionary)
    }
}
