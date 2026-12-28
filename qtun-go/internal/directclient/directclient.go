// Package directclient 是「访客侧直连内核」：给 iOS（以及任何非 qtun-client
// 的访客端）复用 P1 直连协议的最小 Go 实现。
//
// 职责边界（为什么单独一个包，而不是复用 internal/client）：
//
//  1. internal/client 带着整套被控端/托盘/配置/中继逻辑（Windows 服务、GUI、
//     watch、visit、punch-on-register...），gomobile 绑到 iOS 会拖进一堆用不到
//     的依赖和 goroutine。这里只依赖 proto / p2p / punch / link / tlsutil /
//     relay / logx —— 与协议相关的包各只有一份实现。
//
//  2. 对外只暴露「Start → 拿到 127.0.0.1:随机端口 → Stop」三件事。调用方
//     （Swift 的 XtunTunnel）只管：
//     - 从面板 /api/v1/direct-tickets 拿一次性票据 + 服务端指纹；
//     - Start(cfg) 成功 → 把 QDSK 的 TCP 连接接到 LocalPort；
//     - Start 失败 / 超时 → 立刻走 QTGW 中继（relay_fallback=true）；
//     - 断开时 Stop()。
//
//  3. 不做重试、不做回退：直连是「一次性尝试」，3~5 秒内成不了就交给中继。
//     回退策略在调用方（iOS XtunTunnel），这样中继链路永远不受直连失败影响。
//
// 安全：cfg.Ticket 是唯一凭据，本包任何日志/错误信息都不打印票据内容；
// 对端证书指纹由 p2p.Dial 的 wantFP 强制 pin（见 p2p.go verifyPeerFP）。
package directclient

import (
	"context"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/quic-go/quic-go"

	"qtun/internal/link"
	"qtun/internal/logx"
	"qtun/internal/p2p"
	"qtun/internal/proto"
	"qtun/internal/punch"
	"qtun/internal/relay"
	"qtun/internal/tlsutil"
)

// Version 是内核版本串，写进 DirectHello.Version 与状态 JSON，排障时看。
const Version = "xtundirect/0.1.0"

const (
	// defaultBudget 是打洞默认预算（与 qtun-server 的 directBudget、被控端
	// p2p.DefaultBudget 一致）。
	defaultBudget = 3 * time.Second
	// defaultStartTimeout 是 Start 的总时限（信令 + 打洞 + QUIC + link）。
	// iOS 侧会用 StartTimeoutMs 把它压到 3~5 秒，保证启动不卡 UI。
	defaultStartTimeout = 8 * time.Second
	// defaultIdleTimeout 是单条本地 TCP 连接的空闲上限：远端桌面（QDSK）
	// 自己有心跳，30 分钟没有字节就当作死连接清理，与被控端 visitServeIdle 一致。
	defaultIdleTimeout = 30 * time.Minute
	// localDialTimeout 是拿到本地连接后向 link 开流的超时。
	localDialTimeout = 5 * time.Second
)

// Config 是 Start 的入参（JSON 字段名即 iOS 侧传的键）。
type Config struct {
	// Server 是 qtun-server 的 UDP 地址（host:port），直连信令入口。
	Server string `json:"server"`
	// ServerName 是信令 TLS 的 SNI；可空，默认从 Server 取 host（自签证书
	// 只做指纹 pin，不依赖 SNI）。
	ServerName string `json:"server_name,omitempty"`
	// ServerFP 是 qtun-server 证书 SPKI SHA-256 指纹（带不带 sha256: 均可，
	// 取自 /api/v1/direct-tickets 的 cert_sha256）。
	ServerFP string `json:"server_fp"`
	// Ticket 是面板签发的一次性 direct ticket（64 位 hex）。
	Ticket string `json:"ticket"`
	// ServiceID 是被控端服务 id（生产 xdesk=3）。
	ServiceID uint32 `json:"service_id"`
	// BudgetMs 是打洞预算（毫秒）；0 用服务端 DirectAnswer 给的值。
	BudgetMs int `json:"budget_ms,omitempty"`
	// StartTimeoutMs 是总启动时限（毫秒）；0 用 8 秒。
	StartTimeoutMs int `json:"start_timeout_ms,omitempty"`
	// IdleTimeoutMs 是单条本地连接空闲上限（毫秒）；0 用 30 分钟。
	IdleTimeoutMs int `json:"idle_timeout_ms,omitempty"`
	// LocalListen 是本地 TCP 监听地址；空则 127.0.0.1:0（随机端口）。
	LocalListen string `json:"local_listen,omitempty"`
	// LogLevel 是 debug/info/warn/error；空则 info。
	LogLevel string `json:"log_level,omitempty"`
	// Version 是调用方内核版本串，原样写进 DirectHello.Version（可空）。
	Version string `json:"version,omitempty"`
}

