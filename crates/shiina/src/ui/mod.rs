pub mod keys;

use crate::app::{AppState, ConnState, ModalKind, SessionPhase, TranscriptHit};
use crate::rpc::dto::{AudioSourceKind, TranscriptSegment};
use ratatui::layout::{Constraint, Layout, Rect};
use ratatui::style::{Modifier, Style};
use ratatui::text::{Line, Span};
use ratatui::widgets::{Block, Borders, Clear, List, ListItem, Paragraph, Wrap};
use ratatui::Frame;
use unicode_segmentation::UnicodeSegmentation;
use unicode_width::UnicodeWidthStr;

pub fn sanitize_text(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    let mut chars = s.chars().peekable();
    while let Some(c) = chars.next() {
        match c {
            '\u{1b}' => {
                while let Some(&n) = chars.peek() {
                    chars.next();
                    if n.is_ascii_alphabetic() || n == '\u{9c}' || n == '\u{7}' {
                        break;
                    }
                }
            }
            c if c.is_control() => out.push(' '),
            c => out.push(c),
        }
    }
    out
}

pub fn wrap_text(text: &str, width: usize) -> Vec<String> {
    let width = width.max(1);
    let mut lines = Vec::new();
    let mut cur = String::new();
    let mut cur_w = 0usize;
    let mut last_space: Option<(usize, usize)> = None;
    for g in text.graphemes(true) {
        let gw = g.width();
        if gw == 0 {
            cur.push_str(g);
            continue;
        }
        if cur_w + gw > width {
            if let Some((byte_idx, _w_before)) = last_space {
                let rest: String = cur[byte_idx..].to_string();
                cur.truncate(byte_idx);
                lines.push(std::mem::take(&mut cur));
                cur_w = 0;
                last_space = None;
                for g2 in rest.graphemes(true) {
                    let w2 = g2.width();
                    if cur_w + w2 > width {
                        lines.push(std::mem::take(&mut cur));
                        cur_w = 0;
                    }
                    if g2 == " " && cur_w == 0 {
                        continue;
                    }
                    if g2 == " " {
                        last_space = Some((cur.len(), cur_w));
                    }
                    cur.push_str(g2);
                    cur_w += w2;
                }
                continue;
            }
            lines.push(std::mem::take(&mut cur));
            cur_w = 0;
        }
        if g == " " {
            if cur_w == 0 {
                continue;
            }
            last_space = Some((cur.len(), cur_w));
        } else {
            last_space = None;
        }
        cur.push_str(g);
        cur_w += gw;
    }
    if !cur.is_empty() || lines.is_empty() {
        lines.push(cur);
    }
    lines
}

pub fn source_badge(source: AudioSourceKind) -> &'static str {
    match source {
        AudioSourceKind::Remote => "SYS",
        AudioSourceKind::Microphone => "MIC",
        AudioSourceKind::File => "FILE",
    }
}

pub fn render(f: &mut Frame, app: &mut AppState) {
    let area = f.area();
    // The terminal background is intentionally left untouched; panels and
    // status text are transparent except for explicit surfaces (meter track,
    // selection, modal).
    if area.width < 40 || area.height < 10 {
        render_too_small(f, area, app);
        return;
    }
    let rows = Layout::vertical([Constraint::Min(6), Constraint::Length(1)]).split(area);
    render_main(f, rows[0], app);
    render_status_bar(f, rows[1], app);
    if let Some(kind) = app.modal {
        render_modal(f, area, app, kind);
    }
}

fn render_too_small(f: &mut Frame, area: Rect, app: &AppState) {
    let msg = format!(
        "terminal too small ({}x{}); resize to at least 40x10. [q] quit",
        area.width, area.height
    );
    let theme = &app.theme;
    f.render_widget(
        Paragraph::new(Line::from(Span::styled(
            msg,
            Style::default().fg(theme.error),
        )))
        .wrap(Wrap { trim: false }),
        area,
    );
}

