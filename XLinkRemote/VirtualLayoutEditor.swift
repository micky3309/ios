//
//  VirtualLayoutEditor.swift
//  XLinkRemote
//
//  虚拟按键方案的布局编辑界面（进入后远程画面只读，不可操控）：
//  - 拖动按键 / 摇杆：移动位置（归一化坐标）；
//  - 拖右下角圆点：调整大小（方形/圆形等比；矩形分别调宽/高）；
//  - 点右上角 ×：删除（摇杆删除后可在顶栏「添加摇杆」加回来）；
//  - 轻点按键：打开「按键设置」——形状（方形/圆形/矩形）、键盘单键或组合键
//    （如 Alt+1）、鼠标左/右/中键映射；
//  - 顶栏：完成 / 添加按键 / 添加摇杆；底栏：摇杆映射（WASD / 方向键）。
//
//  远程画面来自 RemoteFrameHub：ContentView 每收到一帧就写入最新图，编辑器
//  按 0.4 秒轮询一次，这样编辑时仍能看到被控端画面，但不需要逐帧刷新。
//

import SwiftUI
import UIKit

/// 编辑界面要展示的远程画面快照（只读）。
final class RemoteFrameHub {
    static let shared = RemoteFrameHub()

    private let lock = NSLock()
    private var image: CGImage?

    func update(image: CGImage) {
        lock.lock()
        self.image = image
        lock.unlock()
    }

    func clear() {
        lock.lock()
        image = nil
        lock.unlock()
    }

    func snapshot() -> CGImage? {
        lock.lock()
        defer { lock.unlock() }
        return image
    }
}

// MARK: - 编辑器

struct VirtualLayoutEditor: View {

    /// 正在编辑的方案（与 settings.virtualProfiles 里的元素双向绑定，改完即存）。
    @Binding var profile: VirtualControlProfile
    @Environment(\.dismiss) private var dismiss

    @State private var frameImage: CGImage?
    @State private var editTarget: EditTarget?

    private struct EditTarget: Identifiable {
        let id: UUID
    }

    private let frameTimer = Timer.publish(every: 0.4, on: .main, in: .common).autoconnect()

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            GeometryReader { geo in
                canvas(size: geo.size)
            }
            .ignoresSafeArea()

