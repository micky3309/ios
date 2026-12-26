package punch

// 本文件实现 NAT 端口预测：给定对端的映射端口，猜出它下一次分到哪几个端口。
//
// 依据
//
//	实测（2026-12-04，本机校园网 → 公网 STUN，见 qtun/PUNCH.md）：
//	  · NAT 类型：对称 NAT（MappingVariesByDestIP=true）
//	  · 映射端口的相邻增量：+1 占 32.7%，+2 占 7.7%，+3 占 4.6% …
//	    但另有约 48% 的样本是跨池跳变（±870、±4391 等）
//	  · 预测命中率：
//	      W=1  → 32.7%
//	      W=2  → 40.3%
//	      W=4  → 46.4%
//	      W=8  → 49.5%
//	      W=16 → 51.5%   ← 拐点
//	      W=32 → 52.0%
//	      W=64…256 → 52.0%（完全持平）
//
//	结论：W=16 是性价比拐点。再加大窗口只是线性发更多包，
//	命中率一点都不涨——因为剩下的 48% 是跨池跳变，
//	跳变后的端口可能在任何位置，多猜相邻端口无济于事。
//
// 放在 punch 包里而不是 server 包里：P1 起访问方也要用同一份窗口
// （VisitAck.Candidates 由服务端算，对端候选窗由客户端算），两边必须一致。
const (
	// PortPredictWindow 是预测窗口大小。见文件头实测数据。
	PortPredictWindow = 16

	// maxPredictedPort 是预测不得越过的端口上界（65535 已包含取模）。
	// 单独提出来是为了让 PredictWindow 的取模行为显式可见。
	maxPredictedPort = 65535
)

// PredictWindow 返回从 base 开始的一段候选端口，长度为 n。
//
// base 本身包含在内（多数 NAT 会把「当前端口」也保留一小段时间），
// 随后是 base+1 … base+n-1。越过 65535 时回绕到 1024 —— 回绕落在
// 0–1023 没有意义（那是特权端口，NAT 不会分配），所以从 1024 续。
//
// n <= 0 时返回只含 base 的切片；结果为 nil 当 base 为 0（端口 0 无意义）。
func PredictWindow(base uint16, n int) []uint16 {
	if base == 0 {
		return nil
	}
	if n <= 0 {
		n = 1
	}
	out := make([]uint16, 0, n)
	for i := 0; i < n; i++ {
		p := int(base) + i
		if p > maxPredictedPort {
			p = 1024 + (p - maxPredictedPort - 1)
			if p > maxPredictedPort {
				p %= (maxPredictedPort - 1023)
				p += 1024
			}
		}
		out = append(out, uint16(p))
	}
	return out
}