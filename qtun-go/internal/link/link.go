// Package link 是 qtun 的链路层：把「一条会话的数据」与「搬数据用的载体」
// 解耦，并支持在传输进行中把链路从一条载体迁到另一条（P2 在飞流迁移）。
//
// 【为什么需要这一层】
//
// P0 把「搬字节」抽成了载体接口，但数据仍然直接写在 QUIC 流上：一条 TCP 隧道
// 的字节一旦进了 stream，就与那条 stream 同生共死。换载体（打洞成功切 p2p、
// 中继抖动切回 relay）会留下半截在流里，只能靠应用层重连 —— 也就是 RDP/VNC
// 弹重连。要让在飞流跟着走，字节必须先经过一层「有偏移量的帧」，这样新载体
// 上的新流才能从对端「还没收到的地方」接着发。
//
// 【最小可用语义（与 artifact-store\t-448fc3a1\docs\plan-p2p-migration-1.md §2.4 一致）】
//
//   - 每条逻辑流有发送游标三件套：sendBase（对端已确认）→ flushPos（已上线）
//     → sendEnd（应用已交给链路）。未确认的字节保存在 wbuf 里。
//   - 接收端按 recvOffset 去重：偏移 < recvOffset 的字节直接丢弃并计数；
//     偏移 > recvOffset 的进乱序缓冲，等空洞补上再连续交付。
//   - 迁移时序：freeze（写者阻塞，背压不丢数据）→ 新载体上开流 + LinkHello
//     （双方各自报「本端已收到的偏移清单」）→ 校验 → 装上新链 → 从 sendBase
//     重发未确认字节 → 解冻 → 旧载体 DRAIN 3s 后只关那条旧流。
//   - epoch 单调递增，迟到的旧 epoch 帧不会进链路：新链装上后旧链的读循环即便
//     还收到数据，也只会被 recvOffset 去重/乱序缓冲吸收，不会重复交付。
//   - 迁移任一步失败：关掉新流、解冻、旧链继续服务（回退），返回错误。
//
// 【红线】本包只关「链路自己开的流」。绝不调用 Session.Close、也绝不关载体
// 底下的 *quic.Conn —— 那是会话的生命线，掐它等于掐掉整条会话（含控制面）。
package link

import (
	"context"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"sync"
	"time"

	"github.com/quic-go/quic-go"

	"qtun/internal/logx"
	"qtun/internal/proto"
)

// 链路层自己的帧类型。与 proto 帧号（0x01–0x19）分开编号，避免读错帧。
const (
	frameOpen byte = 0x20 // [sid][0][len=4][service_id]
	frameData byte = 0x21
	frameAck  byte = 0x22 // [sid][已收到偏移][len=0]
	frameFin  byte = 0x23 // [sid][已发偏移][len=0]
)

const (
	// frameHdrLen 是链路帧头：type(1) + sid(4) + offset(8) + length(4)。
	frameHdrLen = 1 + 4 + 8 + 4

	// maxFramePayload 是单帧载荷上限（避免一次 Write 撑爆内存）。
	maxFramePayload = 32 << 10

	// maxUnacked 是单条逻辑流的发送窗口：未确认字节超过它就阻塞写者
	// （应用侧读到的是背压，而不是把内存吃光）。
	maxUnacked = 1 << 20

	// maxPending 是单条逻辑流乱序缓冲上限。超出的乱序帧直接丢弃 ——
	// 丢掉的字节没有被 ACK，对端会在下次迁移/重传时补上。
	maxPending = 1 << 20

	// DefaultTimeout 是迁移每一步（开流/收 hello/写 hello）的默认预算。
	DefaultTimeout = 3 * time.Second

	// DefaultDrain 是切换后旧载体的 DRAIN 时长（见方案 §2.4）。
	DefaultDrain = 3 * time.Second
)

var (
	// ErrClosed 表示链路已关闭。
	ErrClosed = errors.New("link: 链路已关闭")
	// ErrStreamClosed 表示逻辑流已关闭。
	ErrStreamClosed = errors.New("link: 逻辑流已关闭")
	// ErrMigrating 表示已有一次迁移在进行。
	ErrMigrating = errors.New("link: 正在迁移")
	// ErrHello 表示对端的 LinkHello 与本端状态不一致。
	ErrHello = errors.New("link: LinkHello 校验失败")
)

