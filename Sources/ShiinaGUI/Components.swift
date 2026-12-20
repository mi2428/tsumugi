// Shared CUI-style chrome: square panels with a title sitting on the top
// border, chart cards, chips, badges, and action buttons.

import SwiftUI

enum Typo {
    static func mono(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }
}

struct Panel<Content: View>: View {
    let title: String
    let titleColor: Color
    let borderColor: Color
    let background: Color
    let content: Content

    init(
        title: String,
        titleColor: Color,
        borderColor: Color,
        background: Color,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.titleColor = titleColor
        self.borderColor = borderColor
        self.background = background
        self.content = content()
    }

    var body: some View {
        content
            .padding(12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(background)
            .overlay(Rectangle().strokeBorder(borderColor, lineWidth: 1))
            .overlay(alignment: .topLeading) {
                Text(title)
                    .font(Typo.mono(10, .medium))
                    .tracking(1.4)
                    .foregroundStyle(titleColor)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(background)
                    .offset(x: 12, y: -7)
            }
    }
}

struct ChartCard<Content: View, Accessory: View>: View {
    let title: String
    let subtitle: String?
    let palette: Palette
    let accessory: Accessory
    let content: Content

    init(
        title: String,
        subtitle: String? = nil,
        palette: Palette,
        @ViewBuilder accessory: () -> Accessory,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.subtitle = subtitle
        self.palette = palette
        self.accessory = accessory()
        self.content = content()
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text(title)
                    .font(Typo.mono(10, .medium))
                    .tracking(1.2)
                    .foregroundStyle(palette.faint)
                if let subtitle {
                    Text(subtitle)
                        .font(Typo.mono(9))
                        .foregroundStyle(palette.faint.opacity(0.75))
                        .lineLimit(1)
                }
                Spacer(minLength: 2)
                accessory
            }
            .padding(.horizontal, 10)
            .frame(height: 26)
            Rectangle()
                .fill(palette.surface)
                .frame(height: 1)
            content
                .padding(8)
        }
        .background(palette.backgroundAlt)
        .overlay(Rectangle().strokeBorder(palette.surface, lineWidth: 1))
    }
}

struct Chip: View {
    let label: String
    let active: Bool
    let activeFill: Color
    let activeText: Color
    let palette: Palette
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(label)
                .font(Typo.mono(9, .medium))
                .tracking(0.8)
                .foregroundStyle(active ? activeText : palette.dim)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(active ? activeFill : Color.clear)
                .overlay(
                    Rectangle().strokeBorder(
                        active ? activeFill : palette.border,
                        lineWidth: 1
                    )
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

struct Badge: View {
    let text: String
    let foreground: Color
    let background: Color

    var body: some View {
        Text(text)
            .font(Typo.mono(9, .semibold))
            .tracking(0.6)
            .foregroundStyle(foreground)
            .padding(.horizontal, 3)
            .padding(.vertical, 1)
            .background(background)
            .frame(minWidth: 30)
    }
}

struct ActionButton: View {
    let label: String
    let palette: Palette
    var prominent: Bool = false
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            Text(label)
                .font(Typo.mono(10, .medium))
                .tracking(0.9)
                .foregroundStyle(
                    prominent ? palette.background : palette.foreground
                )
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(prominent ? palette.accent : palette.surface)
                .overlay(
                    Rectangle().strokeBorder(
                        prominent ? palette.accent : palette.border,
                        lineWidth: 1
                    )
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(isEnabled ? 1 : 0.4)
        .accessibilityLabel(label)
    }
}

struct LegendDot: View {
    let label: String
    let color: Color
    let palette: Palette

    var body: some View {
        HStack(spacing: 4) {
            Rectangle()
                .fill(color)
                .frame(width: 6, height: 6)
            Text(label)
                .font(Typo.mono(9))
                .tracking(0.5)
                .foregroundStyle(palette.dim)
        }
    }
}

func blinkOn(_ date: Date, period: TimeInterval = 0.55) -> Bool {
    Int(date.timeIntervalSinceReferenceDate / period) % 2 == 0
}
