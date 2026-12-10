//
//  InputMapper.swift
//  XLinkRemote
//
//  Tablet touch and hardware keyboard -> RFB PointerEvent / KeyEvent.
//
//  ============================ COORDINATE SPACE ============================
//  RFB PointerEvent coordinates are in FRAMEBUFFER pixels, i.e. the width/height
//  the server announced in ServerInit -- which for this server is the WHOLE
//  VIRTUAL DESKTOP (SM_CXVIRTUALSCREEN), not one monitor. Measured behaviour
//  noted in the server's own limits doc: the server does not scale or offset
//  what we send.
//
//  Therefore the mapping is: normalised position in the displayed image
//  (0..1 on both axes) multiplied by the framebuffer size. Normalising rather
//  than working in points means the mapping stays correct when the image is
//  letterboxed, zoomed, or the iPad rotates, as long as the caller accounts for
//  the letterbox -- which `FramebufferView` does before calling in here.
//
//  ============================== KEY MAPPING ===============================
//  RFB carries X11 keysyms, not Unicode characters. For printable ASCII the
//  keysym equals the ASCII code, so a-z / A-Z / digits / punctuation map
//  directly. Everything else (arrows, modifiers, function keys, and any
//  non-ASCII character) needs a table.
//
//  Non-ASCII is the hard part: a keysym like 0x0101FFFF exists for Latin-1, and
//  X11 also has Unicode keysyms as `0x01000000 + codepoint`. There is no
//  guarantee a server handles the Unicode form. This mapper sends the X11
//  Unicode keysym for non-ASCII (the only interoperable option) and documents the
//  risk rather than pretending it is certain.
//

import Foundation
import UIKit
import CoreGraphics

// MARK: - Mapper

/// Turns gestures into protocol messages. Stateless apart from the currently
/// held modifier set, because RFB has no notion of "sticky" input.
struct InputMapper {

    /// Framebuffer geometry, refreshed whenever ServerInit or a DesktopSize
    /// pseudo-rect changes it.
    var framebufferWidth: Int
    var framebufferHeight: Int

    /// Modifier keysyms currently held down, sent before and released after the
    /// main key so combinations arrive in the order servers expect.
    private(set) var heldModifiers: Set<UInt32> = []

    init(framebufferWidth: Int = 0, framebufferHeight: Int = 0) {
        self.framebufferWidth = framebufferWidth
        self.framebufferHeight = framebufferHeight
    }

    var isReady: Bool {
        return framebufferWidth > 0 && framebufferHeight > 0
    }

    // MARK: Pointer

    enum Button: UInt8 {
        case left = 1
        case middle = 2
        case right = 4
        // Wheel is not a button in RFB: buttons 4 and 5 are scroll up/down, and
        // each wheel event is a press immediately followed by a release.
        case wheelUp = 8
        case wheelDown = 16
    }

    /// Convert a normalised position (0..1 on both axes, already corrected for
    /// letterboxing by the caller) into framebuffer pixels.
    func framebufferPoint(normalizedX: Double, normalizedY: Double) -> (x: Int, y: Int) {
        guard isReady else { return (0, 0) }
        let clampedX = min(max(normalizedX, 0.0), 1.0)
        let clampedY = min(max(normalizedY, 0.0), 1.0)
        // Multiply by (size - 1) so that normalised 1.0 lands on the last pixel
        // rather than one past it. Sending width (one past the edge) is accepted
        // by lenient servers but is out of spec.
        let x = Int((clampedX * Double(framebufferWidth - 1)).rounded())
        let y = Int((clampedY * Double(framebufferHeight - 1)).rounded())
        return (min(max(x, 0), framebufferWidth - 1),
                min(max(y, 0), framebufferHeight - 1))
    }

    /// Build the button mask from the set of buttons currently pressed.
    static func mask(_ buttons: [Button]) -> UInt8 {
        var value: UInt8 = 0
        for button in buttons {
            value |= button.rawValue
        }
        return value
    }

    // MARK: Keysyms

    /// X11 keysym constants we need by name.
    enum Keysym {
        static let backSpace: UInt32 = 0xFF08
        static let tab: UInt32 = 0xFF09
        static let `return`: UInt32 = 0xFF0D
        static let escape: UInt32 = 0xFF1B
        static let delete: UInt32 = 0xFFFF
        static let home: UInt32 = 0xFF50
        static let left: UInt32 = 0xFF51
        static let up: UInt32 = 0xFF52
        static let right: UInt32 = 0xFF53
        static let down: UInt32 = 0xFF54
        static let pageUp: UInt32 = 0xFF55
        static let pageDown: UInt32 = 0xFF56
        static let end: UInt32 = 0xFF57
        static let insert: UInt32 = 0xFF63
        static let menu: UInt32 = 0xFF67

