// Package proto 定义 qtun 的线协议：控制帧、数据流头、UDP datagram 头。
//
// 控制帧（跑在 stream 0 上）：
//
//	[1B type][4B len BE][len bytes payload]
//
// 数据流头（每条新建 TCP stream 的前 4 字节）：
//
//	[4B service_id BE]，之后是裸 TCP 字节流
//
// UDP datagram 头：
//
//	[4B service_id BE][2B addr_len BE][addr][payload]
package proto

import (
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
)

// ALPN 是 QUIC 握手时的应用层协议标识。
const ALPN = "qtun/1"

// 控制帧类型。
const (
	FrameHello       uint8 = 0x01
	FrameHelloAck    uint8 = 0x02
	FrameRegister    uint8 = 0x03
	FrameRegisterAck uint8 = 0x04
	FramePing        uint8 = 0x05
	FramePong        uint8 = 0x06
	FrameConfigPush  uint8 = 0x07
	FrameConfigAck   uint8 = 0x08
	FrameBye         uint8 = 0x09
	FrameError       uint8 = 0x0A

	// 打洞协调帧（P2 起）。
	//
	// 为什么走控制流而不是新开一条 stream：打洞协商只有一问一答、
	// 几十字节，且必须和心跳共用同一条已认证的连接 —— 单独开 stream
	// 会让服务端多一次 Accept + 一次鉴权上下文切换，收益为零。
	FramePunchOffer  uint8 = 0x0B // 服务端 → 客户端：请朝这些地址打洞
	FramePunchAnswer uint8 = 0x0C // 客户端 → 服务端：我打洞的结果
)

// FrameName 给日志用。
func FrameName(t uint8) string {
	switch t {
	case FrameHello:
		return "Hello"
	case FrameHelloAck:
		return "HelloAck"
	case FrameRegister:
		return "Register"
	case FrameRegisterAck:
		return "RegisterAck"
	case FramePing:
		return "Ping"
	case FramePong:
		return "Pong"
	case FrameConfigPush:
		return "ConfigPush"
	case FrameConfigAck:
		return "ConfigAck"
	case FrameBye:
		return "Bye"
	case FrameError:
		return "Error"
	case FramePunchOffer:
		return "PunchOffer"
	case FramePunchAnswer:
		return "PunchAnswer"
	case FrameVisitRequest:
		return "VisitRequest"
	case FrameVisitAck:
		return "VisitAck"
	case FramePeerPrepare:
		return "PeerPrepare"
	case FramePeerReady:
		return "PeerReady"
	case FramePathSwitch:
		return "PathSwitch"
	case FrameLinkHello:
		return "LinkHello"
	case FrameDirectHello:
		return "DirectHello"
	case FrameDirectAnswer:
		return "DirectAnswer"
	case FrameDirectPrepare:
		return "DirectPrepare"
	case FrameDirectReady:
		return "DirectReady"
	default:
		return fmt.Sprintf("Unknown(0x%02x)", t)
	}
}

// MaxFramePayload 是单个控制帧载荷的上限，防止对端用超长长度字段撑爆内存。
const MaxFramePayload = 1 << 20 // 1 MiB

// MaxDatagramSize 是单个 qtun UDP datagram 载荷（含 qtun 头）的上限。
//
// 取值依据（quic-go v0.66.0 源码核算，不能拍脑袋改）：
//
//	InitialPacketSize = 1280                       // internal/protocol/params.go:6
//	estimateMaxPayloadSize(1280) = 1280-1-20-16 = 1243   // connection.go
//	datagram_frame.MaxDataLen(1243)  = 1240         // 减去 1B 类型 + varint 长度
//
// 也就是说**默认 MTU 1280 下，QUIC DATAGRAM 最多能装 1240 字节**。
// 再减 qtun 头（4B service_id + 2B addr_len + addr，IPv4 地址约 14B）= 约 1220。
//
// PMTUD 若成功上探到 1452，上限放宽到约 1392——但路径上任何一个节点
// 丢弃 1452 的 ICMP 都让这个数不可知，所以**按最坏情况 1280 设计**。
//
// 违反后果：quic.Conn.SendDatagram 返回 DatagramTooLargeError，
// 我们的调用点只记日志不重传 → 表现为「信令通、UDP 静默丢失」。
// 这种 bug 极难现场定位，所以必须在上游挡住（见 EncodeDatagram）。
const MaxDatagramSize = 1240

// MaxDatagramPayload 是可以塞进一个 datagram 的业务载荷上限（已扣掉 qtun 头）。
//
// 头部最坏情况：4 + 2 + "255.255.255.255:65535"（21）= 27 字节。
// 用 27 而不是 14，是为了 IPv6 地址（"[::1]:40000" 也是 11，但完整 v6 是 47）也不超。
const MaxDatagramPayload = MaxDatagramSize - 4 - 2 - 47