// Opener 是「能主动开流」的载体（服务端侧的 relayCarrier 就满足它）。
type Opener interface {
	Tag() string
	OpenStream(ctx context.Context) (*quic.Stream, error)
}

// Accepter 是「能被对端开流」的载体（客户端侧的 connCarrier 就满足它）。
//
// 两个接口而不是一个：服务端只开流、客户端只收流（P0 的边界），
// 硬塞成一个接口就得给两侧各加一个空实现。
type Accepter interface {
	Tag() string
	AcceptStream(ctx context.Context) (*quic.Stream, error)
}

// Link 是一条会话的链路层实例。
type Link struct {
	log *logx.Logger

	mu   sync.Mutex
	cond *sync.Cond

	epoch  uint64
	conn   *linkConn
	frozen bool
	closed bool

	streams map[uint32]*Stream
	nextSID uint32
	accept  chan *Stream

	switches int
	stats    Stats
	done     chan struct{}
}

// linkConn 是链路当前（或正在 drain 的旧）载体上的一条流。
type linkConn struct {
	tag   string
	epoch uint64
	st    *quic.Stream
}

// Stats 是链路的可观测计数（迁移与对账用）。
type Stats struct {
	Epoch       uint64
	Carrier     string
	Switches    int
	SendBytes   uint64 // 应用交给链路的字节
	RecvBytes   uint64 // 链路交给应用的字节
	ResentBytes uint64 // 迁移时重发的字节
	DupBytes    uint64 // 因 recvOffset 去重丢弃的重复字节
	DropOrphan  uint64 // 超出乱序缓冲被丢弃的字节（等重传）
	BadFrames   uint64
}

func newLink(log *logx.Logger) *Link {
	if log == nil {
		log = logx.New("link", logx.Error)
	}
	l := &Link{
		log:     log,
		streams: make(map[uint32]*Stream),
		accept:  make(chan *Stream, 256),
		done:    make(chan struct{}),
	}
	l.cond = sync.NewCond(&l.mu)
	return l
}

// Open 在 initiating 侧建立链路：在 car 上开一条流，用 LinkHello(epoch=1)
// 与对端握手。car 通常是服务端的 relayCarrier（或 P1 的 p2p 载体）。
func Open(ctx context.Context, car Opener, log *logx.Logger) (*Link, error) {
	st, err := car.OpenStream(ctx)
	if err != nil {
		return nil, fmt.Errorf("link: 在新载体 %s 上开流失败: %w", car.Tag(), err)
	}
	l := newLink(log)
	l.mu.Lock()
	l.conn = &linkConn{tag: car.Tag(), epoch: 1, st: st}
	l.epoch = 1
	hello := l.helloLocked(1)
	l.mu.Unlock()

	// 建链握手是单向的：这边只发 Hello，不等回音 —— 建链时双方都还没有流，
	// 回执携带的信息量为零，等它只会让「先 Open 后 Accept」的调用序死锁。
	if err := writeHelloCtx(ctx, st, hello); err != nil {
		_ = st.Close()
		return nil, err
	}
	go l.readLoop(l.conn)
	l.log.Infof("链路建立 epoch=1 carrier=%s rev=%d", car.Tag(), st.StreamID())
	return l, nil
}

// Accept 在 receiving 侧建立链路：接受对端在 car 上开来的流并完成 Hello 握手。
func Accept(ctx context.Context, car Accepter, log *logx.Logger) (*Link, error) {
	st, err := car.AcceptStream(ctx)
	if err != nil {
		return nil, fmt.Errorf("link: 在载体 %s 上接流失败: %w", car.Tag(), err)
	}
	hello, err := readHello(st)
	if err != nil {
		_ = st.Close()
		return nil, err
	}
	if hello.Epoch == 0 {
		_ = st.Close()
		return nil, fmt.Errorf("%w: epoch=0", ErrHello)
	}

	l := newLink(log)
	l.mu.Lock()
	l.conn = &linkConn{tag: car.Tag(), epoch: hello.Epoch, st: st}
	l.epoch = hello.Epoch
	l.mu.Unlock()

	go l.readLoop(l.conn)
	l.log.Infof("链路建立 epoch=%d carrier=%s stream=%d 对端已收清单=%s",
		hello.Epoch, car.Tag(), st.StreamID(), describeResume(hello.Streams))
	return l, nil
}

// Epoch 返回当前链路代数。
func (l *Link) Epoch() uint64 {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.epoch
}

// Carrier 返回当前载体的 tag。
func (l *Link) Carrier() string {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.conn == nil {
		return ""
	}
	return l.conn.tag
}

