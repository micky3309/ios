// 本文件把 punch.IO 接到真实的 quic-go Transport 上。
//
// 为什么不直接让 Transport 实现 IO 接口：
//
//	Transport.SendTo 签名刚好对得上，但 RecvNonQUICPacket 的语义是
//	「从一条共享队列里取一个包」—— 一个 Transport 上只能有一个消费者，
//	多个人同时调会互相抢包（不是广播）。而打洞的调用方是「每个会话一次
//	Punch()」，天然可能是多个。
//
//	所以这里引入 Mux：整个 Transport 只跑一个租约读循环，读到包后按
//	token 分发给各自的 waiter。这是唯一正确的用法。
package punch

import (
	"context"
	"errors"
	"net"
	"sync"
	"sync/atomic"
	"time"
)

// ErrClosed 表示 Mux 已关闭。
var ErrClosed = errors.New("punch: mux 已关闭")

// Mux 把一条 quic.Transport 的非 QUIC 收包队列扇出给多个打洞会话。
//
// 核心约束（来自 quic-go v0.66.0 transport.go 的 ReadNonQUICPacket 实现）：
//
//	t.nonQUICPackets 是一条 buffered channel（容量 maxQueuedNonQUICPackets=32），
//	每个包只会被一个消费者取走。所以：
//	  · 必须整个 Transport 只有一个 goroutine 在调 ReadNonQUICPacket；
//	  · 分发逻辑必须自己写，不能靠多开几个消费者。
//
// 队列满时 quic-go 会直接丢包（handleNonQUICPacket 里 select/default），
// 所以读循环要尽快把包搬走 —— 这里只做一次 map 查找然后投递到带缓冲的
// waiter channel，不在读循环里做任何阻塞或重活。
type Mux struct {
	io IO

	mu      sync.RWMutex
	waiters map[uint32]*waiter

	closeOnce sync.Once
	closed    chan struct{}
	cancel    context.CancelFunc
	wg        sync.WaitGroup

	// 统计，便于日志与排障。
	read     atomic.Uint64
	dropped  atomic.Uint64 // 没有 waiter 认领的包
	delivery atomic.Uint64
}

// waiter 是一次打洞会话的收件箱。
type waiter struct {
	token uint32
	ch    chan inbound
	// done 在 unregister 时关闭，告诉 readLoop「别再往 ch 投了」。
	//
	// 为什么不用 close(ch) 来表示结束：读循环和 unregister 是两个
	// goroutine，close 与 send 之间有竞态 —— 正好在 check 之后、
	// send 之前被 close，就是 "send on closed channel" panic。
	// 用独立的 done channel 语义上是「只读的关闭信号」，读循环
	// 只收不发，永远不会 panic。
	done chan struct{}
	once sync.Once
	// self 是本端通过该 Transport 发出的、被服务端观察到的映射地址。
	// P3 之前不填；保留字段让上层能把「服务端看到我是什么样」传下来。
}

// inbound 是一个交给 waiter 的原始包。
type inbound struct {
	data []byte
	addr net.Addr
}

// waiterBuf 是单个 waiter 的收件箱深度。
//
// 打洞探针是 200ms 一个，对端也只发探针，正常节奏下队列里不会有超过
// 两三个包。32 是「容忍短暂抖动 + 不占太多内存」的折中；真的堆积起来
// 说明上层卡住了，丢包比无限缓冲更安全（打洞本来就是靠重发收敛的）。
const waiterBuf = 32

// NewMux 在 io 上启动唯一的非 QUIC 读循环。
//
// 读循环的生命周期 = min(ctx, Close())：ctx 结束或调 Close() 都会停。
// 之所以保留 ctx 参数，是为了跟着会话走（客户端重连就换一个 mux）；
// 而 Close() 必须自带取消能力，否则「调用方忘了先 cancel ctx」就会让
// Close() 里的 wg.Wait() 永久阻塞 —— 这个坑是实测踩出来的。
func NewMux(ctx context.Context, io IO) *Mux {
	// 从外部 ctx 派生一个自己可取消的，Close() 用它打断阻塞中的
	// ReadNonQUICPacket。用 WithoutCancel 不影响外部 ctx 的取消传播。
	inner, cancel := context.WithCancel(ctx)

	m := &Mux{
		io:      io,
		waiters: make(map[uint32]*waiter),
		closed:  make(chan struct{}),
		cancel:  cancel,
	}
	m.wg.Add(1)
	go m.readLoop(inner)
	return m
}

