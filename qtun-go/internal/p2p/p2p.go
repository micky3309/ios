// Package p2p 是「访问方 ↔ 被控端」之间的 UDP 打洞直连载体。
//
// 分工（P1）：
//
//   - 服务端只做信令：VisitRequest / VisitAck / PeerPrepare / PeerReady
//     把双方观察到的公网映射地址与打洞证书指纹交换过去，本身不转发数据；
//   - 两端在「自己那条 QUIC Transport 的同一个 UDP socket」上用 punch 互发
//     探针，谁先收到对端的包谁就赢（打洞能不能成立由 NAT 决定，代码只负责
//     把该发的包都发出去）；
//   - 打通之后，两端在这一对 UDP 五元组上直接开一条 QUIC 连接，承载字节流
//     （内部那条 link）与 QUIC datagram（UDP 隧道）。
//
// 为什么用自签证书 + 指纹固定：打洞拿到的是一条裸 UDP 通道，既没有公共 CA
// 参与，也没有服务端见证。身份只能由信令带过来（VisitRequest.FP /
// PeerReady.FP / VisitAck.PeerFP），对端据此校验对端证书的 SPKI 指纹 ——
// 这正是 tlsutil.ClientConfig 那套 pinning 的做法，只是把「服务器指纹」
// 换成了「对端指纹」。
package p2p

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"fmt"
	"net"
	"time"

	"github.com/quic-go/quic-go"

	"qtun/internal/link"
	"qtun/internal/logx"
	"qtun/internal/proto"
	"qtun/internal/punch"
	"qtun/internal/tlsutil"
)

const (
	// ALPN 是打洞直连的 ALPN。与机房链路（qtun/1）分开：两条连接的
	// 信任根不同（一条验服务端指纹，一条验对端指纹），混用一个 ALPN
	// 会让「验错证书」这种错误在日志里看不出是哪条路径。
	ALPN = "qtun-p2p/1"

	// DefaultBudget 是一次打洞的预算。验收要求 3–5 秒内要么直连成功、
	// 要么明确退回 relay，所以默认给 4 秒（探针间隔 200ms，共约 20 轮）。
	DefaultBudget = 4 * time.Second

	// ProbeInterval 是探针发送间隔。
	ProbeInterval = 200 * time.Millisecond

	// MaxIncomingStreams 是打洞连接上允许的对端流上限。与客户端一致：
	// 被穿设备比 VPS 小，不该为用不到的额度冒被撑爆的风险。
	MaxIncomingStreams = 256

	// dialRetry 是 Dial 的重试间隔。对端的 QUIC 监听可能比本端 Dial
	// 晚几毫秒建起来（它在自己打洞成功之后才 Listen），QUIC 会重传，
	// 但重传间隔是 1s 级，主动重试能把切换延迟压到百毫秒级。
	// 建链优化：300ms → 150ms，把打洞成功到 QUIC 握手完成之间的空等再砍一半。
	dialRetry = 150 * time.Millisecond
)

// Identity 是本端一次打洞用的临时身份（自签证书 + 指纹）。
//
// 每次访问新建一份：证书只活一次会话，指纹随信令交换。这样即使某次
// 指纹泄露，也无法用于下一次访问。
type Identity struct {
	// Cert 是加载好的证书链，服务端侧（Listen 的一方）用它出示身份。
	Cert *tls.Certificate
	// FP 是 SPKI SHA-256 指纹（"sha256:…"），信令里传这个值。
	FP string
}

// NewIdentity 生成一份打洞临时身份，有效期 24 小时。
func NewIdentity() (*Identity, error) {
	pair, err := tlsutil.GenerateSelfSigned([]string{"qtun-p2p", "localhost"}, 24*time.Hour)
	if err != nil {
		return nil, fmt.Errorf("p2p: 生成打洞证书失败: %w", err)
	}
	cert, err := tls.X509KeyPair(pair.CertPEM, pair.KeyPEM)
	if err != nil {
		return nil, fmt.Errorf("p2p: 加载打洞证书失败: %w", err)
	}
	if len(cert.Certificate) == 0 {
		return nil, errors.New("p2p: 打洞证书链为空")
	}
	leaf, err := x509.ParseCertificate(cert.Certificate[0])
	if err != nil {
		return nil, fmt.Errorf("p2p: 解析打洞证书失败: %w", err)
	}
	return &Identity{Cert: &cert, FP: tlsutil.Fingerprint(leaf)}, nil
}

