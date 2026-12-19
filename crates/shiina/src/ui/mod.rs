pub mod keys;

use crate::app::{AppState, ConnState, ModalKind, SessionPhase, TranscriptHit};
use crate::rpc::dto::{AudioSourceKind, TranscriptSegment};
use ratatui::layout::{Constraint, Layout, Rect};
use ratatui::style::{Modifier, Style};
use ratatui::symbols;
use ratatui::text::{Line, Span};
use ratatui::widgets::{
    Axis, BarChart, Block, Borders, Chart, Clear, Dataset, GraphType, List, ListItem, Paragraph,
    Sparkline, Wrap,
};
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
        AudioSourceKind::Remote => "[SYS]",
        AudioSourceKind::Microphone => "[MIC]",
        AudioSourceKind::File => "[FILE]",
    }
}

pub fn render(f: &mut Frame, app: &mut AppState) {
    let area = f.area();
    // Copy the palette up front: holding &app.theme across the &mut-app
    // widget calls would pin the immutable borrow.
    let bg = app.theme.bg;
    let fg = app.theme.fg;
    // Paint the whole canvas with the theme background FIRST so blank cells
    // never fall back to the terminal default (latte body text on a dark
    // pane is unreadable otherwise); widgets patch over it.
    f.buffer_mut()
        .set_style(area, Style::default().bg(bg).fg(fg));
    if area.width < 40 || area.height < 10 {
        render_too_small(f, area, app);
        return;
    }
    let rows = Layout::vertical([
        Constraint::Length(2),
        Constraint::Min(6),
        Constraint::Length(1),
    ])
    .split(area);
    render_status(f, rows[0], app);
    render_main(f, rows[1], app);
    render_hints(f, rows[2], app);
    if let Some(kind) = app.modal {
        render_modal(f, area, app, kind);
    }
    normalize_background(f, area, bg);
}

