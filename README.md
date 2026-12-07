# XLink 远程 · iPad 远程桌面主控端

一个**只做客户端的 RFB 3.8 远程桌面 App**，Swift + SwiftUI + Network.framework，最低 iOS 17.0，iPhone/iPad 通用（主要面向 iPad）。

服务端不需要你做任何改动：它就是一个标准 VNC 服务端。本 App 按 RFC 6143 实现，并且针对你这台服务端的实际行为做了适配（下面会写清哪些地方是"标准"，哪些地方是"照它的实现写的"）。

> **重要前提**：这个工程是在一台没有 Xcode 的 Windows 机器上写的，**一行都没有编译过**。所有代码都按"保守、可读、错了好改"的原则写，但没有编译器验证就是没有。第一次 `xcodebuild` 大概率会有几处错误。第 6 节列了我认为最可能出问题的地方，按那个顺序排查。

---

## 1. 目录结构

```
xlink-ios/
├── project.yml                      # XcodeGen 工程描述（纯文本，可 diff）
├── XLinkRemote/
│   ├── Info.plist                   # 含 NSLocalNetworkUsageDescription（关键）
│   ├── XLinkRemoteApp.swift         # @main 入口
│   ├── RFBProto.swift               # 协议常量 / 结构体 / 大端读写
│   ├── RFBAuth.swift                # VNC Auth + DES（自带 7 项自检）
│   ├── RFBConnection.swift          # TCP、握手、状态机、收发包
│   ├── RFBDecode.swift              # Raw / Tight 解码 + 帧缓冲
│   ├── FramebufferView.swift        # 画面显示 + 触摸/键盘手势
│   ├── InputMapper.swift            # 触摸/按键 → RFB 消息，含坐标归一化
│   ├── Settings.swift               # UserDefaults + 钥匙串
│   ├── ConnectView.swift            # 连接界面 + 日志 + DES 自检入口
│   └── ContentView.swift            # 顶层界面与状态接线
├── .github/workflows/build-ios.yml  # 云编译 → 未签名 .ipa
├── SMOKE-TEST.md                    # 装到 iPad 上之后的检查清单
└── _verify/des_ref.py               # DES 参考实现（用来验算 Swift 版对不对）
```

工程文件用 **XcodeGen** 的 `project.yml` 描述，不用手写 `.pbxproj`。理由很实际：`.pbxproj` 是不可读的巨型文本，而我在这里没法让 Xcode 替我生成或校验它。

---

## 2. 在有 Mac 的机器上本地跑

```bash
brew install xcodegen
cd xlink-ios
xcodegen generate
open XLinkRemote.xcodeproj
```

然后在 Xcode 里选你的 iPad 作为运行目标。**注意**：本地调试需要用你自己的开发者账号签名（Xcode 会自动处理），这一步不需要改动 `project.yml` 里的 `CODE_SIGNING_ALLOWED: NO`——那几项是给云编译用的，Xcode 图形界面里手动选 Team 时会被覆盖。

只想验证能不能编译、不需要上真机：

```bash
xcodebuild -project XLinkRemote.xcodeproj -scheme XLinkRemote \
  -sdk iphoneos -configuration Release \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO build
```

---

## 3. 在 GitHub 上云编译（没有 Mac 的走这条）

这个目录**本身就是仓库根目录**：`project.yml` 在第一层，workflow 在 `.github/workflows/`。所以 clone 下来直接就能跑，不需要再搬文件。

1. 仓库建好后（公开仓库的 macOS runner 免费）：

   ```bash
   git clone https://github.com/<你的账号>/<仓库名>.git
   cd <仓库名>
   ```

2. 打开仓库的 **Actions** 标签页 → 左侧 **Build iOS IPA** → 右边 **Run workflow**（push 到 `main`/`master` 也会自动触发）。
3. 等大约 5 分钟。绿的勾之后点进这次运行，页面底部 **Artifacts** 里下载 `XLinkRemote-unsigned-ipa`，解压得到 `XLinkRemote.ipa`。
4. 如果红了，点开失败的步骤看日志。`Upload build log on failure` 那个 artifact 里有完整编译日志，比网页上滚动的更全。

   > ⚠️ workflow 文件**必须**在 `.github/workflows/` 下面。放仓库根目录 GitHub 完全不认，会静默不触发——这是最容易踩的一步。

