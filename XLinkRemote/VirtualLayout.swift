//
//  VirtualLayout.swift
//  XLinkRemote
//
//  虚拟按键方案的数据模型：一套方案 = 若干虚拟按键（归一化位置 / 大小 / 映射）
//  + 至多一个虚拟摇杆（归一化位置 / 大小 / 映射 WASD 或方向键）。
//  方案在「设置 → 虚拟按键」里管理，在布局编辑界面里可视化调整；运行时由
//  FramebufferView 按当前启用方案生成浮在画面上的控件。
//
//  位置/大小都按画面尺寸归一化（x、y 相对宽高，宽/高相对短边），这样横竖屏、
//  不同设备上用同一套方案不会跑偏。
//
//  一个虚拟按键可以映射为：
//  - 单个键盘按键（keysym）；
//  - 多个键盘按键的组合（keysyms，例如 Alt+1：按下时依次按下、松开时反序抬起）；
//  - 鼠标按键（mouseButton：1=左键 2=右键 3=中键，按下/抬起走指针按钮通路）。
//  形状支持方形（圆角）、圆形、矩形（宽高可分别调整）。旧版本存储里没有
//  shape / width / height / keysyms / mouseButton 字段，解码时给默认值并在需要时
//  由 SettingsStore 给默认方案补上左右键鼠标按钮。
//

import Foundation
import CoreGraphics

/// 摇杆的四个方向映射哪一组键。每个扇区 90°，按角度均分：上 / 右 / 下 / 左。
enum JoystickMapping: String, Codable, CaseIterable, Identifiable {
    case wasd
    case arrows

    var id: String { return rawValue }

    var title: String {
        switch self {
        case .wasd: return "WASD"
        case .arrows: return "方向键"
        }
    }

    /// 上 / 下 / 左 / 右 四个扇区对应的 X11 keysym。
    var keys: (up: UInt32, down: UInt32, left: UInt32, right: UInt32) {
        switch self {
        case .wasd:
            return (0x77, 0x73, 0x61, 0x64) // w s a d
        case .arrows:
            return (InputMapper.Keysym.up, InputMapper.Keysym.down,
                    InputMapper.Keysym.left, InputMapper.Keysym.right)
        }
    }
}

/// 虚拟按键的外形。
enum VirtualKeyShape: String, Codable, CaseIterable, Identifiable {
    case square
    case circle
    case rectangle

    var id: String { return rawValue }

    var title: String {
        switch self {
        case .square: return "方形"
        case .circle: return "圆形"
        case .rectangle: return "矩形"
        }
    }
}

/// 一个虚拟按键：位置、大小、形状与映射（键盘单键 / 键盘组合键 / 鼠标键）。
struct VirtualButtonItem: Codable, Equatable, Identifiable {
    var id: UUID = UUID()
    /// 归一化中心坐标（0…1，相对画面宽/高）。
    var x: Double
    var y: Double
    /// 方形/圆形的归一化边长，以及矩形未单独指定宽高时的缺省值（相对画面短边，0…1）。
    var size: Double
    /// X11 keysym；组合键时等于 keysyms 的第一个键（兼容旧存储与 VNC 路径）。
    var keysym: UInt32
    /// 组合键序列（按下的顺序，例如 [Alt, '1']）；nil 或空表示只用 keysym 单键。
    var keysyms: [UInt32]? = nil
    /// QDSK 鼠标键号：1=左键、2=右键、3=中键。非 nil 时此按钮是鼠标按键。
    var mouseButton: UInt8? = nil
    /// 外形；旧存储缺省为方形（与改动前外观一致）。
    var shape: VirtualKeyShape = .square
    /// 矩形的归一化宽/高（相对画面短边）；方形/圆形忽略。为 nil 时回退到 size。
    var width: Double? = nil
    var height: Double? = nil

    enum CodingKeys: String, CodingKey {
        case id, x, y, size, keysym, keysyms, mouseButton, shape, width, height
    }