// readLoop 是整个 Transport 上唯一的 ReadNonQUICPacket 消费者。
func (m *Mux) readLoop(ctx context.Context) {
	defer m.wg.Done()

	// 2048 字节足够：探针只有 12 字节，其它被 quic-go 判定为「非 QUIC」
	// 的杂包（比如随机扫描流量）也都很小。超长的会被截断，而 Decode 会因为
	// 首字节不符直接拒掉，不会误判。
	buf := make([]byte, 2048)

	for {
		n, addr, err := m.io.RecvNonQUIC(ctx, buf)
		if err != nil {
			select {
			case <-m.closed:
			case <-ctx.Done():
			}
			return
		}
		m.read.Add(1)

		pkt, err := Decode(buf[:n])
		if err != nil {
			// 不是探针包（或太短/版本不符）。这在公网 socket 上很正常
			// —— IPv4 扫描、STUN、别的协议都会打进来。静默丢弃。
			m.dropped.Add(1)
			continue
		}

		m.mu.RLock()
		// 只按精确 token 找。Token 必须非 0 —— PunchWithMux 在 opt.Token==0
		// 时已经先填好了，所以走到这里一定是对的。
		w := m.waiters[pkt.Token]
		m.mu.RUnlock()
		if w == nil {
			m.dropped.Add(1)
			continue
		}

		// 必须复制：buf 会被下一次 RecvNonQUIC 覆盖，而 channel 里的
		// 切片要一直活到 waiter 取走为止。
		data := make([]byte, n)
		copy(data, buf[:n])

		// 先确认 waiter 还活着再投递。注意：这里仍然存在「检查通过后
		// 立刻被 unregister」的窄窗，所以下面用的是 select 带 done 分支，
		// 而不是直接 send —— 见 waiter.done 的注释。
		select {
		case <-w.done:
			m.dropped.Add(1)
			continue
		default:
		}

		select {
		case w.ch <- inbound{data: data, addr: addr}:
			m.delivery.Add(1)
		case <-w.done:
			// 打洞已经结束（超时或成功），这个包没人要了。
			m.dropped.Add(1)
		default:
			// waiter 收件箱满了：丢这个包。打洞靠重复探针收敛，
			// 丢几个不影响最终结果，而阻塞读循环会拖慢所有会话。
			m.dropped.Add(1)
		}
	}
}

// register 为 token 建一个收件箱（内部用，避免把未导出类型 inbound 漏进 API）。
func (m *Mux) register(token uint32) (ch <-chan inbound, unregister func(), err error) {
	select {
	case <-m.closed:
		return nil, nil, ErrClosed
	default:
	}

	w := &waiter{
		token: token,
		ch:    make(chan inbound, waiterBuf),
		done:  make(chan struct{}),
	}

	m.mu.Lock()
	if _, dup := m.waiters[token]; dup {
		m.mu.Unlock()
		return nil, nil, errors.New("punch: token 已被占用")
	}
	m.waiters[token] = w
	m.mu.Unlock()

	unregister = func() {
		w.once.Do(func() {
			m.mu.Lock()
			if m.waiters[token] == w {
				delete(m.waiters, token)
			}
			m.mu.Unlock()
			// 关 done 通知读循环停手；ch 不关 —— PunchWithMux 那边
			// 靠 done 收尾（见其 select），关 ch 反而会给它塞一个
			// 假的「对端关闭」信号。
			close(w.done)
		})
	}
	return w.ch, unregister, nil
}

// SendTo 直接把包发出去（走 Transport.WriteTo，无锁、可并发）。
func (m *Mux) SendTo(b []byte, addr net.Addr) (int, error) {
	return m.io.SendTo(b, addr)
}

// Close 停止读循环并等待退出。
//
// 自己 cancel 掉派生 ctx —— 不依赖调用方先 cancel 外部 ctx。之前这里
// 只 close(m.closed) 就 wg.Wait()，调用方忘了 cancel 就会永久阻塞。
func (m *Mux) Close() {
	m.closeOnce.Do(func() {
		close(m.closed)
		m.cancel()
	})
	m.wg.Wait()
}

