# iOS QDSK 传输层 —— 只读代码审查

审查范围：`C:\Users\xiaoxin3309\qdesk-bench\xlink-ios\XLinkRemote\`（19 个 .swift），重点为 QDSKConnection.swift（1301 行）、QDSKProtocol.swift、QDSKChannel.swift、Settings.swift、ConnectView.swift、ContentView.swift、三个面板。
对照主机：`C:\Users\xiaoxin3309\qdesk-bench\qdesk\`（common.h / session.cpp / transport.cpp）。
未修改任何文件。主机侧代码在审查期间被另一 agent 改动，协议结论以审查当时读到的内容为准。

工程口径：`project.yml:22 SWIFT_VERSION "5.0"`，`:24 IPHONEOS_DEPLOYMENT_TARGET "17.0"`（决定 `onChange(of:) { _, new in }` 双参签名合法、Swift 6 严格并发不生效）。

---

## 1. 编译阻断问题（必须修，否则编不过）

**0 处。** 逐项核对结论如下（均为「已匹配」，可放心）：

| 检查项 | 结果 | 证据 |
|---|---|---|
| `ConnectView.init` 参数表 | 匹配 | 声明 `ConnectView.swift:38-51`（settings/state/qdskState/logLines/onConnect/onCancel）；唯一调用点 `ContentView.swift:88-94` 含 `qdskState: qdskState`，标签与顺序一致 |
| `RemoteProtocol` 可合成 `Equatable` | 匹配 | `Settings.swift:35-65` 为 `String, CaseIterable, Identifiable` 枚举（无关联值）→ 自动 Equatable/Hashable；`.tag(option)` 成立 |
| `AppSettings: Equatable` 合成 | 匹配 | `Settings.swift:72`；新增字段 `remoteProtocol` 有默认值，`AppSettings(` 全仓仅 `Settings.swift:94` 一处构造，无遗漏实参 |
| 三面板 `init(channel:)` | 匹配 | 声明 `PowerPanel.swift:91`、`FileTransferPanel.swift:168`、`TerminalPanel.swift:300`；调用 `RemoteMenu.swift:246/249/252` 均传 `channel: channel`；各自 `_Previews` 传 `UnavailableChannel()` |
| `QDSKConnection: QDSKChannel` 一致性 | 匹配 | `QDSKConnection.swift:139`；协议的 8 项成员 + 新增 `setControlHandler/setFileHandler/setTermHandler`（`:217/223/229`）全部实现；`UnavailableChannel`（`QDSKChannel.swift:332`）空实现补齐（`:394-396`） |
| `QDSKConnectionState` switch 穷尽 | 匹配 | 枚举 `QDSKConnection.swift:62-78`；`ContentView.swift:523-532` 的 `color`、`label` 均全 case 覆盖 |
| `QDSKFrameType` switch 穷尽 | 匹配 | 19 个 case `QDSKProtocol.swift:238-259`，`handle(header:body:)`（`QDSKConnection.swift:523-655`）逐 case 覆盖，含新增的 hello/video/stats/input/bye/secHello/secAccept |
| 访问控制 | 无误 | 所有 `private` 类型/成员仅同文件使用；跨文件类型均为 `internal`（默认） |
| 回调闭包类型 | 匹配 | `FramebufferView.swift:43-45` 的 `((UInt8,Int,Int)->Void)?` / `((UInt32,Bool)->Void)?` / `((CGSize)->Void)?` ↔ `ContentView.swift:575/587/594` 赋值 |
| `sendKey` 重载二义性 | 无 | `sendKey(virtualKey: UInt16)`（`:798`）与 `sendKey(keysym: UInt32)`（`:878`）标签不同；`ContentView.swift:589` 传 keysym → 解析到后者 |
| VideoToolbox 调用形态 | 合法 | `QDSKConnection.swift:1164` 用的 `infoFlagsOut:outputHandler:` 变体确为 API 现有签名；`VTCreateCGImageFromCVPixelBuffer` 返回值未用只产生 warning |

> 注：`ConnectView` 的 `state`/`qdskState` 是两个独立参数而非一个协议化枚举，冗余但类型正确。

---

## 2. 运行时风险

> **2026-12-08 13:25 复核：2.1 / 2.2 / 3.1 已由 lead 修复并入盘**，逐条见文末「§6 lead 修复记录」。

### 2.1【严重·会导致画面全黑】异步解码器却同步返回

`QDSKConnection.swift:1112-1177`

```
1161|        var image: CGImage?
1164|        let decoded = VTDecompressionSessionDecodeFrame(
1168|            infoFlagsOut: &outFlags) { [weak self] status, _, imageBuffer, _, _ in
1172|                image = created
1176|        return image
```

`VTDecompressionSessionDecodeFrame` 的 output handler 是**异步**执行的，而全文件没有任何 `VTDecompressionSessionWaitForAsynchronousFrames` 调用（已 grep 确认）。因此 `return image` 执行时 handler 尚未跑，返回值**恒为 nil**。

后果：`handleVideo`（`:668-682`）拿到的永远是 nil → `onFrame` 从不触发 → **QDSK 通道连上后画面全黑**，而握手、统计、日志全部正常，极难归因。同时 `image` 是两个线程共享的非原子可变捕获，属数据竞争（UB）。

建议修法（二选一）：
- **A（推荐）**：`decode` 改成 `void`，在 output handler 里 `DispatchQueue.main.async { [weak self] in self?.onFrame?(created) }`，`handleVideo` 不再管返回图像；
- **B（最小改动）**：`guard decoded == noErr` 之后、`return image` 之前插入 `VTDecompressionSessionWaitForAsynchronousFrames(session)`。会阻塞 `decodeQueue`，在 30fps 下可接受。

### 2.2【中】`decoder` 属性跨队列竞争，且 `setupDecoderIfNeeded` 是死代码

- `:297` 在 `stateQueue`（`connect` 内）调 `setupDecoderIfNeeded()`
- `:686-690` 定义即 `if decoder == nil { decoder = QDSKVideoDecoder() }`
- `:668-676` 在 `decodeQueue`（`handleVideo`）读写同一属性
- `:551-559` 二次 FT_HELLO 又在 `decodeQueue` 置 nil

三处无同步。且 `handleVideo` 本身已惰性建解码器，`:297` 那行纯属多余 → **直接删掉 `:297` 的调用和 `:686-690` 的定义**即可消除竞争，不需要加锁。lead 已把 `:551-559` 挪进 `decodeQueue`（方向正确），但只要 `:297` 还在，冲突仍在。

### 2.3【中·内存泄漏，不是崩溃】回调闭包的 `[self]` 形成环

`ContentView.swift:401-435`（五个 `channel.onX = { [self] ... }`），`:437` 把 channel 存进 `qdskConnection`。

链：`QDSKConnection` → 闭包 → View 结构体副本 → `@State` 存储盒 → `QDSKConnection`。`stopConnection`（`:441-451`）并不把 `qdskConnection` 置 nil（为了复用而刻意保留），所以每次连接-断开都不释放，长会话反复重连会累积。

**注意这是既有模式**，不是本次改动引入：`ContentView.swift:260/288/293/299/303/319/490` 的 RFB 回调、`:575/587/594` 的视图回调写法完全相同，`:255-259` 的注释还专门论证过「捕获 View 副本是安全的」——就写入语义而言它说得对（`@State` 是共享盒子），但对生命周期不成立。建议后续统一改：把回调收进一个 `final class` 桥接对象由 `@StateObject` 持有，闭包对它 `[weak self]`。

### 2.4【低】`fail()` 不置关闭位

`:1065-1069` 的 `fail` 不设置 `isClosed`。非法帧头路径（`:506-508`）调 `fail` 后 `return`，靠下一轮 `startReceiving` 里 `connection == nil` 兜底不可达。当前正确但脆，建议 `fail` 里顺手 `isClosed = true`。

### 2.5 已确认**没有**问题的高危点（不必再查）

- `rxBuffer.subdata(in:)` 三处全部相对 `startIndex`，正确：`:500-501`、`:515`、`:516` 的 `removeSubrange`
- 长度上限 `16 * 1024 * 1024`（`QDSKProtocol.swift:393`）配合 `:511` 的 `Int(header.bodyLength)` —— 64 位 iOS 无溢出
- `parameterSetPointers: pointerBuffer.baseAddress!`（`:1248-1249`）在 `:1215` 已 `guard parameterSets.count == 2`，解包可证安全
- `sendText`（`:950-991`）分片回退 `while end > start, (bytes[end] & 0xC0) == 0x80`，`end < bytes.count` 已有 guard（`:980`），**无越界**

---

## 3. 协议不匹配（与主机 C++ 对照）

结论：**核心协议全部一致，无功能性不匹配**；仅 3 处表述/细节差异。

| 项 | iOS 实现 | 主机实现 | 是否一致 | 证据（文件:行号） |
|---|---|---|---|---|
| 帧头 16 字节字段序 + LE | magic/version/type/flags/streamId/bodyLength | 同 | ✅ | iOS `QDSKProtocol.swift:845-859`、`:368-410` ↔ host `common.h:115-123` |
| magic | `0x5144534B` | 同 | ✅ | `QDSKProtocol.swift:59` ↔ `common.h:50` |
| magic2 | `0x324B5344` | 同 | ✅ | `QDSKProtocol.swift:61` ↔ `common.h:51` |
| FT_CLIENTHELLO 12B（code u32 + version u32 + 4B 保留） | 12B | 同，且**校验** magic2/version/code | ✅ | `QDSKProtocol.swift:869-877` ↔ `common.h:134-139`、`session.cpp:1219-1230` |
| **握手顺序**（连上即 CLIENTHELLO → ACK → 再 CAPS） | `.ack` 分支 `setAuthenticated(true)`（`:529`）后才 `sendCapsIfReady()`（`:442-448` 有 `guard isAuthenticated`） | `session.cpp:1008-1011` `if (!authed_) { capsDropped_++; return; }` —— 未认证**丢弃 CAPS** | ✅ **顺序正确且必需** | `QDSKConnection.swift:529/442-448` ↔ `session.cpp:1008-1011` |
| FT_CAPS 8B（version u32 + caps u32） | 8B，按回显值记录而非假设被接受 | 同，回显请求∩主机 | ✅ | `QDSKProtocol.swift:885-892`、`QDSKConnection.swift:588-594` ↔ `common.h:172-177`、`session.cpp:1968-1997` |
| caps 位定义（9 个） | 位号一致 | 同 | ✅ | `QDSKProtocol.swift:320-337` ↔ `common.h:179-193` |
| 不请求 relativePointer 的决策 | 刻意不请求（`:436-439`） | 授权后主机把 kind=0 的 x/y 当 **delta** | ✅ **判断正确**，否则指针会漂移 | `QDSKConnection.swift:436-439` ↔ `session.cpp:1929` |
| FT_VIEWPORT 8B + clamp | 160/3200、120/1600、4MP | 同 | ✅ | `QDSKProtocol.swift:912-921`、`QDSKConnection.swift:706-718` ↔ `common.h:278-283`、`:289-291`、`session.cpp:1086-1108` |
| FT_INPUT 20B 布局 | x/y/wheelVirtual/keyCode/modifiers | 同 | ✅ | `QDSKProtocol.swift:928-940` ↔ `common.h:141-146` |
| input kind 编号 | move0/button1/wheel2/key3 | 同 | ✅ | `QDSKProtocol.swift:928-940` ↔ `session.cpp:1889/1912-1922` |
| 鼠标按钮编号 | 1 左 / 3 中 / 2 右 | 同 | ✅ | `QDSKConnection.swift:840-844` ↔ `common.h:160-161` |
| wheel 水平位 | bit0 | `kInputWheelHorizontal == 0x0001` | ✅ | `QDSKConnection.swift:780-795` ↔ `session.cpp:1890` |
| FT_VIDEO aux bit0 = 关键帧 | 一致 | 同 | ✅ | `QDSKConnection.swift:660` ↔ `session.cpp:556-557` |
| FT_HELLO codec 0=H.264 | `codecH264=0` | `0 = H.264, 1 = HEVC` | ✅ | `QDSKProtocol.swift:178` ↔ `common.h:127` |

### 3.1 差异①（表述错误，非行为错误）：分诊判据写成了 `'K'`

iOS 注释 `QDSKConnection.swift:410-412` 称「主机用首字节 `'K'`(0x4B) 判断 QDSK」。主机实际是 `transport.cpp:326-330` 的 `if (probe[0] != 'R')` —— 判据是**不等于 `'R'`**，不是等于 `'K'`。

行为等价（ClientHello 首字节恒为 magic 的 0x4B），但注释会误导后续维护者「改 magic 首字节会不会破坏分诊」。建议改成：「主机以首字节 ≠ `'R'` 判为非 RFB」。

### 3.2 差异②（无功能影响）：主机强制偶数尺寸

`session.cpp:1462-1463` 有 `nw &= ~1u; nh &= ~1u;`，iOS 未做。后果仅是 iOS 日志/去重比较用的 `streamWidth/Height` 可能与主机实际编码尺寸差 1px。若要做视口去重（避免重复发 VIEWPORT），建议客户端也做偶数化，否则会多出一次无意义的协商。

### 3.3 差异③（畸形帧会被接受）：`parseHello` 只读 10 字节

`QDSKProtocol.swift:947-959` 依次读 version/codec/width/height/fps = **10 字节**；而 `HelloPayload` 实际是 **12 字节**（`common.h:125-132`，含 2 字节 rsv）。所以 10/11 字节的畸形 FT_HELLO 会被当作合法接受。

另外 `QDSKConnection.swift:540` 的报错文案写「FT_HELLO 小于 12 字节」，与实现（<10 才拒）自相矛盾。建议：`parseHello` 里补 `_ = reader.u16()` 消费 rsv（或不读但把 `body.count >= 12` 作为前置 guard），文案随之改准。

---

## 4. UI 逻辑问题

### 4.1 `activeProtocol` 冻结 vs `ConnectView` 读实时值 —— 有错位窗口，但实际不可见

- 冻结点：`ContentView.swift:342`（`startConnection` 里 `activeProtocol = settings.remoteProtocol`）、`:106`（`.onAppear`）
- `ConnectView` 实时读：`ConnectView.swift:58/65/84/98/113/127/134` 全部读 `settings.remoteProtocol`

推论：连接过程中用户在设置里改协议，`ConnectView` 显示的选中项会立刻变，而真正在跑的仍是冻结值。但 `ContentView.swift:85-95` 在远端画面显示时不渲染 `ConnectView`，所以错位只在「已连接但仍显示连接页」这种瞬态出现，**无可见后果**。

真要说风险：`.onAppear`（`:106`）只在视图首次出现时对齐一次，回到连接页时**不会**重新同步 `activeProtocol`。建议把 `:106` 的赋值挪到「回到连接页」的时机（或直接把 `ConnectView` 也改成读 `activeProtocol` 的绑定），这样圆点颜色（`:152` `qdskState.color`）与面板标题（`:162`）也永远和真实会话一致。

### 4.2 VNC ↔ QDSK 切换：状态**不会**残留（已核）

- `ConnectView.swift:106-109` 的 `.onChange(of: settings.remoteProtocol)` 会把 `settings.port` 改写成 `chosen.defaultPort`（5900 / 47891），不会带着 VNC 的 5900 去连 QDSK
- 输入路由按 `activeProtocol` 判（`:581/588/603`），不是按 `qdskConnection != nil`；切回 VNC 后输入不会继续打进已死的 QDSK socket ✅
- `ensureQDSKConnection`（`:396-398`）复用同一实例，`channel.connect`（`:275-297`）会重置 `setAuthenticated(false)`，不会继承上一次的认证态 ✅

### 4.3 断开后 `frameImage`/`framebufferSize` 清理 —— 正确且双保险

- `stopConnection`：`ContentView.swift:441-451` 清 `frameImage`、`framebufferSize`、`connectedAt`、`stats`、`qdskStats`
- `onStateChange` 的 `.idle` 分支：`:408-413` 再清一次

唯一遗漏：QDSK 的 `.failed` 分支不清 `frameImage`。若将来支持「断线自动重连」，失败态下会留着上一帧静态画面。当前 `.failed` 会退回连接页，无害。

### 4.4 lead 自述 5 处修复的复核

| # | 改动 | 结论 |
|---|---|---|
| 1 | `sendText` 按 UTF-8 边界分片（`:950-991`） | ✅ **正确**。`end < bytes.count` 有 guard，`while end > start` 防跑飞，`if end == start { break }` 处理超长单字符。逻辑无洞 |
| 2 | `QDSKStats` 加 `framebufferWidth/Height`（`:100`）+ HELLO 镜像（`:565-566`）+ `asRFBStats` 透传（`:117`） | ✅ **正确**。同时解决「设置面板宽度显示 0 被读成无画面」 |
| 3 | 二次 `sawHello` 时在 `decodeQueue` 丢 decoder（`:551-559`） | ⚠️ **方向对，但不彻底**。挪进 `decodeQueue` 是对的（`:297` 的 `stateQueue` 写入仍与之竞争，见 2.2）。另外注意：置 nil 后靠 `handleVideo` 的惰性重建（`:668-676`）接住，前提是下一个关键帧带 SPS/PPS —— 若主机重启编码器后先发的是无参数集的 delta 帧，会丢帧直到下一个 IDR，属可接受行为但要心里有数 |
| 4 | `.audioConfig` 只 log 不计数（`:610-614`） | ✅ **正确**。配置帧确实不是音频帧；`:616-619` 的 `.audio` 分支保留计数 |
| 5 | `QDSKChannel.availability(for:)` 的 `.unknown` 加注释 | ✅ 纯注释，无风险。论证成立：本主机必回 FT_CAPS，从严判不会误伤 |

---

## 5. 结论

**能不能编译通过：能。0 处编译阻断。** 逐项核对了 init 签名匹配、枚举穷尽性、Equatable 合成、访问控制、重载解析、VideoToolbox 调用形态，均无问题。

**必须修：1 处。** 即 2.1 的异步解码器同步返回（`QDSKConnection.swift:1112-1177`）—— 这不是「最好修」，是**不修就一定黑屏**，且现象（握手成功、统计在走、就是没画面）极易被误判为网络或主机问题。

**最严重三条：**

1. `QDSKConnection.swift:1112-1177` —— `decode` 声明返回 `CGImage?`，但 `VTDecompressionSessionDecodeFrame` 的 output handler 异步执行且全文件无 `WaitForAsynchronousFrames`，`return image`（`:1176`）恒为 nil ⇒ **QDSK 画面全黑**。改法见 2.1。
2. `QDSKConnection.swift:297` + `:686-690` + `:668-676` + `:551-559` —— `decoder` 在 `stateQueue` 与 `decodeQueue` 之间无同步读写；`setupDecoderIfNeeded` 是死代码，删掉 `:297` 的调用和 `:686-690` 即可根除。
3. `QDSKProtocol.swift:947-959` —— `parseHello` 只消费 10 字节，而 `HelloPayload` 是 12 字节（`common.h:125-132`），畸形帧被接受，且 `QDSKConnection.swift:540` 的文案「小于 12 字节」与实现矛盾。属协议健壮性问题，非阻断，但会让「主机发坏包」与「我们解析错」无法区分。

**值得单独记一笔：** 协议层整体质量高于预期 —— 握手顺序（必须等 ACK 才发 CAPS，否则主机 `session.cpp:1008-1011` 直接丢弃）、刻意不请求 `relativePointer`、忽略 `cursor/cursorImage` 而用本地指针，这三处判断都对且有注释说明理由。唯一实质偏差是 3.1 注释把分诊判据写成 `'K'`（实际是 `!= 'R'`），行为等价、不修也能跑，但会误导后来人。

---

## 6. lead 修复记录（2026-12-08 13:19–13:27）

审查提出的三条已被采纳并落盘，逐条对应上文编号。要求审查原文保留不改，本节记录实际处置。

| 编号 | 原文结论 | 处置 | 落点 |
|---|---|---|---|
| 2.1 | 异步 VT 解码却同步返回 ⇒ 必黑屏 | **采纳建议 B** | `QDSKConnection.swift` `decode`：`guard decoded == noErr` 后、`return image` 前插入 `VTDecompressionSessionWaitForAsynchronousFrames(session)`，并加注释说明为何阻塞可接受（`decode` 只在串行 `decodeQueue` 上被调，且该调用正是 drain 点，handler 在内部同步跑完） |
| 2.2 | `decoder` 跨队列竞争 + 死代码 | **采纳** | 删 `connect` 里的 `self.setupDecoderIfNeeded()` 与整个 `setupDecoderIfNeeded` 定义；`decoder` 属性注释改为"只在 `decodeQueue` 上触碰"。创建保留在解码回调的惰性 `if self.decoder == nil` 中 |
| 3.1 | `parseHello` 只读 10 字节 vs 12 字节 | **采纳** | `QDSKProtocol.swift`：guard 末尾补 `reader.u16() != nil` 消费 rsv；注释写明 `common.h:125-132` 与"截断帧必须被拒"的理由。`QDSKConnection.swift` 报错文案改为 `FT_HELLO 无效（应为 12 字节，收到 \(body.count) 字节）` |
| 3.x | 分诊判据注释写成 `'K'` | **已修** | `sendClientHello` 文档注释改为"判据是 `probe[0] != 'R'`（`qdesk\transport.cpp`），不是 magic 匹配"，并说明改 magic 的人不能假设该检查会拒绝它 |

**未采纳 / 待验证：**

- 2.1 的建议 A（`decode` 改 `void`、handler 里直接回调）更彻底，但那要动 `handleVideo` 的调用形状与 `QDSKStats` 的计数时序，属于结构改动。当前 B 已解除黑屏且不阻塞接收环路，先落地；若后续出现解码吞吐问题再改 A。
- 审查提到的"置 nil 后靠下一个关键帧 SPS/PPS 重建，若主机重启编码器后先发无参数集的 delta 帧会丢帧到下一个 IDR"—— 属实，属可接受行为，未改。
- **本节所有修复均未经真机 (iPhone) 编译与运行验证。** 当前环境无 macOS/Xcode，只能做括号配平与静态核对（`_verify\swift_balance.py` → `FILES: 19 PROBLEMS: 0`）。首次在 Mac 上构建时请重点看：`VTDecompressionSessionWaitForAsynchronousFrames` 的可用性（iOS 8+，需 `import VideoToolbox`，文件已有）。

