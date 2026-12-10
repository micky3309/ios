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
    /// Fired when the iOS software keyboard shows or hides. The SwiftUI side
    /// keeps a flag of its own so the keyboard button can reflect the real
    /// state, including when the system hides the keyboard on its own.
    var onKeyboardVisibilityChanged: ((Bool) -> Void)?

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

    /// Relay for the software keyboard: an invisible one-point text field that
    /// can become first responder and raise the system keyboard.
    ///
    /// Making the framebuffer itself `UIKeyInput` would pop the keyboard the
    /// moment it becomes first responder at launch, which a remote desktop
    /// should never do unasked. The field is first responder only while the
    /// keyboard is up; the framebuffer keeps the hardware-keyboard path the
    /// rest of the time.
    private let keyboardProxy = UITextField()

    // MARK: Input state

    private var pointerState = PointerState()
    private var mapper = InputMapper()
    /// True when the settings ask for a two-finger tap to mean right click.
    var twoFingerTapIsRightClick = true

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
        addSubview(keyboardProxy)
        observeKeyboardFrame()
    }

    deinit {
        if let observer = keyboardFrameObserver {
            NotificationCenter.default.removeObserver(observer)
        }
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
            placeholderLayer.frame = bounds
            placeholderLayer.isHidden = framebufferImage != nil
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
        let drawWidth = (contentSize.width * scale).rounded(.down)
        let drawHeight = (contentSize.height * scale).rounded(.down)
        let originX = (available.midX - drawWidth / 2).rounded(.down)
        let originY = (available.midY - drawHeight / 2).rounded(.down)

        imageRect = CGRect(x: originX, y: originY, width: drawWidth, height: drawHeight)
        imageLayer.frame = imageRect
        placeholderLayer.frame = available
        placeholderLayer.isHidden = framebufferImage != nil

        // Touch coordinates are stream pixels, and the stream is what the bitmap
        // holds, so the mapper follows the bitmap rather than the announced size.
        mapper.framebufferWidth = Int(contentSize.width)
        mapper.framebufferHeight = Int(contentSize.height)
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

    /// True while the system keyboard is up.
    var isSoftwareKeyboardVisible: Bool { return keyboardProxy.isFirstResponder }

    /// Show or hide the software keyboard. Idempotent on purpose: the SwiftUI
    /// wrapper calls it on body passes, and a toggle there would flip twice.
    func setSoftwareKeyboardVisible(_ visible: Bool) {
        guard isSoftwareKeyboardVisible != visible else { return }
        if visible {
            keyboardProxy.text = nil
            keyboardProxy.becomeFirstResponder()
        } else {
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
            let symbol = InputMapper.keysym(forCharacter: scalar)
            if symbol != 0 {
                send(keysym: symbol)
            }
        }
    }

    override var canBecomeFirstResponder: Bool { return true }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        // Hardware key events only reach us while we are first responder. The
        // SwiftUI wrapper asks for this when a connection becomes active.
        // Not while the software keyboard owns focus: stealing it back would
        // dismiss the keyboard the user just asked for.
        if window != nil, !isSoftwareKeyboardVisible {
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

// MARK: - Software keyboard relay

/// The hidden field relays edits as keystrokes rather than text characters:
/// every callback translates to keysyms and then refuses the edit, so the field
/// never accumulates content. That matters because a populated field brings
/// auto-correction and predictive text with it, and both would silently rewrite
/// what reaches the host.
extension FramebufferView: UITextFieldDelegate {

    func textField(_ textField: UITextField,
                   shouldChangeCharactersIn range: NSRange,
                   replacementString string: String) -> Bool {
        if string.isEmpty {
            // An empty replacement is the delete key.
            send(keysym: InputMapper.Keysym.backSpace)
        } else {
            send(text: string)
        }
        return false
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        send(keysym: InputMapper.Keysym.return)
        return false
    }

    func textFieldDidBeginEditing(_ textField: UITextField) {
        onKeyboardVisibilityChanged?(true)
    }

    func textFieldDidEndEditing(_ textField: UITextField) {
        onKeyboardVisibilityChanged?(false)
        // Hand the hardware-keyboard path its first responder back; while the
        // field owned it, `pressesBegan` never reached this view.
        _ = becomeFirstResponder()
    }
}