// Status 是内核状态快照（Status() 以 JSON 返回）。
type Status struct {
	OK            bool    `json:"ok"`             // 是否已建立 carrier=p2p 的本机监听
	Running       bool    `json:"running"`        // 本机监听是否还在
	Carrier       string  `json:"carrier"`        // "p2p" / "relay" / ""
	Peer          string  `json:"peer,omitempty"` // 直连对端 ip:port
	RTTMs         float64 `json:"rtt_ms"`
	LocalAddr     string  `json:"local_addr,omitempty"`
	LocalPort     int     `json:"local_port"`
	ServiceID     uint32  `json:"service_id,omitempty"`
	Service       string  `json:"service,omitempty"`
	DeviceID      string  `json:"device_id,omitempty"`
	DirectID      uint32  `json:"direct_id,omitempty"`
	RelayFallback bool    `json:"relay_fallback"` // 直连不可用、调用方应走 QTGW 中继
	Sessions      int     `json:"sessions"`       // 当前活跃本地连接数
	TotalSessions uint64  `json:"total_sessions"`
	UptimeMs      int64   `json:"uptime_ms,omitempty"`
	Error         string  `json:"error,omitempty"`
	Version       string  `json:"version"`
}

// Error 是 Start 失败时的错误类型；Reason 是给调用方看的短原因（不含票据）。
type Error struct {
	Stage  string // config / signaling / rejected / punch / quic / link / listen
	Reason string
	Err    error
}

func (e *Error) Error() string {
	if e.Err != nil {
		return fmt.Sprintf("直连失败[%s]: %s: %v", e.Stage, e.Reason, e.Err)
	}
	return fmt.Sprintf("直连失败[%s]: %s", e.Stage, e.Reason)
}

func (e *Error) Unwrap() error { return e.Err }

// Client 是一次已建立的直连内核（一个本机 127.0.0.1 监听端口）。
type Client struct {
	cfg Config
	log *logx.Logger

	ctx    context.Context
	cancel context.CancelFunc

	udp     *net.UDPConn
	tr      *quic.Transport
	mux     *punch.Mux
	muxStop context.CancelFunc
	car     *p2p.Carrier
	lnk     *link.Link
	ln      net.Listener
	peer    net.Addr
	direct  proto.DirectAnswer
	port    int

	sessions atomic.Int64
	total    atomic.Uint64
	started  time.Time
	closed   atomic.Bool
	stopOnce sync.Once
	wg       sync.WaitGroup

	failMu  sync.Mutex
	failMsg string

	connsMu sync.Mutex
	conns   map[net.Conn]struct{}
}

