// Package punch 实现「认证/注册完成后」的 NAT 打洞（hole punching）。
//
// 设计要点
//
//  1. 复用同一条 UDP socket：QUIC 控制面占着它，打洞探针也从它出去。
//     这样服务端看到我们的源端口 == QUIC 连接的源端口，无需额外开放端口。
//  2. 探针是裸 UDP，不是 QUIC 包。格式固定 12 字节，首字节 0x00，
//     首两 bit 为 0 —— quic-go 的 Transport.ReadNonQUICPacket 正是按这个
//     规则识别的（比 RFC 9443 更严格，见 transport.go 注释）。
//  3. 双方同时朝对方公网映射地址发包（"同时开门"）。对称 NAT 下只要
//     两端都先出过包，各自 NAT 就会为对方留洞。
//  4. 失败（超时 / 无候选）由上层回落中继；本包不负责重试策略。
//
// 探针包格式（12 字节，小端）：
//
//	[0]     magic    0x00  （保证首两 bit 为 0，能走 ReadNonQUICPacket）
//	[1]     version  0x01
//	[2]     kind     KindProbe / KindReply
//	[3]     reserved 0
//	[4:8]   token    本次打洞会话的随机标识
//	[8:12]  nonce    递增序号
package punch

import (
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"net"
	"sync"
	"sync/atomic"
	"time"
)

// 探针包常量。
const (
	Magic      byte = 0x00
	Version    byte = 0x01
	KindProbe  byte = 0x01 // 主动探测
	KindReply  byte = 0x02 // 对探测的确认
	PacketSize      = 12
)

// 探针节奏（建链优化）：首包立刻发出，不再干等第一个 Interval；前
// fastProbeCount 个探针用常规间隔的 1/4（下限 20ms）快速重发，尽快撞开
// 双方 NAT 的映射；之后回到常规间隔。打洞靠「双方同时开门」收敛，省掉的
// 这 200ms 正好是 3–5 秒直连预算里的一整轮探针窗口。
const fastProbeCount = 10

// fastProbeInterval 返回快速起步阶段的探针间隔。
func fastProbeInterval(interval time.Duration) time.Duration {
	fast := interval / 4
	if fast < 20*time.Millisecond {
		fast = 20 * time.Millisecond
	}
	if fast > interval {
		fast = interval
	}
	return fast
}

// probeDelay 返回已经发出 sent 个探针之后，到下一个探针的等待时间。
func probeDelay(sent int, fast, interval time.Duration) time.Duration {
	if sent < fastProbeCount {
		return fast
	}
	return interval
}

var (
	// ErrNotProbe 表示收到的字节不是打洞探针包（可能只是杂包）。
	ErrNotProbe = errors.New("punch: 不是打洞探针包")
	// ErrShort 表示长度不足。
	ErrShort = errors.New("punch: 探针包长度不足")
)

// Packet 是一个打洞探针包。
type Packet struct {
	Kind  byte
	Token uint32
	Nonce uint32
}

// Encode 序列化成 12 字节。
func (p Packet) Encode() []byte {
	b := make([]byte, PacketSize)
	b[0] = Magic
	b[1] = Version
	b[2] = p.Kind
	b[3] = 0
	binary.LittleEndian.PutUint32(b[4:8], p.Token)
	binary.LittleEndian.PutUint32(b[8:12], p.Nonce)
	return b
}

// Decode 反序列化。首字节不是 Magic 时返回 ErrNotProbe。
func Decode(b []byte) (Packet, error) {
	if len(b) < PacketSize {
		return Packet{}, ErrShort
	}
	if b[0] != Magic || b[1] != Version {
		return Packet{}, ErrNotProbe
	}
	return Packet{
		Kind:  b[2],
		Token: binary.LittleEndian.Uint32(b[4:8]),
		Nonce: binary.LittleEndian.Uint32(b[8:12]),
	}, nil
}

// IsProbe 快速判断一段字节是不是打洞探针包（不分配、不返回错误）。
func IsProbe(b []byte) bool {
	return len(b) >= 2 && b[0] == Magic && b[1] == Version
}

// IO 是打洞需要的收发原语。生产环境接 quic-go 的 Transport，
// 测试里可以塞一个假实现。
type IO interface {
	// SendTo 把一个 UDP 包发到 addr。通常接 Transport.WriteTo。
	SendTo(b []byte, addr net.Addr) (int, error)
	// RecvNonQUIC 阻塞读一个非 QUIC 包。通常接 Transport.ReadNonQUICPacket。
	// 实现应当在 ctx 取消时返回错误。
	RecvNonQUIC(ctx context.Context, b []byte) (int, net.Addr, error)
}

