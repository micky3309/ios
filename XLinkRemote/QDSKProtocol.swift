//
//  QDSKProtocol.swift
//  XLinkRemote
//
//  ============================ WHAT THIS FILE IS ===========================
//  Byte-exact codec for the QDSK wire protocol: the framing header, the
//  capability bitmap, and the three message families the remote screen's panels
//  need (FT_CTRL, FT_FILE, FT_TERM).
//
//  This file is deliberately pure: no sockets, no `Network`, no Foundation
//  streams, no UI. Every function turns bytes into values or values into bytes,
//  which makes it the one piece of a future QDSK transport that can be reused
//  as-is, and the only piece worth reviewing byte by byte.
//
//  ===================== WHY THIS IS NOT IN RFBProto.swift ==================
//  The two protocols disagree about nearly everything mechanical, and mixing
//  them in one file is how "it works but the numbers are wrong" bugs happen:
//
//    * byte order   -- RFB is BIG-endian (RFC 6143); QDSK is LITTLE-endian,
//                      because it is written straight out of a packed C struct
//                      on a little-endian host.
//    * framing      -- RFB messages have no length prefix at all; QDSK wraps
//                      everything in a 16-byte header carrying `len`.
//    * errors       -- RFB has no error channel at all; QDSK has a reply flag,
//                      an error flag and a signed result/errno field.
//
//  So this file gets its own LE reader/writer instead of reusing
//  `RFBByteReader` / `RFBByteWriter`. Two protocols, two byte orders, zero
//  shared assumptions.
//
//  ============================ THE REFERENCE ==============================
//  Ground truth is `qdesk/common.h` (packed structs, little-endian) and the
//  Android port that has been debugged against a real host
//  (`xdesk-android/.../Protocol.java`). Where the two disagreed, the C header
//  won. Four details in here are the kind that silently corrupt a session if
//  they are guessed, and each is called out at its definition:
//
//    1. FILE replies OR the reply bit into `op`; CTRL replies put it in `flags`.
//    2. `kFileError` has no result field -- its code rides in `flags` as int16.
//    3. `kFileList` never sets a "last page" bit; a short page is the only end.
//    4. The FT_TERM body is a raw UTF-8 byte stream and may split a character.
//

import Foundation
import CoreGraphics
import CryptoKit

// MARK: - Protocol constants

/// Everything the protocol fixes as a number or a size, in one place.
///
/// Named `QDSK` rather than `Proto` or `Constants` so a call site reads
/// `QDSK.fileMaxChunk`, which cannot be confused with the RFB side.
enum QDSK {

    // ---- framing --------------------------------------------------------

    /// 'QDSK' as read by a little-endian u32.
    static let magic: UInt32 = 0x5144_534B
    /// 'DSK2' little-endian. Used inside the client hello payload only.
    static let magic2: UInt32 = 0x324B_5344

    /// `WireHdr`: magic(4) + type(1) + flags(1) + aux(2) + len(4) + seq(4).
    static let headerLength = 16

    /// Bumped by the host when a frame body changes shape. A caps message with
    /// any other version is ignored by both sides.
    static let capsVersion: UInt16 = 1

    // ---- FT_VCONF --------------------------------------------------------

    /// `VideoConf`: version(2) + flags(2) + mbps(4) — 8 bytes.
    static let videoConfLength = 8
    /// The only version either side accepts. The host drops a request whose
    /// version differs (`HandleVideoConf`, qdesk/session.cpp).
    static let videoConfVersion: UInt16 = 1
    /// The clamp range `Protocol.java` applies before sending. The host clamps
    /// again against its own ceiling, so this is a client-side sanity bound, not
    /// the effective rate.
    static let videoConfMinMbps = 1
    static let videoConfMaxMbps = 200

    // ---- FT_CTRL --------------------------------------------------------

    /// `CtrlMsg`: op(2) + flags(2) + reqId(4) + result(4).
    static let controlLength = 12

    /// Set by the host on a reply; never set by a client.
    static let controlReplyFlag: UInt16 = 0x8000
    /// Set by the host when it refused or failed. `result` carries the code.
    static let controlErrorFlag: UInt16 = 0x4000

    // ---- FT_FILE --------------------------------------------------------

    /// `FileMsg`: op(2) + flags(2) + xid(4) + seq(4) + offset(8).
    static let fileHeaderLength = 20

    /// ============ Reply bit: the header says `op`, use `op` ================
    /// `common.h` documents control replies as `CtrlMsg{op|kCtrlReplyFlag, …}`
    /// and file replies as `FileMsg{op=kFileOpen|reply, …}` — in both cases the
    /// bit is OR'd into **`op`**, so both readers have to mask it before
    /// switching on the opcode. `power_rpc.cpp`'s `SendReply` also mirrors the
    /// bit into `flags` and `file_xfer.cpp` does not, so `flags` cannot be the
    /// authority for either channel. Test `op` first, accept `flags` as a
    /// courtesy, and never trust `flags` alone.
    static let fileReplyFlag: UInt16 = 0x8000
    static let fileErrorFlag: UInt16 = 0x4000

    /// Chunk size used by both directions. The host's read buffer is this size,
    /// so a larger chunk is not an error but is pointless.
    static let fileMaxChunk = 60 * 1024
    /// How many chunks may be in flight before an ack is required. This is the
    /// only flow control the protocol has: send faster and the host drops.
    static let fileWindowChunks = 8
    /// Hard ceiling the host enforces on a single transfer: 8 GiB.
    static let fileMaxBytes: UInt64 = 8 * 1024 * 1024 * 1024

    /// `FileOpenReq`: version(2) + flags(2) + size(8), then the UTF-8 path.
    static let fileOpenRequestLength = 12
    /// `FileOpenRsp`: result(4) + size(8) + mtime(8).
    static let fileOpenResponseLength = 20
    /// `FileListRsp`: result(4) + count(4) + page(4).
    static let fileListResponseLength = 12
    /// `FileListEntry`: size(8) + mtime(8) + nameLen(4) + isDir(1) + rsv(3).
    static let fileListEntryLength = 24

    static let fileFlagPull: UInt16 = 0x0001
    static let fileFlagPush: UInt16 = 0x0002
    static let fileFlagOverwrite: UInt16 = 0x0004
    static let fileVersion: UInt16 = 1

    /// The host caps a listing page here and — see `QDSKFileListPage` — has no
    /// "last page" flag at all.
    static let fileListMaxEntries = 256

    // ---- FT_TERM --------------------------------------------------------

    /// `TermMsg`: op(2) + cols(2) + rows(2) + rsv(2) + seq(4) + len(4).
    static let termHeaderLength = 16
    /// Largest FT_TERM payload either side will accept.
    static let termMaxPayload = 64 * 1024

    static let termMinCols = 20
    static let termMaxCols = 400
    static let termMinRows = 5
    static let termMaxRows = 200

    // ---- FT_AUDIOCFG / FT_AUDIO -----------------------------------------

    /// `AudioConfig` (`qdesk\common.h:204-211`): version(2) + codec(2) +
    /// sampleRate(4) + channels(2) + bits(2) + bitrateKbps(4).
    ///
    /// The u32 sits in the middle of the u16 pairs because the struct is copied
    /// to the wire with a plain `sizeof`, so the packed declaration order IS the
    /// byte order. Reading the fields in a "nicer" grouping is what breaks it.
    static let audioConfigLength = 16

    /// `AudioHdr` (`qdesk\common.h:313-318`): seq(4) + timestampMs(4) +
    /// frames(2) + rsv(2). Followed by whole ADTS frames and nothing else —
    /// no length prefixes, no partial frames (`common.h:309-312`).
    static let audioHeaderLength = 12

    /// `kAudioCodecAacLc` (`common.h:212`). The only codec the host produces.
    static let audioCodecAacLc: UInt16 = 1

    /// The 7-byte ADTS header the host writes in `BuildAdts`
    /// (`qdesk\p2\audio_host.cpp`): `h[1]=0xF1` sets protection_absent, so
    /// there is no CRC field and the header is 7 bytes, not 9.
    ///
    /// It is measured here only so the frame walk and the copy can skip it as a
    /// *prefix of the payload* — it is never stripped from a frame handed to the
    /// decoder. See `QDSKAudioPlayer`: the decoder self-describes from the ADTS
    /// header, so removing it leaves it parsing audio samples as a header.
    static let audioADTSHeaderLength = 7