/// Final pass: widgets rendered with `Style::default()` write bg=Reset (the
/// terminal default) back over the canvas fill. Repaint only those cells
/// with the theme background; deliberately themed surfaces (header pill,
/// modal bg_alt, selection) are left untouched.
fn normalize_background(f: &mut Frame, area: Rect, bg: ratatui::style::Color) {
    let buf = f.buffer_mut();
    for y in area.y..area.y + area.height {
        for x in area.x..area.x + area.width {
            let cell = &mut buf[(x, y)];
            if cell.bg == ratatui::style::Color::Reset {
                cell.bg = bg;
            }
        }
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

fn render_status(f: &mut Frame, area: Rect, app: &AppState) {
    let theme = &app.theme;
    let rows = Layout::vertical([Constraint::Length(1), Constraint::Length(1)]).split(area);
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
    let sim = if app.mock { " [SIMULATION]" } else { "" };
    let title = format!(
        " shiina{} v{} | {} | {} | {} ",
        sim,
        env!("CARGO_PKG_VERSION"),
        app.locale,
        conn,
        phase
    );
    let style = if app.mock {
        Style::default()
            .fg(theme.header_sim_fg)
            .bg(theme.header_sim_bg)
    } else {
        Style::default().fg(theme.header_fg).bg(theme.header_bg)
    }
    .add_modifier(Modifier::BOLD);
    f.render_widget(
        Paragraph::new(Line::from(Span::styled(title, style))),
        rows[0],
    );

    let timer = match app.session_started_at {
        Some(t0) => {
            let s = (app.now - t0).max(0.0) as u64;
            format!("{:02}:{:02}:{:02}", s / 3600, (s / 60) % 60, s % 60)
        }
        None => "--:--:--".to_string(),
    };
    let lag = app
        .metrics
        .as_ref()
        .and_then(|m| m.asr_lag_ms)
        .map(|v| format!("{:.0}ms", v))
        .unwrap_or_else(|| "-".into());
    let backlog = app
        .metrics
        .as_ref()
        .and_then(|m| m.queue_high_water)
        .map(|v| v.to_string())
        .unwrap_or_else(|| "-".into());
    let dropped = app
        .dropped_frames_total
        .map(|v| v.to_string())
        .unwrap_or_else(|| "-".into());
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
    let strip = format!(
        "T {} | lag {} | backlog {} | dropped {} | segs {} | gaps {} | wrn {} | {}",
        timer,
        lag,
        backlog,
        dropped,
        app.transcript.len(),
        app.gap_count,
        app.warnings.iter().count(),
        storage
    );
    f.render_widget(
        Paragraph::new(Line::from(Span::styled(
            strip,
            Style::default().fg(theme.dim),
        ))),
        rows[1],
    );
}

fn render_main(f: &mut Frame, area: Rect, app: &mut AppState) {
    if area.width >= 100 {
        let cols = Layout::horizontal([
            Constraint::Length(32),
            Constraint::Min(30),
            Constraint::Length(34),
        ])
        .split(area);
        let left = Layout::vertical([Constraint::Percentage(50), Constraint::Percentage(50)])
            .split(cols[0]);
        let right = Layout::vertical([Constraint::Length(9), Constraint::Min(6)]).split(cols[2]);
        render_audio_panel(f, left[0], app);
        render_sources_panel(f, left[1], app);
        render_transcript_panel(f, cols[1], app);
        render_speakers_panel(f, right[0], app);
        render_diagnostics_panel(f, right[1], app);
    } else if area.width >= 64 && area.height >= 14 {
        let rows = Layout::vertical([Constraint::Min(6), Constraint::Length(9)]).split(area);
        let top = Layout::horizontal([Constraint::Length(34), Constraint::Min(20)]).split(rows[0]);
        let bottom =
            Layout::horizontal([Constraint::Percentage(40), Constraint::Min(20)]).split(rows[1]);
        render_audio_panel(f, top[0], app);
        render_transcript_panel(f, top[1], app);
        render_sources_panel(f, bottom[0], app);
        let right = Layout::vertical([Constraint::Length(5), Constraint::Min(4)]).split(bottom[1]);
        render_speakers_panel(f, right[0], app);
        render_diagnostics_panel(f, right[1], app);
    } else {
        let mut rows = vec![
            Constraint::Length(5),
            Constraint::Min(6),
            Constraint::Length(4),
            Constraint::Length(4),
        ];
        if app.speakers_enabled {
            rows.push(Constraint::Length(3));
        }
        let stack = Layout::vertical(rows).split(area);
        render_audio_panel(f, stack[0], app);
        render_transcript_panel(f, stack[1], app);
        render_sources_panel(f, stack[2], app);
        render_diagnostics_panel(f, stack[3], app);
        if app.speakers_enabled {
            render_speakers_panel(f, stack[4], app);
        }
    }
}

fn panel_block<'a>(title: &str, theme: &crate::theme::Theme, active: bool) -> Block<'a> {
    Block::default()
        .borders(Borders::ALL)
        .title(Span::styled(
            format!(" {title} "),
            Style::default().fg(if active {
                theme.border_active
            } else {
                theme.faint
            }),
        ))
        .border_style(Style::default().fg(theme.border))
}

struct MeterBarSpec {
    label: &'static str,
    color: ratatui::style::Color,
    display: f64,
    peak: f64,
    clipped: bool,
    stale: bool,
}

fn meter_bar_line(theme: &crate::theme::Theme, spec: &MeterBarSpec, width: usize) -> Line<'static> {
    let MeterBarSpec {
        label,
        color,
        display,
        peak,
        clipped,
        stale,
    } = spec;
    let bar_width = width.saturating_sub(14).max(4);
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
            bar.push('░');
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
        Span::styled(bar, Style::default().fg(bar_color)),
        Span::styled(
            format!(" {:>3}%", (*display * 100.0) as i64),
            Style::default().fg(theme.fg),
        ),
        Span::styled(
            if *clipped { " CLIP" } else { "" },
            Style::default()
                .fg(theme.clipping)
                .add_modifier(Modifier::BOLD),
        ),
    ])
}

fn level_chart(
    hist: &[(f64, f64)],
    color: ratatui::style::Color,
    fill: ratatui::style::Color,
) -> Chart<'_> {
    let len = hist.len().max(2) as f64;
    let fill = Dataset::default()
        .marker(symbols::Marker::HalfBlock)
        .graph_type(GraphType::Area)
        .fill_to_y(0.0)
        .style(Style::default().fg(fill))
        .data(hist);
    let line = Dataset::default()
        .marker(symbols::Marker::HalfBlock)
        .graph_type(GraphType::Line)
        .style(Style::default().fg(color))
        .data(hist);
    Chart::new(vec![fill, line])
        .x_axis(
            Axis::default()
                .bounds([0.0, len])
                .labels(Vec::<&str>::new()),
        )
        .y_axis(
            Axis::default()
                .bounds([0.0, 1.0])
                .labels(Vec::<&str>::new()),
        )
}

