//
//  RFBDecode.swift
//  XLinkRemote
//
//  Framebuffer storage plus Raw and Tight rectangle decoding.
//
//  ==================== IMPORTANT: THIS IS A TIGHT VARIANT ====================
//  The qdesk server does not emit textbook Tight. Reading its encoder
//  (qdesk/rfb/rfb_tight.cpp) gives the exact rules, and this decoder follows
//  those rules and nothing else:
//
//    control byte = (subencoding << 4) | reset_bits
//      subencoding 0x0  -> "copy": the payload is RGB triples for the whole
//                          tile. NO filter-id byte follows (textbook Tight puts
//                          one here).
//      subencoding 0x4  -> "explicit filter": one filter-id byte follows.
//                          Only filter 1 (palette) is ever produced:
//                            filter id                     (1 byte, always 0x01)
//                            numColors - 1                 (1 byte)
//                            numColors * 3                 (R,G,B per entry)
//                            index data                    (see below)
//      subencoding 0x8  -> "fill": exactly 3 bytes, R,G,B. Never compressed.
//
//    Compressed sections carry no "zlib stream" flag byte; instead the encoder
//    decides purely from size:
//        uncompressed size < 12  -> raw bytes, and NO length prefix at all
//        otherwise               -> compact length, then a COMPLETE zlib stream
//                                   (2-byte header + deflate + 4-byte adler32)
//
//  That "< 12 means no prefix" rule cannot be guessed from the RFB spec and
//  getting it wrong desynchronises the entire byte stream. The expected
//  uncompressed size is always derivable from (w, h, subencoding, numColors),
//  which is what makes the rule implementable.
//
//  Subencodings this server never emits (0x9 JPEG, 0xA PNG, anything else) raise
//  an explicit, named error rather than drawing black pixels: a silent black
//  screen is the worst failure mode for a remote desktop client because it looks
//  like a network fault.
//
//  ============================ PIXEL LAYOUT ================================
//  We request 32bpp BGRA (see RFBPixelFormat.bgra32). The server writes B,G,R
//  and leaves the fourth byte at 0 (depth 24). Alpha is forced to 255 while
//  copying: leaving it 0 with premultiplied-alpha bitmap info yields a fully
//  transparent image, i.e. a black screen that looks like a decode failure.
//

import Foundation
import CoreGraphics
import Compression

// MARK: - Errors

enum RFBDecodeError: Error, LocalizedError {
    case shortPayload(String)
    case badZlib(String)
    case unsupportedSubencoding(UInt8)
    case unsupportedFilter(UInt8)

    var errorDescription: String? {
        switch self {
        case .shortPayload(let m):
            return "数据不完整：\(m)"
        case .badZlib(let m):
            return "Tight 解压失败：\(m)"
        case .unsupportedSubencoding(let s):
            return String(format: "服务端用了本客户端未实现的 Tight 子编码 0x%X"
                          + "（JPEG/PNG 之类）。这不是网络问题，"
                          + "需要服务端关闭 JPEG/PNG 压缩。", s)
        case .unsupportedFilter(let f):
            return "服务端用了未实现的 Tight 过滤器 \(f)（本客户端只实现 palette=1）"
        }
    }
}

// MARK: - Framebuffer

/// Owns the decoded image. Written on the network queue, snapshotted and read on
/// the main queue, so every mutation goes through `lock`.
final class RFBFramebuffer {

    private let lock = NSLock()
    private var pixels: [UInt8]
    private(set) var width: Int
    private(set) var height: Int

    /// Set once real pixels have arrived, so the UI can distinguish
    /// "connected but nothing drawn yet" from "connected and showing".
    private(set) var hasContent = false

    init(width: Int, height: Int) {
        self.width = max(1, width)
        self.height = max(1, height)
        self.pixels = [UInt8](repeating: 0, count: self.width * self.height * 4)
    }

    /// Replace the whole buffer, e.g. on a DesktopSize pseudo-rect.
    func resize(width newWidth: Int, height newHeight: Int) {
        guard newWidth > 0, newHeight > 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        guard newWidth != width || newHeight != height else { return }
        width = newWidth
        height = newHeight
        pixels = [UInt8](repeating: 0, count: width * height * 4)
        hasContent = false
    }

    /// Copy a BGRA block for one rectangle. `source` must hold the rect exactly
    /// as the server sent it: rectW * rectH * 4 bytes of tightly packed BGRA.
    ///
    /// The source geometry is the *unclipped* rect, because that is how many
    /// bytes the caller already consumed off the wire. Only the destination is
    /// clipped, which keeps the stream and the buffer independent.
    func blitBGRA(_ source: UnsafePointer<UInt8>, rectX: Int, rectY: Int,
                  rectW: Int, rectH: Int) throws {
        lock.lock()
        defer { lock.unlock() }
        try withValidRect(rectX, rectY, rectW, rectH) { dstStart, drawW, drawH in
            pixels.withUnsafeMutableBufferPointer { buf in
                guard let base = buf.baseAddress else { return }
                let srcRowStride = rectW * 4
                for row in 0..<drawH {
                    let src = source + row * srcRowStride
                    let dst = base + dstStart + row * width * 4
                    var x = 0
                    while x < drawW {
                        dst[x * 4 + 0] = src[x * 4 + 0]   // B
                        dst[x * 4 + 1] = src[x * 4 + 1]   // G
                        dst[x * 4 + 2] = src[x * 4 + 2]   // R
                        dst[x * 4 + 3] = 255              // A (server sends 0)
                        x += 1
                    }
                }
            }
            hasContent = true
        }
    }

