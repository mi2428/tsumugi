// Real-time FFT bars with peak holds, source switching, and a hover readout.
// Bins are the library's linear bands over 0..Nyquist; the axis labels use the
// capture rate carried by SpectrumReading.

import SwiftUI
import TsumugiCore

struct SpectrumChart: View {
    @Bindable var model: ShiinaAppModel
    let palette: Palette
    @State private var hover: CGPoint?

    private var source: AudioSourceKind { model.selectedSpectrumSource }
    private var frame: SpectrumFrame? { model.audio.spectrum(source) }
    private var sourceLabel: String { source.shiinaBadge }
    private var nyquist: Double {
        (frame?.sampleRate ?? model.audioFormats[source]?.sampleRate ?? 48_000) / 2
    }
    private var nyquistLabel: String {
        nyquist >= 1000
            ? String(format: "%.0f kHz", nyquist / 1000)
            : String(format: "%.0f Hz", nyquist)
    }

    var body: some View {
        ChartCard(
            title: "SPECTRUM",
            subtitle: frame.map { "0–\(nyquistLabel) · \($0.bins.count) bands · dB" }
                ?? "0–\(nyquistLabel) · dB",
            palette: palette,
            accessory: {
                HStack(spacing: 4) {
                    ForEach(model.spectrumSources, id: \.rawValue) { option in
                        let active = option == source
                        Chip(
                            label: option.shiinaBadge,
                            active: active,
                            activeFill: palette.sourceColor(option),
                            activeText: palette.chipTextColor(option),
                            palette: palette
                        ) {
                            model.selectedSpectrumSource = option
                        }
                    }
                }
            },
            content: {
                GeometryReader { _ in
                    Canvas { context, size in
                        draw(context: &context, size: size)
                    }
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let point):
                            hover = point
                        case .ended:
                            hover = nil
                        }
                    }
                }
            }
        )
    }

    private func draw(context: inout GraphicsContext, size: CGSize) {
        let plot = CGRect(
            x: 4,
            y: 6,
            width: max(1, size.width - 34),
            height: max(1, size.height - 22)
        )
        drawGrid(context: &context, plot: plot)
        guard let frame, !frame.display.isEmpty else {
            drawCentered("WAITING FOR SPECTRUM", in: plot, context: &context)
            return
        }
        let count = frame.display.count
        let step = plot.width / CGFloat(max(count, 1))
        let stale = model.audio.isStale(source, now: model.now)
        let color = palette.sourceColor(source).opacity(stale ? 0.35 : 1)
        let peakColor = palette.dim.opacity(stale ? 0.25 : 0.7)
        let scaledValues = frame.display.map(scaled)
        let hasSignal = scaledValues.contains { $0 > 0.02 }

        for index in frame.display.indices {
            let value = scaledValues[index]
            let peak = scaled(frame.peaks[index])
            let barHeight = CGFloat(value) * plot.height
            let barX = plot.minX + CGFloat(index) * step
            let barRect = CGRect(
                x: barX + 0.5,
                y: plot.maxY - barHeight,
                width: max(1, step - 1),
                height: barHeight
            )
            context.fill(Path { path in path.addRect(barRect) }, with: .color(color))
            if peak > value + 0.01 {
                let capRect = CGRect(
                    x: barX + 0.5,
                    y: plot.maxY - CGFloat(peak) * plot.height,
                    width: max(1, step - 1),
                    height: 1.5
                )
                context.fill(Path { path in path.addRect(capRect) }, with: .color(peakColor))
            }
        }

        if !hasSignal {
            drawCentered(model.isLive ? "SILENCE" : "NO SIGNAL", in: plot, context: &context)
        }

        if let hover, plot.contains(hover) {
            drawHover(
                plot: plot,
                step: step,
                count: count,
                hover: hover,
                frame: frame,
                size: size,
                context: &context
            )
        }
    }

    private func drawGrid(context: inout GraphicsContext, plot: CGRect) {
        let stroke = GraphicsContext.Shading.color(palette.surface.opacity(0.75))
        for (fraction, label) in [(0.5, "-30"), (1.0, "0")] {
            let lineY = plot.maxY - CGFloat(fraction) * plot.height
            var line = Path()
            line.move(to: CGPoint(x: plot.minX, y: lineY))
            line.addLine(to: CGPoint(x: plot.maxX, y: lineY))
            context.stroke(line, with: stroke, lineWidth: 1)
            context.draw(
                Text(label)
                    .font(Typo.mono(10))
                    .foregroundStyle(palette.faint),
                at: CGPoint(x: plot.maxX + 5, y: lineY),
                anchor: .leading
            )
        }
        var baseline = Path()
        baseline.move(to: CGPoint(x: plot.minX, y: plot.maxY))
        baseline.addLine(to: CGPoint(x: plot.maxX, y: plot.maxY))
        context.stroke(baseline, with: .color(palette.surfaceAlt), lineWidth: 1)

        let labels: [(String, CGFloat)] = [
            ("0", 0),
            (formatHz(nyquist * 0.25), 0.25),
            (formatHz(nyquist * 0.5), 0.5),
            (formatHz(nyquist * 0.75), 0.75),
            (formatHz(nyquist), 1)
        ]
        for (label, fraction) in labels {
            let labelX = plot.minX + plot.width * fraction
            let anchor: UnitPoint =
                fraction <= 0
                ? .topLeading : (fraction >= 1 ? .topTrailing : .top)
            context.draw(
                Text(label)
                    .font(Typo.mono(10))
                    .foregroundStyle(palette.faint),
                at: CGPoint(x: labelX, y: plot.maxY + 3),
                anchor: anchor
            )
        }
    }

    private func drawHover(
        plot: CGRect,
        step: CGFloat,
        count: Int,
        hover: CGPoint,
        frame: SpectrumFrame,
        size: CGSize,
        context: inout GraphicsContext
    ) {
        let index = min(max(Int((hover.x - plot.minX) / max(step, 1)), 0), count - 1)
        let barX = plot.minX + CGFloat(index) * step
        let highlight = CGRect(
            x: barX,
            y: plot.minY,
            width: max(1, step),
            height: plot.height
        )
        context.fill(
            Path { path in path.addRect(highlight) },
            with: .color(palette.foreground.opacity(0.06))
        )
        let frequency = Double(index) * nyquist / Double(max(count, 1))
        let magnitude = min(max(frame.display[index], 0), 1)
        let level = magnitude > 0 ? 20 * log10(magnitude) : -60
        let lines: [(Color, String)] = [
            (palette.foreground, String(format: "%.0f Hz", frequency)),
            (
                palette.sourceColor(source),
                String(format: "%@  %.0f dB", sourceLabel, max(level, -60))
            )
        ]
        drawTooltip(
            lines: lines,
            near: CGPoint(x: hover.x, y: plot.minY + 4),
            maxWidth: size.width,
            context: &context
        )
    }

    private func drawTooltip(
        lines: [(Color, String)],
        near origin: CGPoint,
        maxWidth: CGFloat,
        context: inout GraphicsContext
    ) {
        let width: CGFloat = 124
        let height = 8 + CGFloat(lines.count) * 12
        var tooltipX = origin.x + 10
        if tooltipX + width > maxWidth {
            tooltipX = origin.x - width - 10
        }
        if tooltipX < 0 { tooltipX = 2 }
        let rect = CGRect(x: tooltipX, y: origin.y, width: width, height: height)
        context.fill(Path(roundedRect: rect, cornerRadius: 2), with: .color(palette.backgroundAlt))
        context.stroke(
            Path(roundedRect: rect, cornerRadius: 2),
            with: .color(palette.border),
            lineWidth: 1
        )
        for (index, line) in lines.enumerated() {
            context.draw(
                Text(line.1)
                    .font(Typo.mono(9))
                    .foregroundStyle(line.0),
                at: CGPoint(x: rect.minX + 6, y: rect.minY + 5 + CGFloat(index) * 12),
                anchor: .topLeading
            )
        }
    }

    private func formatHz(_ value: Double) -> String {
        if value >= 1000 {
            return String(format: "%.0fk", value / 1000)
        }
        return String(format: "%.0f", value)
    }

    private func scaled(_ magnitude: Double) -> Double {
        guard magnitude > 0 else { return 0 }
        let decibels = 20 * log10(min(max(magnitude, 1e-6), 1))
        return min(max((decibels + 60) / 60, 0), 1)
    }

    private func drawCentered(
        _ text: String,
        in rect: CGRect,
        context: inout GraphicsContext
    ) {
        context.draw(
            Text(text)
                .font(Typo.mono(9))
                .tracking(1.1)
                .foregroundStyle(palette.faint),
            at: CGPoint(x: rect.midX, y: rect.midY),
            anchor: .center
        )
    }
}
