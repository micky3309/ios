// Package relay 提供服务端/客户端共用的字节流搬运原语。
//
// 这里的核心是「半关闭」（half-close）语义：TCP 的 FIN 是单向的，
// 一端关写不代表关读。QUIC stream 同样支持单向关闭（Close 只关写侧）。
// 如果简单用 io.Copy 双向复制 + 任一侧结束就整体关闭，会出现
// 「客户端发完请求关写 → 服务端响应还没回来就被我们掐断」的经典错误。
package relay

import (
	"io"
	"sync"
	"time"
)

// BufferSize 是单次搬运的缓冲区大小。
//
// 原来是 64 KB，改成 32 KB 是经过容量核算的决定：
//
//	64 KB × 双向 = 128 KB/连接。设计目标 100 隧道 × 50 并发 = 5000 连接，
//	就是 640 MB 用户态缓冲，加上内核 rcvbuf/sndbuf 与 QUIC 窗口，
//	峰值轻松破 2 GB —— 而 VPS 只有 1.6 GB 且无 swap，会在流量高峰 OOM。
//
//	32 KB 时每条连接 64 KB，5000 条 = 320 MB，落回安全区。
//	吞吐上几乎没有损失：单方向上限 200 Mbps = 25 MB/s，
//	32 KB 每块只需 800 次 Read/秒，一次 read+write 系统调用约 1–3 µs，
//	合计不到单核的 1%。
//
// 真正的吞吐瓶颈是 QUIC 的 flow control window（BDP），不是这个缓冲。
const BufferSize = 32 << 10

// bufPool 复用搬运缓冲，减少 datagram/stream 高频路径上的 GC 压力。
var bufPool = sync.Pool{
	New: func() any {
		b := make([]byte, BufferSize)
		return &b
	},
}

// Pipe 双向搬运 a 与 b，并在各自方向结束后尝试半关闭对端。
//
// 返回时两个方向都已结束，且 a、b 的读侧都被处理过。
// 调用方负责最终 Close（这里不做，因为 TCP/QUIC 的关闭方式不同）。
//
// 重要：aCloser 与 bCloser 传的是「对方」——
// 从 a 读到 EOF 意味着 b 的读侧不会再有数据了，所以要关 b 的写侧。
func Pipe(a, b io.ReadWriter, aCloser, bCloser HalfCloser) {
	PipePaced(a, b, aCloser, bCloser, nil)
}

// PipePaced 与 Pipe 相同，但给「a → b」这个方向的写入加了限速器。
//
// 之所以只限 a → b：调用方（客户端 handleStream）把本地 TCP 连接当 a、
// QUIC stream 当 b，a → b 就是「本机上行 → 隧道」的数据方向，也就是
// 会撞上路径 pps 悬崖的那一半；b → a（下载）没有这个约束。
//
// p 为 nil 时行为与 Pipe 完全一致。
func PipePaced(a, b io.ReadWriter, aCloser, bCloser HalfCloser, p *Pacer) {
	var wg sync.WaitGroup
	wg.Add(2)

	go func() {
		defer wg.Done()
		copyOne(b, a, p)
		halfClose(bCloser)
	}()

	go func() {
		defer wg.Done()
		copyOne(a, b, nil)
		halfClose(aCloser)
	}()

	wg.Wait()
}

// HalfCloser 是「只关闭写方向」的能力描述。
//
// 注意：QUIC stream 没有 CloseWrite，它的 Close() 本身只关写侧
// （读侧靠 CancelRead 或整条 stream 结束）。所以 quic stream 用
// streamCloser 适配；*net.TCPConn 原生满足。
type HalfCloser interface {
	CloseWrite() error
}

// StreamCloser 把 quic stream 的 Close() 适配成 HalfCloser 语义。
type StreamCloser interface {
	Close() error
}

// streamHalfCloser 让 quic stream 的 Close（关写侧）满足 HalfCloser。
type streamHalfCloser struct {
	c StreamCloser
}

func (s streamHalfCloser) CloseWrite() error { return s.c.Close() }

// AsHalfCloser 把一个 Close() 语义的对象包成 HalfCloser。
func AsHalfCloser(c StreamCloser) HalfCloser { return streamHalfCloser{c: c} }

// copyOne 把 src 搬到 dst，直到 src EOF 或出错。
//
// p 非 nil 时，每写一块之前先向它申请配额（见 pace.go）。
func copyOne(dst io.Writer, src io.Reader, p *Pacer) {
	bp := bufPool.Get().(*[]byte)
	defer bufPool.Put(bp)
	buf := *bp

	for {
		n, rerr := src.Read(buf)
		if n > 0 {
			p.Wait(n)
			if _, werr := dst.Write(buf[:n]); werr != nil {
				return
			}
		}
		if rerr != nil {
			// io.EOF 与读错误都结束这个方向；差别在于是否半关闭对端，
			// 那由 Pipe 的调用方决定，这里不做判断。
			return
		}
	}
}

func halfClose(c HalfCloser) {
	if c == nil {
		return
	}
	_ = c.CloseWrite()
}

// ---------------------------------------------------------------------------
// 空闲看门狗
// ---------------------------------------------------------------------------

// IdleTimeout 在超过 d 没有活动后触发回调，用于回收半死不活的连接。
//
// 用法：每次搬运到数据就 Touch() 一次。
type IdleTimeout struct {
	mu    sync.Mutex
	last  time.Time
	d     time.Duration
	stop  chan struct{}
	once  sync.Once
	fired bool
}

// NewIdleTimeout 创建看门狗并立即启动。
func NewIdleTimeout(d time.Duration, onFire func()) *IdleTimeout {
	t := &IdleTimeout{
		last: time.Now(),
		d:    d,
		stop: make(chan struct{}),
	}
	go t.loop(onFire)
	return t
}

// Touch 标记「刚刚有活动」。
func (t *IdleTimeout) Touch() {
	t.mu.Lock()
	t.last = time.Now()
	t.mu.Unlock()
}

// Stop 停止看门狗（连接正常结束时调用）。
func (t *IdleTimeout) Stop() {
	t.once.Do(func() { close(t.stop) })
}

func (t *IdleTimeout) loop(onFire func()) {
	// 检查间隔取 d/4，最少 1 秒，避免空转。
	tick := t.d / 4
	if tick < time.Second {
		tick = time.Second
	}
	tk := time.NewTicker(tick)
	defer tk.Stop()

	for {
		select {
		case <-t.stop:
			return
		case <-tk.C:
			t.mu.Lock()
			idle := time.Since(t.last)
			t.mu.Unlock()
			if idle > t.d {
				t.mu.Lock()
				if t.fired {
					t.mu.Unlock()
					return
				}
				t.fired = true
				t.mu.Unlock()
				if onFire != nil {
					onFire()
				}
				return
			}
		}
	}
}
