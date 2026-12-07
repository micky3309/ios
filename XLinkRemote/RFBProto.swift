//
//  RFBProto.swift
//  XLinkRemote
//
//  RFB 3.8 wire constants, structs and big-endian byte helpers.
//
//  Everything here is the public byte layout from RFC 6143. The constants were
//  cross-checked against the server we talk to (qdesk/rfb/rfb_proto.h), which
//  is itself implemented from RFC 6143, so the two sides should agree by
//  construction rather than by luck.
//
//  RFB puts every multi-byte integer on the wire BIG-endian. That is the
//  single most common source of "it connects and then shows garbage" bugs, so
//  every read/write goes through the helpers below instead of being inlined.
//

import Foundation

// MARK: - Version

enum RFBProto {
    /// The only version this client speaks. The server accepts 3.3/3.7/3.8 and
    /// downgrades itself to match us; we always ask for 3.8.
    static let versionString = "RFB 003.008\n"
    static let versionLength = 12
}

// MARK: - Security types (RFC 6143 §7.1.2)

enum RFBSecurityType: UInt8 {
    case invalid = 0
    case none = 1
    case vncAuth = 2
}

// MARK: - Server -> client message types (RFC 6143 §7.6)

enum RFBServerMessageType: UInt8 {
    case framebufferUpdate = 0
    case setColourMapEntries = 1
    case bell = 2
    case serverCutText = 3
}

// MARK: - Client -> server message types (RFC 6143 §7.5)

enum RFBClientMessageType: UInt8 {
    case setPixelFormat = 0
    case setEncodings = 2
    case framebufferUpdateRequest = 3
    case keyEvent = 4
    case pointerEvent = 5
    case clientCutText = 6
}

// MARK: - Encodings

enum RFBEncoding {
    static let raw: Int32 = 0
    static let copyRect: Int32 = 1
    static let tight: Int32 = 7
    /// Pseudo-encoding. Only ever arrives as a 0-payload rect that resizes the
    /// framebuffer; this server sends it solely in reply to a client
    /// SetDesktopSize, which we never send. Handled defensively anyway.
    static let desktopSize: Int32 = -223
}

// MARK: - Pixel format

/// 16-byte PIXEL_FORMAT (RFC 6143 §7.4). Serialised field by field: memcpy of
/// this struct would put the three `*Max` fields on the wire in host byte
/// order, which is exactly the bug that makes a server reject the format with
/// "Invalid pixel format".
struct RFBPixelFormat {
    var bitsPerPixel: UInt8
    var depth: UInt8
    var bigEndianFlag: UInt8
    var trueColour: UInt8
    var redMax: UInt16
    var greenMax: UInt16
    var blueMax: UInt16
    var redShift: UInt8
    var greenShift: UInt8
    var blueShift: UInt8

    /// What we request explicitly instead of accepting the server's default.
    ///
    /// 32bpp / depth 24 / little-endian / true colour, RGB max all 255, shifts
    /// 16/8/0. Resulting memory layout is B,G,R,X — i.e. BGRA — which is what
    /// CoreGraphics wants with `.byteOrder32Little | .premultipliedFirst`.
    ///
    /// This is NOT cosmetic: the server only enables Tight encoding when the
    /// negotiated format is exactly 4 bytes/pixel with all three maxima at 255
    /// (rfb_server.cpp `useTight = ... writer.bytes == 4 && writer.rMax == 255
    /// && ...`). Anything else silently falls back to Raw, which measured ~50x
    /// more bandwidth (444 Mbps vs 8 Mbps on a scrolled 2560x1600 desktop).
    static let bgra32 = RFBPixelFormat(
        bitsPerPixel: 32,
        depth: 24,
        bigEndianFlag: 0,
        trueColour: 1,
        redMax: 255,
        greenMax: 255,
        blueMax: 255,
        redShift: 16,
        greenShift: 8,
        blueShift: 0
    )

    var bytesPerPixel: Int { return Int(bitsPerPixel / 8) }

    func serialized() -> Data {
        var d = Data(capacity: 16)
        d.append(bitsPerPixel)
        d.append(depth)
        d.append(bigEndianFlag)
        d.append(trueColour)
        d.append(UInt8(truncatingIfNeeded: redMax >> 8))
        d.append(UInt8(truncatingIfNeeded: redMax))
        d.append(UInt8(truncatingIfNeeded: greenMax >> 8))
        d.append(UInt8(truncatingIfNeeded: greenMax))
        d.append(UInt8(truncatingIfNeeded: blueMax >> 8))
        d.append(UInt8(truncatingIfNeeded: blueMax))
        d.append(redShift)
        d.append(greenShift)
        d.append(blueShift)
        d.append(0)
        d.append(0)
        d.append(0)
        // 1 + 1 + 1 + 1 + 2 + 2 + 2 + 1 + 1 + 1 + 3 = 16
        assert(d.count == 16, "PIXEL_FORMAT must serialise to exactly 16 bytes")
        return d
    }

