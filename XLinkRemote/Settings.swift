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
    /// Preferred behaviour for a two-finger tap. Kept as a stored property rather
    /// than a global so it survives app restarts with the rest of the settings.
    var twoFingerTapIsRightClick: Bool
    /// Whether text the host puts on the remote clipboard is copied into the
    /// local `UIPasteboard`. Defaults to on because that is the behaviour every
    /// remote desktop client has, but it is genuinely surprising to some users
    /// (it silently replaces whatever they had copied), so it is switchable.
    var syncClipboardFromHost: Bool

    static let defaultHost = ""
    static let defaultPort: UInt16 = 5900

    static func makeDefault() -> AppSettings {
        return AppSettings(host: defaultHost,
                           port: defaultPort,
                           password: "",
                           rememberPassword: false,
                           twoFingerTapIsRightClick: true,
                           syncClipboardFromHost: true)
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
        return settings
    }

    static func save(_ settings: AppSettings) {
        let defaults = UserDefaults.standard
        defaults.set(settings.host, forKey: hostKey)
        defaults.set(Int(settings.port), forKey: portKey)
        defaults.set(settings.rememberPassword, forKey: rememberKey)
        defaults.set(settings.twoFingerTapIsRightClick, forKey: twoFingerKey)
        defaults.set(settings.syncClipboardFromHost, forKey: syncClipboardKey)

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
