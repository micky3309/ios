//
//  FramebufferView.swift
//  XLinkRemote
//
//  The remote screen, plus all touch and keyboard input.
//
//  ============================ WHY UIView + CALayer ========================
//  SwiftUI's `Image` would need the CGImage wrapped in a `UIImage` and diffed on
//  every frame -- at 6-9 fps with a 2560x1600 image that is a lot of needless
//  work, and `Image(uiImage:)` also re-encodes for display. Setting
//  `layer.contents = cgImage` hands the bitmap straight to the render server,
//  which is both the cheapest and the most predictable path.
//
//  The view is wrapped by `UIViewRepresentable` in ContentView. SwiftUI owns the
//  chrome; this class owns pixels and gestures only.
//
//  ============================ TOUCH MODEL =================================
//  Two modes, one wire path. Every gesture below ends in `sendPointer(button:at:)`,
//  so the button mask can never drift out of sync with the gestures in flight,
//  and a fix to sending never has to be made twice.
//
//  绝对触摸 (`touchpadMode == false`, the default):
//    * One finger tap     -> left button down + up at the touched pixel.
//    * One finger drag    -> left button down, absolute positions, up on lift.
//    * Two finger tap     -> right button click at that point (configurable).
//    * Three finger tap   -> middle button click at that point.
//    * Two finger drag    -> scroll wheel. Not a true scroll: RFB has no scroll
//                            event, so wheel clicks are synthesised from the
//                            vertical travel.
//
//  触控板 (`touchpadMode == true`), the same switch the Android client has:
//    * One finger swipe   -> the cursor moves; nothing is pressed.
//    * One finger tap     -> left button down + up at the cursor.
//    * Two finger tap     -> right button click at the cursor.
//    * Three finger tap   -> middle button click at the cursor.
//    * Two finger drag    -> scroll wheel at the cursor.
//    * Long press + drag  -> left button held while the cursor moves.
//
//  滑动控视角 (`lookOnDrag == true`, an addition to absolute touch): the same
//  absolute touch model, except that a one finger drag no longer presses -- it
//  is spent turning the remote camera with a relative move, the way a desktop
//  mouse does in a game. Everything else keeps its meaning, and taps still land
//  on the overlay cursor because a drag no longer places it.
//    * One finger drag    -> relative cursor move, nothing pressed.
//    * One finger tap     -> left button down + up at the cursor.
//

import UIKit
import CoreGraphics

// MARK: - View

final class FramebufferView: UIView {

    // MARK: Wiring

    /// Set by ContentView. All three are optional so the view is usable (and
    /// renders a placeholder) before a connection exists.
    var onPointer: ((UInt8, Int, Int) -> Void)?
    var onKey: ((UInt32, Bool) -> Void)?
    var onLocalSize: ((CGSize) -> Void)?
    /// Fired when the iOS software keyboard shows or hides. The SwiftUI side
    /// keeps a flag of its own so the keyboard button can reflect the real
    /// state, including when the system hides the keyboard on its own.
    var onKeyboardVisibilityChanged: ((Bool) -> Void)?
    /// 相对位移回调（QDSK kind=5）：参数是画面像素增量。设置后「滑动控视角」
    /// 拖动的增量直接发相对位移，而不是先绝对定位再移动；为 nil（VNC 或未连接）
    /// 时回退到原有的绝对移动逻辑。
    var onRelativeMove: ((Double, Double) -> Void)?
    /// 文本注入回调（QDSK FT_TEXT）：软键盘输入法上屏的非 ASCII 文本走这里。
    /// 返回 true 表示已发送；false 时退回旧的逐字符 keysym 路径。
    var onText: ((String) -> Bool)?

    /// 被控端正在显示 UAC/锁屏等安全桌面，采集已暂停（FT_STATS 的 paused=1）。
    /// 这时画面会停在最后一帧，用一条提示说明原因，dismiss 后自动消失。
    var hostPaused: Bool = false {
        didSet {
            guard hostPaused != oldValue else { return }
            pausedBanner.isHidden = !hostPaused
            layoutPausedBanner()
        }
    }

    // MARK: 外接键鼠 / 硬件直通显示（由 SwiftUI 包装层写入）

    /// 外接鼠标 / 触控板直通开关：开启且检测到鼠标时，系统指针在画面内隐藏，
    /// 鼠标移动/左右中键/滚轮直接发给远端（经 GameController 读取）。
    var hardwarePointerEnabled: Bool = true {
        didSet {
            guard hardwarePointerEnabled != oldValue else { return }
            refreshHardwarePointerState()
        }
    }
    /// 外接鼠标移动速度倍率（0.3–3.0）。
    var pointerSensitivity: Double = 1.0
    /// 指针加速：相对位移路径上移动越快倍率越高（模拟桌面鼠标手感）。
    var pointerAccelerationEnabled: Bool = true
    /// 硬件直通显示开关：开启时 QDSK 编码帧交给 AVSampleBufferDisplayLayer
    /// 直接解码显示（零拷贝、不在主线程做解码），关闭时走原来的 CGImage 路径。
    var hardwareVideoDisplay: Bool = true {
        didSet {
            guard hardwareVideoDisplay != oldValue else { return }
            applyVideoDisplayMode()
            updateImageRect()
        }
    }
    /// 外接键盘连接状态变化（给菜单里的键盘按钮显示提示用）。
    var onHardwareKeyboardChanged: ((Bool) -> Void)?

    /// Where the remote image is drawn, in view coordinates. Recomputed on every
    /// layout pass and every frame so touches map through exactly what the user
    /// sees, including letterbox bars.
    private(set) var imageRect: CGRect = .zero

    // MARK: Content

    /// The remote screen. Setting this schedules a redraw; the layer keeps the
    /// CGImage, so no copy happens per frame beyond the one RFBDecode already
    /// made for thread safety.
    var framebufferImage: CGImage? {
        didSet {
            // A body pass or a re-attach replay would otherwise re-push the same
            // immutable frame and recompute the image rect for nothing.
            guard framebufferImage !== oldValue else { return }
            imageLayer.contents = framebufferImage
            updateImageRect()
        }
    }

    /// Remote framebuffer size in pixels, used to size the image layer.
    var framebufferSize: CGSize = .zero {
        didSet { updateImageRect() }
    }

    /// Shown centred when there is no image yet, so a black screen is never
    /// ambiguous between "no frames yet" and "decoding failed".
    var placeholderText: String = "尚未连接" {
        didSet { placeholderLayer.string = placeholderText }
    }

    // MARK: Layers

    private let imageLayer = CALayer()
    private let placeholderLayer = CATextLayer()
    /// UAC / 安全桌面暂停提示（见 hostPaused）。
    private let pausedBanner = UILabel()
    /// 硬件直通显示层：编码帧直接 enqueue 给它，解码与合成都在它自己的队列上。
    private let videoLayer = QDSKVideoLayerView()
    private let videoStateLock = NSLock()
    private var _hasVideo = false
    private var hasVideo: Bool {
        videoStateLock.lock()
        defer { videoStateLock.unlock() }
        return _hasVideo
    }
    /// GameController 鼠标/触控板桥（外接设备由 iPadOS 配对，本类只读事件）。
    private let pointerBridge = PointerInputController()
    private var hardwarePointerActive = false
    private var hardwareButtonsDown: Set<PointerInputController.Button> = []
    private var pointerInteraction: UIPointerInteraction?
    /// 悬停指针（外接鼠标/触控板）的绝对位置是否可用：一旦收到过 hover 事件，
    /// 指针移动就走绝对定位，不再依赖相对位移估算光标位置。
    private var hoverPointerCapable = false
    /// 软键盘是否真的显示在屏幕上。外接键盘连接时 `keyboardProxy.isFirstResponder`
    /// 可以为 true 而系统并未弹出软键盘，切换逻辑要靠它区分。
    private var softwareKeyboardShown = false
    /// 外接键盘文本中继：隐藏输入框以「不强制弹软键盘」的方式聚焦，让 iPadOS
    /// 的硬件键盘输入法（拼音候选、上屏文本）经 textField delegate 路由到远端。
    private var hardwareTextEntryActive = false
    /// 已按下尚未抬起的硬件按键（断连/切后台时统一释放，避免远端卡键）。
    private var downHardwareKeys: [UInt32] = []
    private var keyboardShowObserver: NSObjectProtocol?
    private var keyboardHideObserver: NSObjectProtocol?

    /// Relay for the software keyboard: an invisible one-point text field that
    /// can become first responder and raise the system keyboard.
    ///
    /// Making the framebuffer itself `UIKeyInput` would pop the keyboard the
    /// moment it becomes first responder at launch, which a remote desktop
    /// should never do unasked. The field is first responder only while the
    /// keyboard is up; the framebuffer keeps the hardware-keyboard path the
    /// rest of the time.
    private let keyboardProxy = KeyRelayTextField()

    // MARK: Input state

    private var pointerState = PointerState()
    private var mapper = InputMapper()
    /// True when the settings ask for a two-finger tap to mean right click.
    var twoFingerTapIsRightClick = true

    /// True when a finger moves a cursor instead of clicking where it lands.
    ///
    /// The same switch as the Android client's 触控板模式 (`hud_touchpad`), off
    /// by default. Read on every gesture, so assigning it takes effect at once:
    /// no reconnect, no re-layout.
    var touchpadMode: Bool = false {
        didSet {
            guard touchpadMode != oldValue else { return }
            // Switching mid-gesture would otherwise leave a button held on the
            // host: the gesture that pressed it will never report its end.
            releaseAllButtons()
            longPress.isEnabled = touchpadMode
            updateControlVisibility()
            if touchpadMode {
                ensureCursorPoint()
                // Put the host cursor on the overlay, so the arrow the user is
                // about to move is the one that actually clicks.
                if let point = cursorPoint {
                    sendPointer(button: 0, at: point)
                }
            }
            updateCursorLayer()
        }
    }

    /// Cursor position in framebuffer pixels; only meaningful in trackpad mode.
    private var cursorPoint: (x: Int, y: Int)?

    /// 滑动控视角: a one-finger drag turns the remote camera (relative mouse
    /// move) instead of pressing at the touch point. Only read in `touchScreen`
    /// mode -- in `trackpad` mode a drag already moves the cursor, which is the
    /// same thing the look mode is for.
    var lookOnDrag: Bool = false {
        didSet {
            guard lookOnDrag != oldValue else { return }
            lookFloat.isOn = lookOnDrag
            updateCursorLayer()
        }
    }
    /// True when the host reported `kCapCursorInFrame`: the system pointer is
    /// already composited into the video frames (DXGI display mode 3), so the
    /// local overlay arrow must stay hidden or two cursors show at once.
    var hostDrawsCursor: Bool = false {
        didSet {
            guard hostDrawsCursor != oldValue else { return }
            updateCursorLayer()
        }
    }

    /// Travel multipliers. Games and desktops want different pointer speeds, and
    /// without a multiplier the only way to change speed is to change how far the
    /// finger moves, which is not something a person can reliably do.
    var lookSensitivity: Double = 1.0
    var trackpadSensitivity: Double = 1.0

    /// Size and colour of the locally drawn cursor arrow.
    var pointerScale: Double = 1.0 {
        didSet {
            guard pointerScale != oldValue else { return }
            applyCursorStyle()
        }
    }
    var darkPointer: Bool = false {
        didSet {
            guard darkPointer != oldValue else { return }
            applyCursorStyle()
        }
    }

    /// Flip the two-finger scroll direction.
    var invertWheelScroll: Bool = false

    /// Extra magnification on top of the fit/fill scale. Changing it re-lays out
    /// the picture, so it has to go through the same path as a rotation.
    var frameZoom: Double = 1.0 {
        didSet {
            guard frameZoom != oldValue else { return }
            updateImageRect()
        }
    }

