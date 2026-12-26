//
//  VirtualLayoutEditor.swift
//  XLinkRemote
//
//  虚拟按键方案的布局编辑界面（进入后远程画面只读，不可操控）：
//  - 拖动按键 / 摇杆：移动位置（归一化坐标）；
//  - 拖右下角圆点：调整大小；
//  - 点右上角 ×：删除（摇杆删除后可在顶栏「添加摇杆」加回来）；
//  - 轻点按键：弹出键盘选择器更换映射键；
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
    @State private var keyPickTarget: KeyPickTarget?

    private struct KeyPickTarget: Identifiable {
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
        .sheet(item: $keyPickTarget) { target in
            keyPicker(for: target)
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
                    onTap: { keyPickTarget = KeyPickTarget(id: item.id) },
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

            Text("拖动移动 · 点按键换键 · 右下圆点缩放 · 右上 × 删除")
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

    // MARK: 选键弹层

    @ViewBuilder
    private func keyPicker(for target: KeyPickTarget) -> some View {
        let current = profile.buttons.first(where: { $0.id == target.id })?.keysym
        VirtualKeyPickerView(current: current) { keysym in
            if let index = profile.buttons.firstIndex(where: { $0.id == target.id }) {
                profile.buttons[index].keysym = keysym
            }
            keyPickTarget = nil
        } onCancel: {
            keyPickTarget = nil
        }
    }
}

// MARK: - 编辑器度量

enum EditorMetrics {
    static let canvasSpace = "xlink.layoutCanvas"
    static let minButtonSide: CGFloat = 36
    static let minJoystickSide: CGFloat = 72

    static func buttonSide(_ norm: Double, _ canvas: CGSize) -> CGFloat {
        let short = max(min(canvas.width, canvas.height), 1)
        let maxSide = short * 0.4
        return min(max(CGFloat(norm) * short, minButtonSide), maxSide)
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

    private var side: CGFloat {
        return EditorMetrics.buttonSide(item.size, canvasSize)
    }

    private var center: CGPoint {
        return CGPoint(x: CGFloat(item.x) * canvasSize.width,
                       y: CGFloat(item.y) * canvasSize.height)
    }

    var body: some View {
        let side = self.side
        let center = self.center
        let corner = side * 0.24

        ZStack {
            RoundedRectangle(cornerRadius: corner, style: .continuous)
                .fill(Color.white.opacity(0.22))
                .overlay(
                    RoundedRectangle(cornerRadius: corner, style: .continuous)
                        .stroke(Color.white.opacity(0.85), lineWidth: 1.5)
                )
                .overlay(
                    Text(item.title)
                        .font(.system(size: fontSize(for: side), weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.4)
                        .padding(4)
                )
                .frame(width: side, height: side)
                .contentShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
                .position(center)
                .onTapGesture { onTap() }
                .gesture(moveGesture)
                .accessibilityLabel("虚拟按键 \(item.title)")
                .accessibilityHint("轻点更换映射键，拖动调整位置")

            deleteBadge
                .position(x: center.x + side / 2, y: center.y - side / 2)

            resizeHandle
                .position(x: center.x + side / 2 - 4, y: center.y + side / 2 - 4)
        }
    }

    private func fontSize(for side: CGFloat) -> CGFloat {
        let count = item.title.count
        if count >= 4 { return max(10, side * 0.20) }
        if count >= 3 { return max(11, side * 0.24) }
        return max(12, side * 0.32)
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
                let halfX = (side / 2) / width
                let halfY = (side / 2) / height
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
                let half = max(abs(location.x - c.x), abs(location.y - c.y))
                let short = max(min(canvasSize.width, canvasSize.height), 1)
                let newSide = min(max(half * 2, EditorMetrics.minButtonSide), short * 0.4)
                item.size = Double(newSide / short)
                clampPosition(side: newSide)
            }
    }

    private func clampPosition(side: CGFloat) {
        let width = max(canvasSize.width, 1)
        let height = max(canvasSize.height, 1)
        let halfX = Double((side / 2) / width)
        let halfY = Double((side / 2) / height)
        item.x = min(max(item.x, halfX), 1 - halfX)
        item.y = min(max(item.y, halfY), 1 - halfY)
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

// MARK: - 选键弹层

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