    init(id: UUID = UUID(),
         x: Double,
         y: Double,
         size: Double,
         keysym: UInt32,
         keysyms: [UInt32]? = nil,
         mouseButton: UInt8? = nil,
         shape: VirtualKeyShape = .square,
         width: Double? = nil,
         height: Double? = nil) {
        self.id = id
        self.x = x
        self.y = y
        self.size = size
        self.keysym = keysym
        self.keysyms = keysyms
        self.mouseButton = mouseButton
        self.shape = shape
        self.width = width
        self.height = height
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        x = try container.decode(Double.self, forKey: .x)
        y = try container.decode(Double.self, forKey: .y)
        size = try container.decodeIfPresent(Double.self, forKey: .size)
            ?? VirtualControlProfile.defaultButtonSize
        keysym = try container.decodeIfPresent(UInt32.self, forKey: .keysym) ?? 0x20
        keysyms = try container.decodeIfPresent([UInt32].self, forKey: .keysyms)
        mouseButton = try container.decodeIfPresent(UInt8.self, forKey: .mouseButton)
        shape = try container.decodeIfPresent(VirtualKeyShape.self, forKey: .shape) ?? .square
        width = try container.decodeIfPresent(Double.self, forKey: .width)
        height = try container.decodeIfPresent(Double.self, forKey: .height)
    }

    /// 实际发送的键盘键序列（组合键按顺序；无组合时退化为单键）。
    var effectiveKeysyms: [UInt32] {
        if let keysyms = keysyms, !keysyms.isEmpty { return keysyms }
        return [keysym]
    }

    var isMouse: Bool { return mouseButton != nil }

    /// 归一化宽/高（相对短边）。
    var effectiveWidth: Double { return width ?? size }
    var effectiveHeight: Double { return height ?? size }

    /// 按键上显示的短标题，例如 "Alt+1"、"左键"、"Esc"。
    var title: String {
        if let mouseButton = mouseButton {
            if let choice = VirtualKeyCatalog.mouseChoices.first(where: { $0.button == mouseButton }) {
                return choice.title
            }
            return "鼠标\(mouseButton)"
        }
        return effectiveKeysyms.map { VirtualKeyCatalog.title(for: $0) }.joined(separator: "+")
    }

    /// 设置键盘映射（一个或多个键，组合键按给定顺序）。会清掉鼠标映射。
    mutating func setKeyBinding(_ keys: [UInt32]) {
        let valid = keys.filter { $0 != 0 }
        let final = valid.isEmpty ? [keysym] : valid
        keysyms = final
        keysym = final[0]
        mouseButton = nil
    }

    /// 设置鼠标映射。保留 keysym 以便改回键盘时作为缺省主键。
    mutating func setMouseBinding(_ button: UInt8) {
        mouseButton = button
    }

    /// 修改外形；从方形/圆形切到矩形时用当前 size 初始化宽高，切回时清掉宽高。
    mutating func applyShape(_ newShape: VirtualKeyShape) {
        if newShape == shape { return }
        switch newShape {
        case .square, .circle:
            if shape == .rectangle {
                // 取矩形较短边作为统一尺寸，避免切回方形/圆形时突然变得很小。
                let basis = min(effectiveWidth, effectiveHeight)
                size = max(0.02, min(0.9, basis))
            }
            width = nil
            height = nil
        case .rectangle:
            let side = max(0.02, size)
            width = max(0.02, width ?? side)
            height = max(0.02, height ?? side)
        }
        shape = newShape
    }
}

/// 虚拟摇杆：位置、大小、映射方案。
struct VirtualJoystickItem: Codable, Equatable {
    var x: Double
    var y: Double
    var size: Double
    var mapping: JoystickMapping
}

/// 一套虚拟按键方案。
struct VirtualControlProfile: Codable, Equatable, Identifiable {
    var id: UUID = UUID()
    var name: String
    var buttons: [VirtualButtonItem]
    var joystick: VirtualJoystickItem?

    static let defaultButtonSize: Double = 0.074
    static let defaultJoystickSize: Double = 0.185
    /// 默认方案里鼠标左右键按钮的位置（与原先独立左右键按钮相近的右侧区域）。
    static let defaultMouseLeftX: Double = 0.883
    static let defaultMouseRightX: Double = 0.947
    static let defaultMouseY: Double = 0.508
    static let defaultArrowMouseY: Double = 0.474

    /// 汇总文案，例如「6 键 · WASD 摇杆」。
    var summary: String {
        var parts: [String] = []
        if joystick != nil {
            let mapping = joystick?.mapping.title ?? JoystickMapping.wasd.title
            parts.append("\(mapping) 摇杆")
        }
        parts.append("\(buttons.count) 个按键")
        return parts.joined(separator: " · ")
    }

    /// 是否已经包含鼠标左/右键映射按钮。
    var hasMouseButtons: Bool {
        return buttons.contains(where: { $0.mouseButton == 1 })
            && buttons.contains(where: { $0.mouseButton == 2 })
    }