// Stats 返回一笔计数快照。
func (l *Link) Stats() Stats {
	l.mu.Lock()
	defer l.mu.Unlock()
	s := l.stats
	s.Epoch = l.epoch
	s.Switches = l.switches
	if l.conn != nil {
		s.Carrier = l.conn.tag
	}
	return s
}

// Offsets 返回本端每条逻辑流「已收到多少字节」的清单（LinkHello 的载荷，
// 也是对账证据：迁移完成后与发送端的 sendEnd 逐条比对）。
func (l *Link) Offsets() []proto.StreamResume {
	l.mu.Lock()
	defer l.mu.Unlock()
	out := make([]proto.StreamResume, 0, len(l.streams))
	for _, s := range l.streams {
		out = append(out, proto.StreamResume{
			SID:        s.sid,
			ServiceID:  s.serviceID,
			RecvOffset: s.recvOffset,
		})
	}
	return out
}

// Sends 返回本端每条逻辑流「已交给链路多少字节」，供对账使用。
func (l *Link) Sends() []proto.StreamResume {
	l.mu.Lock()
	defer l.mu.Unlock()
	out := make([]proto.StreamResume, 0, len(l.streams))
	for _, s := range l.streams {
		out = append(out, proto.StreamResume{
			SID:        s.sid,
			ServiceID:  s.serviceID,
			RecvOffset: s.sendEnd,
		})
	}
	return out
}

// OpenStream 在链路上开一条逻辑流（TCP 隧道的一条公网连接）。
func (l *Link) OpenStream(ctx context.Context, serviceID uint32) (*Stream, error) {
	l.mu.Lock()
	if l.closed {
		l.mu.Unlock()
		return nil, ErrClosed
	}
	l.nextSID++
	sid := l.nextSID
	s := newStream(l, sid, serviceID)
	l.streams[sid] = s
	conn := l.conn
	body := make([]byte, 4)
	binary.BigEndian.PutUint32(body, serviceID)
	var err error
	if conn != nil {
		err = l.writeFrame(conn.st, frameOpen, sid, 0, body)
	}
	l.mu.Unlock()
	if err != nil {
		return nil, err
	}
	return s, nil
}

