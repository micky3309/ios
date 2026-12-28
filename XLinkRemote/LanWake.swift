import SwiftUI
import Foundation
import Darwin

/// 局域网唤醒（Wake-on-LAN）：由 iPad 在本机 Wi-Fi/局域网上直接广播 magic packet。
///
/// 适用于电脑已关机（qdesk 宿主不在线）、但 iPad 与电脑仍在同一二层网络的情况。
/// 广播包不会跨路由器：手机在蜂窝网络或异地 Wi-Fi 时发不到家里的电脑，
/// 那种情况需要路由器把 UDP 9 定向广播转发到电脑子网，或由局域网内 7x24
/// 在线的设备（路由器/NAS/树莓派）代发；电脑可远控时也可以用「电源」面板
/// 里由被控端代发的 kCtrlWol 路径。
enum LanWake {

    /// 记住最后一次由被控端报告的 MAC，用来在断线后的「设备」页发起局域网唤醒。
    static let cacheKey = "xlink.wol.mac"

    static func magicPacket(mac: Data) -> Data? {
        guard mac.count == 6 else { return nil }
        var packet = Data([UInt8](repeating: 0xFF, count: 6))
        for _ in 0..<16 { packet.append(mac) }
        return packet
    }

    static func cachedMAC() -> Data? {
        guard let text = UserDefaults.standard.string(forKey: cacheKey) else { return nil }
        return parseMAC(text)
    }

    static func saveMAC(_ mac: Data) {
        guard mac.count == 6 else { return }
        UserDefaults.standard.set(formatMAC(mac), forKey: cacheKey)
    }

    static func parseMAC(_ text: String) -> Data? {
        let cleaned = text
            .replacingOccurrences(of: ":", with: "")
            .replacingOccurrences(of: "-", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.count == 12, let value = UInt64(cleaned, radix: 16) else { return nil }
        var mac = Data(count: 6)
        for i in 0..<6 {
            mac[5 - i] = UInt8((value >> (UInt64(i) * 8)) & 0xFF)
        }
        return mac
    }

    static func formatMAC(_ mac: Data) -> String {
        return mac.map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    /// 在本机所有非回环 IPv4 接口上，向 255.255.255.255 与该接口的子网定向广播地址
    /// 各发一个 magic packet（端口 9 与 7 都发）。返回成功发出的 datagram 数；
    /// 0 表示没发出去（没有可用局域网接口，或本地网络权限未授予）。
    @discardableResult
    static func send(mac: Data) -> Int {
        guard let packet = magicPacket(mac: mac) else { return 0 }
        var sent = 0
        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifap) == 0, let first = ifap else { return 0 }
        defer { freeifaddrs(first) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let ifa = cursor {
            defer { cursor = ifa.pointee.ifa_next }
            guard let sa = ifa.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            let flags = Int32(ifa.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0 else { continue }
            guard let netmask = ifa.pointee.ifa_netmask else { continue }

            let addr = UnsafeRawPointer(sa).assumingMemoryBound(to: sockaddr_in.self).pointee
            let mask = UnsafeRawPointer(netmask).assumingMemoryBound(to: sockaddr_in.self).pointee
            let ip = UInt32(bigEndian: addr.sin_addr.s_addr)
            let m = UInt32(bigEndian: mask.sin_addr.s_addr)
            let broadcast = ip | ~m
            let ifIndex = if_nametoindex(ifa.pointee.ifa_name)

            sent += broadcastPacket(packet, to: 0xFFFFFFFF, ifIndex: ifIndex)
            if broadcast != 0xFFFFFFFF, broadcast != ip {
                sent += broadcastPacket(packet, to: broadcast, ifIndex: ifIndex)
            }
        }
        return sent
    }

    private static func broadcastPacket(_ packet: Data, to address: UInt32, ifIndex: UInt32) -> Int {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return 0 }
        defer { close(fd) }

        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &on, socklen_t(MemoryLayout<Int32>.size))
        if ifIndex != 0 {
            // 多网卡（Wi-Fi + 蜂窝）时把广播限定在发现该地址的接口上，避免从错误接口发出；
            // 个别系统不允许会返回失败，不影响下面 sendto 继续尝试。
            var idx = ifIndex
            setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &idx, socklen_t(MemoryLayout<UInt32>.size))
        }

        var count = 0
        for port: UInt16 in [9, 7] {
            var target = sockaddr_in()
            target.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            target.sin_family = sa_family_t(AF_INET)
            target.sin_port = port.bigEndian
            target.sin_addr = in_addr(s_addr: address.bigEndian)
            let result = packet.withUnsafeBytes { raw -> Int in
                var addr = target
                return withUnsafePointer(to: &addr) { ptr in
                    sendto(fd, raw.baseAddress, raw.count, 0,
                           UnsafeRawPointer(ptr).assumingMemoryBound(to: sockaddr.self),
                           socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if result == packet.count { count += 1 }
        }
        return count
    }
}

/// 「设备」页在电脑离线时也能用的局域网唤醒表单。
struct LanWakeSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var macText: String = ""
    @State private var result: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("网卡地址，例如 1A:2B:3C:4D:5E:6F", text: $macText)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled(true)
                        .font(.system(.body, design: .monospaced))
                        .keyboardType(.asciiCapable)
                    Button {
                        send()
                    } label: {
                        Label("发送局域网唤醒包", systemImage: "dot.radiowaves.left.and.right")
                    }
                    .disabled(LanWake.parseMAC(macText) == nil)
                    if let result {
                        Text(result)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("局域网唤醒")
                } footer: {
                    Text("iPad 与电脑需要在同一 Wi-Fi/局域网；唤醒包是 UDP 广播，不会跨路由器。"
                         + "跨网唤醒需要路由器把 UDP 9 定向广播转发到电脑子网，"
                         + "或由局域网里 7x24 在线的设备代发；"
                         + "电脑能远控时也可在「电源」面板里让被控端代发。"
                         + "发出之后无法确认是否真的开机。")
                }
            }
            .navigationTitle("网络唤醒")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
        .onAppear {
            if macText.isEmpty, let mac = LanWake.cachedMAC() {
                macText = LanWake.formatMAC(mac)
            }
        }
    }

    private func send() {
        guard let mac = LanWake.parseMAC(macText) else { return }
        let sent = LanWake.send(mac: mac)
        if sent > 0 {
            LanWake.saveMAC(mac)
            result = "已在本机局域网广播 \(sent) 个唤醒包（无法确认是否开机）。"
        } else {
            result = "没有发出去：本机没有可用的局域网 IPv4 接口，"
                + "或未授权本地网络。请确认在 Wi-Fi 下并重试。"
        }
    }
}
