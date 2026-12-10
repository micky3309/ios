import SwiftUI
import UIKit

// MARK: - Design tokens
//
// One place for the visual language of the pre-connect shell, so the three
// pages cannot drift apart (an iOS client that mixes ad-hoc paddings and greys
// reads as three apps stapled together). Everything here is semantic: system
// colours already adapt to light/dark and to accessibility settings such as
// Increase Contrast, so no page needs to branch on colour scheme.
enum XTheme {

    // MARK: Colour

    static let background = Color(uiColor: .systemGroupedBackground)
    static let surface = Color(uiColor: .secondarySystemGroupedBackground)
    static let surfaceSunken = Color(uiColor: .tertiarySystemGroupedBackground)

    /// Brand accent. Pure `Color.blue` is too bright on a dark background and
    /// too pale on white, so the accent is resolved per interface style.
    static let accent = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.47, green: 0.56, blue: 1.00, alpha: 1)
            : UIColor(red: 0.23, green: 0.33, blue: 0.92, alpha: 1)
    })
    static let success = Color(uiColor: .systemGreen)
    static let warning = Color(uiColor: .systemOrange)
    static let danger = Color(uiColor: .systemRed)

    static let textPrimary = Color.primary
    static let textSecondary = Color.secondary
    static let textTertiary = Color(uiColor: .tertiaryLabel)
    static let separator = Color(uiColor: .separator)

    // MARK: Spacing / radius

    enum Space {
        static let xs: CGFloat = 4
        static let s: CGFloat = 8
        static let m: CGFloat = 12
        static let l: CGFloat = 16
        static let xl: CGFloat = 20
        static let xxl: CGFloat = 28
    }

    enum Radius {
        static let card: CGFloat = 16
        static let control: CGFloat = 12
    }

    // MARK: Type

    enum Font_ {
        static let pageTitle = Font.system(size: 30, weight: .bold)
        static let pageSubtitle = Font.system(size: 14, weight: .regular)
        static let section = Font.system(size: 12, weight: .semibold)
        static let cardTitle = Font.system(size: 16, weight: .semibold)
        static let body = Font.system(size: 15, weight: .regular)
        static let control = Font.system(size: 16, weight: .medium)
        static let caption = Font.system(size: 12, weight: .regular)
        static let badge = Font.system(size: 11, weight: .semibold)
        static let mono = Font.system(size: 15, weight: .regular, design: .monospaced)
        static let code = Font.system(size: 28, weight: .semibold, design: .monospaced)
        static let tabLabel = Font.system(size: 11, weight: .medium)
        static let button = Font.system(size: 16, weight: .semibold)
    }
}

// MARK: - Card

/// A rounded surface holding one topic. Cards are the only container in the
/// shell: nested boxes and list-group styling on top of cards is what makes
/// connection forms look dated.
struct XCard<Content: View>: View {
    var padding: CGFloat = XTheme.Space.l
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: XTheme.Space.m) {
            content
        }
        .padding(padding)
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
}

// MARK: - Page header

struct XPageHeader: View {
    let title: String
    let subtitle: String

    var body: some View {
        VStack(alignment: .leading, spacing: XTheme.Space.xs) {
            Text(title)
                .font(XTheme.Font_.pageTitle)
                .foregroundStyle(XTheme.textPrimary)
            Text(subtitle)
                .font(XTheme.Font_.pageSubtitle)
                .foregroundStyle(XTheme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, XTheme.Space.s)
    }
}

// MARK: - Small pieces

struct XSectionLabel: View {
    let text: String
    var body: some View {
        Text(text)
            .font(XTheme.Font_.section)
            .foregroundStyle(XTheme.textTertiary)
            .textCase(.uppercase)
            .kerning(0.6)
    }
}

struct XStatusDot: View {
    let on: Bool
    var body: some View {
        Circle()
            .fill(on ? XTheme.success : XTheme.textTertiary.opacity(0.6))
            .frame(width: 8, height: 8)
    }
}

struct XBadge: View {
    enum Tone { case neutral, accent, success, warning, danger }
    let text: String
    var tone: Tone = .neutral

    private var color: Color {
        switch tone {
        case .neutral: return XTheme.textSecondary
        case .accent: return XTheme.accent
        case .success: return XTheme.success
        case .warning: return XTheme.warning
        case .danger: return XTheme.danger
        }
    }