    /// One AAC-LC long block, `kFrameSamples` in `audio_host.cpp`. A packet
    /// description may leave `mVariableFramesInPacket` at 0 only because the
    /// stream description declares this same value.
    static let audioFrameSamples: UInt32 = 1024

    /// `kAudioMaxPayload` (`common.h:320`): the host keeps one FT_AUDIO body
    /// under this. Used as a sanity ceiling for buffer sizing only — where a
    /// frame ends is decided by its own ADTS header, never by this number.
    static let audioMaxPayload = 8192

    /// `kMPEG4Object_AAC_LC` from `AudioToolbox/AudioFormat.h`.
    ///
    /// Spelled as a literal rather than the symbol because that C enum imports
    /// as a `RawRepresentable` struct, which would not assign to
    /// `mFormatFlags` without a `rawValue` hop this file has no other use for.
    ///
    /// Do NOT confuse it with the ADTS `profile` field: ADTS stores the object
    /// type MINUS ONE, so the host writes 1 (`AdtsInfo::profile`) where the
    /// decoder wants 2.
    static let audioObjectTypeAACLC: UInt32 = 2

    static func clampCols(_ value: Int) -> Int {
        return min(max(value, termMinCols), termMaxCols)
    }

    static func clampRows(_ value: Int) -> Int {
        return min(max(value, termMinRows), termMaxRows)
    }

    // ---- error text -----------------------------------------------------

    /// The user-facing sentence for a `kCtrlErr*` code.
    ///
    /// Codes arrive three ways: `CtrlMsg.result`, `CtrlMsg.flags` with the error
    /// bit, or `FileMsg.flags` for `kFileError`. All three funnel through here
    /// so the panels cannot disagree about what -4 means.
    static func errorText(_ code: Int32) -> String {
        switch code {
        case QDSKErrorCode.denied.rawValue:
            return "被控端拒绝了这次操作"
        case QDSKErrorCode.unsupported.rawValue:
            return "被控端不支持这个操作"
        case QDSKErrorCode.failed.rawValue:
            return "被控端执行失败"
        case QDSKErrorCode.busy.rawValue:
            return "被控端正忙，稍后再试"
        case QDSKErrorCode.badArguments.rawValue:
            return "参数不合法"
        case QDSKErrorCode.tooLate.rawValue:
            return "操作已经无法取消"
        default:
            return "被控端返回了错误码 \(code)"
        }
    }
}

// MARK: - Session hello

/// `HelloPayload`: the host's answer to a good client hello.
///
/// `codec` is the only field with a correctness consequence: 0 is H.264 and 1
/// is HEVC. The decoder supports both (HEVC parameter sets are VPS/SPS/PPS in
/// HEVC NAL numbering); a host reporting any other codec is refused with a
/// real message rather than a black screen that looks like a network fault.
struct QDSKHelloInfo: Equatable {

    static let codecH264: UInt16 = 0
    static let codecHEVC: UInt16 = 1

    let version: UInt16
    let codec: UInt16
    let width: UInt16
    let height: UInt16
    let fps: UInt16

    var isH264: Bool {
        return codec == QDSKHelloInfo.codecH264
    }

    /// True for the two codecs `QDSKVideoDecoder` can build a format
    /// description for: H.264 (SPS/PPS) and HEVC (VPS/SPS/PPS).
    var isSupportedCodec: Bool {
        return codec == QDSKHelloInfo.codecH264 || codec == QDSKHelloInfo.codecHEVC
    }

    var codecName: String {
        switch codec {
        case QDSKHelloInfo.codecH264: return "H.264"
        case QDSKHelloInfo.codecHEVC: return "HEVC"
        default: return "编码 \(codec)"
        }
    }

    /// Stream geometry is not known until this arrives, so it is reported as
    /// zero-safe: a host that sends 0x0 is malformed but must not divide by
    /// zero somewhere downstream.
    var size: CGSize {
        return CGSize(width: Int(width), height: Int(height))
    }
}

// MARK: - Audio

/// `AudioConfig`, the once-per-session FT_AUDIOCFG body (`common.h:204-211`).
///
/// These are the *encoder's* parameters, not the host's endpoint format: WASAPI
/// shared mode may hand the host six float32 channels at 48 kHz and the host
/// mixes/resamples down to exactly this (`common.h:200-203`). So nothing here
/// can be inferred from the first access unit and nothing may be hard-coded —
/// 44.1 kHz is a real possibility (`common.h:321-324`).
struct QDSKAudioConfig: Equatable {

    let version: UInt16
    let codec: UInt16
    let sampleRate: UInt32
    let channels: UInt16
    let bits: UInt16
    let bitrateKbps: UInt32

    var codecName: String {
        switch codec {
        case QDSK.audioCodecAacLc: return "AAC-LC"
        default: return "编码 \(codec)"
        }
    }

    /// A one-line description for the log, in the same shape as the FT_HELLO
    /// line so the two read together in a captured console.
    var summary: String {
        return "\(codecName) \(sampleRate)Hz \(channels)ch \(bits)bit @ \(bitrateKbps)kbps"
    }
}

/// `AudioHdr`, the 12-byte prefix of every FT_AUDIO body (`common.h:313-318`).
///
/// `sequence` is monotonic per session, so a gap means lost audio and *not*
/// corruption — worth logging differently, because the first is the network and
/// the second is a bug.
struct QDSKAudioHeader: Equatable {

    let sequence: UInt32
    let timestampMs: UInt32
    /// How many ADTS frames the host says it wrote. Diagnostics only: the walk
    /// uses each frame's own frame_length.
    let frames: UInt16
}

// MARK: - Input events

/// `InputEvent.kind`.
///
/// The host dispatches on these exact numbers (`session.cpp`, the input switch);
/// anything else is counted as dropped. `move` and `moveRelative` differ in
/// whether `x`/`y` are absolute stream pixels or deltas, which is why they are
/// separate cases rather than a flag.
enum QDSKInputKind: UInt32 {
    /// Absolute pointer position in stream pixels.
    case move = 0
    /// A button transition. `a` = button id, `b` = 1 pressed / 0 released.
    case button = 1
    /// `a` = signed wheel delta, one notch is 120. Bit 1 of `b` = horizontal.
    case wheel = 2
    /// `a` = Windows virtual-key code, `b` = 1 down / 0 up.
    case key = 3
    /// Relative pointer motion: `x`/`y` are deltas, not coordinates.
    case moveRelative = 5
}

// MARK: - Frame types

/// `WireHdr.type`. Only the three that the panels use are named; the media ones
/// are listed so a log dump is readable rather than a row of numbers.
enum QDSKFrameType: UInt8 {
    // ---- session / media (1-5) ------------------------------------------
    // These were missing until the native transport landed. Their absence was
    // not cosmetic: `QDSKFrameHeader.parse` refuses any type it cannot map, so
    // with only 6-17 named, the very first frame a host sends (FT_HELLO) was
    // rejected as a corrupt header and the handshake could never complete.
    case hello = 1
    case video = 2
    case stats = 3
    case input = 4
    case bye = 5

    case clientHello = 6
    case ack = 7
    case viewport = 8
    case caps = 9
    case cursor = 10
    case text = 11
    case cursorImage = 12
    case audioConfig = 13
    case audio = 14
    case control = 15
    case file = 16
    case term = 17

    // ---- P2 secure channel ----------------------------------------------
    case secHello = 18
    case secAccept = 19

    // ---- Bitrate request ------------------------------------------------
    // `Protocol.FT_VCONF`, client → host only. The host never answers: the rate
    // it accepted is only visible in the next FT_STATS (`rate=` clamped, `max=`
    // the ceiling). Gated by `kCapBitrateCtl` and dropped silently without it.
    case videoConf = 20

