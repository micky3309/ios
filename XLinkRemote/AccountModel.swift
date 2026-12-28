import Foundation

/// Parameters for the client-side QTGW relay. The account token never reaches
/// this layer: XtunTunnel asks AccountModel for a fresh short-lived ticket.
struct XtunRoute: Equatable {
    let deviceId: String
    let serviceName: String
    let gatewayHost: String
    let gatewayPort: UInt16
    let certSha256: String
}

/// P2P direct route for the embedded Go kernel. Carries a single-use ticket
/// (never logged or persisted) plus the server fingerprint to pin.
struct DirectRoute: Equatable {
    let serverHost: String
    let serverPort: UInt16
    let serverFP: String
    let ticket: String
    let serviceId: UInt32
    let serviceName: String
    let deviceId: String
}

/// A concrete connection the shell has resolved and wants ContentView to start:
/// either a direct host/port or a local loopback port served by XtunTunnel.
struct DirectConnectRequest: Equatable {
    let host: String
    let port: UInt16
    let code: String
    /// Where the values came from, for the log line and the connected banner.
    let origin: String
    /// Non-nil when the target is reachable only through an XTun gateway.
    let tunnel: XtunRoute?
    /// Non-nil when the panel signed a direct ticket; the shell tries P2P first
    /// and falls back to `tunnel` when the kernel reports failure or timeout.
    var direct: DirectRoute? = nil
}

/// Account state for the pre-connect shell: who is signed in, what devices the
/// panel knows about, and turning a tap or a typed code into a connect request.
///
/// Deliberately separate from ContentView: ContentView owns one live session,
/// while this model may be signed in with devices listed and never connect at
/// all. Keeping the two apart is also what lets the pages be previewed without
/// a network.
@MainActor
final class AccountModel: ObservableObject {

    enum Phase: Equatable {
        case signedOut
        case signingIn
        case signedIn
    }

    @Published private(set) var phase: Phase = .signedOut
    @Published private(set) var user: AccountUser?
    @Published private(set) var serverText: String = ""
    @Published private(set) var devices: [RemoteDevice] = []
    @Published private(set) var tunnels: [AccountTunnel] = []
    @Published private(set) var isLoadingDirectory = false
    @Published private(set) var directoryError: String?
    @Published private(set) var lastLoaded: Date?

    private var client: AccountClient?

    // 所有会读写 client / 触发 refresh 的账号操作共用一把异步互斥锁。
    // 之前每个调用各自拷贝一份 client 并发跑：两份副本都带着同一个 refresh
    // token，401 时各自去 refresh —— 先到的把旧 token 轮换掉，后到的拿旧
    // token 再刷就被服务端判定为「复用泄露」，该账号的全部会话一起被吊销。
    // 结果是设备页只剩一句「refresh token 无效」，iPad、面板等所有登录态全掉。
    // 串行化之后同一时刻只有一个请求能刷新，其余请求排到它后面用新令牌。
    private var accountBusy = false
    private var accountWaiters: [CheckedContinuation<Void, Never>] = []

    private func acquireAccount() async {
        if !accountBusy {
            accountBusy = true
            return
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            accountWaiters.append(continuation)
        }
    }

    private func releaseAccount() {
        if accountWaiters.isEmpty {
            accountBusy = false
            return
        }
        // Ownership passes straight to the next waiter: accountBusy stays true.
        let next = accountWaiters.removeFirst()
        next.resume()
    }

    /// Attach the persistence hook so a token rotation lands in the Keychain
    /// immediately, even if the surrounding call is interrupted afterwards.
    private func bind(_ value: AccountClient) -> AccountClient {
        var bound = value
        bound.onTokensRotated = { access, refresh in
            AccountKeychain.set(access, account: SecretAccount.access)
            AccountKeychain.set(refresh, account: SecretAccount.refresh)
        }
        return bound
    }

    private enum DefaultsKey {
        static let server = "xlink.account.server"
        static let userName = "xlink.account.username"
        static let displayName = "xlink.account.displayname"
        static let userRole = "xlink.account.role"
        static let userID = "xlink.account.userid"
    }

    private enum SecretAccount {
        static let access = "access"
        static let refresh = "refresh"
    }

    init() {
        restore()
    }

    var isSignedIn: Bool { phase == .signedIn }
    var isSigningIn: Bool { phase == .signingIn }

    /// Devices the user can actually act on: online, with at least one service.
    var connectableDevices: [RemoteDevice] {
        devices.filter { $0.online && !$0.services.isEmpty }
    }

    var onlineCount: Int { devices.filter(\.online).count }

