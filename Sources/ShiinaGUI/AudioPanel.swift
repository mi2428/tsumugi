// AUDIO pane: two TUI-style meters plus the two richer graph surfaces.

import AppKit
import SwiftUI
import TsumugiCore

struct AudioPanel: View {
    @Bindable var model: ShiinaAppModel
    let palette: Palette

    var body: some View {
        let microphoneLabel = "MIC"
        // One shared column keeps both bars on the same x origin.
        let labelColumnWidth = MeterMetrics.labelColumnWidth(
            for: [model.primaryAudioLabel, microphoneLabel])
        Panel(
            title: "AUDIO",
            titleColor: palette.dim,
            borderColor: palette.dim,
            background: palette.background
        ) {
            VStack(spacing: 8) {
                MeterRow(
                    label: model.primaryAudioLabel,
                    labelColumnWidth: labelColumnWidth,
                    source: model.primaryAudioSource,
                    color: palette.sourceColor(model.primaryAudioSource),
                    configured: true,
                    palette: palette,
                    audio: model.audio,
                    now: model.now
                )
                MeterRow(
                    label: microphoneLabel,
                    labelColumnWidth: labelColumnWidth,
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
    let labelColumnWidth: CGFloat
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
        HStack(spacing: MeterMetrics.gutter) {
            Text(label)
                .font(Typo.mono(MeterMetrics.labelFontSize, .semibold))
                .tracking(MeterMetrics.labelTracking)
                .foregroundStyle(labelColor)
                .fixedSize()
                .frame(width: labelColumnWidth, alignment: .leading)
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
                    if clipped {
                        Rectangle()
                            .fill(palette.clipping)
                            .frame(width: 2)
                            .frame(maxWidth: .infinity, alignment: .trailing)
                    }
                }
                .clipShape(Rectangle())
            }
            .frame(height: 7)
            Text(String(format: "%.0f%%", display * 100))
                .font(Typo.mono(10))
                .foregroundStyle(stale ? palette.faint : palette.foreground)
                .lineLimit(1)
                .frame(width: MeterMetrics.percentColumnWidth, alignment: .trailing)
            Text(decibels.map { String(format: "%.1f dB", $0) } ?? "-- dB")
                .font(Typo.mono(10))
                .foregroundStyle(clipped ? palette.clipping : palette.dim)
                .lineLimit(1)
                .frame(width: MeterMetrics.decibelColumnWidth, alignment: .trailing)
        }
        .frame(height: 14)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(label) level")
        .accessibilityValue(accessibilityValue)
    }

    private var accessibilityValue: String {
        var parts = [String(format: "%.0f percent", display * 100)]
        if let decibels {
            parts.append(String(format: "%.1f dBFS", decibels))
        } else {
            parts.append("no level")
        }
        if stale { parts.append("stale") }
        if clipped { parts.append("clipping") }
        return parts.joined(separator: ", ")
    }
}

private enum MeterMetrics {
    static let gutter: CGFloat = 10
    static let labelFontSize: CGFloat = 10
    static let labelTracking: CGFloat = 0.8

    // The reading columns reserve their widest values so the flexible bar keeps
    // a constant length while readings change or drop to the stale placeholder.
    static let percentColumnWidth: CGFloat = ceil(layoutWidth(
        "100%", size: labelFontSize, weight: .regular, tracking: 0))
    static let decibelColumnWidth: CGFloat = ceil(layoutWidth(
        "-60.0 dB", size: labelFontSize, weight: .regular, tracking: 0))

    // The widest label sets the shared column so every bar starts at the same x.
    static func labelColumnWidth(for labels: [String]) -> CGFloat {
        labels.reduce(0) { width, label in
            max(width, inkWidth(
                label, size: labelFontSize, weight: .semibold, tracking: labelTracking))
        }
    }

    // Ink width excludes the trailing tracking advance so a leading label ends
    // exactly at its column edge and the shared gutter stays visually 10 points.
    private static func inkWidth(
        _ text: String,
        size: CGFloat,
        weight: NSFont.Weight,
        tracking: CGFloat
    ) -> CGFloat {
        layoutWidth(text, size: size, weight: weight, tracking: tracking) - tracking
    }

    private static func layoutWidth(
        _ text: String,
        size: CGFloat,
        weight: NSFont.Weight,
        tracking: CGFloat
    ) -> CGFloat {
        let font = NSFont.monospacedSystemFont(ofSize: size, weight: weight)
        var attributes: [NSAttributedString.Key: Any] = [.font: font]
        if tracking > 0 { attributes[.kern] = tracking }
        return NSAttributedString(string: text, attributes: attributes).size().width
    }
}
