// Custom window chrome: the native titlebar is transparent and hidden, so the
// status strip lives in a bar at the top edge of the window, the state label is
// the transport control, and the empty parts of that bar drag the window.

import AppKit
import SwiftUI

struct WindowChrome: View {
    @Bindable var model: ShiinaAppModel
    let palette: Palette

    private let trafficLightInset: CGFloat = 78

    private var stateColor: Color {
        switch model.state {
        case .running: return palette.error
        case .preparing, .stopping: return palette.warn
        case .failed: return palette.error
        case .finished: return palette.dim
        case .idle: return palette.faint
        }
    }

    // The state label is the transport control, so its description names the
    // action a click performs in the current state.
    private var transportActionLabel: String {
        if model.state == .stopping { return "Waiting for the session to stop" }
        if model.canStop { return "Stop recording" }
        if model.needsAssets { return "Install speech assets" }
        if model.state == .failed { return "Retry the session" }
        return "Start recording"
    }

    private var transportHelp: String {
        if model.canStop { return "Stop the current session." }
        if model.needsAssets { return "Install the speech assets before starting." }
        if model.state == .failed { return "Retry the failed session." }
        return "Start a session."
    }

    private var diarizationShown: Bool {
        model.options.diarization == .streaming && model.diarizationActive
    }

    private func runTransport() async {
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

    private var metadataText: String {
        var parts = ["· \(model.options.localeIdentifier)", "· \(model.micLabel)"]
        if diarizationShown {
            parts.append("· DIAR")
        }
        return parts.joined(separator: " ")
    }

    var body: some View {
        HStack(spacing: 8) {
            Button {
                Task { await runTransport() }
            } label: {
                HStack(spacing: 8) {
                    Circle()
                        .fill(stateColor)
                        .frame(width: 6, height: 6)
                    Text(model.stateLabel)
                        .font(Typo.mono(10, .semibold))
                        .tracking(0.8)
                        .foregroundStyle(stateColor)
                        .lineLimit(1)
                        .fixedSize()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(model.isBusy || model.isInstallingAssets || model.state == .stopping)
            .accessibilityLabel(transportActionLabel)
            .help(transportHelp)
            Text(model.elapsedText)
                .font(Typo.mono(10))
                .foregroundStyle(palette.dim)
                .lineLimit(1)
                .fixedSize()
            Text("│")
                .font(Typo.mono(9))
                .foregroundStyle(palette.surfaceAlt)
                .fixedSize()

            Text(model.routeLabel)
                .font(Typo.mono(10))
                .foregroundStyle(palette.dim)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(minWidth: 60, alignment: .leading)
            Text(metadataText)
                .font(Typo.mono(10))
                .foregroundStyle(palette.faint)
                .lineLimit(1)
                .fixedSize()

            Spacer(minLength: 6)

            if model.errorMessage != nil && !model.hasErrorCard {
                Text("! ERROR")
                    .font(Typo.mono(9, .semibold))
                    .foregroundStyle(palette.error)
                    .lineLimit(1)
                    .fixedSize()
                    .help(model.errorMessage ?? "")
            }
            if model.gapCount > 0 {
                Text("\(model.gapCount) GAP")
                    .font(Typo.mono(10))
                    .foregroundStyle(palette.warn)
                    .lineLimit(1)
                    .fixedSize()
            }
            Text("\(model.segmentsTotal) SEG")
                .font(Typo.mono(10))
                .foregroundStyle(palette.faint)
                .lineLimit(1)
                .fixedSize()
        }
        .padding(.leading, trafficLightInset)
        .padding(.trailing, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            Rectangle()
                .fill(palette.background)
                .gesture(WindowDragGesture())
        }
    }
}

// Points the hosting window at the palette and hides the native title so the
// custom chrome reads as the only header.
struct WindowConfigurator: NSViewRepresentable {
    let palette: Palette

    func makeNSView(context: Context) -> NSView {
        let view = WindowConfiguratorView()
        DispatchQueue.main.async {
            configure(view)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async {
            configure(nsView)
        }
    }

    private func configure(_ view: NSView) {
        guard let window = view.window else { return }
        window.title = "shiina"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.styleMask.insert(.fullSizeContentView)
        window.backgroundColor = NSColor(palette.background)
        window.isOpaque = true
        window.isMovableByWindowBackground = false
    }
}

// The representable exists only to reach the window, so it stays out of hit
// testing and leaves drag and click handling to the SwiftUI layer.
private final class WindowConfiguratorView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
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
