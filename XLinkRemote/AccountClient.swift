import Foundation

// MARK: - Account API models
//
// Field names follow the panel's HTTP API (qtun `internal/webui/accounts.go`,
// documented in ACCOUNT-TUNNELS-API.md and mirrored by the Android client). The
// panel is self-hosted and has changed shape between releases, so every parser
// below tolerates the alternate spellings instead of failing the whole list on
// one renamed key. A client that throws "无法解析服务器响应" because the server
// said `device_name` instead of `name` is indistinguishable, on the phone, from
// a broken network.

struct AccountUser {
    var id: String?
    var name: String?
    var role: String?

    var displayName: String {
        if let name, !name.isEmpty { return name }
        if let id, !id.isEmpty { return "用户 \(id)" }
        return "已登录"
    }
}

struct DeviceService {
    var name: String?
    var proto: String?
    var remotePort: UInt16?
    var serviceId: String?
    var gatewayReady: Bool?

    /// What the panel expects in the `service` field of /api/v1/connect.
    var key: String? {
        if let serviceId, !serviceId.isEmpty { return serviceId }
        if let name, !name.isEmpty { return name }
        if let proto, !proto.isEmpty { return proto }
        return nil
    }

    var label: String {
        if let name, !name.isEmpty { return name }
        if let proto, !proto.isEmpty { return proto.uppercased() }
        return "服务"
    }

    // Keep the host's desktop service selection automatic, matching Android's
    // HomeActivity.pickDesktopService(). Device lists can also contain www,
    // phone, rdp, ssh and other tunnels; the first entry is not necessarily
    // the screen-sharing endpoint.
    private static let desktopHints = ["qdsk", "xdesk", "xlink", "desk", "screen", "remote", "vnc", "桌面", "远程"]
    private static let otherHints = ["rdp", "ssh", "http", "https", "www", "web", "smb", "ftp", "mysql", "postgres", "redis", "mongo", "数据库", "网页"]

    var desktopScore: Int {
        let p = (proto ?? "").lowercased()
        let n = (name ?? "").lowercased()
        var score = 0
        if p == "qdsk" || Self.desktopHints.contains(where: { n.contains($0) }) { score += 3 }
        if Self.otherHints.contains(where: { n.contains($0) }) { score -= 3 }
        return score
    }

    var isDesktop: Bool { desktopScore > 0 }

    var detail: String {
        var parts: [String] = []
        if let proto, !proto.isEmpty { parts.append(proto.uppercased()) }
        if let remotePort { parts.append(":\(remotePort)") }
        return parts.joined(separator: " ")
    }
}

struct RemoteDevice {
    var id: String
    var name: String
    var online: Bool
    var services: [DeviceService]

    var displayName: String { name.isEmpty ? "设备 \(id.prefix(8))" : name }

    /// Highest-scoring desktop service; ties keep the panel's ordering.
    var desktopService: DeviceService? {
        guard var best = services.first else { return nil }
        var bestScore = best.desktopScore
        for candidate in services.dropFirst() {
            let score = candidate.desktopScore
            if score > bestScore { best = candidate; bestScore = score }
        }
        return best
    }
}

struct AccountTunnel {
    var deviceId: String?
    var name: String
    var proto: String?
    var remotePort: UInt16?
    var serviceId: String?
    var online: Bool
}

/// Ticket returned by /api/v1/connect or /api/v1/tickets. A direct target has
/// `host` + `remotePort`; a NATed target only has the QTGW gateway fields and
/// must be reached through XtunTunnel (ticket is single-use and short-lived).
struct ConnectTicket {
    var host: String?
    var remotePort: UInt16?
    var code: String?
    var serviceName: String?
    var gatewayHost: String?
    var gatewayPort: UInt16?
    var ticket: String?
    var certSha256: String?
}

/// Single-use P2P direct ticket from POST /api/v1/direct-tickets.
/// The VPS only signs it; the actual session runs over QUIC/UDP between this
/// device and the target PC, pinned to the server certificate fingerprint.
struct DirectTicket {
    var ticket: String
    var host: String
    var port: UInt16
    var certSha256: String
    var serviceName: String
    var expiresIn: Int?
}

// MARK: - Errors