// ErrDatagramTooLarge 表示业务载荷装不进一个 datagram。
var ErrDatagramTooLarge = errors.New("proto: datagram payload too large")

// ErrFrameTooLarge 表示对端声明的帧长度超过 MaxFramePayload。
var ErrFrameTooLarge = errors.New("proto: frame too large")

// WriteFrame 写一个控制帧。
func WriteFrame(w io.Writer, typ uint8, payload []byte) error {
	if len(payload) > MaxFramePayload {
		return fmt.Errorf("proto: payload too large: %d", len(payload))
	}
	var hdr [5]byte
	hdr[0] = typ
	binary.BigEndian.PutUint32(hdr[1:], uint32(len(payload)))
	if _, err := w.Write(hdr[:]); err != nil {
		return err
	}
	if len(payload) > 0 {
		if _, err := w.Write(payload); err != nil {
			return err
		}
	}
	return nil
}

// WriteJSON 写一个 JSON 编码的控制帧。
func WriteJSON(w io.Writer, typ uint8, v any) error {
	b, err := json.Marshal(v)
	if err != nil {
		return err
	}
	return WriteFrame(w, typ, b)
}

// ReadFrame 读一个控制帧。
func ReadFrame(r io.Reader) (typ uint8, payload []byte, err error) {
	var hdr [5]byte
	if _, err := io.ReadFull(r, hdr[:]); err != nil {
		return 0, nil, err
	}
	typ = hdr[0]
	n := binary.BigEndian.Uint32(hdr[1:])
	if n > MaxFramePayload {
		return 0, nil, fmt.Errorf("%w: %d bytes", ErrFrameTooLarge, n)
	}
	if n == 0 {
		return typ, nil, nil
	}
	payload = make([]byte, n)
	if _, err := io.ReadFull(r, payload); err != nil {
		return 0, nil, err
	}
	return typ, payload, nil
}

// ---------------------------------------------------------------------------
// 数据流头
// ---------------------------------------------------------------------------

// WriteStreamHeader 在一条新 stream 的开头写 service id。
func WriteStreamHeader(w io.Writer, serviceID uint32) error {
	var b [4]byte
	binary.BigEndian.PutUint32(b[:], serviceID)
	_, err := w.Write(b[:])
	return err
}

// ReadStreamHeader 读一条新 stream 开头的 service id。
func ReadStreamHeader(r io.Reader) (uint32, error) {
	var b [4]byte
	if _, err := io.ReadFull(r, b[:]); err != nil {
		return 0, err
	}
	return binary.BigEndian.Uint32(b[:]), nil
}

// ---------------------------------------------------------------------------
// UDP datagram 头
// ---------------------------------------------------------------------------

// EncodeDatagram 组装一个 UDP 载荷包。
//
// addrLen 用 2 字节而不是 4 字节：地址是 "host:port" 字符串，最长也不会超过 255 字节，
// 而 2 字节能表达 65535，足够。省下的 2 字节对 UDP 有意义。
//
// 超长时返回 ErrDatagramTooLarge 而不是默默截断或发出：
// QUIC DATAGRAM 不可靠、不重传，发一个注定被丢弃的超大包只会让问题更难查。
// 调用方（dataplane）负责选择「丢包」还是「分片」——目前是丢包 + 计数，
// 因为 UDP 应用层本来就必须容忍丢包。
func EncodeDatagram(serviceID uint32, addr string, payload []byte) ([]byte, error) {
	if len(addr) > 0xFFFF {
		return nil, fmt.Errorf("proto: addr too long: %d", len(addr))
	}
	need := 4 + 2 + len(addr) + len(payload)
	if need > MaxDatagramSize {
		return nil, fmt.Errorf("%w: need %d > %d (payload %d, addr %q)",
			ErrDatagramTooLarge, need, MaxDatagramSize, len(payload), addr)
	}
	buf := make([]byte, need)
	binary.BigEndian.PutUint32(buf[0:4], serviceID)
	binary.BigEndian.PutUint16(buf[4:6], uint16(len(addr)))
	n := 6 + copy(buf[6:], addr)
	copy(buf[n:], payload)
	return buf, nil
}

// DecodeDatagram 拆一个 UDP 载荷包。返回的 payload 是 buf 的切片，不复制。
func DecodeDatagram(buf []byte) (serviceID uint32, addr string, payload []byte, err error) {
	if len(buf) < 6 {
		return 0, "", nil, errors.New("proto: datagram too short")
	}
	serviceID = binary.BigEndian.Uint32(buf[0:4])
	addrLen := int(binary.BigEndian.Uint16(buf[4:6]))
	if len(buf) < 6+addrLen {
		return 0, "", nil, errors.New("proto: datagram truncated addr")
	}
	addr = string(buf[6 : 6+addrLen])
	payload = buf[6+addrLen:]
	return serviceID, addr, payload, nil
}