    /// 给缺少鼠标左右键的方案补上两个鼠标按钮（默认方案升级 / 老版本存储迁移用）。
    /// 返回是否做了改动。
    @discardableResult
    mutating func ensureMouseButtons(defaultsStyle: Bool) -> Bool {
        guard !hasMouseButtons else { return false }
        var changed = false
        let s = Self.defaultButtonSize
        let y = defaultsStyle ? Self.defaultArrowMouseY : Self.defaultMouseY
        if !buttons.contains(where: { $0.mouseButton == 1 }) {
            buttons.append(VirtualButtonItem(x: Self.defaultMouseLeftX, y: y,
                                             size: s, keysym: 1, mouseButton: 1))
            changed = true
        }
        if !buttons.contains(where: { $0.mouseButton == 2 }) {
            buttons.append(VirtualButtonItem(x: Self.defaultMouseRightX, y: y,
                                             size: s, keysym: 2, mouseButton: 2))
            changed = true
        }
        return changed
    }

    /// 默认方案一：左侧 WASD 摇杆 + 右侧常用六键 + 鼠标左右键。
    static func makeDefault() -> VirtualControlProfile {
        let s = defaultButtonSize
        var buttons: [VirtualButtonItem] = [
            VirtualButtonItem(x: 0.883, y: 0.594, size: s, keysym: InputMapper.Keysym.tab),
            VirtualButtonItem(x: 0.947, y: 0.594, size: s, keysym: InputMapper.Keysym.escape),
            VirtualButtonItem(x: 0.883, y: 0.680, size: s, keysym: 0x66), // F
            VirtualButtonItem(x: 0.947, y: 0.680, size: s, keysym: 0x65), // E
            VirtualButtonItem(x: 0.883, y: 0.766, size: s, keysym: InputMapper.Keysym.return),
            VirtualButtonItem(x: 0.947, y: 0.766, size: s, keysym: 0x20)  // 空格
        ]
        buttons.append(VirtualButtonItem(x: defaultMouseLeftX, y: defaultMouseY,
                                         size: s, keysym: 1, mouseButton: 1))
        buttons.append(VirtualButtonItem(x: defaultMouseRightX, y: defaultMouseY,
                                         size: s, keysym: 2, mouseButton: 2))
        return VirtualControlProfile(
            name: "默认（WASD 摇杆 + 常用键）",
            buttons: buttons,
            joystick: VirtualJoystickItem(x: 0.085, y: 0.80, size: defaultJoystickSize, mapping: .wasd))
    }

    /// 默认方案二：方向键摇杆 + 游戏常用键 + 鼠标左右键。
    static func makeArrows() -> VirtualControlProfile {
        let s = defaultButtonSize
        var buttons: [VirtualButtonItem] = [
            VirtualButtonItem(x: 0.947, y: 0.560, size: s, keysym: InputMapper.Keysym.escape),
            VirtualButtonItem(x: 0.883, y: 0.680, size: s, keysym: 0x20),
            VirtualButtonItem(x: 0.947, y: 0.680, size: s, keysym: InputMapper.Keysym.return),
            VirtualButtonItem(x: 0.883, y: 0.766, size: s, keysym: 0x65),
            VirtualButtonItem(x: 0.947, y: 0.766, size: s, keysym: 0x66)
        ]
        buttons.append(VirtualButtonItem(x: defaultMouseLeftX, y: defaultArrowMouseY,
                                         size: s, keysym: 1, mouseButton: 1))
        buttons.append(VirtualButtonItem(x: defaultMouseRightX, y: defaultArrowMouseY,
                                         size: s, keysym: 2, mouseButton: 2))
        return VirtualControlProfile(
            name: "方向键（方向键摇杆 + 游戏键）",
            buttons: buttons,
            joystick: VirtualJoystickItem(x: 0.085, y: 0.80, size: defaultJoystickSize, mapping: .arrows))
    }
}

// MARK: - 可映射的键盘按键目录

/// 编辑器「选择映射按键」里列出的键，以及按键上显示的短标题。
/// 只列 QDSK 的 virtualKey(forKeysym:) 与 VNC 都能送出的键（字母/数字/功能键/
/// 编辑键/方向键/修饰键）。另附鼠标按键目录，供虚拟按键映射成鼠标左/右/中键。
enum VirtualKeyCatalog {

    struct Choice: Identifiable, Equatable {
        let id: String
        let title: String
        let keysym: UInt32
    }

    struct MouseChoice: Identifiable, Equatable {
        let id: String
        let title: String
        let button: UInt8
    }

    struct Section: Identifiable {
        let id: String
        let title: String
        let choices: [Choice]
    }

