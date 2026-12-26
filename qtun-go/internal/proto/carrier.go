// 载体抽象相关的控制帧与载荷契约。
//
// P0 只把「数据面走什么载体」变成接口（见 internal/server/carrier.go 与
// internal/client/carrier.go），中继只是其中一种实现。这里的帧先把线协议的
// 位置占住，让 P1（配对 + 双侧打洞）、P2（link 层 + 在飞迁移）有地方对接。
//
// 现在没有任何一帧会被发出：收帧方按「未知帧」忽略（客户端 serveCtrl 的
// default 分支、服务端 controlLoop 同样如此），所以老版本的客户端/服务端
// 看到这些字节时行为不变。
//
// 0x17（PathDown）/ 0x18（VisitClose）属于 P2，本阶段**不定义** ——
// 定义了却没人受理，只会让后续实现误以为已经有语义。
package proto

// 载体 tag。空 tag 一律按 CarrierRelay 处理（旧版本没有这个概念）。
const (
	// CarrierRelay 表示流量经服务端中继：QUIC 连接直连服务端，
	// TCP 走服务端开来的 stream，UDP 走 QUIC DATAGRAM。
	CarrierRelay = "relay"

	// CarrierP2P 表示两端之间直连（P1 起才会有实现）。
	CarrierP2P = "p2p"
)

// 载体切换控制帧（跑在 stream 0 上，与心跳共用同一条已认证连接）。
const (
	// FrameVisitRequest：访问方 → 服务端，请求访问某设备的某个服务。
	FrameVisitRequest uint8 = 0x12

	// FrameVisitAck：服务端 → 访问方，给出对端地址、访问方自己的映射
	// 地址与候选端口窗。
	FrameVisitAck uint8 = 0x13

	// FramePeerPrepare：服务端 → 被控端，请它朝访问方打洞。
	// 复用闲置的 PunchOffer 字段布局（SelfAddr 在 PunchOffer 里本来就没用上）。
	FramePeerPrepare uint8 = 0x14

	// FramePeerReady：两端 → 服务端，回报打洞结果与最终选定的载体。
	FramePeerReady uint8 = 0x15

	// FramePathSwitch：当前载体 → 对端，声明切到另一条载体上的第 epoch 代链路。
	FramePathSwitch uint8 = 0x16

	// FrameLinkHello：数据面新载体上的首条双向流，首帧即本载荷；
	// 声明 epoch 与「每类流从哪继续」，由它取代后建流自带流头。
	FrameLinkHello uint8 = 0x19
)

// VisitRequest 是访问方发起的一次访问请求。
type VisitRequest struct {
	VisitID   uint32 `json:"visit_id"`
	DeviceID  string `json:"device_id"`
	ServiceID uint32 `json:"service_id"`
	Proto     string `json:"proto"`
	// Carrier 是访问方期望的载体；空 = relay。
	Carrier string `json:"carrier,omitempty"`
	// FP 是访问方本次打洞的证书指纹（SPKI SHA-256，"sha256:…"）。
	// 被控端只接受能对上这个指纹的打洞连接；为空表示不打洞。
	FP string `json:"fp,omitempty"`
}

// VisitAck 是服务端对访问请求的答复。
type VisitAck struct {
	VisitID   uint32 `json:"visit_id"`
	DeviceID  string `json:"device_id"`
	ServiceID uint32 `json:"service_id"`
	Proto     string `json:"proto"`
	// Carrier 是服务端允许尝试的载体（打洞失败时仍是 relay）。
	Carrier string `json:"carrier"`
	// PeerAddr / PeerPort 是对端的公网映射地址。
	PeerAddr string `json:"peer_addr"`
	PeerPort uint16 `json:"peer_port"`
	// SelfAddr / SelfPort 是访问方自己的公网映射（打洞要往里打）。
	SelfAddr string `json:"self_addr"`
	SelfPort uint16 `json:"self_port"`
	// Candidates 是对端的候选端口窗（NAT 端口预测，见 portpredict.go）。
	Candidates []uint16 `json:"candidates,omitempty"`
	// BudgetMs 是打洞预算（毫秒）；0 = 用服务端默认值。
	BudgetMs int `json:"budget_ms,omitempty"`
	// PeerFP 是被控端本次打洞的证书指纹，访问方据此固定对端身份。
	// 与 PeerReady 无关：它由被控端在 PeerReady（Reason="prepared"）里先交出来，
	// 服务端补齐到本帧后再回给访问方。
	PeerFP string `json:"peer_fp,omitempty"`
	// RemotePort 是访问方自己的公网映射端口（与 SelfPort 同值）。
	// 单独留一个字段是为了让协议自解释：Self* 是「你从哪来」，
	// Remote* 是「我看到的你」，两者在 NAT 后不一定相同。
	RemotePort uint16 `json:"remote_port,omitempty"`
}

