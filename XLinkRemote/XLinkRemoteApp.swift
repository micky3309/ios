//
//  XLinkRemoteApp.swift
//  XLinkRemote
//
//  Entry point. Twelve lines of real work, on purpose: an app this small gains
//  nothing from an app delegate, scene delegate, or a dependency container.
//

import SwiftUI

@main
struct XLinkRemoteApp: App {

    init() {
        // 外接键盘连接时也要能弹出软键盘（中文输入法/屏幕打字）。
        KeyboardForcer.install()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
