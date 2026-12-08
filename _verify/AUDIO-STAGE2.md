# QDSK 音频播放（Stage 2）—— 实现与自查

> 本机无 macOS/Xcode，**以下代码从未编译过**。正确性靠读源码 + 对照已跑通的安卓实现。
> 提交后请以 CI 结果为准；本文档最后一节逐条列出我无法验证的部分。

## 1. 改动文件

| 文件 | 状态 | 内容 |
|---|---|---|
| `XLinkRemote/QDSKAudioPlayer.swift` | 新增（501 行） | AVAudioEngine + AVAudioConverter 播放 AAC/ADTS |
| `XLinkRemote/QDSKProtocol.swift` | 改 | 新增 `AudioConfig`/`AudioHdr` 结构、常量、4 个解析函数 |
| `XLinkRemote/QDSKConnection.swift` | 改 | 接线：`audioConfig`/`audio` 两个 case、生命周期、失败隔离 |

`project.yml` 未改：`sources: - path: XLinkRemote` 是目录级引用，新文件自动入 target。

## 2. 主机格式确认（以 C++ 源码为准）

### 2.1 `AudioConfig`（FT_AUDIOCFG = 13）

`qdesk/common.h:204-211`：

```c
struct AudioConfig {
    uint16_t version;     // kCapsVersion (1)
    uint16_t codec;       // kAudioCodecAacLc
    uint32_t sampleRate;  // kAudioRate48000 / kAudioRate44100
    uint16_t channels;    // kAudioChannels (2)
    uint16_t bits;        // kAudioBits (16)
    uint32_t bitrateKbps; // nominal, for the client's UI
};
```

合计 `2+2+4+2+2+4 = 16` 字节，**packed 顺序即线上顺序**。对应 `QDSK.audioConfigLength = 16`（`QDSKProtocol.swift:143`）。

关键点（`common.h:200-203` 原文）：这些是**编码器**的参数，不是声卡端点格式 —— WASAPI 共享模式可能给主机 6 声道 float32/48k，主机自己混音重采样到声明值。所以：

- **不能硬编码 48k/2ch**：`common.h:321-324` 明确保留了 44.1k 的可能性（某些虚拟端点只给 44.1k）。
- 声明值与实际流不一致时，解码器按错采样率播会变调 —— 安卓 `AacDecoder.java:63-70` 的 Sink 注释也把这条列为"最难自己发现的一类 bug"。

### 2.2 `AudioHdr`（FT_AUDIO = 14 的载荷前缀）

`qdesk/common.h:313-318`：

```c
struct AudioHdr {
    uint32_t seq;        // monotonic per session; a gap == lost audio, not corruption
    uint32_t timestampMs;// capture time of the FIRST frame in this payload
    uint16_t frames;     // number of ADTS frames that follow
    uint16_t rsv;
};
```

`4+4+2+2 = 12` 字节，对应 `QDSK.audioHeaderLength = 12`（`QDSKProtocol.swift:148`）。

`common.h:309-312` 定性了载荷布局：**AudioHdr 后面紧跟整数个完整 ADTS 帧，没有长度前缀、没有半帧**。走法只能靠每个 ADTS 头里的 13 位 `frame_length`。

`frames` 字段是"主机声称写了几帧"，仅作诊断 —— 用它去循环是错的（`common.h:309-312` 明确要求按 frame_length 走）。这与安卓一致：`AacDecoder.java` 的 `decodePayload` 走完一批后只拿 `hdr.frames` 做对比日志，不参与循环条件。

### 2.3 ADTS 头（7 字节）

`qdesk/p2/audio_host.cpp:115-119`：

```c
void BuildAdts(uint8_t* h, const AdtsInfo& a, uint32_t payloadLen) {
    h[1] = 0xF1;  // syncword low nibble 1111, ID 0, layer 00, protection_absent 1
```

`protection_absent = 1` ⇒ 无 CRC 尾 ⇒ 头固定 7 字节（不是 9）。对应 `QDSK.audioADTSHeaderLength = 7`（`QDSKProtocol.swift:163`）。

`audio_host.cpp:107` 的原话：`aac_frame_length 13 bits INCLUDING these 7 header bytes` —— **frame_length 含头**。这正是解析器 `end = index + header.frameLength` 的依据，也是"头和载荷一起喂解码器"的依据。

