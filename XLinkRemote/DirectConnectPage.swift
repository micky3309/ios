import SwiftUI

/// 页面二 · 直接连接
///
/// Two ways in, one page: a 6-digit code handed over through the account, or the
/// address/port form that works with no account at all. Both funnel into the
/// same `onRequestConnect` so the session start stays in ContentView.
struct DirectConnectPage: View {
    @Binding var settings: AppSettings
    @ObservedObject var account: AccountModel
    let state: RFBConnectionState
    let qdskState: QDSKConnectionState
    let logLines: [String]
    @Binding var showLogin: Bool
    let onConnect: () -> Void
    let onCancel: () -> Void
    let onRequestConnect: (DirectConnectRequest) -> Void

    private enum Mode: String { case code = "code", address = "address" }

    @State private var mode: Mode = .address
    @State private var codeText = ""
    @State private var portText = ""
    @State private var banner: String?
    @State private var isResolving = false
    @State private var showSelfTest = false
    @State private var selfTestResults: [VNCAuthSelfTest.Result] = []
    @State private var showLog = false
    @FocusState private var codeFocused: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: XTheme.Space.l) {
                XPageHeader(title: "直接连接",
                            subtitle: "用 6 位连接码，或者地址 + 端口连到一台机器")

                XSegmented(
                    items: [
                        .init(id: Mode.code.rawValue, title: "授权码", symbol: "number.square"),
                        .init(id: Mode.address.rawValue, title: "地址 + 端口", symbol: "globe")
                    ],
                    selection: Binding(
                        get: { mode.rawValue },
                        set: { mode = Mode(rawValue: $0) ?? .address })
                )

                if let banner {
                    XMessageCard(text: banner, tone: .danger)
                }

                switch mode {
                case .code: codeCard
                case .address: addressCard
                }

                statusCard
                diagnosticsCard
            }
            .padding(.horizontal, XTheme.Space.l)
            .padding(.bottom, XTheme.Space.xxl)
        }
        .scrollDismissesKeyboard(.interactively)
        .onAppear {
            portText = String(settings.port)
            if !codeFocused && mode == .code && codeText.isEmpty {
                codeText = settings.password.filter(\.isNumber)
            }
        }
        .sheet(isPresented: $showSelfTest) {
            SelfTestSheet(results: selfTestResults)
        }
    }

    // MARK: Code mode

    private var codeCard: some View {
        XCard {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("被控端显示的连接码")
                        .font(XTheme.Font_.cardTitle)
                    Text("6 位数字，连上后会自动打开桌面。")
                        .font(XTheme.Font_.caption)
                        .foregroundStyle(XTheme.textSecondary)
                }
                Spacer(minLength: 0)
                XBadge(text: "6 位", tone: .accent)
            }

            TextField("000000", text: $codeText)
                .keyboardType(.numberPad)
                .textContentType(.oneTimeCode)
                .multilineTextAlignment(.center)
                .font(XTheme.Font_.code)
                .kerning(10)
                .focused($codeFocused)
                .padding(.horizontal, XTheme.Space.m)
                .frame(height: 58)
                .background(
                    RoundedRectangle(cornerRadius: XTheme.Radius.control, style: .continuous)
                        .fill(XTheme.surfaceSunken)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: XTheme.Radius.control, style: .continuous)
                        .strokeBorder(XTheme.accent.opacity(codeText.count == 6 ? 0.55 : 0.0), lineWidth: 1)
                )
                .onChange(of: codeText) { _, newValue in
                    let digits = String(newValue.filter(\.isNumber).prefix(6))
                    if digits != newValue { codeText = digits }
                }

            if account.isSignedIn {
                Button(action: connectWithCode) {
                    if isResolving {
                        ProgressView().tint(.white)
                    } else {
                        Text("连接")
                    }
                }
                .buttonStyle(XPrimaryButtonStyle())
                .disabled(!canSubmitCode)
                .opacity(canSubmitCode ? 1 : 0.5)

                Text("账号 \(account.user?.displayName ?? "") · 连接码会经面板送到该账号下第一台在线桌面。")
                    .font(XTheme.Font_.caption)
                    .foregroundStyle(XTheme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Button {
                    banner = nil
                    showLogin = true
                } label: {
                    Text("先登录账号")
                }
                .buttonStyle(XPrimaryButtonStyle())

                Text("iOS 版没有隧道客户端，6 位连接码需要经账号送到桌面；不登录请改用「地址 + 端口」。")
                    .font(XTheme.Font_.caption)
                    .foregroundStyle(XTheme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var canSubmitCode: Bool {
        !isResolving && codeText.filter(\.isNumber).count == 6 && account.isSignedIn
    }

    private func connectWithCode() {
        guard canSubmitCode else { return }
        banner = nil
        codeFocused = false
        isResolving = true
        Task { @MainActor in
            defer { isResolving = false }
            do {
                let request = try await account.connect(typedCode: codeText)
                onRequestConnect(request)
            } catch {
                banner = (error as? LocalizedError)?.errorDescription
                    ?? error.localizedDescription
            }
        }
    }

    // MARK: Address mode

    private var addressCard: some View {
        XCard {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("服务器")
                        .font(XTheme.Font_.cardTitle)
                    Text("和桌面端启动时打印的地址、端口一致。")
                        .font(XTheme.Font_.caption)
                        .foregroundStyle(XTheme.textSecondary)
                }
                Spacer(minLength: 0)
                Picker("协议", selection: protocolBinding) {
                    ForEach(RemoteProtocol.allCases) { item in
                        Text(item.title).tag(item)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
            }

            HStack(spacing: XTheme.Space.m) {
                VStack(alignment: .leading, spacing: XTheme.Space.xs) {
                    XFieldLabel(text: "地址")
                    TextField("192.168.1.10", text: $settings.host)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .xField()
                }

                VStack(alignment: .leading, spacing: XTheme.Space.xs) {
                    XFieldLabel(text: "端口")
                    TextField("端口", text: $portText)
                        .keyboardType(.numberPad)
                        .monospacedDigit()
                        .frame(maxWidth: 96)
                        .xField()
                        .onChange(of: portText) { _, newValue in
                            let digits = String(newValue.filter(\.isNumber).prefix(5))
                            if digits != newValue { portText = digits }
                            if let value = UInt16(digits), value > 0 {
                                settings.port = value
                            }
                        }
                }
            }

            VStack(alignment: .leading, spacing: XTheme.Space.xs) {
                XFieldLabel(text: settings.remoteProtocol == .qdsk ? "连接码" : "口令")
                SecureField(settings.remoteProtocol == .qdsk ? "6 位连接码" : "VNC 口令",
                            text: $settings.password)
                    .keyboardType(settings.remoteProtocol == .qdsk ? .numberPad : .default)
                    .xField()
            }

            Toggle(isOn: $settings.rememberPassword) {
                Text("记住口令（存入钥匙串）")
                    .font(XTheme.Font_.body)
            }
            .tint(XTheme.accent)

            if isBusy {
                Button(role: .destructive, action: onCancel) {
                    Text("断开")
                }
                .buttonStyle(XSecondaryButtonStyle(tint: XTheme.danger))
            } else {
                Button(action: {
                    banner = nil
                    onConnect()
                }) {
                    Text(isConnected ? "重新连接" : "连接")
                }
                .buttonStyle(XPrimaryButtonStyle())
                .disabled(settings.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .opacity(settings.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0.5 : 1)
            }
        }
    }

    private var protocolBinding: Binding<RemoteProtocol> {
        Binding(
            get: { settings.remoteProtocol },
            set: { newValue in
                let previousDefault = settings.remoteProtocol.defaultPort
                settings.remoteProtocol = newValue
                // Only move the port when the user had not typed a custom one;
                // overwriting a hand-typed port on a protocol switch is how the
                // old form lost work.
                let typed = UInt16(portText)
                if typed == nil || typed == previousDefault {
                    portText = String(newValue.defaultPort)
                    settings.port = newValue.defaultPort
                }
            })
    }

    // MARK: Status

    private var isBusy: Bool {
        switch settings.remoteProtocol {
        case .vnc: return state == .connecting || state == .authenticating
        case .qdsk: return qdskState == .connecting
        }
    }

    private var isConnected: Bool {
        switch settings.remoteProtocol {
        case .vnc: return state == .connected
        case .qdsk: return qdskState == .connected
        }
    }

    private var statusText: String {
        switch settings.remoteProtocol {
        case .vnc:
            switch state {
            case .idle: return "未连接"
            case .connecting: return "正在连接…"
            case let .handshaking(what): return "握手：\(what)"
            case .authenticating: return "正在认证…"
            case .connected: return "已连接"
            case let .failed(message): return message
            }
        case .qdsk:
            switch qdskState {
            case .idle: return "未连接"
            case .connecting: return "正在连接…"
            case let .handshaking(what): return "握手：\(what)"
            case .connected: return "已连接"
            case let .failed(message): return message
            }
        }
    }

    private var statusTone: XMessageCard.Tone {
        if isConnected { return .info }
        switch settings.remoteProtocol {
        case .vnc:
            if case .failed = state { return .danger }
        case .qdsk:
            if case .failed = qdskState { return .danger }
        }
        return .info
    }

    private var statusCard: some View {
        XCard {
            HStack(spacing: XTheme.Space.s) {
                Circle()
                    .fill(isConnected ? XTheme.success : (isBusy ? XTheme.warning : XTheme.textTertiary.opacity(0.5)))
                    .frame(width: 8, height: 8)
                Text(statusText)
                    .font(XTheme.Font_.body)
                    .foregroundStyle(isBusy || isConnected ? XTheme.textPrimary : XTheme.textSecondary)
                Spacer(minLength: 0)
                if isBusy {
                    ProgressView().controlSize(.mini)
                }
            }

            if case .danger = statusTone, !logLines.isEmpty {
                Text("详细原因在下面的日志里。")
                    .font(XTheme.Font_.caption)
                    .foregroundStyle(XTheme.textTertiary)
            }
        }
    }

    // MARK: Diagnostics

    private var diagnosticsCard: some View {
        XCard {
            XLinkRow(title: "运行 DES 自检", detail: "VNC 认证") {
                selfTestResults = VNCAuthSelfTest.run()
                showSelfTest = true
            }

            Divider().overlay(XTheme.separator.opacity(0.5))

            XLinkRow(title: "连接日志",
                     detail: logLines.isEmpty ? "空" : "\(logLines.count) 行") {
                showLog.toggle()
            }

            if showLog {
                if logLines.isEmpty {
                    Text("还没有日志：连一次就有的看了。")
                        .font(XTheme.Font_.caption)
                        .foregroundStyle(XTheme.textTertiary)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(logLines.enumerated()), id: \.offset) { _, line in
                                Text(line)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(XTheme.textSecondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                    .frame(maxHeight: 180)
                }
            }
        }
    }
}