fn render_status_bar(f: &mut Frame, area: Rect, app: &AppState) {
    // One blank cell on each side so the text never touches the terminal edge.
    let area = Rect {
        x: area.x + 1,
        width: area.width.saturating_sub(2),
        ..area
    };
    let theme = &app.theme;
    let conn = match &app.conn {
        ConnState::Connecting => "connecting",
        ConnState::Handshaking => "handshake",
        ConnState::Ready => "ready",
        ConnState::Failed(_) => "FAILED",
    };
    let phase = match &app.phase {
        SessionPhase::Idle => "idle",
        SessionPhase::Starting => "starting",
        SessionPhase::Running => "running",
        SessionPhase::Stopping => "stopping",
        SessionPhase::Finished(_) => "ended",
        SessionPhase::Failed(_) => "failed",
    };
    let timer = match app.session_started_at {
        Some(t0) => {
            let s = (app.now - t0).max(0.0) as u64;
            format!("{:02}:{:02}:{:02}", s / 3600, (s / 60) % 60, s % 60)
        }
        None => "--:--:--".to_string(),
    };

    // Only exceptional state and the one live counter that always moves.
    // Metrics, warnings, gaps, and storage are in the `d` diagnostics modal;
    // placeholders and static labels are noise here.
    let mut items: Vec<String> = Vec::new();
    if !matches!(app.conn, ConnState::Ready) {
        items.push(conn.to_string());
    }
    if !matches!(app.phase, SessionPhase::Running | SessionPhase::Starting) {
        items.push(phase.to_string());
    }
    items.push(format!("segments {}", app.transcript.len()));

    let separator = " | ";
    let left_width = timer.width();
    let available = area.width.saturating_sub(left_width as u16 + 1) as usize;
    let mut right = String::new();
    for item in items.iter().rev() {
        let candidate = if right.is_empty() {
            item.clone()
        } else {
            format!("{item}{separator}{right}")
        };
        if candidate.width() <= available {
            right = candidate;
        } else {
            break;
        }
    }
    let gap = (available.saturating_sub(right.width())) as u16;
    // Use the transcript timestamp color; no accent, background, or bold.
    let mut spans = vec![Span::styled(timer, Style::default().fg(theme.dim))];
    if !right.is_empty() {
        spans.push(Span::raw(" ".repeat(gap as usize + 1)));
        spans.push(Span::styled(right, Style::default().fg(theme.dim)));
    }
    f.render_widget(
        Paragraph::new(Line::from(spans)).style(Style::default().fg(theme.dim)),
        area,
    );
}

fn render_main(f: &mut Frame, area: Rect, app: &mut AppState) {
    // AUDIO is a fixed four-row meter strip (two meters plus borders); the
    // transcript gets everything else.
    let audio_h = 4.min(area.height.saturating_sub(1)).max(2);
    let transcript_h = area.height.saturating_sub(audio_h);
    let rows = Layout::vertical([
        Constraint::Length(audio_h),
        Constraint::Length(transcript_h),
    ])
    .split(area);
    render_audio_panel(f, rows[0], app);
    render_transcript_panel(f, rows[1], app);
}

fn panel_block<'a>(
    title: &str,
    title_color: ratatui::style::Color,
    border_color: ratatui::style::Color,
) -> Block<'a> {
    Block::default()
        .borders(Borders::ALL)
        .title(Span::styled(
            format!(" {title} "),
            Style::default().fg(title_color),
        ))
        .border_style(Style::default().fg(border_color))
}

struct MeterBarSpec {
    label: &'static str,
    color: ratatui::style::Color,
    display: f64,
    peak: f64,
    db: Option<f64>,
    clipped: bool,
    stale: bool,
}

fn meter_bar_line(theme: &crate::theme::Theme, spec: &MeterBarSpec, width: usize) -> Line<'static> {
    let MeterBarSpec {
        label,
        color,
        display,
        peak,
        db,
        clipped,
        stale,
    } = spec;
    // label 7 + percent 4 + dB 8 + optional " CLIP" 5. Keep the bar at least
    // four cells so narrow terminals still show a readable envelope.
    let fixed = if *clipped { 26 } else { 21 };
    let bar_width = width.saturating_sub(fixed).max(4);
    let filled = (*display * bar_width as f64).round() as usize;
    let peak_pos = (*peak * bar_width as f64).round() as usize;
    let mut bar = String::new();
    for i in 0..bar_width {
        if *clipped && i >= bar_width.saturating_sub(1) {
            bar.push('!');
        } else if i < filled {
            bar.push('█');
        } else if i == peak_pos && *peak > 0.02 {
            bar.push('▌');
        } else {
            // Option A: the unfilled track is blank cells painted with the
            // surface background. No dot/shade glyphs are used.
            bar.push(' ');
        }
    }
    let bar_color = if *stale {
        theme.stale
    } else if *clipped {
        theme.clipping
    } else {
        *color
    };
    Line::from(vec![
        Span::styled(
            format!("{:<7}", label),
            Style::default().fg(*color).add_modifier(Modifier::BOLD),
        ),
        Span::styled(bar, Style::default().fg(bar_color).bg(theme.surface)),
        Span::styled(
            format!(" {:>3}%", (*display * 100.0) as i64),
            Style::default().fg(theme.fg),
        ),
        Span::styled(
            match db {
                Some(db) => format!(" {db:>6.1}dB"),
                None => "    -- dB".to_string(),
            },
            Style::default().fg(theme.dim),
        ),
        Span::styled(
            if *clipped { " CLIP" } else { "" },
            Style::default()
                .fg(theme.clipping)
                .add_modifier(Modifier::BOLD),
        ),
    ])
}