    /// True when the pointer is driven relatively -- that is, when a tap clicks
    /// wherever the overlay cursor was left rather than where the finger landed.
    ///
    /// Both modes exist for that one question: `trackpad` because a swipe only
    /// moves the cursor, and `lookOnDrag` because a drag is spent turning the
    /// camera. Everything that asks "does a tap mean the cursor" reads this
    /// instead of the raw switches, so the two can never disagree.
    private var cursorDriven: Bool {
        return touchpadMode || lookOnDrag
    }
    /// Unconsumed sub-pixel travel, in framebuffer pixels, so a slow swipe over a
    /// picture that is drawn smaller than 1:1 still moves the cursor.
    private var cursorRemainder = CGPoint.zero
    /// The arrow drawn over the picture in trackpad mode. Drawn locally rather
    /// than taken from the host's cursor image: it has to track the finger with
    /// no round trip, or the cursor visibly lags the hand.
    private let cursorLayer = CAShapeLayer()
    /// When the press-and-drag gesture last ended. A tap arriving immediately
    /// afterwards is the same finger lift and must not click a second time.
    private var longPressEndedAt: Date?
    /// Press-and-drag for trackpad mode. Disabled in direct mode, where a
    /// one-finger drag already holds the button.
    private lazy var longPress = UILongPressGestureRecognizer(
        target: self, action: #selector(handleLongPress(_:)))

    /// 左键 / 右键 小控件. Two translucent, draggable buttons, the same pair the
    /// Android client shows: in trackpad mode a finger only moves the cursor, so
    /// there has to be somewhere to press and hold a button.
    private lazy var leftPad = makePad(button: InputMapper.Button.left.rawValue,
                                       title: "左")
    private lazy var rightPad = makePad(button: InputMapper.Button.right.rawValue,
                                        title: "右")
    private static let padSize: CGFloat = 56
    private static let leftPadKey = "xlink.padLeftCenter"
    private static let rightPadKey = "xlink.padRightCenter"
    /// Positions are restored once, on the first layout with a real size; after
    /// that a resize only clamps them so a rotation cannot push one off-screen.
    private var padsPositioned = false
    private var backgroundObserver: NSObjectProtocol?

    /// 虚拟摇杆 / 虚拟按键来自「虚拟按键方案」（设置 → 虚拟按键里管理，布局编辑器
    /// 里可视化调整）；键盘悬浮钮独立存在。它们和左右键按钮一样是画面上的悬浮
    /// 控件，各自独立处理触摸；按方案里的归一化坐标在布局时摆放，画面尺寸变化时
    /// 重新按比例摆放。
    private var joystick: VirtualJoystickView?
    private var keyButtons: [VirtualKeyButton] = []
    private var appliedVirtualProfile: VirtualControlProfile?
    private lazy var keyboardFloat = makeKeyboardFloat()
    private lazy var lookFloat = makeLookFloat()
    private var controlsPositioned = false
    private var lastControlLayoutSize: CGSize = .zero
    private static let keyFloatKey = "xlink.keyFloatCenter"
    private static let lookFloatKey = "xlink.lookFloatCenter"
    /// 轻点「滑动控视角」小按钮的回调：由 SwiftUI 层翻转 settings.lookOnDrag
    /// （落盘并回写 lookOnDrag），按钮自身只负责发出点击事件。
    var onLookButtonToggle: (() -> Void)?

    /// 当前启用的虚拟按键方案（由 SwiftUI 包装层写入；nil 表示用默认方案）。
    /// 方案变化（换方案、编辑器里改位置/大小/按键/重命名）时重建悬浮控件。
    var virtualProfile: VirtualControlProfile? {
        didSet {
            if virtualProfile != oldValue { applyVirtualProfile() }
        }
    }
    /// 布局编辑界面打开期间：隐藏并释放虚拟摇杆/按键，避免在编辑器里误触按键。
    var controlsEditing: Bool = false {
        didSet { if controlsEditing != oldValue { updateControlVisibility() } }
    }

    /// 按键映射总开关（由 SwiftUI 包装层写入）。
    ///
    /// 打开（默认）：画面上的虚拟摇杆/虚拟按键生效，鼠标左右键是方案里的
    /// 虚拟按键（默认方案已自带）。关闭：虚拟摇杆/虚拟按键隐藏并释放，触控板
    /// 模式下显示旧版固定的「左 / 右」鼠标按钮，把鼠标键交回给它们。
    var virtualControlsEnabled: Bool = true {
        didSet { if virtualControlsEnabled != oldValue { updateControlVisibility() } }
    }
    /// 虚拟摇杆 / 虚拟按键 / 键盘悬浮钮的显示开关。由 SwiftUI 包装层在每次
    /// body 求值时写入；只做显示/隐藏和释放还按着的键，不做布局重建。
    var showVirtualJoystick: Bool = true {
        didSet { if showVirtualJoystick != oldValue { updateControlVisibility() } }
    }
    var showVirtualKeys: Bool = true {
        didSet { if showVirtualKeys != oldValue { updateControlVisibility() } }
    }
    var showKeyboardFloatButton: Bool = true {
        didSet { if showKeyboardFloatButton != oldValue { updateControlVisibility() } }
    }
    /// 画面上的「滑动控视角」悬浮按钮（开启 lookOnDrag 后才有意义）。
    var showLookFloatButton: Bool = false {
        didSet { if showLookFloatButton != oldValue { updateControlVisibility() } }
    }

    /// How the remote image is fitted into the view. Both modes use a single
    /// scale factor for x and y; see `DisplayScaling`.
    var displayScaling: DisplayScaling = .fit {
        didSet {
            if displayScaling != oldValue {
                updateImageRect()
            }
        }
    }

    /// Points of the bottom edge covered by the software keyboard. The picture
    /// is laid out in the space above it rather than under it, so the field the
    /// user is typing into stays visible.
    var keyboardInset: CGFloat = 0 {
        didSet {
            if keyboardInset != oldValue {
                updateImageRect()
            }
        }
    }

    /// Tracks whether a single-finger drag is currently holding the left button.
    private var leftButtonDown = false
    private var rightButtonDown = false

    /// Accumulated scroll distance, in points, since the last wheel click.
    /// Reset on gesture end so a new drag always starts from zero.
    private var scrollAccumulator: CGFloat = 0
    /// Points of finger travel that equal one wheel click. Tuned so a normal
    /// two-finger flick moves a page rather than a line.
    private let pointsPerWheelClick: CGFloat = 28

    // MARK: Setup

    override init(frame: CGRect) {
        super.init(frame: frame)
        commonInit()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        commonInit()
    }

    private func commonInit() {
        // The remote desktop is a self-contained image; nothing else should be
        // behind it, and an opaque background avoids compositing cost.
        backgroundColor = .black
        isOpaque = true
        // The framebuffer is displayed at its natural size inside imageRect;
        // interpolation off keeps text crisp at 1:1 and avoids smearing when the
        // iPad's screen differs from the desktop's resolution.
        imageLayer.magnificationFilter = .nearest
        imageLayer.minificationFilter = .linear
        // `.resizeAspect` is a second line of defence against a stretched
        // picture: even if the layer's frame ever disagreed with the bitmap's
        // aspect ratio for a frame, Core Animation letterboxes instead of
        // scaling x and y independently.
        imageLayer.contentsGravity = .resizeAspect
        imageLayer.backgroundColor = UIColor.black.cgColor
        layer.addSublayer(imageLayer)
        // "填充" mode draws the layer larger than the view; it must be cropped at
        // the screen edge rather than spilling over it.
        clipsToBounds = true

        placeholderLayer.string = placeholderText
        placeholderLayer.fontSize = 15
        placeholderLayer.alignmentMode = .center
        placeholderLayer.foregroundColor = UIColor.white.withAlphaComponent(0.65).cgColor
        placeholderLayer.isWrapped = true
        layer.addSublayer(placeholderLayer)

        // 硬件直通显示层（AVSampleBufferDisplayLayer）：默认隐藏，收到编码帧后
        // 替代 imageLayer 显示画面。插在光标层与悬浮控件之下。
        videoLayer.isHidden = true
        addSubview(videoLayer)

        // Trackpad-mode cursor. The arrow's tip sits at a known offset inside the
        // layer, so positioning the layer positions the point clicks land on.
        let tip = CGPoint(x: 2, y: 2)
        let arrow = UIBezierPath()
        arrow.move(to: tip)
        arrow.addLine(to: CGPoint(x: tip.x, y: tip.y + 16))
        arrow.addLine(to: CGPoint(x: tip.x + 4.5, y: tip.y + 12.5))
        arrow.addLine(to: CGPoint(x: tip.x + 8, y: tip.y + 19))
        arrow.addLine(to: CGPoint(x: tip.x + 10.5, y: tip.y + 18))
        arrow.addLine(to: CGPoint(x: tip.x + 7.5, y: tip.y + 11.5))
        arrow.addLine(to: CGPoint(x: tip.x + 12, y: tip.y + 11.5))
        arrow.close()
        cursorLayer.path = arrow.cgPath
        cursorLayer.fillColor = UIColor.white.cgColor
        cursorLayer.strokeColor = UIColor.black.withAlphaComponent(0.9).cgColor
        cursorLayer.lineWidth = 1
        cursorLayer.lineJoin = .round
        cursorLayer.bounds = CGRect(x: 0, y: 0, width: 24, height: 24)
        // Anchor the layer at its own top-left corner: `position` then means
        // "where the arrow's tip is", which is what the cursor maths wants.
        cursorLayer.anchorPoint = .zero
        cursorLayer.isHidden = true
        layer.addSublayer(cursorLayer)

        isMultipleTouchEnabled = true
        setupGestures()

        // The software-keyboard relay. It has to be in the hierarchy to become
        // first responder, and it must never be visible or take up space.
        keyboardProxy.delegate = self
        keyboardProxy.alpha = 0
        keyboardProxy.backgroundColor = .clear
        keyboardProxy.autocorrectionType = .no
        keyboardProxy.autocapitalizationType = .none
        keyboardProxy.spellCheckingType = .no
        keyboardProxy.smartQuotesType = .no
        keyboardProxy.smartDashesType = .no
        keyboardProxy.smartInsertDeleteType = .no
        keyboardProxy.returnKeyType = .default
        keyboardProxy.isAccessibilityElement = false
        // Delete is the one key UIKit does not route through the delegate: it
        // calls `deleteBackward()` on the responder instead. See
        // `KeyRelayTextField`.
        keyboardProxy.onDeleteBackward = { [weak self] in
            self?.send(keysym: InputMapper.Keysym.backSpace)
        }
        keyboardProxy.host = self
        // 输入法上屏文本的拉取点：任何本地文本变化都会触发这里，组词阶段
        // （markedTextRange != nil）忽略，真正上屏后取走并路由到远端。
        keyboardProxy.addTarget(self, action: #selector(keyboardTextChanged),
                                for: .editingChanged)
        addSubview(keyboardProxy)
        observeKeyboardFrame()
        keyboardShowObserver = NotificationCenter.default.addObserver(
            forName: UIResponder.keyboardWillShowNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.softwareKeyboardShown = true
            // 软键盘出现时，硬件文本中继的聚焦状态不再成立（除非中继框自己就是第一响应者）。
            if self?.keyboardProxy.isFirstResponder == false {
                self?.hardwareTextEntryActive = false
            }
        }
        keyboardHideObserver = NotificationCenter.default.addObserver(
            forName: UIResponder.keyboardWillHideNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.softwareKeyboardShown = false
            self?.refreshHardwareTextEntry()
        }
        setupPointerBridge()

        // The two button pads sit on top of everything, including the picture.
        _ = leftPad
        _ = rightPad
        // 虚拟摇杆 / 虚拟按键 / 键盘悬浮钮同样盖在画面上，默认按偏好隐藏。
        applyVirtualProfile()
        _ = keyboardFloat
        updateControlVisibility()
        // UAC / 安全桌面暂停提示：盖在画面和控件之上，不拦截手势。
        pausedBanner.text = "电脑正在显示 UAC／锁屏安全界面，远程画面已暂停。\n请在电脑上完成确认后会自动恢复。"
        pausedBanner.numberOfLines = 0
        pausedBanner.textAlignment = .center
        pausedBanner.font = .systemFont(ofSize: 15, weight: .medium)
        pausedBanner.textColor = .white
        pausedBanner.backgroundColor = UIColor.black.withAlphaComponent(0.72)
        pausedBanner.layer.cornerRadius = 12
        pausedBanner.layer.masksToBounds = true
        pausedBanner.isHidden = true
        pausedBanner.isUserInteractionEnabled = false
        addSubview(pausedBanner)
        // Backgrounding can cancel a touch without an ended phase; a button left
        // down on the host is unusable until it is released.
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.releaseFloatingControls()
            self?.releaseHardwareInputs()
        }
    }

