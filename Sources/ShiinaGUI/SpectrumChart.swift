// Two realtime FFT halves: the primary capture on top and the microphone
// below, each with its own frequency axis and hover readout. Bins are the
// library's linear bands over 0..Nyquist; the axis labels use the capture rate
// carried by each SpectrumReading.

import SwiftUI
import TsumugiCore

struct SpectrumChart: View {
    @Bindable var model: ShiinaAppModel
    let palette: Palette
    @State private var hover: CGPoint?

    private var sources: [AudioSourceKind] {
        model.primaryAudioSource == .microphone
            ? [.microphone]
            : [model.primaryAudioSource, .microphone]
    }

    private var subtitle: String {
        sources.map(\.shiinaBadge).joined(separator: " + ") + " · dB"
    }

    private var microphoneConfigured: Bool {
        model.options.microphoneDeviceUID != nil
    }

    var body: some View {
        ChartCard(
            title: "SPECTRUM",
            subtitle: subtitle,
            palette: palette,
            accessory: { EmptyView() },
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

    private struct HalfLayout {
        let source: AudioSourceKind
        let rect: CGRect
        let plot: CGRect
    }

    private enum Metrics {
        static let dividerGap: CGFloat = 5
        static let axisRowHeight: CGFloat = 13
        static let decibelAxisWidth: CGFloat = 22
        static let badgeWidth: CGFloat = 24
        static let badgeHeight: CGFloat = 12
    }

    private func layouts(in size: CGSize) -> [HalfLayout] {
        func plot(for rect: CGRect) -> CGRect {
            CGRect(
                x: rect.minX,
                y: rect.minY,
                width: max(1, rect.width - Metrics.decibelAxisWidth),
                height: max(1, rect.height - Metrics.axisRowHeight)
            )
        }
        let width = max(1, size.width)
        let height = max(1, size.height)
        if sources.count == 1 {
            let rect = CGRect(x: 0, y: 0, width: width, height: height)
            return [HalfLayout(source: sources[0], rect: rect, plot: plot(for: rect))]
        }
        let halfHeight = max(1, (height - Metrics.dividerGap) / 2)
        let top = CGRect(x: 0, y: 0, width: width, height: halfHeight)
        let bottom = CGRect(
            x: 0,
            y: halfHeight + Metrics.dividerGap,
            width: width,
            height: max(1, height - halfHeight - Metrics.dividerGap)
        )
        return [
            HalfLayout(source: sources[0], rect: top, plot: plot(for: top)),
            HalfLayout(source: sources[1], rect: bottom, plot: plot(for: bottom)),
        ]
    }

    private func draw(context: inout GraphicsContext, size: CGSize) {
        let halves = layouts(in: size)
        for (index, half) in halves.enumerated() {
            if index > 0 {
                var divider = Path()
                let y = half.rect.minY - Metrics.dividerGap / 2
                divider.move(to: CGPoint(x: 0, y: y))
                divider.addLine(to: CGPoint(x: size.width, y: y))
                context.stroke(divider, with: .color(palette.surface), lineWidth: 1)
            }
            drawHalf(half, context: &context)
        }
        drawHover(halves: halves, size: size, context: &context)
    }

    private func drawHalf(_ half: HalfLayout, context: inout GraphicsContext) {
        let source = half.source
        let frame = model.audio.spectrum(source)
        drawGrid(
            context: &context,
            plot: half.plot,
            nyquist: nyquist(for: source, frame: frame)
        )
        let configured = source != .microphone || microphoneConfigured
        if !configured {
            drawCentered("MIC OFF", in: half.plot, context: &context)
        } else if let frame, !frame.display.isEmpty {
            drawBars(source: source, frame: frame, plot: half.plot, context: &context)
        } else {
            drawCentered("WAITING FOR SPECTRUM", in: half.plot, context: &context)
        }
        drawBadge(source: source, plot: half.plot, context: &context)
    }

    private func drawBars(
        source: AudioSourceKind,
        frame: SpectrumFrame,
        plot: CGRect,
        context: inout GraphicsContext
    ) {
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
    }

    private func drawGrid(
        context: inout GraphicsContext,
        plot: CGRect,
        nyquist: Double
    ) {
        let stroke = GraphicsContext.Shading.color(palette.surface.opacity(0.75))
        for (fraction, label) in [(0.5, "-30"), (1.0, "0")] {
            let lineY = plot.maxY - CGFloat(fraction) * plot.height
            var line = Path()
            line.move(to: CGPoint(x: plot.minX, y: lineY))
            line.addLine(to: CGPoint(x: plot.maxX, y: lineY))
            context.stroke(line, with: stroke, lineWidth: 1)
            let topLabel = fraction >= 1
            context.draw(
                Text(label)
                    .font(Typo.mono(9))
                    .foregroundStyle(palette.faint),
                at: CGPoint(x: plot.maxX + 4, y: topLabel ? plot.minY : lineY),
                anchor: topLabel ? .topLeading : .leading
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
            (formatHz(nyquist), 1),
        ]
        for (label, fraction) in labels {
            let labelX = plot.minX + plot.width * fraction
            let anchor: UnitPoint =
                fraction <= 0
                ? .topLeading : (fraction >= 1 ? .topTrailing : .top)
            context.draw(
                Text(label)
                    .font(Typo.mono(9))
                    .foregroundStyle(palette.faint),
                at: CGPoint(x: labelX, y: plot.maxY + 1),
                anchor: anchor
            )
        }
    }

    private func drawBadge(
        source: AudioSourceKind,
        plot: CGRect,
        context: inout GraphicsContext
    ) {
        let rect = CGRect(
            x: plot.minX + 1,
            y: plot.minY + 1,
            width: Metrics.badgeWidth,
            height: Metrics.badgeHeight
        )
        let badge = palette.badgeColor(source)
        context.fill(Path(rect), with: .color(badge.bg))
        context.draw(
            Text(source.shiinaBadge)
                .font(Typo.mono(9, .semibold))
                .tracking(0.6)
                .foregroundStyle(badge.fg),
            at: CGPoint(x: rect.midX, y: rect.midY),
            anchor: .center
        )
    }

    private func drawHover(
        halves: [HalfLayout],
        size: CGSize,
        context: inout GraphicsContext
    ) {
        guard let hover, let half = halves.first(where: { $0.plot.contains(hover) }) else {
            return
        }
        let source = half.source
        guard source != .microphone || microphoneConfigured,
            let frame = model.audio.spectrum(source),
            !frame.display.isEmpty
        else {
            return
        }
        let plot = half.plot
        let count = frame.display.count
        let step = plot.width / CGFloat(max(count, 1))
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
        let nyquist = nyquist(for: source, frame: frame)
        let frequency = Double(index) * nyquist / Double(max(count, 1))
        let magnitude = min(max(frame.display[index], 0), 1)
        let level = magnitude > 0 ? 20 * log10(magnitude) : -60
        let lines: [(Color, String)] = [
            (palette.foreground, String(format: "%.0f Hz", frequency)),
            (
                palette.sourceColor(source),
                String(format: "%@  %.0f dB", source.shiinaBadge, max(level, -60))
            ),
        ]
        let tooltipHeight = 8 + CGFloat(lines.count) * 12
        let tooltipY = min(plot.minY + 2, max(2, size.height - tooltipHeight - 2))
        drawTooltip(
            lines: lines,
            near: CGPoint(x: hover.x, y: tooltipY),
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

    private func nyquist(for source: AudioSourceKind, frame: SpectrumFrame?) -> Double {
        (frame?.sampleRate ?? model.audioFormats[source]?.sampleRate ?? 48_000) / 2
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