// Result 是一次打洞尝试的结论。
type Result struct {
	// Peer 打洞成功后观测到的对端地址。
	Peer net.Addr
	// Direct 为 true 表示确实收到了对端直接发来的探针/确认。
	Direct bool
	// Latency 从开始打到收到第一个包的时间。
	Latency time.Duration
	// Tried 实际尝试时长。
	Tried time.Duration
	// Reason 失败原因（Direct=false 时有值）。
	Reason string
}

// Options 控制一次打洞。
type Options struct {
	// PeerAddrs 是对端候选地址（服务端观察到的公网映射地址，可能多个）。
	PeerAddrs []net.Addr
	// Deadline 最晚尝试到什么时候。
	Deadline time.Time
	// Interval 探针发送间隔，默认 200ms。
	Interval time.Duration
	// Token 本次打洞会话标识；为 0 时自动用当前纳秒生成。
	Token uint32
}

// Punch 执行一次打洞。
//
// 语义：双方都调用 Punch 且 PeerAddrs 互指对方，谁先收到对方的包就成功。
// 收到 KindProbe 时立刻回一个 KindReply（帮对方更快确认），然后判定成功。
// 收到 KindReply 同样判定成功。
func Punch(ctx context.Context, io IO, opt Options) Result {
	start := time.Now()
	res := Result{}

	if len(opt.PeerAddrs) == 0 {
		res.Reason = "没有对端候选地址"
		return res
	}
	if opt.Interval <= 0 {
		opt.Interval = 200 * time.Millisecond
	}
	if opt.Token == 0 {
		opt.Token = uint32(time.Now().UnixNano())
	}
	if opt.Deadline.IsZero() {
		opt.Deadline = start.Add(5 * time.Second)
	}

	ctx, cancel := context.WithDeadline(ctx, opt.Deadline)
	defer cancel()

	var nonce atomic.Uint32
	var mu sync.Mutex
	// 已回过的 (addr,token) 去重，避免对同一个 Probe 狂回包。
	replied := make(map[string]bool)

	type inbound struct {
		pkt  Packet
		addr net.Addr
		at   time.Time
	}
	got := make(chan inbound, 32)

	// 接收循环。
	var wg sync.WaitGroup
	wg.Add(1)
	go func() {
		defer wg.Done()
		buf := make([]byte, 2048)
		for {
			n, addr, err := io.RecvNonQUIC(ctx, buf)
			if err != nil {
				return
			}
			pkt, err := Decode(buf[:n])
			if err != nil {
				continue
			}
			if pkt.Kind == KindProbe {
				key := addr.String()
				mu.Lock()
				need := !replied[key]
				replied[key] = true
				mu.Unlock()
				if need {
					reply := Packet{Kind: KindReply, Token: pkt.Token, Nonce: pkt.Nonce}
					_, _ = io.SendTo(reply.Encode(), addr)
				}
			}
			select {
			case got <- inbound{pkt: pkt, addr: addr, at: time.Now()}:
			default:
			}
		}
	}()

	// 发送循环。
	wg.Add(1)
	go func() {
		defer wg.Done()
		send := func() {
			// 同时朝所有候选打：对称 NAT 靠"同时开门"撞上。
			n := nonce.Add(1)
			b := (Packet{Kind: KindProbe, Token: opt.Token, Nonce: n}).Encode()
			for _, a := range opt.PeerAddrs {
				_, _ = io.SendTo(b, a)
			}
		}
		fast := fastProbeInterval(opt.Interval)
		send()
		sent := 1
		tk := time.NewTimer(fast)
		defer tk.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-tk.C:
			}
			send()
			sent++
			tk.Reset(probeDelay(sent, fast, opt.Interval))
		}
	}()

	defer func() {
		cancel()
		wg.Wait()
		res.Tried = time.Since(start)
	}()

	select {
	case <-ctx.Done():
		res.Reason = fmt.Sprintf("打洞超时（%s 内双方都未能同时开门）", opt.Deadline.Sub(start).Round(time.Millisecond))
		return res
	case in := <-got:
		res.Direct = true
		res.Peer = in.addr
		res.Latency = in.at.Sub(start)
		return res
	}
}