/// The remote-side capture is `remote` for process/system audio and `file`
/// for file input; the AUDIO meter shows whichever is active.
fn primary_audio_source(app: &AppState) -> AudioSourceKind {
    if matches!(
        app.config.as_ref().map(|c| &c.remote),
        Some(crate::rpc::dto::CaptureSelection::File { .. })
    ) {
        return AudioSourceKind::File;
    }
    let has_file = app.audio.contains_key("file");
    let has_remote = app.audio.contains_key("remote");
    if has_file && !has_remote {
        AudioSourceKind::File
    } else {
        AudioSourceKind::Remote
    }
}

fn render_audio_panel(f: &mut Frame, area: Rect, app: &AppState) {
    let theme = &app.theme;
    let block = panel_block("AUDIO", theme.dim, theme.dim);
    f.render_widget(block.clone(), area);
    let inner = block.inner(area);
    if inner.height == 0 || inner.width < 16 {
        return;
    }
    let primary = primary_audio_source(app);
    let primary_label = if primary == AudioSourceKind::File {
        "FILE"
    } else {
        "SYSTEM"
    };
    let bar_w = inner.width as usize;
    for (row, (label, key, color)) in [
        (primary_label, primary, theme.meter_sys),
        ("MIC", AudioSourceKind::Microphone, theme.meter_mic),
    ]
    .into_iter()
    .enumerate()
    {
        if row >= inner.height as usize {
            break;
        }
        let meter = app.audio.get(key.as_str());
        let display = meter.map(|m| m.display).unwrap_or(0.0);
        let peak = meter.map(|m| m.peak).unwrap_or(0.0);
        let clipped = meter.map(|m| m.clipped).unwrap_or(false);
        let stale = app.is_stale_audio(key.as_str());
        let db = if stale {
            None
        } else {
            meter.and_then(|m| m.last_rms_dbfs)
        };
        f.render_widget(
            Paragraph::new(meter_bar_line(
                theme,
                &MeterBarSpec {
                    label,
                    color,
                    display,
                    peak,
                    db,
                    clipped,
                    stale,
                },
                bar_w,
            )),
            Rect {
                height: 1,
                ..area_at(inner, row as u16)
            },
        );
    }
}

fn area_at(inner: Rect, row: u16) -> Rect {
    Rect {
        y: inner.y + row,
        height: inner.height.saturating_sub(row),
        ..inner
    }
}