enum AccountError: LocalizedError {
    case needLogin
    case message(String)
    case needServer
    case badServer
    case unauthorized
    case badCredentials(message: String)
    case noDevice
    case noService
    case noCode
    case noDirectRoute(service: String, gateway: String?)
    case http(status: Int, message: String)
    case network(String)
    case decoding(String)

    var errorDescription: String? {
        switch self {
        case .needLogin:
            return "请先登录账号"
        case let .message(text):
            return text
        case .needServer:
            return "请先填写面板地址"
        case .badServer:
            return "面板地址无效，示例：https://panel.example.com"
        case .unauthorized:
            return "登录已失效，请重新登录"
        case let .badCredentials(message):
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "用户名或口令不正确" : trimmed
        case .noDevice:
            return "账号下没有在线的设备"
        case .noService:
            return "该设备没有可连接的桌面服务"
        case .noCode:
            return "连接码必须是 6 位数字"
        case let .noDirectRoute(service, gateway):
            var text = "服务端没有返回「\(service)」的直连或一键穿透地址。请确认设备在线、网关已就绪后重试。"
            if let gateway, !gateway.isEmpty {
                text += "\n网关：\(gateway)：请检查该设备的穿透服务是否已开启。"
            }
            return text
        case let .http(status, message):
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "服务器返回 HTTP \(status)" : "\(trimmed)（HTTP \(status)）"
        case let .network(message):
            return "网络错误：\(message)"
        case let .decoding(message):
            return "无法解析服务器响应：\(message)"
        }
    }
}

// MARK: - Keychain / defaults storage

enum AccountKeychain {
    private static let service = "com.example.xlinkremote.account"

    static func set(_ value: String?, account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
        guard let value, !value.isEmpty,
              let data = value.data(using: .utf8) else { return }
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }

    static func get(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

// MARK: - Client

/// Minimal async client for the account/device/connect endpoints.
///
/// Only what the pre-connect shell needs is implemented: sign in, refresh,
/// sign out, list devices, list tunnels, request a connect ticket. Screen
/// streaming itself still goes through QDSKConnection, so this type never
/// touches the session.
struct AccountClient {

    private let base: URL
    private var accessToken: String?
    private var refreshToken: String?

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 25
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    init(server: URL, accessToken: String? = nil, refreshToken: String? = nil) {
        self.base = server
        self.accessToken = accessToken
        self.refreshToken = refreshToken
    }

    var serverURL: URL { base }
    var currentAccessToken: String? { accessToken }
    var currentRefreshToken: String? { refreshToken }
    /// Called on the thread doing the refresh as soon as a rotation succeeds.
    /// Persisting here keeps the newly issued token pair from being lost if the
    /// app is killed (or the surrounding call fails) before the owner writes
    /// its copy back — losing a rotated refresh token would leave only the
    /// revoked one, and replaying that trips the server's reuse protection.
    var onTokensRotated: ((String?, String?) -> Void)?

    /// `URL.appendingPathComponent` percent-encodes the slashes in "/api/v1/x"
    /// on some Foundation versions, so the path is joined by hand.
    private func url(for path: String) -> URL {
        var root = base.absoluteString
        while root.hasSuffix("/") { root.removeLast() }
        let suffix = path.hasPrefix("/") ? path : "/" + path
        return URL(string: root + suffix) ?? base
    }

    // MARK: Server parsing

    /// Accepts what users actually paste: a bare host, an https URL with a path,
    /// or the panel's printed `http://host:8080/`.
    static func parseServer(_ raw: String) -> URL? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }

        var scheme = "https"
        for candidate in ["https://", "http://", "quic://", "udp://"] {
            if text.lowercased().hasPrefix(candidate) {
                scheme = candidate.hasPrefix("https") ? "https" : "http"
                text = String(text.dropFirst(candidate.count))
                break
            }
        }
        // Drop path/query: the API root is fixed, and a pasted "/ui" suffix
        // would otherwise turn every request into a 404.
        if let slash = text.firstIndex(where: { $0 == "/" || $0 == "?" }) {
            text = String(text[..<slash])
        }
        guard !text.isEmpty else { return nil }

        var host = text
        var port: Int?
        // Split on the last colon only when the leftover is a number: a
        // bracketless IPv6 literal has many colons and none of them is a port.
        if let colon = text.lastIndex(of: ":") {
            let maybePort = String(text[text.index(after: colon)...])
            let head = String(text[..<colon])
            if let value = Int(maybePort), value > 0, value <= 65535,
               !head.isEmpty, !head.contains(":") {
                host = head
                port = value
            }
        }
        guard !host.isEmpty else { return nil }

        var components = URLComponents()
        components.scheme = scheme
        components.host = host
        components.port = port ?? (scheme == "https" ? 443 : 8080)
        guard let url = components.url else { return nil }
        return url
    }

