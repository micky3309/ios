import Foundation

#if canImport(XtunDirect)
import XtunDirect
#endif

/// 直连内核回传的状态，对应 Go `directclient.Status` 的 JSON。
///
/// 注意：gomobile 生成的 C 符号是 `XtunDirectXtundirectStart/Status/Stop`（`-prefix` + 包名标题），
/// 结构体命名为 `DirectKernelStatus` 以避免任何遮蔽。
struct DirectKernelStatus: Decodable, Equatable {
    var ok: Bool = false
    var running: Bool = false
    var carrier: String = ""
    var peer: String?
    var rttMs: Double?
    var localPort: Int?
    var relayFallback: Bool = false
    var sessions: Int?
    var totalSessions: UInt64?
    var error: String?
    var version: String?
    var serviceId: UInt32?
    var service: String?
    var deviceId: String?
    var directId: UInt32?

    enum CodingKeys: String, CodingKey {
        case ok, running, carrier, peer, error, version, service, sessions
        case rttMs = "rtt_ms"
        case localPort = "local_port"
        case relayFallback = "relay_fallback"
        case totalSessions = "total_sessions"
        case serviceId = "service_id"
        case deviceId = "device_id"
        case directId = "direct_id"
    }

    var isDirect: Bool { ok && running && carrier == "p2p" && !relayFallback }
}

/// iOS 直连内核（gomobile 产出的 XCFramework 模块 `XtunDirect`）的 Swift 封装。
///
/// - `start` 会阻塞到直连建立或失败/超时（总时限由 config 的 `start_timeout_ms` 控制，
///   默认 4 秒），必须在后台线程调用。
/// - 一次性直连票据只经 config JSON 传给 Go，不打印、不落盘。
/// - 未编入 XCFramework 的构建（本地无 gomobile 产物）自动退化为“不支持直连”，
///   调用方走原有 QTGW 中继。
enum XtunDirectKernel {
    static var isLinked: Bool {
        #if canImport(XtunDirect)
        return true
        #else
        return false
        #endif
    }

    /// 用直连票据构造 Go 内核的配置 JSON。
    static func configJSON(route: DirectRoute, timeoutMs: Int = 4000) -> String {
        let server: String
        if route.serverHost.contains(":"), !route.serverHost.hasPrefix("[") {
            server = "[" + route.serverHost + "]:" + String(route.serverPort)
        } else {
            server = route.serverHost + ":" + String(route.serverPort)
        }
        let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let object: [String: Any] = [
            "server": server,
            "server_fp": route.serverFP,
            "ticket": route.ticket,
            "service_id": route.serviceId,
            "start_timeout_ms": timeoutMs,
            "local_listen": "127.0.0.1:0",
            "log_level": "info",
            "version": "ios-" + appVersion
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: object),
              let text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return text
    }

    /// 启动直连内核。失败时返回 `ok == false` 的状态（含 error），调用方应立即回退中继。
    static func start(configJSON: String) -> DirectKernelStatus {
        let raw: String
        #if canImport(XtunDirect)
        raw = XtunDirectXtundirectStart(configJSON)
        #else
        raw = unsupportedJSON
        #endif
        return parse(raw) ?? DirectKernelStatus(ok: false,
                                                running: false,
                                                carrier: "relay",
                                                relayFallback: true,
                                                error: "直连内核返回了无法解析的状态")
    }

    /// 查询当前状态（幂等，不阻塞：Go 侧只读内存）。
    static func status() -> DirectKernelStatus {
        let raw: String
        #if canImport(XtunDirect)
        raw = XtunDirectXtundirectStatus()
        #else
        raw = unsupportedJSON
        #endif
        return parse(raw) ?? DirectKernelStatus(ok: false,
                                                running: false,
                                                carrier: "relay",
                                                relayFallback: true,
                                                error: "直连内核未运行")
    }

    /// 停止直连内核（幂等）。关本机端口并清掉所有会话。
    static func stop() {
        #if canImport(XtunDirect)
        XtunDirectXtundirectStop()
        #endif
    }

    private static let unsupportedJSON =
        "{\"ok\":false,\"running\":false,\"carrier\":\"relay\",\"relay_fallback\":true,\"error\":\"本次构建未编入直连内核\"}"

    private static func parse(_ raw: String) -> DirectKernelStatus? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(DirectKernelStatus.self, from: data)
    }
}

/// 所有 Go 内核调用都排在同一条串行队列上：`Start` 会阻塞到直连建立或超时，
/// 直接在主线程调用会卡死界面；多个连接尝试并发进入时也必须按 FIFO 顺序
/// 执行 Start/Stop，否则后完成的旧 Start 可能关不掉、或误关新内核。
final class DirectKernelQueue {
    static let shared = DirectKernelQueue()

    private let queue = DispatchQueue(label: "com.xlink.xtun-direct", qos: .userInitiated)

    /// 后台启动直连内核；`completion` 回到主队列。
    func start(_ configJSON: String, completion: @escaping (DirectKernelStatus) -> Void) {
        queue.async {
            let status = XtunDirectKernel.start(configJSON: configJSON)
            DispatchQueue.main.async { completion(status) }
        }
    }

    /// 停止直连内核（幂等，异步排队执行）。
    func stop() {
        queue.async { XtunDirectKernel.stop() }
    }

    /// 后台查询状态；`completion` 回到主队列。
    func status(_ completion: @escaping (DirectKernelStatus) -> Void) {
        queue.async {
            let status = XtunDirectKernel.status()
            DispatchQueue.main.async { completion(status) }
        }
    }
}
