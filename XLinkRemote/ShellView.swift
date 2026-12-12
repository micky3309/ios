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
    /// 偏好设置面板开着时，底部 tab 仍然可见但点不动（安卓 v58 的
    /// setTabbarBlocked：setEnabled(false) + alpha 0.35）。面板自己不管这个
    /// 状态，两件事都在这里成对发生。
    @State private var showPreferences = false
    /// 安全区高度：在 shell 的坐标空间里量好再传给面板。
    ///
    /// 面板自己拿不到这组数——`ShellView` 的 ZStack 已经在 app 安全区内（背景
    /// 才是 `ignoresSafeArea` 的那一层），所以面板里的 `proxy.safeAreaInsets`
    /// 恒为 0，直接在面板里赌它会让顶部标题贴着状态栏。这里跟面板同一坐标系量，
    /// 传进去就准了。
    @State private var safeInsets = EdgeInsets()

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
                           showLogin: $showLogin,
                           onOpenPreferences: { setPreferences(true) })
                }
            }

            if showPreferences {
                PreferencePanel(settings: $settings,
                                onClose: { setPreferences(false) },
                                safeInsets: safeInsets)
            }
        }
        .background {
            GeometryReader { proxy in
                Color.clear
                    .onAppear { safeInsets = proxy.safeAreaInsets }
                    .onChange(of: proxy.safeAreaInsets) { _, newValue in
                        safeInsets = newValue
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

    private func setPreferences(_ open: Bool) {
        withAnimation(.easeOut(duration: 0.18)) {
            showPreferences = open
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
                    .disabled(showPreferences)
                    .opacity(showPreferences ? 0.35 : 1)
                    .accessibilityLabel(item.title)
                    .accessibilityAddTraits(selected ? [.isSelected] : [])
                }
            }
        }
        .background(.regularMaterial, ignoresSafeAreaEdges: .bottom)
    }
}