            VStack(spacing: 0) {
                topBar
                Spacer(minLength: 0)
                bottomBar
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, 8)
        }
        .preferredColorScheme(.dark)
        .onAppear { frameImage = RemoteFrameHub.shared.snapshot() }
        .onReceive(frameTimer) { _ in
            if let latest = RemoteFrameHub.shared.snapshot(), latest !== frameImage {
                frameImage = latest
            }
        }
        .sheet(item: $editTarget) { target in
            buttonEditor(for: target)
        }
    }

    // MARK: 画布

    @ViewBuilder
    private func canvas(size: CGSize) -> some View {
        ZStack {
            Color.black

            if let image = frameImage {
                Image(decorative: image, scale: 1, orientation: .up)
                    .resizable()
                    .scaledToFit()
                    .frame(width: size.width, height: size.height)
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "rectangle.dashed")
                        .font(.system(size: 44, weight: .thin))
                    Text("当前没有远程画面预览（连上后进入编辑器即可看到）")
                        .font(.system(size: 14))
                        .multilineTextAlignment(.center)
                }
                .foregroundStyle(.white.opacity(0.45))
                .padding(.horizontal, 40)
            }

            ForEach(profile.buttons) { item in
                EditorKeyControl(
                    item: buttonBinding(item.id),
                    canvasSize: size,
                    onTap: { editTarget = EditTarget(id: item.id) },
                    onDelete: { profile.buttons.removeAll { $0.id == item.id } }
                )
            }

            if profile.joystick != nil {
                EditorJoystickControl(
                    joystick: joystickBinding,
                    canvasSize: size,
                    onDelete: { profile.joystick = nil }
                )
            }
        }
        .frame(width: size.width, height: size.height)
        .coordinateSpace(name: EditorMetrics.canvasSpace)
        .clipped()
    }

    private func buttonBinding(_ id: UUID) -> Binding<VirtualButtonItem> {
        return Binding(
            get: {
                profile.buttons.first(where: { $0.id == id })
                    ?? VirtualButtonItem(x: 0.5, y: 0.5, size: VirtualControlProfile.defaultButtonSize, keysym: 0x20)
            },
            set: { newValue in
                if let index = profile.buttons.firstIndex(where: { $0.id == id }) {
                    profile.buttons[index] = newValue
                }
            }
        )
    }

    private var joystickBinding: Binding<VirtualJoystickItem> {
        return Binding(
            get: {
                profile.joystick
                    ?? VirtualJoystickItem(x: 0.1, y: 0.8, size: VirtualControlProfile.defaultJoystickSize, mapping: .wasd)
            },
            set: { profile.joystick = $0 }
        )
    }

    // MARK: 顶栏 / 底栏

    private var topBar: some View {
        HStack(spacing: 10) {
            Button {
                dismiss()
            } label: {
                Text("完成")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(Capsule().fill(Color.white.opacity(0.2)))
            }
            .buttonStyle(.plain)

            VStack(alignment: .leading, spacing: 1) {
                Text("编辑布局 · \(profile.name)")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text("远程画面只读，不会操作被控端")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.7))
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            Button {
                addButton()
            } label: {
                Label("添加按键", systemImage: "plus.circle.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Capsule().fill(XTheme.accent))
            }
            .buttonStyle(.plain)

            if profile.joystick == nil {
                Button {
                    addJoystick()
                } label: {
                    Label("添加摇杆", systemImage: "circle.circle")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Capsule().fill(Color.white.opacity(0.2)))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color.black.opacity(0.6))
        )
    }

    private var bottomBar: some View {
        HStack(spacing: 12) {
            if let joystick = profile.joystick {
                HStack(spacing: 6) {
                    Text("摇杆映射")
                        .font(.system(size: 13))
                        .foregroundStyle(.white.opacity(0.85))
                    ForEach(JoystickMapping.allCases) { mapping in
                        let selected = joystick.mapping == mapping
                        Button {
                            profile.joystick?.mapping = mapping
                        } label: {
                            Text(mapping.title)
                                .font(.system(size: 13, weight: selected ? .semibold : .regular))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 6)
                                .background(
                                    Capsule().fill(selected ? XTheme.accent : Color.white.opacity(0.16))
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                Rectangle()
                    .fill(Color.white.opacity(0.25))
                    .frame(width: 0.5, height: 22)
            }

            Text("拖动移动 · 点按键改映射/形状 · 右下角缩放（矩形可调宽高）· 右上加号 × 删除")
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(0.78))
                .lineLimit(1)
                .minimumScaleFactor(0.6)

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color.black.opacity(0.6))
        )
    }

    // MARK: 增删

    private func addButton() {
        let side = VirtualControlProfile.defaultButtonSize
        var y = 0.42
        for _ in 0..<8 {
            let candidate = VirtualButtonItem(x: 0.5, y: y, size: side, keysym: 0x66)
            let tooClose = profile.buttons.contains {
                abs($0.x - candidate.x) < 0.06 && abs($0.y - candidate.y) < 0.06
            }
            if !tooClose {
                profile.buttons.append(candidate)
                return
            }
            y += 0.09
            if y > 0.72 { y = 0.30 }
        }
        profile.buttons.append(VirtualButtonItem(x: 0.5, y: 0.5, size: side, keysym: 0x66))
    }

    private func addJoystick() {
        profile.joystick = VirtualJoystickItem(
            x: 0.10, y: 0.80,
            size: VirtualControlProfile.defaultJoystickSize,
            mapping: .wasd
        )
    }

    // MARK: 按键设置弹层

    @ViewBuilder
    private func buttonEditor(for target: EditTarget) -> some View {
        let current = profile.buttons.first(where: { $0.id == target.id })
            ?? VirtualButtonItem(x: 0.5, y: 0.5, size: VirtualControlProfile.defaultButtonSize, keysym: 0x20)
        VirtualButtonEditorView(item: current) { updated in
            if let index = profile.buttons.firstIndex(where: { $0.id == target.id }) {
                profile.buttons[index] = updated
            }
            editTarget = nil
        } onCancel: {
            editTarget = nil
        }
    }
}