        static let shiftLeft: UInt32 = 0xFFE1
        static let controlLeft: UInt32 = 0xFFE3
        static let altLeft: UInt32 = 0xFFE9
        static let superLeft: UInt32 = 0xFFEB
        static let capsLock: UInt32 = 0xFFE5

        static let f1: UInt32 = 0xFFBE
        static let f2: UInt32 = 0xFFBF
        static let f3: UInt32 = 0xFFC0
        static let f4: UInt32 = 0xFFC1
        static let f5: UInt32 = 0xFFC2
        static let f6: UInt32 = 0xFFC3
        static let f7: UInt32 = 0xFFC4
        static let f8: UInt32 = 0xFFC5
        static let f9: UInt32 = 0xFFC6
        static let f10: UInt32 = 0xFFC7
        static let f11: UInt32 = 0xFFC8
        static let f12: UInt32 = 0xFFC9
    }

    /// Keysym for a single character typed on the software keyboard.
    ///
    /// Same rules as the hardware path above -- printable ASCII is the character
    /// code, control characters map to their named keysyms, and anything above
    /// 0x7F uses X11's Unicode form -- but there is no `UIKey` to inspect, since
    /// the soft keyboard only hands back text. Returns 0 for characters with no
    /// keysym, which the caller drops.
    static func keysym(forCharacter scalar: Unicode.Scalar) -> UInt32 {
        let value = scalar.value
        if value == 0x09 { return Keysym.tab }
        if value == 0x0A || value == 0x0D { return Keysym.return }
        if value == 0x7F || value == 0x08 { return Keysym.backSpace }
        if value >= 0x20 && value <= 0x7E { return UInt32(value) }
        if value > 0x7F { return 0x01000000 + UInt32(value) }
        return 0
    }

    /// Keysym for a character typed on the software keyboard, plus whether Shift
    /// has to be held to produce that character.
    ///
    /// The software keyboard hands back *text*, never a key: typing "A" or "!"
    /// produces the shifted character with no trace of a Shift key press.
    /// Windows has no separate code for the two cases -- `VK_A` is 0x41 and a
    /// lower-case "a" is that same code with Shift released -- so the modifier
    /// has to be recreated from the character, or every capital letter and every
    /// shifted symbol arrives as the unshifted key ("A" -> "a", "!" -> "1").
    static func keystroke(forCharacter scalar: Unicode.Scalar)
        -> (keysym: UInt32, shift: Bool)? {

        /// Shifted ASCII on a US layout: the character names the key that has to
        /// be pressed with Shift.
        func shifted(_ base: Unicode.Scalar) -> (keysym: UInt32, shift: Bool) {
            return (keysym(forCharacter: base), true)
        }

        switch scalar {
        case "!": return shifted("1")
        case "@": return shifted("2")
        case "#": return shifted("3")
        case "$": return shifted("4")
        case "%": return shifted("5")
        case "^": return shifted("6")
        case "&": return shifted("7")
        case "*": return shifted("8")
        case "(": return shifted("9")
        case ")": return shifted("0")
        case "_": return shifted("-")
        case "+": return shifted("=")
        case "{": return shifted("[")
        case "}": return shifted("]")
        case "|": return shifted("\\")
        case ":": return shifted(";")
        case "\"": return shifted("'")
        case "<": return shifted(",")
        case ">": return shifted(".")
        case "?": return shifted("/")
        case "~": return shifted("`")
        default: break
        }

        // Upper-case ASCII letters are the same virtual key with Shift held.
        if scalar.value >= 0x41 && scalar.value <= 0x5A {
            return (keysym(forCharacter: scalar), true)
        }

        let symbol = keysym(forCharacter: scalar)
        return symbol == 0 ? nil : (symbol, false)
    }