// PeerPrepare 是服务端发给被控端的打洞指令。
type PeerPrepare struct {
	VisitID   uint32 `json:"visit_id"`
	ServiceID uint32 `json:"service_id"`
	PeerAddr  string `json:"peer_addr"`
	PeerPort  uint16 `json:"peer_port"`
	// SelfAddr / SelfPort 是调用方（访问方）的公网映射地址。
	SelfAddr   string   `json:"self_addr,omitempty"`
	SelfPort   uint16   `json:"self_port,omitempty"`
	Candidates []uint16 `json:"candidates,omitempty"`
	BudgetMs   int      `json:"budget_ms,omitempty"`
	// FP 是访问方打洞证书的指纹（该固定哪个对端身份）。
	FP string `json:"fp,omitempty"`
}

// PeerReady 是打洞结束后的回报。
type PeerReady struct {
	VisitID uint32 `json:"visit_id"`
	OK      bool   `json:"ok"`
	// Carrier 是最终选定的载体；OK=false 时通常是 relay。
	Carrier  string `json:"carrier"`
	SelfAddr string `json:"self_addr,omitempty"`
	SelfPort uint16 `json:"self_port,omitempty"`
	Reason   string `json:"reason,omitempty"`
	// FP 是本端打洞证书的指纹。打在 Reason="prepared" 的那次抢答里，
	// 让服务端在访问方开始打洞之前就拿到「该固定成谁」。
	FP string `json:"fp,omitempty"`
}

// StreamResume 是新载体上「从哪继续」的一条记录。
//
// 方向按「接收方视角」写：RecvOffset 是本端已经收到的字节数，
// 对端从该偏移之后续发，避免迁移时重复投递。
type StreamResume struct {
	ServiceID uint32 `json:"service_id"`
	// SID 是链路内的流号。同一个 service 可以有好多条并发流（多条公网连接），
	// 只有 ServiceID 无法区分它们 —— 续传偏移就会按错流对齐，所以必须带上。
	SID        uint32 `json:"sid"`
	RecvOffset uint64 `json:"recv_offset"`
}

// PathSwitch 声明切到另一条载体上的新链路。
type PathSwitch struct {
	// Epoch 单调递增，对端用它拒绝迟到的旧帧。
	Epoch uint64 `json:"epoch"`
	// Target 是目标载体 tag：relay | p2p。
	Target string `json:"target"`
	// Resume 是各类流在新载体上的续传位置。
	Resume []StreamResume `json:"resume,omitempty"`
}

// LinkHello 是数据面新载体上第一条双向流的首帧。
//
// 它取代旧载体上「每条 stream 自带 4 字节 service_id 头」的约定：
// 新载体上的流头改由 LinkHello 一次性声明，之后的流按 Streams 的顺序
// 复用同一份映射，省掉每流 4 字节与一次协商。
type LinkHello struct {
	Epoch uint64 `json:"epoch"`
	// ResumeToken 把这个新链路对回触发它的那次 PathSwitch。
	ResumeToken string `json:"resume_token,omitempty"`
	// Streams 是这条链路上已有的流及其续传位置。
	Streams []StreamResume `json:"streams,omitempty"`
}

// ============================================================================
// P1 直连信令（访客内核 ↔ 服务端 ↔ 被控端）
//
// 与 Go↔Go 的 visit 打洞不同，iOS 访客没有到服务端的持久控制连接。它用
// 一次性 direct ticket（由已登录会话向面板申请）另开一条 ALPN=qtun-direct/1
// 的 QUIC 连接，服务端把这条连接的 UDP 源地址当作访客的公网映射，向被控端
// 的持久控制连接下发 DirectPrepare，收到 Ready（带被控端证书指纹）后回
// DirectAnswer。访客与被控端随后在各自的同一个 UDP socket 上打洞、由访客
// Dial、被控端 Listen，直连上的 link 数据不再经过服务端。
// ============================================================================

// DirectALPN 是访客直连信令连接的 ALPN。
const DirectALPN = "qtun-direct/1"

// DirectTokenBase 是直连打洞的 token 前缀。
// 与访问打洞（0x56000000）分开，避免两套打洞流程在同一 transport 上串台。
const DirectTokenBase uint32 = 0x57000000

