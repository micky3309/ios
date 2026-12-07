//
//  ConnectView.swift
//  XLinkRemote
//
//  The connection screen: address, port, password, and a log.
//
//  Deliberately unadorned. This is the first screen anyone sees and its only job
//  is to get a connection established and to explain failures in plain Chinese
//  when it does not. Visual polish is a separate conversation.
//
//  Two things here exist purely to make failures diagnosable without a Mac:
//    * the log pane, which shows the connection's own trace, and
//    * the DES self-test button, which proves the crypto on the device.
//

import SwiftUI

struct ConnectView: View {

    @Binding var settings: AppSettings
    var state: RFBConnectionState
    var logLines: [String]
    var onConnect: () -> Void
    var onCancel: () -> Void

    /// Port is edited as text because a `TextField` bound to a number type
    /// fights the keyboard: it re-formats mid-typing and swallows an empty field.
    @State private var portText: String
    @State private var selfTestResults: [VNCAuthSelfTest.Result] = []
    @State private var showSelfTest = false

    init(settings: Binding<AppSettings>,
         state: RFBConnectionState,
         logLines: [String],
         onConnect: @escaping () -> Void,
         onCancel: @escaping () -> Void) {
        self._settings = settings
        self.state = state
        self.logLines = logLines
        self.onConnect = onConnect
        self.onCancel = onCancel
        self._portText = State(initialValue: String(settings.wrappedValue.port))
    }

    private var isBusy: Bool {
        switch state {
        case .connecting, .handshaking, .authenticating:
            return true
        default:
            return false
        }
    }

    private var isConnected: Bool {
        if case .connected = state { return true }
        return false
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("主机地址，例如 192.168.1.20",
                              text: $settings.host)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                        .keyboardType(.URL)
                        .disableAutocorrection(true)

                    HStack {
                        Text("端口")
                        Spacer()
                        TextField("5900", text: $portText)
                            .multilineTextAlignment(.trailing)
                            .keyboardType(.numberPad)
                            .frame(maxWidth: 110)
                    }

                    SecureField("口令（主机上显示的 6 位连接码）",
                                text: $settings.password)

                    Toggle("记住口令（存入钥匙串）",
                           isOn: $settings.rememberPassword)

                    Toggle("双指轻点 = 右键",
                           isOn: $settings.twoFingerTapIsRightClick)
                } header: {
                    Text("服务器")
                } footer: {
                    Text("口令默认不落盘。开启后存进 iOS 钥匙串，"
                         + "只在本机、解锁时可用，不会同步到 iCloud。")
                }

                Section {
                    if isBusy {
                        HStack {
                            ProgressView()
                            Text(state.label)
                                .foregroundStyle(.secondary)
                            Spacer()
                        }
                    } else {
                        Text(state.label)
                            .foregroundStyle(statusColor)
                    }

                    Button(action: {
                        // Commit the port text into the model before connecting,
                        // so what the user sees is what gets dialled.
                        if let parsed = UInt16(portText.trimmingCharacters(
                            in: .whitespaces)) {
                            settings.port = parsed
                        }
                        onConnect()
                    }) {
                        Text(isConnected ? "已连接" : "连接")
                            .frame(maxWidth: .infinity)
                    }
                    .disabled(isBusy || isConnected
                              || settings.host.trimmingCharacters(
                                    in: .whitespacesAndNewlines).isEmpty)

                    if isBusy || isConnected {
                        Button(role: .destructive, action: onCancel) {
                            Text("断开").frame(maxWidth: .infinity)
                        }
                    }
                } header: {
                    Text("状态")
                }

                Section {
                    Button(action: {
                        // Run the built-in known-answer tests. This is the single
                        // most useful diagnostic on a device with no debugger: if
                        // these pass, VNC auth is correct and any remaining
                        // failure is elsewhere.
                        selfTestResults = VNCAuthSelfTest.run()
                        showSelfTest = true
                    }) {
                        Text("运行 DES 自检")
                    }
                } footer: {
                    Text("装到 iPad 上之后建议先点一次：全部通过说明认证算法没问题。")
                }

                if !logLines.isEmpty {
                    Section("日志") {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 2) {
                                ForEach(Array(logLines.enumerated()),
                                        id: \.offset) { _, line in
                                    Text(line)
                                        .font(.system(.caption, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .frame(maxWidth: .infinity,
                                               alignment: .leading)
                                }
                            }
                        }
                        .frame(maxHeight: 180)
                    }
                }
            }
            .navigationTitle("XLink 远程")
            .sheet(isPresented: $showSelfTest) {
                SelfTestSheet(results: selfTestResults)
            }
        }
    }

    private var statusColor: Color {
        switch state {
        case .failed: return .red
        case .connected: return .green
        case .idle: return .secondary
        default: return .primary
        }
    }
}

// MARK: - Self-test sheet

private struct SelfTestSheet: View {
    let results: [VNCAuthSelfTest.Result]

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if results.isEmpty {
                    Text("没有结果")
                } else {
                    ForEach(Array(results.enumerated()), id: \.offset) { _, item in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Image(systemName: item.passed
                                      ? "checkmark.circle.fill"
                                      : "xmark.circle.fill")
                                    .foregroundStyle(item.passed ? .green : .red)
                                Text(item.name)
                                    .font(.body)
                            }
                            Text(item.detail)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
            .navigationTitle("DES 自检")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}