    deinit {
        if let observer = keyboardFrameObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = keyboardShowObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = keyboardHideObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = backgroundObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        pointerBridge.stop()
    }

    // MARK: Software-keyboard geometry

    private var keyboardFrameObserver: NSObjectProtocol?

    /// Follows the system keyboard so the picture can shrink out of its way.
    ///
    /// A notification rather than `keyboardLayoutGuide` because this view manages
    /// a CALayer subtree, not Auto Layout, and reading the guide would mean
    /// constraining to it. `.keyboardWillChangeFrame` also covers rotation and
    /// the interactive dismiss drag, which `willShow`/`willHide` miss.
    private func observeKeyboardFrame() {
        keyboardFrameObserver = NotificationCenter.default.addObserver(
            forName: UIResponder.keyboardWillChangeFrameNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self = self, let window = self.window else { return }
            let screenFrame = (notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey]
                as? NSValue)?.cgRectValue
            guard let frame = screenFrame, frame.height > 0 else {
                self.keyboardInset = 0
                return
            }
            let inView = self.convert(frame, from: window)
            let covered = max(0, self.bounds.maxY - inView.minY)
            // Clamped to 60% of the view: a keyboard is allowed to take most of
            // the screen, but never all of it, so the picture cannot end up with
            // a zero-height slot.
            self.keyboardInset = min(covered, self.bounds.height * 0.6)
        }
    }

    // MARK: Layout

    override func layoutSubviews() {
        super.layoutSubviews()
        keyboardProxy.frame = CGRect(x: 0, y: 0, width: 1, height: 1)
        updateImageRect()
        positionPadsIfNeeded()
        positionFloatingControlsIfNeeded()
        layoutPausedBanner()
        onLocalSize?(bounds.size)
    }

    /// 暂停提示条：在画面可用区域（不含键盘遮住的部分）居中显示。
    private func layoutPausedBanner() {
        guard !pausedBanner.isHidden, bounds.width > 0 else { return }
        let maxWidth = max(120, bounds.width - 64)
        let fitted = pausedBanner.sizeThatFits(
            CGSize(width: maxWidth, height: .greatestFiniteMagnitude))
        let width = min(maxWidth, ceil(fitted.width) + 28)
        let height = ceil(fitted.height) + 20
        pausedBanner.bounds = CGRect(x: 0, y: 0, width: width, height: height)
        let areaHeight = max(0, bounds.height - keyboardInset)
        pausedBanner.center = CGPoint(x: bounds.midX, y: areaHeight / 2)
    }

    /// Work out where the remote image belongs inside our bounds: fit the
    /// framebuffer aspect ratio into the view, centred, preserving aspect.
    ///
    /// This is the letterboxing that touches must account for. Doing it here and
    /// nowhere else means there is exactly one place that can be wrong.
    private func updateImageRect() {
        CATransaction.begin()
        // Implicit animations on layer.contents/frame cause a visible "zoom"
        // every time the size changes. Disable them.
        CATransaction.setDisableActions(true)

        defer {
            CATransaction.commit()
        }

        // The decoded bitmap's own pixel size is the truth about the stream: for
        // a moment after a viewport change the announced `framebufferSize` and
        // the image in flight disagree, and laying out to the wrong one is
        // exactly how a picture ends up stretched.
        let contentSize: CGSize
        if let image = framebufferImage, image.width > 0, image.height > 0 {
            contentSize = CGSize(width: CGFloat(image.width), height: CGFloat(image.height))
        } else {
            contentSize = framebufferSize
        }

        // The area the picture may occupy: everything except the strip covered
        // by the software keyboard. Insetting here rather than shrinking
        // `bounds` is deliberate -- `bounds` also decides the viewport request,
        // and changing it would restart the host encoder every time the
        // keyboard opens or closes.
        let available = CGRect(x: 0, y: 0,
                               width: bounds.width,
                               height: max(0, bounds.height - keyboardInset))

        guard contentSize.width > 0, contentSize.height > 0,
              available.width > 0, available.height > 0 else {
            imageRect = .zero
            imageLayer.frame = .zero
            videoLayer.frame = .zero
            placeholderLayer.frame = bounds
            applyVideoDisplayMode()
            return
        }

        let scaleX = available.width / contentSize.width
        let scaleY = available.height / contentSize.height
        let minScale = min(scaleX, scaleY)
        let maxScale = max(scaleX, scaleY)
        // `fill` is only a crop of the leftover margin: it makes sense when the
        // stream and the glass differ by a hair (a few pixels of edge). Once the
        // shapes genuinely differ -- a 16:10 desktop on a 2.17:1 phone is 36% --
        // filling the glass cuts off a third of the desktop, which is the
        // "画面被放大裁切、看不到整屏" report. Past that threshold the whole
        // picture is shown instead, letterboxed, rather than hiding content to
        // claim the screen is full.
        let fillIsOnlyTrimmed = maxScale <= minScale * 1.04
        // One factor for both axes, always. Neither branch changes the aspect
        // ratio of what is drawn, because a stretched remote desktop is not a
        // smaller version of the desktop -- it is a different picture, with a
        // flattened taskbar and widened glyphs.
        let scale: CGFloat
        switch displayScaling {
        case .fit:  scale = minScale
        case .fill: scale = fillIsOnlyTrimmed ? maxScale : minScale
        }
        // 画面缩放 rides on top of the fit/fill scale rather than replacing it,
        // so "适应 + 125%" means "the whole desktop, magnified", which is what
        // the row in settings promises. Zooming past the glass is allowed on
        // purpose: that is how you read a small remote font.
        let zoomedScale = scale * CGFloat(min(max(frameZoom, 0.5), 1.5))
        let drawWidth = (contentSize.width * zoomedScale).rounded(.down)
        let drawHeight = (contentSize.height * zoomedScale).rounded(.down)
        let originX = (available.midX - drawWidth / 2).rounded(.down)
        let originY = (available.midY - drawHeight / 2).rounded(.down)

        imageRect = CGRect(x: originX, y: originY, width: drawWidth, height: drawHeight)
        imageLayer.frame = imageRect
        videoLayer.frame = imageRect
        placeholderLayer.frame = available
        applyVideoDisplayMode()

        // Touch coordinates are stream pixels, and the stream is what the bitmap
        // holds, so the mapper follows the bitmap rather than the announced size.
        mapper.framebufferWidth = Int(contentSize.width)
        mapper.framebufferHeight = Int(contentSize.height)

        // The cursor overlay is positioned from `imageRect`, so it has to be
        // replaced whenever that changes (rotation, fit/fill, keyboard).
        updateCursorLayer()
    }

    // MARK: Coordinate mapping

    /// Convert a touch location to framebuffer pixels, or nil when the touch is
    /// outside the drawn image (in the letterbox bars).
    ///
    /// Returning nil rather than clamping is deliberate: clamping would make the
    /// cursor stick to the screen edge while the finger is on black, which reads
    /// as lag rather than as "you are not touching the screen".
    private func framebufferPoint(for location: CGPoint) -> (x: Int, y: Int)? {
        guard imageRect.width > 0, imageRect.height > 0 else { return nil }
        guard imageRect.contains(location) else { return nil }
        let normalizedX = Double((location.x - imageRect.origin.x) / imageRect.width)
        let normalizedY = Double((location.y - imageRect.origin.y) / imageRect.height)
        guard mapper.isReady else { return nil }
        return mapper.framebufferPoint(normalizedX: normalizedX,
                                       normalizedY: normalizedY)
    }

    private func sendPointer(button: UInt8, at point: (x: Int, y: Int)) {
        onPointer?(button, point.x, point.y)
    }

    /// One click: press and release at the same pixel, as two separate messages.
    /// Some servers ignore a press and release that arrive in the same packet.
    private func click(button: UInt8, at point: (x: Int, y: Int)) {
        sendPointer(button: button, at: point)
        sendPointer(button: 0, at: point)
    }

    // MARK: Trackpad cursor

    /// Where a framebuffer pixel is drawn, in view coordinates.
    private func viewPoint(forFramebuffer point: (x: Int, y: Int)) -> CGPoint? {
        guard imageRect.width > 0, imageRect.height > 0,
              mapper.framebufferWidth > 0, mapper.framebufferHeight > 0 else { return nil }
        let scaleX = imageRect.width / CGFloat(mapper.framebufferWidth)
        let scaleY = imageRect.height / CGFloat(mapper.framebufferHeight)
        return CGPoint(x: imageRect.minX + CGFloat(point.x) * scaleX,
                       y: imageRect.minY + CGFloat(point.y) * scaleY)
    }

    private func updateCursorLayer() {
        guard cursorDriven || hardwarePointerActive, !hostDrawsCursor,
              let point = cursorPoint,
              let location = viewPoint(forFramebuffer: point) else {
            cursorLayer.isHidden = true
            return
        }
        cursorLayer.isHidden = false
        // The arrow's tip is drawn 2pt in from the layer's corner.
        cursorLayer.position = CGPoint(x: location.x - 2, y: location.y - 2)
    }

    /// Apply the size and colour preferences to the overlay arrow.
    ///
    /// A transform rather than a new path: the arrow is a fixed bezier whose tip
    /// sits at a known offset, and rebuilding the path would mean recomputing
    /// that offset every time the size changes. Scaling around the layer's anchor
    /// (top-left, i.e. the tip) keeps the point clicks land on exactly where it
    /// was.
    private func applyCursorStyle() {
        let scale = CGFloat(min(max(pointerScale, 0.5), 2.0))
        cursorLayer.setAffineTransform(CGAffineTransform(scaleX: scale, y: scale))
        if darkPointer {
            cursorLayer.fillColor = UIColor.black.withAlphaComponent(0.85).cgColor
            cursorLayer.strokeColor = UIColor.white.withAlphaComponent(0.9).cgColor
        } else {
            cursorLayer.fillColor = UIColor.white.cgColor
            cursorLayer.strokeColor = UIColor.black.withAlphaComponent(0.9).cgColor
        }
    }

    /// Trackpad mode has to start somewhere: the last place the pointer was, or
    /// the middle of the picture on a fresh view.
    private func ensureCursorPoint() {
        guard cursorPoint == nil, mapper.isReady else { return }
        if pointerState.lastX != 0 || pointerState.lastY != 0 {
            cursorPoint = clampedLastPoint()
        } else {
            cursorPoint = (x: mapper.framebufferWidth / 2,
                           y: mapper.framebufferHeight / 2)
        }
    }

    /// Moves the cursor by a finger travel measured in view points, and returns
    /// the new framebuffer pixel. Both the swipe and the press-and-drag call
    /// this, so the two can never drift apart in speed.
    private func moveCursor(byViewDelta delta: CGPoint,
                            scale: CGFloat = 1.0) -> (x: Int, y: Int)? {
        ensureCursorPoint()
        guard let current = cursorPoint,
              imageRect.width > 0, imageRect.height > 0,
              mapper.framebufferWidth > 0, mapper.framebufferHeight > 0 else { return nil }
        // View points -> framebuffer pixels, keeping the fraction that a whole
        // pixel cannot represent so slow swipes still add up to movement. The
        // sensitivity multiplier is applied to the raw travel, before that
        // conversion, so it scales the same way whether the picture is 1:1 or
        // shrunk into a letterbox.
        let scaled = CGPoint(x: delta.x * scale, y: delta.y * scale)
        let exactX = scaled.x * CGFloat(mapper.framebufferWidth) / imageRect.width
                   + cursorRemainder.x
        let exactY = scaled.y * CGFloat(mapper.framebufferHeight) / imageRect.height
                   + cursorRemainder.y
        let stepX = Int(exactX.rounded(.towardZero))
        let stepY = Int(exactY.rounded(.towardZero))
        cursorRemainder = CGPoint(x: exactX - CGFloat(stepX), y: exactY - CGFloat(stepY))

        let x = min(max(current.x + stepX, 0), mapper.framebufferWidth - 1)
        let y = min(max(current.y + stepY, 0), mapper.framebufferHeight - 1)
        cursorPoint = (x: x, y: y)
        updateCursorLayer()
        return (x, y)
    }

    /// 相对位移：把手指增量换算成画面像素增量，通过 `onRelativeMove` 直接发
    /// QDSK `kInputMoveRel`（kind=5，宿主按桌面像素做 MOUSEEVENTF_MOVE 相对移动）。
    /// 「滑动控视角」需要的正是相对鼠标运动；本地叠加光标只做同向位置估算
    /// （真实光标由宿主画面渲染），供轻点点击时带坐标用。
    /// 没有相对通道（VNC 或未连接）时返回 false，调用方回退原有的绝对移动。
    private func sendRelativeMove(byViewDelta delta: CGPoint, scale: CGFloat) -> Bool {
        guard let onRelativeMove = onRelativeMove,
              imageRect.width > 0, imageRect.height > 0,
              mapper.framebufferWidth > 0, mapper.framebufferHeight > 0 else { return false }
        let scaled = CGPoint(x: delta.x * scale, y: delta.y * scale)
        let exactX = scaled.x * CGFloat(mapper.framebufferWidth) / imageRect.width
                   + cursorRemainder.x
        let exactY = scaled.y * CGFloat(mapper.framebufferHeight) / imageRect.height
                   + cursorRemainder.y
        let stepX = Int(exactX.rounded(.towardZero))
        let stepY = Int(exactY.rounded(.towardZero))
        cursorRemainder = CGPoint(x: exactX - CGFloat(stepX), y: exactY - CGFloat(stepY))
        if stepX != 0 || stepY != 0 {
            ensureCursorPoint()
            if let current = cursorPoint {
                cursorPoint = (x: min(max(current.x + stepX, 0), mapper.framebufferWidth - 1),
                               y: min(max(current.y + stepY, 0), mapper.framebufferHeight - 1))
                updateCursorLayer()
            }
            onRelativeMove(Double(stepX), Double(stepY))
        }
        return true
    }

    // MARK: Gestures

    private func setupGestures() {
        // Single finger: left button drag.
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        pan.minimumNumberOfTouches = 1
        pan.maximumNumberOfTouches = 1
        pan.delaysTouchesBegan = false
        addGestureRecognizer(pan)

        // Taps are handled by a dedicated recogniser rather than by pan phases so
        // a quick tap still produces press+release even though a pan may never
        // begin (no movement).
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        tap.numberOfTouchesRequired = 1
        addGestureRecognizer(tap)

        let twoFingerTap = UITapGestureRecognizer(
            target: self, action: #selector(handleTwoFingerTap(_:)))
        twoFingerTap.numberOfTouchesRequired = 2
        addGestureRecognizer(twoFingerTap)

        let twoFingerPan = UIPanGestureRecognizer(
            target: self, action: #selector(handleTwoFingerPan(_:)))
        twoFingerPan.minimumNumberOfTouches = 2
        twoFingerPan.maximumNumberOfTouches = 2
        addGestureRecognizer(twoFingerPan)

        let threeFingerTap = UITapGestureRecognizer(
            target: self, action: #selector(handleThreeFingerTap(_:)))
        threeFingerTap.numberOfTouchesRequired = 3
        addGestureRecognizer(threeFingerTap)

        // Trackpad mode: hold still, then drag = press and drag. That is the only
        // way to drag something when a swipe only moves the cursor. Disabled in
        // direct mode, where a one-finger drag already holds the button.
        longPress.minimumPressDuration = 0.35
        longPress.allowableMovement = 8
        longPress.numberOfTouchesRequired = 1
        longPress.isEnabled = touchpadMode
        longPress.delegate = self
        addGestureRecognizer(longPress)

        // Every recogniser on this view has to vet its touches through
        // `gestureRecognizer(_:shouldReceive:)`. Leaving the taps' delegate nil
        // meant a tap on a floating control (keyboard / look toggle button) was
        // also recognised here: `handleTap` fired a left click at the button's
        // point, and because `cancelsTouchesInView` defaults to true the
        // button's own touch sequence was cancelled before `touchesEnded`, so
        // its action never ran. The SwiftUI menu is outside this view and was
        // unaffected, which is why it alone behaved.
        for recognizer in [pan, tap, twoFingerTap, twoFingerPan, threeFingerTap] {
            recognizer.delegate = self
        }

        // 外接鼠标/触控板悬停：拿到指针在视图中的绝对位置，据此把远程光标
        // 对齐到指针所在处（点哪就是哪）。
        let hover = UIHoverGestureRecognizer(target: self, action: #selector(handleHover(_:)))
        hover.delegate = self
        addGestureRecognizer(hover)

        // Pan must win over tap once the finger travels; tap only fires when it
        // does not. UIKit resolves this itself, but making the dependency
        // explicit avoids "tap fired after a small drag" surprises.
        tap.require(toFail: pan)
    }

    @objc private func handleTap(_ recognizer: UITapGestureRecognizer) {
        // A tap right after a press-and-drag is the same finger lift; the drag
        // already emitted its own press and release.
        if let ended = longPressEndedAt, Date().timeIntervalSince(ended) < 0.25 {
            return
        }
        if cursorDriven {
            // The finger's own location is irrelevant here: the click lands
            // wherever the cursor was left.
            ensureCursorPoint()
            guard let point = cursorPoint else { return }
            click(button: InputMapper.Button.left.rawValue, at: point)
            return
        }
        let location = recognizer.location(in: self)
        guard let point = framebufferPoint(for: location) else { return }
        click(button: InputMapper.Button.left.rawValue, at: point)
    }

    @objc private func handlePan(_ recognizer: UIPanGestureRecognizer) {
        if touchpadMode {
            handleTrackpadPan(recognizer)
            return
        }
        if lookOnDrag {
            handleLookPan(recognizer)
            return
        }
        let location = recognizer.location(in: self)

        switch recognizer.state {
        case .began:
            guard let point = framebufferPoint(for: location) else { return }
            leftButtonDown = true
            pointerState.press(InputMapper.Button.left.rawValue,
                               x: point.x, y: point.y)
            sendPointer(button: pointerState.mask, at: point)

        case .changed:
            // Outside the image: do not send, but remember where we were. The
            // drag resumes correctly when the finger comes back in.
            guard let point = framebufferPoint(for: location) else { return }
            guard leftButtonDown else { return }
            pointerState.move(x: point.x, y: point.y)
            sendPointer(button: pointerState.mask, at: point)

        case .ended, .cancelled, .failed:
            guard leftButtonDown else { return }
            leftButtonDown = false
            // Release at the last known pixel, clamped into the framebuffer, so
            // the remote side always sees a matching release.
            let releasePoint = clampedLastPoint()
            pointerState.release(InputMapper.Button.left.rawValue,
                                 x: releasePoint.x, y: releasePoint.y)
            sendPointer(button: pointerState.mask, at: releasePoint)

        default:
            break
        }
    }

    @objc private func handleTwoFingerTap(_ recognizer: UITapGestureRecognizer) {
        guard twoFingerTapIsRightClick else { return }
        guard recognizer.state == .ended else { return }
        if cursorDriven {
            ensureCursorPoint()
            guard let point = cursorPoint else { return }
            click(button: InputMapper.Button.right.rawValue, at: point)
            return
        }
        let location = recognizer.location(in: self)
        guard let point = framebufferPoint(for: location) else { return }
        click(button: InputMapper.Button.right.rawValue, at: point)
    }

    @objc private func handleTwoFingerPan(_ recognizer: UIPanGestureRecognizer) {
        let translation = recognizer.translation(in: self)

        switch recognizer.state {
        case .began:
            scrollAccumulator = 0

        case .changed:
            // Vertical travel only: horizontal two-finger movement has no RFB
            // equivalent, and mapping it to a wheel ticks diagonally is worse
            // than ignoring it.
            // `invertWheelScroll` flips the sign of the travel, not of the tick
            // that comes out of it: doing it here keeps the accumulator's
            // "distance since the last click" meaning intact either way.
            scrollAccumulator += invertWheelScroll ? -translation.y : translation.y
            recognizer.setTranslation(.zero, in: self)

            let location = recognizer.location(in: self)
            // In trackpad mode the wheel turns under the cursor, not under the
            // fingers: the fingers are on a virtual pad, not on the desktop.
            let point: (x: Int, y: Int)?
            if cursorDriven {
                ensureCursorPoint()
                point = cursorPoint
            } else {
                point = framebufferPoint(for: location)
            }
            guard let point = point else { return }

            while abs(scrollAccumulator) >= pointsPerWheelClick {
                let goingDown = scrollAccumulator > 0
                scrollAccumulator -= goingDown ? pointsPerWheelClick
                                               : -pointsPerWheelClick
                // Wheel "buttons" are a press immediately followed by a release,
                // with no drag in between.
                let button = goingDown ? InputMapper.Button.wheelDown
                                       : InputMapper.Button.wheelUp
                click(button: button.rawValue, at: point)
            }

        default:
            scrollAccumulator = 0
        }
    }

    @objc private func handleThreeFingerTap(_ recognizer: UITapGestureRecognizer) {
        guard recognizer.state == .ended else { return }
        if cursorDriven {
            ensureCursorPoint()
            guard let point = cursorPoint else { return }
            click(button: InputMapper.Button.middle.rawValue, at: point)
            return
        }
        let location = recognizer.location(in: self)
        guard let point = framebufferPoint(for: location) else { return }
        click(button: InputMapper.Button.middle.rawValue, at: point)
    }

    /// Trackpad mode: a one-finger swipe moves the cursor and nothing else.
    /// Pressing is the long-press gesture's job, so a swipe never clicks.
    private func handleTrackpadPan(_ recognizer: UIPanGestureRecognizer) {
        switch recognizer.state {
        case .began:
            // Start from zero so the first .changed carries only the travel
            // since the finger went down.
            recognizer.setTranslation(.zero, in: self)

        case .changed:
            let translation = recognizer.translation(in: self)
            recognizer.setTranslation(.zero, in: self)
            guard let point = moveCursor(byViewDelta: translation,
                                         scale: CGFloat(trackpadSensitivity)) else { return }
            // The mask matters: while a press-and-drag holds the left button,
            // this is a move-with-button-held, not a bare move.
            sendPointer(button: pointerState.mask, at: point)

        default:
            cursorRemainder = .zero
        }
    }

    /// 滑动控视角: a one-finger drag turns the remote view.
    ///
    /// This is a *relative* mouse move with no button held -- the same message a
    /// desktop mouse sends when it crosses the pad, which is what a first-person
    /// camera in a game reads. Nothing is pressed, so dragging never leaves a
    /// button stuck on the host if the gesture is cancelled.
    private func handleLookPan(_ recognizer: UIPanGestureRecognizer) {
        switch recognizer.state {
        case .began:
            // The cursor has to exist before the first move: it is where the
            // taps land, and a look drag is the only way it ever gets placed
            // besides connect time.
            ensureCursorPoint()
            recognizer.setTranslation(.zero, in: self)

        case .changed:
            let translation = recognizer.translation(in: self)
            recognizer.setTranslation(.zero, in: self)
            if sendRelativeMove(byViewDelta: translation,
                                scale: CGFloat(lookSensitivity)) { return }
            guard let point = moveCursor(byViewDelta: translation,
                                         scale: CGFloat(lookSensitivity)) else { return }
            sendPointer(button: pointerState.mask, at: point)

        default:
            cursorRemainder = .zero
        }
    }

    /// Trackpad mode: hold still, then drag = hold the left button and move.
    @objc private func handleLongPress(_ recognizer: UILongPressGestureRecognizer) {
        guard touchpadMode else { return }
        switch recognizer.state {
        case .began:
            ensureCursorPoint()
            guard let point = cursorPoint else { return }
            leftButtonDown = true
            pointerState.press(InputMapper.Button.left.rawValue,
                               x: point.x, y: point.y)
            sendPointer(button: pointerState.mask, at: point)

        case .ended, .cancelled, .failed:
            longPressEndedAt = Date()
            guard leftButtonDown else { return }
            leftButtonDown = false
            let point = cursorPoint ?? clampedLastPoint()
            pointerState.release(InputMapper.Button.left.rawValue,
                                 x: point.x, y: point.y)
            sendPointer(button: pointerState.mask, at: point)

        default:
            break
        }
    }

    private func clampedLastPoint() -> (x: Int, y: Int) {
        let x = min(max(pointerState.lastX, 0), max(0, mapper.framebufferWidth - 1))
        let y = min(max(pointerState.lastY, 0), max(0, mapper.framebufferHeight - 1))
        return (x, y)
    }

    /// Release everything. Called when the connection drops or the view leaves
    /// the screen: iOS cancels gestures without a matching ended phase, and a
    /// stuck button makes the remote desktop unusable until it is reconnected.
    func releaseAllButtons() {
        leftButtonDown = false
        rightButtonDown = false
        // The pads hold buttons of their own; a dropped connection has to clear
        // those too, not just the gesture-driven ones.
        releaseFloatingControls()
        // Fire the zero mask unconditionally. If no button was held this is one
        // redundant 6-byte message the server ignores; if bookkeeping ever
        // drifted out of sync, it is the cheap message that unsticks the remote
        // cursor. Erring toward the harmless send is the right trade.
        let point = cursorDriven ? (cursorPoint ?? clampedLastPoint())
                                 : clampedLastPoint()
        pointerState.reset()
        cursorRemainder = .zero
        if mapper.isReady {
            sendPointer(button: 0, at: point)
        }
    }

    // MARK: Button pads

    private func makePad(button: UInt8, title: String) -> MouseButtonPad {
        let pad = MouseButtonPad(button: button, title: title)
        pad.onPress = { [weak self] button in
            self?.padPress(button)
        }
        pad.onRelease = { [weak self] button in
            self?.padRelease(button)
        }
        pad.onDragEnded = { [weak self] pad in
            self?.savePadPosition(pad)
        }
        return pad
    }

    private func padPress(_ button: UInt8) {
        let point = padPoint()
        pointerState.press(button, x: point.x, y: point.y)
        sendPointer(button: pointerState.mask, at: point)
    }

    private func padRelease(_ button: UInt8) {
        leftButtonDown = false
        rightButtonDown = false
        let point = padPoint()
        pointerState.release(button, x: point.x, y: point.y)
        sendPointer(button: pointerState.mask, at: point)
    }

    /// A pad presses "here": under the cursor in trackpad mode, at the last
    /// known pixel otherwise. The pad itself is a control, not a pointer.
    private func padPoint() -> (x: Int, y: Int) {
        if cursorDriven, let cursor = cursorPoint {
            return cursor
        }
        return clampedLastPoint()
    }

    /// 虚拟按键按下：鼠标键走和左右键 pad 一样的指针按钮通路；键盘单键/组合键
    /// 按顺序发送按下事件（例如 Alt+1 先 Alt 再 1）。
    private func virtualButtonPressed(_ item: VirtualButtonItem) {
        if let mouse = item.mouseButton {
            let button = virtualMouseButton(mouse)
            let point = padPoint()
            pointerState.press(button, x: point.x, y: point.y)
            sendPointer(button: pointerState.mask, at: point)
            return
        }
        for keysym in item.effectiveKeysyms {
            onKey?(keysym, true)
        }
    }

    /// 虚拟按键抬起：鼠标键释放对应按钮；组合键按下的反序抬起，避免修饰键被
    /// 主键的抬起事件带走后仍留在按下状态。
    private func virtualButtonReleased(_ item: VirtualButtonItem) {
        if let mouse = item.mouseButton {
            let button = virtualMouseButton(mouse)
            if button == InputMapper.Button.left.rawValue { leftButtonDown = false }
            if button == InputMapper.Button.right.rawValue { rightButtonDown = false }
            let point = padPoint()
            pointerState.release(button, x: point.x, y: point.y)
            sendPointer(button: pointerState.mask, at: point)
            return
        }
        for keysym in item.effectiveKeysyms.reversed() {
            onKey?(keysym, false)
        }
    }

    /// 方案里的鼠标键号（1=左 2=右 3=中）→ VNC 掩码的按钮值。
    private func virtualMouseButton(_ index: UInt8) -> UInt8 {
        switch index {
        case 1: return InputMapper.Button.left.rawValue
        case 2: return InputMapper.Button.right.rawValue
        case 3: return InputMapper.Button.middle.rawValue
        default: return InputMapper.Button.left.rawValue
        }
    }

    private func releasePads() {
        leftPad.releaseIfHeld()
        rightPad.releaseIfHeld()
    }

    /// 左右键、虚拟摇杆、虚拟按键上所有还按着的键：断线、后台、离开画面时全部抬起。
    private func releaseFloatingControls() {
        releasePads()
        joystick?.releaseAll()
        for button in keyButtons { button.releaseIfHeld() }
    }

    private func positionPadsIfNeeded() {
        guard bounds.width > 0, bounds.height > 0 else { return }
        let size = Self.padSize
        for pad in [leftPad, rightPad] where pad.superview == nil {
            addSubview(pad)
        }
        if !padsPositioned {
            padsPositioned = true
            leftPad.frame = CGRect(x: 0, y: 0, width: size, height: size)
            rightPad.frame = CGRect(x: 0, y: 0, width: size, height: size)
            // Bottom corners by default, the way a desktop reaches for them.
            // 16pt 的固定边距在横屏会落进刘海/圆角安全区，控件被挡住一半，
            // 所以按安全区（不足时用 12pt 下限）来定位。
            let insets = padInsets
            leftPad.center = CGPoint(x: insets.left + size / 2,
                                     y: bounds.height - insets.bottom - size / 2)
            // 右下角 64pt 是悬浮菜单按钮（RemoteMenu，距边 20 + 44pt 圆）。右键按钮
            // 默认放到它上方 100pt 处，两个默认位置不再重合；用户仍可各自拖动。
            rightPad.center = CGPoint(x: bounds.width - insets.right - size / 2,
                                      y: bounds.height - insets.bottom - 100)
            restorePadPosition(leftPad, key: Self.leftPadKey)
            restorePadPosition(rightPad, key: Self.rightPadKey)
        }
        clampPad(leftPad)
        clampPad(rightPad)
    }

    private func restorePadPosition(_ pad: UIView, key: String) {
        if let raw = UserDefaults.standard.string(forKey: key) {
            let parts = raw.split(separator: ",")
            if parts.count == 2,
               let x = Double(String(parts[0]).trimmingCharacters(in: .whitespaces)),
               let y = Double(String(parts[1]).trimmingCharacters(in: .whitespaces)) {
                pad.center = CGPoint(x: x, y: y)
            }
        }
        clampPad(pad)
    }

    /// Pads must stay inside the tappable area: in landscape the physical left
    /// edge sits under the notch / rounded corner, so a pad parked at 16pt is
    /// half hidden and hard to hit. Keep clear of the window's safe area, and
    /// never drop below `minimum` (the insets are zero on a non-notched screen
    /// or before the view joins a window).
    private var padInsets: UIEdgeInsets {
        let minimum: CGFloat = 12
        let safe = window?.safeAreaInsets ?? .zero
        return UIEdgeInsets(top: max(safe.top, minimum),
                            left: max(safe.left, minimum),
                            bottom: max(safe.bottom, minimum),
                            right: max(safe.right, minimum))
    }

    private func clampPad(_ pad: UIView) {
        clampControl(pad)
    }

    private func savePadPosition(_ pad: UIView) {
        let key = pad === leftPad ? Self.leftPadKey : Self.rightPadKey
        UserDefaults.standard.set("\(Int(pad.center.x)),\(Int(pad.center.y))", forKey: key)
    }

    // MARK: Floating controls (joystick / keys / keyboard button)

    /// 显示/隐藏偏好设置里的悬浮控件；隐藏时把还按着的键抬起来。
    private func updateControlVisibility() {
        // 总开关关闭：虚拟控件（含方案里的鼠标键）全部让位，恢复改动前的旧版
        // 固定左右键按钮（触屏/触控板都显示；触控板模式的一指滑动只移光标，
        // 必须有地方按鼠标键）。
        let hideVirtual = controlsEditing || !virtualControlsEnabled
        let legacyPads = !virtualControlsEnabled
        leftPad.isHidden = !legacyPads
        rightPad.isHidden = !legacyPads
        joystick?.isHidden = !showVirtualJoystick || hideVirtual
        for button in keyButtons { button.isHidden = !showVirtualKeys || hideVirtual }
        keyboardFloat.isHidden = !showKeyboardFloatButton
        lookFloat.isHidden = !showLookFloatButton
        if !legacyPads { releasePads() }
        if !showVirtualJoystick || hideVirtual { joystick?.releaseAll() }
        if !showVirtualKeys || hideVirtual { for button in keyButtons { button.releaseIfHeld() } }
    }

    private func makeJoystick(mapping: JoystickMapping) -> VirtualJoystickView {
        let stick = VirtualJoystickView(frame: .zero)
        stick.mapping = mapping
        stick.onKey = { [weak self] keysym, down in
            self?.onKey?(keysym, down)
        }
        addSubview(stick)
        return stick
    }

    /// 按当前启用的方案重建虚拟摇杆/虚拟按键（先释放旧控件上按着的键）。
    private func applyVirtualProfile() {
        let profile = virtualProfile ?? VirtualControlProfile.makeDefault()
        joystick?.releaseAll()
        joystick?.removeFromSuperview()
        joystick = nil
        for button in keyButtons {
            button.releaseIfHeld()
            button.removeFromSuperview()
        }
        keyButtons = []

        if let item = profile.joystick {
            joystick = makeJoystick(mapping: item.mapping)
        }
        for item in profile.buttons {
            let button = VirtualKeyButton(item: item)
            button.onPress = { [weak self] item in
                self?.virtualButtonPressed(item)
            }
            button.onRelease = { [weak self] item in
                self?.virtualButtonReleased(item)
            }
            addSubview(button)
            keyButtons.append(button)
        }
        appliedVirtualProfile = profile
        controlsPositioned = false
        updateControlVisibility()
        setNeedsLayout()
    }

    private func makeKeyboardFloat() -> KeyboardFloatButton {
        let button = KeyboardFloatButton()
        button.onTap = { [weak self] in
            // 自己在视图里 toggle 并聚焦隐藏输入框：不再依赖 SwiftUI 的
            // updateUIView 往返（sheet 弹出/收起时 body 不刷新会让按键失灵），
            // 也不依赖 view 自己的 becomeFirstResponder。
            _ = self?.toggleSoftwareKeyboard()
        }
        button.onDragEnded = { button in
            UserDefaults.standard.set("\(Int(button.center.x)),\(Int(button.center.y))",
                                      forKey: FramebufferView.keyFloatKey)
        }
        addSubview(button)
        return button
    }

    private func makeLookFloat() -> LookFloatButton {
        let button = LookFloatButton()
        button.isOn = lookOnDrag
        button.onTap = { [weak self] in
            self?.onLookButtonToggle?()
        }
        button.onDragEnded = { button in
            UserDefaults.standard.set("\(Int(button.center.x)),\(Int(button.center.y))",
                                      forKey: FramebufferView.lookFloatKey)
        }
        addSubview(button)
        return button
    }

    private func positionFloatingControlsIfNeeded() {
        guard bounds.width > 0, bounds.height > 0 else { return }
        let insets = padInsets
        let sizeChanged = bounds.size != lastControlLayoutSize
        if !controlsPositioned || sizeChanged {
            controlsPositioned = true
            lastControlLayoutSize = bounds.size
            let profile = appliedVirtualProfile ?? VirtualControlProfile.makeDefault()
            let shortSide = min(bounds.width, bounds.height)

            // 键盘悬浮钮：默认底部居中。
            let kSize = KeyboardFloatButton.size
            keyboardFloat.bounds = CGRect(x: 0, y: 0, width: kSize, height: kSize)
            keyboardFloat.center = CGPoint(
                x: bounds.midX,
                y: bounds.height - insets.bottom - 12 - kSize / 2)
            restoreControlPosition(keyboardFloat, key: Self.keyFloatKey)

            // 滑动控视角按钮：默认叠在键盘悬浮钮正上方，底部居中。
            let lSize = LookFloatButton.size
            lookFloat.bounds = CGRect(x: 0, y: 0, width: lSize, height: lSize)
            lookFloat.center = CGPoint(
                x: bounds.midX,
                y: bounds.height - insets.bottom - 12 - kSize - 8 - lSize / 2)
            restoreControlPosition(lookFloat, key: Self.lookFloatKey)

            // 虚拟摇杆：按方案里的归一化中心与尺寸摆放。
            if let item = profile.joystick, let stick = joystick {
                let side = max(EditorMetrics.minJoystickSide,
                               min(CGFloat(item.size) * shortSide, shortSide * 0.5))
                stick.bounds = CGRect(x: 0, y: 0, width: side, height: side)
                stick.center = CGPoint(x: CGFloat(item.x) * bounds.width,
                                       y: CGFloat(item.y) * bounds.height)
                stick.mapping = item.mapping
            }

            // 虚拟按键：按方案里的归一化中心与尺寸摆放（顺序与方案一致）。
            for (index, button) in keyButtons.enumerated() where index < profile.buttons.count {
                let item = profile.buttons[index]
                // 方形/圆形用 size（等比），矩形分别用 width/height；两者走同一
                // 套最小/最大夹取，编辑器和运行时因此一致。
                let size = EditorMetrics.buttonSize(item, bounds.size)
                button.bounds = CGRect(x: 0, y: 0, width: size.width, height: size.height)
                button.center = CGPoint(x: CGFloat(item.x) * bounds.width,
                                        y: CGFloat(item.y) * bounds.height)
                button.apply(item: item)
            }
        }
        if let stick = joystick { clampControl(stick) }
        clampControl(keyboardFloat)
        clampControl(lookFloat)
        for button in keyButtons { clampControl(button) }
    }

    private func restoreControlPosition(_ control: UIView, key: String) {
        if let raw = UserDefaults.standard.string(forKey: key) {
            let parts = raw.split(separator: ",")
            if parts.count == 2,
               let x = Double(String(parts[0]).trimmingCharacters(in: .whitespaces)),
               let y = Double(String(parts[1]).trimmingCharacters(in: .whitespaces)) {
                control.center = CGPoint(x: x, y: y)
            }
        }
        clampControl(control)
    }

    private func clampControl(_ control: UIView) {
        let halfX = control.bounds.width / 2
        let halfY = control.bounds.height / 2
        let insets = padInsets
        guard bounds.width > halfX * 2, bounds.height > halfY * 2 else { return }
        let minX = insets.left + halfX
        let maxX = max(minX, bounds.width - insets.right - halfX)
        let minY = insets.top + halfY
        let maxY = max(minY, bounds.height - insets.bottom - halfY)
        control.center = CGPoint(
            x: min(max(control.center.x, minX), maxX),
            y: min(max(control.center.y, minY), maxY))
    }

    // MARK: Hardware keyboard

    // MARK: 外接鼠标 / 触控板直通（GameController）

    private func setupPointerBridge() {
        pointerBridge.onMove = { [weak self] dx, dy in
            DispatchQueue.main.async { self?.hardwareMouseMoved(dx: dx, dy: dy) }
        }
        pointerBridge.onButton = { [weak self] button, down in
            DispatchQueue.main.async { self?.hardwareMouseButton(button, down: down) }
        }
        pointerBridge.onScroll = { [weak self] dx, dy in
            DispatchQueue.main.async { self?.hardwareMouseScroll(dx: dx, dy: dy) }
        }
        pointerBridge.onPointerAttachedChanged = { [weak self] _ in
            DispatchQueue.main.async { self?.refreshHardwarePointerState() }
        }
        pointerBridge.onKeyboardChanged = { [weak self] attached in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.onHardwareKeyboardChanged?(attached)
                if attached {
                    self.refreshHardwareTextEntry()
                } else {
                    // 外接键盘断开：释放所有按键并退出文本中继，按键交还画面视图。
                    self.releaseHardwareInputs()
                    if self.keyboardProxy.isFirstResponder {
                        self.keyboardProxy.resignFirstResponder()
                    }
                }
            }
        }
        pointerBridge.start()
        refreshHardwarePointerState()
    }

    private func refreshHardwarePointerState() {
        let active = hardwarePointerEnabled && pointerBridge.hasMouse
        guard active != hardwarePointerActive else { return }
        hardwarePointerActive = active
        if !active { releaseHardwareButtons() }
        updatePointerInteraction()
        updateCursorLayer()
    }

    /// 隐藏系统指针（iPadOS 15+）：画面里只显示我们自己绘制/被控端合入的光标。
    private func updatePointerInteraction() {
        let want = hardwarePointerActive
        if want, pointerInteraction == nil {
            let interaction = UIPointerInteraction(delegate: self)
            addInteraction(interaction)
            pointerInteraction = interaction
        } else if !want, let interaction = pointerInteraction {
            removeInteraction(interaction)
            pointerInteraction = nil
        }
    }

    private func releaseHardwareButtons() {
        let buttons = hardwareButtonsDown
        hardwareButtonsDown.removeAll()
        for button in buttons {
            hardwareMouseButton(button, down: false)
        }
    }

    /// 硬件按键按下：去重后记录，便于断连/切后台时按相反顺序释放。
    private func pressHardwareKey(_ keysym: UInt32) {
        guard !downHardwareKeys.contains(keysym) else { return }
        downHardwareKeys.append(keysym)
        onKey?(keysym, true)
    }

    private func releaseHardwareKey(_ keysym: UInt32) {
        if let index = downHardwareKeys.firstIndex(of: keysym) {
            downHardwareKeys.remove(at: index)
        }
        onKey?(keysym, false)
    }

    /// 释放所有已按下的硬件按键/鼠标按钮（外接设备断开、App 切后台、视图移除时）。
    private func releaseHardwareInputs() {
        for keysym in downHardwareKeys.reversed() {
            onKey?(keysym, false)
        }
        downHardwareKeys.removeAll()
        releaseHardwareButtons()
    }

    /// 鼠标移动：按视图点 → 画面像素换算成整数步进（余数留到下一次），
    /// 更新本地光标，并经相对通道发给被控端（VNC 没有相对通道时发绝对移动）。
    private func hardwareMouseMoved(dx: Double, dy: Double) {
        guard hardwarePointerEnabled else { return }
        // 悬停位置可用时，指针位置由 handleHover 的绝对坐标决定，不叠加相对
        // 位移（否则每移动一次会走两份距离）。
        guard !hoverPointerCapable else { return }
        ensureCursorPoint()
        guard imageRect.width > 0, imageRect.height > 0,
              mapper.framebufferWidth > 0, mapper.framebufferHeight > 0,
              let current = cursorPoint else { return }
        let sensitivity = CGFloat(min(max(pointerSensitivity, 0.3), 3.0))
        // 指针加速：移动越快倍率越高（1.0×–1.8×），模拟桌面鼠标手感；关掉后固定灵敏度。
        let speed = hypot(CGFloat(dx), CGFloat(dy))
        let acceleration = pointerAccelerationEnabled ? 1.0 + min(1.5, speed / 40.0) * 0.8 : 1.0
        let gain = sensitivity * acceleration
        let exactX = CGFloat(dx) * gain * CGFloat(mapper.framebufferWidth) / imageRect.width + cursorRemainder.x
        let exactY = CGFloat(dy) * gain * CGFloat(mapper.framebufferHeight) / imageRect.height + cursorRemainder.y
        let stepX = Int(exactX.rounded(.towardZero))
        let stepY = Int(exactY.rounded(.towardZero))
        cursorRemainder = CGPoint(x: exactX - CGFloat(stepX), y: exactY - CGFloat(stepY))
        guard stepX != 0 || stepY != 0 else { return }
        let point = (x: min(max(current.x + stepX, 0), mapper.framebufferWidth - 1),
                     y: min(max(current.y + stepY, 0), mapper.framebufferHeight - 1))
        cursorPoint = point
        updateCursorLayer()
        if let onRelativeMove = onRelativeMove {
            onRelativeMove(Double(stepX), Double(stepY))
        } else {
            sendPointer(button: pointerState.mask, at: point)
        }
    }

    private func hardwareMouseButton(_ button: PointerInputController.Button, down: Bool) {
        ensureCursorPoint()
        guard let point = cursorPoint else { return }
        let raw: UInt8
        switch button {
        case .left: raw = InputMapper.Button.left.rawValue
        case .right: raw = InputMapper.Button.right.rawValue
        case .middle: raw = InputMapper.Button.middle.rawValue
        }
        if down {
            hardwareButtonsDown.insert(button)
            pointerState.press(raw, x: point.x, y: point.y)
        } else {
            hardwareButtonsDown.remove(button)
            pointerState.release(raw, x: point.x, y: point.y)
        }
        sendPointer(button: pointerState.mask, at: point)
    }

    private func hardwareMouseScroll(dx: Double, dy: Double) {
        guard hardwarePointerEnabled else { return }
        ensureCursorPoint()
        guard let point = cursorPoint else { return }
        let vertical = invertWheelScroll ? -dy : dy
        guard abs(vertical) >= 0.01 else { return }
        // GameController 的滚动量通常每个滚轮刻度约 ±1。
        let clicks = max(1, min(5, Int(abs(vertical).rounded())))
        let button = vertical > 0 ? InputMapper.Button.wheelDown : InputMapper.Button.wheelUp
        for _ in 0..<clicks {
            click(button: button.rawValue, at: point)
        }
    }

    /// 悬停指针的绝对位置（外接鼠标或触控板移动指针时持续触发）。
    /// 直接发绝对坐标：光标停在指针所在处，不会因为画面缩放、鼠标加速或
    /// 屏幕边缘钳制而逐步漂移——点击落在哪，主机光标准在哪。
    @objc private func handleHover(_ recognizer: UIHoverGestureRecognizer) {
        guard hardwarePointerEnabled else { return }
        switch recognizer.state {
        case .began, .changed:
            hoverPointerCapable = true
            let location = recognizer.location(in: self)
            // 悬浮控件（虚拟键、鼠标键、菜单等）上方的指针不移动远程光标。
            guard !isOverFloatingControl(location) else { return }
            guard let point = framebufferPoint(for: location) else { return }
            if let current = cursorPoint, current.x == point.x, current.y == point.y { return }
            cursorPoint = point
            cursorRemainder = .zero
            updateCursorLayer()
            sendPointer(button: pointerState.mask, at: point)
        default:
            break
        }
    }

    /// 一个视图坐标点是否落在悬浮控件上（沿 hit-test 结果向上找标记协议）。
    private func isOverFloatingControl(_ location: CGPoint) -> Bool {
        guard let hit = hitTest(location, with: nil), hit !== self else { return false }
        var view: UIView? = hit
        while let current = view {
            if current is FloatingControlView { return true }
            if current === self { return false }
            view = current.superview
        }
        return false
    }

    /// 被控端回报的真实光标位置（FT_CURSOR，stream 像素）：对齐本地锚点，
    /// 相对位移与边界钳制累计的误差在这里被纠正。
    func syncCursorFromHost(x: Int, y: Int) {
        guard mapper.framebufferWidth > 0, mapper.framebufferHeight > 0 else { return }
        let point = (x: min(max(x, 0), mapper.framebufferWidth - 1),
                     y: min(max(y, 0), mapper.framebufferHeight - 1))
        if let current = cursorPoint, current.x == point.x, current.y == point.y { return }
        cursorPoint = point
        cursorRemainder = .zero
        updateCursorLayer()
    }

    // MARK: 硬件直通显示（AVSampleBufferDisplayLayer）

    private func applyVideoDisplayMode() {
        imageLayer.isHidden = hardwareVideoDisplay
        let showVideo = hardwareVideoDisplay && hasVideo
        videoLayer.isHidden = !showVideo
        placeholderLayer.isHidden = showVideo || framebufferImage != nil
    }

    /// 在连接的解码队列上调用：编码帧直接交给显示层（零拷贝、主线程不参与）。
    /// 首帧到来后主线程切到直通显示并隐藏 CGImage 层。
    func enqueueEncodedVideo(_ annexB: Data, isKeyframe: Bool, codec: UInt16) {
        guard hardwareVideoDisplay else { return }
        videoLayer.enqueue(annexB: annexB, isKeyframe: isKeyframe, codec: codec)
        videoStateLock.lock()
        let first = !_hasVideo
        videoStateLock.unlock()
        guard first else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.videoStateLock.lock()
            let already = self._hasVideo
            self._hasVideo = true
            self.videoStateLock.unlock()
            if !already {
                self.applyVideoDisplayMode()
                self.updateImageRect()
            }
        }
    }

    /// 断开/重连时清掉直通显示状态，回到占位画面。
    func resetVideoLayer() {
        videoStateLock.lock()
        _hasVideo = false
        videoStateLock.unlock()
        videoLayer.reset()
        applyVideoDisplayMode()
        updateImageRect()
    }

    // MARK: 隐藏输入框里的硬件按键直通

    /// 这些按键不走文本输入通道（否则方向键会被 UITextField 吞掉），直接按 keysym 发。
    func shouldForwardHardwareKey(_ key: UIKey) -> Bool {
        guard InputMapper.keysym(for: key,
                                 characters: key.characters,
                                 charactersIgnoringModifiers: key.charactersIgnoringModifiers) != nil else {
            return false
        }
        // ⌘ 组合键（⌘C/⌘V/⌘A/⌘Z…）是快捷键，不是文本输入：直接按 keysym 发给远端。
        if key.modifierFlags.contains(.command) { return true }
        if key.characters.isEmpty { return true }
        for scalar in key.characters.unicodeScalars {
            if scalar.value >= 0xF700 && scalar.value <= 0xF8FF { return true }
            if scalar.value < 0x20 || scalar.value == 0x7F { return true }
        }
        return false
    }

    func forwardHardwarePresses(_ presses: Set<UIPress>, began: Bool) {
        for press in presses {
            guard let key = press.key else { continue }
            guard let keysym = InputMapper.keysym(
                for: key,
                characters: key.characters,
                charactersIgnoringModifiers: key.charactersIgnoringModifiers) else {
                continue
            }
            let modifiers = InputMapper.modifierKeysyms(for: key.modifierFlags)
            if began {
                for modifier in modifiers { pressHardwareKey(modifier) }
                pressHardwareKey(keysym)
            } else {
                releaseHardwareKey(keysym)
                for modifier in modifiers.reversed() { releaseHardwareKey(modifier) }
            }
        }
    }

    /// True while the system keyboard is up.
    var isSoftwareKeyboardVisible: Bool {
        return keyboardProxy.isFirstResponder && !hardwareTextEntryActive
    }

    /// 外接键盘连接且软键盘未显示时，把隐藏输入框以「硬件文本中继」方式聚焦：
    /// 不解除硬件键盘抑制、不弹软键盘，只借它让 iPadOS 输入法处理硬件键盘按键
    /// （拼音候选、中文/全角文本经 handleCommittedText 到远端；箭头/修饰键仍由
    /// KeyRelayTextField 直接按 keysym 转发）。仅当画面视图当前持有焦点时才接管，
    /// 不会从设置面板的其它输入框抢焦点。
    private func refreshHardwareTextEntry() {
        guard window != nil else { return }
        let mustRelay = pointerBridge.hardwareKeyboardAttached && !isSoftwareKeyboardVisible
        if mustRelay {
            guard !keyboardProxy.isFirstResponder, isFirstResponder, !hardwareTextEntryActive else { return }
            keyboardProxy.text = nil
            keyboardProxy.forcesSoftwareKeyboard = false
            hardwareTextEntryActive = keyboardProxy.becomeFirstResponder()
            if !hardwareTextEntryActive { _ = becomeFirstResponder() }
        } else if hardwareTextEntryActive, !isSoftwareKeyboardVisible {
            hardwareTextEntryActive = false
            keyboardProxy.resignFirstResponder()
        }
    }

    /// 切换输入焦点（键盘按钮 / 菜单里的键盘按钮都走这里）：
    /// 没弹出就聚焦隐藏输入框（软键盘 + 外接键盘都会开始转发按键），
    /// 已弹出就收起。返回切换后是否处于「已聚焦」状态。
    @discardableResult
    func toggleSoftwareKeyboard() -> Bool {
        if isSoftwareKeyboardVisible {
            keyboardProxy.resignFirstResponder()
            return false
        }
        if hardwareTextEntryActive || keyboardProxy.isFirstResponder {
            // 外接键盘文本中继已聚焦（系统没弹软键盘），或已聚焦但软键盘未出现：
            // 解除抑制并刷新输入视图，让输入法键盘出来，而不是把焦点收掉。
            hardwareTextEntryActive = false
            keyboardProxy.forcesSoftwareKeyboard = true
            KeyboardForcer.forceSoftwareKeyboard()
            keyboardProxy.reloadInputViews()
            onKeyboardVisibilityChanged?(true)
            return true
        }
        guard window != nil else { return false }
        if focusKeyboardProxy() { return true }
        // 刚收起弹层/切页时窗口可能尚未就绪，稍后再试一次。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            guard let self = self, self.window != nil, !self.keyboardProxy.isFirstResponder else { return }
            _ = self.focusKeyboardProxy()
        }
        return false
    }

    @discardableResult
    private func focusKeyboardProxy() -> Bool {
        guard window != nil else { return false }
        keyboardProxy.text = nil
        keyboardProxy.forcesSoftwareKeyboard = true
        hardwareTextEntryActive = false
        // 外接键盘连接时 iPadOS 会抑制软键盘；先解除抑制再聚焦。
        KeyboardForcer.forceSoftwareKeyboard()
        let ok = keyboardProxy.becomeFirstResponder()
        if ok {
            KeyboardForcer.forceSoftwareKeyboard()
            onKeyboardVisibilityChanged?(true)
        }
        return ok
    }

    /// Show or hide the software keyboard. Idempotent on purpose: the SwiftUI
    /// wrapper calls it on body passes, and a toggle there would flip twice.
    func setSoftwareKeyboardVisible(_ visible: Bool) {
        guard isSoftwareKeyboardVisible != visible else { return }
        if visible {
            _ = focusKeyboardProxy()
        } else {
            hardwareTextEntryActive = false
            keyboardProxy.resignFirstResponder()
        }
    }

    /// Send one keystroke: press then release, because RFB has no other form and
    /// the host needs the release or the key repeats forever.
    private func send(keysym: UInt32) {
        onKey?(keysym, true)
        onKey?(keysym, false)
    }

    /// Send a typed string as keystrokes. A multi-scalar grapheme (an emoji, for
    /// instance) yields more than one keysym, which is the best RFB can do: the
    /// protocol has no text-input channel.
    private func send(text: String) {
        for scalar in text.unicodeScalars {
            guard let stroke = InputMapper.keystroke(forCharacter: scalar) else { continue }
            if stroke.shift {
                // The host has no modifier-state channel: Shift is a real key
                // press bracketing the character, or an upper-case letter
                // arrives as a lower-case one. See `InputMapper.keystroke`.
                onKey?(InputMapper.Keysym.shiftLeft, true)
                send(keysym: stroke.keysym)
                onKey?(InputMapper.Keysym.shiftLeft, false)
            } else {
                send(keysym: stroke.keysym)
            }
        }
    }

    /// 上屏文本路由：纯可打印 ASCII 仍按物理键（keysym）逐字符发送，保持英文
    /// 输入、快捷键与 PC 端输入法的原有行为；其余文本（中文、全角标点、emoji
    /// 等）优先走主机的文本注入通道（QDSK FT_TEXT），不支持时退回 keysym。
    private func handleCommittedText(_ text: String) {
        guard !text.isEmpty else { return }
        let printableASCII = text.unicodeScalars.allSatisfy { scalar in
            scalar.isASCII && scalar.value >= 0x20 && scalar.value != 0x7F
        }
        if !printableASCII, onText?(text) == true {
            return
        }
        send(text: text)
    }

    /// 物理按键上无法映射成 keysym 的可打印文本（输入法组合键、emoji 等）：
    /// 过滤控制字符与 U+F700–U+F8FF 私有区功能键，返回可上屏的文本。
    private func printableText(for key: UIKey) -> String? {
        let text = key.characters
        guard !text.isEmpty else { return nil }
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            let value = scalar.value
            if value < 0x20 || value == 0x7F { continue }
            if value >= 0xF700 && value <= 0xF8FF { continue }
            scalars.append(scalar)
        }
        return scalars.isEmpty ? nil : String(scalars)
    }

    /// `.editingChanged` 入口：本地文本变了就尝试取「已上屏」文本（组词中的
    /// marked text 不算）。
    @objc private func keyboardTextChanged(_ field: UITextField) {
        pullCommittedText(from: field)
    }

    /// 若输入框没有正在组词且有文本，取走它、清空输入框并发给远端。
    private func pullCommittedText(from field: UITextField) {
        guard field.markedTextRange == nil else { return }
        let committed = field.text ?? ""
        guard !committed.isEmpty else { return }
        field.text = ""
        handleCommittedText(committed)
    }

    override var canBecomeFirstResponder: Bool { return true }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        // Hardware key events only reach us while we are first responder. The
        // SwiftUI wrapper asks for this when a connection becomes active.
        // Not while the software keyboard owns focus: stealing it back would
        // dismiss the keyboard the user just asked for.
        if window != nil {
            if !isSoftwareKeyboardVisible {
                _ = becomeFirstResponder()
                refreshHardwareTextEntry()
            }
        } else {
            releaseHardwareInputs()
            hardwareTextEntryActive = false
        }
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var handled = false
        for press in presses {
            guard let key = press.key else { continue }
            guard let keysym = InputMapper.keysym(
                for: key,
                characters: key.characters,
                charactersIgnoringModifiers: key.charactersIgnoringModifiers) else {
                if let text = printableText(for: key) {
                    handled = true
                    handleCommittedText(text)
                }
                continue
            }
            handled = true
            // Modifiers are synthesised around the main key so a server sees
            // shift/ctrl/alt held for exactly the duration of the keystroke.
            // RFB has no "modifier state" channel; each KeyEvent is a press or
            // release of a physical keysym.
            let modifiers = InputMapper.modifierKeysyms(for: key.modifierFlags)
            for modifier in modifiers {
                pressHardwareKey(modifier)
            }
            pressHardwareKey(keysym)
        }
        if !handled {
            super.pressesBegan(presses, with: event)
        }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var handled = false
        for press in presses {
            guard let key = press.key else { continue }
            guard let keysym = InputMapper.keysym(
                for: key,
                characters: key.characters,
                charactersIgnoringModifiers: key.charactersIgnoringModifiers) else {
                continue
            }
            handled = true
            releaseHardwareKey(keysym)
            // Release modifiers in reverse order so nested combinations unwind
            // the way they were pressed.
            let modifiers = InputMapper.modifierKeysyms(for: key.modifierFlags)
            for modifier in modifiers.reversed() {
                releaseHardwareKey(modifier)
            }
        }
        if !handled {
            super.pressesEnded(presses, with: event)
        }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        // A cancelled press will never get its ended callback, so release here.
        // Without this, a hardware-keyboard disconnection leaves keys stuck down
        // on the remote side.
        for press in presses {
            guard let key = press.key else { continue }
            guard let keysym = InputMapper.keysym(
                for: key,
                characters: key.characters,
                charactersIgnoringModifiers: key.charactersIgnoringModifiers) else {
                continue
            }
            releaseHardwareKey(keysym)
        }
        for keysym in downHardwareKeys.reversed() {
            onKey?(keysym, false)
        }
        downHardwareKeys.removeAll()
        super.pressesCancelled(presses, with: event)
    }
}