// serverConfig 是 Listen 一侧的 tls.Config（出示自己的临时证书）。
func (id *Identity) serverConfig() *tls.Config {
	return &tls.Config{
		Certificates: []tls.Certificate{*id.Cert},
		MinVersion:   tls.VersionTLS13,
		NextProtos:   []string{ALPN},
		// TLS 1.3 下客户端只有被服务端索要证书时才会出示：不主动要，
		// 对端就永远没有证书可校验。
		ClientAuth: tls.RequestClientCert,
	}
}

// clientConfig 是 Dial 一侧的 tls.Config：按信令带来的指纹固定对端身份。
//
// wantFP 为空时一律拒绝 —— 没有指纹就没有身份，宁可打洞失败退回 relay，
// 也不要在「不知道对端是谁」的 UDP 通道上跑数据。
func (id *Identity) clientConfig(wantFP string) (*tls.Config, error) {
	if wantFP == "" {
		return nil, errors.New("p2p: 缺少对端证书指纹，拒绝不固定身份的打洞连接")
	}
	return &tls.Config{
		// Dial 一侧也要出示自己的临时证书：Listen 一侧拿它跟信令里
		// 传来的指纹比对。不出示就没法验身份（此前会以
		// "peer fingerprint mismatch" 被对端关掉）。
		Certificates:       []tls.Certificate{*id.Cert},
		MinVersion:         tls.VersionTLS13,
		NextProtos:         []string{ALPN},
		InsecureSkipVerify: true, // 由 VerifyPeerCertificate 接管
		VerifyPeerCertificate: func(rawCerts [][]byte, _ [][]*x509.Certificate) error {
			if len(rawCerts) == 0 {
				return errors.New("p2p: 对端未提供证书")
			}
			cert, err := x509.ParseCertificate(rawCerts[0])
			if err != nil {
				return fmt.Errorf("p2p: 解析对端证书失败: %w", err)
			}
			return tlsutil.VerifyFingerprint(cert, wantFP)
		},
	}, nil
}

// Carrier 是打洞成功后跑在 UDP 上的 QUIC 连接构成的数据面载体。
//
// 它同时实现 link.Opener / link.Accepter / link.Carrier 需要的全部方法，
// 所以链路层看到的就是「又一个载体」，与 relay 没有区别。
type Carrier struct {
	conn *quic.Conn
}

// NewCarrier 把一条已建立的 QUIC 连接包成载体。
func NewCarrier(conn *quic.Conn) *Carrier { return &Carrier{conn: conn} }

// Tag 返回载体名（relay | p2p）。
func (c *Carrier) Tag() string { return proto.CarrierP2P }

// OpenStream 在打洞连接上开一条新流。
func (c *Carrier) OpenStream(ctx context.Context) (*quic.Stream, error) {
	return c.conn.OpenStreamSync(ctx)
}

// AcceptStream 接受对端在打洞连接上开的新流。
func (c *Carrier) AcceptStream(ctx context.Context) (*quic.Stream, error) {
	return c.conn.AcceptStream(ctx)
}

// SendDatagram 发一个不可靠数据报（UDP 隧道的载体）。
func (c *Carrier) SendDatagram(b []byte) error { return c.conn.SendDatagram(b) }

// ReceiveDatagram 收一个不可靠数据报。
func (c *Carrier) ReceiveDatagram(ctx context.Context) ([]byte, error) {
	return c.conn.ReceiveDatagram(ctx)
}

// RTT 返回这条直连连接当前测到的 RTT（平滑值优先，没有就用最近一次采样）。
// 用于把「中继 vs 直连」的时延对比打进日志。
func (c *Carrier) RTT() time.Duration {
	if c == nil || c.conn == nil {
		return 0
	}
	st := c.conn.ConnectionStats()
	if st.SmoothedRTT > 0 {
		return st.SmoothedRTT
	}
	return st.LatestRTT
}

// Close 关闭打洞连接。
func (c *Carrier) Close(reason string) {
	if c == nil || c.conn == nil {
		return
	}
	_ = c.conn.CloseWithError(0, reason)
}

// Done 返回载体关闭信号：对端关闭、空闲超时或本地 Close 时触发。
// 直连内核用它感知链路中途失效并通知调用方回退中继。
func (c *Carrier) Done() <-chan struct{} {
	if c == nil || c.conn == nil {
		ch := make(chan struct{})
		close(ch)
		return ch
	}
	return c.conn.Context().Done()
}

// RemoteAddr 返回对端地址（日志/诊断用）。
func (c *Carrier) RemoteAddr() net.Addr {
	if c == nil || c.conn == nil {
		return nil
	}
	return c.conn.RemoteAddr()
}