    static let letters: [Choice] = (0x61...0x7A).map { code in
        let ch = String(UnicodeScalar(UInt8(code))).uppercased()
        return Choice(id: "key-\(code)", title: ch, keysym: UInt32(code))
    }

    static let digits: [Choice] = (0x30...0x39).map { code in
        let ch = String(UnicodeScalar(UInt8(code)))
        return Choice(id: "key-\(code)", title: ch, keysym: UInt32(code))
    }

    static let functionKeys: [Choice] = (0..<12).map { index in
        return Choice(id: "f\(index + 1)", title: "F\(index + 1)", keysym: 0xFFBE + UInt32(index))
    }

    static let editing: [Choice] = [
        Choice(id: "esc", title: "Esc", keysym: 0xFF1B),
        Choice(id: "tab", title: "Tab", keysym: 0xFF09),
        Choice(id: "enter", title: "回车", keysym: 0xFF0D),
        Choice(id: "space", title: "空格", keysym: 0x20),
        Choice(id: "backspace", title: "退格", keysym: 0xFF08),
        Choice(id: "delete", title: "Delete", keysym: 0xFFFF),
        Choice(id: "insert", title: "Insert", keysym: 0xFF63),
        Choice(id: "home", title: "Home", keysym: 0xFF50),
        Choice(id: "end", title: "End", keysym: 0xFF57),
        Choice(id: "pgup", title: "PgUp", keysym: 0xFF55),
        Choice(id: "pgdn", title: "PgDn", keysym: 0xFF56)
    ]

    static let arrows: [Choice] = [
        Choice(id: "up", title: "上", keysym: 0xFF52),
        Choice(id: "down", title: "下", keysym: 0xFF54),
        Choice(id: "left", title: "左", keysym: 0xFF51),
        Choice(id: "right", title: "右", keysym: 0xFF53)
    ]

    static let modifiers: [Choice] = [
        Choice(id: "shift", title: "Shift", keysym: 0xFFE1),
        Choice(id: "ctrl", title: "Ctrl", keysym: 0xFFE3),
        Choice(id: "alt", title: "Alt", keysym: 0xFFE9),
        Choice(id: "win", title: "Win", keysym: 0xFFEB),
        Choice(id: "caps", title: "Caps", keysym: 0xFFE5),
        Choice(id: "menu", title: "Menu", keysym: 0xFF67)
    ]

    /// 鼠标按键（QDSK 键号 1=左 2=右 3=中）。
    static let mouseChoices: [MouseChoice] = [
        MouseChoice(id: "mouse-left", title: "左键", button: 1),
        MouseChoice(id: "mouse-right", title: "右键", button: 2),
        MouseChoice(id: "mouse-middle", title: "中键", button: 3)
    ]

    /// 修饰键 keysym（组合键排序用：Shift/Ctrl/Alt/Win/Caps/Menu）。
    static let modifierKeysyms: [UInt32] = modifiers.map { $0.keysym }

    static func isModifier(_ keysym: UInt32) -> Bool {
        return modifierKeysyms.contains(keysym)
    }

    /// 组合键规范化：修饰键按固定顺序排前面，主键放最后（例如 Alt+1）。
    static func canonicalCombo(modifiers: [UInt32], key: UInt32?) -> [UInt32] {
        var ordered: [UInt32] = []
        for modifier in modifierKeysyms where modifiers.contains(modifier) {
            ordered.append(modifier)
        }
        if let key = key, key != 0, !ordered.contains(key) {
            ordered.append(key)
        }
        return ordered
    }

    static let sections: [Section] = [
        Section(id: "letters", title: "字母", choices: letters),
        Section(id: "digits", title: "数字", choices: digits),
        Section(id: "functions", title: "功能键", choices: functionKeys),
        Section(id: "editing", title: "编辑与控制", choices: editing),
        Section(id: "arrows", title: "方向键", choices: arrows),
        Section(id: "modifiers", title: "修饰键", choices: modifiers)
    ]

    private static let titleMap: [UInt32: String] = {
        var map: [UInt32: String] = [:]
        for section in sections {
            for choice in section.choices where map[choice.keysym] == nil {
                map[choice.keysym] = choice.title
            }
        }
        return map
    }()

    /// 按键控件与按钮上显示的短标题。
    static func title(for keysym: UInt32) -> String {
        if let known = titleMap[keysym] { return known }
        if (0x21...0x7E).contains(keysym), let scalar = UnicodeScalar(keysym) {
            return String(Character(scalar)).uppercased()
        }
        return String(format: "0x%X", keysym)
    }
}