/// The remote-side capture is `remote` for process/system audio and `file`
/// for file input; the AUDIO panel and spectrum show whichever is active.
fn primary_audio_source(app: &AppState) -> AudioSourceKind {
    if matches!(
        app.config.as_ref().map(|c| &c.remote),
        Some(crate::rpc::dto::CaptureSelection::File { .. })
    ) {
        return AudioSourceKind::File;
    }
    let has_file = app.audio.contains_key("file") || app.spectrum.contains_key("file");
    let has_remote = app.audio.contains_key("remote") || app.spectrum.contains_key("remote");
    if has_file && !has_remote {
        AudioSourceKind::File
    } else {
        AudioSourceKind::Remote
    }
}

fn render_audio_panel(f: &mut Frame, area: Rect, app: &AppState) {
    let theme = &app.theme;
    let block = panel_block("AUDIO", theme, true);
    f.render_widget(block.clone(), area);
    let inner = block.inner(area);
    if inner.height < 2 || inner.width < 16 {
        return;
    }
    let primary = primary_audio_source(app);
    let primary_label = if primary == AudioSourceKind::File {
        "FILE"
    } else {
        "SYSTEM"
    };
    let bar_w = inner.width as usize;
    // Reserve one FFT row even on tiny panels; history charts share what is
    // left over the two meter rows.
    let fft_reserve = 1u16.min(inner.height.saturating_sub(2));
    let meters_h = 2u16.min(inner.height);
    let chart_h = (inner.height.saturating_sub(meters_h + fft_reserve) / 2).min(4);
    let mut row = 0u16;
    for (label, key, color) in [
        (primary_label, primary, theme.meter_sys),
        ("MIC", AudioSourceKind::Microphone, theme.meter_mic),
    ] {
        if row >= inner.height {
            return;
        }
        let meter = app.audio.get(key.as_str());
        let display = meter.map(|m| m.display).unwrap_or(0.0);
        let peak = meter.map(|m| m.peak).unwrap_or(0.0);
        let clipped = meter.map(|m| m.clipped).unwrap_or(false);
        let stale = app.is_stale_audio(key.as_str());
        f.render_widget(
            Paragraph::new(meter_bar_line(
                theme,
                &MeterBarSpec {
                    label,
                    color,
                    display,
                    peak,
                    clipped,
                    stale,
                },
                bar_w,
            )),
            Rect {
                height: 1,
                ..area_at(inner, row)
            },
        );
        row += 1;
        // Fixed 4-row history per source (bounded by the shared budget).
        let avail = (inner.height - row).min(chart_h);
        if avail >= 2 {
            let hist: Vec<(f64, f64)> = meter
                .map(|m| {
                    m.history
                        .iter()
                        .enumerate()
                        .map(|(i, v)| (i as f64, *v))
                        .collect()
                })
                .unwrap_or_else(|| vec![(0.0, 0.0)]);
            f.render_widget(
                level_chart(&hist, color, theme.level_fill),
                Rect {
                    height: avail,
                    ..area_at(inner, row)
                },
            );
            row += avail;
        }
    }
    if row >= inner.height {
        return;
    }
    let rest_h = inner.height - row;
    let rest = Rect {
        height: rest_h,
        ..area_at(inner, row)
    };
    let caps_spectrum = app.caps.as_ref().map(|c| c.spectrum).unwrap_or(false);
    let state = app.spectrum.get(primary.as_str());
    let has_spectrum = caps_spectrum && state.is_some_and(|s| !s.bins.is_empty());
    if !has_spectrum {
        // Fallback ribbon keeps its own inline "FFT n/a" label.
        let meter = app.audio.get(AudioSourceKind::Remote.as_str());
        let ribbon = match meter {
            Some(m) => crate::animation::render_ribbon(
                m,
                rest.width.saturating_sub(2) as usize,
                app.reduced_motion,
                app.now,
            ),
            None => " ".repeat(rest.width.saturating_sub(2) as usize),
        };
        f.render_widget(
            Paragraph::new(Line::from(vec![
                Span::styled("FFT n/a ", Style::default().fg(theme.faint)),
                Span::styled(ribbon, Style::default().fg(theme.animation_fg)),
            ])),
            rest,
        );
        row += 1;
    } else if rest_h >= 3 {
        let stale = state.unwrap().is_stale(app.now);
        f.render_widget(
            Paragraph::new(Line::from(Span::styled(
                if stale { "FFT (stale)" } else { "FFT" },
                Style::default().fg(theme.faint),
            ))),
            Rect {
                height: 1,
                ..area_at(inner, row)
            },
        );
        row += 1;
        let fft_h = (inner.height - row).min(6);
        if fft_h >= 2 {
            render_spectrum(
                f,
                Rect {
                    height: fft_h,
                    ..area_at(inner, row)
                },
                app,
                primary,
            );
            row += fft_h;
        }
    } else {
        // One-row mini spectrum for panels too small for the bar chart.
        let bins = state.map(|s| s.bins.clone()).unwrap_or_default();
        let mini = mini_spectrum(&bins, rest.width.saturating_sub(4) as usize);
        f.render_widget(
            Paragraph::new(Line::from(vec![
                Span::styled("FFT ", Style::default().fg(theme.faint)),
                Span::styled(mini, Style::default().fg(theme.animation_fg)),
            ])),
            rest,
        );
        row += 1;
    }
    // Per-source status lines fill any leftover height.
    if row < inner.height {
        let lines: Vec<Line> = [
            (primary_label, primary),
            ("MIC", AudioSourceKind::Microphone),
        ]
        .iter()
        .map(|(label, key)| {
            let meter = app.audio.get(key.as_str());
            let display = meter.map(|m| m.display).unwrap_or(0.0);
            let peak = meter.map(|m| m.peak).unwrap_or(0.0);
            let clipped = meter.map(|m| m.clipped).unwrap_or(false);
            let stale = app.is_stale_audio(key.as_str());
            let state_word = if clipped {
                "CLIP"
            } else if stale {
                "STALE"
            } else {
                "live"
            };
            Line::from(Span::styled(
                format!(
                    "{label} {:.0}% peak {:.0}% {state_word}",
                    display * 100.0,
                    peak * 100.0
                ),
                Style::default().fg(theme.faint),
            ))
        })
        .collect();
        f.render_widget(
            Paragraph::new(lines),
            Rect {
                height: inner.height - row,
                ..area_at(inner, row)
            },
        );
    }
}