    // MARK: Auth

    mutating func login(username: String, password: String) async throws -> AccountUser? {
        // 服务端只认 `name`：安卓端发的同样是 name + device_name，
        // 发 `username` 会被当成空用户名直接 401。
        let body = ["name": username,
                    "password": password,
                    "device_name": "xlink-ios"]
        let (json, _) = try await send(
            path: "/api/v1/accounts/login",
            method: "POST",
            body: body,
            authorized: false,
            allowRefresh: false)
        guard let payload = AccountClient.dictionary(json) else {
            throw AccountError.decoding("登录响应不是对象")
        }
        let container = AccountClient.dictionary(payload["data"]) ?? payload
        guard let access = AccountClient.string(container["access_token"])
            ?? AccountClient.string(container["token"]) else {
            throw AccountError.decoding("登录响应里没有 access_token")
        }
        accessToken = access
        refreshToken = AccountClient.string(container["refresh_token"])
            ?? AccountClient.string(payload["refresh_token"])
        if let user = AccountClient.dictionary(container["user"])
            ?? AccountClient.dictionary(payload["user"]) {
            return AccountUser(
                id: AccountClient.string(user["id"]),
                name: AccountClient.string(user["name"])
                    ?? AccountClient.string(user["display_name"]),
                role: AccountClient.string(user["role"]))
        }
        return nil
    }

    mutating func refresh() async throws {
        guard let token = refreshToken, !token.isEmpty else {
            throw AccountError.unauthorized
        }
        let json: Any
        do {
            let result = try await send(
                path: "/api/v1/accounts/refresh",
                method: "POST",
                body: ["refresh_token": token],
                authorized: false,
                allowRefresh: false)
            json = result.0
        } catch AccountError.badCredentials {
            // The refresh endpoint answers 401 when the token is expired,
            // already rotated, or flagged as reused. None of those recover by
            // retrying — surface it as "session expired" so callers sign out
            // to the login screen instead of showing a raw server message.
            throw AccountError.unauthorized
        }
        guard let payload = AccountClient.dictionary(json) else {
            throw AccountError.decoding("刷新响应不是对象")
        }
        let container = AccountClient.dictionary(payload["data"]) ?? payload
        guard let access = AccountClient.string(container["access_token"])
            ?? AccountClient.string(container["token"]) else {
            throw AccountError.unauthorized
        }
        accessToken = access
        if let next = AccountClient.string(container["refresh_token"]) {
            refreshToken = next
        }
        onTokensRotated?(accessToken, refreshToken)
    }

    mutating func logout() async throws {
        // A failed logout is not worth blocking the UI over: the local tokens
        // are cleared either way, and a server that is down cannot revoke them
        // from here anyway.
        _ = try? await send(path: "/api/v1/accounts/logout",
                            method: "POST",
                            body: nil,
                            authorized: true,
                            allowRefresh: false)
    }

    // MARK: Directory

