//
//  VirtualControls.swift
//  XLinkRemote
//
//  画面上的悬浮触控控件：虚拟摇杆（按角度分四个扇区，映射 WASD 或方向键）、
//  虚拟按键（由「虚拟按键方案」决定数量/位置/大小/映射键），以及一键调起/收起
//  键盘的半透明悬浮按钮。左右键按钮（MouseButtonPad）在 FramebufferView.swift 里，
//  与这里共用 FloatingControlView 标记协议。
//
//  这些控件都是独立 UIView，各自处理触摸：
//  - 摇杆按住拖动：摇杆本体进入哪个扇区就按哪个方向键，扇区会稍稍亮起，松手释放；
//  - 虚拟按键按下发送键按下、松开发送抬起；一个按键一个 UIView，可以同时按住多个；
//    位置与大小由当前启用的「虚拟按键方案」决定（在设置里编辑，运行时不拖动）；
//  - 键盘悬浮钮轻点 = 切换系统键盘，拖动 = 调位置；
//  - FramebufferView 的手势识别器通过 FloatingControlView 排除落在控件上的触摸，
//    所以操作控件不会同时移动远端光标。
//

import UIKit

/// 标记协议：画面上的悬浮控件。FramebufferView 的手势识别器不接收落在它们上的触摸。
protocol FloatingControlView: AnyObject {}

// MARK: - 虚拟摇杆

/// 虚拟摇杆：按角度均分四部分（上/右/下/左），按住拖动时按所在扇区发送对应键。
final class VirtualJoystickView: UIView, FloatingControlView {

    static let size: CGFloat = 168
    static let knobSize: CGFloat = 60
    /// 距离中心超过半径的这个比例才触发方向，避免轻微抖动误触。
    private static let deadZoneRatio: CGFloat = 0.35

    /// 映射方案：WASD 或方向键。可在方案里修改。
    var mapping: JoystickMapping = .wasd {
        didSet {
            guard mapping != oldValue else { return }
            updateSectorLabels()
            refreshHighlight()
        }
    }

    /// 方向键回调（keysym, down）。FramebufferView → ContentView 的 onKey 路由到当前连接。
    var onKey: ((UInt32, Bool) -> Void)?

    private enum Sector: Int, CaseIterable {
        case up, right, down, left
    }

    private let ringLayer = CAShapeLayer()
    private let baseLayer = CAShapeLayer()
    private let sectorLayer = CAShapeLayer()
    private let knob = UIView()
    private var sectorLabels: [Sector: UILabel] = [:]

    private var activeSector: Sector?
    private var heldKey: UInt32?
    private var knobOffset: CGPoint = .zero
    private weak var trackedTouch: UITouch?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isMultipleTouchEnabled = false

        baseLayer.fillColor = UIColor.white.withAlphaComponent(0.10).cgColor
        layer.addSublayer(baseLayer)

        sectorLayer.fillColor = UIColor.white.withAlphaComponent(0.30).cgColor
        sectorLayer.strokeColor = UIColor.white.withAlphaComponent(0.55).cgColor
        sectorLayer.lineWidth = 1
        sectorLayer.opacity = 0
        layer.addSublayer(sectorLayer)

        ringLayer.fillColor = UIColor.clear.cgColor
        ringLayer.strokeColor = UIColor.white.withAlphaComponent(0.50).cgColor
        ringLayer.lineWidth = 1
        layer.addSublayer(ringLayer)

        knob.backgroundColor = UIColor.white.withAlphaComponent(0.38)
        knob.layer.cornerRadius = Self.knobSize / 2
        knob.layer.borderWidth = 1
        knob.layer.borderColor = UIColor.white.withAlphaComponent(0.9).cgColor
        knob.isUserInteractionEnabled = false
        addSubview(knob)

        for sector in Sector.allCases {
            let label = UILabel()
            label.textColor = UIColor.white.withAlphaComponent(0.8)
            label.font = .systemFont(ofSize: 13, weight: .semibold)
            label.textAlignment = .center
            label.isUserInteractionEnabled = false
            addSubview(label)
            sectorLabels[sector] = label
        }
        updateSectorLabels()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let side = min(bounds.width, bounds.height)
        let circle = CGRect(
            x: (bounds.width - side) / 2,
            y: (bounds.height - side) / 2,
            width: side,
            height: side)
        baseLayer.frame = bounds
        baseLayer.path = UIBezierPath(ovalIn: circle).cgPath
        ringLayer.frame = bounds
        ringLayer.path = UIBezierPath(ovalIn: circle.insetBy(dx: 0.75, dy: 0.75)).cgPath
        sectorLayer.frame = bounds

        knob.bounds = CGRect(x: 0, y: 0, width: Self.knobSize, height: Self.knobSize)
        knob.center = CGPoint(x: bounds.midX + knobOffset.x, y: bounds.midY + knobOffset.y)