    var displayName: String {
        switch self {
        case .hello: return "Hello"
        case .video: return "Video"
        case .stats: return "Stats"
        case .input: return "Input"
        case .bye: return "Bye"
        case .clientHello: return "ClientHello"
        case .ack: return "Ack"
        case .viewport: return "Viewport"
        case .caps: return "Caps"
        case .cursor: return "Cursor"
        case .text: return "Text"
        case .cursorImage: return "CursorImage"
        case .audioConfig: return "AudioCfg"
        case .audio: return "Audio"
        case .control: return "Ctrl"
        case .file: return "File"
        case .term: return "Term"
        case .secHello: return "SecHello"
        case .secAccept: return "SecAccept"
        case .videoConf: return "VideoConf"
        }
    }

    /// Whether the host is allowed to send this type at all. Used by the
    /// transport to drop a direction it does not implement instead of
    /// mis-parsing it — FT_AUDIO before audio exists here would otherwise
    /// reach the video path.
    var isHostToClient: Bool {
        switch self {
        case .hello, .video, .stats, .ack, .caps, .cursor, .cursorImage,
             .audioConfig, .audio, .secAccept, .bye:
            return true
        case .input, .clientHello, .viewport, .text, .control, .file, .term,
             .secHello, .videoConf:
            return false
        }
    }
}

// MARK: - Capabilities

/// The `CapsMsg.flags` bitmap.
///
/// Two rules from the host side matter to the UI:
///
///   * Absence of an FT_CAPS frame means "no capabilities", not "unknown, assume
///     everything". The host only sends caps when it has something to grant.
///   * A frame gated by a capability the host did not grant is **silently
///     dropped** and counted as "dropped". There is no error, no timeout, no
///     log entry the client can see. That is why every panel checks the
///     capability *before* sending and explains itself instead of spinning.
struct QDSKCapabilities: OptionSet, Equatable {
    let rawValue: UInt16

    init(rawValue: UInt16) {
        self.rawValue = rawValue
    }

    static let relativePointer = QDSKCapabilities(rawValue: 0x0001)
    static let extendedButtons = QDSKCapabilities(rawValue: 0x0002)
    static let unicodeText = QDSKCapabilities(rawValue: 0x0004)
    static let cursorSync = QDSKCapabilities(rawValue: 0x0008)
    static let cursorImage = QDSKCapabilities(rawValue: 0x0010)
    static let audio = QDSKCapabilities(rawValue: 0x0020)
    /// Remote power: lock, power off, reboot, wake-on-LAN.
    static let control = QDSKCapabilities(rawValue: 0x0040)
    /// Browsing and transferring files on the host.
    static let file = QDSKCapabilities(rawValue: 0x0080)
    /// The host's pseudo-terminal.
    static let terminal = QDSKCapabilities(rawValue: 0x0100)
    /// Gates FT_VCONF. Without this bit the host drops every bitrate request
    /// (`HandleVideoConf`: "FT_VCONF ignored: client did not negotiate
    /// kCapBitrateCtl") — which looks exactly like a request that changed
    /// nothing, so the UI checks it before offering the switch.
    static let bitrateControl = QDSKCapabilities(rawValue: 0x0200)
    /// The host composites the system pointer into the video frames itself
    /// (qdesk DXGI display mode 3). When granted, the local overlay arrow must
    /// stay hidden or the user sees two cursors.
    static let cursorInFrame = QDSKCapabilities(rawValue: 0x0400)

    /// Everything a host can grant.
    static let all: QDSKCapabilities = [
        .relativePointer, .extendedButtons, .unicodeText, .cursorSync,
        .cursorImage, .audio, .control, .file, .terminal, .bitrateControl,
        .cursorInFrame
    ]
}

/// What the session currently believes about capabilities.
///
/// `unknown` is the honest state for a transport that never negotiates caps at
/// all — which is exactly the RFB path this app is on today. Collapsing it into
/// `.negotiated([])` would be a lie in one direction (implying the host said
/// "nothing") and would make the panels' copy vaguer than it needs to be.
enum QDSKCapabilityState: Equatable {
    case unknown
    case negotiated(QDSKCapabilities)

    /// Whether a frame gated by `capability` will be accepted by the host.
    ///
    /// `unknown` returns false: sending a gated frame into a stream that does
    /// not understand it is never safe, and a silent drop is the worst possible
    /// failure mode.
    func grants(_ capability: QDSKCapabilities) -> Bool {
        switch self {
        case .unknown:
            return false
        case .negotiated(let granted):
            return granted.contains(capability)
        }
    }
}

// MARK: - Frame header

/// `struct WireHdr`. 16 bytes, little-endian, `#pragma pack(1)` on the wire.
struct QDSKFrameHeader {

    var type: QDSKFrameType
    var flags: UInt8
    /// Meaning depends on the frame type; unused by everything in this file.
    var auxiliary: UInt16
    /// Body length in bytes, excluding this header.
    var bodyLength: UInt32
    var sequence: UInt32

    /// Validates the magic and the type, and refuses a body length that could
    /// not possibly fit — a corrupt header must not be allowed to become a huge
    /// allocation downstream.
    static func parse(_ data: Data) -> QDSKFrameHeader? {
        var reader = QDSKReader(data)
        guard let magic = reader.u32(), magic == QDSK.magic else { return nil }
        guard let rawType = reader.u8(), let type = QDSKFrameType(rawValue: rawType) else {
            return nil
        }
        guard let flags = reader.u8(),
              let aux = reader.u16(),
              let length = reader.u32(),
              let seq = reader.u32() else { return nil }
        // 16 MiB is comfortably above the terminal payload ceiling and well
        // below "a corrupted u32 turned into an allocation".
        guard length <= 16 * 1024 * 1024 else { return nil }
        return QDSKFrameHeader(type: type,
                               flags: flags,
                               auxiliary: aux,
                               bodyLength: length,
                               sequence: seq)
    }

    func serialized() -> Data {
        var writer = QDSKWriter()
        writer.u32(QDSK.magic)
        writer.u8(type.rawValue)
        writer.u8(flags)
        writer.u16(auxiliary)
        writer.u32(bodyLength)
        writer.u32(sequence)
        return writer.data
    }
}

// MARK: - FT_CTRL

/// `CtrlMsg.op`.
///
/// The power ops carry a delay in the request tail so the host can defer the
/// action long enough for this reply, the host's own FT_BYE and the user's
/// countdown to arrive before the machine goes away.
enum QDSKControlOp: UInt16 {
    case ping = 1
    case info = 2
    case lock = 3
    case powerOff = 4
    case reboot = 5
    /// "Tell me a MAC so I can ask you to send the magic packet."
    case powerOnHint = 6
    /// "Send the magic packet for this MAC."
    case wakeOnLAN = 7
    case cancelPower = 8

    var displayName: String {
        switch self {
        case .ping: return "Ping"
        case .info: return "Info"
        case .lock: return "锁屏"
        case .powerOff: return "关机"
        case .reboot: return "重启"
        case .powerOnHint: return "查询网卡"
        case .wakeOnLAN: return "唤醒"
        case .cancelPower: return "取消关机"
        }
    }

    /// Whether the op is a "power" op in the sense the countdown cares about.
    var isShutdownKind: Bool {
        return self == .powerOff || self == .reboot
    }
}

/// One decoded `CtrlMsg` plus its tail.
struct QDSKControlMessage: Equatable {
    var op: QDSKControlOp
    var flags: UInt16
    var requestID: UInt32
    var result: Int32
    var tail: Data

    /// ==================== WHERE THE REPLY BIT ACTUALLY LIVES ==============
    /// `common.h` documents the reply as `CtrlMsg{op|kCtrlReplyFlag, ...}` —
    /// the bit is OR'd into **`op`**, not `flags` — and `power_rpc.cpp`'s
    /// `SendReply` does exactly that:
    ///
    ///     m.op    = static_cast<uint16_t>(op | kCtrlReplyFlag);
    ///     m.flags = static_cast<uint16_t>(kCtrlReplyFlag |
    ///                                     (result != 0 ? kCtrlErrFlag : 0));
    ///
    /// It happens to write the bit into both, so a `flags`-only check works
    /// against this host. It is still the wrong check: `flags & kCtrlReplyFlag`
    /// reads a *mirrored* copy, and a host that followed the header comment
    /// without the implementation would leave `flags` at 0. Track both, and
    /// treat either one as authoritative. `op` is stored already masked, so
    /// the rest of the client can switch on it without knowing about the bit.
    var replyBitWasInOp: Bool