`audio_host.cpp:87` 与 `:509`：`uint8_t profile = 1; // audioObjectType - 1; AAC-LC => 2 - 1 = 1`。**ADTS 的 profile 字段是对象类型减一**，而 AudioToolbox 的 `mFormatFlags` 要的是对象类型本身（2）。搞混这两个数字，结果同样是白噪音。对应 `QDSK.audioObjectTypeAACLC = 2`（`QDSKProtocol.swift:180`）。

### 2.4 上限常量

- `kAudioMaxPayload = 8192`（`common.h:320`）：单帧载荷上限，仅用作缓冲区尺寸的上限参考。
- `kAudioMaxBatchMs = 100`（`common.h:319`）：主机至少每 100 ms 发一批 —— 这是我把音频放在独立队列（而非 `decodeQueue`）的量化依据：视频解码可能阻塞几十毫秒，落在 100 ms 的音频批间隔里就会被听见。

## 3. 安卓对照（`xdesk-android/app/src/main/java/com/xlink/android/AacDecoder.java`）

已实现并验证可用，逐条对照：

| 安卓做法 | 出处 | iOS 对应 |
|---|---|---|
| **不设 csd-0**：让解码器按 ADTS 自描述认帧；塞了 csd-0 会被当成裸 AAC，7 字节头当音频数据解 → 白噪音 | `AacDecoder.java:244-246` | 不设 `AVAudioFormat.magicCookie`，也不碰 `AVAudioConverter.magicCookie`（`QDSKAudioPlayer.swift` 文件头已写明） |
| **显式声明 AAC-LC profile = 2**：不声明时有的厂商解码器按 HE-AAC 建，解 LC 流出噪音 | `:237-240` | `mFormatFlags = QDSK.audioObjectTypeAACLC = 2` |
| **整批丢弃**：任一 ADTS 头解析失败就丢掉这批剩下的，不在半截数据上继续猜 | `decodePayload`（"任何一个头解析不出来就丢整批"） | `splitADTSFrames` 遇坏头 `break`，不逐字节找同步字 |
| 每帧按自己的 `frame_length` 走，AudioHdr 之后才开始 | `:276-279` | `parseAudioFrame` 剥 12 字节头，`splitADTSFrames` 从 0 开始走 |
| `AAC_FRAME_SAMPLES = 1024` | `:71` | `QDSK.audioFrameSamples = 1024` |
| 队满丢**最旧**的一批（音频价值在最新） | `MAX_QUEUE = 5` | 背压按"待播 500 ms"丢新帧（见 §5.3，此处**与安卓策略不同，是有意的**） |
| 解码在线程上，网络线程只入队 | 类注释 | 全部状态在私有 `audioQueue`，`enqueue` 只做 async 投递 |
| 配置未变就不重建 codec（避免"咔"一声） | `applyPendingConfig` | `configure` 里比较 `sampleRate`/`channels`，一致则沿用 |

**没有照抄的部分**：安卓用 `MediaCodec`，ADR 平台由 OS 负责 ADTS 解帧；iOS 的 `AVAudioConverter` 需要显式喂包，所以多了 `splitADTSFrames` 和 `AVAudioCompressedBuffer` 的封装。这是平台差异，不是设计分歧。

## 4. 实现决策与理由

### 4.1 为什么是 AVAudioEngine + AVAudioConverter，而不是 AudioQueue

- `AVAudioConverter` 直接吃 `AVAudioCompressedBuffer`（AAC 包），吐出 PCM，不需要自己管理回调线程和缓冲区回收。
- `AVAudioEngine` 的 `mainMixerNode` 负责把会话采样率重采样到硬件采样率 —— 44.1k 端点接 48k 硬件这个 case 交给系统，比自己写重采样靠谱。
- AudioQueue 需要手写 `AudioQueueOutputCallback` + 环形缓冲，代码量翻倍，且没有 magic cookie 时同样要面对 ADTS 自描述问题 —— 换实现不解决核心风险。

### 4.2 队列选择：独立的 `audioQueue`，不是 `stateQueue` 也不是 `decodeQueue`

`QDSKAudioPlayer` 内部所有状态（engine/converter/pendingFrames/计数）都只在一个私有串行队列 `audioQueue` 上访问，外部 API（`configure`/`enqueue`/`stop`）全部 `async` 投递进去，**没有一把锁保护播放器状态**。

- **不用 `decodeQueue`**：视频解码在 `VTDecompressionSessionWaitForAsynchronousFrames` 里每帧阻塞毫秒级，而音频每 100 ms 一批（`common.h:319`）。共用一个队列 = 1080p 关键帧一到，声音就有一个听得见的空洞。
- **不用 `stateQueue`**：那是连接状态机，音频 45 帧/秒的喂数据会把它淹了，且状态机上的工作会挤占音频。