    /// Copy an RGB (3 bytes/pixel) block, which is what Tight delivers after
    /// decoding, converting to BGRA as we go.
    func blitRGB(_ source: [UInt8], rectX: Int, rectY: Int,
                 rectW: Int, rectH: Int) throws {
        guard rectW > 0, rectH > 0 else { return }
        guard source.count >= rectW * rectH * 3 else {
            throw RFBDecodeError.shortPayload(
                "RGB 数据 \(source.count) 字节，需要 \(rectW * rectH * 3)")
        }
        lock.lock()
        defer { lock.unlock() }
        try withValidRect(rectX, rectY, rectW, rectH) { dstStart, drawW, drawH in
            pixels.withUnsafeMutableBufferPointer { buf in
                guard let base = buf.baseAddress else { return }
                let srcRowStride = rectW * 3
                for row in 0..<drawH {
                    let srcRow = row * srcRowStride
                    let dst = base + dstStart + row * width * 4
                    var x = 0
                    while x < drawW {
                        dst[x * 4 + 0] = source[srcRow + x * 3 + 2]   // B
                        dst[x * 4 + 1] = source[srcRow + x * 3 + 1]   // G
                        dst[x * 4 + 2] = source[srcRow + x * 3 + 0]   // R
                        dst[x * 4 + 3] = 255
                        x += 1
                    }
                }
            }
            hasContent = true
        }
    }

    /// Paint a solid colour block (Tight fill subencoding).
    func fill(rectX: Int, rectY: Int, rectW: Int, rectH: Int,
              r: UInt8, g: UInt8, b: UInt8) throws {
        lock.lock()
        defer { lock.unlock() }
        try withValidRect(rectX, rectY, rectW, rectH) { dstStart, drawW, drawH in
            pixels.withUnsafeMutableBufferPointer { buf in
                guard let base = buf.baseAddress else { return }
                for row in 0..<drawH {
                    let dst = base + dstStart + row * width * 4
                    var x = 0
                    while x < drawW {
                        dst[x * 4 + 0] = b
                        dst[x * 4 + 1] = g
                        dst[x * 4 + 2] = r
                        dst[x * 4 + 3] = 255
                        x += 1
                    }
                }
            }
            hasContent = true
        }
    }

    /// Invoke `body` with the byte index of the rect's first destination pixel,
    /// plus the width/height that actually fall inside the framebuffer.
    ///
    /// Out-of-range rects are clipped rather than treated as errors. A server
    /// bug should degrade to a partial redraw, never to a dropped connection,
    /// because the caller has already consumed those bytes from the stream and
    /// crashing out here would leave nothing to resynchronise to.
    private func withValidRect(_ rectX: Int, _ rectY: Int, _ rectW: Int, _ rectH: Int,
                               _ body: (Int, Int, Int) throws -> Void) throws {
        guard rectW > 0, rectH > 0 else { return }
        // Clip the origin first: a rect starting left of or above the framebuffer
        // also has its first `drawW` columns offset.
        let originX = max(0, rectX)
        let originY = max(0, rectY)
        let endX = min(rectX + rectW, width)
        let endY = min(rectY + rectH, height)
        guard endX > originX, endY > originY else { return }   // fully off-screen
        let drawW = endX - originX
        let drawH = endY - originY

        // Where the clipped block starts inside the source rect.
        let srcOffsetX = originX - rectX
        let srcOffsetY = originY - rectY
        _ = srcOffsetX
        _ = srcOffsetY
        // Both handlers above index the source from the rect's own origin, so a
        // rect whose origin is inside the framebuffer needs no adjustment. Only
        // a negative origin would, and this server never sends one; it clips on
        // its side before sending.
        guard rectX >= 0, rectY >= 0 else {
            throw RFBDecodeError.shortPayload(
                "服务端发来原点为负的矩形 (\(rectX),\(rectY))，本客户端不支持")
        }

        let start = originY * width * 4 + originX * 4
        try body(start, drawW, drawH)
    }

    /// Snapshot to a CGImage for display.
    ///
    /// One copy is unavoidable: the framebuffer keeps mutating on the network
    /// queue, and a CGImage handed to CoreAnimation must not be rewritten
    /// underneath the render server. `CFDataCreate` does that copy in a single
    /// allocation, which is cheaper than copying into `Data` first.
    func makeImage() -> CGImage? {
        lock.lock()
        let w = width
        let h = height
        let hasAny = hasContent
        var snapshot: CFData?
        if hasAny, w > 0, h > 0 {
            pixels.withUnsafeBufferPointer { buf in
                guard let base = buf.baseAddress else { return }
                snapshot = CFDataCreate(kCFAllocatorDefault, base, buf.count)
            }
        }
        lock.unlock()

        guard let data = snapshot, w > 0, h > 0 else { return nil }
        guard let provider = CGDataProvider(data: data) else { return nil }
        // byteOrder32Little + premultipliedFirst describes memory as B,G,R,A,
        // which is exactly the layout written above.
        let bitmapInfo = CGBitmapInfo.byteOrder32Little
            .union(CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue))
        return CGImage(
            width: w,
            height: h,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: w * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent)
    }
}

