//
//  QDSKAudioPlayer.swift
//  XLinkRemote
//
//  Stage 2 audio for the QDSK protocol: the host streams the Windows output mix
//  as ADTS-framed AAC-LC (FT_AUDIO), preceded once by an FT_AUDIOCFG describing
//  the encoder. This file turns that into sound.
//
//  ---------------------------------------------------------------------------
//  THE TWO THINGS THAT GO WRONG HERE (both cost the Android port a day)
//  ---------------------------------------------------------------------------
//
//  1. DO NOT strip the 7-byte ADTS header.
//     The decoder is given a bare elementary stream with no magic cookie, so it
//     identifies the framing by the 0xFFF sync word at the front of each access
//     unit. Remove the header and it does not report a bad packet — it treats
//     the first audio samples as a header, and what comes out is loud white
//     noise. A silent failure that sounds like a hardware fault.
//
//  2. DO NOT set a magic cookie / csd-0 on the input format.
//     Supplying one tells AudioConverter "the frames are raw AAC, I already
//     described them", so it stops looking for ADTS framing — same white-noise
//     outcome as (1), from the opposite direction. `ASBD` below is built with
//     `mMagicCookie` unset and `AVAudioConverter.magicCookie` untouched, and
//     both are deliberate.
//
//  ---------------------------------------------------------------------------
//  THREADING
//  ---------------------------------------------------------------------------
//  Everything in this class runs on `audioQueue`. It is a *separate* serial
//  queue from `QDSKConnection.decodeQueue` on purpose: that queue blocks for
//  milliseconds per video frame inside
//  `VTDecompressionSessionWaitForAsynchronousFrames`, and audio arrives in
//  100 ms batches — sharing the queue would let a 1080p keyframe put a visible
//  (hearable) stall in the sound. The receive path never touches player state
//  directly; `enqueue` hops to `audioQueue` and the frame `Data` is the only
//  thing that crosses.
//
//  Failure policy: nothing here throws up to the session. Audio is optional
//  decoration on a remote-desktop stream; a broken decoder must not take the
//  picture down with it. Errors set `errorText` and stop the player, and
//  `QDSKConnection` only logs them.
//

import AVFoundation
import AudioToolbox
import Foundation

/// Plays the QDSK audio stream: ADTS/AAC-LC in, speaker out.
///
/// Not a general-purpose audio engine. It assumes what the host promises — AAC
/// in ADTS framing, whole frames per payload, one sample rate per session — and
/// is built to survive a stream that violates those promises without crashing.
final class QDSKAudioPlayer {

    // MARK: - Public surface

    /// Frames actually rendered since the player started. Read only for logs and
    /// for the verification doc; nothing depends on it.
    private(set) var framesPlayed: UInt64 = 0

    /// ADTS frames thrown away because the queue was already deep enough. A
    /// non-zero value here means the phone cannot keep up, which is worth
    /// seeing: it is the difference between "the host stopped sending" and
    /// "we are dropping it".
    private(set) var framesDropped: UInt64 = 0

    /// The last failure, or nil while healthy. Set once and then latched: a
    /// decoder that failed for one frame will fail for all of them, and
    /// retrying 50 times a second just fills the log.
    private(set) var errorText: String?

    /// Delivered on `audioQueue` when the player latches a failure. The
    /// connection uses it to log once and set its status flag.
    ///
    /// Behind `callbackLock` rather than plain stored properties: the connection
    /// installs them from its `stateQueue` on every reconnect, while the audio
    /// queue reads them mid-stream. A pointer-sized closure store will not tear
    /// on arm64 in practice, but it is a data race by the language rules and the
    /// cost of being correct here is one uncontended lock on a path that runs at
    /// most a few times per second.
    private let callbackLock = NSLock()
    private var _onFailure: ((String) -> Void)?
    private var _onLog: ((String) -> Void)?

    var onFailure: ((String) -> Void)? {
        get {
            callbackLock.lock()
            defer { callbackLock.unlock() }
            return _onFailure
        }
        set {
            callbackLock.lock()
            _onFailure = newValue
            callbackLock.unlock()
        }
    }

    /// Delivered on `audioQueue`, for the connection's log funnel. Never called
    /// per frame — that would flood the console at 45 fps.
    var onLog: ((String) -> Void)? {
        get {
            callbackLock.lock()
            defer { callbackLock.unlock() }
            return _onLog
        }
        set {
            callbackLock.lock()
            _onLog = newValue
            callbackLock.unlock()
        }
    }

    // MARK: - State (all touched only on `audioQueue`)

    private let audioQueue = DispatchQueue(label: "com.example.xlinkremote.qdsk.audio",
                                           qos: .userInitiated)

    private var engine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var converter: AVAudioConverter?

