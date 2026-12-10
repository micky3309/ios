import SwiftUI

/// Sign-in sheet shared by all three pages: the account is the same object, so
/// a successful login here immediately unlocks 「我的」 and the device list.
struct LoginSheet: View {
    @ObservedObject var account: AccountModel

    @Environment(\.dismiss) private var dismiss
    @FocusState private var focus: Field?

    @State private var server = ""
    @State private var userName = ""
    @State private var password = ""
    @State private var errorText: String?
    @State private var isSubmitting = false

    private enum Field { case server, userName, password }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: XTheme.Space.l) {
                    Text("登录后可以看到账号下的设备，并把手填的连接码送到对应的桌面。")
                        .font(XTheme.Font_.caption)
                        .foregroundStyle(XTheme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)

                    XCard {
                        VStack(alignment: .leading, spacing: XTheme.Space.xs) {
                            XFieldLabel(text: "面板地址")
                            TextField("https://panel.example.com", text: $server)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .keyboardType(.URL)
                                .focused($focus, equals: .server)
                                .submitLabel(.next)
                                .onSubmit { focus = .userName }
                                .xField()
                        }

                        VStack(alignment: .leading, spacing: XTheme.Space.xs) {
                            XFieldLabel(text: "用户名")
                            TextField("用户名", text: $userName)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .focused($focus, equals: .userName)
                                .submitLabel(.next)
                                .onSubmit { focus = .password }
                                .xField()
                        }

                        VStack(alignment: .leading, spacing: XTheme.Space.xs) {
                            XFieldLabel(text: "密码")
                            SecureField("密码", text: $password)
                                .focused($focus, equals: .password)
                                .submitLabel(.go)
                                .onSubmit { submit() }
                                .xField()
                        }

                        if let errorText {
                            XMessageCard(text: errorText, tone: .danger)
                        }

                        Button(action: submit) {
                            if isSubmitting {
                                ProgressView()
                                    .progressViewStyle(.circular)
                                    .tint(.white)
                            } else {
                                Text("登录")
                            }
                        }
                        .buttonStyle(XPrimaryButtonStyle())
                        .disabled(isSubmitting || server.isEmpty || userName.isEmpty || password.isEmpty)
                        .opacity(isSubmitting || server.isEmpty || userName.isEmpty || password.isEmpty ? 0.5 : 1)
                    }

                    Text("面板地址就是你在桌面端「账号 / 面板」里看到的地址；端口不必写，https 默认 443、http 默认 8080。")
                        .font(XTheme.Font_.caption)
                        .foregroundStyle(XTheme.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(XTheme.Space.l)
            }
            .background(XTheme.background.ignoresSafeArea())
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("登录账号")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
            .onAppear {
                if server.isEmpty {
                    server = account.serverText.isEmpty ? "https://" : account.serverText
                }
                focus = .server
            }
        }
    }

    private func submit() {
        guard !isSubmitting else { return }
        errorText = nil
        focus = nil
        isSubmitting = true
        Task { @MainActor in
            defer { isSubmitting = false }
            do {
                try await account.signIn(server: server,
                                         userName: userName,
                                         password: password)
                dismiss()
            } catch {
                errorText = (error as? LocalizedError)?.errorDescription
                    ?? error.localizedDescription
            }
        }
    }
}