    /// The flags bit and the op bit are both accepted; `result` is the detail.
    /// Either an error bit or a non-zero result means the operation did not
    /// happen, and every one of those has to reach the user.
    var isError: Bool {
        return (flags & QDSK.controlErrorFlag) != 0 || result != 0
    }

    var isReply: Bool {
        return replyBitWasInOp || (flags & QDSK.controlReplyFlag) != 0
    }

    /// The error code to show, favouring `result` because that is where the
    /// host puts `kCtrlErr*`. A bare error bit with a zero result still has to
    /// produce something printable.
    var errorCode: Int32 {
        return result != 0 ? result : QDSKErrorCode.failed.rawValue
    }
}

// MARK: - FT_FILE

/// `FileMsg.op`, with the reply bit already stripped.
enum QDSKFileOp: UInt16 {
    case open = 1
    case data = 2
    case ack = 3
    case close = 4
    case error = 5
    case list = 6

    var displayName: String {
        switch self {
        case .open: return "Open"
        case .data: return "Data"
        case .ack: return "Ack"
        case .close: return "Close"
        case .error: return "Error"
        case .list: return "List"
        }
    }
}

/// The fixed part of a `FileMsg`, with the reply/error bits split out.
struct QDSKFileFrame {
    var op: QDSKFileOp
    var isReply: Bool
    var flags: UInt16
    var xid: UInt32
    var sequence: UInt32
    var offset: UInt64
    /// Everything past the 20-byte header: path, payload, digest or message.
    var tail: Data

    var isError: Bool {
        return (flags & QDSK.fileErrorFlag) != 0 || (flags & QDSK.controlErrorFlag) != 0
    }

    /// `kFileError` puts `kCtrlErr*` in `flags`, not in a result field.
    var errorCode: Int32 {
        return QDSK.fileErrorCode(flags: flags)
    }

    var errorReason: String {
        return String(data: tail, encoding: .utf8) ?? ""
    }
}

/// One directory entry from a `kFileList` reply.
struct QDSKFileEntry: Equatable {
    var name: String
    var size: UInt64
    /// Unix seconds. Zero when the host could not stat it.
    var modified: UInt64
    var isDirectory: Bool

    var modifiedDate: Date? {
        return modified > 0 ? Date(timeIntervalSince1970: TimeInterval(modified)) : nil
    }
}

/// One decoded page of a `kFileList` reply.
struct QDSKFileListPage {
    var result: Int32
    var page: UInt32
    var entries: [QDSKFileEntry]

    var isOK: Bool {
        return result == 0
    }

    /// ==================== THE ONLY END-OF-LISTING SIGNAL ==================
    /// `kFileListLast` exists in the header but the host never sets it
    /// (`file_xfer.cpp` has no reads of it at all), so a client that waits for
    /// a last-page flag waits forever, exactly one page deep.
    ///
    /// The tempting substitute — "a short page means the end" — is **also
    /// wrong**. The host pages by `page * kFileListMaxEntries` *and* caps each
    /// page at `kFileMaxChunk` bytes (`file_xfer.cpp:1476-1491`), so a directory
    /// of 300 short files yields one full page, and a directory of 8 files with
    /// very long names can yield a short first page with more behind it.
    ///
    /// The only sound end marker is an **empty page**: the host always returns
    /// the entries at indices `[page * 256, ...)`, so an empty page means the
    /// cursor ran past the end. Callers must keep requesting `page + 1` until
    /// this is true.
    var isLastPage: Bool {
        return entries.isEmpty
    }

    /// True when the page was cut short by the byte budget rather than by the
    /// entry count. Purely informational — it must NOT be used to stop paging.
    var wasByteLimited: Bool {
        return !entries.isEmpty && entries.count < QDSK.fileListMaxEntries
    }
}

/// One decoded `FileOpenRsp`.
struct QDSKFileOpenResponse {
    var result: Int32
    var size: UInt64
    var modified: UInt64

    var isOK: Bool {
        return result == 0
    }
}

// MARK: - FT_TERM

/// `TermMsg.op`.
enum QDSKTermOp: UInt16 {
    case start = 1
    case output = 2
    case input = 3
    case resize = 4
    case close = 5

    var displayName: String {
        switch self {
        case .start: return "Start"
        case .output: return "Output"
        case .input: return "Input"
        case .resize: return "Resize"
        case .close: return "Close"
        }
    }
}

/// One decoded `TermMsg`.
struct QDSKTermFrame {
    var op: QDSKTermOp
    var columns: UInt16
    var rows: UInt16
    var sequence: UInt32
    /// Raw tail bytes. For `.output` these are UTF-8 **and may end mid-glyph**;
    /// they must be fed to `QDSKIncrementalUTF8`, never to `String(data:encoding:)`
    /// directly, or one split emoji becomes two replacement characters.
    var payload: Data
}

// MARK: - Error codes

/// `kCtrlErr*`, shared by FT_CTRL and `kFileError`.
enum QDSKErrorCode: Int32 {
    case denied = -1
    case unsupported = -2
    case failed = -3
    case busy = -4
    case badArguments = -5
    /// `kCtrlErrTooLate` (`common.h`): the host understood the cancel but the
    /// operation had already gone past the point where it could be stopped. Only
    /// a cancel can produce this. It exists so the client can say "too late"
    /// instead of a generic failure, because the user is otherwise certain the
    /// shutdown was called off. A host old enough not to know this code simply
    /// never sends it.
    case tooLate = -6
}

// MARK: - Little-endian writer

/// Append-only builder. Every multi-byte field goes out little-endian, which is
/// the opposite of `RFBByteWriter` — see the file header.
struct QDSKWriter {
    private(set) var data = Data()

    init() {
        data = Data()
    }

    mutating func u8(_ value: UInt8) {
        data.append(value)
    }

    mutating func u16(_ value: UInt16) {
        data.append(UInt8(truncatingIfNeeded: value))
        data.append(UInt8(truncatingIfNeeded: value >> 8))
    }

    mutating func u32(_ value: UInt32) {
        data.append(UInt8(truncatingIfNeeded: value))
        data.append(UInt8(truncatingIfNeeded: value >> 8))
        data.append(UInt8(truncatingIfNeeded: value >> 16))
        data.append(UInt8(truncatingIfNeeded: value >> 24))
    }

    mutating func i32(_ value: Int32) {
        u32(UInt32(bitPattern: value))
    }

    mutating func u64(_ value: UInt64) {
        u32(UInt32(truncatingIfNeeded: value))
        u32(UInt32(truncatingIfNeeded: value >> 32))
    }

    mutating func raw(_ bytes: Data) {
        data.append(bytes)
    }

    mutating func zeros(_ count: Int) {
        data.append(Data(repeating: 0, count: count))
    }
}

// MARK: - Little-endian reader

/// Bounds-checked reader that returns `nil` instead of trapping.
///
/// Optional-returning is the right shape here: this parses bytes that arrived
/// over a network from a peer that may be a different version than us. A crash
/// in a parser is a worse outcome than a dropped frame.
struct QDSKReader {

    private let data: Data
    private(set) var offset: Int

    init(_ data: Data, offset: Int = 0) {
        self.data = data
        self.offset = max(0, offset)
    }

    var remaining: Int {
        return data.count - offset
    }

    /// `Data` may have a non-zero `startIndex` after slicing, so every raw
    /// index goes through `startIndex`. Indexing a slice from 0 is a crash.
    private func byte(at index: Int) -> UInt8? {
        guard index >= 0, index < data.count else { return nil }
        return data[data.startIndex + index]
    }

    mutating func u8() -> UInt8? {
        guard let value = byte(at: offset) else { return nil }
        offset += 1
        return value
    }

    mutating func u16() -> UInt16? {
        guard let low = byte(at: offset), let high = byte(at: offset + 1) else { return nil }
        offset += 2
        return UInt16(low) | (UInt16(high) << 8)
    }

    mutating func u32() -> UInt32? {
        guard let b0 = byte(at: offset),
              let b1 = byte(at: offset + 1),
              let b2 = byte(at: offset + 2),
              let b3 = byte(at: offset + 3) else { return nil }
        offset += 4
        return UInt32(b0)
            | (UInt32(b1) << 8)
            | (UInt32(b2) << 16)
            | (UInt32(b3) << 24)
    }