// 编译期断言：打洞载体能被链路层直接使用。
var (
	_ link.Opener   = (*Carrier)(nil)
	_ link.Accepter = (*Carrier)(nil)
)

// Cands 把「对端映射地址 + 候选端口窗」展开成待打洞地址列表。
//
// addr 必须是 IP 字面量（服务端观察到的是 IP，不是域名）；解析不出来的
// 直接返回错误，避免朝一个空地址列表打洞、白等一整个预算。
//
// ports 里与 port 重复的会被去掉；port 本身始终在列表里（NAT 分配的第一个
// 端口就是它）。
func Cands(addr string, port uint16, ports []uint16) ([]net.Addr, error) {
	ip := net.ParseIP(addr)
	if ip == nil {
		return nil, fmt.Errorf("p2p: 对端地址 %q 不是 IP 字面量", addr)
	}
	seen := make(map[uint16]struct{}, len(ports)+1)
	out := make([]net.Addr, 0, len(ports)+1)
	add := func(p uint16) {
		if p == 0 {
			return
		}
		if _, ok := seen[p]; ok {
			return
		}
		seen[p] = struct{}{}
		out = append(out, &net.UDPAddr{IP: ip, Port: int(p)})
	}
	add(port)
	for _, p := range ports {
		add(p)
	}
	return out, nil
}

// Predict 按 punch.PortPredictWindow 为映射端口生成候选窗。
func Predict(port uint16) []uint16 { return punch.PredictWindow(port, punch.PortPredictWindow) }

// Punch 朝对端候选地址打洞。
//
// mux 必须是本端 Transport 上的那个非 QUIC 收包扇出器（单例）：探针的
// 回包也要靠它收，另开一个消费者会抢包。
func Punch(ctx context.Context, mux *punch.Mux, addrs []net.Addr, token uint32, budget time.Duration) punch.Result {
	if budget <= 0 {
		budget = DefaultBudget
	}
	return punch.PunchWithMux(ctx, mux, punch.Options{
		PeerAddrs: addrs,
		Token:     token,
		Deadline:  time.Now().Add(budget),
		Interval:  ProbeInterval,
	})
}

// Dial 在打洞成功的 socket 上向对端开一条 QUIC 连接（发起方）。
//
// 会重试：本端打洞成功不代表对端已经进了 Listen，而 QUIC 的初始包丢了
// 只会按自身定时器重传（1s 级）。这里 300ms 重试一次，把切换延迟压住。
func Dial(ctx context.Context, tr *quic.Transport, id *Identity, peer net.Addr, wantFP string) (*Carrier, error) {
	tlsCfg, err := id.clientConfig(wantFP)
	if err != nil {
		return nil, err
	}
	var lastErr error
	for {
		conn, err := tr.Dial(ctx, peer, tlsCfg, quicConfig())
		if err == nil {
			return &Carrier{conn: conn}, nil
		}
		lastErr = err
		select {
		case <-ctx.Done():
			return nil, fmt.Errorf("p2p: 向 %s 建连失败: %w", peer, errors.Join(lastErr, ctx.Err()))
		case <-time.After(dialRetry):
		}
	}
}

// Listen 在打洞成功的 socket 上等对端打进来的 QUIC 连接（被叫方）。
//
// 必须校验来源地址：这个 socket 同时在承载机房链路与探针，任何别的源
// 都可能是反射/串台，直接丢弃重等。
func Listen(ctx context.Context, tr *quic.Transport, id *Identity, peer net.Addr, wantFP string) (*Carrier, error) {
	if peer == nil {
		return nil, errors.New("p2p: 缺少对端地址，拒绝接受打洞连接")
	}
	return ListenAny(ctx, tr, id, []net.Addr{peer}, wantFP)
}

