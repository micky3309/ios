package p2p

// 本文件是直连打洞的「局域网地址候选」（ICE host candidate）辅助：
//
//   - 两端各自枚举本机非回环 IPv4 地址（不含链路本地 169.254.*），拼上
//     自己打洞 socket 的本地端口，得到 "ip:port" 形式的候选；
//   - 候选经信令（DirectHello / DirectReady → 服务端转发）交给对端；
//   - 服务端与对端都不信任候选内容，统一走 SanitizeCandidates 做格式
//     与地址族校验后才使用。
//
// 为什么需要它：实测校园网是对称 NAT（见 punch/predict.go 文件头），
// 经公网映射打洞命中率只有 ~51%；而本机与 iPad 常常处于同一校园网段
// （如 172.18.0.0/17），内网地址直连不经过 NAT，成功率接近 100%。

import (
	"net"
	"sort"
	"strconv"
	"strings"
)

// MaxLocalCandidates 是单端最多携带/接受的局域网候选数，防止信令被撑大。
const MaxLocalCandidates = 8

// LocalCandidates 枚举本机可用的 IPv4 局域网候选（"ip:port"）。
//
// port 是本端打洞 UDP socket 的本地端口（不是 NAT 映射端口）：对端往
// 这个 "内网IP:本地端口" 发包才会落到同一个 socket 上。私有地址排在
// 前面（同网段最可能命中），最多返回 MaxLocalCandidates 个。
func LocalCandidates(port int) []string {
	if port <= 0 || port > 65535 {
		return nil
	}
	ips := localIPv4Addrs()
	sort.SliceStable(ips, func(i, j int) bool {
		// 私有地址（RFC1918）优先。
		pi, pj := ips[i].IsPrivate(), ips[j].IsPrivate()
		if pi != pj {
			return pi
		}
		return ips[i].String() < ips[j].String()
	})
	out := make([]string, 0, len(ips))
	for _, ip := range ips {
		out = append(out, net.JoinHostPort(ip.String(), strconv.Itoa(port)))
	}
	return SanitizeCandidates(out)
}

// localIPv4Addrs 返回本机已启用、非回环、非链路本地的 IPv4 地址。
func localIPv4Addrs() []net.IP {
	ifs, err := net.Interfaces()
	if err != nil {
		return nil
	}
	var out []net.IP
	for _, ifc := range ifs {
		if ifc.Flags&net.FlagUp == 0 || ifc.Flags&net.FlagLoopback != 0 {
			continue
		}
		addrs, err := ifc.Addrs()
		if err != nil {
			continue
		}
		for _, a := range addrs {
			var ip net.IP
			switch v := a.(type) {
			case *net.IPNet:
				ip = v.IP
			case *net.IPAddr:
				ip = v.IP
			}
			ip4 := ip.To4()
			if ip4 == nil {
				continue
			}
			if ip4.IsLoopback() || ip4.IsLinkLocalUnicast() || ip4.IsUnspecified() || ip4.IsMulticast() {
				continue
			}
			out = append(out, ip4)
		}
	}
	return out
}

// SanitizeCandidates 校验并规范化 "ip:port" 形式的候选列表：
// 只接受 IPv4、端口 1–65535，拒绝未指定/组播/链路本地地址，去重并截断到
// MaxLocalCandidates 个。格式不合法的项直接丢弃，不报错（信令里的候选
// 只是提示，不能因为一个坏候选整条信令失败）。
func SanitizeCandidates(in []string) []string {
	seen := make(map[string]struct{}, len(in))
	out := make([]string, 0, len(in))
	for _, raw := range in {
		s := strings.TrimSpace(raw)
		if s == "" {
			continue
		}
		host, portStr, err := net.SplitHostPort(s)
		if err != nil {
			continue
		}
		ip := net.ParseIP(host)
		if ip == nil {
			continue
		}
		ip4 := ip.To4()
		if ip4 == nil {
			continue
		}
		if ip4.IsUnspecified() || ip4.IsMulticast() || ip4.IsLinkLocalUnicast() || ip4.IsLinkLocalMulticast() {
			continue
		}
		p, err := strconv.Atoi(portStr)
		if err != nil || p < 1 || p > 65535 {
			continue
		}
		canon := net.JoinHostPort(ip4.String(), strconv.Itoa(p))
		if _, dup := seen[canon]; dup {
			continue
		}
		seen[canon] = struct{}{}
		out = append(out, canon)
		if len(out) >= MaxLocalCandidates {
			break
		}
	}
	return out
}

// ParseCandidates 把校验过的 "ip:port" 候选解析成 UDP 地址。
// 不合法或无法解析的项直接跳过。
func ParseCandidates(in []string) []net.Addr {
	clean := SanitizeCandidates(in)
	out := make([]net.Addr, 0, len(clean))
	for _, s := range clean {
		ua, err := net.ResolveUDPAddr("udp4", s)
		if err != nil || ua == nil {
			continue
		}
		out = append(out, ua)
	}
	return out
}

// AppendCandidateAddrs 把解析后的候选地址追加到 addrs 末尾，按 String()
// 去重（public 映射地址与局域网候选可能重复，例如本机有公网地址）。
func AppendCandidateAddrs(addrs []net.Addr, cands []string) []net.Addr {
	seen := make(map[string]struct{}, len(addrs))
	for _, a := range addrs {
		seen[a.String()] = struct{}{}
	}
	for _, a := range ParseCandidates(cands) {
		if _, dup := seen[a.String()]; dup {
			continue
		}
		seen[a.String()] = struct{}{}
		addrs = append(addrs, a)
	}
	return addrs
}
