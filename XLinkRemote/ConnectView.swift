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
    /// The direct-protocol state, shown when the picker is on QDSK.
    ///
    /// Passed as its own value instead of being folded into `state` above: the
    /// two enums have different cases, and any merged type would have to drop
    /// the handshake detail this screen exists to display.
    var qdskState: QDSKConnectionState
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
         qdskState: QDSKConnectionState,
         logLines: [String],
         onConnect: @escaping () -> Void,
         onCancel: @escaping () -> Void) {
        self._settings = settings
        self.state = state
        self.qdskState = qdskState
        self.logLines = logLines
        self.onConnect = onConnect
        self.onCancel = onCancel
        self._portText = State(initialValue: String(settings.wrappedValue.port))
    }

    /// The state line for whichever protocol is selected.
    ///
    /// Computed once and read in three places (busy flag, label, colour) so the
    /// spinner, the text and the dot can never describe different sessions.
    private var activeLabel: String {
        switch settings.remoteProtocol {
        case .vnc: return state.label
        case .qdsk: return qdskState.label
        }
    }

    private var isBusy: Bool {
        switch settings.remoteProtocol {
        case .vnc:
            switch state {
            case .connecting, .handshaking, .authenticating:
                return true
            default:
                return false
            }
        case .qdsk:
            switch qdskState {
            case .connecting, .handshaking:
                return true
            default:
                return false
            }
        }
    }

    private var isConnected: Bool {
        switch settings.remoteProtocol {
        case .vnc:
            if case .connected = state { return true }
            return false
        case .qdsk:
            if case .connected = qdskState { return true }
            return false
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("协议", selection: $settings.remoteProtocol) {
                        ForEach(RemoteProtocol.allCases) { option in
                            Text(option.title).tag(option)
                        }
                    }
                    // Switching protocol ports the field too: 5900 and 47891 are
                    // different servers, so keeping the old number would produce
                    // a connection refused that looks like a network fault.
                    .onChange(of: settings.remoteProtocol) { _, chosen in
                        settings.port = chosen.defaultPort
                        portText = String(chosen.defaultPort)
                    }
                } header: {
                    Text("连接方式")
                } footer: {
                    Text(settings.remoteProtocol.detail)
                }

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
                        TextField(String(settings.remoteProtocol.defaultPort),
                                  text: $portText)
                            .multilineTextAlignment(.trailing)
                            .keyboardType(.numberPad)
                            .frame(maxWidth: 110)
                    }

                    SecureField(settings.remoteProtocol == .qdsk
                                ? "连接码（被控端屏幕上显示的 6 位数字）"
                                : "口令（VNC 认证用）",
                                text: $settings.password)

                    Toggle("记住口令（存入钥匙串）",
                           isOn: $settings.rememberPassword)
                } header: {
                    Text("服务器")
                } footer: {
                    Text("口令默认不落盘。开启后存进 iOS 钥匙串，"
                         + "只在本机、解锁时可用，不会同步到 iCloud；"
                         + "关掉这一项会同时删掉已经存好的那一条，"
                         + "下次启动需要重新输入。")
                }

                Section {
                    if isBusy {
                        HStack {
                            ProgressView()
                            Text(activeLabel)
                                .foregroundStyle(.secondary)
                            Spacer()
                        }
                    } else {
                        Text(activeLabel)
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
        switch settings.remoteProtocol {
        case .vnc:
            switch state {
            case .failed: return .red
            case .connected: return .green
            case .idle: return .secondary
            default: return .primary
            }
        case .qdsk:
            switch qdskState {
            case .failed: return .red
            case .connected: return .green
            case .idle: return .secondary
            default: return .primary
            }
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