        let radius = side / 2
        for (sector, label) in sectorLabels {
            let direction = unitVector(for: sector)
            let reach = radius * 0.68
            label.sizeToFit()
            label.center = CGPoint(
                x: bounds.midX + direction.x * reach,
                y: bounds.midY + direction.y * reach)
        }
        refreshHighlight()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { releaseAll() }
    }

    /// 结束触摸、失去窗口或被隐藏时释放按住的键，并把摇杆回中、去掉高亮。
    func releaseAll() {
        if let key = heldKey {
            heldKey = nil
            onKey?(key, false)
        }
        activeSector = nil
        trackedTouch = nil
        knobOffset = .zero
        refreshHighlight()
        setNeedsLayout()
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard trackedTouch == nil, let touch = touches.first else { return }
        trackedTouch = touch
        update(touch: touch)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = touches.first, touch === trackedTouch else { return }
        update(touch: touch)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = touches.first, touch === trackedTouch else { return }
        releaseAll()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = touches.first, touch === trackedTouch else { return }
        releaseAll()
    }

    // MARK: 几何

    private func unitVector(for sector: Sector) -> CGPoint {
        switch sector {
        case .up: return CGPoint(x: 0, y: -1)
        case .right: return CGPoint(x: 1, y: 0)
        case .down: return CGPoint(x: 0, y: 1)
        case .left: return CGPoint(x: -1, y: 0)
        }
    }

    private func keysym(for sector: Sector) -> UInt32 {
        let keys = mapping.keys
        switch sector {
        case .up: return keys.up
        case .right: return keys.right
        case .down: return keys.down
        case .left: return keys.left
        }
    }

    private func updateSectorLabels() {
        let keys = mapping.keys
        func text(_ keysym: UInt32, fallback: String) -> String {
            let known = VirtualKeyCatalog.title(for: keysym)
            return known == String(format: "0x%X", keysym) ? fallback : known
        }
        sectorLabels[.up]?.text = text(keys.up, fallback: "↑")
        sectorLabels[.down]?.text = text(keys.down, fallback: "↓")
        sectorLabels[.left]?.text = text(keys.left, fallback: "←")
        sectorLabels[.right]?.text = text(keys.right, fallback: "→")
    }

    /// 角度均分：以中心为原点，右/下/左/上各占 90°（边界线为两条对角线）。
    private func sector(for offset: CGPoint, radius: CGFloat) -> Sector? {
        let distance = (offset.x * offset.x + offset.y * offset.y).squareRoot()
        guard distance >= radius * Self.deadZoneRatio else { return nil }
        let angle = atan2(offset.y, offset.x)
        let eighth = CGFloat.pi / 4
        if angle >= -eighth && angle < eighth { return .right }
        if angle >= eighth && angle < 3 * eighth { return .down }
        if angle < -eighth && angle >= -3 * eighth { return .up }
        return .left
    }

    private func update(touch: UITouch) {
        let location = touch.location(in: self)
        let dx = location.x - bounds.midX
        let dy = location.y - bounds.midY
        let radius = max(1, min(bounds.width, bounds.height) / 2)
        let maxRadius = max(1, radius - Self.knobSize / 2 - 4)
        let distance = (dx * dx + dy * dy).squareRoot()
        let scale = distance > maxRadius ? maxRadius / distance : 1
        knobOffset = CGPoint(x: dx * scale, y: dy * scale)
        knob.center = CGPoint(x: bounds.midX + knobOffset.x, y: bounds.midY + knobOffset.y)

        let wanted = sector(for: CGPoint(x: dx, y: dy), radius: radius)
        guard wanted != activeSector else { return }

        if let key = heldKey {
            heldKey = nil
            onKey?(key, false)
        }
        activeSector = wanted
        if let wanted = wanted {
            let key = keysym(for: wanted)
            heldKey = key
            onKey?(key, true)
        }
        refreshHighlight()
    }

    private func refreshHighlight() {
        guard let active = activeSector, bounds.width > 0 else {
            sectorLayer.opacity = 0
            sectorLayer.path = nil
            for (sector, label) in sectorLabels {
                label.textColor = UIColor.white.withAlphaComponent(0.8)
                _ = sector
            }
            return
        }
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let r = min(bounds.width, bounds.height) / 2 - 1.5
        let eighth = CGFloat.pi / 4
        let start: CGFloat
        let end: CGFloat
        switch active {
        case .right:
            start = -eighth; end = eighth
        case .down:
            start = eighth; end = 3 * eighth
        case .left:
            start = 3 * eighth; end = 5 * eighth
        case .up:
            start = -3 * eighth; end = -eighth
        }
        let path = UIBezierPath()
        path.move(to: center)
        path.addArc(withCenter: center, radius: r, startAngle: start, endAngle: end, clockwise: true)
        path.close()
        sectorLayer.path = path.cgPath
        sectorLayer.opacity = 1
        for (sector, label) in sectorLabels {
            label.textColor = sector == active
                ? UIColor.white
                : UIColor.white.withAlphaComponent(0.8)
        }
    }
}

// MARK: - 虚拟按键