// MARK: - Software keyboard relay

/// The hidden field relays edits as keystrokes rather than text characters:
/// every committed change is pulled out and the field is cleared right away, so
/// it never accumulates content. That matters because a populated field brings
/// auto-correction and predictive text with it, and both would silently rewrite
/// what reaches the host. Marked text (输入法组词中的拼音) stays local until the
/// user picks a candidate; then it is routed by `handleCommittedText`.
extension FramebufferView: UITextFieldDelegate {

    func textField(_ textField: UITextField,
                   shouldChangeCharactersIn range: NSRange,
                   replacementString string: String) -> Bool {
        // 输入法组词阶段（marked text）让 UIKit 自己管理本地文本（拼音显示、
        // 候选、组词内退格），一个字都不发远端；真正上屏后由 .editingChanged /
        // 这里的异步兜底拉取并路由。返回 true 让 UIKit 把文本写进输入框。
        if textField.markedTextRange != nil {
            return true
        }
        // 兜底：某些替换路径（自动更正、候选上屏）在本次 change 之前已触发过
        // editingChanged，这里在变更落定后再拉一次。pullCommittedText 同步清空
        // 输入框，不会重复发送。
        DispatchQueue.main.async { [weak self, weak textField] in
            guard let self = self, let field = textField else { return }
            self.pullCommittedText(from: field)
        }
        return true
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        send(keysym: InputMapper.Keysym.return)
        return false
    }

