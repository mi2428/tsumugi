// TRANSCRIPT pane: the TUI's ordering and badges, made scrollable and
// selectable. Follow mode sticks to the newest row; scrolling up pauses it.

import SwiftUI
import TsumugiCore

struct TranscriptPanel: View {
    @Bindable var model: ShiinaAppModel
    let palette: Palette
    @State private var follow = true
    @State private var isScrollable = false
    @State private var userInteracting = false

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
            VStack(alignment: .leading, spacing: 6) {
                transcriptRows(width: width)
                Spacer(minLength: 0)
            }
        } else {
            LazyVStack(alignment: .leading, spacing: 6) {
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
                reducedMotion: model.options.reducedMotion,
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
            Text("\(model.segmentsTotal) SEG")
                .font(Typo.mono(10))
                .foregroundStyle(palette.faint)
        }
        .padding(.horizontal, 8)
        .frame(height: 20)
    }

    private var emptyState: some View {
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                Text(emptyTitle)
                    .font(Typo.mono(10, .medium))
                    .tracking(1.2)
                    .foregroundStyle(palette.faint)
                if !model.options.reducedMotion {
                    TimelineView(.periodic(from: .now, by: 0.55)) { context in
                        Text(blinkOn(context.date) ? "▍" : " ")
                            .font(Typo.mono(11))
                            .foregroundStyle(palette.accent)
                    }
                }
            }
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
    let reducedMotion: Bool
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
        .padding(.vertical, 3)
        .padding(.horizontal, 8)
        .frame(width: maxWidth, alignment: .leading)
    }

    private func segmentRow(_ segment: TranscriptSegment) -> some View {
        let badge = palette.badgeColor(segment.source)
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(segment.shiinaTimestamp)
                    .font(Typo.mono(10))
                    .foregroundStyle(palette.dim)
                    .frame(width: 36, alignment: .leading)
                Text(segment.shiinaDuration)
                    .font(Typo.mono(10))
                    .foregroundStyle(palette.faint)
                    .frame(width: 32, alignment: .leading)
                Badge(text: segment.source.shiinaBadge, foreground: badge.fg, background: badge.bg)
                if let speaker = segment.shiinaSpeakerDisplay {
                    HStack(spacing: 3) {
                        Rectangle()
                            .fill(palette.speakerColor(for: segment))
                            .frame(width: 5, height: 5)
                        Text(speaker)
                            .font(Typo.mono(10))
                            .foregroundStyle(palette.speakerColor(for: segment))
                    }
                }
                if !segment.textFinal {
                    Text("LIVE")
                        .font(Typo.mono(9, .semibold))
                        .tracking(0.8)
                        .foregroundStyle(palette.accent)
                }
                Spacer(minLength: 0)
            }
            bodyText(segment)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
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

    @ViewBuilder
    private func bodyText(_ segment: TranscriptSegment) -> some View {
        let text = TranscriptText.sanitize(segment.text)
        let shown = text.isEmpty ? "…" : text
        if segment.textFinal {
            Text(shown)
                .font(Typo.mono(13))
                .lineSpacing(2)
                .foregroundStyle(selected ? palette.selectionFg : palette.foreground)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
        } else {
            TimelineView(.periodic(from: .now, by: 0.55)) { context in
                let cursor = reducedMotion || blinkOn(context.date) ? "▍" : " "
                partialBody(shown, cursor: cursor, selected: selected)
                    .font(Typo.mono(13))
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func partialBody(_ shown: String, cursor: String, selected: Bool) -> Text {
        var body = AttributedString(shown)
        body.foregroundColor =
            selected ? palette.selectionFg : palette.foreground.opacity(0.92)
        var cursorText = AttributedString(cursor)
        cursorText.foregroundColor = palette.accent
        body.append(cursorText)
        return Text(body)
    }

    private var rowBackground: Color {
        if selected { return palette.selectionBg }
        if hovering { return palette.foreground.opacity(0.05) }
        return .clear
    }
}
