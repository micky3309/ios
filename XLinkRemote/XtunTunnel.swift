import Foundation
import Network
import CryptoKit
import Security

/// One fresh short-lived gateway ticket is fetched for every local TCP
/// connection. AccountModel owns the access token; XtunTunnel never sees it.
typealias XtunTicketProvider = (_ deviceId: String, _ serviceName: String) async throws -> ConnectTicket

enum XtunTunnelError: LocalizedError {
    case badCertificatePin
    case localAddressUnavailable
    case stopped
    case ticket(String)

    var errorDescription: String? {
        switch self {
        case .badCertificatePin: return "网关证书指纹无效"
        case .localAddressUnavailable: return "无法建立本机穿透回环端口"
        case .stopped: return "穿透隧道已停止"
        case .ticket(let reason): return "获取穿透票据失败：" + reason
        }
    }
}

/// Native client side of XTun's QTGW relay (the same wire protocol as the Go
/// xtun-gw and Android XtunTunnel). It listens only on 127.0.0.1. For each
/// loopback connection it opens a fresh pinned TLS connection to the gateway,
/// negotiates QTGW with ALPN qtun-gw/1, sends the Go-compatible short client
/// header [QTGW][version][service length][32-byte ticket][service UTF-8], then
/// transparently relays bytes in both directions. QDSK end-to-end
/// encryption, PAKE and the connect code stay untouched above this relay.
final class XtunTunnel {
    private let queue = DispatchQueue(label: "com.xlink.xtun-tunnel")
    private let ticketProvider: XtunTicketProvider
    private var listener: NWListener?
    private var route: XtunRoute?
    private var expectedPin: [UInt8] = []
    private var bridges: [ObjectIdentifier: Bridge] = [:]
    private var startup: CheckedContinuation<UInt16, Error>?

    init(ticketProvider: @escaping XtunTicketProvider) {
        self.ticketProvider = ticketProvider
    }

