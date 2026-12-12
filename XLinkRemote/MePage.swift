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
    /// 打开「偏好设置」覆盖面板。面板挂在 ShellView 上（不在这一页里），因为
    /// 面板要盖住整个页面区、同时把底部 tab 变暗禁用，那两件事都发生在父层。
    let onOpenPreferences: () -> Void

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

            preferencesEntry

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

    /// 其余偏好（鼠标模式、灵敏度、指针、缩放、画质、剪贴板…）都搬进了面板：
    /// 同一个开关出现在两处，早晚有一处忘了改。这一页只留「偏好设置」入口和
    /// 与连接本身绑定的默认协议。
    private var preferencesEntry: some View {
        Button {
            onOpenPreferences()
        } label: {
            HStack(spacing: XTheme.Space.m) {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(XTheme.accent)
                    .frame(width: 26, height: 26)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(XTheme.accent.opacity(0.12))
                    )

                VStack(alignment: .leading, spacing: 2) {
                    Text("偏好设置")
                        .font(XTheme.Font_.body)
                        .foregroundStyle(XTheme.textPrimary)
                    Text("操控 · 按键 · 显示 · 设备 · 应用")
                        .font(XTheme.Font_.caption)
                        .foregroundStyle(XTheme.textSecondary)
                }

                Spacer(minLength: XTheme.Space.s)

                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(XTheme.textTertiary)
            }
            .frame(minHeight: 52)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("打开操控、按键、显示、设备和应用五个分页")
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