    /// Map a hardware key press to an X11 keysym.
    ///
    /// `characters` is what the key produced given the current modifier state;
    /// `charactersIgnoringModifiers` is what it produces without Shift, which is
    /// how we tell which physical key was pressed for shifted punctuation.
    ///
    /// Returns nil for keys with no sensible RFB representation (media keys,
    /// hardware volume, and the like) so the caller can simply ignore them.
    static func keysym(for key: UIKey, characters: String?,
                       charactersIgnoringModifiers: String?) -> UInt32? {

        // 1. Named keys first: their rawValue strings are stable.
        switch key.keyCode {
        case .keyboardLeftArrow: return Keysym.left
        case .keyboardRightArrow: return Keysym.right
        case .keyboardUpArrow: return Keysym.up
        case .keyboardDownArrow: return Keysym.down
        case .keyboardEscape: return Keysym.escape
        case .keyboardTab: return Keysym.tab
        case .keyboardCapsLock: return Keysym.capsLock
        case .keyboardDeleteOrBackspace:
            // iOS reports Delete as a single "delete" key; VNC clients usually
            // want BackSpace for it, and Delete-forward is rare on iPad without
            // a hardware Fn key.
            return Keysym.backSpace
        case .keyboardHome: return Keysym.home
        case .keyboardEnd: return Keysym.end
        case .keyboardPageUp: return Keysym.pageUp
        case .keyboardPageDown: return Keysym.pageDown
        case .keyboardInsert: return Keysym.insert
        case .keyboardPrintScreen: return nil
        default: break
        }

        // Some named keys are only distinguishable by their characters.
        if let ignoring = charactersIgnoringModifiers {
            if ignoring == "\r" || ignoring == "\n" { return Keysym.return }
            if ignoring == "\t" { return Keysym.tab }
            if ignoring == "\u{1B}" { return Keysym.escape }
            if ignoring == "\u{7F}" || ignoring == "\u{08}" { return Keysym.backSpace }
        }

        // Function keys arrive as characters in the Unicode private-use area on
        // iPadOS; map the common range explicitly instead of guessing.
        if let ignoring = charactersIgnoringModifiers,
           let first = ignoring.unicodeScalars.first,
           ignoring.unicodeScalars.count == 1,
           let f = functionKeyKeysym(scalar: first.value) {
            return f
        }

        // 2. Printable characters.
        let text = characters ?? charactersIgnoringModifiers
        guard let text = text, !text.isEmpty else { return nil }
        guard let scalar = text.unicodeScalars.first else { return nil }
        let value = scalar.value

        if value >= 0x20 && value <= 0x7E {
            // Printable ASCII: the keysym IS the character code, and this covers
            // letters both cases, digits, and punctuation including the shifted
            // forms -- `characters` already reflects what the user typed.
            return UInt32(value)
        }
        if value == 0x09 { return Keysym.tab }
        if value == 0x0D || value == 0x0A { return Keysym.return }
        if value == 0x7F || value == 0x08 { return Keysym.backSpace }

        if value > 0x7F {
            // X11's Unicode keysym. UNVERIFIED against this particular server:
            // the server translates keysyms to Windows input, and whether it
            // handles the 0x01000000+ form for CJK is not established. ASCII is
            // certain; non-ASCII is best-effort.
            return 0x01000000 + UInt32(value)
        }
        return nil
    }

    /// NSEvent-style function key characters can come through as
    /// U+F704 (F1) ... U+F72B in the private-use area. Map that block.
    private static func functionKeyKeysym(scalar: UInt32) -> UInt32? {
        // Apple's private-use F-key range. Each is spaced by 0x10.
        let offsets: [(base: UInt32, keysym: UInt32)] = [
            (0xF704, Keysym.f1), (0xF705, Keysym.f2), (0xF706, Keysym.f3),
            (0xF707, Keysym.f4), (0xF708, Keysym.f5), (0xF709, Keysym.f6),
            (0xF70A, Keysym.f7), (0xF70B, Keysym.f8), (0xF70C, Keysym.f9),
            (0xF70D, Keysym.f10), (0xF70E, Keysym.f11), (0xF70F, Keysym.f12)
        ]
        for entry in offsets where entry.base == scalar {
            return entry.keysym
        }
        return nil
    }

    /// Map a UIKeyModifierFlags value onto the keysyms to synthesise.
    static func modifierKeysyms(for flags: UIKeyModifierFlags) -> [UInt32] {
        var keysyms = [UInt32]()
        if flags.contains(.shift) { keysyms.append(Keysym.shiftLeft) }
        if flags.contains(.control) { keysyms.append(Keysym.controlLeft) }
        if flags.contains(.alternate) { keysyms.append(Keysym.altLeft) }
        if flags.contains(.command) { keysyms.append(Keysym.superLeft) }
        return keysyms
    }
}

// MARK: - Pointer gesture state

/// Tracks which RFB buttons the current touch sequence has pressed.
///
/// Kept separate from the view so the view stays a drawing surface and this logic
/// can be reasoned about on its own. Every `press` must be balanced by a
/// `release`; `releaseAll` exists because iOS cancels gestures (incoming call,
/// swipe from the edge) without sending a matching ended phase, and a stuck
/// right-button would make the remote desktop look broken.
struct PointerState {

    private(set) var buttons: Set<UInt8> = []
    private(set) var lastX: Int = 0
    private(set) var lastY: Int = 0

    mutating func press(_ button: UInt8, x: Int, y: Int) {
        buttons.insert(button)
        lastX = x
        lastY = y
    }

    mutating func release(_ button: UInt8, x: Int, y: Int) {
        buttons.remove(button)
        lastX = x
        lastY = y
    }

    mutating func move(x: Int, y: Int) {
        lastX = x
        lastY = y
    }

    var mask: UInt8 {
        var value: UInt8 = 0
        for button in buttons { value |= button }
        return value
    }

    var isEmpty: Bool { return buttons.isEmpty }

    /// Drop every button without emitting anything; used when the connection
    /// dies, because the server discards its input state on disconnect anyway.
    mutating func reset() {
        buttons.removeAll()
    }
}