// Start 同步完成：解析配置 → 一次性票据信令 → UDP 打洞 → 指纹 pin 的 QUIC
// 握手 → link → 本机 127.0.0.1 随机端口监听。成功才返回 (c, nil)；任何一步
// 失败都清理干净并返回 *Error，调用方据此立刻回退 QTGW 中继。
func Start(ctx context.Context, cfg Config) (*Client, error) {
	cfg.Server = strings.TrimSpace(cfg.Server)
	cfg.ServerFP = tlsutil.NormalizeFingerprint(cfg.ServerFP)
	cfg.Ticket = strings.ToLower(strings.TrimSpace(cfg.Ticket))

	if err := validateConfig(&cfg); err != nil {
		return nil, &Error{Stage: "config", Reason: err.Error()}
	}
	lvl := parseLevel(cfg.LogLevel)
	log := logx.New("xtundirect", lvl)

	timeout := defaultStartTimeout
	if cfg.StartTimeoutMs > 0 {
		timeout = time.Duration(cfg.StartTimeoutMs) * time.Millisecond
	}
	sctx, scancel := context.WithTimeout(ctx, timeout)
	defer scancel()

	// 0. 解析服务端地址（决定本地 socket 绑回环还是通配）。
	serverAddr, err := net.ResolveUDPAddr("udp", cfg.Server)
	if err != nil {
		return nil, &Error{Stage: "config", Reason: "服务端地址不合法", Err: err}
	}
	serverName := cfg.ServerName
	if serverName == "" {
		serverName = serverAddr.IP.String()
	}

	// 1. 一个 UDP socket 承载信令 QUIC、打洞探针和最终直连 QUIC（与被控端
	//    「打洞 mux 与持久控制连接共享同一个 UDP transport」同理：服务端
	//    从这条连接观察到的公网映射才和打洞源端口一致）。
	//
	// 服务端在回环（单测/本机联调）时只绑回环地址，避免 Windows 防火墙
	// 按新生成的测试可执行文件路径反复弹「允许访问」；生产连公网服务器时
	// 绑双栈通配（[::]:0）：同一 socket 既能连 v4 服务端，也能把本机 IPv6
	// 局域网/同蜂窝候选（2000::/3、ULA）打给对端并收发 v6 打洞包。
	var udp *net.UDPConn
	if serverAddr.IP != nil && serverAddr.IP.IsLoopback() {
		if serverAddr.IP.To4() != nil {
			udp, err = net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
		} else {
			udp, err = net.ListenUDP("udp6", &net.UDPAddr{IP: net.IPv6loopback, Port: 0})
		}
	} else {
		udp, err = net.ListenUDP("udp", &net.UDPAddr{Port: 0})
	}
	if err != nil {
		return nil, &Error{Stage: "signaling", Reason: "绑定本地 UDP 失败", Err: err}
	}
	tr := &quic.Transport{Conn: udp}
	cleanup := func() {
		_ = tr.Close()
		_ = udp.Close()
	}

	idv, err := p2p.NewIdentity()
	if err != nil {
		cleanup()
		return nil, &Error{Stage: "signaling", Reason: "生成本端打洞证书失败", Err: err}
	}

	// 2. 连服务端直连信令口（ALPN qtun-direct/1），pin 服务端证书指纹。
	log.Infof("直连内核启动: server=%s service_id=%d 总时限=%s", cfg.Server, cfg.ServiceID, timeout)

	// 本机 UDP socket 的本地端口 + 本机局域网 IPv4 地址 = 局域网候选。
	// 同校园网/同网段时对端可以直接打到这个地址，不依赖 NAT 打洞。
	selfLocal := p2p.LocalCandidates(udp.LocalAddr().(*net.UDPAddr).Port)
	hello := proto.DirectHello{
		Ticket:          cfg.Ticket,
		FP:              idv.FP,
		Version:         Version + " " + cfg.Version,
		LocalCandidates: selfLocal,
	}
	ans, sigConn, err := directHello(sctx, tr, serverAddr, serverName, cfg.ServerFP, hello)
	if err != nil {
		cleanup()
		return nil, err
	}
	// 服务端在 DirectAnswer 后会等访客 FIN（≤2s）再关连接；立即清掉。
	if sigConn != nil {
		_ = sigConn.CloseWithError(0, "direct signaling done")
	}

	// 3. 同一 socket 上打洞（token 由 DirectID 决定，两端一致）。
	muxCtx, muxCancel := context.WithCancel(context.Background())
	mux := punch.NewMux(muxCtx, punch.NewTransportIO(tr.WriteTo, tr.ReadNonQUICPacket))
	cleanup2 := func() {
		mux.Close()
		muxCancel()
		cleanup()
	}

	addrs, err := p2p.Cands(ans.PeerAddr, ans.PeerPort, ans.Candidates)
	if err != nil || len(addrs) == 0 {
		cleanup2()
		return nil, &Error{Stage: "punch", Reason: "服务端返回的对端候选无效", Err: err}
	}
	// 本端映射不能进候选：打自己只会收到自己发的探针。
	if self := net.JoinHostPort(ans.SelfAddr, strconv.Itoa(int(ans.SelfPort))); ans.SelfAddr != "" {
		f := addrs[:0]
		for _, a := range addrs {
			if a.String() != self {
				f = append(f, a)
			}
		}
		addrs = f
	}
	if len(addrs) == 0 {
		cleanup2()
		return nil, &Error{Stage: "punch", Reason: "候选地址剔除本端映射后为空"}
	}
	// 对端的局域网候选（DirectReady → 服务端转发到 DirectAnswer）。
	beforeLocal := len(addrs)
	addrs = p2p.AppendCandidateAddrs(addrs, ans.PeerLocalCandidates)
	// 自己的局域网候选也不能进目标列表：同机测试或地址重合时会打到自己。
	if len(selfLocal) > 0 {
		own := make(map[string]struct{}, len(selfLocal))
		for _, s := range selfLocal {
			own[s] = struct{}{}
		}
		f := addrs[:0]
		for _, a := range addrs {
			if _, isOwn := own[a.String()]; isOwn {
				continue
			}
			f = append(f, a)
		}
		addrs = f
	}
	budget := defaultBudget
	if ans.BudgetMs > 0 {
		budget = time.Duration(ans.BudgetMs) * time.Millisecond
	}
	if cfg.BudgetMs > 0 {
		budget = time.Duration(cfg.BudgetMs) * time.Millisecond
	}
	token := proto.DirectTokenBase | (ans.DirectID & 0xFFFF)

	log.Infof("直连信令完成: direct_id=%d service=%q(%d) 对端=%s:%d 候选=%d 个（其中局域网 %d 个） 预算=%s",
		ans.DirectID, ans.Service, ans.ServiceID, ans.PeerAddr, ans.PeerPort, len(addrs), len(addrs)-beforeLocal, budget)

	res := p2p.Punch(sctx, mux, addrs, token, budget)
	peer := res.Peer
	if !res.Direct || peer == nil {
		// 打洞没撞上时仍 Dial 一次：被控端在 Listen 侧等我们（与 P1 测试、
		// 访客侧 negotiate 相同），给对称型/单边可见 NAT 最后一次机会。
		peer = addrs[0]
		log.Infof("直连打洞未成功（%s），仍尝试直连 %s", res.Reason, peer)
	}

	// 4. QUIC 直连（ALPN qtun/1）并强制 pin 被控端证书指纹。
	car, err := p2p.Dial(sctx, tr, idv, peer, ans.PeerFP)
	if err != nil {
		cleanup2()
		return nil, &Error{Stage: "quic", Reason: "直连 QUIC 握手/指纹校验失败", Err: err}
	}
	if car.Tag() != proto.CarrierP2P {
		car.Close("carrier mismatch")
		cleanup2()
		return nil, &Error{Stage: "quic", Reason: "载体不是 p2p: " + car.Tag()}
	}

	// 5. link 多路复用。
	lnk, err := link.Open(sctx, car, log)
	if err != nil {
		car.Close("link open failed")
		cleanup2()
		return nil, &Error{Stage: "link", Reason: "直连上建立 link 失败", Err: err}
	}

	// 6. 本地 TCP 监听（只绑 127.0.0.1）。
	listenAddr := cfg.LocalListen
	if listenAddr == "" {
		listenAddr = "127.0.0.1:0"
	}
	ln, err := net.Listen("tcp", listenAddr)
	if err != nil {
		lnk.Close()
		car.Close("listen failed")
		cleanup2()
		return nil, &Error{Stage: "listen", Reason: "本地监听失败", Err: err}
	}
	port := 0
	if ta, ok := ln.Addr().(*net.TCPAddr); ok {
		port = ta.Port
	}
	if port == 0 {
		ln.Close()
		lnk.Close()
		car.Close("listen failed")
		cleanup2()
		return nil, &Error{Stage: "listen", Reason: "本地监听端口不是 TCP 端口"}
	}

	c := &Client{
		cfg:     cfg,
		log:     log,
		udp:     udp,
		tr:      tr,
		mux:     mux,
		muxStop: muxCancel,
		car:     car,
		lnk:     lnk,
		ln:      ln,
		peer:    car.RemoteAddr(),
		direct:  ans,
		port:    port,
		started: time.Now(),
		conns:   make(map[net.Conn]struct{}),
	}
	_ = muxCtx
	c.ctx, c.cancel = context.WithCancel(context.Background())
	// 停止时统一收尾：取消 ctx → 关监听 → 关 link/carrier → 关打洞 mux/传输。
	go func() {
		<-c.ctx.Done()
		c.closeResources()
	}()
	c.wg.Add(1)
	go c.acceptLoop()
	c.wg.Add(1)
	go c.watchLink()

	log.Infof("直连建立: carrier=%s peer=%s rtt=%s 本地=%s service=%q(%d) device=%s direct_id=%d",
		car.Tag(), car.RemoteAddr(), car.RTT(), ln.Addr().String(), ans.Service, ans.ServiceID, ans.DeviceID, ans.DirectID)
	return c, nil
}