`QDSKConnection` 侧只需要保证投递是 `async` 的（不阻塞接收循环），这一点由 `enqueue` 自己完成。

### 4.3 失败隔离：音频坏了不能 `fail()` 掉会话

- 播放器内部任何错误走 `failLocked` → 置 `errorText` + 停引擎 + 调 `onFailure`。
- `QDSKConnection.installAudioCallbacks()`（`QDSKConnection.swift:1176`）里的 `onFailure` 只做两件事：`setAudioFailed(true)` + `log(...)`。
- **明确不调 `report(state:)`、不调 `fail()`** —— `fail()` 会 `closeTransport()` 拆掉 socket，把"没声音"升级成"会话结束"，严格更糟。
- `audioFailed` 是 `stateLock` 保护的独立标志位，不并入连接状态，所以会话仍然是 `connected`，UI 可以只显示一个静音标记。
- 解码连续失败 32 次才升级成致命（单帧坏数据是网络常态，不该杀音频）；而 `errorText` 一旦置位，后续 `enqueue` 直接早退，不会疯狂重试刷日志。

### 4.4 生命周期

- 播放器是 `let` 常量（`QDSKConnection.swift:196`），连接建立时创建，**永不复用旧引擎**：`connect` 时清 `audioFailed` 并重新注入回调。
- 三条路径都会 `stopAudio()` → `stopLocked()`：`disconnect()`、`fail()`、以及连接断开。`stopLocked` 里 `engine.stop()` + `engine.detach(player)` + 置 nil，并 `setActive(false, options: .notifyOthersOnDeactivation)` —— 让别的 App 恢复播放，而不是一直被 duck 住。
- `stop()` 在 `disconnect()` 里刻意放在 `stateQueue.async` 块**外面**：它会跳到 `audioQueue`，在状态队列里等它没必要，还可能自锁。

### 4.5 没有 FT_AUDIOCFG 时的兜底

协议保证 FT_AUDIOCFG 先于首个 FT_AUDIO（`common.h:195-198`），但半路加入的连接可能错过。此时从第一个 ADTS 头推断采样率/声道（`startFromADTSLocked`），而不是永远静音 —— ADTS 头里本来就重复了这两个值。

## 5. 自查记录（逐项）

### 5.1 已修复的两个真实缺陷

1. **`AVAudioSession` 泄漏**（`QDSKAudioPlayer.startLocked`）：原先 engine/node/converter 的赋值在 `engine.start()` **之后**。而 `stopLocked` 的门是 `guard isRunning || engine != nil`，`isRunning` 此刻还是 false —— 一旦 `setActive` 或 `engine.start()` 抛错，`failLocked` 走进去立刻早退，**session 一直停在 active**，别的 App 被永久打断且没人会再取消它。已把六个字段的赋值整体前移到 `setCategory`/`setActive`/`engine.start()` 之前。
2. **`onFailure`/`onLog` 数据竞争**：这两个回调由 `stateQueue`（`installAudioCallbacks`）写、由 `audioQueue` 读。改成 `_onFailure`/`_onLog` 加 `NSLock` 的 computed property。arm64 上闭包指针赋值实际不会撕裂，但按语言规则是 race，且这里每秒最多几次，一把无争用的锁代价可以忽略。

### 5.2 ADTS 切分策略修正

初版 `splitADTSFrames` 在坏头时 `index += 1` 向后找同步字。这是错的：音频数据里 `0xFFF` 样的比特模式极密集，滑动搜索会在**采样数据内部**命中假同步字，拼出假帧喂给解码器 → 咔哒声/白噪音。`common.h:312` 说的"在下一个 0xFFF 重同步"指的是**下一批载荷的开头**（那按定义必定是头），不是本批中间。已改为遇坏头 `break`，丢弃本批剩余 —— 与安卓 `AacDecoder.decodePayload` 的整批丢弃一致。

### 5.3 帧长/边界计算核对

- `AVAudioPCMBuffer(frameCapacity: 1024 + 2048)`：多出的 2048 是给转换器在首包可能吐出的 priming samples，按 1024 卡死会静默截断第一块。
- `AVAudioCompressedBuffer(packetCapacity: 1, maximumPacketSize: adtsFrame.count)`：`maximumPacketSize` 签名是 `NSInteger`（Swift `Int`），传 `Int` 正确；该初始化器**不 failable**，因此没有 `guard`，代码里已注明。
- `packet.byteLength` 覆盖含头的整个 access unit；`packetDescriptions[0].mDataByteSize` 同样是全长，`mVariableFramesInPacket = 0` 表示"帧数看描述里的 `mFramesPerPacket`(=1024)"。AAC 是 VBR（`mBytesPerPacket = 0`），这个 packet description 是必需的，否则转换器不知道包在哪结束。
- `pendingFrames` 由 `scheduleBuffer` 的**完成回调**扣减，不用挂钟估算 —— 估算在突发到达时会同时误判多和误判少。