    func textFieldDidBeginEditing(_ textField: UITextField) {
        if let relay = textField as? KeyRelayTextField, !relay.forcesSoftwareKeyboard {
            // 外接键盘文本中继：没有软键盘，不报告「键盘已弹出」。
            return
        }
        onKeyboardVisibilityChanged?(true)
    }

    /// 候选上屏 / 组词状态变化的兜底入口：组词中忽略，真正上屏即取走发送。
    func textFieldDidChangeSelection(_ textField: UITextField) {
        pullCommittedText(from: textField)
    }

    func textFieldDidEndEditing(_ textField: UITextField) {
        let forced = (textField as? KeyRelayTextField)?.forcesSoftwareKeyboard ?? true
        hardwareTextEntryActive = false
        if forced {
            onKeyboardVisibilityChanged?(false)
        }
        // Hand the hardware-keyboard path its first responder back; while the
        // field owned it, `pressesBegan` never reached this view.
        _ = becomeFirstResponder()
        // 软键盘收起后若仍接着外接键盘，重新进入硬件文本中继。
        DispatchQueue.main.async { [weak self] in self?.refreshHardwareTextEntry() }
    }
}

// MARK: - Software keyboard field

/// The hidden field `FramebufferView` uses to raise the system keyboard.
///
/// It is a subclass for exactly one reason: `deleteBackward()`. The field never
/// accumulates text (the delegate refuses every edit), so by the time the user
/// taps delete it is empty -- and UIKit does not route a delete on an empty field
/// through `shouldChangeCharactersIn`, because there is no character to remove.
/// Overriding the `UIKeyInput` method catches the key press regardless of the
/// field's contents. `super` is deliberately not called: the field is a relay,
/// never a text store.
final class KeyRelayTextField: UITextField {