// directHello 发起信令连接并返回 DirectAnswer。成功时也返回信令连接，调用方
// 负责关掉；失败时返回 *Error（不包含票据）。
func directHello(ctx context.Context, tr *quic.Transport, serverAddr *net.UDPAddr, serverName, serverFP string, hello proto.DirectHello) (proto.DirectAnswer, *quic.Conn, error) {
	var ans proto.DirectAnswer
	tlsCfg := tlsutil.ClientConfigALPN(serverName, serverFP, proto.DirectALPN)
	conn, err := tr.Dial(ctx, serverAddr, tlsCfg, &quic.Config{
		MaxIdleTimeout:       30 * time.Second,
		HandshakeIdleTimeout: 5 * time.Second,
		EnableDatagrams:      true,
	})
	if err != nil {
		return ans, nil, &Error{Stage: "signaling", Reason: "连接直连信令口失败", Err: err}
	}
	st, err := conn.OpenStreamSync(ctx)
	if err != nil {
		_ = conn.CloseWithError(0, "open stream failed")
		return ans, nil, &Error{Stage: "signaling", Reason: "打开信令流失败", Err: err}
	}
	// 写/读都受总时限约束（ctx 到点后流操作返回错误）。
	_ = st.SetDeadline(time.Now().Add(10 * time.Second))
	if err := proto.WriteJSON(st, proto.FrameDirectHello, hello); err != nil {
		_ = conn.CloseWithError(0, "write hello failed")
		return ans, nil, &Error{Stage: "signaling", Reason: "发送 DirectHello 失败", Err: err}
	}
	typ, payload, err := proto.ReadFrame(st)
	if err != nil {
		_ = conn.CloseWithError(0, "read answer failed")
		return ans, nil, &Error{Stage: "signaling", Reason: "读取 DirectAnswer 失败", Err: err}
	}
	if typ != proto.FrameDirectAnswer {
		_ = conn.CloseWithError(0, "bad answer frame")
		return ans, nil, &Error{Stage: "signaling", Reason: "期望 DirectAnswer，收到 " + proto.FrameName(typ)}
	}
	if err := json.Unmarshal(payload, &ans); err != nil {
		_ = conn.CloseWithError(0, "bad answer json")
		return ans, nil, &Error{Stage: "signaling", Reason: "解析 DirectAnswer 失败", Err: err}
	}
	// 读完立刻关流，让服务端尽快收尾。
	_ = st.Close()
	if !ans.OK {
		_ = conn.CloseWithError(0, "direct rejected")
		reason := ans.Reason
		if reason == "" {
			reason = "unknown"
		}
		return ans, nil, &Error{Stage: "rejected", Reason: "服务端拒绝直连: " + reason}
	}
	if ans.PeerAddr == "" || ans.PeerPort == 0 || ans.PeerFP == "" || ans.ServiceID == 0 {
		_ = conn.CloseWithError(0, "incomplete answer")
		return ans, nil, &Error{Stage: "signaling", Reason: "DirectAnswer 缺少对端/服务字段"}
	}
	return ans, conn, nil
}

