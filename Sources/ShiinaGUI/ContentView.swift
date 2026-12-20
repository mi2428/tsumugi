// Root layout: TUI pane grammar, with the AUDIO pane carrying the richer
// graphs and the TRANSCRIPT pane becoming a scrollable feed.

import AppKit
import SwiftUI

public struct ContentView: View {
    @Bindable var model: ShiinaAppModel
    @Environment(\.colorScheme) private var colorScheme

    public init(model: ShiinaAppModel) {
        self.model = model
    }

    public var body: some View {
        let palette = Palette.resolve(theme: model.options.theme, colorScheme: colorScheme)
        GeometryReader { geometry in
            let horizontalPadding: CGFloat = 14
            let verticalPadding: CGFloat = 12
            let statusHeight: CGFloat = 24
            let gap: CGFloat = 10
            let usable = max(
                0,
                geometry.size.height - verticalPadding * 2 - statusHeight - gap
            )
            let audioHeight = min(max(usable * 0.40, 248), 360)

            ZStack {
                palette.background
                    .ignoresSafeArea()
                VStack(spacing: 0) {
                    VStack(spacing: gap) {
                        AudioPanel(model: model, palette: palette)
                            .frame(height: audioHeight)
                        TranscriptPanel(model: model, palette: palette)
                    }
                    StatusBar(model: model, palette: palette)
                        .frame(height: statusHeight)
                }
                .padding(.horizontal, horizontalPadding)
                .padding(.vertical, verticalPadding)

                if model.hasErrorCard {
                    Color.black
                        .opacity(palette.isDark ? 0.45 : 0.25)
                        .ignoresSafeArea()
                    SetupCard(model: model, palette: palette)
                }
            }
        }
        .frame(minWidth: 900, minHeight: 620)
        .background(palette.background)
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