/// One-row textual spectrum for panels too small for the bar chart.
fn mini_spectrum(bins: &[f64], width: usize) -> String {
    const RAMP: [char; 8] = [' ', '▁', '▂', '▃', '▄', '▅', '▆', '█'];
    let bars = aggregate_bins(bins, width.max(1));
    bars.iter()
        .map(|b| RAMP[(b.clamp(0.0, 1.0) * 7.0).round() as usize])
        .collect()
}

fn area_at(inner: Rect, row: u16) -> Rect {
    Rect {
        y: inner.y + row,
        height: inner.height.saturating_sub(row),
        ..inner
    }
}

fn render_spectrum(f: &mut Frame, area: Rect, app: &AppState, source: AudioSourceKind) {
    let theme = &app.theme;
    if inner_h(area) < 2 || inner_w(area) < 12 {
        return;
    }
    let inner = Rect {
        x: area.x + 1,
        y: area.y + 1,
        width: area.width.saturating_sub(2),
        height: area.height.saturating_sub(2),
    };
    let caps_spectrum = app.caps.as_ref().map(|c| c.spectrum).unwrap_or(false);
    let state = app.spectrum.get(AudioSourceKind::Remote.as_str());
    if !caps_spectrum || state.is_none() || state.is_some_and(|s| s.bins.is_empty()) {
        let meter = app.audio.get(AudioSourceKind::Remote.as_str());
        let ribbon = match meter {
            Some(m) => crate::animation::render_ribbon(
                m,
                inner.width as usize,
                app.reduced_motion,
                app.now,
            ),
            None => " ".repeat(inner.width as usize),
        };
        f.render_widget(
            Paragraph::new(Line::from(vec![
                Span::styled("FFT n/a ", Style::default().fg(theme.faint)),
                Span::styled(ribbon, Style::default().fg(theme.animation_fg)),
            ])),
            inner,
        );
        return;
    }
    let state = state.unwrap();
    let stale = state.is_stale(app.now);
    let width = inner.width as usize;
    let target = (width / 2).clamp(24, 32);
    let bars = aggregate_bins(&state.bins, target);
    let bw = if target * 2 <= width { 2 } else { 1 };
    let scale = if stale { 0.0 } else { 1.0 };
    let data: Vec<ratatui::widgets::Bar> = bars
        .iter()
        .map(|v| {
            ratatui::widgets::Bar::default()
                .value((v * scale * 100.0) as u64)
                .label("")
        })
        .collect();
    f.render_widget(
        BarChart::default()
            .data(ratatui::widgets::BarGroup::default().bars(&data))
            .bar_width(bw as u16)
            .bar_gap(0)
            .max(100)
            .bar_style(Style::default().fg(theme.meter_sys))
            .label_style(Style::default().fg(theme.faint)),
        inner,
    );
}

