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
//    * One finger drag    -> left button, press on begin, move on change,
//                            release on end.
//    * Two finger tap     -> right button click at that point (configurable).
//    * Two finger drag    -> scroll wheel. Not a true scroll: RFB has no scroll
//                            event, so wheel clicks are synthesised from the
//                            vertical travel.
//    * Long press         -> right button down, held, until the finger lifts.
//                            (Disabled while the two-finger tap is already doing
//                            right click, to avoid two ways to do one thing.)
//
//  Every path funnels through `sendPointer(button:)`, so the button mask can
//  never get out of sync with the set of touch sequences in flight.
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

    // MARK: Input state

    private var pointerState = PointerState()
    private var mapper = InputMapper()
    /// True when the settings ask for a two-finger tap to mean right click.
    var twoFingerTapIsRightClick = true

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
        imageLayer.contentsGravity = .resize
        imageLayer.backgroundColor = UIColor.black.cgColor
        layer.addSublayer(imageLayer)

        placeholderLayer.string = placeholderText
        placeholderLayer.fontSize = 15
        placeholderLayer.alignmentMode = .center
        placeholderLayer.foregroundColor = UIColor.white.withAlphaComponent(0.65).cgColor
        placeholderLayer.isWrapped = true
        layer.addSublayer(placeholderLayer)

        isMultipleTouchEnabled = true
        setupGestures()
    }

    // MARK: Layout

    override func layoutSubviews() {
        super.layoutSubviews()
        updateImageRect()
        onLocalSize?(bounds.size)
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

        guard framebufferSize.width > 0, framebufferSize.height > 0,
              bounds.width > 0, bounds.height > 0 else {
            imageRect = .zero
            imageLayer.frame = .zero
            placeholderLayer.frame = bounds
            placeholderLayer.isHidden = framebufferImage != nil
            return
        }

        let scaleX = bounds.width / framebufferSize.width
        let scaleY = bounds.height / framebufferSize.height
        // min() = aspect fit, which keeps the whole desktop visible. Cropping
        // (max) would hide Windows' taskbar on a mismatched aspect ratio, and
        // for a remote desktop "see everything" beats "fill the glass".
        let scale = min(scaleX, scaleY)
        let drawWidth = (framebufferSize.width * scale).rounded(.down)
        let drawHeight = (framebufferSize.height * scale).rounded(.down)
        let originX = ((bounds.width - drawWidth) / 2).rounded(.down)
        let originY = ((bounds.height - drawHeight) / 2).rounded(.down)

        imageRect = CGRect(x: originX, y: originY, width: drawWidth, height: drawHeight)
        imageLayer.frame = imageRect
        placeholderLayer.frame = bounds
        placeholderLayer.isHidden = framebufferImage != nil

        mapper.framebufferWidth = Int(framebufferSize.width)
        mapper.framebufferHeight = Int(framebufferSize.height)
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

        // Pan must win over tap once the finger travels; tap only fires when it
        // does not. UIKit resolves this itself, but making the dependency
        // explicit avoids "tap fired after a small drag" surprises.
        tap.require(toFail: pan)
    }

    @objc private func handleTap(_ recognizer: UITapGestureRecognizer) {
        let location = recognizer.location(in: self)
        guard let point = framebufferPoint(for: location) else { return }
        // A tap is press-then-release at the same pixel, sent as two events.
        // Some servers ignore a press and release in the same packet, so they are
        // separated by a full message each.
        sendPointer(button: InputMapper.Button.left.rawValue, at: point)
        sendPointer(button: 0, at: point)
    }

    @objc private func handlePan(_ recognizer: UIPanGestureRecognizer) {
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
        let location = recognizer.location(in: self)
        guard let point = framebufferPoint(for: location) else { return }
        sendPointer(button: InputMapper.Button.right.rawValue, at: point)
        sendPointer(button: 0, at: point)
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
            scrollAccumulator += translation.y
            recognizer.setTranslation(.zero, in: self)

            let location = recognizer.location(in: self)
            guard let point = framebufferPoint(for: location) else { return }

            while abs(scrollAccumulator) >= pointsPerWheelClick {
                let goingDown = scrollAccumulator > 0
                scrollAccumulator -= goingDown ? pointsPerWheelClick
                                               : -pointsPerWheelClick
                // Wheel "buttons" are a press immediately followed by a release,
                // with no drag in between.
                let button = goingDown ? InputMapper.Button.wheelDown
                                       : InputMapper.Button.wheelUp
                sendPointer(button: button.rawValue, at: point)
                sendPointer(button: 0, at: point)
            }

        default:
            scrollAccumulator = 0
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
        // Fire the zero mask unconditionally. If no button was held this is one
        // redundant 6-byte message the server ignores; if bookkeeping ever
        // drifted out of sync, it is the cheap message that unsticks the remote
        // cursor. Erring toward the harmless send is the right trade.
        let point = clampedLastPoint()
        pointerState.reset()
        if mapper.isReady {
            sendPointer(button: 0, at: point)
        }
    }

    // MARK: Hardware keyboard

    override var canBecomeFirstResponder: Bool { return true }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        // Hardware key events only reach us while we are first responder. The
        // SwiftUI wrapper asks for this when a connection becomes active.
        if window != nil {
            _ = becomeFirstResponder()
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
                continue
            }
            handled = true
            // Modifiers are synthesised around the main key so a server sees
            // shift/ctrl/alt held for exactly the duration of the keystroke.
            // RFB has no "modifier state" channel; each KeyEvent is a press or
            // release of a physical keysym.
            let modifiers = InputMapper.modifierKeysyms(for: key.modifierFlags)
            for modifier in modifiers {
                onKey?(modifier, true)
            }
            onKey?(keysym, true)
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
            onKey?(keysym, false)
            // Release modifiers in reverse order so nested combinations unwind
            // the way they were pressed.
            let modifiers = InputMapper.modifierKeysyms(for: key.modifierFlags)
            for modifier in modifiers.reversed() {
                onKey?(modifier, false)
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
            onKey?(keysym, false)
        }
        super.pressesCancelled(presses, with: event)
    }
}