    mutating func i32() -> Int32? {
        guard let value = u32() else { return nil }
        return Int32(bitPattern: value)
    }

    mutating func u64() -> UInt64? {
        guard let low = u32(), let high = u32() else { return nil }
        return UInt64(low) | (UInt64(high) << 32)
    }

    mutating func bytes(_ count: Int) -> Data? {
        guard count >= 0, remaining >= count else { return nil }
        let start = data.startIndex + offset
        let slice = data.subdata(in: start..<(start + count))
        offset += count
        return slice
    }

    mutating func skip(_ count: Int) -> Bool {
        guard count >= 0, remaining >= count else { return false }
        offset += count
        return true
    }

    /// Everything that is left, without copying the offset forward.
    func rest() -> Data {
        guard remaining > 0 else { return Data() }
        let start = data.startIndex + offset
        return data.subdata(in: start..<data.endIndex)
    }
}

// MARK: - Incremental UTF-8 decode

/// Decodes a byte stream that may be cut at any point, including inside a
/// multi-byte character.
///
/// The terminal path needs this and nothing else does: FT_TERM output is a raw
/// byte stream chunked by the pty's write buffer, so a Chinese character or an
/// emoji routinely straddles two frames. Decoding each frame independently
/// turns every such character into two U+FFFD boxes, which looks like a broken
/// terminal rather than a broken decoder.
///
/// The implementation keeps up to three unread bytes and retries: UTF-8
/// continuation sequences are at most 4 bytes total, so at least one of the
/// first four truncation lengths always decodes cleanly. Keeping the state in
/// a value type means the caller can hold it in an `@Published` model without
/// threading concerns.
struct QDSKIncrementalUTF8 {

    /// Bytes held back because they did not yet form a complete character.
    private(set) var pending = Data()

    init() {}

    /// Feeds one frame's worth of bytes and returns whatever text is complete.
    ///
    /// Returns an empty string when the chunk was entirely a partial character,
    /// which is normal and must not be treated as "no output".
    mutating func decode(_ chunk: Data) -> String {
        guard !chunk.isEmpty else { return "" }

        var buffer = pending
        buffer.append(chunk)

        // Try the whole thing first; then progressively withhold 1, 2 and 3
        // trailing bytes until the prefix is valid UTF-8. The withheld bytes
        // are the start of a character that the next frame will finish.
        let maximumTrim = min(3, buffer.count)
        for trim in 0...maximumTrim {
            let prefixLength = buffer.count - trim
            if prefixLength == 0 { break }
            let prefix = buffer.prefix(prefixLength)
            if let text = String(data: Data(prefix), encoding: .utf8) {
                pending = Data(buffer.suffix(trim))
                return text
            }
        }

        // Nothing decoded: either an incomplete character longer than we can
        // hold, or genuinely invalid bytes. Drop the buffer rather than stall
        // the terminal forever, and let the replacement character show.
        pending = Data()
        return String(decoding: buffer, as: UTF8.self)
    }

    /// Drops any half-character. Used when a session restarts, so a stale tail
    /// cannot prefix the new shell's first output.
    mutating func reset() {
        pending = Data()
    }
}

// MARK: - Frame builders

/// Decoded `VideoConf` body. Nothing on a receive path builds one today — the
/// host only ever reads this frame — but the layout is written down once so a
/// log dump or a future host echo cannot drift from the encoder below.
struct QDSKVideoConf: Equatable {
    let flags: UInt16
    let mbps: UInt32
}

extension QDSK {

    /// Wraps `body` in a `WireHdr`.
    ///
    /// `seq` is per-frame-type and only used for gap detection; every caller in
    /// this file passes the reqId or the transfer sequence, matching the host.
    static func frame(type: QDSKFrameType,
                      flags: UInt8 = 0,
                      auxiliary: UInt16 = 0,
                      sequence: UInt32 = 0,
                      body: Data = Data()) -> Data {
        var writer = QDSKWriter()
        writer.u32(magic)
        writer.u8(type.rawValue)
        writer.u8(flags)
        writer.u16(auxiliary)
        writer.u32(UInt32(body.count))
        writer.u32(sequence)
        writer.raw(body)
        return writer.data
    }

    // ---- Session / media ------------------------------------------------

    /// `ClientHello`: magic2, code, version, rsv — 12 bytes, all little-endian.
    ///
    /// `magic2` is not a copy of the frame magic: it is the separate
    /// `kMagic2` constant, and the host rejects the hello outright when it does
    /// not match. The whole payload must stay exactly 12 bytes — the host reads
    /// it by offset, so a field appended here would fail its length check.
    static func clientHelloFrame(code: UInt32,
                                 version: UInt16 = 1) -> Data {
        var body = QDSKWriter()
        body.u32(magic2)
        body.u32(code)
        body.u16(version)
        body.u16(0)          // rsv
        return frame(type: .clientHello, body: body.data)
    }

    /// `CapsMsg`: version(2) + flags(2) + rsv(4) — 8 bytes.
    ///
    /// The host echoes exactly the bits it granted, so this is a *request*.
    /// Anything not granted is silently dropped by the host when the matching
    /// frame arrives, which is why `availability(for:)` checks the state and
    /// never assumes a requested bit was accepted.
    static func capsFrame(_ capabilities: QDSKCapabilities,
                          version: UInt16 = QDSK.capsVersion) -> Data {
        var body = QDSKWriter()
        body.u16(version)
        body.u16(capabilities.rawValue)
        body.u32(0)          // rsv
        return frame(type: .caps, body: body.data)
    }

    /// Parses the *body* of an FT_CAPS grant (header already stripped).
    ///
    /// Returns nil for an unknown version rather than guessing: a future host
    /// may renumber the bits, and reading them anyway would report capabilities
    /// that mean something else.
    static func parseCaps(_ body: Data) -> QDSKCapabilities? {
        var reader = QDSKReader(body)
        guard let version = reader.u16(), version == capsVersion,
              let flags = reader.u16() else { return nil }
        return QDSKCapabilities(rawValue: flags)
    }

    /// `ViewportReq`: version(2) + width(2) + height(2) + flags(2).
    ///
    /// The controller owns the output geometry; the host only clamps it. Sent
    /// when the local view size changes, so the stream matches the panel instead
    /// of being scaled. `fit` asks for the whole desktop letterboxed rather than
    /// cropped to the requested aspect.
    static func viewportFrame(width: UInt16,
                              height: UInt16,
                              fit: Bool = true) -> Data {
        var body = QDSKWriter()
        body.u16(1)                       // version
        body.u16(width)
        body.u16(height)
        body.u16(fit ? 0x0001 : 0)        // bit0 = FIT
        return frame(type: .viewport, body: body.data)
    }

    /// `VideoConf`: version(2) + flags(2) + mbps(4) — 8 bytes.
    ///
    /// Byte-for-byte the Android `Protocol.vconfReq`: version 1, flags 0 (the
    /// host's comment is "for now"), and the rate clamped to 1 … 200 Mbps. A
    /// rate of 0 is a legal "no preference, use your ceiling" on the wire, but
    /// no preset here means it, so it is never sent.
    static func videoConfFrame(mbps: Int) -> Data {
        let clamped = min(max(mbps, videoConfMinMbps), videoConfMaxMbps)
        var body = QDSKWriter()
        body.u16(videoConfVersion)
        body.u16(0)                       // flags: host requires 0
        body.u32(UInt32(clamped))
        return frame(type: .videoConf, body: body.data)
    }

    /// Parses the *body* of an FT_VCONF (header already stripped).
    ///
    /// Returns nil for a short body or an unknown version rather than guessing.
    /// The host never sends this type, so this is the decode half of the layout
    /// only; see `QDSKVideoConf`.
    static func parseVideoConf(_ body: Data) -> QDSKVideoConf? {
        var reader = QDSKReader(body)
        guard let version = reader.u16(),
              let flags = reader.u16(),
              let mbps = reader.u32(),
              version == videoConfVersion else { return nil }
        return QDSKVideoConf(flags: flags, mbps: mbps)
    }