    mutating func devices() async throws -> [RemoteDevice] {
        let (json, _) = try await send(path: "/api/v1/devices",
                                       method: "GET",
                                       body: nil,
                                       authorized: true,
                                       allowRefresh: true)
        let list = AccountClient.array(json)
            ?? AccountClient.array(AccountClient.dictionary(json)?["devices"])
            ?? AccountClient.array(AccountClient.dictionary(json)?["data"])
        guard let raw = list else { throw AccountError.decoding("设备列表不是数组") }
        return raw.compactMap { item -> RemoteDevice? in
            guard let dict = AccountClient.dictionary(item) else { return nil }
            let id = AccountClient.string(dict["id"])
                ?? AccountClient.string(dict["device_id"])
                ?? AccountClient.string(dict["deviceId"])
            guard let id, !id.isEmpty else { return nil }
            let name = AccountClient.string(dict["name"])
                ?? AccountClient.string(dict["device_name"])
                ?? AccountClient.string(dict["hostname"])
                ?? ""
            let online = AccountClient.bool(dict["online"])
                ?? (AccountClient.string(dict["status"])?.lowercased() == "online")
            let services = (AccountClient.array(dict["services"]) ?? []).compactMap { entry -> DeviceService? in
                guard let s = AccountClient.dictionary(entry) else { return nil }
                return DeviceService(
                    name: AccountClient.string(s["name"])
                        ?? AccountClient.string(s["service_name"]),
                    proto: AccountClient.string(s["proto"])
                        ?? AccountClient.string(s["protocol"]),
                    remotePort: AccountClient.port(s["remote_port"])
                        ?? AccountClient.port(s["remotePort"]),
                    serviceId: AccountClient.string(s["service_id"])
                        ?? AccountClient.string(s["id"]),
                    gatewayReady: AccountClient.bool(s["gateway_ready"]))
            }
            return RemoteDevice(id: id, name: name, online: online, services: services)
        }
    }

    mutating func tunnels() async throws -> [AccountTunnel] {
        // Tunnels are an account-level flat list; a panel that has not been
        // updated yet answers 404, which is not an error the user can act on.
        let (json, _) = try await send(path: "/api/v1/tunnels",
                                       method: "GET",
                                       body: nil,
                                       authorized: true,
                                       allowRefresh: true)
        let list = AccountClient.array(json)
            ?? AccountClient.array(AccountClient.dictionary(json)?["tunnels"])
            ?? AccountClient.array(AccountClient.dictionary(json)?["data"])
        guard let raw = list else { return [] }
        return raw.compactMap { item -> AccountTunnel? in
            guard let dict = AccountClient.dictionary(item) else { return nil }
            let name = AccountClient.string(dict["name"]) ?? ""
            guard !name.isEmpty else { return nil }
            return AccountTunnel(
                deviceId: AccountClient.string(dict["device_id"]),
                name: name,
                proto: AccountClient.string(dict["proto"]),
                remotePort: AccountClient.port(dict["remote_port"]),
                serviceId: AccountClient.string(dict["service_id"]),
                online: AccountClient.bool(dict["online"]) ?? false)
        }
    }

    // MARK: Connect

    mutating func connect(deviceId: String, serviceKey: String?) async throws -> ConnectTicket {
        var body: [String: Any] = ["device_id": deviceId]
        if let serviceKey, !serviceKey.isEmpty {
            // Current panel handlers decode service_id (name or numeric id).
            body["service_id"] = serviceKey
        }
        let (json, _) = try await send(path: "/api/v1/connect",
                                       method: "POST",
                                       body: body,
                                       authorized: true,
                                       allowRefresh: true)
        guard let payload = AccountClient.dictionary(json) else {
            throw AccountError.decoding("连接响应不是对象")
        }
        let container = AccountClient.dictionary(payload["tunnel"])
            ?? AccountClient.dictionary(payload["data"])
            ?? payload
        return ConnectTicket(
            host: AccountClient.string(container["host"])
                ?? AccountClient.string(container["hostname"])
                ?? AccountClient.string(container["ip"])
                ?? AccountClient.string(payload["host"]),
            remotePort: AccountClient.port(container["remote_port"])
                ?? AccountClient.port(container["remotePort"])
                ?? AccountClient.port(container["local_port"])
                ?? AccountClient.port(payload["remote_port"]),
            code: AccountClient.string(container["code"])
                ?? AccountClient.string(container["access_code"])
                ?? AccountClient.string(payload["code"]),
            serviceName: AccountClient.string(container["serviceName"])
                ?? AccountClient.string(container["service_name"])
                ?? AccountClient.string(container["name"]),
            gatewayHost: AccountClient.string(container["gateway_host"])
                ?? AccountClient.string(payload["gateway_host"]),
            gatewayPort: AccountClient.port(container["gateway_port"])
                ?? AccountClient.port(payload["port"]),
            ticket: AccountClient.string(container["ticket"]) ?? AccountClient.string(payload["ticket"]),
            certSha256: AccountClient.string(container["cert_sha256"]) ?? AccountClient.string(payload["cert_sha256"]))
    }