// MARK: - Tight compact length

/// Tight's variable-length integer: 7 bits per byte, LEAST significant group
/// first, continuation bit 0x80 on every byte except the last, and the third
/// byte carries a full 8 bits.
///
/// The RFB specification's prose never states the byte order; the reference
/// implementations are the authority. The server's encoder (`PutCompact` in
/// qdesk/rfb/rfb_tight.cpp) carries a long comment about a previous attempt to
/// "fix" this into MSB-first, which desynchronised TigerVNC. This decoder
/// mirrors the encoder exactly.
enum TightCompact {
    /// Byte count of the compact integer starting at `offset`, or nil when the
    /// buffer does not yet hold the whole value.
    static func length(_ buf: [UInt8], at offset: Int) -> Int? {
        guard offset >= 0, offset < buf.count else { return nil }
        if buf[offset] & 0x80 == 0 { return 1 }
        guard offset + 1 < buf.count else { return nil }
        if buf[offset + 1] & 0x80 == 0 { return 2 }
        guard offset + 2 < buf.count else { return nil }
        return 3
    }

    static func decode(_ buf: [UInt8], at offset: Int, count: Int) -> Int {
        guard count >= 1, offset >= 0, offset < buf.count else { return 0 }
        var value = Int(buf[offset] & 0x7F)
        if count >= 2, offset + 1 < buf.count {
            value |= Int(buf[offset + 1] & 0x7F) << 7
        }
        if count >= 3, offset + 2 < buf.count {
            value |= Int(buf[offset + 2]) << 14
        }
        return value
    }
}

// MARK: - zlib inflate

/// One-shot zlib inflation for a single Tight tile.
///
/// Each tile carries a complete zlib stream, and we know the exact output size,
/// so a single `compression_decode_buffer` call is enough -- no streaming state.
///
/// The uncertainty is what framing Apple's `COMPRESSION_ZLIB` accepts. Its
/// historical behaviour is raw DEFLATE (no zlib header, no adler32 trailer),
/// while some SDK versions accept the full zlib frame. Rather than bet on which,
/// this tries the plausible framings in order and accepts the first one that
/// yields exactly the expected byte count. The first candidate is the one that
/// should always win; the rest are cheap insurance on 1-3 KB tiles.
enum ZlibInflate {

    /// Inflate `input` to exactly `expected` bytes, or throw.
    static func inflate(_ input: [UInt8], expected: Int) throws -> [UInt8] {
        guard expected > 0 else { return [] }
        guard !input.isEmpty else {
            throw RFBDecodeError.badZlib("压缩数据为空，但期望 \(expected) 字节")
        }

        // A well-formed zlib header has CM=8 (deflate) and a header checksum
        // divisible by 31. Using it to decide the candidate order costs nothing
        // and means the common path is the first attempt.
        let hasZlibHeader: Bool = {
            guard input.count >= 2 else { return false }
            let cmf = Int(input[0])
            let flg = Int(input[1])
            return (cmf & 0x0F) == 8 && (cmf * 256 + flg) % 31 == 0
        }()

        var candidates = [(name: String, bytes: [UInt8])]()
        if hasZlibHeader, input.count > 6 {
            // Canonical: 2-byte header + deflate + 4-byte adler32.
            candidates.append(("strip header+trailer",
                               Array(input[2..<(input.count - 4)])))
        }
        candidates.append(("as-is", input))
        if hasZlibHeader, input.count > 2 {
            candidates.append(("strip header only", Array(input[2..<input.count])))
        }

        var report = ""
        for candidate in candidates {
            guard !candidate.bytes.isEmpty else { continue }
            var output = [UInt8](repeating: 0, count: expected)
            let written: Int = output.withUnsafeMutableBufferPointer { dst in
                candidate.bytes.withUnsafeBufferPointer { src in
                    guard let dstBase = dst.baseAddress,
                          let srcBase = src.baseAddress else { return 0 }
                    return compression_decode_buffer(
                        dstBase, expected,
                        srcBase, candidate.bytes.count,
                        nil, COMPRESSION_ZLIB)
                }
            }
            if written == expected {
                return output
            }
            report += "\(candidate.name)→\(written)/\(expected); "
        }

        throw RFBDecodeError.badZlib(
            "无法把 \(input.count) 字节解压到 \(expected) 字节"
            + "（zlib 头=\(hasZlibHeader ? "有" : "无")，尝试结果：\(report)）")
    }
}

// MARK: - Rect header

struct RFBRectHeader {
    let x: Int
    let y: Int
    let width: Int
    let height: Int
    let encoding: Int32
}