    /// Builds one `InputEvent`: kind(4) + x(4) + y(4) + a(4) + b(4).
    ///
    /// Every case goes through here so the 20-byte shape is written in exactly
    /// one place. `sequence` is left 0: the host does not use it for input
    /// ordering, and inventing a counter would only mislead a log reader.
    static func inputFrame(kind: QDSKInputKind,
                           x: Int32 = 0,
                           y: Int32 = 0,
                           a: UInt32 = 0,
                           b: UInt32 = 0) -> Data {
        var body = QDSKWriter()
        body.u32(kind.rawValue)
        body.i32(x)
        body.i32(y)
        body.u32(a)
        body.u32(b)
        return frame(type: .input, body: body.data)
    }

    /// Parses the body of an FT_HELLO (header already stripped).
    ///
    /// `HelloPayload` (`qdesk\common.h:125-132`): version(2) + codec(2) +
    /// width(2) + height(2) + fps(2) + rsv(2) — twelve bytes, not ten. The rsv
    /// field is read and discarded, but its presence is asserted: without that
    /// check a truncated 10-byte frame from a buggy or hostile host would parse
    /// cleanly and we would blame ourselves for the resulting blank picture
    /// instead of the sender.
    static func parseHello(_ body: Data) -> QDSKHelloInfo? {
        var reader = QDSKReader(body)
        guard let version = reader.u16(),
              let codec = reader.u16(),
              let width = reader.u16(),
              let height = reader.u16(),
              let fps = reader.u16(),
              reader.u16() != nil else { return nil }
        return QDSKHelloInfo(version: version,
                             codec: codec,
                             width: width,
                             height: height,
                             fps: fps)
    }

    // ---- AUDIOCFG -------------------------------------------------------

    /// Parses the body of an FT_AUDIOCFG frame (header already stripped).
    ///
    /// Must be sixteen bytes, and the u32 sits *between* the u16 pairs because
    /// that is the declaration order in `common.h:204-211` — the host memcpys
    /// the struct, so a "tidier" field order here would read `0x0000BB80` as
    /// two u16s and produce a 48 Hz stream.
    ///
    /// A codec other than AAC-LC is rejected here rather than at the decoder:
    /// the host produces nothing else today, so an unknown value means a
    /// version skew, and the caller can say so once instead of failing per frame.
    static func parseAudioConfig(_ body: Data) -> QDSKAudioConfig? {
        guard body.count >= audioConfigLength else { return nil }
        var reader = QDSKReader(body)
        guard let version = reader.u16(),
              let codec = reader.u16(),
              let sampleRate = reader.u32(),
              let channels = reader.u16(),
              let bits = reader.u16(),
              let bitrateKbps = reader.u32() else { return nil }
        guard codec == audioCodecAacLc else { return nil }
        // The host mixes the endpoint format down to whatever it declares
        // (`common.h:200-203`), so a zero here is a malformed frame, not a
        // "pick something sensible" hint. 0 Hz would divide by zero inside
        // AudioConverter rather than fail cleanly.
        guard sampleRate >= 8_000, sampleRate <= 192_000 else { return nil }
        guard channels == 1 || channels == 2 else { return nil }
        return QDSKAudioConfig(version: version,
                              codec: codec,
                              sampleRate: sampleRate,
                              channels: channels,
                              bits: bits,
                              bitrateKbps: bitrateKbps)
    }

    /// Parses the `AudioHdr` that prefixes every FT_AUDIO body
    /// (`common.h:313-318`), returning it plus the payload behind it.
    ///
    /// `frames` is what the host *claims* to have written. It is carried through
    /// for diagnostics only: the decoder walks the payload with the ADTS
    /// frame_length instead, because trusting the count and walking blindly is
    /// how a corrupt batch turns into a desynchronised parser
    /// (`common.h:309-312`).
    static func parseAudioFrame(_ body: Data) -> (header: QDSKAudioHeader, payload: Data)? {
        guard body.count >= audioHeaderLength else { return nil }
        var reader = QDSKReader(body)
        guard let seq = reader.u32(),
              let timestampMs = reader.u32(),
              let frames = reader.u16(),
              reader.u16() != nil else { return nil }
        let payload = reader.rest()
        guard !payload.isEmpty else { return nil }
        return (QDSKAudioHeader(sequence: seq, timestampMs: timestampMs, frames: frames),
                payload)
    }

    // ---- ADTS -----------------------------------------------------------

    /// One ADTS header, as the decoder will read it off the front of a frame.
    ///
    /// Only the fields the client needs are decoded: the frame length (to walk
    /// the payload), and rate/channels/object type (to configure a decoder when
    /// no FT_AUDIOCFG has been seen yet).
    struct QDSKADTSHeader: Equatable {
        /// Length of the whole access unit, ADTS header included.
        let frameLength: Int
        /// Always 7 here: the host sets `protection_absent`
        /// (`BuildAdts` writes `h[1] = 0xF1`), so there is no CRC footer.
        let headerLength: Int
        let sampleRate: UInt32
        let channels: UInt16
        /// MPEG-4 object type, i.e. the wire `profile` field PLUS one. ADTS
        /// stores `AAC-LC` as 1; AudioToolbox wants 2.
        let objectType: UInt32
    }

    /// Parses an ADTS header at `index`, or returns nil if there is no sync word.
    ///
    /// Used for two different jobs: validating a walk position (so a corrupt
    /// batch is dropped instead of mis-split), and deriving rate/channels when
    /// the stream started mid-session.
    static func parseADTSHeader(_ bytes: [UInt8], at index: Int) -> QDSKADTSHeader? {
        // 7 bytes minimum; sync is 0xFFF across the first twelve bits, and the
        // low nibble of byte 1 also has to leave `layer == 0`.
        guard index >= 0, index + audioADTSHeaderLength <= bytes.count else { return nil }
        let b0 = bytes[index], b1 = bytes[index + 1]
        guard b0 == 0xFF, (b1 & 0xF0) == 0xF0 else { return nil }
        guard (b1 & 0x06) == 0 else { return nil }          // layer must be 00
        let headerLength = (b1 & 0x01) == 0
            ? audioADTSHeaderLength + 2                     // protection absent == 0
            : audioADTSHeaderLength
        guard index + headerLength <= bytes.count else { return nil }

        let b2 = bytes[index + 2], b3 = bytes[index + 3]
        let b4 = bytes[index + 4], b5 = bytes[index + 5]
        // frame_length is 13 bits, split 2 / 8 / 3 across bytes 3, 4 and the top
        // of 5. This is the field that makes the walk resynchronisable.
        let frameLength = (Int(b3 & 0x03) << 11)
            | (Int(b4) << 3)
            | (Int(b5) >> 5)
        guard frameLength >= headerLength else { return nil }

        let samplingIndex = (b2 >> 2) & 0x0F
        // 13 is reserved and 14 is "explicit rate in the frame"; neither can be
        // resolved from the header alone, and the host writes neither.
        guard samplingIndex <= 12 else { return nil }
        let sampleRates: [UInt32] = [96_000, 88_200, 64_000, 48_000, 44_100, 32_000,
                                     24_000, 22_050, 16_000, 12_000, 11_025, 8_000, 7_350]
        let profile = (b2 >> 6) & 0x03                      // object type - 1
        let channelConfig = ((b2 & 0x01) << 2) | ((b3 >> 6) & 0x03)
        // 0 means "defined in the program config element", which the host never
        // emits; treat it as unknown rather than guessing stereo.
        guard channelConfig >= 1, channelConfig <= 2 else { return nil }

        return QDSKADTSHeader(frameLength: frameLength,
                              headerLength: headerLength,
                              sampleRate: sampleRates[Int(samplingIndex)],
                              channels: UInt16(channelConfig),
                              objectType: UInt32(profile) + 1)
    }

