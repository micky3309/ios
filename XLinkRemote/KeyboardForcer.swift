import ObjectiveC
import UIKit

/// 外接键盘连接时，iPadOS 默认不再弹出软件键盘（这是系统行为，不是
/// `becomeFirstResponder` 失败）。但我们需要软键盘来使用 iOS 输入法（中文、
/// 全角标点、emoji），也要在没带外接键盘时能打字。这里通过 UIKeyboardImpl 的
/// 私有方法把“硬件键盘已连接”标志临时置为 false，强制系统弹出软键盘。
///
/// 所有私有调用都先检查方法是否存在：Apple 修改接口时静默失败，外接键盘仍可
/// 直接打字，不会影响应用其他功能。
enum KeyboardForcer {

    /// 告诉系统键盘“当前没有外接硬件键盘”，从而允许软件键盘出现。
    static func forceSoftwareKeyboard() {
        guard let impl = keyboardImpl() else { return }
        let object = impl as AnyObject
        var cls = object_getClass(object)
        // UIKeyboardImpl 的几个私有版本之间 setter 可能在子类或父类上，逐级找。
        while let current = cls {
            if let method = hardwareKeyboardSetter(in: current) {
                let selector = method_getName(method)
                typealias Setter = @convention(c) (AnyObject, Selector, Bool) -> Void
                let call = unsafeBitCast(method_getImplementation(method), to: Setter.self)
                call(object, selector, false)
                return
            }
            cls = class_getSuperclass(current)
        }
    }

    /// 在类的直接方法表里找只有一个 BOOL 参数的 `...HardwareKeyboardAttached:` setter。
    /// 用方法表扫描而不是写死 selector 名：Apple 改前缀（`_set...`）时仍能用。
    private static func hardwareKeyboardSetter(in cls: AnyClass) -> Method? {
        var count: UInt32 = 0
        guard let methods = class_copyMethodList(cls, &count) else { return nil }
        defer { free(methods) }
        for index in 0..<Int(count) {
            let method = methods[index]
            let name = NSStringFromSelector(method_getName(method))
            guard name.hasPrefix("set"), name.hasSuffix(":"),
                  name.lowercased().contains("hardwarekeyboardattached") else { continue }
            // self + _cmd + 一个 BOOL/C 参数。
            guard method_getNumberOfArguments(method) == 3,
                  let argType = method_copyArgumentType(method, 2) else { continue }
            let type = String(cString: argType)
            free(argType)
            guard type == "B" || type == "c" else { continue }
            return method
        }
        return nil
    }

    /// 启动时安装一次：任何 `UITextField` 成为第一响应者前都先解除硬件键盘
    /// 抑制。这样键盘中继输入框、UIAlertController 的输入框、SwiftUI 表单里的
    /// 输入框都统一生效。
    static func install() {
        let selector = #selector(UIResponder.becomeFirstResponder)
        let replacementSelector = #selector(UITextField.xlink_becomeFirstResponder)
        guard let original = class_getInstanceMethod(UITextField.self, selector),
              let replacement = class_getInstanceMethod(UITextField.self, replacementSelector) else {
            return
        }
        if class_addMethod(UITextField.self, selector,
                           method_getImplementation(replacement),
                           method_getTypeEncoding(replacement)) {
            // UITextField 之前没有自己的 becomeFirstResponder：交换方法此时指向
            // 我们的实现，把它的实现改回原实现，避免递归。
            method_setImplementation(replacement, method_getImplementation(original))
        } else {
            method_exchangeImplementations(original, replacement)
        }
    }

    private static func keyboardImpl() -> AnyObject? {
        guard let cls: AnyClass = NSClassFromString("UIKeyboardImpl") else { return nil }
        for name in ["sharedInstance", "activeInstance"] {
            let selector = NSSelectorFromString(name)
            guard let method = class_getClassMethod(cls, selector) else { continue }
            typealias Getter = @convention(c) (AnyObject, Selector) -> Unmanaged<AnyObject>?
            let call = unsafeBitCast(method_getImplementation(method), to: Getter.self)
            if let value = call(cls as AnyObject, selector)?.takeUnretainedValue() { return value }
        }
        return nil
    }
}

extension UITextField {
    @objc fileprivate func xlink_becomeFirstResponder() -> Bool {
        // 外接键盘文本中继（forcesSoftwareKeyboard == false）：聚焦只为让系统
        // 输入法处理硬件键盘文本，不能解除硬件键盘抑制、不能弹软键盘。
        if let relay = self as? KeyRelayTextField, !relay.forcesSoftwareKeyboard {
            return self.xlink_becomeFirstResponder()
        }
        KeyboardForcer.forceSoftwareKeyboard()
        let result = self.xlink_becomeFirstResponder()
        if result { KeyboardForcer.forceSoftwareKeyboard() }
        return result
    }
}