// MARK: - 编辑器度量

enum EditorMetrics {
    static let canvasSpace = "xlink.layoutCanvas"
    static let minButtonSide: CGFloat = 36
    static let minJoystickSide: CGFloat = 72

    /// 按键在给定画布上的显示尺寸：方形/圆形是边长（size），矩形分别用
    /// width/height（都相对短边归一化）。编辑器和运行时共用，保证所见即所得。
    static func buttonSize(_ item: VirtualButtonItem, _ canvas: CGSize) -> CGSize {
        let short = max(min(canvas.width, canvas.height), 1)
        switch item.shape {
        case .square, .circle:
            let side = min(max(CGFloat(item.size) * short, minButtonSide), short * 0.6)
            return CGSize(width: side, height: side)
        case .rectangle:
            let width = min(max(CGFloat(item.effectiveWidth) * short, minButtonSide), short * 0.75)
            let height = min(max(CGFloat(item.effectiveHeight) * short, minButtonSide), short * 0.75)
            return CGSize(width: width, height: height)
        }
    }

    static func joystickSide(_ norm: Double, _ canvas: CGSize) -> CGFloat {
        let short = max(min(canvas.width, canvas.height), 1)
        let maxSide = short * 0.5
        return min(max(CGFloat(norm) * short, minJoystickSide), maxSide)
    }
}

// MARK: - 可拖动按键

private struct EditorKeyControl: View {
    @Binding var item: VirtualButtonItem
    let canvasSize: CGSize
    let onTap: () -> Void
    let onDelete: () -> Void

    @State private var moveStart: CGPoint?

    private var size: CGSize {
        return EditorMetrics.buttonSize(item, canvasSize)
    }

    private var center: CGPoint {
        return CGPoint(x: CGFloat(item.x) * canvasSize.width,
                       y: CGFloat(item.y) * canvasSize.height)
    }

    var body: some View {
        let size = self.size
        let center = self.center
        let corner = cornerRadius(for: size)

        ZStack {
            shapeBackground(size: size, corner: corner)
                .frame(width: size.width, height: size.height)
                .contentShape(Rectangle())
                .position(center)
                .onTapGesture { onTap() }
                .gesture(moveGesture)
                .accessibilityLabel("虚拟按键 \(item.title)")
                .accessibilityHint("轻点打开按键设置（形状、映射键、鼠标键），拖动调整位置")

            deleteBadge
                .position(x: center.x + size.width / 2, y: center.y - size.height / 2)

            resizeHandle
                .position(x: center.x + size.width / 2 - 4,
                          y: center.y + size.height / 2 - 4)
        }
    }

    private func cornerRadius(for size: CGSize) -> CGFloat {
        let minSide = min(size.width, size.height)
        switch item.shape {
        case .square: return minSide * 0.24
        case .circle: return minSide / 2
        case .rectangle: return minSide * 0.20
        }
    }

    @ViewBuilder
    private func shapeBackground(size: CGSize, corner: CGFloat) -> some View {
        let fill = Color.white.opacity(0.22)
        let stroke = Color.white.opacity(0.85)
        let label = Text(item.title)
            .font(.system(size: fontSize(for: size), weight: .semibold))
            .foregroundStyle(.white)
            .lineLimit(1)
            .minimumScaleFactor(0.35)
            .padding(4)
        switch item.shape {
        case .circle:
            Circle()
                .fill(fill)
                .overlay(Circle().stroke(stroke, lineWidth: 1.5))
                .overlay(label)
        case .square, .rectangle:
            RoundedRectangle(cornerRadius: corner, style: .continuous)
                .fill(fill)
                .overlay(
                    RoundedRectangle(cornerRadius: corner, style: .continuous)
                        .stroke(stroke, lineWidth: 1.5)
                )
                .overlay(label)
        }
    }

    private func fontSize(for size: CGSize) -> CGFloat {
        let minSide = min(size.width, size.height)
        let count = item.title.count
        if count >= 6 { return max(9, minSide * 0.17) }
        if count >= 4 { return max(10, minSide * 0.20) }
        if count >= 3 { return max(11, minSide * 0.24) }
        return max(12, minSide * 0.32)
    }