// ListenAny 与 Listen 相同，但允许来自 peers 中任意一个地址的 QUIC 连接。
//
// 用于被控端同时给出公网映射与局域网候选的场景：访客可能从任意一个
// 候选地址打进来（内网直连或 NAT 打洞成功），来源校验对候选集合放行，
// 证书指纹仍按 wantFP 强制固定。
func ListenAny(ctx context.Context, tr *quic.Transport, id *Identity, peers []net.Addr, wantFP string) (*Carrier, error) {
	if wantFP == "" {
		return nil, errors.New("p2p: 缺少对端证书指纹，拒绝接受打洞连接")
	}
	if len(peers) == 0 {
		return nil, errors.New("p2p: 缺少对端候选地址，拒绝接受打洞连接")
	}
	ln, err := tr.Listen(id.serverConfig(), quicConfig())
	if err != nil {
		return nil, fmt.Errorf("p2p: 打洞 QUIC 监听失败: %w", err)
	}
	defer func() { _ = ln.Close() }()

	for {
		conn, err := ln.Accept(ctx)
		if err != nil {
			return nil, fmt.Errorf("p2p: 等待对端打洞连接失败: %w", err)
		}
		allowed := false
		for _, peer := range peers {
			if sameAddr(conn.RemoteAddr(), peer) {
				allowed = true
				break
			}
		}
		if !allowed {
			_ = conn.CloseWithError(0, "not the punched peer")
			continue
		}
		// 服务端侧没有 pinning 钩子（TLS 服务端不校验证书），所以在
		// 握手完成之后自己再比一次指纹 —— 不合格的连接立刻关掉，一个字节
		// 的应用数据都不会进来。
		if err := verifyPeerFP(conn, wantFP); err != nil {
			got := "<none>"
			if pcs := conn.ConnectionState().TLS.PeerCertificates; len(pcs) > 0 {
				got = tlsutil.Fingerprint(pcs[0])
			}
			_ = conn.CloseWithError(0, "peer fingerprint mismatch")
			return nil, fmt.Errorf("p2p: 对端指纹校验失败（remote=%s want=%s got=%s）: %w",
				conn.RemoteAddr(), wantFP, got, err)
		}
		return &Carrier{conn: conn}, nil
	}
}

// verifyPeerFP 校验已建连的对端证书指纹。
func verifyPeerFP(conn *quic.Conn, wantFP string) error {
	st := conn.ConnectionState().TLS
	if len(st.PeerCertificates) == 0 {
		return errors.New("p2p: 对端未出示证书")
	}
	return tlsutil.VerifyFingerprint(st.PeerCertificates[0], wantFP)
}

// sameAddr 判断两个地址是否是同一个 IP:port（忽略 IP 表示形式的差异）。
func sameAddr(a, b net.Addr) bool {
	if a == nil || b == nil {
		return false
	}
	ua, ok1 := asUDP(a)
	ub, ok2 := asUDP(b)
	if !ok1 || !ok2 {
		return a.String() == b.String()
	}
	return ua.Port == ub.Port && ua.IP.Equal(ub.IP)
}

func asUDP(a net.Addr) (*net.UDPAddr, bool) {
	switch v := a.(type) {
	case *net.UDPAddr:
		return v, true
	}
	u, err := net.ResolveUDPAddr("udp", a.String())
	if err != nil {
		return nil, false
	}
	return u, true
}

// quicConfig 是打洞连接的 QUIC 参数。
//
// datagram 必须显式打开（QUIC 默认没有 datagram 扩展），UDP 隧道
// 靠它走；其余给一个够用但不夸张的窗口。
//
// 空闲超时与保活 deliberately 调小：P2P 链路被阻断（丢包/UDP 被封/切网）
// 时，两端无法收到对端任何包，QUIC 会在 min(双方 MaxIdleTimeout) 后关闭
// 连接，直连内核的 watchLink 立刻上报 relay_fallback，iOS 侧随即切回
// QTGW 中继（P5 要求 3–5 秒内恢复远控）。本端 KeepAlivePeriod=1s 发送
// ack-eliciting 的 PING，对端必回 ACK，因此即使对端保活间隔仍是 10s，
// 静止画面下也有持续往返包；3s 空闲窗口可吸收偶发丢包（连续 3 个 PING
// 未获 ACK 才判死），旧版对端（30s/10s）协商时取较小值 3s，iOS 无需重装。
func quicConfig() *quic.Config {
	return &quic.Config{
		MaxIdleTimeout:        3 * time.Second,
		KeepAlivePeriod:       time.Second,
		MaxIncomingStreams:    MaxIncomingStreams,
		EnableDatagrams:       true,
		MaxIncomingUniStreams: -1,
	}
}

// LogCarrier 把载体的诊断信息写进日志（打洞结果统一格式，便于 grep）。
func LogCarrier(log *logx.Logger, tag string, car *Carrier, extra string) {
	if log == nil {
		return
	}
	peer := ""
	if car != nil {
		if a := car.RemoteAddr(); a != nil {
			peer = a.String()
		}
	}
	log.Infof("%s: carrier=%s peer=%s %s", tag, proto.CarrierP2P, peer, extra)
}