    /// Fired once per delete-key press.
    var onDeleteBackward: (() -> Void)?
    /// true：聚焦时强制弹出软件键盘（画面/菜单的键盘按钮）；
    /// false：作为外接键盘的文本中继（不强制软键盘，文字交给系统输入法处理）。
    var forcesSoftwareKeyboard = true
    /// 宿主视图：方向键/功能键/修饰键在这里被截下来直接按 keysym 发给远端，
    /// 可打印字符仍走文本输入（输入法、外接键盘字符都走 delegate）。
    weak var host: FramebufferView?

    override func deleteBackward() {
        // 输入法组词中（有 marked text）：只删本地拼音，绝不发远端退格。
        if markedTextRange != nil {
            super.deleteBackward()
            return
        }
        if !(text ?? "").isEmpty {
            text = ""
            return
        }
        onDeleteBackward?()
    }

    /// 隐藏输入框不响应本地编辑命令：⌘C/⌘V/⌘A/⌘Z 等快捷键经 presses 转发到远端。
    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        let localEditing: Set<String> = ["copy:", "cut:", "paste:", "select:", "selectAll:", "delete:"]
        if localEditing.contains(NSStringFromSelector(action)) { return false }
        return super.canPerformAction(action, withSender: sender)
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        routePresses(presses, began: true, event: event)
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        routePresses(presses, began: false, event: event)
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        routePresses(presses, began: false, event: event)
    }

    private func routePresses(_ presses: Set<UIPress>, began: Bool, event: UIPressesEvent?) {
        guard let host = host else {
            if began { super.pressesBegan(presses, with: event) } else { super.pressesEnded(presses, with: event) }
            return
        }
        var forwarded = Set<UIPress>()
        for press in presses {
            guard let key = press.key, host.shouldForwardHardwareKey(key) else { continue }
            forwarded.insert(press)
        }
        guard !forwarded.isEmpty else {
            if began { super.pressesBegan(presses, with: event) } else { super.pressesEnded(presses, with: event) }
            return
        }
        if began {
            host.forwardHardwarePresses(forwarded, began: true)
        } else {
            host.forwardHardwarePresses(forwarded, began: false)
        }
        let rest = presses.subtracting(forwarded)
        if !rest.isEmpty {
            if began { super.pressesBegan(rest, with: event) } else { super.pressesEnded(rest, with: event) }
        }
    }
}

