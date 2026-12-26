// datagram 发送队列：有界、满则丢最旧、永不阻塞调用方。
//
// 放在 relay 包而不是 server/client 各写一份：两端面对的是同一个问题
// （QUIC DATAGRAM 的发送端是阻塞的），行为必须完全一致，
// 否则「服务端丢旧帧、客户端丢新帧」这种不对称会变成极难复现的线上谜题。
package relay

import (
	"errors"
	"sync"
	"time"
)

// DefaultQueueLen 是 datagram 发送队列的默认深度。
//
// 64 帧 × 单个 datagram 上限 1240 字节 ≈ 78 KB/隧道。几百条隧道也只有
// 十几 MB，在 1.6 GB 无 swap 的 VPS 上是可忽略的量级。
//
// 为什么不取更小：quic-go 内部自己的 DATAGRAM 发送队列是 32 槽
// （maxDatagramSendQueueLen），我们取它的两倍，让「链路轻微抖动」在
// 我们这一层就被吸收掉，不至于每次都压到 quic-go 那个会阻塞的入口上。
//
// 为什么不取更大：队列越深，队列里帧的年龄越大。UDP 隧道承载的是实时
// 流量，积压 500 ms 的语音包送到对端只是噪音，不如尽早丢弃。
const DefaultQueueLen = 64

// DefaultStatsInterval 是统计汇总的默认周期。
//
// 30 秒而不是「每丢一个包打一行」：跑一整天的日志量是常数级，
// 与 mux 的「非 QUIC 收包统计」同一思路。
const DefaultStatsInterval = 30 * time.Second

// errNilSender 表示发送函数没注入（正常路径不该出现，出现了也要计入失败而不是 panic）。
var errNilSender = errors.New("relay: datagram 发送函数未注入")

// DatagramQueue 是一条 UDP 隧道专用的有界发送队列。
//
// # 为什么需要它
//
// quic-go 的 Conn.SendDatagram 在它内部 32 槽发送队列满时会**阻塞**
// （见 quic-go datagram_queue.go 的 Add，它要等 h.sent 才返回）。
// 我们原来在公网 UDP 读循环里直接调它，于是只要「对端发得比 QUIC 链路快」，
// 读循环就被卡住：
//
//   - 同一个公网 socket 上所有访问方一起挨饿（不是只影响某一个源地址）；
//   - 内核收包缓冲（4 MB）十几毫秒就溢出，丢掉的还是后面到的新包；
//   - 读循环阻塞期间无法响应隧道关闭，会拖慢整个会话的拆除。
//
// 改成「读循环只入队、独立 goroutine 负责真发」之后，读循环永远不会停。
//
// # 为什么满了丢最旧的
//
// UDP 隧道的语义就是尽力而为，内存必须恒定有上限。而实时流量里
// 旧帧的价值低于新帧：语音/游戏/DNS 都只关心「最新的那个状态」，
// 补一个 200 ms 前的包过去反而制造抖动。
// 丢最旧还顺带保证了队列深度恒定：内存上限 = 深度 × 单帧大小，
// 与对端发送速度无关 —— 这正是不丢最旧（而是拒绝新帧）时拿不到的性质，
// 而且那种做法还会让「对端越快、我们丢得越多」变成稳态。
type DatagramQueue struct {
	// send 是真正的发送函数（通常是 quic.Conn.SendDatagram）。
	send func([]byte) error

	mu     sync.Mutex
	cond   *sync.Cond
	ring   [][]byte
	head   int
	tail   int
	n      int
	closed bool

	sent    uint64
	failed  uint64
	dropped uint64

	done chan struct{}
}

// NewDatagramQueue 创建队列并立刻启动发送 goroutine。
//
// capacity <= 0 时退化成 1，而不是变成无界 —— 无界队列是这次要修的问题本身。
func NewDatagramQueue(capacity int, send func([]byte) error) *DatagramQueue {
	if capacity < 1 {
		capacity = 1
	}
	if send == nil {
		send = func([]byte) error { return errNilSender }
	}
	q := &DatagramQueue{
		send: send,
		ring: make([][]byte, capacity),
		done: make(chan struct{}),
	}
	q.cond = sync.NewCond(&q.mu)
	go q.pump()
	return q
}

// Push 入队一帧已经编码好的 datagram。**永不阻塞**。
//
// 返回 false 表示队列已关闭，调用方应当停止投递（通常意味着隧道正在拆除）。
func (q *DatagramQueue) Push(pkt []byte) bool {
	q.mu.Lock()
	defer q.mu.Unlock()

	if q.closed {
		return false
	}
	if q.n == len(q.ring) {
		// 队列满：挤掉最旧的一帧。
		// 这里必须是「丢旧」而不是「阻塞等空位」——阻塞就退化成了
		// 我们刚从读循环里赶走的那个行为，等于白改。
		q.ring[q.head] = nil
		q.head = (q.head + 1) % len(q.ring)
		q.n--
		q.dropped++
	}
	q.ring[q.tail] = pkt
	q.tail = (q.tail + 1) % len(q.ring)
	q.n++
	q.cond.Signal()
	return true
}