    /// The compressed description handed to the converter. Held so a
    /// reconfigure can compare against it.
    private var inputFormat: AVAudioFormat?

    /// The float32 format the player node is connected with. The engine's main
    /// mixer resamples this to whatever the hardware is running at, so a 44.1 kHz
    /// host stream on a 48 kHz device needs no code here.
    private var outputFormat: AVAudioFormat?

    /// The rate/channels in force, from FT_AUDIOCFG or, failing that, sniffed
    /// from the first ADTS header.
    private var sampleRate: Double = 0
    private var channels: UInt16 = 0

    /// Frames handed to the player node and not yet reported as played. Kept
    /// with a completion handler rather than by asking the node, because the
    /// node has no "how much is queued" property.
    private var pendingFrames: Int = 0

    /// Beyond this much queued audio, new frames are dropped instead of queued.
    ///
    /// Latency is the whole point of a remote desktop: audio that is 2 s behind
    /// the picture is worse than no audio at all, and the queue only grows if
    /// the network delivers faster than realtime (which a burst after a stall
    /// does). Half a second of slack absorbs jitter; past that, dropping is the
    /// correct behaviour.
    private var maxPendingFrames: Int = 0

    private var isRunning = false

    /// Consecutive decode errors. One bad access unit is normal after a lost
    /// segment; a run of them means the format is wrong and the player should
    /// stop instead of spinning. Reset by any successful decode.
    private var consecutiveFailures = 0

    private func log(_ message: String) {
        onLog?(message)
    }

    // MARK: - Configuration

    /// Applies an FT_AUDIOCFG. Safe to call again: a reconnect re-sends it, and
    /// the host's note says a client that already has a decoder should
    /// reconfigure rather than ignore it (`common.h:196-198`).
    func configure(_ config: QDSKAudioConfig) {
        audioQueue.async { [weak self] in
            guard let self = self else { return }
            // A repeat of the same description is the common case: the host
            // re-sends FT_AUDIOCFG on reconnect and after an endpoint change.
            // Tearing the engine down for it would click on every reconnect.
            if self.isRunning,
               self.sampleRate == Double(config.sampleRate),
               self.channels == config.channels {
                self.log("FT_AUDIOCFG：参数未变，沿用现有解码器")
                return
            }
            self.stopLocked()
            self.sampleRate = Double(config.sampleRate)
            self.channels = config.channels
            // A real config change is a fresh start, so a previously latched
            // error must NOT survive it: without this clear, one failed start
            // would keep `enqueue` returning early forever, and a reconnect to
            // a working host would be silent with no explanation. This cannot
            // become a retry loop — FT_AUDIOCFG is sent once per session.
            self.errorText = nil
            self.consecutiveFailures = 0
            self.startLocked(reason: "FT_AUDIOCFG")
        }
    }

    /// Feeds one FT_AUDIO payload — already stripped of its `AudioHdr` by
    /// `QDSK.parseAudioFrame`, still carrying the ADTS headers.
    ///
    /// The frame is split here rather than in the parser so the split happens on
    /// the audio queue: parsing 8 KB of sync words is cheap, but doing it while
    /// holding the receive loop would be pointless.
    func enqueue(_ payload: Data) {
        audioQueue.async { [weak self] in
            guard let self = self else { return }
            guard self.errorText == nil else { return }
            // No FT_AUDIOCFG yet. The protocol says it always precedes the first
            // FT_AUDIO, but a client that joins mid-session (or a host whose
            // config frame was lost to a reconnect) should still play rather
            // than stay silent forever — every ADTS header repeats the rate and
            // channel count, so it is recoverable.
            if !self.isRunning {
                guard self.startFromADTSLocked(payload) else { return }
            }

            let frames = QDSK.splitADTSFrames(payload)
            if frames.isEmpty {
                // Not fatal and not worth a per-frame log line: one damaged
                // batch is exactly what the resync in the splitter is for.
                self.framesDropped &+= 1
                return
            }
            for frame in frames {
                self.playLocked(frame)
            }
        }
    }

    /// Stops playback and releases the audio device.
    ///
    /// Called when the session ends. Leaving the engine running would keep the
    /// audio session active — battery drain, and on iOS it also interrupts
    /// whatever the user starts playing afterwards.
    func stop() {
        audioQueue.async { [weak self] in
            self?.stopLocked()
        }
    }

    // MARK: - Engine lifecycle (`*Locked` = already on `audioQueue`)