### 5.4 iOS 17 可用性

用到的 API 全部远早于 iOS 17：`AVAudioEngine`(iOS 8) / `AVAudioConverter`(iOS 9) / `AVAudioCompressedBuffer`(iOS 9) / `AVAudioSession.setCategory(_:mode:options:)`(iOS 6+) / `NSLock`。**没有**使用任何 iOS 18+ 的枚举 case 或符号。文中的 `NWError.wifiAware` 类问题不存在于本次改动。

### 5.5 编码与行尾

三个文件均无 BOM、`UTF8Encoding(false, true)` 严格解码通过（即原样 UTF-8，中文注释未损坏）。仓库 `.gitattributes` 是 `* text=auto eol=lf`，`git diff --stat` 只显示预期行数（+366/−6），没有整文件翻动 —— 换行没有被搞坏。

## 6. 无法验证的部分（诚实列出）

1. **最核心的一条：`AVAudioConverter` 在没有任何 magic cookie 时，是否真的会对 ADTS 流做自描述解析。**
   这是整个实现的地基假设。安卓的 `MediaCodec` 确实支持"无 csd-0 的 ADTS"（`AacDecoder.java:244-246` 明确写了 API 16 起硬件解码器都支持），但 **`AVAudioConverter` 是另一个实现，它自己是否做同样的 sniff 我无法从离线文档确认**。
   风险方向：如果它不做，`AVAudioConverter(from:to:)` 可能直接返回 nil（会走到"AVAudioConverter 不接受这组参数"的日志），或者接受但解出静音/噪音。
   Apple 的 [QA1318](https://developer.apple.com/library/archive/qa/qa1318/_index.html) 说"某些格式必须靠 magic cookie 才能解压"，`AudioSpecificConfig` 通常就是从 cookie 里取的。这是我最担心的一点，也是 CI 只能验编译、验不了运行时的地方。
   若 CI 通过但真机无声，**首选排查顺序**：① 换 AudioQueue + `AudioQueueNewOutput` 试同一条流；② 从首个 ADTS 头手工构造 2 字节 `AudioSpecificConfig` 塞进 `magicCookie`（这与"不设 cookie"不矛盾 —— 不设是为了让解码器自己 sniff，构造 ASC 是显式喂同样的信息，二者只能选一，取决于解码器行为）。
2. **`engine.connect(player, to: mainMixerNode, format: output)` 在输出格式与硬件不同的情况下能否正常重采样。** 理论上 mixer 会处理，但 44.1k→48k 的实际音高我没法在这里听。
3. **背压阈值 500 ms 是否合适。** 该值取"半秒待播"，是在"突发到达不丢帧"与"延迟不累积"之间拍的；安卓用的是"队列满 5 批丢最旧"（`MAX_QUEUE = 5`，即约 500 ms），量级一致但策略不同（它丢旧、我丢新，因为我按 frame 而不是按 batch 计数）。真实网络抖动下哪个更好，只能实测。
4. **`AVAudioSession` 与视频侧是否冲突。** 我只在音频启动时设 `.playback`。如果视频/其他模块此前设了别的 category（比如允许蓝牙路由的 `.playAndRecord`），我的设置会覆盖它。本次没有审计全局的 session 配置 —— 如果项目里别处也调 `setCategory`，需要统一下。
5. **CI 能验证的边界。** 编译通过 ≠ 协议正确。真机验证需要：连接一台装着 QDSK 主机的 Windows，播放任意有声内容，看 `音频已启动（FT_AUDIOCFG）：48000Hz 2ch AAC-LC` 这行日志是否出现、`framesPlayed` 是否增长、扬声器是否有声。

## 7. 附：一个不属于本次改动的发现

`git diff` 显示 `QDSKConnection.fail()` 里已存在一段 **`isClosed = true`** 及其注释（"Mark the session dead *before* tearing the socket down…"），它在 `git show HEAD` 中**并不存在**。也就是说：这份工作区在我动手之前就已经有一处未提交的他人改动。我没有碰它、也没有回退它，仅在此报告，避免提交时被误认为本次音频改动的一部分。
