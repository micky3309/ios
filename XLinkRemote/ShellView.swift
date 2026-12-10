import SwiftUI

// MARK: - Tabs

enum ShellTab: Int, CaseIterable, Identifiable {
    case devices
    case direct
    case me

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .devices: return "设备"
        case .direct: return "直接连接"
        case .me: return "我的"
        }
    }

    var symbol: String {
        switch self {
        case .devices: return "desktopcomputer"
        case .direct: return "bolt.horizontal"
        case .me: return "person.crop.circle"
        }
    }

    var filledSymbol: String {
        switch self {
        case .devices: return "desktopcomputer"
        case .direct: return "bolt.horizontal.fill"
        case .me: return "person.crop.circle.fill"
        }
    }
}

// MARK: - Shell

/// The pre-connect shell: three persistent tabs above a custom tab bar.
///
/// Why a custom bar rather than `TabView`: the shell has to sit *inside*
/// ContentView's `Group`, and a `TabView` there would fight the full-screen
/// takeover that happens once a session is up (`isShowingRemote` replaces the
/// shell entirely). A plain container keeps that one transition in one place.
struct ShellView: View {
    @Binding var settings: AppSettings
    let state: RFBConnectionState
    let qdskState: QDSKConnectionState
    let logLines: [String]
    let onConnect: () -> Void
    let onCancel: () -> Void
    let onRequestConnect: (DirectConnectRequest) -> Void

    @StateObject private var account = AccountModel()
    @State private var tab: ShellTab = .direct
    @State private var showLogin = false

    var body: some View {
        ZStack {
            XTheme.background.ignoresSafeArea()

            Group {
                switch tab {
                case .devices:
                    DevicesPage(account: account,
                                showLogin: $showLogin,
                                onRequestConnect: onRequestConnect)
                case .direct:
                    DirectConnectPage(settings: $settings,
                                      account: account,
                                      state: state,
                                      qdskState: qdskState,
                                      logLines: logLines,
                                      showLogin: $showLogin,
                                      onConnect: onConnect,
                                      onCancel: onCancel,
                                      onRequestConnect: onRequestConnect)
                case .me:
                    MePage(account: account,
                           settings: $settings,
                           logLines: logLines,
                           showLogin: $showLogin)
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            tabBar
        }
        .sheet(isPresented: $showLogin) {
            LoginSheet(account: account)
        }
    }

    private var tabBar: some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(XTheme.separator.opacity(0.6))
                .frame(height: 0.5)

            HStack(spacing: 0) {
                ForEach(ShellTab.allCases) { item in
                    let selected = item == tab
                    Button {
                        guard !selected else { return }
                        withAnimation(.easeOut(duration: 0.15)) { tab = item }
                    } label: {
                        VStack(spacing: 4) {
                            Image(systemName: selected ? item.filledSymbol : item.symbol)
                                .font(.system(size: 22, weight: selected ? .semibold : .regular))
                                .frame(height: 24)
                            Text(item.title)
                                .font(XTheme.Font_.tabLabel)
                        }
                        .foregroundStyle(selected ? XTheme.accent : XTheme.textTertiary)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 10)
                        .padding(.bottom, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(item.title)
                    .accessibilityAddTraits(selected ? [.isSelected] : [])
                }
            }
        }
        .background(.regularMaterial.ignoresSafeArea(edges: .bottom))
    }
}