    /// Sign a fresh single-use QTGW ticket. This is deliberately separate from
    /// /connect: the gateway ticket is per TCP connection and expires quickly,
    /// so XtunTunnel asks for a new one for every local socket it relays.
    mutating func gatewayTicket(deviceId: String, serviceName: String) async throws -> ConnectTicket {
        let (json, _) = try await send(path: "/api/v1/tickets",
                                       method: "POST",
                                       body: ["device_id": deviceId, "service": serviceName],
                                       authorized: true,
                                       allowRefresh: true)
        guard let payload = AccountClient.dictionary(json) else {
            throw AccountError.decoding("签票响应不是对象")
        }
        let container = AccountClient.dictionary(payload["data"]) ?? AccountClient.dictionary(payload["tunnel"]) ?? payload
        guard let ticket = AccountClient.string(container["ticket"]) ?? AccountClient.string(payload["ticket"]) else {
            throw AccountError.message("服务端没有返回穿透票据，请确认该设备的网关服务已就绪")
        }
        return ConnectTicket(
            host: nil, remotePort: nil, code: nil, serviceName: serviceName,
            gatewayHost: AccountClient.string(container["gateway_host"]) ?? AccountClient.string(payload["gateway_host"]),
            gatewayPort: AccountClient.port(container["gateway_port"]) ?? AccountClient.port(payload["gateway_port"]),
            ticket: ticket,
            certSha256: AccountClient.string(container["cert_sha256"]) ?? AccountClient.string(payload["cert_sha256"]))
    }

    /// Sign a single-use P2P direct ticket. Best effort: the panel answers 404
    /// on older servers and 503 while direct mode is disabled; callers treat
    /// any failure as "direct unavailable" and stay on the QTGW relay.
    mutating func directTicket(deviceId: String, serviceName: String) async throws -> DirectTicket {
        let (json, _) = try await send(path: "/api/v1/direct-tickets",
                                       method: "POST",
                                       body: ["device_id": deviceId, "service": serviceName],
                                       authorized: true,
                                       allowRefresh: true)
        guard let payload = AccountClient.dictionary(json) else {
            throw AccountError.decoding("直连签票响应不是对象")
        }
        let container = AccountClient.dictionary(payload["data"]) ?? payload
        guard let ticket = AccountClient.string(container["ticket"]),
              !ticket.isEmpty else {
            throw AccountError.message("服务端没有返回直连票据")
        }
        guard let fingerprint = AccountClient.string(container["cert_sha256"]),
              !fingerprint.isEmpty else {
            throw AccountError.message("直连签票缺少证书指纹")
        }
        guard let portNumber = AccountClient.port(container["direct_port"]),
              let port = UInt16(exactly: portNumber) else {
            throw AccountError.message("直连签票缺少有效端口")
        }
        // 服务端在通配监听且没有回退主机时会把 direct_host 留空：用 API 主机兜底。
        var host = AccountClient.string(container["direct_host"]) ?? ""
        if host.isEmpty { host = base.host ?? "" }
        guard !host.isEmpty else {
            throw AccountError.message("直连签票缺少主机名")
        }
        let expires = AccountClient.port(container["expires_in"]).map { Int($0) }
        return DirectTicket(ticket: ticket,
                            host: host,
                            port: port,
                            certSha256: fingerprint,
                            serviceName: serviceName,
                            expiresIn: expires)
    }

    // MARK: Transport

    // MARK: Virtual control profiles cloud sync (server v6 /api/v1/profiles)

    /// GET the account's virtual-control profile snapshot. An account that
    /// never synced answers `{data:"",revision:0}` — not an error.
    mutating func cloudProfiles() async throws -> CloudProfileSnapshot {
        let (json, _) = try await send(path: "/api/v1/profiles",
                                       method: "GET",
                                       body: nil,
                                       authorized: true,
                                       allowRefresh: true)
        return try Self.profileSnapshot(from: json)
    }

    /// PUT the profile snapshot with optimistic concurrency (`base_revision`).
    /// A stale base is answered 409 by the panel and surfaces as
    /// `AccountError.http(409,…)`; AccountModel turns that into
    /// `ProfileSyncError.conflict` with the current server snapshot.
    mutating func putCloudProfiles(data: String, baseRevision: Int) async throws -> CloudProfileSnapshot {
        let (json, _) = try await send(path: "/api/v1/profiles",
                                       method: "PUT",
                                       body: ["data": data, "base_revision": baseRevision],
                                       authorized: true,
                                       allowRefresh: true)
        return try Self.profileSnapshot(from: json)
    }