// Stats 返回读/投递/丢弃计数，给日志用。
func (m *Mux) Stats() (read, delivery, dropped uint64) {
	return m.read.Load(), m.delivery.Load(), m.dropped.Load()
}

// ---------------------------------------------------------------------------
// 落地的 IO 适配
// ---------------------------------------------------------------------------

// transportIO 是 Mux 用的底层 io 适配器。单独抽出来是为了让 Mux 的
// 扇出逻辑与 quic-go 的收发解耦：测试里可以塞假 IO。
type transportIO struct {
	// send 通常是 (*quic.Transport).WriteTo
	send func(b []byte, addr net.Addr) (int, error)
	// recv 通常是 (*quic.Transport).ReadNonQUICPacket
	recv func(ctx context.Context, b []byte) (int, net.Addr, error)
}

func (t *transportIO) SendTo(b []byte, addr net.Addr) (int, error) { return t.send(b, addr) }

func (t *transportIO) RecvNonQUIC(ctx context.Context, b []byte) (int, net.Addr, error) {
	return t.recv(ctx, b)
}

// NewTransportIO 用两个函数构造一个 punch.IO。
//
// 调用方把 `tr.WriteTo` 和 `tr.ReadNonQUICPacket` 传进来即可；不直接
// 依赖 quic-go 是为了让 punch 包保持零外部依赖（punch.go 现在只用标准库）,
// 也便于单测。
//
// 重要：recv 在整个进程里只允许一个 Mux 使用它。见 Mux 注释。
func NewTransportIO(
	send func(b []byte, addr net.Addr) (int, error),
	recv func(ctx context.Context, b []byte) (int, net.Addr, error),
) IO {
	return &transportIO{send: send, recv: recv}
}

// PunchWithMux 用 Mux 作为收发通道跑一次 Punch。
//
// 与 punch.Punch 的区别只有一点：收包不再走 io.RecvNonQUIC（那会把整个
// Transport 的唯一队列抢走），而是走 mux 注册给自己的收件箱。
//
// 语义与 Punch 完全一致，包括：收到 KindProbe 立刻回 KindReply、收到
// 任一种探针即判成功。
func PunchWithMux(ctx context.Context, m *Mux, opt Options) Result {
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

	ch, unregister, err := m.register(opt.Token)
	if err != nil {
		res.Reason = err.Error()
		return res
	}
	defer unregister()

	// waiter 被关闭的信号。ch 不会 close（见 waiter.done 的注释），
	// 所以要用这个独立 channel 判断「这个 waiter 还能不能收」。
	closedCh := m.closed

	ctx, cancel := context.WithDeadline(ctx, opt.Deadline)
	defer cancel()

	var nonce atomic.Uint32
	var mu sync.Mutex
	replied := make(map[string]bool)

	// 发送循环。收包由 Mux 的读循环完成，这里只管打。
	var wg sync.WaitGroup
	wg.Add(1)
	go func() {
		defer wg.Done()
		send := func() {
			n := nonce.Add(1)
			b := Packet{Kind: KindProbe, Token: opt.Token, Nonce: n}.Encode()
			for _, a := range opt.PeerAddrs {
				_, _ = m.SendTo(b, a)
			}
		}
		fast := fastProbeInterval(opt.Interval)
		send() // 首包立刻发出（建链优化）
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

	for {
		select {
		case <-ctx.Done():
			res.Reason = "打洞超时（双方未能在时限内同时开门）"
			return res
		case <-closedCh:
			res.Reason = ErrClosed.Error()
			return res
		case in := <-ch:
			pkt, derr := Decode(in.data)
			if derr != nil {
				continue
			}
			if pkt.Kind == KindProbe {
				key := in.addr.String()
				mu.Lock()
				need := !replied[key]
				replied[key] = true
				mu.Unlock()
				if need {
					reply := Packet{Kind: KindReply, Token: pkt.Token, Nonce: pkt.Nonce}
					_, _ = m.SendTo(reply.Encode(), in.addr)
				}
			}
			res.Direct = true
			res.Peer = in.addr
			res.Latency = time.Since(start)
			return res
		}
	}
}
