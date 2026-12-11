pub mod keys;

use crate::app::{AppState, ConnState, ModalKind, SessionPhase};
use crate::rpc::dto::AudioSourceKind;
use ratatui::layout::{Constraint, Layout, Rect};
use ratatui::style::{Color, Modifier, Style};
use ratatui::text::{Line, Span};
use ratatui::widgets::{Block, Borders, Clear, List, ListItem, Paragraph, Wrap};
use ratatui::Frame;
use unicode_segmentation::UnicodeSegmentation;
use unicode_width::UnicodeWidthStr;

const SPEAKER_COLORS: [Color; 8] = [
    Color::Cyan,
    Color::Green,
    Color::Yellow,
    Color::Magenta,
    Color::Blue,
    Color::LightRed,
    Color::LightCyan,
    Color::LightGreen,
];

fn speaker_color(id: &str) -> Color {
    let h: u64 = id.bytes().map(|b| b as u64).sum();
    SPEAKER_COLORS[(h as usize) % SPEAKER_COLORS.len()]
}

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

pub fn render(f: &mut Frame, app: &AppState) {
    let area = f.area();
    if area.width < 40 || area.height < 10 {
        render_too_small(f, area, app);
        return;
    }
    let chunks = Layout::vertical([
        Constraint::Length(3),
        Constraint::Length(4),
        Constraint::Min(3),
        Constraint::Length(2),
    ])
    .split(area);
    render_header(f, chunks[0], app);
    render_audio(f, chunks[1], app);
    render_transcript(f, chunks[2], app);
    render_footer(f, chunks[3], app);
    if let Some(kind) = app.modal {
        render_modal(f, area, app, kind);
    }
}

fn render_too_small(f: &mut Frame, area: Rect, app: &AppState) {
    let msg = format!(
        "terminal too small ({}x{}); resize to at least 40x10. [q] quit",
        area.width, area.height
    );
    f.render_widget(Paragraph::new(msg).wrap(Wrap { trim: false }), area);
    let _ = app;
}

fn render_header(f: &mut Frame, area: Rect, app: &AppState) {
    let conn = match &app.conn {
        ConnState::Connecting => "connecting".to_string(),
        ConnState::Handshaking => "handshake".to_string(),
        ConnState::Ready => "ready".to_string(),
        ConnState::Failed(e) => format!("FAILED: {e}"),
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
        " tsumugi{} v{} | {} | {} | {}",
        sim,
        env!("CARGO_PKG_VERSION"),
        app.locale,
        conn,
        phase
    );
    let style = if app.mock {
        Style::default()
            .fg(Color::Black)
            .bg(Color::LightYellow)
            .add_modifier(Modifier::BOLD)
    } else {
        Style::default()
            .fg(Color::Black)
            .bg(Color::Gray)
            .add_modifier(Modifier::BOLD)
    };
    let para = Paragraph::new(Line::from(Span::styled(title, style)));
    f.render_widget(para, area);
}

fn render_audio(f: &mut Frame, area: Rect, app: &AppState) {
    let block = Block::default()
        .borders(Borders::ALL)
        .title(" audio levels ");
    f.render_widget(block.clone(), area);
    let inner = block.inner(area);
    if inner.height < 2 || inner.width < 8 {
        return;
    }
    let rows = Layout::vertical([Constraint::Length(1), Constraint::Length(1)]).split(inner);
    for (row, (label, key)) in [
        ("REMOTE", AudioSourceKind::Remote),
        ("ME", AudioSourceKind::Microphone),
    ]
    .iter()
    .enumerate()
    {
        let meter = app.audio.get(key.as_str());
        let display = meter.map(|m| m.display).unwrap_or(0.0);
        let stale = app.is_stale_audio(key.as_str());
        let label_span = Span::styled(
            format!("{:<7}", label),
            Style::default().fg(if *key == AudioSourceKind::Remote {
                Color::Cyan
            } else {
                Color::Green
            }),
        );
        let width = inner.width.saturating_sub(16) as usize;
        let ribbon = match meter {
            Some(m) => crate::animation::render_ribbon(m, width, app.reduced_motion, app.now),
            None => " ".repeat(width),
        };
        let ribbon_color = if stale { Color::DarkGray } else { Color::White };
        let state = if stale { " STALE" } else { "" };
        let line = Line::from(vec![
            label_span,
            Span::styled(ribbon, Style::default().fg(ribbon_color)),
            Span::raw(format!(" {:>3}%", (display * 100.0) as i64)),
            Span::styled(state, Style::default().fg(Color::Red)),
        ]);
        f.render_widget(Paragraph::new(line), rows[row]);
    }
}