fn aggregate_bins(bins: &[f64], target: usize) -> Vec<f64> {
    let target = target.max(1);
    if bins.is_empty() {
        return vec![0.0; target];
    }
    (0..target)
        .map(|i| {
            let start = i * bins.len() / target;
            let end = ((i + 1) * bins.len() / target).max(start + 1);
            bins[start..end.min(bins.len())]
                .iter()
                .cloned()
                .fold(0.0f64, f64::max)
        })
        .collect()
}

fn inner_h(area: Rect) -> u16 {
    area.height
}

fn inner_w(area: Rect) -> u16 {
    area.width
}

fn render_transcript_panel(f: &mut Frame, area: Rect, app: &mut AppState) {
    let theme = &app.theme;
    let title = match app.transcript_filter {
        Some(crate::rpc::dto::AudioSourceKind::Remote) => "TRANSCRIPT [SYS]",
        Some(crate::rpc::dto::AudioSourceKind::Microphone) => "TRANSCRIPT [MIC]",
        Some(_) => "TRANSCRIPT [FILE]",
        None => "TRANSCRIPT",
    };
    let block = panel_block(title, theme, false);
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
        let wrapped =
            if let Some(cached) = app.wrap_cache.get(&(seg.id.clone(), seg.revision, width)) {
                cached.clone()
            } else {
                let body = wrap_text(&sanitize_text(&seg.text), width as usize);
                pending_wraps.push(((seg.id.clone(), seg.revision, width), body.clone()));
                body
            };
        for (i, text_line) in wrapped.iter().enumerate() {
            if i == 0 {
                let line = segment_label_line(seg, &ts, theme, color, selected);
                lines.push(line);
                line_to_seg.push(Some(seg.id.clone()));
            }
            let mut spans = vec![Span::raw("  ")];
            if !seg.text_final {
                spans.push(Span::styled(
                    text_line.clone(),
                    style_for(theme, selected)
                        .fg(theme.dim)
                        .add_modifier(Modifier::ITALIC),
                ));
                if i == wrapped.len() - 1 {
                    spans.push(Span::styled("▌", style_for(theme, selected).fg(theme.dim)));
                }
            } else {
                spans.push(Span::styled(
                    text_line.clone(),
                    style_for(theme, selected).fg(theme.fg),
                ));
            }
            lines.push(Line::from(spans));
            line_to_seg.push(Some(seg.id.clone()));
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

    let total = lines.len();
    let visible = inner.height as usize;
    let scroll_back = if app.viewport.follow {
        0
    } else {
        app.viewport.scroll_back.min(total.saturating_sub(visible))
    };
    let offset = total.saturating_sub(visible).saturating_sub(scroll_back) as u16;
    let para = Paragraph::new(lines).scroll((offset, 0));
    f.render_widget(para, inner);
    app.layout_hit = Some(std::rc::Rc::new(TranscriptHit {
        area: inner,
        line_to_seg: line_to_seg
            .into_iter()
            .skip(offset as usize)
            .take(visible)
            .collect(),
    }));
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

fn segment_label_line(
    seg: &TranscriptSegment,
    ts: &str,
    theme: &crate::theme::Theme,
    speaker: ratatui::style::Color,
    selected: bool,
) -> Line<'static> {
    let (badge_fg, badge_bg) = match seg.source {
        AudioSourceKind::Remote => (theme.badge_sys_fg, theme.badge_sys_bg),
        AudioSourceKind::Microphone => (theme.badge_mic_fg, theme.badge_mic_bg),
        AudioSourceKind::File => (theme.badge_file_fg, theme.badge_file_bg),
    };
    let base = style_for(theme, selected);
    let badge = Span::styled(
        source_badge(seg.source).to_string(),
        Style::default().fg(badge_fg).bg(badge_bg),
    );
    let mut spans = vec![Span::styled(format!("{ts} "), base.fg(theme.dim)), badge];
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
    Line::from(spans)
}

fn render_sources_panel(f: &mut Frame, area: Rect, app: &AppState) {
    let theme = &app.theme;
    let block = panel_block("SOURCES", theme, false);
    f.render_widget(block.clone(), area);
    let inner = block.inner(area);
    if inner.height == 0 || inner.width < 10 {
        return;
    }
    let mut lines: Vec<Line> = Vec::new();
    let route = match &app.config {
        Some(cfg) => {
            let remote = match &cfg.remote {
                crate::rpc::dto::CaptureSelection::BundleId { bundle_id } => {
                    format!("app {bundle_id}")
                }
                crate::rpc::dto::CaptureSelection::ProcessIds { process_ids } => {
                    format!("pids {process_ids:?}")
                }
                crate::rpc::dto::CaptureSelection::SystemWide => "system-wide".to_string(),
                crate::rpc::dto::CaptureSelection::InputDevice { uid } => format!("device {uid}"),
                crate::rpc::dto::CaptureSelection::File { path, .. } => {
                    format!("file {path}")
                }
            };
            format!("route: {remote}")
        }
        None => "route: -".to_string(),
    };
    lines.push(Line::from(Span::styled(
        route,
        Style::default().fg(theme.accent),
    )));
    if app.sources.is_empty() {
        lines.push(Line::from(Span::styled(
            "no sources reported (c: list)",
            Style::default().fg(theme.faint),
        )));
    } else {
        for s in app.sources.iter().take(inner.height as usize - 1) {
            let name = s.display_name.clone().unwrap_or_else(|| s.id.clone());
            let pid = s.pid.map(|p| format!(" ({p})")).unwrap_or_default();
            lines.push(Line::from(Span::styled(
                format!("[{}] {}{}", s.kind, name, pid),
                Style::default().fg(theme.fg),
            )));
        }
    }
    f.render_widget(Paragraph::new(lines), inner);
}

fn render_speakers_panel(f: &mut Frame, area: Rect, app: &AppState) {
    let theme = &app.theme;
    let title = if app.speakers_enabled {
        "SPEAKERS"
    } else {
        "SPEAKERS (off)"
    };
    let block = panel_block(title, theme, app.speakers_enabled);
    f.render_widget(block.clone(), area);
    let inner = block.inner(area);
    if inner.height == 0 || inner.width < 12 {
        return;
    }
    if !app.speakers_enabled {
        f.render_widget(
            Paragraph::new(vec![
                Line::from(Span::styled(
                    "diarization: off",
                    Style::default().fg(theme.dim),
                )),
                Line::from(Span::styled(
                    "--diarization streaming (experimental)",
                    Style::default().fg(theme.faint),
                )),
            ]),
            inner,
        );
        return;
    }
    let stats = app.speaker_stats();
    if stats.is_empty() {
        f.render_widget(
            Paragraph::new(Span::styled(
                "no speakers yet",
                Style::default().fg(theme.faint),
            )),
            inner,
        );
        return;
    }
    let window_ns: i64 = 30_000_000_000;
    let max_end = stats.iter().map(|s| s.last_end_ns).max().unwrap_or(0);
    let strip_w = inner.width.saturating_sub(4).max(8);
    let mut lines: Vec<Line> = Vec::new();
    for stat in stats.iter().take(inner.height as usize) {
        let timeline = activity_strip(app, stat, max_end, window_ns, strip_w as usize);
        let last_seen = max_end.saturating_sub(stat.last_end_ns) / 1_000_000_000;
        lines.push(Line::from(vec![
            Span::styled(
                format!("{:<12}", stat.label),
                Style::default().fg(stat.color).add_modifier(Modifier::BOLD),
            ),
            Span::styled(
                format!("{}s {}s ago", stat.talk_secs, last_seen),
                Style::default().fg(theme.dim),
            ),
        ]));
        lines.push(Line::from(Span::styled(
            timeline,
            Style::default().fg(stat.color),
        )));
    }
    let overlap = app
        .transcript
        .segments()
        .filter(|(_, s)| s.speaker.kind == crate::rpc::dto::SpeakerKind::Overlap)
        .count();
    if overlap > 0 {
        lines.push(Line::from(Span::styled(
            format!("overlap {overlap}"),
            Style::default().fg(theme.speaker_overlap),
        )));
    }
    f.render_widget(Paragraph::new(lines), inner);
}

fn activity_strip(
    app: &AppState,
    stat: &crate::app::SpeakerStat,
    max_end: i64,
    window_ns: i64,
    width: usize,
) -> String {
    let start = max_end.saturating_sub(window_ns);
    let mut cells = vec![false; width];
    for (_, seg) in app.transcript.segments() {
        if !seg.text_final {
            continue;
        }
        let Some(label) = seg.speaker_display() else {
            continue;
        };
        if label != stat.label {
            continue;
        }
        let from = (seg.time.start_ns - start).max(0);
        let to = (seg.time.end_ns - start).min(window_ns);
        if to <= 0 {
            continue;
        }
        let a = (from as f64 / window_ns as f64 * width as f64) as usize;
        let b = ((to as f64 / window_ns as f64 * width as f64) as usize).clamp(a + 1, width);
        for c in cells.iter_mut().take(b).skip(a) {
            *c = true;
        }
    }
    cells.iter().map(|&on| if on { '█' } else { '·' }).collect()
}

fn render_diagnostics_panel(f: &mut Frame, area: Rect, app: &AppState) {
    let theme = &app.theme;
    let block = panel_block("DIAGNOSTICS", theme, false);
    f.render_widget(block.clone(), area);
    let inner = block.inner(area);
    if inner.height == 0 || inner.width < 20 {
        return;
    }
    let lag_hist: Vec<u64> = app
        .metrics_history
        .iter()
        .filter_map(|m| m.asr_lag_ms.map(|v| v.round() as u64))
        .collect();
    let backlog_hist: Vec<u64> = app
        .metrics_history
        .iter()
        .filter_map(|m| m.queue_high_water.map(|v| v.max(0) as u64))
        .collect();
    let (stderr_lines, stderr_bytes) = app.stderr_totals;
    let resync = if app.needs_resync { "yes" } else { "no" };
    let live = match app.metrics.as_ref() {
        Some(m) => format!(
            "lag now {} | backlog HW {} | cpu {:.1}% rss {:.1}MB",
            m.asr_lag_ms
                .map(|v| format!("{:.0}ms", v))
                .unwrap_or_else(|| "n/a".to_string()),
            m.queue_high_water
                .map(|v| v.to_string())
                .unwrap_or_else(|| "n/a".to_string()),
            m.cpu_percent.unwrap_or(0.0),
            m.rss_bytes.unwrap_or(0) as f64 / 1_048_576.0,
        ),
        None => "metrics n/a".to_string(),
    };
    // One-line summary for panels that cannot fit the sparkline layout.
    let lag_now = app
        .metrics
        .as_ref()
        .and_then(|m| m.asr_lag_ms)
        .map(|v| format!("{:.0}ms", v))
        .unwrap_or_else(|| "-".to_string());
    let bklog_now = app
        .metrics
        .as_ref()
        .and_then(|m| m.queue_high_water)
        .map(|v| v.to_string())
        .unwrap_or_else(|| "-".to_string());
    let summary = format!(
        "lag {} | bklog {} | gaps {} | wrn {}",
        lag_now,
        bklog_now,
        app.gap_count,
        app.warnings.iter().count()
    );
    let info = vec![
        Line::from(Span::styled(live, Style::default().fg(theme.fg))),
        Line::from(Span::styled(
            format!(
                "wrn {} (sup {}) gaps {} resync {}",
                app.warnings.iter().count(),
                app.warnings.suppressed_total(),
                app.gap_count,
                resync
            ),
            Style::default().fg(theme.fg),
        )),
        Line::from(Span::styled(
            format!(
                "evict {} retained {}B gen {} delivery {}",
                app.transcript.evictions,
                app.transcript.retained_bytes(),
                app.generation,
                app.last_delivery
            ),
            Style::default().fg(theme.fg),
        )),
        Line::from(Span::styled(
            format!(
                "protocol v{} | stderr {} lines/{}B",
                shiina_protocol_version(),
                stderr_lines,
                stderr_bytes
            ),
            Style::default().fg(theme.fg),
        )),
    ];
    // Compact fallback: tiny panels get the summary line(s) only.
    if inner.height < 8 {
        let mut lines = vec![Line::from(Span::styled(
            summary,
            Style::default().fg(theme.fg),
        ))];
        lines.extend(info.into_iter().skip(1));
        let show = lines
            .into_iter()
            .take(inner.height as usize)
            .collect::<Vec<_>>();
        f.render_widget(Paragraph::new(show), inner);
        return;
    }
    // Fixed-height labeled sparklines; the metrics list follows right after
    // (no mid-panel gap), leftover height stays blank at the bottom.
    let info_h = (info.len() as u16).clamp(1, inner.height.saturating_sub(2));
    let top_h = inner.height - info_h;
    let info_top = if top_h >= 8 {
        8u16
    } else {
        top_h.saturating_sub(2)
    };
    let info_area = Rect {
        y: inner.y + info_top,
        height: info_h,
        ..inner
    };
    let top = Rect {
        height: top_h,
        ..inner
    };
    if top_h >= 8 {
        let sections = Layout::vertical([
            Constraint::Length(1),
            Constraint::Length(3),
            Constraint::Length(1),
            Constraint::Length(3),
            Constraint::Min(0),
        ])
        .split(top);
        f.render_widget(
            Paragraph::new(Line::from(Span::styled(
                "lag ms",
                Style::default().fg(theme.faint),
            ))),
            sections[0],
        );
        f.render_widget(
            Sparkline::default()
                .data(&lag_hist)
                .style(Style::default().fg(theme.warn)),
            sections[1],
        );
        f.render_widget(
            Paragraph::new(Line::from(Span::styled(
                "backlog",
                Style::default().fg(theme.faint),
            ))),
            sections[2],
        );
        f.render_widget(
            Sparkline::default()
                .data(&backlog_hist)
                .style(Style::default().fg(theme.meter_sys)),
            sections[3],
        );
    } else if top_h >= 2 {
        let spark_cols =
            Layout::horizontal([Constraint::Percentage(50), Constraint::Percentage(50)]).split(top);
        f.render_widget(
            Sparkline::default()
                .data(&lag_hist)
                .style(Style::default().fg(theme.warn)),
            spark_cols[0],
        );
        f.render_widget(
            Sparkline::default()
                .data(&backlog_hist)
                .style(Style::default().fg(theme.meter_sys)),
            spark_cols[1],
        );
    }
    let show = info
        .into_iter()
        .take(info_area.height as usize)
        .collect::<Vec<_>>();
    f.render_widget(Paragraph::new(show), info_area);
}

fn shiina_protocol_version() -> i64 {
    crate::rpc::dto::PROTOCOL_VERSION
}

fn render_hints(f: &mut Frame, area: Rect, app: &AppState) {
    let theme = &app.theme;
    let follow = if app.viewport.follow {
        "▶follow".to_string()
    } else {
        format!("⏸back {}", app.viewport.scroll_back)
    };
    let hints = format!(
        "s:start x:stop f:follow t:filter j/k:scroll c:src a:assets e:export ?:help q:quit | {} | mouse: wheel/click",
        follow
    );
    f.render_widget(
        Paragraph::new(Line::from(Span::styled(
            hints,
            Style::default().fg(theme.faint),
        ))),
        area,
    );
}

fn render_modal(f: &mut Frame, area: Rect, app: &AppState, kind: ModalKind) {
    let theme = &app.theme;
    let (w, h) = match kind {
        ModalKind::Help => (60, 22),
        ModalKind::Diagnostics => (64, 18),
        ModalKind::ConfirmQuit => (40, 5),
        ModalKind::Sources => (56, 10),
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
                    row("s", "start session"),
                    row("x", "stop session"),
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
                ]),
                inner,
            )
        }
        ModalKind::Diagnostics => {
            let (stderr_lines, stderr_bytes) = app.stderr_totals;
            f.render_widget(
                Paragraph::new(vec![
                    Line::from(Span::styled(
                        format!(
                            "worker stderr: {} lines in tail, {} total bytes",
                            stderr_lines, stderr_bytes
                        ),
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
                        format!("generation: {}", app.generation),
                        Style::default().fg(theme.fg),
                    )),
                    Line::from(Span::styled(
                        format!("delivery: {}", app.last_delivery),
                        Style::default().fg(theme.fg),
                    )),
                    Line::from(Span::styled(
                        format!("retained bytes: {}", app.transcript.retained_bytes()),
                        Style::default().fg(theme.fg),
                    )),
                    Line::from(Span::styled(
                        format!("evictions: {}", app.transcript.evictions),
                        Style::default().fg(theme.fg),
                    )),
                ]),
                inner,
            );
        }
        ModalKind::ConfirmQuit => f.render_widget(
            Paragraph::new(Span::styled(
                "Quit shiina? The active session will be stopped. [q] again / [Esc] cancel",
                Style::default().fg(theme.fg),
            )),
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
                ))),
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

    #[test]
    fn aggregate_bins_pools_max_and_resizes() {
        let bins = vec![0.1, 0.9, 0.3, 0.2];
        let agg = aggregate_bins(&bins, 2);
        assert_eq!(agg.len(), 2);
        assert_eq!(agg[0], 0.9);
        assert_eq!(agg[1], 0.3);
        assert!(aggregate_bins(&[], 4).iter().all(|v| *v == 0.0));
    }
}