// validateConfig 校验必填项；不打印票据内容。
func validateConfig(cfg *Config) error {
	if cfg.Server == "" {
		return errors.New("缺少 server")
	}
	if cfg.ServerFP == "" {
		return errors.New("缺少 server_fp")
	}
	if cfg.Ticket == "" {
		return errors.New("缺少 ticket")
	}
	raw, err := hex.DecodeString(cfg.Ticket)
	if err != nil || len(raw) != 32 {
		return errors.New("ticket 不是 64 位 hex")
	}
	if cfg.ServiceID == 0 {
		return errors.New("缺少 service_id")
	}
	return nil
}

func parseLevel(s string) logx.Level {
	switch strings.ToLower(strings.TrimSpace(s)) {
	case "debug":
		return logx.Debug
	case "warn", "warning":
		return logx.Warn
	case "error":
		return logx.Error
	default:
		return logx.Info
	}
}

// LocalPort 返回本机监听的 TCP 端口（QDSK 连 127.0.0.1:LocalPort）。
func (c *Client) LocalPort() int { return c.port }

// Status 返回当前状态快照。
func (c *Client) Status() Status {
	st := Status{
		Version:       Version,
		ServiceID:     c.direct.ServiceID,
		Service:       c.direct.Service,
		DeviceID:      c.direct.DeviceID,
		DirectID:      c.direct.DirectID,
		Sessions:      int(c.sessions.Load()),
		TotalSessions: c.total.Load(),
	}
	if c.closed.Load() {
		st.RelayFallback = true
		c.failMu.Lock()
		st.Error = c.failMsg
		c.failMu.Unlock()
		return st
	}
	st.Running = true
	st.OK = true
	st.Carrier = c.car.Tag()
	st.Peer = c.peer.String()
	st.RTTMs = float64(c.car.RTT().Microseconds()) / 1000.0
	st.LocalAddr = c.ln.Addr().String()
	st.LocalPort = c.port
	st.UptimeMs = time.Since(c.started).Milliseconds()
	return st
}