fn render_transcript_panel(f: &mut Frame, area: Rect, app: &mut AppState) {
    let theme = &app.theme;
    let title = match app.transcript_filter {
        Some(crate::rpc::dto::AudioSourceKind::Remote) => "TRANSCRIPT SYS",
        Some(crate::rpc::dto::AudioSourceKind::Microphone) => "TRANSCRIPT MIC",
        Some(_) => "TRANSCRIPT FILE",
        None => "TRANSCRIPT",
    };
    let block = panel_block(title, theme.transcript_border, theme.transcript_border);
    f.render_widget(block.clone(), area);
    let inner = block.inner(area);
    if inner.width < 4 || inner.height == 0 {
        return;
    }
    let width = inner.width.saturating_sub(2).max(8);
    if app.wrap_width != width {
        app.wrap_width = width;
        app.wrap_cache.clear();
    }

    // The transcript is rebuilt only when its content, filter, selection, or
    // wrap width changes. Audio animation ticks and scroll keys then reuse the
    // cached lines and only render the visible slice.
    let cache_key = crate::app::TranscriptCacheKey {
        epoch: app.transcript_epoch,
        filter: app.transcript_filter,
        selected: app.selected_segment.clone(),
        wrap_width: width,
    };
    if app.transcript_cache_key.as_ref() != Some(&cache_key) {
        let (lines, line_to_seg) = build_transcript_lines(app, width);
        app.transcript_lines = lines;
        app.transcript_line_to_seg = line_to_seg;
        app.transcript_cache_key = Some(cache_key);
    }

    let total = app.transcript_lines.len();
    let visible = inner.height as usize;
    let max_scroll = total.saturating_sub(visible);
    // Overscrolling (Top, repeated PageUp at the top, wheel at the end)
    // must not accumulate: otherwise the first scroll-down presses only
    // unwind an invisible counter and the viewport appears stuck.
    if !app.viewport.follow {
        app.viewport.scroll_back = app.viewport.scroll_back.min(max_scroll);
    }
    let scroll_back = if app.viewport.follow {
        0
    } else {
        app.viewport.scroll_back
    };
    let offset = max_scroll.saturating_sub(scroll_back);
    let start = offset.min(total);
    let end = (start + visible).min(total);
    f.render_widget(Paragraph::new(&app.transcript_lines[start..end]), inner);

    // Thin scrollbar in the reserved right-hand columns; it makes the
    // scrollback position visible and confirms the pane is scrollable.
    let theme = &app.theme;
    let max_start = max_scroll;
    if max_start > 0 && visible > 0 {
        let thumb_h = ((visible * visible) / total).max(1).min(visible);
        let thumb_top = (start * (visible - thumb_h)) / max_start;
        let buf = f.buffer_mut();
        for row in 0..inner.height {
            let row = row as usize;
            let is_thumb = row >= thumb_top && row < thumb_top + thumb_h;
            let (symbol, color) = if is_thumb {
                ("█", theme.accent)
            } else {
                ("│", theme.faint)
            };
            buf.set_stringn(
                inner.x + inner.width.saturating_sub(1),
                inner.y + row as u16,
                symbol,
                1,
                Style::default().fg(color),
            );
        }
    }

    app.layout_hit = Some(std::rc::Rc::new(TranscriptHit {
        area: inner,
        line_to_seg: app.transcript_line_to_seg[start..end].to_vec(),
    }));
}

