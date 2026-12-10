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
    /// True when a finger moves a cursor instead of clicking where it lands.
    ///
    /// The same switch the Android client has (触控板模式, SharedPreferences
    /// `hud_touchpad`, default off): off = absolute touch, on = trackpad. It
    /// lives with the other preferences rather than in the connection because it
    /// belongs to the person, not to the session, and must outlive a reconnect.
    var touchpadMode: Bool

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
                           touchpadMode: false)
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
    /// Deliberately the SAME key name the Android client uses for the same
    /// switch, so the two clients name one concept one way.
    private static let touchpadModeKey = "hud_touchpad"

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
        // `false` (absolute touch) is the default, which is exactly what
        // `bool(forKey:)` reports for an absent key, so no marker trick is
        // needed here; the object check is kept so "never set" and "set to off"
        // stay distinguishable if the default ever changes.
        if defaults.object(forKey: touchpadModeKey) != nil {
            settings.touchpadMode = defaults.bool(forKey: touchpadModeKey)
        }
        return settings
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
        defaults.set(settings.touchpadMode, forKey: touchpadModeKey)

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
