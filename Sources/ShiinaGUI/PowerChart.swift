// Live RMS time series. Fixed 12 s window, dBFS grid, gap-aware polylines,
// glow stroke and hover crosshair with per-source readouts.

import SwiftUI
import TsumugiCore

struct PowerChart: View {
    @Bindable var model: ShiinaAppModel
    let palette: Palette
    @State private var hover: CGPoint?

    private var sources: [AudioSourceKind] {
        var values: [AudioSourceKind] = [model.primaryAudioSource, .microphone]
        if model.primaryAudioSource != .file, model.audio.power[.file] != nil {
            values.append(.file)
        }
        return values
    }

    private var endNs: Int64 {
        sources.compactMap { model.audio.powerSamples($0).last?.atNs }.max() ?? 0
    }

    var body: some View {
        ChartCard(
            title: "POWER",
            subtitle: "12s · dBFS",
            palette: palette,
            accessory: {
                HStack(spacing: 8) {
                    ForEach(sources, id: \.rawValue) { source in
                        LegendDot(
                            label: label(for: source),
                            color: palette.sourceColor(source),
                            palette: palette
                        )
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

    private func label(for source: AudioSourceKind) -> String {
        source.shiinaBadge
    }

    private func draw(context: inout GraphicsContext, size: CGSize) {
        let plot = CGRect(
            x: 34,
            y: 6,
            width: max(1, size.width - 42),
            height: max(1, size.height - 22)
        )
        drawGrid(context: &context, plot: plot)
        guard endNs > 0 else {
            drawCentered("WAITING FOR AUDIO", in: plot, context: &context)
            return
        }
        let startNs = endNs - 12_000_000_000
        for source in sources {
            drawSeries(source: source, plot: plot, startNs: startNs, context: &context)
        }
        drawHover(plot: plot, startNs: startNs, size: size, context: &context)
    }

    private func drawGrid(context: inout GraphicsContext, plot: CGRect) {
        let grid = GraphicsContext.Shading.color(palette.surface.opacity(0.75))
        for decibels in [0, -20, -40, -60] {
            let unit = Double(decibels - Int(AudioTelemetryStore.dbfsFloor)) / 60.0
            let lineY = plot.maxY - CGFloat(unit) * plot.height
            var line = Path()
            line.move(to: CGPoint(x: plot.minX, y: lineY))
            line.addLine(to: CGPoint(x: plot.maxX, y: lineY))
            context.stroke(line, with: grid, lineWidth: 1)
            if decibels != -60 {
                context.draw(
                    Text("\(decibels)")
                        .font(Typo.mono(10))
                        .foregroundStyle(palette.faint),
                    at: CGPoint(x: plot.minX - 6, y: lineY),
                    anchor: .trailing
                )
            }
        }
        let xLabels: [(String, CGFloat)] = [
            ("-12s", plot.minX),
            ("-8s", plot.minX + plot.width * 0.333),
            ("-4s", plot.minX + plot.width * 0.667),
            ("now", plot.maxX)
        ]
        for (label, labelX) in xLabels {
            let anchor: UnitPoint =
                labelX <= plot.minX + 1
                ? .topLeading : (labelX >= plot.maxX - 1 ? .topTrailing : .top)
            context.draw(
                Text(label)
                    .font(Typo.mono(10))
                    .foregroundStyle(palette.faint),
                at: CGPoint(x: labelX, y: plot.maxY + 7),
                anchor: anchor
            )
        }
    }

    private func drawSeries(
        source: AudioSourceKind,
        plot: CGRect,
        startNs: Int64,
        context: inout GraphicsContext
    ) {
        let samples = model.audio.powerSamples(source)
        guard !samples.isEmpty else { return }
        let stale = model.audio.isStale(source, now: model.now)
        let color = palette.sourceColor(source).opacity(stale ? 0.35 : 1)

        var path = Path()
        var previousAt: Int64?
        var smoothedDb: Double?
        var lastPoint: CGPoint?
        for sample in samples where sample.atNs >= startNs {
            let pointX =
                plot.minX + CGFloat(Double(sample.atNs - startNs) / 12_000_000_000.0) * plot.width
            let targetDb = max(
                sample.rmsDbfs ?? AudioTelemetryStore.dbfsFloor,
                AudioTelemetryStore.dbfsFloor)
            let gap = previousAt.map { sample.atNs - $0 > 750_000_000 || sample.atNs <= $0 } ?? true
            if gap || smoothedDb == nil {
                smoothedDb = targetDb
            } else if let previousDb = smoothedDb, let previousAt {
                let deltaSeconds = Double(sample.atNs - previousAt) / 1_000_000_000
                let tau = targetDb < previousDb ? 0.12 : 0.08
                let alpha = 1 - exp(-deltaSeconds / tau)
                smoothedDb = previousDb + (targetDb - previousDb) * alpha
            }
            let decibels = smoothedDb ?? targetDb
            let unit = (decibels - AudioTelemetryStore.dbfsFloor) / 60.0
            let pointY = plot.maxY - CGFloat(min(max(unit, 0), 1)) * plot.height
            let point = CGPoint(x: pointX, y: pointY)
            if gap || path.isEmpty {
                path.move(to: point)
            } else {
                path.addLine(to: point)
            }
            previousAt = sample.atNs
            lastPoint = point
        }
        if !path.isEmpty {
            context.stroke(
                path,
                with: .color(color.opacity(0.14)),
                style: StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round)
            )
            context.stroke(
                path,
                with: .color(color),
                style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round)
            )
        }
        if let lastPoint {
            let dot = CGRect(x: lastPoint.x - 2, y: lastPoint.y - 2, width: 4, height: 4)
            context.fill(Path(ellipseIn: dot), with: .color(color))
        }
    }

    private func drawHover(
        plot: CGRect,
        startNs: Int64,
        size: CGSize,
        context: inout GraphicsContext
    ) {
        guard let hover, plot.contains(hover) else { return }
        let hoverX = min(max(hover.x, plot.minX), plot.maxX)
        var line = Path()
        line.move(to: CGPoint(x: hoverX, y: plot.minY))
        line.addLine(to: CGPoint(x: hoverX, y: plot.maxY))
        context.stroke(line, with: .color(palette.surfaceAlt), lineWidth: 1)

        let atNs = startNs + Int64(Double((hoverX - plot.minX) / plot.width) * 12_000_000_000)
        var lines: [(Color, String)] = [
            (palette.faint, String(format: "%.1fs ago", Double(endNs - atNs) / 1_000_000_000))
        ]
        for source in sources {
            guard let nearest = nearestSample(source: source, atNs: atNs) else { continue }
            let decibels = nearest.rmsDbfs ?? AudioTelemetryStore.dbfsFloor
            let unit =
                (max(decibels, AudioTelemetryStore.dbfsFloor) - AudioTelemetryStore.dbfsFloor)
                / 60.0
            let pointY = plot.maxY - CGFloat(min(max(unit, 0), 1)) * plot.height
            let dot = CGRect(x: hoverX - 2, y: pointY - 2, width: 4, height: 4)
            context.fill(Path(ellipseIn: dot), with: .color(palette.sourceColor(source)))
            lines.append(
                (
                    palette.sourceColor(source),
                    String(format: "%@ %6.1f dB", label(for: source), decibels)
                )
            )
        }
        drawTooltip(
            lines: lines,
            near: CGPoint(x: hoverX, y: plot.minY + 4),
            maxWidth: size.width,
            context: &context
        )
    }

    private func nearestSample(source: AudioSourceKind, atNs: Int64) -> PowerSample? {
        var best: PowerSample?
        var bestDelta = Int64.max
        for sample in model.audio.powerSamples(source) {
            let delta = abs(sample.atNs - atNs)
            if delta < bestDelta {
                best = sample
                bestDelta = delta
            }
        }
        return best
    }

    private func drawTooltip(
        lines: [(Color, String)],
        near origin: CGPoint,
        maxWidth: CGFloat,
        context: inout GraphicsContext
    ) {
        let width: CGFloat = 132
        let height = 8 + CGFloat(lines.count) * 12
        var tooltipX = origin.x + 10
        if tooltipX + width > maxWidth {
            tooltipX = origin.x - width - 10
        }
        if tooltipX < 2 {
            tooltipX = 2
        }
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