fn build_transcript_lines(
    app: &mut AppState,
    width: u16,
) -> (Vec<Line<'static>>, Vec<Option<String>>) {
    let theme = &app.theme;
    let mut lines: Vec<Line> = Vec::new();
    let mut line_to_seg: Vec<Option<String>> = Vec::new();
    let mut pending_wraps: Vec<((String, i64, u16), Vec<String>)> = Vec::new();
    let mut markers_by_time: Vec<_> = app.transcript.markers().to_vec();
    markers_by_time.sort_by_key(|m| m.key.start_ns);
    let mut marker_iter = markers_by_time.iter().peekable();

    for (_, seg) in app.transcript.segments() {
        if let Some(f) = app.transcript_filter {
            if seg.source != f {
                continue;
            }
        }
        let start_s = seg.time.start_ns / 1_000_000_000;
        let ts = format!(
            "{:02}:{:02}:{:02}",
            start_s / 3600,
            (start_s / 60) % 60,
            start_s % 60
        );
        let color = seg.speaker_color(&app.theme);
        let selected = app.selected_segment.as_deref() == Some(seg.id.as_str());
        while let Some(m) = marker_iter.peek() {
            if m.key.start_ns < seg.time.start_ns {
                lines.push(Line::from(Span::styled(
                    format!("── {} ──", m.label),
                    Style::default()
                        .fg(theme.faint)
                        .add_modifier(Modifier::ITALIC),
                )));
                line_to_seg.push(None);
                marker_iter.next();
            } else {
                break;
            }
        }
        let wall = app
            .session_started_at
            .map(|t0| wall_clock(t0 + seg.time.start_ns as f64 / 1_000_000_000.0));
        // Fixed-width duration column keeps the badge and body aligned when
        // utterances range from 0.5s to tens of seconds.
        // Five cells cover every realistic utterance (up to 99.9s in tenths,
        // then compact m/s); longer spans do not widen the common column.
        let duration = format!(
            "{:>5}",
            segment_duration(seg.time.start_ns, seg.time.end_ns)
        );
        let separator = if width >= 60 { " · " } else { " " };
        let mut stamp = ts;
        if let Some(wall) = wall {
            stamp.push_str(separator);
            stamp.push_str(&wall);
        }
        stamp.push_str(separator);
        stamp.push_str(&duration);
        let label_spans = segment_label_spans(seg, &stamp, theme, color, selected);
        let label_width: usize = label_spans
            .iter()
            .map(|span| UnicodeWidthStr::width(span.content.as_ref()))
            .sum();
        // Wide terminals put the label and the first text line together; a
        // narrow pane keeps the label on its own line so the body stays
        // readable. Leave at least 24 columns for the first body line.
        let inline = width as usize >= 50 && label_width + 1 + 24 <= width as usize;
        let body_width = if inline {
            width.saturating_sub((label_width + 1) as u16).max(8)
        } else {
            width
        };
        let wrapped = if let Some(cached) =
            app.wrap_cache
                .get(&(seg.id.clone(), seg.revision, body_width))
        {
            cached.clone()
        } else {
            let body = wrap_text(&sanitize_text(&seg.text), body_width as usize);
            pending_wraps.push(((seg.id.clone(), seg.revision, body_width), body.clone()));
            body
        };
        if inline {
            let mut spans = label_spans;
            spans.push(Span::raw(" "));
            let first = wrapped.first().map(String::as_str).unwrap_or("");
            push_body_spans(
                &mut spans,
                first,
                seg.text_final,
                selected,
                theme,
                wrapped.len() <= 1,
            );
            lines.push(Line::from(spans));
            line_to_seg.push(Some(seg.id.clone()));
            let indent = " ".repeat(label_width + 1);
            for (i, text_line) in wrapped.iter().enumerate().skip(1) {
                // Hanging indent: wrapped text starts under the first body
                // cell, never under the timestamps/badge.
                let mut spans = vec![Span::styled(indent.clone(), style_for(theme, selected))];
                push_body_spans(
                    &mut spans,
                    text_line,
                    seg.text_final,
                    selected,
                    theme,
                    i == wrapped.len() - 1,
                );
                lines.push(Line::from(spans));
                line_to_seg.push(Some(seg.id.clone()));
            }
        } else {
            for (i, text_line) in wrapped.iter().enumerate() {
                if i == 0 {
                    lines.push(Line::from(label_spans.clone()));
                    line_to_seg.push(Some(seg.id.clone()));
                }
                let mut spans = vec![Span::raw("  ")];
                push_body_spans(
                    &mut spans,
                    text_line,
                    seg.text_final,
                    selected,
                    theme,
                    i == wrapped.len() - 1,
                );
                lines.push(Line::from(spans));
                line_to_seg.push(Some(seg.id.clone()));
            }
        }
    }
    for m in marker_iter {
        lines.push(Line::from(Span::styled(
            format!("── {} ──", m.label),
            Style::default()
                .fg(theme.faint)
                .add_modifier(Modifier::ITALIC),
        )));
        line_to_seg.push(None);
    }
    for (key, body) in pending_wraps {
        app.cache_wrapped(key, body);
    }
    (lines, line_to_seg)
}

fn style_for(theme: &crate::theme::Theme, selected: bool) -> Style {
    if selected {
        Style::default()
            .bg(theme.selection_bg)
            .fg(theme.selection_fg)
    } else {
        Style::default()
    }
}

fn segment_label_spans(
    seg: &TranscriptSegment,
    stamp: &str,
    theme: &crate::theme::Theme,
    speaker: ratatui::style::Color,
    selected: bool,
) -> Vec<Span<'static>> {
    let (badge_fg, badge_bg) = match seg.source {
        AudioSourceKind::Remote => (theme.badge_sys_fg, theme.badge_sys_bg),
        AudioSourceKind::Microphone => (theme.badge_mic_fg, theme.badge_mic_bg),
        AudioSourceKind::File => (theme.badge_file_fg, theme.badge_file_bg),
    };
    let base = style_for(theme, selected);
    let badge_text = source_badge(seg.source);
    let mut spans = vec![
        Span::styled(format!("{stamp} "), base.fg(theme.dim)),
        Span::styled(
            badge_text.to_string(),
            Style::default().fg(badge_fg).bg(badge_bg),
        ),
    ];
    // FILE is one cell wider than SYS/MIC; pad the badge to a common width so
    // the body text starts on the same column for every source.
    let badge_pad = 4usize.saturating_sub(UnicodeWidthStr::width(badge_text));
    if badge_pad > 0 {
        spans.push(Span::styled(" ".repeat(badge_pad), base));
    }
    if let Some(speaker_part) = seg.speaker_display() {
        let speaker_part = if seg.speaker_final {
            speaker_part
        } else {
            format!("{speaker_part} (speaker pending)")
        };
        spans.push(Span::raw(" "));
        spans.push(Span::styled(
            speaker_part,
            style_for(theme, selected)
                .fg(speaker)
                .add_modifier(Modifier::BOLD),
        ));
    }
    spans
}