fn render_transcript(f: &mut Frame, area: Rect, app: &AppState) {
    let block = Block::default().borders(Borders::ALL).title(" transcript ");
    f.render_widget(block.clone(), area);
    let inner = block.inner(area);
    if inner.width < 4 || inner.height == 0 {
        return;
    }
    let width = app.wrap_width.max(inner.width.saturating_sub(2).max(8));
    let mut lines: Vec<Line> = Vec::new();
    let mut markers_by_time: Vec<_> = app.transcript.markers().to_vec();
    markers_by_time.sort_by_key(|m| m.key.start_ns);
    let mut marker_iter = markers_by_time.iter().peekable();

    for (_, seg) in app.transcript.segments() {
        let start_s = seg.time.start_ns / 1_000_000_000;
        let ts = format!(
            "{:02}:{:02}:{:02}",
            start_s / 3600,
            (start_s / 60) % 60,
            start_s % 60
        );
        let color = speaker_color(&seg.id);
        let pending_speaker = !seg.speaker_final;
        let label = if pending_speaker {
            format!("{} {} (speaker pending)", ts, seg.speaker_label())
        } else {
            format!("{} {}", ts, seg.speaker_label())
        };
        while let Some(m) = marker_iter.peek() {
            if m.key.start_ns < seg.time.start_ns {
                lines.push(Line::from(Span::styled(
                    format!("── {} ──", m.label),
                    Style::default().fg(Color::DarkGray),
                )));
                marker_iter.next();
            } else {
                break;
            }
        }
        let wrapped = app
            .wrap_cache
            .get(&(seg.id.clone(), seg.revision, width))
            .cloned()
            .unwrap_or_else(|| wrap_text(&sanitize_text(&seg.text), width as usize));
        for (i, text_line) in wrapped.iter().enumerate() {
            if i == 0 {
                lines.push(Line::from(vec![Span::styled(
                    label.clone(),
                    Style::default().fg(color).add_modifier(Modifier::BOLD),
                )]));
            }
            let mut spans = vec![Span::raw("  ")];
            if !seg.text_final {
                spans.push(Span::styled(
                    text_line.clone(),
                    Style::default()
                        .fg(Color::DarkGray)
                        .add_modifier(Modifier::ITALIC),
                ));
                if i == wrapped.len() - 1 {
                    spans.push(Span::styled("▌", Style::default().fg(Color::DarkGray)));
                }
            } else {
                spans.push(Span::raw(text_line.clone()));
            }
            lines.push(Line::from(spans));
        }
    }
    for m in marker_iter {
        lines.push(Line::from(Span::styled(
            format!("── {} ──", m.label),
            Style::default().fg(Color::DarkGray),
        )));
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
}

fn render_footer(f: &mut Frame, area: Rect, app: &AppState) {
    let rows = Layout::vertical([Constraint::Length(1), Constraint::Length(1)]).split(area);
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
        .unwrap_or("");
    let gaps = app.gap_count;
    let segs = app.transcript.len();
    let status = format!(
        "segs {} | gaps {} | {} | wrn {}",
        segs,
        gaps,
        storage,
        app.warnings.iter().count()
    );
    f.render_widget(Paragraph::new(status), rows[0]);
    let hints =
        "s:start x:stop c:src a:assets f:follow j/k:scroll d:diag e:export ?:help Esc q:quit";
    f.render_widget(
        Paragraph::new(Span::styled(hints, Style::default().fg(Color::DarkGray))),
        rows[1],
    );
}

fn render_modal(f: &mut Frame, area: Rect, app: &AppState, kind: ModalKind) {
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
        .title(format!(" {} ", modal_title(kind)))
        .style(Style::default().bg(Color::Black));
    f.render_widget(block.clone(), modal_area);
    let inner = block.inner(modal_area);
    match kind {
        ModalKind::Help => f.render_widget(
            Paragraph::new(vec![
                Line::from("s      start session"),
                Line::from("x      stop session"),
                Line::from("c      choose capture source"),
                Line::from("a      assets / permissions"),
                Line::from("arrows/j/k scroll transcript"),
                Line::from("PgUp/PgDn page, Home/End jump"),
                Line::from("f/space toggle follow tail"),
                Line::from("d      diagnostics"),
                Line::from("e      export (after session ends)"),
                Line::from("?      this help"),
                Line::from("Esc    close modal"),
                Line::from("q      quit (confirm)"),
                Line::from("Ctrl-C quit now"),
            ]),
            inner,
        ),
        ModalKind::Diagnostics => {
            let (stderr_lines, stderr_bytes) = app.stderr_totals;
            f.render_widget(
                Paragraph::new(vec![
                    Line::from(format!(
                        "worker stderr: {} lines in tail, {} total bytes",
                        stderr_lines, stderr_bytes
                    )),
                    Line::from(format!(
                        "warnings: {} shown, {} suppressed",
                        app.warnings.iter().count(),
                        app.warnings.suppressed_total()
                    )),
                    Line::from(format!("generation: {}", app.generation)),
                    Line::from(format!("delivery: {}", app.last_delivery)),
                    Line::from(format!(
                        "retained bytes: {}",
                        app.transcript.retained_bytes()
                    )),
                    Line::from(format!("evictions: {}", app.transcript.evictions)),
                ]),
                inner,
            );
        }
        ModalKind::ConfirmQuit => f.render_widget(
            Paragraph::new(
                "Quit tsumugi? The active session will be stopped. [q] again / [Esc] cancel",
            ),
            inner,
        ),
        ModalKind::Sources => {
            if app.sources.is_empty() {
                f.render_widget(Paragraph::new("no sources reported"), inner);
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
                        ListItem::new(format!(
                            "{} [{}] {}",
                            marker,
                            s.kind,
                            s.display_name.clone().unwrap_or_else(|| s.id.clone())
                        ))
                    })
                    .collect();
                f.render_widget(
                    List::new(items).highlight_style(Style::default().bg(Color::DarkGray)),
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
                        "locales {:?} diarization {} audio_levels {}",
                        c.locales, c.diarization, c.audio_levels
                    )
                })
                .unwrap_or_else(|| "unknown".to_string());
            f.render_widget(Paragraph::new(vec![Line::from(caps)]), inner);
        }
        ModalKind::ExportResult => {
            let text = match &app.export_result {
                Some(res) => match &res.path {
                    Some(p) => format!("exported: {p}"),
                    None => format!("export failed: {}", res.error.clone().unwrap_or_default()),
                },
                None => "no export result".to_string(),
            };
            f.render_widget(Paragraph::new(text).wrap(Wrap { trim: false }), inner);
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