    private var deleteBadge: some View {
        Image(systemName: "xmark.circle.fill")
            .font(.system(size: 23))
            .symbolRenderingMode(.palette)
            .foregroundStyle(.white, Color.red)
            .frame(width: 38, height: 38)
            .contentShape(Rectangle())
            .onTapGesture { onDelete() }
            .accessibilityLabel("删除按键")
    }

    private var resizeHandle: some View {
        ZStack {
            Circle().fill(Color.white.opacity(0.92))
            Image(systemName: "arrow.down.right.and.arrow.up.left")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.black)
        }
        .frame(width: 28, height: 28)
        .contentShape(Circle())
        .gesture(resizeGesture)
        .accessibilityLabel("调整按键大小")
    }

    private var moveGesture: some Gesture {
        DragGesture(minimumDistance: 3)
            .onChanged { value in
                if moveStart == nil {
                    moveStart = CGPoint(x: item.x, y: item.y)
                }
                guard let start = moveStart else { return }
                let width = max(canvasSize.width, 1)
                let height = max(canvasSize.height, 1)
                let current = size
                let halfX = (current.width / 2) / width
                let halfY = (current.height / 2) / height
                let nx = Double(start.x) + Double(value.translation.width) / Double(width)
                let ny = Double(start.y) + Double(value.translation.height) / Double(height)
                item.x = min(max(nx, Double(halfX)), 1 - Double(halfX))
                item.y = min(max(ny, Double(halfY)), 1 - Double(halfY))
            }
            .onEnded { _ in
                moveStart = nil
            }
    }

    private var resizeGesture: some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .named(EditorMetrics.canvasSpace))
            .onChanged { value in
                let c = center
                let location = value.location
                let short = max(min(canvasSize.width, canvasSize.height), 1)
                switch item.shape {
                case .square, .circle:
                    let half = max(abs(location.x - c.x), abs(location.y - c.y))
                    let newSide = min(max(half * 2, EditorMetrics.minButtonSide), short * 0.6)
                    item.size = Double(newSide / short)
                case .rectangle:
                    // 矩形：手指离中心越远，对应轴的那一边越长；两轴独立。
                    let newWidth = min(max(abs(location.x - c.x) * 2, EditorMetrics.minButtonSide), short * 0.75)
                    let newHeight = min(max(abs(location.y - c.y) * 2, EditorMetrics.minButtonSide), short * 0.75)
                    item.width = Double(newWidth / short)
                    item.height = Double(newHeight / short)
                }
                clampPosition()
            }
    }

    private func clampPosition() {
        let current = size
        let width = max(canvasSize.width, 1)
        let height = max(canvasSize.height, 1)
        let halfX = Double((current.width / 2) / width)
        let halfY = Double((current.height / 2) / height)
        item.x = min(max(item.x, Double(halfX)), 1 - Double(halfX))
        item.y = min(max(item.y, Double(halfY)), 1 - Double(halfY))
    }
}

// MARK: - 可拖动摇杆

private struct EditorJoystickControl: View {
    @Binding var joystick: VirtualJoystickItem
    let canvasSize: CGSize
    let onDelete: () -> Void

    @State private var moveStart: CGPoint?

    private var side: CGFloat {
        return EditorMetrics.joystickSide(joystick.size, canvasSize)
    }

    private var center: CGPoint {
        return CGPoint(x: CGFloat(joystick.x) * canvasSize.width,
                       y: CGFloat(joystick.y) * canvasSize.height)
    }