// Close 停止内核；幂等，可重复调用。
func (c *Client) Close() {
	c.stopOnce.Do(func() {
		c.closed.Store(true)
		if c.cancel != nil {
			c.cancel()
		}
	})
	c.wg.Wait()
}

// closeResources 由 ctx 取消触发，关闭所有网络资源；可能被并发调用者
// （Close 返回前）观察，所以每个关闭动作都允许重复/幂等。
func (c *Client) closeResources() {
	if c.ln != nil {
		_ = c.ln.Close()
	}
	// 先关掉所有本机 TCP 连接：否则 serveLocal 会卡在「读本地连接」上，
	// Close() 等 wg 永远等不到（远程桌面空闲时不会有新数据）。
	c.connsMu.Lock()
	for tc := range c.conns {
		_ = tc.Close()
	}
	c.connsMu.Unlock()
	if c.lnk != nil {
		c.lnk.Close()
	}
	if c.car != nil {
		c.car.Close("内核停止")
	}
	if c.mux != nil {
		c.mux.Close()
	}
	if c.muxStop != nil {
		c.muxStop()
	}
	if c.tr != nil {
		_ = c.tr.Close()
	}
	if c.udp != nil {
		_ = c.udp.Close()
	}
	c.log.Infof("直连内核已停止: service_id=%d 总连接=%d", c.direct.ServiceID, c.total.Load())
}

// acceptLoop 接受本机 TCP 连接，每条连接开一条指向被控端 serviceID 的逻辑流。
func (c *Client) acceptLoop() {
	defer c.wg.Done()
	for {
		tc, err := c.ln.Accept()
		if err != nil {
			return
		}
		c.wg.Add(1)
		go func() {
			defer c.wg.Done()
			c.serveLocal(tc)
		}()
	}
}

// watchLink 监视直连载体：对端退出、网络中断或空闲超时导致 QUIC 连接关闭时，
// 立即把内核标记为不可用（relay_fallback=true + error），让调用方的状态轮询
// 在数秒内发现并回退 QTGW 中继，而不是继续向已死链路写数据。
func (c *Client) watchLink() {
	defer c.wg.Done()
	select {
	case <-c.ctx.Done():
		return
	case <-c.car.Done():
	}
	if c.ctx.Err() != nil {
		return // 本地主动 Stop 触发的关闭，不算失败
	}
	c.failMu.Lock()
	c.failMsg = "直连链路已断开"
	c.failMu.Unlock()
	c.log.Warnf("直连链路已断开: peer=%s service=%q(%d)，等待调用方回退中继",
		c.peer, c.direct.Service, c.direct.ServiceID)
	c.closed.Store(true)
	c.cancel()
}

// serveLocal 把一条本地 TCP 连接接到直连 link 的逻辑流上，双向搬字节。
func (c *Client) serveLocal(tc net.Conn) {
	defer func() { _ = tc.Close() }()
	c.connsMu.Lock()
	if c.closed.Load() {
		c.connsMu.Unlock()
		return
	}
	c.conns[tc] = struct{}{}
	c.connsMu.Unlock()
	defer func() {
		c.connsMu.Lock()
		delete(c.conns, tc)
		c.connsMu.Unlock()
	}()
	c.sessions.Add(1)
	c.total.Add(1)
	defer c.sessions.Add(-1)

	sctx, cancel := context.WithTimeout(c.ctx, localDialTimeout)
	st, err := c.lnk.OpenStream(sctx, c.direct.ServiceID)
	cancel()
	if err != nil {
		c.log.Warnf("打开直连逻辑流失败（service_id=%d）: %v", c.direct.ServiceID, err)
		return
	}
	defer func() { _ = st.Close() }()

	idleDur := defaultIdleTimeout
	if c.cfg.IdleTimeoutMs > 0 {
		idleDur = time.Duration(c.cfg.IdleTimeoutMs) * time.Millisecond
	}
	idle := relay.NewIdleTimeout(idleDur, func() {
		_ = tc.Close()
		_ = st.Close()
	})
	defer idle.Stop()
	relay.PipePaced(tc, st, tc.(relay.HalfCloser), relay.AsHalfCloser(st), nil)
}
