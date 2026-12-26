//
//  VirtualControls.swift
//  XLinkRemote
//
//  画面上的悬浮触控控件：虚拟摇杆（映射 WASD）、虚拟按键（Tab/Esc/F/E/回车/空格），
//  以及一键调起/收起键盘的半透明悬浮按钮。左右键按钮（MouseButtonPad）在
//  FramebufferView.swift 里，与这里共用 FloatingControlView 标记协议。
//
//  这些控件都是独立 UIView，各自处理触摸：
//  - 摇杆按住拖动产生方向键（斜向可同时按两个键），松手全部释放；
//  - 虚拟按键按下发送键按下、松开发送抬起；拖动超过 8pt 变成「移动按钮位置」，
//    不会误发按键；一个按键一个 UIView，所以可以同时按住多个；
//  - 键盘悬浮钮轻点 = 切换系统键盘，拖动 = 调位置；
//  - FramebufferView 的手势识别器通过 FloatingControlView 排除落在控件上的触摸，
//    所以操作控件不会同时移动远端光标。
//

import UIKit

/// 标记协议：画面上的悬浮控件。FramebufferView 的手势识别器不接收落在它们上的触摸。
protocol FloatingControlView: AnyObject {}

// MARK: - 虚拟摇杆

/// 虚拟摇杆：按住/拖动，按方向发送 WASD 键。斜向支持两键同按。
final class VirtualJoystickView: UIView, FloatingControlView {

    static let size: CGFloat = 140
    static let knobSize: CGFloat = 56

    /// 方向键回调（keysym, down）。FramebufferView → ContentView 的 onKey 路由到当前连接。
    var onKey: ((UInt32, Bool) -> Void)?

    private let knob = UIView()
    private var held: Set<UInt32> = []
    private var knobOffset: CGPoint = .zero

    /// X11 keysym：w/a/s/d（小写即可，QDSK 的映射会转成 VK_W…）。
    private static let keyW: UInt32 = 0x77
    private static let keyA: UInt32 = 0x61
    private static let keyS: UInt32 = 0x73
    private static let keyD: UInt32 = 0x64

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = UIColor.white.withAlphaComponent(0.10)
        layer.cornerRadius = Self.size / 2
        layer.borderWidth = 1
        layer.borderColor = UIColor.white.withAlphaComponent(0.45).cgColor
        alpha = 0.65
        isMultipleTouchEnabled = false
        knob.backgroundColor = UIColor.white.withAlphaComponent(0.35)
        knob.layer.cornerRadius = Self.knobSize / 2
        knob.layer.borderWidth = 1
        knob.layer.borderColor = UIColor.white.withAlphaComponent(0.85).cgColor
        knob.isUserInteractionEnabled = false
        addSubview(knob)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        knob.bounds = CGRect(x: 0, y: 0, width: Self.knobSize, height: Self.knobSize)
        knob.center = CGPoint(x: bounds.midX + knobOffset.x, y: bounds.midY + knobOffset.y)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { releaseAll() }
    }

    /// 结束触摸、失去窗口或被隐藏时释放所有按住的键，并把摇杆回中。
    func releaseAll() {
        knobOffset = .zero
        setNeedsLayout()
        for key in held { onKey?(key, false) }
        held.removeAll()
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = touches.first else { return }
        update(touch: touch)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = touches.first else { return }
        update(touch: touch)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        releaseAll()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        releaseAll()
    }

    private func update(touch: UITouch) {
        let location = touch.location(in: self)
        let dx = location.x - bounds.midX
        let dy = location.y - bounds.midY
        let maxRadius = max(1, bounds.width / 2 - Self.knobSize / 2 - 4)
        let distance = (dx * dx + dy * dy).squareRoot()
        let scale = distance > maxRadius ? maxRadius / distance : 1
        knobOffset = CGPoint(x: dx * scale, y: dy * scale)
        knob.center = CGPoint(x: bounds.midX + knobOffset.x, y: bounds.midY + knobOffset.y)

        let u = knobOffset.x / maxRadius
        let v = knobOffset.y / maxRadius
        let dead: CGFloat = 0.35
        var wanted: Set<UInt32> = []
        if u > dead { wanted.insert(Self.keyD) }
        if u < -dead { wanted.insert(Self.keyA) }
        if v > dead { wanted.insert(Self.keyS) }
        if v < -dead { wanted.insert(Self.keyW) }
        for key in held.subtracting(wanted) { onKey?(key, false) }
        for key in wanted.subtracting(held) { onKey?(key, true) }
        held = wanted
    }
}

// MARK: - 虚拟按键

/// 一个虚拟按键的定义。id 用于把拖动后的位置记进 UserDefaults。
struct VirtualKeySpec {
    let id: String
    let title: String
    let keysym: UInt32
}

/// 可拖动、可长按的虚拟按键：按下发键按下，松开发键抬起；拖动超过 8pt 则变成
/// 移动按钮位置（不会误发按键）。一个按键一个 UIView，这样不同按键可以同时按住。
final class VirtualKeyButton: UIView, FloatingControlView {

    static let size: CGFloat = 56

    /// 默认的六个键（2 列 × 3 行，顺序即布局顺序：0 行左上、1 行右上、2 行左中…）。
    static let specs: [VirtualKeySpec] = [
        VirtualKeySpec(id: "tab", title: "Tab", keysym: InputMapper.Keysym.tab),
        VirtualKeySpec(id: "esc", title: "Esc", keysym: InputMapper.Keysym.escape),
        VirtualKeySpec(id: "f", title: "F", keysym: 0x66),
        VirtualKeySpec(id: "e", title: "E", keysym: 0x65),
        VirtualKeySpec(id: "enter", title: "回车", keysym: InputMapper.Keysym.return),
        VirtualKeySpec(id: "space", title: "空格", keysym: 0x20)
    ]

