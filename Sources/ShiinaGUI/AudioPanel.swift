// AUDIO pane: two TUI-style meters plus the two richer graph surfaces.

import SwiftUI
import TsumugiCore

struct AudioPanel: View {
    @Bindable var model: ShiinaAppModel
    let palette: Palette

    var body: some View {
        Panel(
            title: "AUDIO",
            titleColor: palette.dim,
            borderColor: palette.dim,
            background: palette.background
        ) {
            VStack(spacing: 8) {
                MeterRow(
                    label: model.primaryAudioLabel,
                    source: model.primaryAudioSource,
                    color: palette.sourceColor(model.primaryAudioSource),
                    configured: true,
                    palette: palette,
                    audio: model.audio,
                    now: model.now
                )
                MeterRow(
                    label: "MIC",
                    source: .microphone,
                    color: palette.sourceColor(.microphone),
                    configured: model.options.microphoneDeviceUID != nil,
                    palette: palette,
                    audio: model.audio,
                    now: model.now
                )
                GeometryReader { geometry in
                    let gap: CGFloat = 10
                    let powerWidth = max(220, (geometry.size.width - gap) * 0.56)
                    HStack(spacing: gap) {
                        PowerChart(model: model, palette: palette)
                            .frame(width: powerWidth)
                        SpectrumChart(model: model, palette: palette)
                    }
                }
            }
        }
    }
}

private struct MeterRow: View {
    let label: String
    let source: AudioSourceKind
    let color: Color
    let configured: Bool
    let palette: Palette
    let audio: AudioTelemetryStore
    let now: Date

    private var meter: AudioMeterState? { audio.meter(source) }
    private var stale: Bool { !configured || audio.isStale(source, now: now) }
    private var display: Double { stale ? 0 : (meter?.display ?? 0) }
    private var peak: Double { stale ? 0 : (meter?.peak ?? 0) }
    private var decibels: Double? { stale ? nil : meter?.lastRmsDbfs }
    private var clipped: Bool { configured && (meter?.clipped ?? false) }
    private var barColor: Color { stale ? palette.stale : color }
    private var labelColor: Color { stale ? palette.faint : color }

    var body: some View {
        HStack(spacing: 8) {
            Text(label)
                .font(Typo.mono(10, .semibold))
                .tracking(0.8)
                .foregroundStyle(labelColor)
                .frame(width: 54, alignment: .leading)
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Rectangle()
                        .fill(palette.surface)
                    Rectangle()
                        .fill(barColor)
                        .frame(width: max(0, geometry.size.width * display))
                    if peak > 0.02 {
                        Rectangle()
                            .fill(palette.peakHold)
                            .frame(width: 1)
                            .offset(x: min(geometry.size.width - 1, geometry.size.width * peak))
                    }
                }
                .clipShape(Rectangle())
            }
            .frame(height: 7)
            Text(String(format: "%3.0f%%", display * 100))
                .font(Typo.mono(10))
                .foregroundStyle(stale ? palette.faint : palette.foreground)
                .frame(width: 38, alignment: .trailing)
            Text(decibels.map { String(format: "%6.1f dB", $0) } ?? "    -- dB")
                .font(Typo.mono(10))
                .foregroundStyle(palette.dim)
                .frame(width: 72, alignment: .trailing)
            Text(clipped ? "CLIP" : "    ")
                .font(Typo.mono(9, .semibold))
                .foregroundStyle(palette.clipping)
                .frame(width: 30, alignment: .leading)
        }
        .frame(height: 14)
    }
}
