import SwiftUI

/// Connection self-test sheet.
///
/// WHY THIS FILE IS SO SHORT
///   The old single-form `ConnectView` was replaced by the three-page shell
///   (`ShellView`: 设备 / 直接连接 / 我的). Nothing was dropped in that move:
///   protocol picker, address + port, password/connection code, 记住口令,
///   connect state, DES self-test and the connection log all live on
///   `DirectConnectPage` / `MePage` now. The self-test sheet is the only piece
///   with no natural page of its own, so it stays here and is presented from
///   the diagnostics card on the 直接连接 page.
struct SelfTestSheet: View {
    let results: [VNCAuthSelfTest.Result]

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if results.isEmpty {
                    Text("没有结果")
                        .foregroundStyle(XTheme.textSecondary)
                } else {
                    ForEach(Array(results.enumerated()), id: \.offset) { _, item in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Image(systemName: item.passed
                                      ? "checkmark.circle.fill"
                                      : "xmark.circle.fill")
                                    .foregroundStyle(item.passed ? XTheme.success : XTheme.danger)
                                Text(item.name)
                                    .font(XTheme.Font_.body)
                            }
                            Text(item.detail)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(XTheme.textSecondary)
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
                        .tint(XTheme.accent)
                }
            }
        }
    }
}