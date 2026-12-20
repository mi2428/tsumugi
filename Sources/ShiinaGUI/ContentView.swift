// Root layout: custom window chrome at the top edge, then the TUI pane
// grammar, with the AUDIO pane carrying the richer graphs and the TRANSCRIPT
// pane becoming a scrollable feed.

import AppKit
import SwiftUI

public struct ContentView: View {
    @Bindable var model: ShiinaAppModel
    @Environment(\.colorScheme) private var colorScheme

    private static let chromeHeight: CGFloat = 31
    private static let chromeRule: CGFloat = 1
    private static let horizontalPadding: CGFloat = 14
    private static let verticalPadding: CGFloat = 12
    private static let gap: CGFloat = 10

    public init(model: ShiinaAppModel) {
        self.model = model
    }

    public var body: some View {
        let palette = Palette.resolve(theme: model.options.theme, colorScheme: colorScheme)
        GeometryReader { geometry in
            let usable = max(
                0,
                geometry.size.height
                    - Self.chromeHeight
                    - Self.chromeRule
                    - Self.verticalPadding * 2
                    - Self.gap
            )
            let audioHeight = min(max(usable * 0.40, 248), 360)

            ZStack {
                palette.background
                    .ignoresSafeArea()
                VStack(spacing: 0) {
                    WindowChrome(model: model, palette: palette)
                        .frame(height: Self.chromeHeight)
                    Rectangle()
                        .fill(palette.surface)
                        .frame(height: Self.chromeRule)
                    VStack(spacing: Self.gap) {
                        AudioPanel(model: model, palette: palette)
                            .frame(height: audioHeight)
                        TranscriptPanel(model: model, palette: palette)
                    }
                    .padding(.horizontal, Self.horizontalPadding)
                    .padding(.vertical, Self.verticalPadding)
                }

                if model.hasErrorCard {
                    Color.black
                        .opacity(palette.isDark ? 0.45 : 0.25)
                        .ignoresSafeArea()
                    SetupCard(model: model, palette: palette)
                }
            }
            .overlay(Rectangle().strokeBorder(palette.border, lineWidth: 1))
        }
        .frame(minWidth: 900, minHeight: 620)
        .ignoresSafeArea(.container, edges: .top)
        .background {
            palette.background.ignoresSafeArea()
        }
        .background {
            WindowConfigurator(palette: palette)
        }
        .tint(palette.accent)
        .preferredColorScheme(preferredScheme)
        .onAppear {
            NSApp.appearance = model.options.theme.appearance
        }
        .task {
            await model.startSession()
        }
    }

    private var preferredScheme: ColorScheme? {
        switch model.options.theme {
        case .mocha: return .dark
        case .latte: return .light
        case .auto: return nil
        }
    }
}