// MARK: - Gesture arbitration

extension FramebufferView: UIGestureRecognizerDelegate {

    /// 悬浮控件（左右键、虚拟摇杆、虚拟按键、键盘悬浮钮）各自处理触摸：落在
    /// 它们上的触摸不能再变成光标拖动或点击画面。
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldReceive touch: UITouch) -> Bool {
        // Walk up from the hit-tested view: a touch landing on a subview of a
        // floating control (icon, label, joystick knob…) must be rejected too.
        var candidate = touch.view
        while let view = candidate {
            if view is FloatingControlView { return false }
            candidate = view.superview
        }
        return true
    }

    /// In trackpad mode the press-and-drag and the swipe have to compose: one
    /// owns the button, the other owns the motion. Everywhere else the default
    /// exclusivity is exactly what is wanted.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        if gestureRecognizer is UIHoverGestureRecognizer || other is UIHoverGestureRecognizer {
            return true
        }
        guard touchpadMode else { return false }
        let pair: [UIGestureRecognizer] = [gestureRecognizer, other]
        let hasLongPress = pair.contains { $0 is UILongPressGestureRecognizer }
        let hasPan = pair.contains { $0 is UIPanGestureRecognizer }
        return hasLongPress && hasPan
    }
}

// MARK: - Button pads

