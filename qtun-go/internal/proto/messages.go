package proto

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"time"
)

// Hello 是客户端连上后发的第一个控制帧。
//
// 认证模型（P1 定的，DESIGN §5）：
//   - TLS 1.3 + 指纹固定已经保证端到端加密与身份真实，token 不会以明文出现在网络上。
//   - 所以 Hello 直接带 token，服务端比对 SHA256(token) 与存储的哈希。
//   - ts + nonce 仍然校验：挡跨连接重放，并留下可审计的时间线。
//
// 早期草案曾用「token 做 HMAC 密钥签名」，但那样服务端必须存明文才能验签，
// 与「只存哈希」直接冲突。取舍结果是：不存明文，靠 TLS 保护传输。
type Hello struct {
	DeviceID string `json:"device_id"`
	Token    string `json:"token"`
	Nonce    string `json:"nonce"`
	TS       int64  `json:"ts"`
	Version  string `json:"ver"`
}

// HelloAck 是服务端对 Hello 的应答。
type HelloAck struct {
	OK       bool   `json:"ok"`
	Server   string `json:"server"`             // 服务端版本，给人看
	Interval int    `json:"interval,omitempty"` // 期望心跳间隔（秒）
	Reason   string `json:"reason,omitempty"`   // OK=false 时的原因，给人看
}

// ServiceReq 是客户端申请的一个服务。
type ServiceReq struct {
	ServiceID  uint32 `json:"service_id"`
	Name       string `json:"name"`
	Proto      string `json:"proto"`       // tcp | udp
	RemotePort int    `json:"remote_port"` // 客户端申请的端口；0 = 让服务端挑
}

// Register 是客户端上报的服务清单。
type Register struct {
	Services []ServiceReq `json:"services"`
}

// Granted 是服务端批准的一个服务。
type Granted struct {
	ServiceID  uint32 `json:"service_id"`
	Name       string `json:"name"`
	Proto      string `json:"proto"`
	RemotePort int    `json:"remote_port"`
}

// Denied 是服务端拒绝的一个服务。
type Denied struct {
	ServiceID  uint32 `json:"service_id"`
	Name       string `json:"name"`
	Proto      string `json:"proto"`
	RemotePort int    `json:"remote_port"`
	Reason     string `json:"reason"`
}

// RegisterAck 是服务端对 Register 的应答。
type RegisterAck struct {
	Granted []Granted `json:"granted"`
	Denied  []Denied  `json:"denied,omitempty"`
}

// Error 是通用的错误帧载荷。
type Error struct {
	Code   string `json:"code"`
	Detail string `json:"detail"`
}

// PunchOffer 是服务端发给客户端的打洞指令（FramePunchOffer 的载荷）。
//
// 服务端在这里同时扮演两个角色：
//
//  1. 反射器（STUN 式）：它从 QUIC 控制连接上看到客户端 NAT 之后的
//     公网映射地址，原样告诉客户端「你从我这个方向看起来长这样」。
//     客户端拿这个地址去和别的设备交换，就知道该朝哪里发探针。
//  2. 会合点（rendezvous）：把对端的公网映射地址一并带过来，
//     双方拿到同一份信息就能「同时开门」。
//
// 为什么要 PeerAddr + PeerPort 分开传而不是一个字符串：端口要参与
// NAT 端口预测（连续端口猜测），单独的数字字段比再切一次字符串省事。
type PunchOffer struct {
	// Token 是这次打洞会话的标识，必须原样带回 PunchAnswer。
	// 服务端靠它把答复对回等待中的 goroutine。
	Token uint32 `json:"token"`

	// PeerAddr / PeerPort 是对端（另一个设备）的公网映射地址。
	// 空 / 0 表示这次只是「告诉你自己的映射地址」，没有对端可打。
	PeerAddr string `json:"peer_addr,omitempty"`
	PeerPort uint16 `json:"peer_port,omitempty"`

	// Ports 是对端的候选端口列表（NAT 端口预测）。
	// 对称 NAT 下对端每个目标分配一个端口，猜相邻端口是唯一可行的办法。
	// 第一个元素通常就是 PeerPort。
	Ports []uint16 `json:"ports,omitempty"`

	// SelfAddr / SelfPort 是服务端观察到的「本端」公网映射地址，
	// 即服务端从这条 QUIC 连接上看到的源地址。纯信息性字段，便于日志与排障。
	SelfAddr string `json:"self_addr,omitempty"`
	SelfPort uint16 `json:"self_port,omitempty"`

	// DeadlineMS 是本次打洞的时长预算（毫秒）。0 = 用客户端默认值。
	// 由服务端下发而不是写死，是为了让运维能全局调这个值而不必升级客户端。
	DeadlineMS int `json:"deadline_ms,omitempty"`
}

// PunchAnswer 是客户端对 PunchOffer 的回报（FramePunchAnswer 的载荷）。
type PunchAnswer struct {
	Token uint32 `json:"token"`
	OK    bool   `json:"ok"`
	// Reason 失败原因，给人看。
	Reason string `json:"reason,omitempty"`
	// Peer 实际收到探针的对端地址（OK=true 时有值）。
	Peer string `json:"peer,omitempty"`
	// LatencyMS 从开始打到收到第一个包的时间。
	LatencyMS int64 `json:"latency_ms,omitempty"`
}

// NewHello 生成一个 Hello（含随机 nonce 与时间戳）。
func NewHello(deviceID, token, version string) (*Hello, error) {
	var nb [16]byte
	if _, err := rand.Read(nb[:]); err != nil {
		return nil, err
	}
	return &Hello{
		DeviceID: deviceID,
		Token:    token,
		Nonce:    hex.EncodeToString(nb[:]),
		TS:       time.Now().Unix(),
		Version:  version,
	}, nil
}

var _ = json.Marshal