fn push_body_spans(
    spans: &mut Vec<Span<'static>>,
    text: &str,
    text_final: bool,
    selected: bool,
    theme: &crate::theme::Theme,
    cursor: bool,
) {
    if !text_final {
        spans.push(Span::styled(
            text.to_string(),
            style_for(theme, selected)
                .fg(theme.dim)
                .add_modifier(Modifier::ITALIC),
        ));
        if cursor {
            spans.push(Span::styled("▌", style_for(theme, selected).fg(theme.dim)));
        }
    } else {
        spans.push(Span::styled(
            text.to_string(),
            style_for(theme, selected).fg(theme.fg),
        ));
    }
}

fn log_line(theme: &crate::theme::Theme, entry: &crate::app::LogEntry) -> Line<'static> {
    use crate::app::LogKind;
    let (level, level_color) = match entry.kind {
        LogKind::Info => ("INFO", theme.faint),
        LogKind::Warn => ("WARN", theme.warn),
        LogKind::Error => ("ERR ", theme.error),
    };
    let text_color = match entry.kind {
        LogKind::Info => theme.dim,
        LogKind::Warn => theme.warn,
        LogKind::Error => theme.error,
    };
    Line::from(vec![
        Span::styled(
            format!("{} ", wall_clock(entry.at)),
            Style::default().fg(theme.faint),
        ),
        Span::styled(
            format!("{level} "),
            Style::default()
                .fg(level_color)
                .add_modifier(Modifier::BOLD),
        ),
        Span::styled(sanitize_text(&entry.text), Style::default().fg(text_color)),
    ])
}

fn segment_duration(start_ns: i64, end_ns: i64) -> String {
    let seconds = ((end_ns - start_ns).max(0) as f64) / 1_000_000_000.0;
    if seconds >= 3600.0 {
        let hours = (seconds / 3600.0) as u64;
        let minutes = ((seconds / 60.0) as u64) % 60;
        format!("{hours}h{minutes:02}m")
    } else if seconds >= 100.0 {
        let minutes = (seconds / 60.0) as u64;
        let remainder = (seconds - minutes as f64 * 60.0).floor() as u64;
        format!("{minutes}m{remainder:02}s")
    } else {
        // 59.9s and 62.4s are both five cells; the duration column stays
        // narrow while still covering utterances over one minute.
        format!("{seconds:.1}s")
    }
}

fn wall_clock(seconds: f64) -> String {
    let secs = seconds.max(0.0) as libc::time_t;
    let mut tm: libc::tm = unsafe { std::mem::zeroed() };
    let result = unsafe { libc::localtime_r(&secs, &mut tm) };
    if result.is_null() {
        return "--:--:--".to_string();
    }
    format!("{:02}:{:02}:{:02}", tm.tm_hour, tm.tm_min, tm.tm_sec)
}

fn capture_route(app: &AppState) -> &'static str {
    match app.config.as_ref().map(|c| &c.remote) {
        Some(crate::rpc::dto::CaptureSelection::File { .. }) => "file",
        Some(crate::rpc::dto::CaptureSelection::InputDevice { .. }) => "device",
        Some(crate::rpc::dto::CaptureSelection::BundleId { .. }) => "app",
        Some(crate::rpc::dto::CaptureSelection::ProcessIds { .. }) => "pids",
        Some(crate::rpc::dto::CaptureSelection::SystemWide) => "system",
        None => "-",
    }
}