/// A small translucent control that presses and holds one mouse button.
///
/// Dragging it repositions it instead of holding the button: the pad is a piece
/// of furniture, and a drag that fired clicks on the way across the screen would
/// be unusable. Whichever path ends the touch, the release is sent — a lost
/// release leaves the host stuck with the button down.
final class MouseButtonPad: UIView, FloatingControlView {

    static let idleAlpha: CGFloat = 0.4
    static let pressedAlpha: CGFloat = 0.8

    let button: UInt8
    /// Called on touch-down; the counterpart `onRelease` always follows unless
    /// the pad went away in between (`releaseIfHeld` covers that).
    var onPress: ((UInt8) -> Void)?
    var onRelease: ((UInt8) -> Void)?
    /// Called once per repositioning, so the caller can persist it.
    var onDragEnded: ((MouseButtonPad) -> Void)?

    private let titleLabel = UILabel()
    private var held = false
    private var dragging = false
    private var touchStart: CGPoint = .zero
    private var centerStart: CGPoint = .zero
    /// Travel, in points, before a touch becomes a reposition.
    private let dragSlop: CGFloat = 8
    /// 按住多久才真正发送按下：给「按住拖动调整位置」留出取消窗口，
    /// 手指在窗口内滑动把按钮拖走就不会误触发一次点击。
    static let holdDelay: TimeInterval = 0.22
    private var touchActive = false
    private var holdWork: DispatchWorkItem?

    init(button: UInt8, title: String) {
        self.button = button
        super.init(frame: .zero)
        // Translucent on purpose: the desktop underneath has to stay readable.
        backgroundColor = UIColor.white.withAlphaComponent(0.2)
        layer.cornerRadius = 12
        layer.borderWidth = 1
        layer.borderColor = UIColor.white.withAlphaComponent(0.6).cgColor
        alpha = Self.idleAlpha
        isMultipleTouchEnabled = false

        titleLabel.text = title
        titleLabel.textColor = UIColor.white
        titleLabel.font = .systemFont(ofSize: 20, weight: .medium)
        titleLabel.textAlignment = .center
        titleLabel.isUserInteractionEnabled = false
        addSubview(titleLabel)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        titleLabel.frame = bounds
    }

    /// Send the release if a button is still held. Called when the connection
    /// drops, the app backgrounds, or the view leaves the screen.
    func releaseIfHeld() {
        cancelHold()
        touchActive = false
        let wasHeld = held
        held = false
        dragging = false
        alpha = Self.idleAlpha
        if wasHeld {
            onRelease?(button)
        }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = touches.first else { return }
        held = false
        dragging = false
        touchActive = true
        alpha = Self.pressedAlpha
        touchStart = touch.location(in: superview)
        centerStart = center
        scheduleHold()
    }

    private func scheduleHold() {
        cancelHold()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            guard self.touchActive, !self.dragging, !self.held else { return }
            self.held = true
            self.onPress?(self.button)
        }
        holdWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.holdDelay, execute: work)
    }

    private func cancelHold() {
        holdWork?.cancel()
        holdWork = nil
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = touches.first, let parent = superview else { return }
        let location = touch.location(in: parent)
        if !dragging {
            let dx = location.x - touchStart.x
            let dy = location.y - touchStart.y
            guard (dx * dx + dy * dy).squareRoot() > dragSlop else { return }
            dragging = true
            // 拖动开始：取消待发的按下；若已经按住，先抬起再移动，别让宿主
            // 看到按钮在整个拖动过程中一直被按着。
            cancelHold()
            if held {
                held = false
                onRelease?(button)
            }
        }
        alpha = Self.pressedAlpha
        let half = bounds.width / 2
        let margin: CGFloat = 4
        center = CGPoint(
            x: min(max(centerStart.x + (location.x - touchStart.x),
                       half + margin),
                   max(half + margin, parent.bounds.width - half - margin)),
            y: min(max(centerStart.y + (location.y - touchStart.y),
                       half + margin),
                   max(half + margin, parent.bounds.height - half - margin)))
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        finish()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        finish()
    }

    private func finish() {
        cancelHold()
        touchActive = false
        if held {
            held = false
            onRelease?(button)
        } else if !dragging {
            // 没等到长按阈值就松手：按一次轻点处理——立刻按下再抬起，
            // 这样点按按钮依然是即时的点击，拖动按钮则完全不会触发按下。
            onPress?(button)
            onRelease?(button)
        }
        alpha = Self.idleAlpha
        if dragging {
            dragging = false
            onDragEnded?(self)
        }
    }
}

// MARK: - Hardware pointer interaction

extension FramebufferView: UIPointerInteractionDelegate {

    func pointerInteraction(_ interaction: UIPointerInteraction,
                            regionFor request: UIPointerRegionRequest,
                            defaultRegion: UIPointerRegion) -> UIPointerRegion? {
        return UIPointerRegion(rect: bounds, identifier: nil)
    }

    func pointerInteraction(_ interaction: UIPointerInteraction,
                            styleFor region: UIPointerRegion) -> UIPointerStyle? {
        // 隐藏系统指针：画面里的光标由我们自己绘制（或无光标同步时的被控端合入）。
        return UIPointerStyle.hidden()
    }
}