    /// Starts the loopback listener and returns its ephemeral port. No gateway
    /// connection is made until the ordinary QDSK client connects to it.
    func start(route: XtunRoute) async throws -> UInt16 {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [weak self] in
                guard let self else { return }
                self.startOnQueue(route: route, continuation: continuation)
            }
        }
    }

    /// Idempotent, safe from any actor. Cancels the listener and every relay.
    func stop() {
        queue.async { [weak self] in self?.stopOnQueue() }
    }

    deinit {
        listener?.cancel()
    }

    private func startOnQueue(route: XtunRoute, continuation: CheckedContinuation<UInt16, Error>) {
        guard startup == nil, listener == nil else {
            continuation.resume(throwing: XtunTunnelError.localAddressUnavailable)
            return
        }
        let pin = Self.normalizePin(route.certSha256)
        guard pin.count == 64, XtunTunnel.hexBytes(pin) != nil, route.gatewayPort > 0 else {
            continuation.resume(throwing: XtunTunnelError.badCertificatePin)
            return
        }
        do {
            let parameters = NWParameters.tcp
            if let tcp = parameters.defaultProtocolStack.internetProtocol as? NWProtocolTCP.Options {
                tcp.noDelay = true
            }
            // Explicitly bind the IPv4 loopback. The relay must never be
            // reachable from the LAN or from cellular interfaces.
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            parameters.allowLocalEndpointReuse = true
            let listener = try NWListener(using: parameters, on: .any)
            self.listener = listener
            self.route = route
            self.expectedPin = XtunTunnel.hexBytes(pin) ?? []
            self.startup = continuation
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                guard let self, let listener, self.listener === listener else { return }
                switch state {
                case .ready:
                    guard let port = listener.port?.rawValue, port != 0 else {
                        self.finishStartup(XtunTunnelError.localAddressUnavailable)
                        self.stopOnQueue()
                        return
                    }
                    self.finishStartup(port)
                case .failed(let error):
                    self.finishStartup(error)
                    self.listener = nil
                case .cancelled:
                    self.finishStartup(XtunTunnelError.stopped)
                    self.listener = nil
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] local in
                guard let self, let route = self.route, !self.expectedPin.isEmpty else {
                    local.cancel()
                    return
                }
                self.accept(local: local, route: route, pin: self.expectedPin)
            }
            listener.start(queue: queue)
        } catch {
            continuation.resume(throwing: error)
        }
    }

    private func finishStartup(_ result: Result<UInt16, Error>) {
        guard let continuation = startup else { return }
        startup = nil
        continuation.resume(with: result)
    }

    private func finishStartup(_ port: UInt16) { finishStartup(.success(port)) }
    private func finishStartup(_ error: Error) { finishStartup(.failure(error)) }

    private func stopOnQueue() {
        finishStartup(XtunTunnelError.stopped)
        listener?.cancel()
        listener = nil
        route = nil
        let active = Array(bridges.values)
        bridges.removeAll()
        for bridge in active {
            bridge.closed = true
            bridge.cancel()
        }
    }

    // MARK: - Per-connection pinned relay

    private final class Bridge {
        let local: NWConnection
        let remote: NWConnection
        var localReady = false
        var remoteReady = false
        var preludeSent = false
        var started = false
        var closed = false
        var retiring = false

        init(local: NWConnection, remote: NWConnection) {
            self.local = local
            self.remote = remote
        }

        func cancel() {
            local.cancel()
            remote.cancel()
        }
    }

    private func accept(local: NWConnection, route: XtunRoute, pin: [UInt8]) {
        guard let port = NWEndpoint.Port(rawValue: route.gatewayPort) else {
            local.cancel()
            return
        }
        let parameters = NWParameters.tcp
        if let tcp = parameters.defaultProtocolStack.internetProtocol as? NWProtocolTCP.Options {
            tcp.noDelay = true
            tcp.connectionTimeout = 10
        }
        let tls = NWProtocolTLS.Options()
        // The QTGW listener negotiates qtun-gw/1 (TLS 1.2+), matching Android/Go.
        sec_protocol_options_add_tls_application_protocol(tls.securityProtocolOptions, "qtun-gw/1")
        let verifyQueue = queue
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, secTrust, complete in
            guard let secTrust else {
                complete(false)
                return
            }
            complete(XtunTunnel.certificateMatchesPin(secTrust, expected: pin))
        }, verifyQueue)
        parameters.defaultProtocolStack.applicationProtocols.insert(tls, at: 0)

        let remote = NWConnection(host: NWEndpoint.Host(route.gatewayHost), port: port, using: parameters)
        let bridge = Bridge(local: local, remote: remote)
        bridges[ObjectIdentifier(bridge)] = bridge

        local.stateUpdateHandler = { [weak self, weak bridge] state in
            guard let self, let bridge else { return }
            self.queue.async { self.handleLocalState(state, bridge: bridge) }
        }
        remote.stateUpdateHandler = { [weak self, weak bridge] state in
            guard let self, let bridge else { return }
            self.queue.async { self.handleRemoteState(state, bridge: bridge, route: route) }
        }
        local.start(queue: queue)
        remote.start(queue: queue)
    }

    private func handleLocalState(_ state: NWConnection.State, bridge: Bridge) {
        guard !bridge.closed else { return }
        switch state {
        case .ready:
            bridge.localReady = true
            maybeStartRelay(bridge)
        case .failed(let error):
            retire(bridge, reason: "本机连接失败：" + String(describing: error))
        case .cancelled:
            retire(bridge, reason: "本机连接已取消")
        default:
            break
        }
    }

    private func handleRemoteState(_ state: NWConnection.State, bridge: Bridge, route: XtunRoute) {
        guard !bridge.closed else { return }
        switch state {
        case .ready:
            guard !bridge.remoteReady else { return }
            bridge.remoteReady = true
            // One ticket per connection: never reuse or prefetch across peers.
            Task { [weak self, weak bridge] in
                guard let self else { return }
                do {
                    let ticket = try await self.ticketProvider(route.deviceId, route.serviceName)
                    self.queue.async {
                        guard let bridge, !bridge.closed else { return }
                        self.sendGatewayPrelude(bridge: bridge, route: route, ticket: ticket)
                    }
                } catch {
                    self.queue.async {
                        guard let bridge else { return }
                        self.retire(bridge, reason: "取票失败：" + error.localizedDescription)
                    }
                }
            }
        case .failed(let error):
            retire(bridge, reason: "网关连接失败：" + String(describing: error))
        case .cancelled:
            retire(bridge, reason: "网关连接已取消")
        default:
            break
        }
    }

    /// QTGW client hello, byte-for-byte with Go gwproto.WriteClientHeader:
    /// magic(4) | version u16 BE | serviceLen u16 BE | ticket(32 raw) | service(UTF-8).
    /// The device id is only used to sign the ticket; it is not part of this header.
    private func sendGatewayPrelude(bridge: Bridge, route: XtunRoute, ticket: ConnectTicket) {
        guard !bridge.closed else { return }
        guard let ticketHex = ticket.ticket?.trimmingCharacters(in: .whitespacesAndNewlines),
              let ticketBytes = XtunTunnel.hexBytes(ticketHex), ticketBytes.count == 32 else {
            retire(bridge, reason: "网关票据格式无效")
            return
        }
        let service = Array(route.serviceName.utf8)
        guard !service.isEmpty, service.count <= 255 else {
            retire(bridge, reason: "隧道名长度不合法（\(service.count) 字节）")
            return
        }
        var hello = Array("QTGW".utf8)
        hello.append(0) // protocol version 1, big-endian
        hello.append(1)
        hello.append(UInt8((service.count >> 8) & 0xff))
        hello.append(UInt8(service.count & 0xff))
        hello.append(contentsOf: ticketBytes)
        hello.append(contentsOf: service)
        bridge.remote.send(content: Data(hello), completion: .contentProcessed { [weak self, weak bridge] error in
            guard let self, let bridge else { return }
            self.queue.async {
                guard !bridge.closed else { return }
                if let error {
                    self.retire(bridge, reason: "发送网关握手失败：" + String(describing: error))
                    return
                }
                bridge.preludeSent = true
                self.maybeStartRelay(bridge)
            }
        })
    }

    private func maybeStartRelay(_ bridge: Bridge) {
        guard !bridge.closed, !bridge.started, bridge.localReady, bridge.preludeSent else { return }
        bridge.started = true
        pump(from: bridge.local, to: bridge.remote, bridge: bridge)
        pump(from: bridge.remote, to: bridge.local, bridge: bridge)
    }

    private func pump(from source: NWConnection, to destination: NWConnection, bridge: Bridge) {
        guard !bridge.closed else { return }
        source.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self, weak bridge] data, _, isComplete, error in
            guard let self, let bridge else { return }
            self.queue.async {
                guard !bridge.closed else { return }
                if let data, !data.isEmpty {
                    destination.send(content: data, completion: .contentProcessed { [weak self, weak bridge] sendError in
                        guard let sendError else { return }
                        self?.queue.async {
                            guard let bridge else { return }
                            self?.retire(bridge, reason: "转发发送失败：" + String(describing: sendError))
                        }
                    })
                }
                if isComplete || error != nil {
                    self.retire(bridge, reason: "对端已断开")
                    return
                }
                self.pump(from: source, to: destination, bridge: bridge)
            }
        }
    }

    /// Half-close is uncommon here (QDSK sends BYE then closes), and cancelling
    /// both legs immediately guarantees no orphan gateway connection remains.
    private func retire(_ bridge: Bridge, reason: String) {
        guard !bridge.closed, !bridge.retiring else { return }
        bridge.closed = true
        bridges.removeValue(forKey: ObjectIdentifier(bridge))
        bridge.cancel()
    }

    // MARK: - SPKI pinning and DER encoding

    private static func normalizePin(_ value: String) -> String {
        return value.lowercased()
            .replacingOccurrences(of: "sha256:", with: "")
            .replacingOccurrences(of: ":", with: "")
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: " ", with: "")
    }

    private static func hexBytes(_ value: String) -> [UInt8]? {
        let chars = Array(value.utf8)
        guard chars.count % 2 == 0 else { return nil }
        func nibble(_ c: UInt8) -> UInt8? {
            switch c {
            case 48...57: return c - 48
            case 97...102: return c - 97 + 10
            case 65...70: return c - 65 + 10
            default: return nil
            }
        }
        var result: [UInt8] = []
        result.reserveCapacity(chars.count / 2)
        var i = 0
        while i < chars.count {
            guard let hi = nibble(chars[i]), let lo = nibble(chars[i + 1]) else { return nil }
            result.append((hi << 4) | lo)
            i += 2
        }
        return result
    }

    /// Only the QTGW gateway's leaf certificate is pinned. It is self-signed and
    /// rotated independently of the public XLink HTTPS API, so hostname checks
    /// are intentionally replaced by an exact SPKI SHA-256 comparison; chain
    /// validation is not attempted against system roots.
    private static func certificateMatchesPin(_ secTrust: sec_trust_t, expected: [UInt8]) -> Bool {
        guard expected.count == 32 else { return false }
        let trust = sec_trust_copy_ref(secTrust).takeRetainedValue()
        guard let leaf = SecTrustGetCertificateAtIndex(trust, 0),
              let spki = spkiDER(from: leaf) else { return false }
        let digest = Array(SHA256.hash(data: Data(spki)))
        guard digest.count == expected.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<digest.count { diff |= digest[i] ^ expected[i] }
        return diff == 0
    }

    private static func spkiDER(from certificate: SecCertificate) -> [UInt8]? {
        guard let publicKey = SecCertificateCopyKey(certificate) else { return nil }
        var error: Unmanaged<CFError>?
        guard let rawRef = SecKeyCopyExternalRepresentation(publicKey, &error) else { return nil }
        let raw = rawRef as Data
        let point = Array(raw)
        if point.count == 65 && point.first == 0x04 {
            return wrap(0x30, algorithmIdentifier("06072a8648ce3d0201", "06082a8648ce3d030107") + wrap(0x03, [0] + point))
        }
        if point.count == 97 && point.first == 0x04 {
            return wrap(0x30, algorithmIdentifier("06072a8648ce3d0201", "06052b81040022") + wrap(0x03, [0] + point))
        }
        if point.count == 133 && point.first == 0x04 {
            return wrap(0x30, algorithmIdentifier("06072a8648ce3d0201", "06052b81040023") + wrap(0x03, [0] + point))
        }
        // RSA external representation is PKCS#1 RSAPublicKey (SEQUENCE of two
        // INTEGERs). SPKI carries the same bytes in a BIT STRING after rsaEncryption.
        if point.first == 0x30 {
            return wrap(0x30, algorithmIdentifier("06092a864886f70d010101", "0500") + wrap(0x03, [0] + point))
        }
        return nil
    }

    private static func algorithmIdentifier(_ algorithmHex: String, _ parametersHex: String) -> [UInt8] {
        guard let oid = hexBytes(algorithmHex), let parameters = hexBytes(parametersHex) else { return [] }
        return wrap(0x30, oid + parameters)
    }

    private static func wrap(_ tag: UInt8, _ content: [UInt8]) -> [UInt8] {
        var result: [UInt8] = [tag]
        let n = content.count
        if n < 128 {
            result.append(UInt8(n))
        } else if n < 256 {
            result.append(0x81); result.append(UInt8(n))
        } else {
            result.append(0x82); result.append(UInt8((n >> 8) & 0xff)); result.append(UInt8(n & 0xff))
        }
        result.append(contentsOf: content)
        return result
    }
}