/// 可按住、可长按的虚拟按键：按下发键按下，松开发键抬起。
/// 位置、大小、映射键来自「虚拟按键方案」；参数在设置里的布局编辑界面调整，
/// 运行时按钮本身不拖动（避免与按下发键冲突）。
/// 映射可以是单个键盘按键、组合键（依次按下、反序抬起）或鼠标按键；外形支持
/// 方形圆角、圆形、矩形（圆角）。鼠标与组合键的分发在 FramebufferView 里做，
/// 这里只负责视觉与触摸状态。
final class VirtualKeyButton: UIView, FloatingControlView {

    static let size: CGFloat = 56

    let itemID: UUID
    private(set) var item: VirtualButtonItem
    var title: String { return item.title }
    var onPress: ((VirtualButtonItem) -> Void)?
    var onRelease: ((VirtualButtonItem) -> Void)?

    private let titleLabel = UILabel()
    private var held = false
    private static let idleAlpha: CGFloat = 0.38
    private static let pressedAlpha: CGFloat = 0.8

    init(item: VirtualButtonItem) {
        self.itemID = item.id
        self.item = item
        super.init(frame: .zero)
        backgroundColor = UIColor.white.withAlphaComponent(0.2)
        layer.borderWidth = 1
        layer.borderColor = UIColor.white.withAlphaComponent(0.6).cgColor
        alpha = Self.idleAlpha
        isMultipleTouchEnabled = false
        titleLabel.textColor = UIColor.white
        titleLabel.textAlignment = .center
        titleLabel.adjustsFontSizeToFitWidth = true
        titleLabel.minimumScaleFactor = 0.35
        titleLabel.isUserInteractionEnabled = false
        addSubview(titleLabel)
        refresh()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// 方案编辑后（换键/形状/大小）更新按钮显示。连接期间一般不变，但保持同步。
    func apply(item: VirtualButtonItem) {
        self.item = item
        refresh()
    }

    private func refresh() {
        titleLabel.text = item.title
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let minSide = min(bounds.width, bounds.height)
        switch item.shape {
        case .square:
            layer.cornerRadius = bounds.width * 0.26
        case .circle:
            layer.cornerRadius = minSide / 2
        case .rectangle:
            layer.cornerRadius = minSide * 0.22
        }
        let count = titleLabel.text?.count ?? 0
        let fontSize: CGFloat
        if count >= 6 {
            fontSize = max(9, minSide * 0.17)
        } else if count >= 4 {
            fontSize = max(10, minSide * 0.21)
        } else if count >= 3 {
            fontSize = max(11, minSide * 0.25)
        } else {
            fontSize = max(13, minSide * 0.32)
        }
        titleLabel.font = .systemFont(ofSize: fontSize, weight: .semibold)
        titleLabel.frame = bounds.insetBy(dx: 3, dy: 3)
    }

    /// 连接断开/页面离开时把还按着的键抬起来。
    func releaseIfHeld() {
        let wasHeld = held
        held = false
        alpha = Self.idleAlpha
        if wasHeld { onRelease?(item) }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard !held else { return }
        held = true
        alpha = Self.pressedAlpha
        onPress?(item)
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
            alpha = Self.idleAlpha
            onRelease?(item)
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

// MARK: - 滑动控视角悬浮按钮

/// 可拖动的小半透明按钮：轻点开关「滑动控视角」，拖动调整位置。
/// 开启时按钮底色点亮（蓝色），关闭时恢复半透明黑底，一眼能看出当前状态。
final class LookFloatButton: UIView, FloatingControlView {

    static let size: CGFloat = 44
    var onTap: (() -> Void)?
    var onDragEnded: ((LookFloatButton) -> Void)?

    /// 与 `FramebufferView.lookOnDrag` 同步：true 时发送的是相对位移（转视角）。
    var isOn: Bool = false {
        didSet {
            guard isOn != oldValue else { return }
            updateAppearance()
        }
    }

    private let iconView = UIImageView(image: UIImage(systemName: "viewfinder"))
    private var dragging = false
    private var touchStart: CGPoint = .zero
    private var centerStart: CGPoint = .zero
    private let dragSlop: CGFloat = 8
    private static let idleAlpha: CGFloat = 0.55
    private static let pressedAlpha: CGFloat = 0.85

    init() {
        super.init(frame: CGRect(x: 0, y: 0, width: Self.size, height: Self.size))
        layer.cornerRadius = Self.size / 2
        layer.borderWidth = 0.5
        alpha = Self.idleAlpha
        isMultipleTouchEnabled = false
        iconView.tintColor = UIColor.white
        iconView.contentMode = .center
        iconView.isUserInteractionEnabled = false
        addSubview(iconView)
        updateAppearance()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func updateAppearance() {
        if isOn {
            backgroundColor = UIColor.systemBlue.withAlphaComponent(0.72)
            layer.borderColor = UIColor.white.withAlphaComponent(0.9).cgColor
            layer.borderWidth = 1
        } else {
            backgroundColor = UIColor.black.withAlphaComponent(0.35)
            layer.borderColor = UIColor.white.withAlphaComponent(0.55).cgColor
            layer.borderWidth = 0.5
        }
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