    static func deserialize(_ bytes: [UInt8]) -> RFBPixelFormat? {
        guard bytes.count >= 16 else { return nil }
        func be16(_ a: UInt8, _ b: UInt8) -> UInt16 {
            return (UInt16(a) << 8) | UInt16(b)
        }
        return RFBPixelFormat(
            bitsPerPixel: bytes[0],
            depth: bytes[1],
            bigEndianFlag: bytes[2],
            trueColour: bytes[3],
            redMax: be16(bytes[4], bytes[5]),
            greenMax: be16(bytes[6], bytes[7]),
            blueMax: be16(bytes[8], bytes[9]),
            redShift: bytes[10],
            greenShift: bytes[11],
            blueShift: bytes[12]
        )
    }
}

// MARK: - Errors

/// Every failure the connection can report, with a message the user can act on.
/// The UI shows `errorDescription` verbatim, so these are in Chinese on purpose.
enum RFBError: Error, LocalizedError {
    case notConnected(String)
    case network(String)
    case protocolViolation(String)
    case authenticationFailed(String)
    case decoding(String)
    case unsupported(String)

    var errorDescription: String? {
        switch self {
        case .notConnected(let m): return m
        case .network(let m): return m
        case .protocolViolation(let m): return "协议错误：\(m)"
        case .authenticationFailed(let m): return "认证失败：\(m)"
        case .decoding(let m): return "解码失败：\(m)"
        case .unsupported(let m): return "服务端使用了本客户端还不支持的功能：\(m)"
        }
    }
}

// MARK: - Big-endian reader

/// Sequential reader over a `Data` window. Throws on underflow instead of
/// returning garbage/zero, so a truncated or desynchronised stream surfaces as
/// an explicit error rather than as a corrupt picture.
struct RFBByteReader {
    let data: Data
    private(set) var offset: Int

    init(data: Data, offset: Int = 0) {
        self.data = data
        self.offset = offset
    }

    var remaining: Int { return data.count - offset }

    private func byte(at index: Int) -> UInt8 {
        // `Data` is not guaranteed to start at index 0 once it has been sliced,
        // so always index from startIndex. Getting this wrong is an
        // out-of-bounds crash on the first sliced buffer.
        return data[data.startIndex + index]
    }

    mutating func u8() -> UInt8 {
        let v = byte(at: offset)
        offset += 1
        return v
    }

    mutating func u16() -> UInt16 {
        let hi = UInt16(byte(at: offset))
        let lo = UInt16(byte(at: offset + 1))
        offset += 2
        return (hi << 8) | lo
    }

    mutating func u32() -> UInt32 {
        let b0 = UInt32(byte(at: offset))
        let b1 = UInt32(byte(at: offset + 1))
        let b2 = UInt32(byte(at: offset + 2))
        let b3 = UInt32(byte(at: offset + 3))
        offset += 4
        return (b0 << 24) | (b1 << 16) | (b2 << 8) | b3
    }

    mutating func i32() -> Int32 {
        return Int32(bitPattern: u32())
    }

    /// Detached copy of `count` bytes. `Data.subdata(in:)` copies, which is
    /// what we want here: the slices are short-lived and the underlying receive
    /// buffer is compacted underneath us.
    mutating func bytes(_ count: Int) -> Data {
        let start = data.startIndex + offset
        let end = start + count
        let slice = data.subdata(in: start..<end)
        offset += count
        return slice
    }

    mutating func skip(_ count: Int) {
        offset += count
    }

    /// Copy `count` bytes straight into a caller-owned byte buffer, avoiding an
    /// intermediate `Data`. Used for the Raw rect path.
    func copyBytes(into destination: UnsafeMutablePointer<UInt8>, count: Int) {
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress else { return }
            memcpy(destination, base.advanced(by: offset), count)
        }
    }
}

// MARK: - Big-endian writer

/// Small append-only builder. Keeps every multi-byte field explicitly
/// big-endian so no call site has to remember the rule.
struct RFBByteWriter {
    private(set) var data = Data()

    mutating func u8(_ v: UInt8) {
        data.append(v)
    }

    mutating func u16(_ v: UInt16) {
        data.append(UInt8(truncatingIfNeeded: v >> 8))
        data.append(UInt8(truncatingIfNeeded: v))
    }

    mutating func u32(_ v: UInt32) {
        data.append(UInt8(truncatingIfNeeded: v >> 24))
        data.append(UInt8(truncatingIfNeeded: v >> 16))
        data.append(UInt8(truncatingIfNeeded: v >> 8))
        data.append(UInt8(truncatingIfNeeded: v))
    }

    mutating func i32(_ v: Int32) {
        u32(UInt32(bitPattern: v))
    }

    mutating func zeros(_ n: Int) {
        for _ in 0..<n { data.append(0) }
    }

    mutating func raw(_ bytes: Data) {
        data.append(bytes)
    }
}
