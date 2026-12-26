//
//  VirtualLayout.swift
//  XLinkRemote
//
//  虚拟按键方案的数据模型：一套方案 = 若干虚拟按键（归一化位置 / 大小 / 映射键）
//  + 至多一个虚拟摇杆（归一化位置 / 大小 / 映射 WASD 或方向键）。
//  方案在「设置 → 虚拟按键」里管理，在布局编辑界面里可视化调整；运行时由
//  FramebufferView 按当前启用方案生成浮在画面上的控件。
//
//  位置/大小都按画面尺寸归一化（x、y 相对宽高，size 相对短边），这样横竖屏、
//  不同设备上用同一套方案不会跑偏。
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

/// 一个虚拟按键：位置、大小与映射的键。
struct VirtualButtonItem: Codable, Equatable, Identifiable {
    var id: UUID = UUID()
    /// 归一化中心坐标（0…1，相对画面宽/高）。
    var x: Double
    var y: Double
    /// 归一化边长，相对画面短边（0…1）。
    var size: Double
    /// X11 keysym；QDSK 与 VNC 都接受 keysym。
    var keysym: UInt32

    var title: String { return VirtualKeyCatalog.title(for: keysym) }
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

    /// 默认方案一：左侧 WASD 摇杆 + 右侧常用六键（沿用旧版默认布局）。
    static func makeDefault() -> VirtualControlProfile {
        let s = defaultButtonSize
        return VirtualControlProfile(
            name: "默认（WASD 摇杆 + 常用键）",
            buttons: [
                VirtualButtonItem(x: 0.883, y: 0.594, size: s, keysym: InputMapper.Keysym.tab),
                VirtualButtonItem(x: 0.947, y: 0.594, size: s, keysym: InputMapper.Keysym.escape),
                VirtualButtonItem(x: 0.883, y: 0.680, size: s, keysym: 0x66), // F
                VirtualButtonItem(x: 0.947, y: 0.680, size: s, keysym: 0x65), // E
                VirtualButtonItem(x: 0.883, y: 0.766, size: s, keysym: InputMapper.Keysym.return),
                VirtualButtonItem(x: 0.947, y: 0.766, size: s, keysym: 0x20)  // 空格
            ],
            joystick: VirtualJoystickItem(x: 0.085, y: 0.80, size: defaultJoystickSize, mapping: .wasd))
    }

    /// 默认方案二：方向键摇杆 + 游戏常用键。
    static func makeArrows() -> VirtualControlProfile {
        let s = defaultButtonSize
        return VirtualControlProfile(
            name: "方向键（方向键摇杆 + 游戏键）",
            buttons: [
                VirtualButtonItem(x: 0.947, y: 0.560, size: s, keysym: InputMapper.Keysym.escape),
                VirtualButtonItem(x: 0.883, y: 0.680, size: s, keysym: 0x20),
                VirtualButtonItem(x: 0.947, y: 0.680, size: s, keysym: InputMapper.Keysym.return),
                VirtualButtonItem(x: 0.883, y: 0.766, size: s, keysym: 0x65),
                VirtualButtonItem(x: 0.947, y: 0.766, size: s, keysym: 0x66)
            ],
            joystick: VirtualJoystickItem(x: 0.085, y: 0.80, size: defaultJoystickSize, mapping: .arrows))
    }
}

// MARK: - 可映射的键盘按键目录

/// 编辑器「选择映射按键」里列出的键，以及按键上显示的短标题。
/// 只列 QDSK 的 virtualKey(forKeysym:) 与 VNC 都能送出的键（字母/数字/功能键/
/// 编辑键/方向键/修饰键）。
enum VirtualKeyCatalog {

    struct Choice: Identifiable, Equatable {
        let id: String
        let title: String
        let keysym: UInt32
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