// AcceptStream 等待对端开来的一条逻辑流。
func (l *Link) AcceptStream(ctx context.Context) (*Stream, error) {
	select {
	case s := <-l.accept:
		return s, nil
	case <-l.done:
		return nil, ErrClosed
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}

// Close 关闭链路：只关自己开的那条流，不碰载体底下的连接（见包注释红线）。
func (l *Link) Close() {
	l.mu.Lock()
	if l.closed {
		l.mu.Unlock()
		return
	}
	l.closed = true
	conn := l.conn
	for _, s := range l.streams {
		s.closed = true
	}
	close(l.done)
	l.cond.Broadcast()
	l.mu.Unlock()
	if conn != nil {
		_ = conn.st.Close()
	}
}

// ---------------------------------------------------------------------------
// 迁移
// ---------------------------------------------------------------------------

// MigrationResult 记录一次成功迁移的结果（日志与对账用）。
type MigrationResult struct {
	Epoch       uint64
	Carrier     string
	ResentBytes uint64
	PeerOffsets []proto.StreamResume
}

// Migrate 是 initiating 侧的在飞流迁移：
//
//	freeze → 新载体开流 → LinkHello（带本端已收偏移）→ 收对端 LinkHello
//	→ 校验 → 装新链 + 从 sendBase 重发 → 解冻 → 旧流 DRAIN 3s 后关闭。
//
// 任一步失败都会回退：关掉新流、解冻、旧链继续服务。
func (l *Link) Migrate(ctx context.Context, car Opener, timeout time.Duration) (*MigrationResult, error) {
	if timeout <= 0 {
		timeout = DefaultTimeout
	}
	next, old, err := l.freeze()
	if err != nil {
		return nil, err
	}
	ctx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()

	st, err := car.OpenStream(ctx)
	if err != nil {
		l.unfreeze()
		return nil, fmt.Errorf("link: 迁移到 %s 失败（开流）: %w", car.Tag(), err)
	}
	_ = st.SetDeadline(time.Now().Add(timeout))

	l.mu.Lock()
	hello := l.helloLocked(next)
	l.mu.Unlock()

	res := &MigrationResult{Epoch: next, Carrier: car.Tag()}
	if err := writeHello(st, hello); err != nil {
		_ = st.Close()
		l.unfreeze()
		return nil, fmt.Errorf("link: 迁移到 %s 失败（写 Hello）: %w", car.Tag(), err)
	}
	peer, err := readHello(st)
	if err != nil {
		_ = st.Close()
		l.unfreeze()
		return nil, fmt.Errorf("link: 迁移到 %s 失败（读 Hello）: %w", car.Tag(), err)
	}
	if peer.Epoch != next {
		_ = st.Close()
		l.unfreeze()
		return nil, fmt.Errorf("%w: 对端 epoch=%d 期望 %d", ErrHello, peer.Epoch, next)
	}
	if err := l.checkPeer(peer.Streams); err != nil {
		_ = st.Close()
		l.unfreeze()
		return nil, err
	}

	nc := &linkConn{tag: car.Tag(), epoch: next, st: st}
	l.mu.Lock()
	l.installLocked(nc)
	res.ResentBytes = l.resendLocked()
	l.epoch = next
	l.switches++
	l.frozen = false
	l.cond.Broadcast()
	l.mu.Unlock()

	l.log.Infof("迁移成功 epoch=%d %s→%s 重发 %d 字节 对端已收清单=%s",
		next, old.tag, car.Tag(), res.ResentBytes, describeResume(peer.Streams))

	_ = st.SetDeadline(time.Time{})
	go l.readLoop(nc)
	l.drain(old)
	res.PeerOffsets = peer.Streams
	return res, nil
}

// Adopt 是 receiving 侧配合一次迁移：
//
//	freeze → 在新载体上接流 → 读对端 LinkHello → 写本端 LinkHello
//	→ 校验 → 装新链 + 重发 → 解冻 → 旧流 DRAIN 3s 后关闭。
func (l *Link) Adopt(ctx context.Context, car Accepter, timeout time.Duration) (*MigrationResult, error) {
	if timeout <= 0 {
		timeout = DefaultTimeout
	}
	_, old, err := l.freeze()
	if err != nil {
		return nil, err
	}
	ctx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()

	st, err := car.AcceptStream(ctx)
	if err != nil {
		l.unfreeze()
		return nil, fmt.Errorf("link: 接受 %s 上的迁移失败（接流）: %w", car.Tag(), err)
	}
	_ = st.SetDeadline(time.Now().Add(timeout))

	peer, err := readHello(st)
	if err != nil {
		_ = st.Close()
		l.unfreeze()
		return nil, fmt.Errorf("link: 接受 %s 上的迁移失败（读 Hello）: %w", car.Tag(), err)
	}

	l.mu.Lock()
	cur := l.epoch
	l.mu.Unlock()
	if peer.Epoch != cur+1 {
		_ = st.Close()
		l.unfreeze()
		return nil, fmt.Errorf("%w: 对端 epoch=%d 期望 %d", ErrHello, peer.Epoch, cur+1)
	}
	if err := l.checkPeer(peer.Streams); err != nil {
		_ = st.Close()
		l.unfreeze()
		return nil, err
	}

	l.mu.Lock()
	reply := l.helloLocked(peer.Epoch)
	l.mu.Unlock()
	if err := writeHello(st, reply); err != nil {
		_ = st.Close()
		l.unfreeze()
		return nil, fmt.Errorf("link: 接受 %s 上的迁移失败（写 Hello）: %w", car.Tag(), err)
	}

	nc := &linkConn{tag: car.Tag(), epoch: peer.Epoch, st: st}
	l.mu.Lock()
	l.installLocked(nc)
	resent := l.resendLocked()
	l.epoch = peer.Epoch
	l.switches++
	l.frozen = false
	l.cond.Broadcast()
	l.mu.Unlock()

	l.log.Infof("迁移接受 epoch=%d %s→%s 重发 %d 字节 对端已收清单=%s",
		peer.Epoch, old.tag, car.Tag(), resent, describeResume(peer.Streams))

	_ = st.SetDeadline(time.Time{})
	go l.readLoop(nc)
	l.drain(old)
	return &MigrationResult{
		Epoch:       peer.Epoch,
		Carrier:     car.Tag(),
		ResentBytes: resent,
		PeerOffsets: peer.Streams,
	}, nil
}

// Freeze 手动冻结链路（PathSwitch 到达与 Adopt 之间用），返回是否本来就没冻。
// 说明：Migrate/Adopt 内部自己会 freeze，正常路径不需要调用它。
func (l *Link) Freeze() error {
	_, _, err := l.freeze()
	return err
}

// Unfreeze 解除手动冻结（回退用）。
func (l *Link) Unfreeze() { l.unfreeze() }

// freeze 置冻结位并等一次锁屏障：返回 (下一代 epoch, 旧链, error)。
//
// 屏障为什么有效：写者持有 l.mu 完成网络写，等我们重新拿到锁时，
// 手上已不可能有「正写到旧流一半」的写者；此后进来的写者看到 frozen 就等。
func (l *Link) freeze() (uint64, *linkConn, error) {
	l.mu.Lock()
	if l.closed {
		l.mu.Unlock()
		return 0, nil, ErrClosed
	}
	if l.frozen {
		l.mu.Unlock()
		return 0, nil, ErrMigrating
	}
	l.frozen = true
	old := l.conn
	next := l.epoch + 1
	l.cond.Broadcast()
	l.mu.Unlock()

	// 屏障：等所有「已经过了 frozen 判断」的写者把 l.mu 放掉。
	l.mu.Lock()
	l.mu.Unlock()
	return next, old, nil
}

// unfreeze 回退：解冻并唤醒写者，旧链继续服务。
func (l *Link) unfreeze() {
	l.mu.Lock()
	l.frozen = false
	l.cond.Broadcast()
	l.mu.Unlock()
}

// installLocked 装上新的链路（调用方持锁）。
//
// 写游标要回退到「已确认」处：新链上还没有任何字节，未确认的部分必须重发。
// 接收侧的 recvOffset 不动 —— 那正是去重的依据。
func (l *Link) installLocked(nc *linkConn) {
	l.conn = nc
	for _, s := range l.streams {
		s.flushPos = s.sendBase
	}
}

// drain 在 DRAIN 时长后只关掉旧链的那条流（不关载体连接）。
func (l *Link) drain(old *linkConn) {
	if old == nil || old.st == nil {
		return
	}
	go func() {
		select {
		case <-time.After(DefaultDrain):
		case <-l.done:
		}
		_ = old.st.Close()
		l.log.Debugf("旧载体 %s(epoch=%d) DRAIN 结束，已关闭旧链路流", old.tag, old.epoch)
	}()
}

// resendLocked 把每条逻辑流「已确认之后」的字节在新链上重发（调用方持锁）。
func (l *Link) resendLocked() uint64 {
	var n uint64
	conn := l.conn
	if conn == nil {
		return 0
	}
	for _, s := range l.streams {
		for s.flushPos < s.sendEnd {
			end := min(s.sendEnd, s.flushPos+maxFramePayload)
			chunk := s.wbuf[s.flushPos-s.sendBase : end-s.sendBase]
			if err := l.writeFrame(conn.st, frameData, s.sid, s.flushPos, chunk); err != nil {
				l.log.Warnf("迁移重发失败 sid=%d offset=%d: %v", s.sid, s.flushPos, err)
				return n
			}
			s.flushPos = end
			n += uint64(len(chunk))
		}
	}
	if n > 0 {
		l.stats.ResentBytes += n
	}
	return n
}

// ---------------------------------------------------------------------------
// 帧处理
// ---------------------------------------------------------------------------

func (l *Link) readLoop(c *linkConn) {
	for {
		typ, sid, off, payload, err := readFrame(c.st)
		if err != nil {
			select {
			case <-l.done:
			default:
				l.log.Debugf("载体 %s(epoch=%d) 链路流结束: %v", c.tag, c.epoch, err)
			}
			return
		}
		l.handleFrame(c, typ, sid, off, payload)
	}
}

func (l *Link) handleFrame(c *linkConn, typ byte, sid uint32, off uint64, payload []byte) {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.closed {
		return
	}
	s := l.streams[sid]
	switch typ {
	case frameOpen:
		if s != nil || len(payload) != 4 {
			l.stats.BadFrames++
			return
		}
		s = newStream(l, sid, binary.BigEndian.Uint32(payload))
		l.streams[sid] = s
		select {
		case l.accept <- s:
		default:
			l.stats.BadFrames++
			l.log.Warnf("链路 accept 队列已满，丢弃 sid=%d", sid)
		}
	case frameData:
		if s == nil {
			l.stats.BadFrames++
			return
		}
		l.deliverLocked(s, c, off, payload)
	case frameAck:
		if s == nil {
			l.stats.BadFrames++
			return
		}
		l.ackLocked(s, off)
	case frameFin:
		if s == nil {
			l.stats.BadFrames++
			return
		}
		s.eof = true
		l.cond.Broadcast()
	default:
		l.stats.BadFrames++
	}
}

// deliverLocked 按 recvOffset 去重并连续交付（调用方持锁）。
func (l *Link) deliverLocked(s *Stream, c *linkConn, off uint64, p []byte) {
	if len(p) == 0 {
		return
	}
	end := off + uint64(len(p))

	// ① 整段都收到过：重复，丢弃并计数（这就是「零重复」的实现机制）。
	if end <= s.recvOffset {
		l.stats.DupBytes += uint64(len(p))
		return
	}
	// ② 前半段重复：裁掉重复部分，只交新字节。
	if off < s.recvOffset {
		skip := s.recvOffset - off
		l.stats.DupBytes += skip
		p = p[skip:]
		off = s.recvOffset
	}
	// ③ 前面还有空洞：进乱序缓冲，等空洞补上。
	if off > s.recvOffset {
		if s.pendingBytes+uint64(len(p)) > maxPending {
			l.stats.DropOrphan += uint64(len(p))
			return
		}
		if s.pending == nil {
			s.pending = make(map[uint64][]byte)
		}
		if _, dup := s.pending[off]; dup {
			l.stats.DupBytes += uint64(len(p))
			return
		}
		buf := make([]byte, len(p))
		copy(buf, p)
		s.pending[off] = buf
		s.pendingBytes += uint64(len(p))
		return
	}

	// ④ 正好接上：交付，然后把乱序缓冲里能接的连续段全部接上。
	l.appendLocked(s, c, p)
	for {
		q, ok := s.pending[s.recvOffset]
		if !ok {
			break
		}
		delete(s.pending, s.recvOffset)
		s.pendingBytes -= uint64(len(q))
		l.appendLocked(s, c, q)
	}
}

func (l *Link) appendLocked(s *Stream, c *linkConn, p []byte) {
	s.rbuf = append(s.rbuf, p...)
	s.recvOffset += uint64(len(p))
	l.stats.RecvBytes += uint64(len(p))
	// 立刻 ACK：把「已连续收到」的位置告诉对端，让它能裁剪重发缓冲。
	var body [0]byte
	if c != nil && c.st != nil {
		if err := l.writeFrame(c.st, frameAck, s.sid, s.recvOffset, body[:]); err != nil {
			l.log.Debugf("写 ACK 失败 sid=%d offset=%d: %v", s.sid, s.recvOffset, err)
		}
	}
	l.cond.Broadcast()
}

// ackLocked 推进发送游标并裁剪重发缓冲。
func (l *Link) ackLocked(s *Stream, off uint64) {
	if off <= s.sendBase || off > s.sendEnd {
		return
	}
	delta := off - s.sendBase
	s.wbuf = s.wbuf[delta:]
	s.sendBase = off
	if s.flushPos < s.sendBase {
		s.flushPos = s.sendBase
	}
	l.cond.Broadcast()
}

// checkPeerLocked 校验对端报的「已收偏移清单」与本端发送状态自洽。
//
// 判据：对每条流，sendBase（对端确认过）≤ 对端已收 ≤ sendEnd（本端交出的量）。
// 越界说明对端记错了流、或者我们记错了 — 宁可放弃这次迁移，也不要在
// 一个说不清的偏移上继续传（那会直接变成数据错位）。
func (l *Link) checkPeerLocked(peer []proto.StreamResume) error {
	seen := make(map[uint32]bool, len(peer))
	for _, r := range peer {
		s := l.streams[r.SID]
		if s == nil {
			return fmt.Errorf("%w: 对端报来未知流 sid=%d", ErrHello, r.SID)
		}
		seen[r.SID] = true
		if r.RecvOffset > s.sendEnd {
			return fmt.Errorf("%w: sid=%d 对端已收 %d 超过本端已发 %d",
				ErrHello, r.SID, r.RecvOffset, s.sendEnd)
		}
		if r.RecvOffset < s.sendBase {
			return fmt.Errorf("%w: sid=%d 对端已收 %d 落后于已确认 %d",
				ErrHello, r.SID, r.RecvOffset, s.sendBase)
		}
	}
	return nil
}

func (l *Link) checkPeer(peer []proto.StreamResume) error {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.checkPeerLocked(peer)
}

// helloLocked 生成本端的 LinkHello（调用方持锁）。
func (l *Link) helloLocked(epoch uint64) proto.LinkHello {
	h := proto.LinkHello{Epoch: epoch}
	for sid, s := range l.streams {
		h.Streams = append(h.Streams, proto.StreamResume{
			SID:        sid,
			ServiceID:  s.serviceID,
			RecvOffset: s.recvOffset,
		})
	}
	return h
}

// writeFrame 在流上写一帧（调用方持 l.mu，保证帧不交错）。
func (l *Link) writeFrame(st *quic.Stream, typ byte, sid uint32, off uint64, payload []byte) error {
	var hdr [frameHdrLen]byte
	hdr[0] = typ
	binary.BigEndian.PutUint32(hdr[1:5], sid)
	binary.BigEndian.PutUint64(hdr[5:13], off)
	binary.BigEndian.PutUint32(hdr[13:17], uint32(len(payload)))
	if _, err := st.Write(hdr[:]); err != nil {
		return err
	}
	if len(payload) > 0 {
		if _, err := st.Write(payload); err != nil {
			return err
		}
	}
	return nil
}

// ---------------------------------------------------------------------------
// Hello 编解码
// ---------------------------------------------------------------------------

func writeHello(st *quic.Stream, h proto.LinkHello) error {
	b, err := json.Marshal(h)
	if err != nil {
		return err
	}
	var hdr [5]byte
	hdr[0] = proto.FrameLinkHello
	binary.BigEndian.PutUint32(hdr[1:], uint32(len(b)))
	if _, err := st.Write(hdr[:]); err != nil {
		return err
	}
	_, err = st.Write(b)
	return err
}

func readHello(st *quic.Stream) (proto.LinkHello, error) {
	var out proto.LinkHello
	var hdr [5]byte
	if _, err := io.ReadFull(st, hdr[:]); err != nil {
		return out, fmt.Errorf("link: 读 Hello 头失败: %w", err)
	}
	if hdr[0] != proto.FrameLinkHello {
		return out, fmt.Errorf("%w: 首帧不是 LinkHello（0x%02x）", ErrHello, hdr[0])
	}
	n := binary.BigEndian.Uint32(hdr[1:])
	if n == 0 || n > 64<<10 {
		return out, fmt.Errorf("%w: Hello 长度非法 %d", ErrHello, n)
	}
	body := make([]byte, n)
	if _, err := io.ReadFull(st, body); err != nil {
		return out, fmt.Errorf("link: 读 Hello 体失败: %w", err)
	}
	if err := json.Unmarshal(body, &out); err != nil {
		return out, fmt.Errorf("%w: Hello 解析失败: %v", ErrHello, err)
	}
	return out, nil
}

// writeHelloCtx 带上调用方的截止时间写 Hello：对端不接流时不能无限等。
func writeHelloCtx(ctx context.Context, st *quic.Stream, hello proto.LinkHello) error {
	if dl, ok := ctx.Deadline(); ok {
		_ = st.SetDeadline(dl)
		defer func() { _ = st.SetDeadline(time.Time{}) }()
	}
	if err := writeHello(st, hello); err != nil {
		return fmt.Errorf("link: 写 LinkHello 失败: %w", err)
	}
	return nil
}

// readFrame 读一个链路帧。读到 LinkHello 说明对端在同一流上又发了一次握手，
// 属于协议错误（每个载体流只在开头有一次 Hello）。
func readFrame(st *quic.Stream) (typ byte, sid uint32, off uint64, payload []byte, err error) {
	var hdr [frameHdrLen]byte
	if _, err = io.ReadFull(st, hdr[:1]); err != nil {
		return
	}
	typ = hdr[0]
	if typ == proto.FrameLinkHello {
		return 0, 0, 0, nil, fmt.Errorf("%w: 已建链的流上收到第二个 LinkHello", ErrHello)
	}
	if _, err = io.ReadFull(st, hdr[1:]); err != nil {
		return
	}
	sid = binary.BigEndian.Uint32(hdr[1:5])
	off = binary.BigEndian.Uint64(hdr[5:13])
	n := binary.BigEndian.Uint32(hdr[13:17])
	if n > maxFramePayload {
		return 0, 0, 0, nil, fmt.Errorf("link: 帧载荷超限 %d", n)
	}
	if n > 0 {
		payload = make([]byte, n)
		if _, err = io.ReadFull(st, payload); err != nil {
			return
		}
	}
	return
}

func describeResume(rs []proto.StreamResume) string {
	if len(rs) == 0 {
		return "[]"
	}
	s := "["
	for i, r := range rs {
		if i > 0 {
			s += " "
		}
		s += fmt.Sprintf("sid=%d:recv=%d", r.SID, r.RecvOffset)
	}
	return s + "]"
}

// ---------------------------------------------------------------------------
// 逻辑流
// ---------------------------------------------------------------------------

// Stream 是链路上的一条逻辑流（对应一条 TCP 隧道/一条公网连接）。
//
// 写：应用 → wbuf → 当前载体上的 data 帧；未确认的字节留着等重发。
// 读：data 帧 → 按 recvOffset 去重/排序 → rbuf → 应用。
type Stream struct {
	link      *Link
	sid       uint32
	serviceID uint32

	// 发送侧游标：sendBase（已确认）≤ flushPos（已上线）≤ sendEnd（已交出）。
	sendBase uint64
	flushPos uint64
	sendEnd  uint64
	wbuf     []byte

	// 接收侧：recvOffset 是「已连续收到」的字节数，也是去重判据。
	recvOffset   uint64
	pending      map[uint64][]byte
	pendingBytes uint64
	rbuf         []byte
	eof          bool

	closed  bool
	finSent bool
}

func newStream(l *Link, sid, serviceID uint32) *Stream {
	return &Stream{link: l, sid: sid, serviceID: serviceID}
}

// SID 是链路内唯一流号。
func (s *Stream) SID() uint32 { return s.sid }

// ServiceID 是这条流对应的服务（隧道 port 授权里的 service_id）。
func (s *Stream) ServiceID() uint32 { return s.serviceID }

// Read 读链路交付的字节。
func (s *Stream) Read(p []byte) (int, error) {
	l := s.link
	l.mu.Lock()
	defer l.mu.Unlock()
	for len(s.rbuf) == 0 {
		if s.closed || l.closed {
			return 0, io.EOF
		}
		if s.eof {
			return 0, io.EOF
		}
		l.cond.Wait()
	}
	n := copy(p, s.rbuf)
	s.rbuf = s.rbuf[n:]
	return n, nil
}

// Write 把字节写进链路：先进重发缓冲，再尽力上线；窗口满或迁移冻结时阻塞。
func (s *Stream) Write(p []byte) (int, error) {
	l := s.link
	l.mu.Lock()
	defer l.mu.Unlock()

	written := 0
	for written < len(p) {
		for l.frozen || s.closed || l.closed ||
			(s.sendEnd-s.sendBase) >= maxUnacked && l.conn != nil {
			if s.closed || l.closed {
				return written, ErrStreamClosed
			}
			l.cond.Wait()
		}
		n := min(len(p)-written, maxFramePayload)
		chunk := p[written : written+n]
		if room := maxUnacked - (s.sendEnd - s.sendBase); uint64(n) > room {
			n = int(room)
			if n <= 0 {
				l.cond.Wait()
				continue
			}
			chunk = p[written : written+n]
		}
		s.wbuf = append(s.wbuf, chunk...)
		s.sendEnd += uint64(n)
		l.stats.SendBytes += uint64(n)
		written += n
		if !l.frozen && l.conn != nil {
			s.flushLocked()
		}
	}
	return written, nil
}

// flushLocked 把 flushPos 之后的字节写到当前链（调用方持锁）。
func (s *Stream) flushLocked() {
	l := s.link
	conn := l.conn
	if conn == nil {
		return
	}
	for s.flushPos < s.sendEnd {
		end := min(s.sendEnd, s.flushPos+maxFramePayload)
		chunk := s.wbuf[s.flushPos-s.sendBase : end-s.sendBase]
		if err := l.writeFrame(conn.st, frameData, s.sid, s.flushPos, chunk); err != nil {
			l.log.Debugf("写 data 帧失败 sid=%d offset=%d: %v", s.sid, s.flushPos, err)
			return
		}
		s.flushPos = end
	}
}

// Close 结束这条逻辑流（发 FIN，不再接受新写入）。
func (s *Stream) Close() error {
	l := s.link
	l.mu.Lock()
	defer l.mu.Unlock()
	if s.closed {
		return nil
	}
	s.closed = true
	if !s.finSent && l.conn != nil {
		_ = l.writeFrame(l.conn.st, frameFin, s.sid, s.sendEnd, nil)
		s.finSent = true
	}
	l.cond.Broadcast()
	return nil
}