fn render_modal(f: &mut Frame, area: Rect, app: &AppState, kind: ModalKind) {
    let theme = &app.theme;
    let (w, h) = match kind {
        ModalKind::Help => (60, 22),
        ModalKind::Diagnostics => (64, 18),
        ModalKind::ConfirmQuit => (62, 6),
        ModalKind::Sources => (72, 12),
        ModalKind::Assets => (56, 12),
        ModalKind::ExportResult => (56, 8),
    };
    let modal_area = centered_rect(w, h, area);
    f.render_widget(Clear, modal_area);
    let block = Block::default()
        .borders(Borders::ALL)
        .title(Span::styled(
            format!(" {} ", modal_title(kind)),
            Style::default().fg(theme.border_active),
        ))
        .border_style(Style::default().fg(theme.border))
        .style(Style::default().bg(theme.bg_alt));
    f.render_widget(block.clone(), modal_area);
    let inner = block.inner(modal_area);
    match kind {
        ModalKind::Help => {
            let key = Style::default().fg(theme.accent);
            let text = Style::default().fg(theme.fg);
            let row = |k: &str, t: &str| -> Line<'static> {
                Line::from(vec![
                    Span::styled(format!("{:<7}", k), key),
                    Span::styled(t.to_string(), text),
                ])
            };
            f.render_widget(
                Paragraph::new(vec![
                    row("c", "choose capture source"),
                    row("a", "assets / permissions"),
                    row("j/k", "scroll transcript"),
                    row("PgUp/PgDn", "page, Home/End jump"),
                    row("f/space", "toggle follow tail"),
                    row("t", "cycle transcript source filter"),
                    row("wheel", "scroll, click selects"),
                    row("e", "export (after session ends)"),
                    row("?", "this help"),
                    row("Esc", "close modal"),
                    row("q", "quit (confirm)"),
                    row("Ctrl-C", "quit now"),
                ])
                .wrap(Wrap { trim: false }),
                inner,
            )
        }
        ModalKind::Diagnostics => {
            let (stderr_lines, stderr_bytes) = app.stderr_totals;
            let metrics = app.metrics.as_ref();
            let lag = metrics
                .and_then(|m| m.asr_lag_ms)
                .map(|v| format!("{v:.0}ms"))
                .unwrap_or_else(|| "-".to_string());
            let queue = metrics
                .and_then(|m| m.queue_high_water)
                .map(|v| v.to_string())
                .unwrap_or_else(|| "-".to_string());
            let cpu = metrics.and_then(|m| m.cpu_percent).unwrap_or(0.0);
            let rss = metrics.and_then(|m| m.rss_bytes).unwrap_or(0) as f64 / 1_048_576.0;
            let speakers = if app.speakers_enabled {
                format!("{} labeled", app.speaker_stats().len())
            } else {
                "off".to_string()
            };
            let storage = app
                .config
                .as_ref()
                .map(|c| {
                    if c.storage.enabled {
                        "saving"
                    } else {
                        "no-save"
                    }
                })
                .unwrap_or("-");
            let mut lines = vec![
                Line::from(Span::styled(
                    format!("lag {lag}  |  queue {queue}  |  CPU {cpu:.0}%  |  RAM {rss:.0}MB"),
                    Style::default().fg(theme.fg),
                )),
                Line::from(Span::styled(
                    format!(
                        "locale {}  |  capture {}  |  sources {}  |  speakers {speakers}",
                        app.locale,
                        capture_route(app),
                        app.sources.len()
                    ),
                    Style::default().fg(theme.fg),
                )),
                Line::from(Span::styled(
                    format!("storage: {storage}"),
                    Style::default().fg(theme.fg),
                )),
                Line::from(Span::styled(
                    format!(
                        "warnings: {} shown, {} suppressed",
                        app.warnings.iter().count(),
                        app.warnings.suppressed_total()
                    ),
                    Style::default().fg(theme.fg),
                )),
                Line::from(Span::styled(
                    format!(
                        "generation {}  |  delivery {}",
                        app.generation, app.last_delivery
                    ),
                    Style::default().fg(theme.fg),
                )),
                Line::from(Span::styled(
                    format!(
                        "retained {} bytes  |  evictions {}",
                        app.transcript.retained_bytes(),
                        app.transcript.evictions
                    ),
                    Style::default().fg(theme.fg),
                )),
                Line::from(Span::styled(
                    format!(
                        "worker stderr: {stderr_lines} lines in tail, {stderr_bytes} total bytes"
                    ),
                    Style::default().fg(theme.fg),
                )),
            ];
            if !app.log.is_empty() {
                lines.push(Line::from(Span::styled(
                    "recent events:",
                    Style::default().fg(theme.dim),
                )));
                let recent = (inner.height as usize).saturating_sub(lines.len());
                let start = app.log.len().saturating_sub(recent.min(5));
                lines.extend(
                    app.log
                        .iter()
                        .skip(start)
                        .map(|entry| log_line(theme, entry)),
                );
            }
            f.render_widget(Paragraph::new(lines).wrap(Wrap { trim: false }), inner);
        }
        ModalKind::ConfirmQuit => f.render_widget(
            Paragraph::new(vec![
                Line::from(Span::styled(
                    "Quit shiina? The active session will be stopped.",
                    Style::default().fg(theme.fg),
                )),
                Line::from(Span::styled(
                    "[q] again to quit / [Esc] cancel",
                    Style::default().fg(theme.dim),
                )),
            ])
            .wrap(Wrap { trim: false }),
            inner,
        ),
        ModalKind::Sources => {
            if app.sources.is_empty() {
                f.render_widget(
                    Paragraph::new(Span::styled(
                        "no sources reported",
                        Style::default().fg(theme.dim),
                    )),
                    inner,
                );
            } else {
                let items: Vec<ListItem> = app
                    .sources
                    .iter()
                    .enumerate()
                    .map(|(i, s)| {
                        let marker = if Some(i) == Some(app.modal_cursor) {
                            ">"
                        } else {
                            " "
                        };
                        ListItem::new(Line::from(Span::styled(
                            format!(
                                "{} [{}] {}",
                                marker,
                                s.kind,
                                s.display_name.clone().unwrap_or_else(|| s.id.clone())
                            ),
                            Style::default().fg(theme.fg),
                        )))
                    })
                    .collect();
                f.render_widget(
                    List::new(items).highlight_style(
                        Style::default()
                            .bg(theme.selection_bg)
                            .fg(theme.selection_fg),
                    ),
                    inner,
                );
            }
        }
        ModalKind::Assets => {
            let caps = app
                .caps
                .clone()
                .map(|c| {
                    format!(
                        "locales {:?} diarization {} audio_levels {} spectrum {}",
                        c.locales, c.diarization, c.audio_levels, c.spectrum
                    )
                })
                .unwrap_or_else(|| "unknown".to_string());
            f.render_widget(
                Paragraph::new(Line::from(Span::styled(
                    caps,
                    Style::default().fg(theme.fg),
                )))
                .wrap(Wrap { trim: false }),
                inner,
            );
        }
        ModalKind::ExportResult => {
            let text = match &app.export_result {
                Some(res) => match &res.path {
                    Some(p) => format!("exported: {p}"),
                    None => format!("export failed: {}", res.error.clone().unwrap_or_default()),
                },
                None => "no export result".to_string(),
            };
            f.render_widget(
                Paragraph::new(Span::styled(text, Style::default().fg(theme.fg)))
                    .wrap(Wrap { trim: false }),
                inner,
            );
        }
    }
}

