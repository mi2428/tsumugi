// One-line status strip in the TUI's grammar: state, elapsed, route, counts,
// and the only transport control.

import SwiftUI

struct StatusBar: View {
    @Bindable var model: ShiinaAppModel
    let palette: Palette

    private var stateColor: Color {
        switch model.state {
        case .running: return palette.error
        case .preparing, .stopping: return palette.warn
        case .failed: return palette.error
        case .finished: return palette.dim
        case .idle: return palette.faint
        }
    }

    private var controlLabel: String {
        if model.state == .stopping { return "WAIT" }
        if model.canStop { return "STOP" }
        if model.needsAssets { return "INSTALL" }
        if model.state == .failed { return "RETRY" }
        return "START"
    }

    private var controlProminent: Bool { !model.canStop }

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(stateColor)
                .frame(width: 6, height: 6)
                .opacity(
                    model.state == .running && !model.options.reducedMotion
                        ? (blinkOn(model.now) ? 1 : 0.3) : 1
                )
            Text(model.stateLabel)
                .font(Typo.mono(10, .semibold))
                .tracking(0.8)
                .foregroundStyle(stateColor)
            Text(model.elapsedText)
                .font(Typo.mono(10))
                .foregroundStyle(palette.dim)
            Text("│")
                .font(Typo.mono(9))
                .foregroundStyle(palette.surfaceAlt)

            Text(model.routeLabel)
                .font(Typo.mono(10))
                .foregroundStyle(palette.dim)
                .lineLimit(1)
                .truncationMode(.middle)
            Text(
                "· \(model.options.localeIdentifier) · \(model.micLabel) · \(model.diarizationLabel)"
            )
            .font(Typo.mono(10))
            .foregroundStyle(palette.faint)
            .lineLimit(1)

            Spacer(minLength: 6)

            if model.errorMessage != nil && !model.hasErrorCard {
                Text("! ERROR")
                    .font(Typo.mono(9, .semibold))
                    .foregroundStyle(palette.error)
                    .help(model.errorMessage ?? "")
            }
            if model.gapCount > 0 {
                Text("\(model.gapCount) GAP")
                    .font(Typo.mono(10))
                    .foregroundStyle(palette.warn)
            }
            Text("\(model.segmentsTotal) SEG")
                .font(Typo.mono(10))
                .foregroundStyle(palette.faint)
            if !model.hasErrorCard {
                ActionButton(
                    label: controlLabel,
                    palette: palette,
                    prominent: controlProminent
                ) {
                    Task {
                        if model.canStop {
                            await model.stopSession()
                        } else if model.needsAssets {
                            await model.installAssets()
                        } else if model.state == .failed {
                            await model.restartSession()
                        } else {
                            await model.startSession()
                        }
                    }
                }
                .disabled(model.isBusy || model.isInstallingAssets || model.state == .stopping)
            }
            Text(palette.isDark ? "MOCHA" : "LATTE")
                .font(Typo.mono(9))
                .tracking(0.8)
                .foregroundStyle(palette.faint)
        }
        .padding(.horizontal, 2)
        .frame(height: 24)
        .frame(maxWidth: .infinity)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(palette.surface)
                .frame(height: 1)
        }
    }
}

struct SetupCard: View {
    @Bindable var model: ShiinaAppModel
    let palette: Palette

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text(model.setupTitle)
                    .font(Typo.mono(11, .semibold))
                    .tracking(1.2)
                    .foregroundStyle(palette.error)
                Spacer()
                if let code = model.errorCodeLabel {
                    Text(code)
                        .font(Typo.mono(9))
                        .foregroundStyle(palette.faint)
                }
            }
            Text(model.errorMessage ?? "Unknown error")
                .font(Typo.mono(12))
                .foregroundStyle(palette.foreground)
                .fixedSize(horizontal: false, vertical: true)
            if let hint = model.setupHint {
                Text(hint)
                    .font(Typo.mono(9))
                    .foregroundStyle(palette.dim)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if model.isInstallingAssets {
                VStack(alignment: .leading, spacing: 4) {
                    ProgressView(value: model.assetProgress ?? 0)
                        .progressViewStyle(.linear)
                        .tint(palette.accent)
                    Text(
                        String(
                            format: "INSTALLING ASSETS  %.0f%%",
                            (model.assetProgress ?? 0) * 100
                        )
                    )
                    .font(Typo.mono(9))
                    .foregroundStyle(palette.dim)
                }
            }
            HStack(spacing: 8) {
                if model.needsAssets {
                    ActionButton(
                        label: "INSTALL SPEECH ASSETS",
                        palette: palette,
                        prominent: true
                    ) {
                        Task { await model.installAssets() }
                    }
                    .disabled(model.isInstallingAssets)
                }
                if model.showsPrivacyButton {
                    ActionButton(label: "OPEN SYSTEM SETTINGS", palette: palette) {
                        model.openPrivacySettings()
                    }
                }
                if !model.needsAssets {
                    ActionButton(label: "RETRY", palette: palette, prominent: true) {
                        Task { await model.retry() }
                    }
                    .disabled(model.isBusy || model.isInstallingAssets || model.state == .stopping)
                }
                ActionButton(label: "DISMISS", palette: palette) {
                    model.dismissErrorCard()
                }
            }
        }
        .padding(18)
        .frame(width: 660)
        .background(palette.backgroundAlt)
        .overlay(Rectangle().strokeBorder(palette.error, lineWidth: 1))
    }
}