// 直连信令控制帧。
const (
	// FrameDirectHello：访客 → 服务端，出示一次性 direct ticket、访客打洞
	// 证书指纹与版本。
	FrameDirectHello uint8 = 0x21
	// FrameDirectAnswer：服务端 → 访客，给出被控端公网映射、候选端口窗、
	// 被控端证书指纹与访客自己的公网映射。
	FrameDirectAnswer uint8 = 0x22
	// FrameDirectPrepare：服务端 → 被控端，请它准备接受这位访客的直连。
	FrameDirectPrepare uint8 = 0x23
	// FrameDirectReady：被控端 → 服务端，回报「已准备」与本端证书指纹。
	FrameDirectReady uint8 = 0x24
)

// DirectHello 是访客连上直连信令口后的第一帧。
type DirectHello struct {
	// Ticket 是面板签发的一次性 direct ticket（32 字节随机数的 hex）。
	Ticket string `json:"ticket"`
	// FP 是访客本次打洞证书的 SPKI SHA-256 指纹。
	FP string `json:"fp"`
	// Version 是访客内核版本，仅用于日志与排障。
	Version string `json:"version,omitempty"`
	// LocalCandidates 是访客本机的局域网地址候选（"ip:port"，IPv4）。
	// 两端同处一个校园/公司网段时，经公网映射的 UDP 打洞常被对称
	// NAT 拦掉，但内网地址往往可以直达；服务端只做格式校验与转发，
	// 不解析也不探测这些地址。
	LocalCandidates []string `json:"local_candidates,omitempty"`
}

// DirectAnswer 是服务端对 DirectHello 的答复。
type DirectAnswer struct {
	DirectID uint32 `json:"direct_id"`
	OK       bool   `json:"ok"`
	Reason   string `json:"reason,omitempty"`

	DeviceID  string `json:"device_id,omitempty"`
	Service   string `json:"service,omitempty"`
	ServiceID uint32 `json:"service_id,omitempty"`

	// PeerAddr / PeerPort 是被控端的公网映射（服务端从被控端持久连接观察到）。
	PeerAddr string `json:"peer_addr,omitempty"`
	PeerPort uint16 `json:"peer_port,omitempty"`
	// PeerFP 是被控端打洞证书的指纹，访客据此固定对端身份。
	PeerFP string `json:"peer_fp,omitempty"`
	// SelfAddr / SelfPort 是访客自己在这条连接上的公网映射（服务端观察）。
	SelfAddr string `json:"self_addr,omitempty"`
	SelfPort uint16 `json:"self_port,omitempty"`
	// Candidates 是被控端的候选端口窗（NAT 端口预测）。
	Candidates []uint16 `json:"candidates,omitempty"`
	// PeerLocalCandidates 是被控端本机的局域网地址候选（由 DirectReady 带来）。
	PeerLocalCandidates []string `json:"peer_local_candidates,omitempty"`
	// BudgetMs 是打洞预算（毫秒）；0 = 用默认值。
	BudgetMs int `json:"budget_ms,omitempty"`
}

// DirectPrepare 是服务端下发给被控端的直连准备指令（走既有控制流）。
type DirectPrepare struct {
	DirectID  uint32 `json:"direct_id"`
	Service   string `json:"service"`
	ServiceID uint32 `json:"service_id"`
	// SelfAddr / SelfPort 是被控端自己的公网映射（让它在候选里剔除自己）。
	SelfAddr string `json:"self_addr"`
	SelfPort uint16 `json:"self_port"`
	// PeerAddr / PeerPort 是访客的公网映射（不可信提示，用于剔除与兜底）。
	PeerAddr string `json:"peer_addr"`
	PeerPort uint16 `json:"peer_port"`
	// Candidates 是访客的候选端口窗（NAT 端口预测）。
	Candidates []uint16 `json:"candidates,omitempty"`
	// PeerLocalCandidates 是访客本机的局域网地址候选（由 DirectHello 带来）。
	PeerLocalCandidates []string `json:"peer_local_candidates,omitempty"`
	// FP 是访客打洞证书的指纹。
	FP string `json:"fp"`
	// BudgetMs 是打洞预算（毫秒）。
	BudgetMs int `json:"budget_ms,omitempty"`
}

// DirectReady 是被控端对 DirectPrepare 的答复（走既有控制流）。
//
// 抢答理由固定为 Reason="prepared"，与 PeerReady 一样：被控端先交出
// 「我准备好了 + 我的证书指纹」，再在自己的 goroutine 里打洞/监听。
type DirectReady struct {
	DirectID uint32 `json:"direct_id"`
	OK       bool   `json:"ok"`
	Reason   string `json:"reason,omitempty"`
	// FP 是被控端打洞证书的指纹。
	FP string `json:"fp,omitempty"`
	// LocalCandidates 是被控端本机的局域网地址候选（"ip:port"，IPv4）。
	LocalCandidates []string `json:"local_candidates,omitempty"`
}