// pump 是唯一的发送 goroutine：串行地把队列里的帧交给底层发送函数。
//
// 必须串行：quic.Conn.SendDatagram 虽然并发安全，但并发调用只会让多个
// goroutine 一起堵在 quic-go 的队列上，没有吞吐收益，还会让「谁的帧被丢掉」
// 变得不可预测。
func (q *DatagramQueue) pump() {
	for {
		q.mu.Lock()
		for q.n == 0 && !q.closed {
			q.cond.Wait()
		}
		if q.n == 0 && q.closed {
			q.mu.Unlock()
			return
		}
		pkt := q.ring[q.head]
		q.ring[q.head] = nil
		q.head = (q.head + 1) % len(q.ring)
		q.n--
		q.mu.Unlock()

		if err := q.send(pkt); err != nil {
			q.mu.Lock()
			q.failed++
			q.mu.Unlock()
			continue
		}
		q.mu.Lock()
		q.sent++
		q.mu.Unlock()
	}
}

// Stats 返回（已发送 / 发送失败 / 因队列满被丢弃 / 当前深度）。
func (q *DatagramQueue) Stats() (sent, failed, dropped uint64, depth int) {
	q.mu.Lock()
	defer q.mu.Unlock()
	return q.sent, q.failed, q.dropped, q.n
}

// Dropped 单独返回丢弃计数（测试与指标用）。
func (q *DatagramQueue) Dropped() uint64 {
	q.mu.Lock()
	defer q.mu.Unlock()
	return q.dropped
}

// Close 停止接收新帧并让统计循环退出。
//
// **故意不等发送 goroutine 结束**：pump 可能正阻塞在 SendDatagram 里，
// 而它要等底层连接关掉才会返回。隧道拆除是先 closeTunnels 再 sess.Close，
// 顺序反了就会在这里死等到连接超时 —— 那是 P5 那类「关停卡住」事故的
// 同一种形状。这里只保证「不再入队、队列内存立即释放」，pump 在连接
// 关闭后自己退出。
func (q *DatagramQueue) Close() {
	q.mu.Lock()
	if q.closed {
		q.mu.Unlock()
		return
	}
	q.closed = true
	// 连接都要断了，队列里剩下的帧没有再发的意义，直接放掉内存。
	for i := range q.ring {
		q.ring[i] = nil
	}
	q.n = 0
	q.head, q.tail = 0, 0
	q.cond.Broadcast()
	q.mu.Unlock()

	close(q.done)
}

// StartReporter 周期性汇总统计，**只在计数变化时**才写日志。
//
// 日志风格照抄 mux 的「非 QUIC 收包统计: 读 N / 投递 N / 丢弃 N」：
// 周期汇总 + 常数级日志量，而不是每个丢包一行（那会被打大包的对端刷爆盘）。
// label 用来标明是哪条隧道。
//
// 关闭时会补一条「最终统计」，保证拆除之后还能在日志里看到累计丢弃数 ——
// 否则「跑了一天丢了 3 万个包」这种结论在重启后无从取证。
func (q *DatagramQueue) StartReporter(interval time.Duration, label string, logf func(string, ...any)) {
	if interval <= 0 || logf == nil {
		return
	}
	go func() {
		tk := time.NewTicker(interval)
		defer tk.Stop()

		var lastSent, lastFailed, lastDropped uint64
		changed := func(s, f, d uint64) bool {
			return s != lastSent || f != lastFailed || d != lastDropped
		}

		for {
			select {
			case <-q.done:
				sent, failed, dropped, _ := q.Stats()
				// 最终统计只要**有过任何动作**就打，不再看「相对上次是否变化」：
				// 拆除之后计数随对象一起消失，这条日志是唯一的取证入口。
				// 一条隧道跑了一天却一次都没发过包时保持安静，避免日志噪音。
				if sent+failed+dropped > 0 {
					logf("%s datagram 最终统计: 发送 %d / 失败 %d / 丢弃 %d", label, sent, failed, dropped)
				}
				return
			case <-tk.C:
				sent, failed, dropped, depth := q.Stats()
				if !changed(sent, failed, dropped) {
					continue
				}
				logf("%s datagram 统计: 发送 %d / 失败 %d / 丢弃 %d（队列满丢最旧，当前深度 %d）",
					label, sent, failed, dropped, depth)
				lastSent, lastFailed, lastDropped = sent, failed, dropped
			}
		}
	}()
}
