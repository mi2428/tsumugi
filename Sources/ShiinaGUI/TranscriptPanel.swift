// TRANSCRIPT pane: the TUI's ordering and badges, made scrollable and
// selectable. Follow mode sticks to the newest row; scrolling up pauses it.

import SwiftUI
import TsumugiCore

struct TranscriptPanel: View {
    @Bindable var model: ShiinaAppModel
    let palette: Palette
    @AppStorage("shiina.transcript.compact") private var compact = false
    @State private var follow = true
    @State private var isScrollable = false
    @State private var userInteracting = false

    private var rowSpacing: CGFloat { compact ? 2 : 6 }

    private var diarizationActive: Bool {
        model.options.diarization == .streaming && model.diarizationActive
    }

    var body: some View {
        Panel(
            title: "TRANSCRIPT",
            titleColor: palette.transcriptBorder,
            borderColor: palette.transcriptBorder,
            background: palette.background
        ) {
            VStack(spacing: 6) {
                filterRow
                    .frame(maxWidth: .infinity, alignment: .leading)
                GeometryReader { geometry in
                    let rowWidth = max(0, geometry.size.width)
                    ScrollViewReader { proxy in
                        ZStack(alignment: .bottomTrailing) {
                            ScrollView {
                                transcriptContent(width: rowWidth)
                                    .padding(.vertical, 2)
                                    .frame(width: rowWidth, alignment: .leading)
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .defaultScrollAnchor(
                                follow && isScrollable ? .bottom : nil, for: .initialOffset
                            )
                            .defaultScrollAnchor(
                                follow && isScrollable ? .bottom : nil, for: .sizeChanges
                            )
                            .onAppear {
                                if follow {
                                    scrollToTail(proxy)
                                }
                            }
                            .onScrollGeometryChange(for: ScrollMetrics.self) { geometry in
                                ScrollMetrics(
                                    offset: geometry.contentOffset.y,
                                    maxOffset: max(
                                        0,
                                        geometry.contentSize.height - geometry.containerSize.height
                                    )
                                )
                            } action: { oldValue, newValue in
                                isScrollable = newValue.maxOffset > 1
                                if !isScrollable {
                                    follow = true
                                } else if userInteracting, newValue.offset < oldValue.offset - 1 {
                                    follow = false
                                } else if newValue.maxOffset - newValue.offset < 8 {
                                    follow = true
                                }
                            }
                            .onScrollPhaseChange { _, newPhase in
                                userInteracting =
                                    newPhase == .tracking
                                    || newPhase == .interacting
                                    || newPhase == .decelerating
                            }
                            .onChange(of: isScrollable) { _, scrollable in
                                if scrollable && follow {
                                    scrollToTail(proxy)
                                }
                            }
                            .onChange(of: geometry.size.height) { _, _ in
                                if follow {
                                    scrollToTail(proxy)
                                }
                            }
                            .onChange(of: model.transcriptRevision) { _, _ in
                                if follow {
                                    scrollToTail(proxy)
                                }
                            }
                            .onChange(of: model.filter) { _, _ in
                                if follow {
                                    scrollToTail(proxy)
                                }
                            }

                            if model.rows.isEmpty && !model.hasErrorCard {
                                emptyState
                                    .allowsHitTesting(false)
                            }
                            if !follow && isScrollable {
                                ActionButton(label: "LIVE", palette: palette, prominent: true) {
                                    follow = true
                                    scrollToTail(proxy)
                                }
                                .padding(8)
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
        }
    }

    private func scrollToTail(_ proxy: ScrollViewProxy) {
        if let last = model.rows.last?.id {
            proxy.scrollTo(last, anchor: .bottom)
        } else {
            proxy.scrollTo("bottom", anchor: .bottom)
        }
    }

    @ViewBuilder
    private func transcriptContent(width: CGFloat) -> some View {
        if model.rows.count <= 50 {
            VStack(alignment: .leading, spacing: rowSpacing) {
                transcriptRows(width: width)
                Spacer(minLength: 0)
            }
        } else {
            LazyVStack(alignment: .leading, spacing: rowSpacing) {
                transcriptRows(width: width)
            }
        }
    }

    @ViewBuilder
    private func transcriptRows(width: CGFloat) -> some View {
        ForEach(model.rows) { row in
            TranscriptRowView(
                row: row,
                palette: palette,
                selected: isSelected(row),
                compact: compact,
                showSpeaker: diarizationActive,
                startedAt: model.startedAt,
                maxWidth: width
            ) {
                select(row)
            }
        }
        Color.clear
            .frame(height: 1)
            .id("bottom")
    }

    private var filterRow: some View {
        HStack(spacing: 4) {
            Text("FILTER")
                .font(Typo.mono(9, .medium))
                .tracking(1)
                .foregroundStyle(palette.faint)
            Chip(
                label: "ALL",
                active: model.filter == nil,
                activeFill: palette.selectionBg,
                activeText: palette.selectionFg,
                palette: palette
            ) {
                model.filter = nil
            }
            ForEach(model.filterSources, id: \.rawValue) { source in
                Chip(
                    label: source.shiinaBadge,
                    active: model.filter == source,
                    activeFill: palette.sourceColor(source),
                    activeText: palette.chipTextColor(source),
                    palette: palette
                ) {
                    model.filter = source
                }
            }
            Spacer(minLength: 4)
            Chip(
                label: "COMPACT",
                active: compact,
                activeFill: palette.selectionBg,
                activeText: palette.selectionFg,
                palette: palette
            ) {
                compact.toggle()
            }
            .accessibilityAddTraits(compact ? .isSelected : [])
            .help("Toggle compact transcript rows")
        }
        .padding(.horizontal, 8)
        .frame(height: 20)
    }

    private var emptyState: some View {
        VStack(spacing: 6) {
            Text(emptyTitle)
                .font(Typo.mono(10, .medium))
                .tracking(1.2)
                .foregroundStyle(palette.faint)
            Text(emptySubtitle)
                .font(Typo.mono(9))
                .foregroundStyle(palette.faint.opacity(0.8))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyTitle: String {
        guard let filter = model.filter else { return "WAITING FOR SPEECH" }
        return "NO \(filter.shiinaBadge) SEGMENTS"
    }

    private var emptySubtitle: String {
        if model.filter != nil {
            return "switch the filter to ALL"
        }
        return model.isLive ? "audio is live" : "start a session to transcribe"
    }

    private func isSelected(_ row: TranscriptRow) -> Bool {
        guard case .segment(let segment) = row else { return false }
        return segment.id == model.selectedSegmentID
    }

    private func select(_ row: TranscriptRow) {
        guard case .segment(let segment) = row else { return }
        model.selectedSegmentID = model.selectedSegmentID == segment.id ? nil : segment.id
    }
}

private struct ScrollMetrics: Equatable {
    var offset: CGFloat
    var maxOffset: CGFloat
}

private struct TranscriptRowView: View {
    let row: TranscriptRow
    let palette: Palette
    let selected: Bool
    let compact: Bool
    let showSpeaker: Bool
    let startedAt: Date?
    let maxWidth: CGFloat
    let onTap: () -> Void
    @State private var hovering = false

    var body: some View {
        switch row {
        case .marker(let marker):
            markerRow(marker)
        case .segment(let segment):
            segmentRow(segment)
        }
    }

    private func markerRow(_ marker: GapMarker) -> some View {
        HStack(spacing: 6) {
            Rectangle()
                .fill(palette.surface)
                .frame(height: 1)
            Text(marker.label)
                .font(Typo.mono(9))
                .foregroundStyle(palette.faint)
                .lineLimit(1)
            Rectangle()
                .fill(palette.surface)
                .frame(height: 1)
        }
        .padding(.vertical, compact ? 1 : 3)
        .padding(.horizontal, 8)
        .frame(width: maxWidth, alignment: .leading)
    }

    @ViewBuilder
    private func segmentRow(_ segment: TranscriptSegment) -> some View {
        Group {
            if compact {
                compactRow(segment)
            } else {
                twoLineRow(segment)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, compact ? 2 : 5)
        .frame(width: maxWidth, alignment: .leading)
        .background(rowBackground)
        .overlay(alignment: .leading) {
            if selected {
                Rectangle()
                    .fill(palette.accent)
                    .frame(width: 2)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
        .onHover { hovering = $0 }
    }

    private func twoLineRow(_ segment: TranscriptSegment) -> some View {
        let badge = palette.badgeColor(segment.source)
        let wallClock = segment.shiinaWallClock(startedAt: startedAt)
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(segment.shiinaTimestamp)
                    .font(Typo.mono(10))
                    .foregroundStyle(palette.dim)
                    .frame(width: 36, alignment: .leading)
                if let wallClock {
                    Text(wallClock)
                        .font(Typo.mono(10))
                        .foregroundStyle(palette.faint)
                        .frame(width: 52, alignment: .leading)
                }
                Text(segment.shiinaDuration)
                    .font(Typo.mono(10))
                    .foregroundStyle(palette.faint)
                    .frame(width: 32, alignment: .leading)
                Badge(text: segment.source.shiinaBadge, foreground: badge.fg, background: badge.bg)
                if showSpeaker, let speaker = segment.shiinaSpeakerDisplay {
                    speakerTag(segment, speaker: speaker)
                }
                liveTag(segment)
                Spacer(minLength: 0)
            }
            bodyText(segment)
        }
    }

    private func compactRow(_ segment: TranscriptSegment) -> some View {
        let badge = palette.badgeColor(segment.source)
        let wallClock = segment.shiinaWallClock(startedAt: startedAt)
        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(segment.shiinaTimestamp)
                .font(Typo.mono(10))
                .foregroundStyle(palette.dim)
                .fixedSize()
            if let wallClock {
                Text(wallClock)
                    .font(Typo.mono(10))
                    .foregroundStyle(palette.faint)
                    .fixedSize()
            }
            Badge(text: segment.source.shiinaBadge, foreground: badge.fg, background: badge.bg)
                .fixedSize()
            if showSpeaker, let speaker = segment.shiinaSpeakerDisplay {
                speakerTag(segment, speaker: speaker)
            }
            Text(bodyString(segment))
                .font(Typo.mono(13))
                .foregroundStyle(bodyColor(segment))
                .fixedSize(horizontal: false, vertical: true)
                .layoutPriority(1)
                .textSelection(.enabled)
            liveTag(segment)
            Spacer(minLength: 0)
        }
    }

    private func speakerTag(_ segment: TranscriptSegment, speaker: String) -> some View {
        HStack(spacing: 3) {
            Rectangle()
                .fill(palette.speakerColor(for: segment))
                .frame(width: 5, height: 5)
            Text(speaker)
                .font(Typo.mono(10))
                .foregroundStyle(palette.speakerColor(for: segment))
                .lineLimit(1)
                .fixedSize()
        }
    }

    @ViewBuilder
    private func liveTag(_ segment: TranscriptSegment) -> some View {
        if !segment.textFinal {
            Text("LIVE")
                .font(Typo.mono(9, .semibold))
                .tracking(0.8)
                .foregroundStyle(palette.accent)
                .fixedSize()
        }
    }

    private func bodyString(_ segment: TranscriptSegment) -> String {
        let text = TranscriptText.sanitize(segment.text)
        return text.isEmpty ? "…" : text
    }

    private func bodyColor(_ segment: TranscriptSegment) -> Color {
        if selected { return palette.selectionFg }
        return segment.textFinal ? palette.foreground : palette.foreground.opacity(0.92)
    }

    private func bodyText(_ segment: TranscriptSegment) -> some View {
        Text(bodyString(segment))
            .font(Typo.mono(13))
            .lineSpacing(2)
            .foregroundStyle(bodyColor(segment))
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
    }

    private var rowBackground: Color {
        if selected { return palette.selectionBg }
        if hovering { return palette.foreground.opacity(0.05) }
        return .clear
    }
}