    // MARK: Restore

    private func restore() {
        let defaults = UserDefaults.standard
        serverText = defaults.string(forKey: DefaultsKey.server) ?? ""
        guard let server = AccountClient.parseServer(serverText),
              let access = AccountKeychain.get(account: SecretAccount.access) else {
            phase = .signedOut
            return
        }
        let refresh = AccountKeychain.get(account: SecretAccount.refresh)
        client = bind(AccountClient(server: server, accessToken: access, refreshToken: refresh))
        user = AccountUser(
            id: defaults.string(forKey: DefaultsKey.userID),
            name: defaults.string(forKey: DefaultsKey.displayName)
                ?? defaults.string(forKey: DefaultsKey.userName),
            role: defaults.string(forKey: DefaultsKey.userRole))
        phase = .signedIn
        Task { await refreshDirectory() }
    }

    // MARK: Sign in / out

    func signIn(server rawServer: String, userName: String, password: String) async throws {
        let trimmedServer = rawServer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedServer.isEmpty else { throw AccountError.needServer }
        guard let server = AccountClient.parseServer(trimmedServer) else {
            throw AccountError.badServer
        }
        let name = userName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            throw AccountError.message("请填写用户名")
        }

        await acquireAccount()
        defer { releaseAccount() }
        phase = .signingIn
        do {
            var fresh = bind(AccountClient(server: server))
            let signedIn = try await fresh.login(username: name, password: password)
            client = fresh
            user = signedIn
            serverText = trimmedServer
            persist(server: trimmedServer, userName: name, user: signedIn, client: fresh)
            phase = .signedIn
        } catch {
            phase = .signedOut
            throw error
        }
        await refreshDirectoryLocked()
    }

    func signOut() async {
        await acquireAccount()
        defer { releaseAccount() }
        // `logout()` is mutating, and a mutating async call cannot go through an
        // actor-isolated property: the await would suspend with `self` half
        // mutated. A local copy is the way out. The tokens it clears belong to a
        // client that is dropped a few lines below anyway.
        var local = client
        try? await local?.logout()
        signOutLocked()
    }

    /// Clear the stored session. Callers must already hold the account lock
    /// (or be in the middle of a locked operation).
    private func signOutLocked() {
        AccountKeychain.set(nil, account: SecretAccount.access)
        AccountKeychain.set(nil, account: SecretAccount.refresh)
        let defaults = UserDefaults.standard
        [DefaultsKey.userName, DefaultsKey.displayName, DefaultsKey.userRole,
         DefaultsKey.userID].forEach { defaults.removeObject(forKey: $0) }
        // The panel address survives on purpose: signing out is not "forget my
        // server", and retyping a URL on a phone keyboard is the worst part of
        // returning to an app.
        client = nil
        user = nil
        devices = []
        tunnels = []
        directoryError = nil
        lastLoaded = nil
        phase = .signedOut
    }

    private func persist(server: String,
                         userName: String,
                         user: AccountUser?,
                         client: AccountClient) {
        let defaults = UserDefaults.standard
        defaults.set(server, forKey: DefaultsKey.server)
        defaults.set(userName, forKey: DefaultsKey.userName)
        if let user {
            if let name = user.name { defaults.set(name, forKey: DefaultsKey.displayName) }
            if let role = user.role { defaults.set(role, forKey: DefaultsKey.userRole) }
            if let id = user.id { defaults.set(id, forKey: DefaultsKey.userID) }
        }
        AccountKeychain.set(client.currentAccessToken, account: SecretAccount.access)
        AccountKeychain.set(client.currentRefreshToken, account: SecretAccount.refresh)
    }

    /// Persist tokens after a request that may have refreshed them.
    private func persistTokens() {
        guard let client else { return }
        AccountKeychain.set(client.currentAccessToken, account: SecretAccount.access)
        AccountKeychain.set(client.currentRefreshToken, account: SecretAccount.refresh)
    }

    // MARK: Directory

    func refreshDirectory() async {
        await acquireAccount()
        defer { releaseAccount() }
        await refreshDirectoryLocked()
    }

    private func refreshDirectoryLocked() async {
        guard var client else { return }
        isLoadingDirectory = true
        directoryError = nil
        defer { isLoadingDirectory = false }
        do {
            let list = try await client.devices()
            let channels = (try? await client.tunnels()) ?? []
            self.client = client
            persistTokens()
            devices = list.sorted { lhs, rhs in
                if lhs.online != rhs.online { return lhs.online }
                return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
            }
            tunnels = channels
            lastLoaded = Date()
        } catch AccountError.unauthorized {
            // Refresh is dead (expired / rotated / rejected): drop the session
            // and return to the login screen rather than showing an empty list.
            signOutLocked()
            directoryError = AccountError.unauthorized.errorDescription
        } catch {
            self.client = client
            persistTokens()
            directoryError = (error as? LocalizedError)?.errorDescription
                ?? error.localizedDescription
        }
    }

    // MARK: Resolving a connection

    // MARK: 虚拟按键方案云同步（server v6 /api/v1/profiles）

    /// 读取账号级虚拟按键方案快照（与账号操作共用异步互斥锁，避免并发刷新 token）。
    func fetchCloudProfiles() async throws -> CloudProfileSnapshot {
        await acquireAccount()
        defer { releaseAccount() }
        guard isSignedIn, var client else { throw AccountError.needLogin }
        let snap = try await client.cloudProfiles()
        self.client = client
        persistTokens()
        return snap
    }

    /// 乐观并发写入方案快照；base 过期（409）时取回云端当前快照并抛
    /// `ProfileSyncError.conflict`，由 ProfileSync 决定让用户采用哪一份。
    func putCloudProfiles(data: String, baseRevision: Int) async throws -> CloudProfileSnapshot {
        await acquireAccount()
        defer { releaseAccount() }
        guard isSignedIn, var client else { throw AccountError.needLogin }
        do {
            let snap = try await client.putCloudProfiles(data: data, baseRevision: baseRevision)
            self.client = client
            persistTokens()
            return snap
        } catch AccountError.http(let status, _) where status == 409 {
            self.client = client
            persistTokens()
            let current = try await client.cloudProfiles()
            self.client = client
            persistTokens()
            throw ProfileSyncError.conflict(current)
        }
    }

    /// Resolve an account device tap.  The panel's /connect response only
    /// carries a short-lived code and directory data; the NAT traversal data
    /// plane lives behind /tickets, exactly as in the Android one-click flow.
    ///
    /// The account lock is already held by the caller (`connect(device:…)` /
    /// `connect(typedCode:)`); every helper used here must be a locked variant.
    private func resolve(device: RemoteDevice,
                         service: DeviceService,
                         typedCode: String) async throws -> DirectConnectRequest {
        guard isSignedIn, var client else { throw AccountError.needLogin }
        let connection = try await client.connect(deviceId: device.id, serviceKey: service.key)
        self.client = client
        persistTokens()
        let code = try resolveCode(typed: typedCode, from: connection)

        // Current panels return gateway metadata only from /tickets.  The
        // ticket signed here is a probe for that metadata and is deliberately
        // discarded: XtunTunnel signs a fresh single-use ticket per local TCP
        // connection.  Prefer the relay even when a public host is listed so
        // account connections also work behind CGNAT.
        let serviceName = service.name ?? connection.serviceName ?? ""
        guard !serviceName.isEmpty else {
            throw AccountError.noDirectRoute(service: service.label, gateway: connection.gatewayHost)
        }
        do {
            let probe = try await gatewayTicketLocked(client: &client,
                                                     deviceId: device.id,
                                                     serviceName: serviceName)
            guard let gatewayHost = probe.gatewayHost, !gatewayHost.isEmpty,
                  let gatewayPort = probe.gatewayPort, gatewayPort > 0 else {
                throw AccountError.noDirectRoute(service: service.label, gateway: probe.gatewayHost)
            }
            // An empty pin is allowed here only for gateways that do not pin;
            // XtunTunnel currently requires a pin, so surface a clear error.
            let cert = probe.certSha256 ?? connection.certSha256 ?? ""
            guard !cert.isEmpty else {
                throw AccountError.noDirectRoute(service: service.label, gateway: gatewayHost)
            }
            // Best-effort P2P ticket (dual track with the relay probe above).
            // Any failure here just means "no direct attempt": XtunTunnel still
            // has the gateway route.
            var direct: DirectRoute?
            if let serviceID = service.serviceId.flatMap({ UInt32($0) }), serviceID > 0 {
                direct = await directRouteLocked(client: &client,
                                                 deviceId: device.id,
                                                 serviceName: serviceName,
                                                 serviceId: serviceID)
            }
            return DirectConnectRequest(
                host: "127.0.0.1", port: 0, code: code,
                origin: "\(device.displayName) · \(service.label) · 一键穿透",
                tunnel: XtunRoute(deviceId: device.id, serviceName: serviceName,
                                  gatewayHost: gatewayHost, gatewayPort: gatewayPort,
                                  certSha256: cert),
                direct: direct)
        } catch AccountError.unauthorized {
            throw AccountError.unauthorized
        } catch {
            // Compatibility with older panels that advertised a directly
            // reachable public host/port on /connect instead of a gateway.
            if let host = connection.host, !host.isEmpty,
               let port = connection.remotePort, port > 0 {
                return DirectConnectRequest(
                    host: host, port: port, code: code,
                    origin: "\(device.displayName) · \(service.label) · 直连", tunnel: nil)
            }
            throw error
        }
    }

    /// Fresh single-use gateway ticket for one relayed TCP connection. Called by
    /// XtunTunnel on a background task; AccountModel is main-actor isolated so
    /// token refresh/persistence stays atomic with directory requests.
    func gatewayTicket(deviceId: String, serviceName: String) async throws -> ConnectTicket {
        await acquireAccount()
        defer { releaseAccount() }
        guard isSignedIn, var client else { throw AccountError.needLogin }
        return try await gatewayTicketLocked(client: &client, deviceId: deviceId, serviceName: serviceName)
    }

    private func gatewayTicketLocked(client: inout AccountClient,
                                     deviceId: String,
                                     serviceName: String) async throws -> ConnectTicket {
        do {
            let ticket = try await client.gatewayTicket(deviceId: deviceId, serviceName: serviceName)
            self.client = client
            persistTokens()
            return ticket
        } catch AccountError.unauthorized {
            self.client = client
            persistTokens()
            signOutLocked()
            throw AccountError.unauthorized
        } catch {
            self.client = client
            persistTokens()
            throw error
        }
    }

    /// Best-effort single-use direct (P2P) ticket. Returns nil on older panels
    /// (404), when direct mode is off (503), or when the target PC is offline
    /// (409): the caller then keeps using the QTGW relay only. The ticket is
    /// short-lived and never persisted or logged.
    private func directRouteLocked(client: inout AccountClient,
                                   deviceId: String,
                                   serviceName: String,
                                   serviceId: UInt32) async -> DirectRoute? {
        do {
            let ticket = try await client.directTicket(deviceId: deviceId, serviceName: serviceName)
            self.client = client
            persistTokens()
            return DirectRoute(serverHost: ticket.host,
                               serverPort: ticket.port,
                               serverFP: ticket.certSha256,
                               ticket: ticket.ticket,
                               serviceId: serviceId,
                               serviceName: serviceName,
                               deviceId: deviceId)
        } catch AccountError.unauthorized {
            self.client = client
            persistTokens()
            signOutLocked()
            return nil
        } catch {
            self.client = client
            persistTokens()
            return nil
        }
    }

    /// Typed digits win over the panel's code (matching the Android client): a
    /// user who has the screen in front of them is the better source of truth
    /// than a cached ticket.
    private func resolveCode(typed: String, from ticket: ConnectTicket) throws -> String {
        let digits = typed.filter(\.isNumber)
        if !digits.isEmpty {
            guard digits.count == 6 else { throw AccountError.noCode }
            return digits
        }
        if let code = ticket.code?.filter(\.isNumber), code.count == 6 {
            return code
        }
        throw AccountError.noCode
    }

    /// Tap on a device row.
    func connect(device: RemoteDevice, service: DeviceService) async throws -> DirectConnectRequest {
        await acquireAccount()
        defer { releaseAccount() }
        return try await resolve(device: device, service: service, typedCode: "")
    }

    /// 「授权码」 mode: the user typed the 6 digits shown on the desk. The code is
    /// carried to a device through the account, so this needs a signed-in
    /// session; the code itself is sent as the connection code, not the panel
    /// code, unless the panel had one and the field was left empty.
    func connect(typedCode: String) async throws -> DirectConnectRequest {
        await acquireAccount()
        defer { releaseAccount() }
        guard isSignedIn else { throw AccountError.needLogin }
        let digits = typedCode.filter(\.isNumber)
        guard digits.count == 6 else { throw AccountError.noCode }
        if connectableDevices.isEmpty {
            await refreshDirectoryLocked()
        }
        let sorted = connectableDevices.sorted { lhs, rhs in
            let l = lhs.desktopService?.isDesktop == true ? 0 : 1
            let r = rhs.desktopService?.isDesktop == true ? 0 : 1
            if l != r { return l < r }
            return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
        }
        guard let device = sorted.first else {
            throw AccountError.noDevice
        }
        guard let service = device.desktopService else { throw AccountError.noService }
        return try await resolve(device: device, service: service, typedCode: digits)
    }
}