    private static func profileSnapshot(from json: Any) throws -> CloudProfileSnapshot {
        guard let dict = dictionary(json) else {
            throw AccountError.decoding("方案同步响应不是对象")
        }
        let revision = (dict["revision"] as? NSNumber)?.intValue ?? 0
        return CloudProfileSnapshot(data: string(dict["data"]) ?? "",
                                    revision: max(0, revision),
                                    updatedAt: string(dict["updated_at"]) ?? "")
    }

    private mutating func send(
        path: String,
        method: String,
        body: [String: Any]?,
        authorized: Bool,
        allowRefresh: Bool
    ) async throws -> (Any, Int) {
        let data = try await rawSend(path: path,
                                     method: method,
                                     body: body,
                                     authorized: authorized,
                                     allowRefresh: allowRefresh)
        guard !data.isEmpty else { return ([:], 200) }
        guard let json = try? JSONSerialization.jsonObject(with: data) else {
            // A successful call with a non-JSON body (a proxy login page, an
            // empty 204) is not a transport failure; callers that need a shape
            // will complain themselves.
            return ([:], 200)
        }
        return (json, 200)
    }

    private mutating func rawSend(
        path: String,
        method: String,
        body: [String: Any]?,
        authorized: Bool,
        allowRefresh: Bool
    ) async throws -> Data {
        var request = URLRequest(url: url(for: path))
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        }
        if authorized, let token = accessToken, !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await Self.session.data(for: request)
        } catch {
            throw AccountError.network(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else {
            throw AccountError.network("没有收到 HTTP 响应")
        }

        if http.statusCode == 401 {
            if allowRefresh, authorized, refreshToken != nil {
                try await refresh()
                return try await rawSend(path: path,
                                         method: method,
                                         body: body,
                                         authorized: authorized,
                                         allowRefresh: false)
            }
            // 只有「带着会话凭证被拒」才算登录失效。登录请求本身不带凭证，
            // 它的 401 是凭据被拒：透出服务端 error 原文，没有就让 badCredentials 兜底。
            guard authorized else {
                throw AccountError.badCredentials(message: Self.serverMessage(from: data))
            }
            throw AccountError.unauthorized
        }
        guard (200..<300).contains(http.statusCode) else {
            throw AccountError.http(status: http.statusCode,
                                    message: Self.serverMessage(from: data))
        }
        return data
    }

    private static func serverMessage(from data: Data) -> String {
        guard let json = try? JSONSerialization.jsonObject(with: data),
              let dict = dictionary(json) else {
            return String(data: data, encoding: .utf8) ?? ""
        }
        return string(dict["error"])
            ?? string(dict["message"])
            ?? string(dict["detail"])
            ?? ""
    }

    // MARK: Typed JSON access
    //
    // The panel's responses are hand-rolled on the server side, so `true` may
    // arrive as 1, an id may arrive as a number or a string. These helpers
    // coerce instead of asserting, which keeps one odd field from emptying a
    // whole list.

    static func dictionary(_ any: Any?) -> [String: Any]? {
        any as? [String: Any]
    }

    static func array(_ any: Any?) -> [Any]? {
        any as? [Any]
    }

    static func string(_ any: Any?) -> String? {
        if let text = any as? String {
            return text.isEmpty ? nil : text
        }
        if let number = any as? NSNumber {
            return number.stringValue
        }
        return nil
    }

    static func port(_ any: Any?) -> UInt16? {
        let value: Int?
        if let number = any as? NSNumber {
            value = number.intValue
        } else if let text = any as? String {
            value = Int(text)
        } else {
            value = nil
        }
        guard let value, value > 0, value <= 65535 else { return nil }
        return UInt16(value)
    }

    static func bool(_ any: Any?) -> Bool? {
        if let flag = any as? Bool { return flag }
        if let number = any as? NSNumber { return number.boolValue }
        if let text = any as? String {
            switch text.lowercased() {
            case "true", "1", "yes", "online": return true
            case "false", "0", "no", "offline": return false
            default: return nil
            }
        }
        return nil
    }
}
