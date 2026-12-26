package relay

import (
	"sync"
	"time"
)

// Pacer 是「按字节预约发送时刻」的限速器（GCRA 形态），给上游写入方向做软限速。
//
// 为什么需要它（2026-12-05 实测，详见 PERF-BATCH.md）：
//
//	这条链路的裸 UDP 探针在 8000 pps × 1441 B（≈92 Mbps）时几乎不丢包
//	（12 s 收到 95680/96000 = 99.7%），一到 10000 pps × 1441 B（≈115 Mbps）
//	就丢掉 56% 的包，而且一丢就是 1.5–2.5 s 的完全静默。14000 pps 更糟。
//	也就是说路径上有一个「约 9k–10k 包/秒」的悬崖，越过它的代价是
//	QUIC 的拥塞窗口被打回起点、再花 2–3 s 慢慢爬回来。
//
//	隧道之所以平均只有 8 MB/s 而峰值能到 14.3 MB/s，就是这个
//	「冲上悬崖 → 丢包 → 掉回零 → 重新爬」的循环。用一个略低于
//	悬崖的软限速把发送速率钉住，平均吞吐反而更高。
//
// 实现上刻意用「绝对时刻」而不是「睡 deficit/rate」：Windows 上
// time.Sleep 会多睡零点几到几毫秒，睡 deficit 的话每次多睡的额度都被
// 丢掉，实测只能跑到设定值的 82%（88 Mbps 只出 72 Mbps）。改成预约
// 发送时刻后，睡过头不会丢额度——下一次调用的 deadline 已经在过去，
// 直接放行、自动补回来。
//
// 允许的突发额度 = 一个搬运块（32 KB）对应的时长，避免攒出一大坨
// 突发又把悬崖捅穿。nil 接收者是合法的空操作，调用方不必到处判空。
type Pacer struct {
	rate   float64       // 字节/秒
	burst  time.Duration // 允许的突发额度（时长形式）
	mu     sync.Mutex
	next   time.Time // 下一个允许发送的时刻
}

// NewPacer 按「字节每秒」构造限速器。bytesPerSec <= 0 返回 nil（= 不限速）。
func NewPacer(bytesPerSec int64) *Pacer {
	if bytesPerSec <= 0 {
		return nil
	}
	rate := float64(bytesPerSec)
	burst := time.Duration(float64(BufferSize) / rate * float64(time.Second))
	return &Pacer{rate: rate, burst: burst}
}

// Wait 预约 n 字节的发送配额，必要时阻塞到该发的时刻。
func (p *Pacer) Wait(n int) {
	if p == nil || n <= 0 {
		return
	}
	dur := time.Duration(float64(n) / p.rate * float64(time.Second))

	p.mu.Lock()
	now := time.Now()
	if p.next.Before(now) {
		p.next = now
	}
	p.next = p.next.Add(dur)
	deadline := p.next.Add(-p.burst)
	p.mu.Unlock()

	// 预约是绝对时刻，所以这里睡过头不需要补偿：下一个调用者的
	// deadline 已经算好了，晚到就直接放行。
	for {
		d := time.Until(deadline)
		if d <= 0 {
			return
		}
		time.Sleep(d)
	}
}