    var body: some View {
        Text(text)
            .font(XTheme.Font_.badge)
            .foregroundStyle(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(
                Capsule(style: .continuous).fill(color.opacity(0.14))
            )
    }
}

/// Label above a form control. Kept separate from the control so the label can
/// shrink while the control keeps a full-width hit target.
struct XFieldLabel: View {
    let text: String
    var body: some View {
        Text(text)
            .font(XTheme.Font_.caption)
            .foregroundStyle(XTheme.textSecondary)
    }
}

// MARK: - Buttons

struct XPrimaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(XTheme.Font_.button)
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .frame(height: 48)
            .background(
                RoundedRectangle(cornerRadius: XTheme.Radius.control, style: .continuous)
                    .fill(XTheme.accent.opacity(configuration.isPressed ? 0.82 : 1))
            )
            .scaleEffect(configuration.isPressed ? 0.99 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

struct XSecondaryButtonStyle: ButtonStyle {
    var tint: Color = XTheme.accent
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(XTheme.Font_.control)
            .foregroundStyle(tint)
            .frame(maxWidth: .infinity)
            .frame(height: 44)
            .background(
                RoundedRectangle(cornerRadius: XTheme.Radius.control, style: .continuous)
                    .fill(tint.opacity(configuration.isPressed ? 0.18 : 0.10))
            )
    }
}

/// A row that behaves like a link: title on the left, chevron on the right.
struct XLinkRow: View {
    let title: String
    var detail: String? = nil
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: XTheme.Space.s) {
                Text(title)
                    .font(XTheme.Font_.body)
                    .foregroundStyle(XTheme.textPrimary)
                Spacer(minLength: XTheme.Space.s)
                if let detail {
                    Text(detail)
                        .font(XTheme.Font_.caption)
                        .foregroundStyle(XTheme.textTertiary)
                }
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(XTheme.textTertiary)
            }
            .contentShape(Rectangle())
            .frame(minHeight: 44)
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Segmented control

/// Two mutually exclusive modes on one page. Deliberately custom rather than
/// `Picker(.segmented)`: the shell needs the selected pill to carry the accent
/// fill on both light and dark backgrounds, which the system control does not
/// do consistently.
struct XSegmented: View {
    struct Item: Identifiable {
        let id: String
        let title: String
        var symbol: String? = nil
    }

    let items: [Item]
    @Binding var selection: String

    var body: some View {
        HStack(spacing: 4) {
            ForEach(items) { item in
                let selected = item.id == selection
                Button {
                    guard !selected else { return }
                    withAnimation(.easeOut(duration: 0.16)) {
                        selection = item.id
                    }
                } label: {
                    HStack(spacing: 6) {
                        if let symbol = item.symbol {
                            Image(systemName: symbol)
                                .font(.system(size: 13, weight: .semibold))
                        }
                        Text(item.title)
                            .font(.system(size: 14, weight: .semibold))
                    }
                    .foregroundStyle(selected ? Color.white : XTheme.textSecondary)
                    .frame(maxWidth: .infinity)
                    .frame(height: 38)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(selected ? XTheme.accent : Color.clear)
                    )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(4)
        .background(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(XTheme.surfaceSunken)
        )
    }
}

// MARK: - Inline message

/// Non-blocking feedback (login failure, empty device list, server complaint).
/// Errors that need a decision use `.alert` instead; everything else lands here
/// so the form stays visible while the user fixes the input.
struct XMessageCard: View {
    enum Tone { case info, warning, danger }
    let text: String
    var tone: Tone = .info

    private var color: Color {
        switch tone {
        case .info: return XTheme.accent
        case .warning: return XTheme.warning
        case .danger: return XTheme.danger
        }
    }

    private var symbol: String {
        switch tone {
        case .info: return "info.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .danger: return "xmark.octagon.fill"
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: XTheme.Space.s) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(color)
                .padding(.top, 1)
            Text(text)
                .font(XTheme.Font_.caption)
                .foregroundStyle(XTheme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(XTheme.Space.m)
        .background(
            RoundedRectangle(cornerRadius: XTheme.Radius.control, style: .continuous)
                .fill(color.opacity(0.10))
        )
    }
}

// MARK: - Text field chrome

/// Shared look for the shell's text fields, so host/port/code inputs line up
/// pixel-for-pixel across the three pages.
struct XFieldBackground: ViewModifier {
    func body(content: Content) -> some View {
        content
            .font(XTheme.Font_.body)
            .padding(.horizontal, XTheme.Space.m)
            .frame(height: 44)
            .background(
                RoundedRectangle(cornerRadius: XTheme.Radius.control, style: .continuous)
                    .fill(XTheme.surfaceSunken)
            )
            .overlay(
                RoundedRectangle(cornerRadius: XTheme.Radius.control, style: .continuous)
                    .strokeBorder(XTheme.separator.opacity(0.55), lineWidth: 0.5)
            )
    }
}

extension View {
    func xField() -> some View { modifier(XFieldBackground()) }
}