    var body: some View {
        let side = self.side
        let center = self.center
        let badgeOffset = side / 2 * 0.71

        ZStack {
            Circle()
                .fill(Color.white.opacity(0.16))
                .overlay(Circle().stroke(Color.white.opacity(0.85), lineWidth: 1.5))
                .overlay(
                    VStack(spacing: 3) {
                        Image(systemName: "circle.circle")
                            .font(.system(size: min(side * 0.2, 26), weight: .semibold))
                        Text("摇杆")
                            .font(.system(size: 12, weight: .semibold))
                        Text(joystick.mapping.title)
                            .font(.system(size: 11))
                            .foregroundStyle(.white.opacity(0.8))
                    }
                    .foregroundStyle(.white)
                )
                .frame(width: side, height: side)
                .contentShape(Circle())
                .position(center)
                .gesture(moveGesture)
                .accessibilityLabel("虚拟摇杆（\(joystick.mapping.title)）")
                .accessibilityHint("拖动调整位置")

            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 23))
                .symbolRenderingMode(.palette)
                .foregroundStyle(.white, Color.red)
                .frame(width: 38, height: 38)
                .contentShape(Rectangle())
                .position(x: center.x + badgeOffset, y: center.y - badgeOffset)
                .onTapGesture { onDelete() }
                .accessibilityLabel("删除摇杆")

            ZStack {
                Circle().fill(Color.white.opacity(0.92))
                Image(systemName: "arrow.down.right.and.arrow.up.left")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.black)
            }
            .frame(width: 28, height: 28)
            .contentShape(Circle())
            .position(x: center.x + badgeOffset - 2, y: center.y + badgeOffset - 2)
            .gesture(resizeGesture)
            .accessibilityLabel("调整摇杆大小")
        }
    }

    private var moveGesture: some Gesture {
        DragGesture(minimumDistance: 3)
            .onChanged { value in
                if moveStart == nil {
                    moveStart = CGPoint(x: joystick.x, y: joystick.y)
                }
                guard let start = moveStart else { return }
                let width = max(canvasSize.width, 1)
                let height = max(canvasSize.height, 1)
                let halfX = (side / 2) / width
                let halfY = (side / 2) / height
                let nx = Double(start.x) + Double(value.translation.width) / Double(width)
                let ny = Double(start.y) + Double(value.translation.height) / Double(height)
                joystick.x = min(max(nx, Double(halfX)), 1 - Double(halfX))
                joystick.y = min(max(ny, Double(halfY)), 1 - Double(halfY))
            }
            .onEnded { _ in
                moveStart = nil
            }
    }

    private var resizeGesture: some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .named(EditorMetrics.canvasSpace))
            .onChanged { value in
                let c = center
                let location = value.location
                let half = max(abs(location.x - c.x), abs(location.y - c.y))
                let short = max(min(canvasSize.width, canvasSize.height), 1)
                let newSide = min(max(half * 2, EditorMetrics.minJoystickSide), short * 0.5)
                joystick.size = Double(newSide / short)
                let width = max(canvasSize.width, 1)
                let height = max(canvasSize.height, 1)
                let halfX = Double((newSide / 2) / width)
                let halfY = Double((newSide / 2) / height)
                joystick.x = min(max(joystick.x, halfX), 1 - halfX)
                joystick.y = min(max(joystick.y, halfY), 1 - halfY)
            }
    }
}

// MARK: - 选键弹层（单键，保留给旧调用方）

struct VirtualKeyPickerView: View {
    let current: UInt32?
    let onPick: (UInt32) -> Void
    let onCancel: () -> Void

