import UIKit

/// System-managed text-entry prompt for the preferences UI.
///
/// Why not SwiftUI `TextField` + `@FocusState` inside our own overlay: that is
/// what the rename dialog used, and on iPad it never raised the keyboard (and a
/// hardware keyboard could not type into it either). A custom, non-key-window
/// overlay has to hand first responder over itself, and SwiftUI's focus bridge
/// silently dropped the request when the dialog appeared during a transition.
/// `UIAlertController` owns its text field and makes it first responder by
/// itself, so typing works with both the on-screen keyboard and an attached
/// hardware keyboard (which, by iPadOS design, suppresses the on-screen
/// keyboard and uses the shortcut bar instead).
enum RenamePrompt {

    /// Shows a text prompt and calls `onCommit` with the trimmed, non-empty,
    /// length-capped name. `onCommit` runs on the main queue.
    static func present(title: String,
                        message: String,
                        current: String,
                        placeholder: String,
                        onCommit: @escaping (String) -> Void) {
        DispatchQueue.main.async {
            guard let host = topViewController() else { return }
            let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
            alert.addTextField { field in
                field.text = current
                field.placeholder = placeholder
                field.clearButtonMode = .whileEditing
                field.autocapitalizationType = .none
                field.autocorrectionType = .no
                field.spellCheckingType = .no
                field.enablesReturnKeyAutomatically = false
                field.returnKeyType = .done
                field.textContentType = nil
            }
            alert.addAction(UIAlertAction(title: "取消", style: .cancel))
            alert.addAction(UIAlertAction(title: "确定", style: .default) { [weak alert] _ in
                let raw = alert?.textFields?.first?.text ?? ""
                let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { return }
                onCommit(String(name.prefix(24)))
            })
            host.present(alert, animated: true) {
                // 系统在连接外接键盘时会抑制软键盘：强制解除，然后聚焦。
                KeyboardForcer.forceSoftwareKeyboard()
                _ = alert.textFields?.first?.becomeFirstResponder()
                // 弹窗动画结束后的焦点击中率并不总是 100%，补一次。
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak alert] in
                    guard let alert = alert, alert.presentingViewController != nil,
                          let field = alert.textFields?.first, !field.isFirstResponder else { return }
                    KeyboardForcer.forceSoftwareKeyboard()
                    _ = field.becomeFirstResponder()
                }
            }
        }
    }

    /// The top-most controller of the active window, i.e. the one that can
    /// present the alert.
    static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes
        let windowScene = scenes.first { $0.activationState == .foregroundActive } as? UIWindowScene
            ?? scenes.compactMap { $0 as? UIWindowScene }.first
        let window = windowScene?.windows.first { $0.isKeyWindow } ?? windowScene?.windows.first
        var top = window?.rootViewController
        while let presented = top?.presentedViewController {
            // A controller that is being dismissed cannot present anything.
            if presented.isBeingDismissed { break }
            top = presented
        }
        return top
    }
}