fn modal_title(kind: ModalKind) -> &'static str {
    match kind {
        ModalKind::Help => " help ",
        ModalKind::Diagnostics => " diagnostics ",
        ModalKind::ConfirmQuit => " quit? ",
        ModalKind::Sources => " sources ",
        ModalKind::Assets => " assets ",
        ModalKind::ExportResult => " export ",
    }
}

fn centered_rect(w: u16, h: u16, area: Rect) -> Rect {
    let w = w.min(area.width);
    let h = h.min(area.height);
    Rect {
        x: area.x + (area.width.saturating_sub(w)) / 2,
        y: area.y + (area.height.saturating_sub(h)) / 2,
        width: w,
        height: h,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn wrap_cjk_respects_display_width() {
        let text = "おはようございます。会議を始めます。";
        let lines = wrap_text(text, 12);
        assert!(lines.len() >= 2);
        for l in &lines {
            assert!(l.width() <= 12, "line too wide: {l} ({})", l.width());
        }
        assert_eq!(lines.concat().replace(' ', ""), text.replace(' ', ""));
    }

    #[test]
    fn wrap_prefers_space_breaks_for_latin() {
        let text = "alpha beta gamma delta";
        let lines = wrap_text(text, 11);
        assert_eq!(lines.first().unwrap().trim_end(), "alpha beta");
    }

    #[test]
    fn wrap_hard_breaks_long_tokens() {
        let lines = wrap_text(&"x".repeat(30), 10);
        assert_eq!(lines.len(), 3);
        assert!(lines.iter().all(|l| l.chars().count() == 10));
    }

    #[test]
    fn sanitize_strips_ansi_and_controls() {
        let cleaned = sanitize_text("ok\u{1b}[31mred\u{1b}[0m\u{7}done\u{8}");
        assert_eq!(cleaned, "okred done ");
        assert!(cleaned.chars().all(|c| !c.is_control()));
    }
}
