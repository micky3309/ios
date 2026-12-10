import SwiftUI

/// 页面一 · 设备
///
/// Answers "which machines can I reach?" for a signed-in account, and hands the
/// chosen one to the shell. Signed out, the page is not an error screen: it
/// explains what an account buys and opens the same login sheet as the other
/// pages, because a device list with no login is the most common first run.
struct DevicesPage: View {
    @ObservedObject var account: AccountModel
    @Binding var showLogin: Bool
    let onRequestConnect: (DirectConnectRequest) -> Void

    @State private var busyDeviceID: String?
    @State private var banner: String?
    @State private var pickerDevice: RemoteDevice?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: XTheme.Space.l) {
                XPageHeader(title: "设备",
                            subtitle: account.isSignedIn
                                ? "账号 \(account.user?.displayName ?? "") · \(account.onlineCount) 台在线"
                                : "登录账号后，这里列出可以远控的机器")

                if let banner {
                    XMessageCard(text: banner, tone: .danger)
                }

                if account.isSignedIn {
                    signedInContent
                } else {
                    loginGate
                }
            }
            .padding(.horizontal, XTheme.Space.l)
            .padding(.bottom, XTheme.Space.xxl)
        }
        .scrollDismissesKeyboard(.interactively)
        .onAppear {
            // Coming back to this page is the natural "is it still online?"
            // moment; a manual refresh exists too, but the list should not go
            // stale just because the app sat in the background.
            if account.isSignedIn, account.lastLoaded == nil {
                Task { @MainActor in await account.refreshDirectory() }
            }
        }
        .confirmationDialog("选择要连接的服务",
                            isPresented: Binding(
                                get: { pickerDevice != nil },
                                set: { if !$0 { pickerDevice = nil } }),
                            titleVisibility: .visible) {
            if let device = pickerDevice {
                ForEach(Array(device.services.enumerated()), id: \.offset) { _, service in
                    Button(service.label) {
                        let picked = service
                        pickerDevice = nil
                        connect(device: device, service: picked)
                    }
                }
            }
            Button("取消", role: .cancel) { pickerDevice = nil }
        }
    }

    // MARK: Signed out

    private var loginGate: some View {
        XCard {
            HStack(spacing: XTheme.Space.m) {
                Image(systemName: "person.badge.key")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(XTheme.accent)
                    .frame(width: 40, height: 40)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(XTheme.accent.opacity(0.12))
                    )
                VStack(alignment: .leading, spacing: 2) {
                    Text("还没有登录")
                        .font(XTheme.Font_.cardTitle)
                    Text("登录后面板会把这个账号名下的设备列出来。")
                        .font(XTheme.Font_.caption)
                        .foregroundStyle(XTheme.textSecondary)
                }
            }

            Button {
                banner = nil
                showLogin = true
            } label: {
                Text("登录账号")
            }
            .buttonStyle(XPrimaryButtonStyle())

            Text("不登录也能用：在「直接连接」里填地址、端口和 6 位连接码。")
                .font(XTheme.Font_.caption)
                .foregroundStyle(XTheme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Signed in

    private var signedInContent: some View {
        VStack(alignment: .leading, spacing: XTheme.Space.m) {
            HStack(spacing: XTheme.Space.s) {
                XSectionLabel(text: "我的设备")
                if account.isLoadingDirectory {
                    ProgressView().controlSize(.mini)
                }
                Spacer()
                Button {
                    banner = nil
                    Task { @MainActor in await account.refreshDirectory() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(XTheme.accent)
                        .frame(width: 32, height: 32)
                        .background(Circle().fill(XTheme.accent.opacity(0.10)))
                }
                .buttonStyle(.plain)
                .disabled(account.isLoadingDirectory)
                .accessibilityLabel("刷新设备列表")
            }

            if let error = account.directoryError {
                XMessageCard(text: error, tone: .danger)
            }

            if account.connectableDevices.isEmpty {
                emptyState
            } else {
                ForEach(account.connectableDevices, id: \.id) { device in
                    deviceCard(device)
                }
            }

            Text("点设备就连接；同一台机器有多个服务时会先让你选一个。")
                .font(XTheme.Font_.caption)
                .foregroundStyle(XTheme.textTertiary)
        }
    }

    private var emptyState: some View {
        XCard {
            HStack(spacing: XTheme.Space.m) {
                Image(systemName: "externaldrive.badge.questionmark")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(XTheme.textSecondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(account.isLoadingDirectory ? "正在读取设备…" : "没有在线设备")
                        .font(XTheme.Font_.cardTitle)
                    Text(account.isLoadingDirectory
                         ? "正在向面板查询。"
                         : "在桌面端打开客户端并登录同一账号，设备就会出现在这里。")
                        .font(XTheme.Font_.caption)
                        .foregroundStyle(XTheme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func deviceCard(_ device: RemoteDevice) -> some View {
        Button {
            banner = nil
            guard let service = device.desktopService else {
                banner = AccountError.noService.errorDescription
                return
            }
            if device.services.count > 1 {
                pickerDevice = device
            } else {
                connect(device: device, service: service)
            }
        } label: {
            HStack(alignment: .top, spacing: XTheme.Space.m) {
                Image(systemName: "desktopcomputer")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(XTheme.accent)
                    .frame(width: 42, height: 42)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(XTheme.accent.opacity(0.10))
                    )

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: XTheme.Space.s) {
                        Text(device.displayName)
                            .font(XTheme.Font_.cardTitle)
                            .foregroundStyle(XTheme.textPrimary)
                        XStatusDot(on: device.online)
                        Text(device.online ? "在线" : "离线")
                            .font(XTheme.Font_.badge)
                            .foregroundStyle(device.online ? XTheme.success : XTheme.textTertiary)
                        Spacer(minLength: 0)
                        if busyDeviceID == device.id {
                            ProgressView().controlSize(.mini)
                        }
                    }

                    if device.services.isEmpty {
                        Text("没有发布服务")
                            .font(XTheme.Font_.caption)
                            .foregroundStyle(XTheme.textTertiary)
                    } else {
                        HStack(spacing: 6) {
                            ForEach(Array(device.services.prefix(3).enumerated()), id: \.offset) { _, service in
                                XBadge(text: service.detail.isEmpty ? service.label : service.detail,
                                       tone: service.isDesktop ? .accent : .neutral)
                            }
                            if device.services.count > 3 {
                                XBadge(text: "+\(device.services.count - 3)")
                            }
                        }
                    }
                }

                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(XTheme.textTertiary)
                    .padding(.top, 14)
            }
            .padding(XTheme.Space.l)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: XTheme.Radius.card, style: .continuous)
                    .fill(XTheme.surface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: XTheme.Radius.card, style: .continuous)
                    .strokeBorder(XTheme.separator.opacity(0.5), lineWidth: 0.5)
            )
        }
        .buttonStyle(.plain)
        .disabled(busyDeviceID != nil)
        .opacity(busyDeviceID == nil || busyDeviceID == device.id ? 1 : 0.6)
    }

    // MARK: Connect

    private func connect(device: RemoteDevice, service: DeviceService) {
        guard busyDeviceID == nil else { return }
        busyDeviceID = device.id
        banner = nil
        Task { @MainActor in
            defer { busyDeviceID = nil }
            do {
                let request = try await account.connect(device: device, service: service)
                onRequestConnect(request)
            } catch {
                banner = (error as? LocalizedError)?.errorDescription
                    ?? error.localizedDescription
            }
        }
    }
}