    /// Splits one FT_AUDIO payload into whole ADTS access units, headers intact.
    ///
    /// The payload is a plain concatenation — no length prefixes, no partial
    /// frames (`common.h:309-312`) — so each frame is walked by its own 13-bit
    /// frame_length.
    ///
    /// On the first position with no valid sync word, the walk STOPS and the
    /// rest of the batch is dropped. It deliberately does not scan forward byte
    /// by byte: audio data is dense enough with `0xFFF`-looking bit patterns that
    /// a sliding search finds false syncs inside the samples, and each false hit
    /// becomes a "frame" the decoder renders as a click or white noise. The
    /// protocol's own words are "it resyncs on the next 0xFFF" (`common.h:312`)
    /// — that is the next *batch*, whose first byte is a header by construction,
    /// not somewhere inside this one. Android does the same and discards the
    /// whole payload (`AacDecoder.decodePayload`: "任何一个头解析不出来就丢整批").
    static func splitADTSFrames(_ payload: Data) -> [Data] {
        let bytes = [UInt8](payload)
        var frames: [Data] = []
        var index = 0
        while index + audioADTSHeaderLength <= bytes.count {
            guard let header = parseADTSHeader(bytes, at: index) else {
                break                                       // drop the rest
            }
            let end = index + header.frameLength
            guard end <= bytes.count else { break }         // truncated tail
            frames.append(Data(bytes[index..<end]))
            index = end
        }
        return frames
    }

    // ---- CTRL -----------------------------------------------------------

    /// A `CtrlMsg` in an FT_CTRL frame.
    ///
    /// The power ops put a `u32` delay in `tail`; the wake-on-LAN request puts a
    /// 6-byte MAC there; everything else sends an empty tail.
    static func controlFrame(op: QDSKControlOp,
                             requestID: UInt32,
                             flags: UInt16 = 0,
                             result: Int32 = 0,
                             tail: Data = Data()) -> Data {
        var body = QDSKWriter()
        body.u16(op.rawValue)
        body.u16(flags)
        body.u32(requestID)
        body.i32(result)
        body.raw(tail)
        return frame(type: .control, sequence: requestID, body: body.data)
    }

    /// Power off / reboot request with the "how long to wait" field.
    static func powerFrame(op: QDSKControlOp, requestID: UInt32, delaySeconds: Int) -> Data {
        var tail = QDSKWriter()
        tail.u32(UInt32(max(0, delaySeconds)))
        return controlFrame(op: op, requestID: requestID, tail: tail.data)
    }

    /// Parses the *body* of an FT_CTRL frame (the 16-byte header already
    /// removed by the transport).
    ///
    /// The reply flag has to be masked off `op` before the enum lookup,
    /// otherwise every single reply fails to parse: `kCtrlReplyFlag` is 0x8000,
    /// so a reply to `kCtrlPowerOff` arrives as `0x8004`, which is not a member
    /// of `CtrlOp` and would be rejected as a malformed frame. That failure mode
    /// is silent — the client would wait forever for an answer it had actually
    /// received.
    static func parseControl(_ body: Data) -> QDSKControlMessage? {
        var reader = QDSKReader(body)
        guard let rawOp = reader.u16(),
              let flags = reader.u16(),
              let requestID = reader.u32(),
              let result = reader.i32() else { return nil }

        let replyBitSet = (rawOp & controlReplyFlag) != 0
        let maskedOp = rawOp & ~controlReplyFlag
        guard let op = QDSKControlOp(rawValue: maskedOp) else { return nil }

        return QDSKControlMessage(op: op,
                                  flags: flags,
                                  requestID: requestID,
                                  result: result,
                                  tail: reader.rest(),
                                  replyBitWasInOp: replyBitSet)
    }

    // ---- FILE -----------------------------------------------------------

    // ---- CURSOR ---------------------------------------------------------

    /// `FT_CURSOR`: where the host's pointer actually is, in stream pixels.
    /// The host sends it to clients that granted `.cursorSync`; the client can
    /// snap its local cursor to it so relative moves and clicks never drift.
    struct CursorSync: Equatable {
        let x: Int
        let y: Int
        let relativeMode: Bool
    }

    /// Layout (little-endian): u16 version, u16 flags, i32 x, i32 y.
    /// `flags & 0x0001` means x/y are valid; `flags & 0x0002` means the host is
    /// in relative-pointer mode.
    static func parseCursorSync(_ body: Data) -> CursorSync? {
        var reader = QDSKReader(body)
        guard let version = reader.u16(),
              let flags = reader.u16(),
              let x = reader.i32(),
              let y = reader.i32(),
              version == 1,
              (flags & 0x0001) != 0 else { return nil }
        return CursorSync(x: Int(x), y: Int(y), relativeMode: (flags & 0x0002) != 0)
    }

    /// The shared 20-byte `FileMsg` prefix.
    private static func fileHeader(op: QDSKFileOp,
                                   flags: UInt16,
                                   xid: UInt32,
                                   sequence: UInt32,
                                   offset: UInt64) -> Data {
        var body = QDSKWriter()
        body.u16(op.rawValue)
        body.u16(flags)
        body.u32(xid)
        body.u32(sequence)
        body.u64(offset)
        return body.data
    }

    /// `kFileOpen` for a pull (download) or a push (upload).
    ///
    /// `size` is the byte count the sender expects to move. For a pull the host
    /// fills in the real size in the reply; for a push it is the local file
    /// size and the host refuses rather than truncating if the sender disagrees.
    static func fileOpenFrame(xid: UInt32,
                              flags: UInt16,
                              size: UInt64,
                              path: String) -> Data {
        var body = fileHeader(op: .open, flags: flags, xid: xid, sequence: 0, offset: 0)
        var request = QDSKWriter()
        request.u16(fileVersion)
        request.u16(flags)
        request.u64(size)
        body.append(request.data)
        body.append(path.data(using: .utf8) ?? Data())
        return frame(type: .file, sequence: xid, body: body)
    }

    /// One `kFileData` chunk. `sequence` must start at 0 and increase by one with
    /// no gaps; `offset` must equal the sum of all previous chunk lengths. The
    /// host validates both and kills the transfer on any mismatch.
    static func fileDataFrame(xid: UInt32,
                              sequence: UInt32,
                              offset: UInt64,
                              payload: Data) -> Data {
        var body = fileHeader(op: .data, flags: 0, xid: xid, sequence: sequence, offset: offset)
        body.append(payload)
        return frame(type: .file, sequence: sequence, body: body)
    }

    /// `kFileAck` is **cumulative**: "everything up to and including `sequence`
    /// is durable". It is the only source of truth for transfer progress.
    static func fileAckFrame(xid: UInt32, sequence: UInt32) -> Data {
        let body = fileHeader(op: .ack, flags: 0, xid: xid, sequence: sequence, offset: 0)
        return frame(type: .file, sequence: sequence, body: body)
    }

    /// `kFileClose` finalises the transfer. For a push the host verifies the
    /// SHA-256 in the tail and deletes the file on mismatch, so this must only
    /// be sent when every byte has been acked.
    static func fileCloseFrame(xid: UInt32,
                               sequence: UInt32,
                               offset: UInt64,
                               digest: Data?) -> Data {
        var body = fileHeader(op: .close, flags: 0, xid: xid, sequence: sequence, offset: offset)
        if let digest = digest, digest.count == 32 {
            body.append(digest)
        } else {
            body.append(Data(repeating: 0, count: 32))
        }
        return frame(type: .file, sequence: sequence, body: body)
    }

    /// `kFileError` — the **cancel** message.
    ///
    /// Sending `kFileClose` to abort would be read as "the transfer finished",
    /// and the host would compare its digest against a truncated file, fail the
    /// check and report corruption. `kFileError` is the only abort that tells
    /// the host to throw its partial file away.
    static func fileErrorFrame(xid: UInt32, code: Int32, reason: String) -> Data {
        var body = QDSKWriter()
        body.u16(QDSKFileOp.error.rawValue)
        // FileMsg has no result field, so the code rides in flags as a signed
        // 16-bit value. This is what the host reads back.
        body.u16(UInt16(truncatingIfNeeded: Int32(code)))
        body.u32(xid)
        body.u32(0)
        body.u64(0)
        body.raw(reason.data(using: .utf8) ?? Data())
        return frame(type: .file, sequence: xid, body: body.data)
    }

