import SwiftUI

/// 页面三 · 我的
///
/// Account state plus the settings that used to live in the old single form.
/// Connection settings stay here (not on 直接连接) so the connect page is about
/// one thing: getting a session started.
struct MePage: View {
    @ObservedObject var account: AccountModel
    @Binding var settings: AppSettings
    let logLines: [String]
    @Binding var showLogin: Bool

    @State private var banner: String?
    @State private var showSignOutConfirm = false
    @State private var isSigningOut = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: XTheme.Space.l) {
                XPageHeader(title: "我的",
                            subtitle: "账号、连接偏好和诊断都在这一页")

                if let banner {
                    XMessageCard(text: banner, tone: .danger)
                }

                accountCard
                preferenceCard
                diagnosticCard
                aboutCard
            }
            .padding(.horizontal, XTheme.Space.l)
            .padding(.bottom, XTheme.Space.xxl)
        }
        .scrollDismissesKeyboard(.interactively)
        .confirmationDialog("退出登录？",
                            isPresented: $showSignOutConfirm,
                            titleVisibility: .visible) {
            Button("退出登录", role: .destructive) { signOut() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("退出后设备列表会清空，连接码也需要重新登录才能用。")
        }
    }

    // MARK: Account

    private var accountCard: some View {
        XCard {
            if account.isSignedIn {
                HStack(spacing: XTheme.Space.m) {
                    Image(systemName: "person.crop.circle.fill")
                        .font(.system(size: 34))
                        .foregroundStyle(XTheme.accent)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(account.user?.displayName ?? "已登录")
                            .font(XTheme.Font_.cardTitle)
                        Text(account.serverText)
                            .font(XTheme.Font_.caption)
                            .foregroundStyle(XTheme.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }

                    Spacer(minLength: 0)

                    if let role = account.user?.role, !role.isEmpty {
                        XBadge(text: role, tone: .accent)
                    }
                }

                HStack(spacing: XTheme.Space.m) {
                    metric(title: "在线设备", value: "\(account.onlineCount)")
                    metric(title: "服务", value: "\(account.devices.reduce(0) { $0 + $1.services.count })")
                    metric(title: "隧道", value: "\(account.tunnels.count)")
                }

                if let error = account.directoryError {
                    XMessageCard(text: error, tone: .warning)
                }

                HStack(spacing: XTheme.Space.m) {
                    Button {
                        banner = nil
                        Task { @MainActor in await account.refreshDirectory() }
                    } label: {
                        if account.isLoadingDirectory {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("刷新")
                        }
                    }
                    .buttonStyle(XSecondaryButtonStyle())
                    .disabled(account.isLoadingDirectory)

                    Button {
                        showSignOutConfirm = true
                    } label: {
                        if isSigningOut {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("退出登录")
                        }
                    }
                    .buttonStyle(XSecondaryButtonStyle(tint: XTheme.danger))
                    .disabled(isSigningOut)
                }
            } else {
                HStack(spacing: XTheme.Space.m) {
                    Image(systemName: "person.crop.circle")
                        .font(.system(size: 34))
                        .foregroundStyle(XTheme.textTertiary)

                    VStack(alignment: .leading, spacing: 3) {
                        Text("未登录")
                            .font(XTheme.Font_.cardTitle)
                        Text("登录后才能看设备、用 6 位连接码。")
                            .font(XTheme.Font_.caption)
                            .foregroundStyle(XTheme.textSecondary)
                    }
                    Spacer(minLength: 0)
                }

                Button {
                    banner = nil
                    showLogin = true
                } label: {
                    Text("登录账号")
                }
                .buttonStyle(XPrimaryButtonStyle())
            }
        }
    }

    private func metric(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value)
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(XTheme.textPrimary)
            Text(title)
                .font(XTheme.Font_.caption)
                .foregroundStyle(XTheme.textTertiary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func signOut() {
        banner = nil
        isSigningOut = true
        Task { @MainActor in
            await account.signOut()
            isSigningOut = false
        }
    }

    // MARK: Preferences

    private var preferenceCard: some View {
        XCard {
            XSectionLabel(text: "连接偏好")

            toggleRow("记住口令（存入钥匙串）", isOn: $settings.rememberPassword)

            Divider().overlay(XTheme.separator.opacity(0.5))

            toggleRow("同步剪贴板", isOn: $settings.syncClipboardFromHost)

            Divider().overlay(XTheme.separator.opacity(0.5))

            toggleRow("两指轻点 = 右键", isOn: $settings.twoFingerTapIsRightClick)

            Divider().overlay(XTheme.separator.opacity(0.5))

            toggleRow("触控板模式", isOn: $settings.touchpadMode)

            Divider().overlay(XTheme.separator.opacity(0.5))

            HStack {
                Text("画面缩放")
                    .font(XTheme.Font_.body)
                Spacer(minLength: XTheme.Space.s)
                Picker("画面缩放", selection: $settings.displayScaling) {
                    Text("适应").tag(DisplayScaling.fit)
                    Text("填充").tag(DisplayScaling.fill)
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 160)
            }

            Divider().overlay(XTheme.separator.opacity(0.5))

            HStack {
                Text("默认协议")
                    .font(XTheme.Font_.body)
                Spacer(minLength: XTheme.Space.s)
                Picker("默认协议", selection: $settings.remoteProtocol) {
                    ForEach(RemoteProtocol.allCases) { item in
                        Text(item.title).tag(item)
                    }
                }
                .pickerStyle(.menu)
                .tint(XTheme.accent)
            }
        }
    }

    private func toggleRow(_ title: String, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            Text(title)
                .font(XTheme.Font_.body)
        }
        .tint(XTheme.accent)
        .frame(minHeight: 36)
    }

    // MARK: Diagnostics

    private var diagnosticCard: some View {
        XCard {
            XSectionLabel(text: "诊断")
            HStack {
                Text("连接日志")
                    .font(XTheme.Font_.body)
                Spacer()
                Text(logLines.isEmpty ? "暂无" : "\(logLines.count) 行")
                    .font(XTheme.Font_.caption)
                    .foregroundStyle(XTheme.textTertiary)
            }
            HStack {
                Text("上次连接")
                    .font(XTheme.Font_.body)
                Spacer()
                Text(settings.host.isEmpty ? "还没连过" : "\(settings.host):\(String(settings.port))")
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundStyle(XTheme.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
    }

    // MARK: About

    private var aboutCard: some View {
        XCard {
            XSectionLabel(text: "关于")
            HStack {
                Text("XLink 远程")
                    .font(XTheme.Font_.body)
                Spacer()
                Text(version)
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundStyle(XTheme.textTertiary)
            }
            Text("iOS 客户端：VNC 兼容模式与直连（QDSK）共用同一个界面，连上后由全屏窗口接管。")
                .font(XTheme.Font_.caption)
                .foregroundStyle(XTheme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(short) (\(build))"
    }
}