免费额度：公开仓库不计费；私有仓库的 macOS runner 按 **10 倍** 计费，这个工程一次构建约 5 分钟实际耗时，扣大约 50 分钟额度。

---

## 4. 用 Sideloadly 装进 iPad（免费 Apple ID）

### 4.1 准备

- Windows 上装 [Sideloadly](https://sideloadly.io/)（免费）。
- Windows 上装 **iTunes**（微软商店版或苹果官网版都行）——Sideloadly 依赖它的驱动来和 iPad 通信。**不要装"Microsoft Store 的 iTunes 精简版"以外的第三方助手**，驱动不全。
- iPad 用数据线连电脑，iPad 上点"信任此电脑"。
- iPad 上 **设置 → 隐私与安全性 → 开发者模式** 打开，然后**重启 iPad**（必须重启，不重启不生效）。

### 4.2 签名安装

1. 打开 Sideloadly，`IPA` 那一栏选刚才下载的 `XLinkRemote.ipa`。
2. `Apple ID` 填你的普通 Apple ID（免费账号即可，**不需要** 99 美元的开发者账号）。
3. 点 **Start**。它会要你的 Apple ID 密码——这是 Sideloadly 直接向苹果换取签名证书，密码不经过第三方服务器。介意的话可以在 appleid.apple.com 生成一个 **App 专用密码** 填进去。
4. 首次会提示需要"为 Apple ID 生成证书"，等它跑完（1–3 分钟）。
5. 装完后 iPad 桌面上出现 **XLink 远程**。

### 4.3 装完必须做的一步

免费签名装出来的 App **不能直接打开**，会提示"未受信任的开发者"：

**设置 → 通用 → VPN 与设备管理 → 开发者应用 → 点你的 Apple ID → 信任**

之后才能启动。

### 4.4 免费账号的三个硬限制（必须知道）

| 限制 | 具体表现 | 应对 |
|---|---|---|
| **7 天有效期** | 第 8 天打开闪退，图标还在但点不开 | 到期前用 Sideloadly 重新 Start 一次（不需要重装，直接覆盖），或者到期后重装 |
| **最多 3 个 App** | 同时存在的自签名 App 超过 3 个，装第 4 个会顶掉前面的 | 别用同一个 Apple ID 签太多自建 App |
| **必须信任证书** | 重装/续签后可能要重新"信任"一次 | 见 4.3 |

另外：**iPad 重启后有时需要重新信任**，如果突然打不开，先回 4.3 看一遍。

---

## 5. 怎么用

1. 确认 Windows 那台机器的服务端在跑，且**监听地址对 iPad 可达**。
   - 如果服务端只绑 `127.0.0.1`，iPad 连不上。要么改绑 `0.0.0.0`，要么用端口转发。
   - 需要 Windows 防火墙放行该端口（默认 `5900`）。
2. iPad 和 Windows 在同一个 Wi-Fi / 局域网里。
3. 打开 App，填：
   - **主机地址**：Windows 机器的局域网 IP（`ipconfig` 里那个 `192.168.x.x`）
   - **端口**：服务端实际监听的端口（默认 `5900`）
   - **口令**：**主机界面上显示的那个 6 位连接码**，不是 Windows 登录密码
4. 点"连接"。第一次会弹 **"允许访问本地网络"** 权限框，**必须点允许**，否则一定连不上。
5. 连上后：
   - 单指拖动 = 鼠标移动
   - 单指轻点 = 左键单击
   - 双指轻点 = 右键单击（可在连接页关掉）
   - 双指上下拖 = 滚轮
   - 外接键盘直接打字

---

## 6. 我知道哪些地方没验证过（按风险排序）

这一节是这份文档里最该看的。**没有编译器，以下都是我按经验判断的风险点，不是"可能也许"，是我真的不确定的地方。**

### 🔴 高风险：最可能第一次编译就报错

1. **`NWParameters.tcp` 拿 TCP 选项的写法**
   `RFBConnection.swift` 里：
   ```swift
   if let tcp = parameters.defaultProtocolStack.internetProtocol
       as? NWProtocolTCP.Options { ... }
   ```
   `internetProtocol` 返回 `NWProtocol?`，转 `NWProtocolTCP.Options` 这个桥接我印象里是对的，但没有编译器确认。**如果报错**，直接把这 5 行删掉——`noDelay` 和 `connectionTimeout` 都是优化，不影响能不能连上。这是最容易修的一处，先删为敬也行。

2. **`compression_decode_buffer` 的 zlib 帧格式**
   `RFBDecode.swift` 的 `ZlibInflate`。Apple 的 `COMPRESSION_ZLIB` 到底吃不吃 zlib 头（`78 9C` 开头那两个字节）和尾部 adler32，不同 SDK 版本行为不完全一致。我的处理是**三种切法都试一遍，取解出字节数正好对得上的那个**——所以即使猜错也能自愈，但前提是至少有一种切法是对的。**如果这里全挂**，日志会打印 `Tight 解压失败：…尝试结果：` 加每种切法的输出字节数，按那个数字就能判断该保留哪种。

3. **`withUnsafeBytes` 里抛错**
   `RFBConnection.swift` 处理 Raw 矩形时，在 `payload.withUnsafeBytes { ... try framebuffer.blitBGRA(...) }` 里抛错。`withUnsafeBytes` 是 `rethrows`，理论上合法。**如果报"cannot throw"**，改成先在闭包里拷到 `[UInt8]` 再在外面调 `blitRGB` 风格的接口。

### 🟡 中风险：能编译但行为可能不对

4. **Tight 的 `< 12 字节不压缩、无长度前缀` 规则**
   这是照 `qdesk/rfb/rfb_tight.cpp` 的实际实现写的，**不是标准 Tight**。如果服务端那边改了这个阈值（12），客户端会立刻错位——表现是连上后画面花屏或者直接断连。日志里如果出现 `Tight 解压失败` 或者大量 `数据不完整`，先怀疑这里。

5. **Tight palette 的位打包方向**
   ≤2 色时每像素 1 bit、**MSB first、每行补齐到整字节**。方向搞反了表现很典型：画面整体是花屏但不是全黑，能看出轮廓。改 `expandPackedPalette` 里的位顺序即可。

6. **非 ASCII 键的 keysym**
   `InputMapper` 对非 ASCII 字符发 X11 Unicode keysym（`0x01000000 + codepoint`）。**这个服务端认不认，我没有依据**。ASCII 是确定的（keysym 就等于 ASCII 码）。打中文如果没反应，是这里的问题，不是别的。

7. **虚拟桌面坐标系**
   服务端用的是整个虚拟桌面的宽高（`SM_CXVIRTUALSCREEN`），多显示器时 framebuffer 会比单个屏幕大。本客户端按 framebuffer 真实宽高归一化，所以**多屏时鼠标位置应该是对的**，但这只是按文档推断，没在双屏机器上验证过。

### 🟢 低风险：逻辑上必然正确

8. **DES**：算法先用 Python 写、跑通、对过 4 组独立向量（含 NIST 标准向量），Swift 是逐行移植。而且 **App 里内置了自检按钮**——装到 iPad 上第一件事就是点"运行 DES 自检"，7 项全绿就说明认证没问题。这是整个工程里唯一能在没有 Mac 的情况下**在设备上实证**的部分。

9. **大端读写、PixelFormat 16 字节序列化、消息头布局**：这些是纯算术和固定字节数，`assert` 也加了，出错概率极低。

10. **握手顺序**：服务端先开口 → 我们回版本 → 收安全类型 → 发 type 2 → 收 16 字节挑战 → 发 16 字节应答 → 收 SecurityResult → 发 ClientInit → 收 ServerInit → SetPixelFormat → SetEncodings → 循环请求更新。这条链每一步都在 `RFBConnection` 的 `ParsePhase` 里有对应状态，且**服务端源码逐条核对过**。

### 没实现的功能（明确不假装有）

- **JPEG / PNG 子编码**：遇到会明确抛错并在日志里写清是哪个子编码，**不会静默黑屏**。
- **剪贴板发送**：`sendClientCutText` 写了，但界面上**没有入口**（服务端往客户端发是通的）。要加的话在 `ContentView` 里接一个"粘贴到远端"按钮即可。
- **自适应缩放 / 手势缩放**：画面是等比 fit，不能放大局部。小字会看不清，这是下一步该做的。
- **TLS**：服务端没有 TLS，这个 App 也没有。**只应该在可信局域网里用。**

---

## 7. 常见报错对照

| 现象 | 最可能的原因 | 怎么办 |
|---|---|---|
| 连不上，提示"连接超时" | IP 错 / 端口错 / 服务端没启动 / 防火墙拦了 | 在 iPad 的 Safari 里访问 `http://<IP>:<端口>`，如果连 TCP 都不通，Safari 也会立刻失败 |
| 提示"连接被拒绝" | 服务端没在监听这个端口 | 看服务端日志确认监听端口；确认它绑的是 `0.0.0.0` 不是 `127.0.0.1` |
| 提示"网络不可达" | iPad 和 Windows 不在同一个网段 | 检查 Wi-Fi；公司网络/校园网常做客户端隔离，会直接不通 |
| 弹"允许访问本地网络"点允许了还是不通 | 权限被拒过一次后不再弹 | 设置 → 隐私与安全性 → 本地网络 → 找到 XLink 远程，手动打开 |
| 认证失败 | 口令填的是 Windows 登录密码 | 填主机界面上那个 **6 位连接码** |
| 认证失败（口令没错） | DES 实现有问题 | 点"运行 DES 自检"，看哪一项红 |
| 连上了但全黑 | 第一帧还没到 / 解码失败 | 看日志：有"已收到 N 帧"说明在收，那是显示层问题；有"解码失败"就是第 6.4/6.5 节 |
| 花屏 | Tight 解码错位 | 见第 6.4、6.5 节 |
| 偶尔断连 | 服务端单客户端限制，新连接顶掉了旧的 | 服务端同一时刻只服务一个客户端，别同时开两个 |
| App 点开闪退 | 免费签名 7 天到期 | 用 Sideloadly 重新签名安装 |
| App 打不开，提示未受信任 | 证书没信任 | 设置 → 通用 → VPN 与设备管理 → 信任 |

---

## 8. 协议实现说明（给以后要改的人）

### 安全类型
服务端**只提供 type 2（VNC Auth）**，没有 None。所以客户端必须实现 DES，绕不过去。

流程：客户端发 1 字节 `2` → 服务端回 16 字节挑战 → 客户端用 `DES-ECB`（key = 口令补零/截断到 8 字节后**逐字节反转 bit**）加密前 8 字节和后 8 字节，拼成 16 字节回给服务端。

**bit 反转这一步是 VNC 的历史包袱，不是笔误。** 忘了它的话，密码正确也会认证失败。

### PixelFormat
**必须显式发 SetPixelFormat**，请求 32bpp / depth 24 / 小端 / 真彩 / RGB max 全 255 / shifts 16-8-0。

原因不是画质：服务端的 Tight 编码开关条件是
```
useTight = clientTight && bytes==4 && rMax==255 && gMax==255 && bMax==255
```
不满足就**静默回落 Raw**，实测带宽差约 50 倍（444 Mbps vs 8 Mbps，2560×1600 滚动场景）。所以这不是优化项，是必做项。

### 编码
只 advertise `Tight(7)` 和 `Raw(0)`，顺序 Tight 在前。不认识的编码一个都不发——服务端对未知编码有兜底，但没必要去试探。

### 更新循环
一次 `FramebufferUpdateRequest` 对应一个 `FramebufferUpdate`，收到就立刻发下一次增量请求。`awaitingUpdate` 保证同一时刻只有一个请求在飞，否则服务端的帧率限制会失效、并堆积过期帧。

### 输入
- `PointerEvent`（type 5）：button mask（bit0 左 / bit1 中 / bit2 右 / bit3 滚上 / bit4 滚下）+ x + y，**坐标是 framebuffer 像素**。
- `KeyEvent`（type 4）：down flag + keysym。
- 滚轮没有独立消息，是"按下按钮 4/5 然后立刻松开"。

### 剪贴板
- 收：`ServerCutText`（type 3），服务端发 UTF-8。客户端先按 UTF-8 严格解，失败才回落 Latin-1——因为服务端日志显示真实客户端两种都在发。
- 发：`ClientCutText`（type 6），统一 UTF-8。

---

## 9. 下一步能做什么（按性价比排）

1. **先让它连上**，其余都是后话。
2. 给个 **"粘贴到远端"** 按钮（`sendClientCutText` 已经写好了，只差一个 UI 入口）。
3. **缩放/局部放大**：现在等比 fit，2560 宽的桌面塞进 1024 宽的 iPad 上字会很小。加 pinch 缩放是体验提升最大的一项。
4. **自适应画质**：网络差时把 `refresh` 降频，或者只请求脏区。
5. **TLS**（如果哪天要跨公网用）。