    private let columns = [GridItem(.adaptive(minimum: 58), spacing: 8)]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("选择映射按键")
                    .font(.system(size: 17, weight: .semibold))
                Spacer()
                Button("取消", action: onCancel)
                    .font(.system(size: 15))
            }
            .padding(.horizontal, 18)
            .padding(.top, 16)
            .padding(.bottom, 8)

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(VirtualKeyCatalog.sections) { section in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(section.title)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.secondary)
                            LazyVGrid(columns: columns, spacing: 8) {
                                ForEach(section.choices) { choice in
                                    choiceButton(choice)
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 18)
                .padding(.bottom, 20)
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func choiceButton(_ choice: VirtualKeyCatalog.Choice) -> some View {
        let selected = choice.keysym == current
        return Button {
            onPick(choice.keysym)
        } label: {
            Text(choice.title)
                .font(.system(size: 14, weight: selected ? .bold : .medium))
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .frame(maxWidth: .infinity, minHeight: 40)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(selected ? Color.accentColor.opacity(0.25) : Color.secondary.opacity(0.12))
                )
                .foregroundStyle(selected ? Color.accentColor : Color.primary)
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 按键设置（形状 / 组合键 / 鼠标键）

/// 轻点布局里的虚拟按键后弹出的设置页：
/// - 形状：方形 / 圆形 / 矩形；
/// - 鼠标映射：左键 / 右键 / 中键（或不用鼠标）；
/// - 键盘映射：修饰键（可多选，如 Shift/Ctrl/Alt/Win）+ 主键（单选），
///   合起来组成组合键（例如 Alt+1）。保存后按键标题会显示 "Alt+1"、"左键" 等。
struct VirtualButtonEditorView: View {
    let original: VirtualButtonItem
    let onApply: (VirtualButtonItem) -> Void
    let onCancel: () -> Void

    @State private var shape: VirtualKeyShape
    @State private var mouseButton: UInt8?
    @State private var selectedModifiers: Set<UInt32>
    @State private var mainKey: UInt32?

    init(item: VirtualButtonItem,
         onApply: @escaping (VirtualButtonItem) -> Void,
         onCancel: @escaping () -> Void) {
        self.original = item
        self.onApply = onApply
        self.onCancel = onCancel
        _shape = State(initialValue: item.shape)
        if let mouse = item.mouseButton {
            _mouseButton = State(initialValue: mouse)
            _selectedModifiers = State(initialValue: [])
            _mainKey = State(initialValue: nil)
        } else {
            let keys = item.effectiveKeysyms
            let modifiers = Set(keys.filter { VirtualKeyCatalog.isModifier($0) })
            let nonModifiers = keys.filter { !VirtualKeyCatalog.isModifier($0) }
            _mouseButton = State(initialValue: nil)
            _selectedModifiers = State(initialValue: modifiers)
            _mainKey = State(initialValue: nonModifiers.last)
        }
    }

    private var previewKeysyms: [UInt32] {
        if mouseButton != nil { return [] }
        return VirtualKeyCatalog.canonicalCombo(modifiers: Array(selectedModifiers), key: mainKey)
    }

    private var previewTitle: String {
        if let mouse = mouseButton {
            return VirtualKeyCatalog.mouseChoices.first(where: { $0.button == mouse })?.title ?? "鼠标\(mouse)"
        }
        let keys = previewKeysyms
        if keys.isEmpty { return original.title }
        return keys.map { VirtualKeyCatalog.title(for: $0) }.joined(separator: "+")
    }

    private var previewSummary: String {
        if mouseButton != nil {
            return "鼠标按键：触屏点按或触控板按住时发送鼠标按下，松开时抬起"
        }
        let keys = previewKeysyms
        if keys.isEmpty { return "还没有选择按键（保存后保持原映射）" }
        if keys.count == 1 { return "键盘单键：\(VirtualKeyCatalog.title(for: keys[0]))" }
        return "键盘组合键：按下时按顺序依次按下，松开时反序抬起"
    }

    private var canApply: Bool {
        if mouseButton != nil { return true }
        return mainKey != nil || !selectedModifiers.isEmpty
    }

    private let keyColumns = [GridItem(.adaptive(minimum: 52), spacing: 8)]
    private let modifierColumns = [GridItem(.adaptive(minimum: 70), spacing: 8)]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 14) {
                Text("按键设置")
                    .font(.system(size: 17, weight: .semibold))
                Spacer()
                Button("取消", action: onCancel)
                    .font(.system(size: 15))
                Button {
                    apply()
                } label: {
                    Text("保存")
                        .font(.system(size: 15, weight: .semibold))
                }
                .disabled(!canApply)
            }
            .padding(.horizontal, 18)
            .padding(.top, 16)
            .padding(.bottom, 8)

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    previewCard
                    shapeSection
                    mouseSection
                    modifierSection
                    mainKeySection
                }
                .padding(.horizontal, 18)
                .padding(.bottom, 24)
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }

    // MARK: 预览

    private var previewCard: some View {
        HStack(spacing: 12) {
            Text(previewTitle)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Color.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.5)
                .frame(minWidth: 86, minHeight: 46)
                .padding(.horizontal, 12)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.secondary.opacity(0.14))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .stroke(Color.secondary.opacity(0.45), lineWidth: 1)
                        )
                )
            VStack(alignment: .leading, spacing: 3) {
                Text("当前映射")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text(previewSummary)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
    }

    // MARK: 形状

    private var shapeSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("形状")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
            Picker("形状", selection: $shape) {
                ForEach(VirtualKeyShape.allCases) { item in
                    Text(item.title).tag(item)
                }
            }
            .pickerStyle(.segmented)
            Text("方形/圆形：拖右下角圆点等比缩放。矩形：拖右下角圆点可分别调整宽和高。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
    }

    // MARK: 鼠标映射

    private var mouseSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("鼠标映射")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                mouseButtonChip(title: "不用鼠标", button: nil)
                ForEach(VirtualKeyCatalog.mouseChoices) { choice in
                    mouseButtonChip(title: "鼠标\(choice.title)", button: choice.button)
                }
            }
            Text("选择鼠标键会清掉键盘映射；改回键盘时点下面的按键即可。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
    }

    private func mouseButtonChip(title: String, button: UInt8?) -> some View {
        let selected = mouseButton == button
        return Button {
            mouseButton = button
        } label: {
            Text(title)
                .font(.system(size: 13, weight: selected ? .bold : .medium))
                .lineLimit(1)
                .minimumScaleFactor(0.65)
                .frame(maxWidth: .infinity, minHeight: 40)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(selected ? Color.accentColor.opacity(0.25) : Color.secondary.opacity(0.12))
                )
                .foregroundStyle(selected ? Color.accentColor : Color.primary)
        }
        .buttonStyle(.plain)
    }

    // MARK: 修饰键

    private var modifierSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("修饰键（可多选，组合成如 Alt+1）")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
            LazyVGrid(columns: modifierColumns, spacing: 8) {
                ForEach(VirtualKeyCatalog.modifiers) { choice in
                    let selected = selectedModifiers.contains(choice.keysym) && mouseButton == nil
                    Button {
                        toggleModifier(choice.keysym)
                    } label: {
                        Text(choice.title)
                            .font(.system(size: 14, weight: selected ? .bold : .medium))
                            .frame(maxWidth: .infinity, minHeight: 40)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(selected ? Color.accentColor.opacity(0.25) : Color.secondary.opacity(0.12))
                            )
                            .foregroundStyle(selected ? Color.accentColor : Color.primary)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func toggleModifier(_ keysym: UInt32) {
        mouseButton = nil
        if selectedModifiers.contains(keysym) {
            selectedModifiers.remove(keysym)
        } else {
            selectedModifiers.insert(keysym)
        }
    }

    // MARK: 主键

    private var mainKeySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("主键（单选；只选修饰键也可以）")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
            ForEach(VirtualKeyCatalog.sections.filter { $0.id != "modifiers" }) { section in
                VStack(alignment: .leading, spacing: 5) {
                    Text(section.title)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    LazyVGrid(columns: keyColumns, spacing: 8) {
                        ForEach(section.choices) { choice in
                            let selected = mouseButton == nil && mainKey == choice.keysym
                            Button {
                                pickMainKey(choice.keysym)
                            } label: {
                                Text(choice.title)
                                    .font(.system(size: 13, weight: selected ? .bold : .medium))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.6)
                                    .frame(maxWidth: .infinity, minHeight: 38)
                                    .background(
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .fill(selected ? Color.accentColor.opacity(0.25) : Color.secondary.opacity(0.12))
                                    )
                                    .foregroundStyle(selected ? Color.accentColor : Color.primary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
    }

    private func pickMainKey(_ keysym: UInt32) {
        mouseButton = nil
        mainKey = (mainKey == keysym) ? nil : keysym
    }

    // MARK: 保存

    private func apply() {
        var item = original
        if let mouse = mouseButton {
            item.setMouseBinding(mouse)
        } else {
            let keys = VirtualKeyCatalog.canonicalCombo(modifiers: Array(selectedModifiers), key: mainKey)
            if !keys.isEmpty {
                item.setKeyBinding(keys)
            }
        }
        item.applyShape(shape)
        onApply(item)
    }
}