    private func startLocked(reason: String) {
        guard sampleRate > 0, channels > 0 else { return }

        // ---- compressed input description ------------------------------
        //
        // `mBytesPerPacket`/`mBytesPerFrame` are 0 and `mBitsPerChannel` is 0
        // because the input is variable-bitrate compressed, not PCM. Getting
        // these wrong is not caught by the initialiser — it produces a format
        // that looks fine and decodes to silence.
        //
        // `mFormatFlags` carries the MPEG-4 object type (2 = AAC-LC). Note this
        // is NOT the ADTS `profile` field, which is the object type *minus one*
        // — the host writes 1 there (`audio_host.cpp:87,509`) for the same codec.
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: QDSK.audioObjectTypeAACLC,
            mBytesPerPacket: 0,
            mFramesPerPacket: QDSK.audioFrameSamples,
            mBytesPerFrame: 0,
            mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 0,
            mReserved: 0)

        guard let input = AVAudioFormat(streamDescription: &asbd) else {
            failLocked("无法构造 AAC 描述（\(Int(sampleRate))Hz / \(channels)ch）")
            return
        }
        // Deliberately NOT setting input.magicCookie: see the file header.
        // An ADTS stream must reach the converter undescribed so it sniffs the
        // framing itself.

        guard let output = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                        sampleRate: sampleRate,
                                        channels: AVAudioChannelCount(channels),
                                        interleaved: false) else {
            failLocked("无法构造 PCM 输出格式")
            return
        }

        guard let converter = AVAudioConverter(from: input, to: output) else {
            failLocked("AVAudioConverter 不接受这组参数")
            return
        }
        // Small and bounded: one AAC frame is 1024 samples, and the converter
        // may emit a few extra while draining its priming state.
        converter.sampleRateConverterQuality = AVAudioQuality.medium.rawValue

        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        engine.attach(player)
        // Connect with the *source* format. The main mixer resamples to the
        // hardware rate, which is the one part of this pipeline that should not
        // be reimplemented by hand — doing it manually is how the 44.1 kHz case
        // ends up pitched.
        engine.connect(player, to: engine.mainMixerNode, format: output)

        // Publish the graph BEFORE anything that can fail. `failLocked` tears
        // down through `stopLocked`, whose guard is `isRunning || engine != nil`
        // — and `isRunning` is still false at this point. If the engine fields
        // were only assigned on success, a failed `engine.start()` (or a refused
        // audio session) would hit that guard's early return, leaving
        // `AVAudioSession` active with no owner: other apps stay interrupted and
        // nothing ever deactivates it for the rest of the process's life.
        self.engine = engine
        self.playerNode = player
        self.converter = converter
        self.inputFormat = input
        self.outputFormat = output
        self.pendingFrames = 0
        self.maxPendingFrames = Int(sampleRate / 2)   // 500 ms

        // The session must be `.playback` and active before the engine can
        // start; without it `engine.start()` throws and the failure looks like a
        // decoder bug.
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [])
            try session.setActive(true)
        } catch {
            failLocked("音频会话不可用：\(error.localizedDescription)")
            return
        }

        do {
            engine.prepare()
            try engine.start()
        } catch {
            failLocked("音频引擎启动失败：\(error.localizedDescription)")
            return
        }

        player.play()
        self.isRunning = true
        log("音频已启动（\(reason)）：\(Int(sampleRate))Hz \(channels)ch AAC-LC")
    }

    /// Best-effort start when FT_AUDIOCFG never arrived: take rate and channels
    /// from the first ADTS header in the payload.
    ///
    /// Returns false when the payload does not begin with a parsable frame, in
    /// which case nothing is started and the caller drops the batch.
    private func startFromADTSLocked(_ payload: Data) -> Bool {
        let bytes = [UInt8](payload)
        guard let header = QDSK.parseADTSHeader(bytes, at: 0) else { return false }
        sampleRate = Double(header.sampleRate)
        channels = header.channels
        log("音频：未收到 FT_AUDIOCFG，按 ADTS 头推断为 \(header.sampleRate)Hz \(header.channels)ch")
        startLocked(reason: "ADTS 推断")
        return isRunning
    }

    private func stopLocked() {
        guard isRunning || engine != nil else { return }
        isRunning = false
        playerNode?.stop()
        engine?.stop()
        // Detach so the node's buffers are released with the engine; an engine
        // kept alive by a node graph is exactly the "still holding the audio
        // device" bug the caller is trying to avoid.
        if let engine = engine, let player = playerNode {
            engine.detach(player)
        }
        engine = nil
        playerNode = nil
        converter = nil
        inputFormat = nil
        outputFormat = nil
        pendingFrames = 0
        // Deactivating lets other apps resume. `notifyOthersOnDeactivation` is
        // the difference between a music app resuming and staying ducked.
        try? AVAudioSession.sharedInstance().setActive(false,
                                                       options: .notifyOthersOnDeactivation)
        log("音频已停止")
    }

    private func failLocked(_ message: String) {
        // Latch first so a concurrent `enqueue` cannot start the engine again
        // between here and the teardown below.
        if errorText == nil {
            errorText = message
        }
        stopLocked()
        log("音频失败：\(message)（视频不受影响）")
        onFailure?(message)
    }

    // MARK: - Per-frame decode

    private func playLocked(_ adtsFrame: Data) {
        guard isRunning,
              let player = playerNode,
              let converter = converter,
              let input = inputFormat,
              let output = outputFormat else { return }

        // Backpressure: see `maxPendingFrames`. Dropping here keeps the sound
        // aligned with the picture instead of drifting behind it.
        if pendingFrames > maxPendingFrames {
            framesDropped &+= 1
            return
        }

        // ---- wrap the ADTS frame as one compressed packet ------------------
        //
        // The header is part of `adtsFrame` and stays there; `byteLength`
        // covers the whole access unit including the 7-byte header, which is
        // what the converter expects for an undescribed ADTS stream.
        // `AVAudioCompressedBuffer`'s initialiser is not failable, so there is
        // nothing to unwrap here — the packet capacity is one and the maximum
        // packet size is exactly this access unit.
        let packet = AVAudioCompressedBuffer(format: input,
                                            packetCapacity: 1,
                                            maximumPacketSize: adtsFrame.count)
        adtsFrame.copyBytes(to: packet.data.assumingMemoryBound(to: UInt8.self),
                            count: adtsFrame.count)
        packet.byteLength = UInt32(adtsFrame.count)
        packet.packetCount = 1
        // AAC is variable-bitrate (`mBytesPerPacket == 0` in the description
        // above), so the packet's own byte count has to ride along — a VBR
        // buffer without a packet description gives the converter no way to know
        // where the packet ends, and it decodes one frame then stalls.
        //
        // `mVariableFramesInPacket` stays 0 on purpose: that means "the frame
        // count lives in the description", i.e. `mFramesPerPacket` = 1024, which
        // is exactly one AAC-LC long block.
        // `packetDescriptions` is an `UnsafeMutablePointer<...>?` with
        // `packetCapacity` entries already allocated, not an optional array —
        // so it is unwrapped and indexed, never subscripted through `?`.
        if let descriptions = packet.packetDescriptions {
            descriptions[0] = AudioStreamPacketDescription(
                mStartOffset: 0,
                mVariableFramesInPacket: 0,
                mDataByteSize: UInt32(adtsFrame.count))
        }

        // One call, one packet in, up to 1024 samples out. The output buffer is
        // sized above one frame because the converter can emit priming samples
        // on the first packet; sizing it at exactly 1024 would silently truncate
        // that first block.
        let capacity = AVAudioFrameCount(QDSK.audioFrameSamples) + 2048
        guard let pcm = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: capacity) else {
            framesDropped &+= 1
            return
        }

        var supplied = false
        var conversionError: NSError?
        let status = converter.convert(to: pcm, error: &conversionError) { _, outStatus in
            if supplied {
                // Exactly one packet available per call. `.noDataNow` (rather
                // than `.endOfStream`) is right: the stream continues, this call
                // simply has nothing more to give.
                outStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            outStatus.pointee = .haveData
            return packet
        }

        if status == .error {
            // A single bad access unit is not a reason to kill audio for the
            // session: the host can emit one when a segment is lost mid-frame.
            // Count it, let the splitter resync on the next 0xFFF, and only
            // latch once the failures are clearly not transient.
            framesDropped &+= 1
            consecutiveFailures &+= 1
            if consecutiveFailures >= 32 {
                let reason = conversionError?.localizedDescription ?? "解码连续失败"
                failLocked("AAC 解码失败：\(reason)")
            }
            return
        }
        consecutiveFailures = 0

        guard pcm.frameLength > 0 else { return }   // priming, not an error

        pendingFrames += Int(pcm.frameLength)
        framesPlayed &+= 1
        // `scheduleBuffer` copies into the node's queue, so the buffer can be
        // released as soon as this returns — no need to retain it.
        //
        // `pendingFrames` is released by the COMPLETION HANDLER, not by a wall
        // clock estimate. Estimating was wrong in a way that mattered: the
        // engine consumes audio at realtime, but frames arrive in bursts, so a
        // wall-clock drain both under-counted (allowing the queue to grow past
        // its cap during a burst) and over-counted (dropping frames while a
        // stall was still draining). The handler fires exactly when the node has
        // finished playing that buffer, which is the number the cap wants.
        //
        // The handler runs on an internal AVFoundation thread, so it hops back
        // to `audioQueue` before touching `pendingFrames`. `.async` (not the
        // barrier variant) is right: the subtraction is independent of any
        // other queue-local state.
        let frameCount = Int(pcm.frameLength)
        player.scheduleBuffer(pcm, completionHandler: { [weak self] in
            guard let self = self else { return }
            self.audioQueue.async {
                self.pendingFrames = max(0, self.pendingFrames - frameCount)
            }
        })
    }
}