    let spec: VirtualKeySpec
    var positionKey: String { return "xlink.keyBtn.\(spec.id)Center" }
    var onPress: ((UInt32) -> Void)?
    var onRelease: ((UInt32) -> Void)?
    var onDragEnded: ((VirtualKeyButton) -> Void)?

    private let titleLabel = UILabel()
    private var held = false
    private var dragging = false
    private var touchStart: CGPoint = .zero
    private var centerStart: CGPoint = .zero
    private let dragSlop: CGFloat = 8
    private static let idleAlpha: CGFloat = 0.38
    private static let pressedAlpha: CGFloat = 0.8

    init(spec: VirtualKeySpec) {
        self.spec = spec
        super.init(frame: .zero)
        backgroundColor = UIColor.white.withAlphaComponent(0.2)
        layer.cornerRadius = Self.size * 0.26
        layer.borderWidth = 1
        layer.borderColor = UIColor.white.withAlphaComponent(0.6).cgColor
        alpha = Self.idleAlpha
        isMultipleTouchEnabled = false
        titleLabel.text = spec.title
        titleLabel.textColor = UIColor.white
        titleLabel.font = .systemFont(ofSize: spec.title.count >= 3 ? 14 : 18, weight: .semibold)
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

    /// 连接断开/页面离开时把还按着的键抬起来。
    func releaseIfHeld() {
        let wasHeld = held
        held = false
        dragging = false
        alpha = Self.idleAlpha
        if wasHeld { onRelease?(spec.keysym) }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = touches.first else { return }
        held = true
        dragging = false
        alpha = Self.pressedAlpha
        touchStart = touch.location(in: superview)
        centerStart = center
        onPress?(spec.keysym)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = touches.first, let parent = superview else { return }
        let location = touch.location(in: parent)
        if !dragging {
            let dx = location.x - touchStart.x
            let dy = location.y - touchStart.y
            guard (dx * dx + dy * dy).squareRoot() > dragSlop else { return }
            dragging = true
            // 拖动是「搬家」不是「按住」：先把已按下的键抬起来。
            if held {
                held = false
                onRelease?(spec.keysym)
            }
        }
        alpha = Self.pressedAlpha
        let half = bounds.width / 2
        let margin: CGFloat = 4
        center = CGPoint(
            x: min(max(centerStart.x + (location.x - touchStart.x), half + margin),
                   max(half + margin, parent.bounds.width - half - margin)),
            y: min(max(centerStart.y + (location.y - touchStart.y), half + margin),
                   max(half + margin, parent.bounds.height - half - margin)))
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        finish()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        finish()
    }

    private func finish() {
        if held {
            held = false
            onRelease?(spec.keysym)
        }
        alpha = Self.idleAlpha
        if dragging {
            dragging = false
            onDragEnded?(self)
        }
    }
}

// MARK: - 键盘悬浮按钮

/// 可拖动的小半透明按钮：轻点切换系统键盘，拖动调整位置。
final class KeyboardFloatButton: UIView, FloatingControlView {

    static let size: CGFloat = 44
    var onTap: (() -> Void)?
    var onDragEnded: ((KeyboardFloatButton) -> Void)?

    private let iconView = UIImageView(image: UIImage(systemName: "keyboard"))
    private var dragging = false
    private var touchStart: CGPoint = .zero
    private var centerStart: CGPoint = .zero
    private let dragSlop: CGFloat = 8
    private static let idleAlpha: CGFloat = 0.55
    private static let pressedAlpha: CGFloat = 0.85

    init() {
        super.init(frame: CGRect(x: 0, y: 0, width: Self.size, height: Self.size))
        backgroundColor = UIColor.black.withAlphaComponent(0.35)
        layer.cornerRadius = Self.size / 2
        layer.borderWidth = 0.5
        layer.borderColor = UIColor.white.withAlphaComponent(0.55).cgColor
        alpha = Self.idleAlpha
        isMultipleTouchEnabled = false
        iconView.tintColor = UIColor.white
        iconView.contentMode = .center
        iconView.isUserInteractionEnabled = false
        addSubview(iconView)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        iconView.frame = bounds
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = touches.first else { return }
        dragging = false
        touchStart = touch.location(in: superview)
        centerStart = center
        alpha = Self.pressedAlpha
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = touches.first, let parent = superview else { return }
        let location = touch.location(in: parent)
        if !dragging {
            let dx = location.x - touchStart.x
            let dy = location.y - touchStart.y
            guard (dx * dx + dy * dy).squareRoot() > dragSlop else { return }
            dragging = true
        }
        let half = bounds.width / 2
        let margin: CGFloat = 4
        center = CGPoint(
            x: min(max(centerStart.x + (location.x - touchStart.x), half + margin),
                   max(half + margin, parent.bounds.width - half - margin)),
            y: min(max(centerStart.y + (location.y - touchStart.y), half + margin),
                   max(half + margin, parent.bounds.height - half - margin)))
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        alpha = Self.idleAlpha
        if dragging {
            dragging = false
            onDragEnded?(self)
        } else {
            onTap?()
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        dragging = false
        alpha = Self.idleAlpha
    }
}