    /// `kFileList` request. `page` starts at 0; an empty `path` asks for the
    /// host's shared roots, and the reply to an empty path is still a normal
    /// listing whose entries are the roots.
    static func fileListFrame(xid: UInt32, page: UInt32, path: String) -> Data {
        let body = fileHeader(op: .list, flags: 0, xid: xid, sequence: page, offset: 0)
        var frameBody = body
        frameBody.append(path.data(using: .utf8) ?? Data())
        return frame(type: .file, sequence: xid, body: frameBody)
    }

    /// Decodes the fixed part of any FT_FILE body.
    static func parseFileFrame(_ body: Data) -> QDSKFileFrame? {
        var reader = QDSKReader(body)
        guard let rawOp = reader.u16() else { return nil }
        let isReply = (rawOp & fileReplyFlag) != 0
        // Mask the reply bit before matching — see QDSK.fileReplyFlag.
        let maskedOp = rawOp & ~fileReplyFlag
        guard let op = QDSKFileOp(rawValue: maskedOp) else { return nil }
        guard let flags = reader.u16(),
              let xid = reader.u32(),
              let sequence = reader.u32(),
              let offset = reader.u64() else { return nil }
        return QDSKFileFrame(op: op,
                             isReply: isReply,
                             flags: flags,
                             xid: xid,
                             sequence: sequence,
                             offset: offset,
                             tail: reader.rest())
    }

    /// `FileMsg.flags` carries the error code for `kFileError`, as int16.
    static func fileErrorCode(flags: UInt16) -> Int32 {
        return Int32(Int16(bitPattern: flags))
    }

    /// Decodes a `kFileList` reply body: 12-byte prefix, then `count` entries.
    ///
    /// `count` is treated as advisory. A truncated frame yields the entries that
    /// did arrive rather than nothing, because a partial listing is still worth
    /// showing and the caller can tell from `isLastPage` that another page is
    /// coming.
    static func parseFileListPage(_ body: Data) -> QDSKFileListPage? {
        var reader = QDSKReader(body)
        guard let result = reader.i32(),
              let count = reader.u32(),
              let page = reader.u32() else { return nil }

        var entries: [QDSKFileEntry] = []
        entries.reserveCapacity(Int(min(count, UInt32(fileListMaxEntries))))

        var index: UInt32 = 0
        while index < count {
            guard let size = reader.u64(),
                  let modified = reader.u64(),
                  let nameLength = reader.u32(),
                  let isDirectory = reader.u8(),
                  reader.skip(3) else { break }
            guard let nameBytes = reader.bytes(Int(nameLength)) else { break }
            let name = String(data: nameBytes, encoding: .utf8) ?? ""
            // A zero-length name is a protocol violation; skip the entry rather
            // than emit a row the user cannot identify or act on.
            if !name.isEmpty {
                entries.append(QDSKFileEntry(name: name,
                                             size: size,
                                             modified: modified,
                                             isDirectory: isDirectory != 0))
            }
            index += 1
        }

        return QDSKFileListPage(result: result, page: page, entries: entries)
    }

    /// Decodes a `kFileOpen` reply body.
    static func parseFileOpenResponse(_ body: Data) -> QDSKFileOpenResponse? {
        var reader = QDSKReader(body)
        guard let result = reader.i32(),
              let size = reader.u64(),
              let modified = reader.u64() else { return nil }
        return QDSKFileOpenResponse(result: result, size: size, modified: modified)
    }

    // ---- TERM -----------------------------------------------------------

    /// The shared 16-byte `TermMsg` prefix.
    ///
    /// `len` is the tail byte count. For `start`, `resize` and `close` the tail
    /// is empty **and `len` must be 0** — the host rejects a start/resize/close
    /// that carries a body, which surfaces in the app as a terminal that
    /// silently never appears.
    private static func termHeader(op: QDSKTermOp,
                                   columns: Int,
                                   rows: Int,
                                   sequence: UInt32,
                                   payloadLength: Int) -> Data {
        var body = QDSKWriter()
        body.u16(op.rawValue)
        body.u16(UInt16(clampCols(columns)))
        body.u16(UInt16(clampRows(rows)))
        body.u16(0)
        body.u32(sequence)
        body.u32(UInt32(max(0, payloadLength)))
        return body.data
    }

    static func termStartFrame(columns: Int, rows: Int, sequence: UInt32) -> Data {
        let body = termHeader(op: .start, columns: columns, rows: rows,
                              sequence: sequence, payloadLength: 0)
        return frame(type: .term, sequence: sequence, body: body)
    }

    static func termResizeFrame(columns: Int, rows: Int, sequence: UInt32) -> Data {
        let body = termHeader(op: .resize, columns: columns, rows: rows,
                              sequence: sequence, payloadLength: 0)
        return frame(type: .term, sequence: sequence, body: body)
    }

    static func termCloseFrame(sequence: UInt32) -> Data {
        let body = termHeader(op: .close, columns: 80, rows: 24,
                              sequence: sequence, payloadLength: 0)
        return frame(type: .term, sequence: sequence, body: body)
    }

    /// Keystrokes for the shell.
    ///
    /// The bytes are written to the pty verbatim — the host performs no newline
    /// translation — so the caller decides between `\r` and `\n`. See
    /// `QDSKTerminalKeys.enter`.
    static func termInputFrame(sequence: UInt32, text: String) -> Data {
        let payload = text.data(using: .utf8) ?? Data()
        return termInputFrame(sequence: sequence, payload: payload)
    }

    static func termInputFrame(sequence: UInt32, payload: Data) -> Data {
        let body = termHeader(op: .input, columns: 80, rows: 24,
                              sequence: sequence, payloadLength: payload.count)
        var frameBody = body
        frameBody.append(payload)
        return frame(type: .term, sequence: sequence, body: frameBody)
    }

    /// Decodes an FT_TERM body. `payload` may be empty for start/resize/close.
    static func parseTermFrame(_ body: Data) -> QDSKTermFrame? {
        var reader = QDSKReader(body)
        guard let rawOp = reader.u16(),
              let op = QDSKTermOp(rawValue: rawOp),
              let columns = reader.u16(),
              let rows = reader.u16(),
              reader.skip(2),
              let sequence = reader.u32(),
              let declaredLength = reader.u32() else { return nil }
        // `len` is a courtesy copy; the frame length is authoritative, so the
        // smaller of the two wins and a lying header cannot read past the end.
        let available = reader.rest()
        let length = min(Int(declaredLength), available.count)
        let payload = length > 0 ? available.prefix(length) : Data()
        return QDSKTermFrame(op: op,
                             columns: columns,
                             rows: rows,
                             sequence: sequence,
                             payload: Data(payload))
    }
}

// MARK: - Key byte sequences

/// The literal bytes each key on the terminal bar sends.
///
/// Kept together so the bar's labels and its bytes cannot drift apart, and so
/// the `\r`-not-`\n` decision is made once, in a named constant, with a comment.
enum QDSKTerminalKeys {

    static let escape = "\u{1B}"
    static let tab = "\t"
    static let controlC = "\u{03}"
    static let controlD = "\u{04}"
    static let controlZ = "\u{1A}"
    static let arrowUp = "\u{1B}[A"
    static let arrowDown = "\u{1B}[B"
    static let arrowRight = "\u{1B}[C"
    static let arrowLeft = "\u{1B}[D"

    /// CR, not LF.
    ///
    /// The host writes these bytes straight into the pty with no translation.
    /// Line feed alone moves the cursor down without returning it to column
    /// zero, so a `\n` produces a staircase instead of a new line. CR is what a
    /// real Return key emits, and the pty's `ICRNL` termios flag turns it into
    /// the newline the shell reads.
    static let enter = "\r"
}

// MARK: - SHA-256

/// The host verifies a pushed file against the 32-byte digest carried in the
/// `kFileClose` tail; a mismatch makes it delete the file. CryptoKit is the
/// system implementation, so no hand-rolled round function is needed — but the
/// digest has to be fed incrementally, because the file can be gigabytes and
/// reading it into one `Data` would be a memory spike the device cannot take.
struct QDSKSHA256 {

    private var hasher = SHA256()

    mutating func update(_ data: Data) {
        hasher.update(data: data)
    }

    /// The 32 raw bytes, which is what `fileCloseFrame(digest:)` expects.
    mutating func finalize() -> Data {
        return Data(hasher.finalize())
    }
}
