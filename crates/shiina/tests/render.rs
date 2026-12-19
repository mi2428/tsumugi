use ratatui::backend::Backend;
use ratatui::backend::TestBackend;
use ratatui::style::{Color, Modifier};
use ratatui::Terminal;
use shiina::app::{AppState, UiEvent};
use shiina::rpc::dto::{
    AudioSourceKind, Capabilities, CaptureSelection, SessionConfig, SpeakerAttribution,
    SpeakerKind, StorageConfig, TelemetryAudio, TimeSpan, TranscriptSegment,
};

const DIM: Color = Color::Rgb(166, 173, 200);
const FG: Color = Color::Rgb(205, 214, 244);
const BADGE_SYS_FG: Color = Color::Rgb(17, 17, 27);
const BADGE_SYS_BG: Color = Color::Rgb(116, 199, 236);

fn seg(id: &str, revision: i64, start_ns: i64, text: &str, text_final: bool) -> TranscriptSegment {
    TranscriptSegment {
        id: id.to_string(),
        revision,
        session_id: "sess".to_string(),
        source: AudioSourceKind::Remote,
        stream_id: "st".to_string(),
        stream_epoch: 0,
        time: TimeSpan {
            start_ns,
            end_ns: start_ns + 1_000_000_000,
        },
        locale: "ja-JP".to_string(),
        text: text.to_string(),
        words: None,
        speaker: SpeakerAttribution {
            kind: SpeakerKind::Identified,
            speaker_ids: vec!["S1".to_string()],
            confidence: None,
            display_name: None,
        },
        text_final,
        speaker_final: text_final,
    }
}

fn app_with_transcript() -> AppState {
    let mut app = AppState::new(
        "ja-JP".to_string(),
        false,
        30,
        shiina::theme::Theme::mocha(),
    );
    app.reduce(UiEvent::HandshakeOk {
        mock: true,
        caps: Capabilities::default(),
    });
    app.reduce(UiEvent::SessionStarted {
        session_id: "sess".to_string(),
        config: None,
        wall: None,
    });
    app.reduce(UiEvent::Telemetry(TelemetryAudio {
        session_id: "sess".to_string(),
        stream_id: "st".to_string(),
        source: AudioSourceKind::Remote,
        at_ns: 1_000_000,
        rms_dbfs: Some(-20.0),
        peak_dbfs: Some(-10.0),
    }));
    app.now = 1.0;
    app.reduce(UiEvent::SessionEvent(envelope_with(seg(
        "a",
        1,
        0,
        "おはようございます。会議を始めます。",
        true,
    ))));
    app.reduce(UiEvent::SessionEvent(envelope_with(seg(
        "b",
        1,
        2_000_000_000,
        "A very long latin line that must wrap across the available width without breaking the layout \u{1b}[31mANSI\u{1b}[0m \u{7} control",
        true,
    ))));
    app.reduce(UiEvent::SessionEvent(envelope_with(seg(
        "c",
        1,
        3_000_000_000,
        "まだ確定していない文字列",
        false,
    ))));
    app
}

fn envelope_with(seg: TranscriptSegment) -> shiina::rpc::dto::SessionEventEnvelope {
    shiina::rpc::dto::SessionEventEnvelope {
        generation: 1,
        delivery_sequence: seg.time.start_ns / 1_000_000_000 + 1,
        event: shiina::rpc::dto::CoreEvent {
            schema_version: 1,
            session_id: "sess".to_string(),
            sequence: 1,
            event_type: "segment.upsert".to_string(),
            emitted_at: "2026-12-11T06:00:00Z".to_string(),
            payload: serde_json::to_value(seg).unwrap(),
        },
    }
}

/// Compact a rendered dump by dropping spaces: ratatui stores the trailing
/// cell of a wide (CJK) grapheme as a reset blank, so contiguous CJK text
/// appears space-separated in the raw buffer.
fn compact(s: &str) -> String {
    s.chars()
        .filter(|c| *c != ' ' && *c != '\n' && !('─'..='╿').contains(c))
        .collect()
}

fn buffer_to_string(t: &Terminal<TestBackend>) -> String {
    let area = t.backend().size().unwrap();
    let mut out = String::new();
    for y in 0..area.height {
        for x in 0..area.width {
            if let Some(c) = t.backend().buffer().cell((x, y)) {
                #[allow(deprecated)]
                let skip = c.skip;
                if skip {
                    continue;
                }
                out.push_str(c.symbol());
            } else {
                out.push(' ');
            }
        }
        out.push('\n');
    }
    out
}

fn draw_at(width: u16, height: u16) -> (Terminal<TestBackend>, String) {
    let mut app = app_with_transcript();
    app.reduce(UiEvent::Resized { width, height });
    app.reduce(UiEvent::Tick(1.0));
    app.dirty = true;
    let mut terminal = Terminal::new(TestBackend::new(width, height)).unwrap();
    terminal.draw(|f| shiina::ui::render(f, &mut app)).unwrap();
    let text = buffer_to_string(&terminal);
    (terminal, text)
}

#[test]
fn renders_at_100x30() {
    let (t, text) = draw_at(100, 30);
    let flat = compact(&text);
    assert!(
        last_nonempty_line(&text).starts_with(" 00:00:00"),
        "status time missing:\n{text}"
    );
    assert!(text.contains("SYSTEM"), "SYSTEM panel missing:\n{text}");
    assert!(text.contains("MIC"), "MIC panel missing:\n{text}");
    assert!(!text.contains("REMOTE"), "legacy REMOTE label:\n{text}");
    assert!(
        !text.contains("[SYS]"),
        "badge brackets must be gone:\n{text}"
    );
    let transcript_y = find_text(&t, "TRANSCRIPT").expect("transcript pane").1;
    assert!(
        find_text_from(&t, "SYS", transcript_y + 1).is_some(),
        "source badge missing:\n{text}"
    );
    assert!(
        text.contains("TRANSCRIPT"),
        "transcript block missing:\n{text}"
    );
    assert!(
        flat.contains("おはようございます。"),
        "CJK text missing:\n{text}"
    );
    assert!(
        flat.contains("ANSI"),
        "sanitized text should keep visible chars:\n{text}\n---flat---\n{flat}"
    );
    assert!(
        !text.chars().any(|c| c.is_control() && c != '\n'),
        "control chars must be sanitized away"
    );
    assert!(
        !text.contains("q:quit"),
        "key legend must be gone from the main screen:\n{text}"
    );
    let status = text
        .lines()
        .rev()
        .find(|line| !line.trim().is_empty())
        .expect("status bar row");
    assert!(
        status.trim_end().ends_with("segments 3"),
        "live segment counter missing or not right-aligned:\n{status}"
    );
    for placeholder in [
        "ja-JP", "ready", "running", "lag", "queue", "dropped", "gaps", "warnings",
    ] {
        assert!(
            !status.contains(placeholder),
            "status bar must not show placeholder/static {placeholder}:\n{status}"
        );
    }
}

#[test]
fn transcript_source_filter_hides_other_source() {
    let mut app = app_with_transcript();
    let mut mic = seg("m", 1, 4_000_000_000, "マイクからの発話です。", true);
    mic.source = AudioSourceKind::Microphone;
    mic.speaker.speaker_ids = vec!["S2".to_string()];
    app.reduce(UiEvent::SessionEvent(envelope_with(mic)));

    // cycle 1: ALL -> SYS; the MIC segment is hidden, the SYS one stays.
    app.cycle_transcript_filter();
    app.reduce(UiEvent::Resized {
        width: 100,
        height: 30,
    });
    app.reduce(UiEvent::Tick(1.0));
    app.dirty = true;
    let mut terminal = Terminal::new(TestBackend::new(100, 30)).unwrap();
    terminal.draw(|f| shiina::ui::render(f, &mut app)).unwrap();
    let text = buffer_to_string(&terminal);
    assert!(
        text.contains("TRANSCRIPT SYS"),
        "filter title missing:\n{text}"
    );
    assert!(
        compact(&text).contains("おはようございます"),
        "SYS segment should stay:\n{text}"
    );
    assert!(
        !compact(&text).contains("マイクからの発話"),
        "MIC segment should be hidden under SYS filter:\n{text}"
    );

    // cycle 2: SYS -> MIC; only the MIC segment is shown.
    app.cycle_transcript_filter();
    app.dirty = true;
    terminal.draw(|f| shiina::ui::render(f, &mut app)).unwrap();
    let text2 = buffer_to_string(&terminal);
    assert!(
        text2.contains("TRANSCRIPT MIC"),
        "MIC filter title missing:\n{text2}"
    );
    assert!(
        compact(&text2).contains("マイクからの発話"),
        "MIC segment should show under MIC filter:\n{text2}"
    );
    assert!(
        !compact(&text2).contains("おはようございます"),
        "SYS segment should be hidden under MIC filter:\n{text2}"
    );

    // cycle 3: MIC -> ALL.
    app.cycle_transcript_filter();
    assert!(app.transcript_filter.is_none());
    app.dirty = true;
    terminal.draw(|f| shiina::ui::render(f, &mut app)).unwrap();
    let text3 = buffer_to_string(&terminal);
    assert!(
        text3.contains("TRANSCRIPT") && !text3.contains("TRANSCRIPT SYS"),
        "unfiltered title expected:\n{text3}"
    );
    assert!(compact(&text3).contains("おはようございます"));
    assert!(compact(&text3).contains("マイクからの発話"));
}

#[test]
fn wrap_cache_hit_stays_bounded() {
    let mut app = app_with_transcript();
    // First render sets wrap_width; later upserts therefore go through the
    // insert_wrapped cache path (not the render-time fallback).
    app.reduce(UiEvent::Resized {
        width: 100,
        height: 30,
    });
    app.reduce(UiEvent::Tick(1.0));
    app.dirty = true;
    let mut terminal = Terminal::new(TestBackend::new(100, 30)).unwrap();
    terminal.draw(|f| shiina::ui::render(f, &mut app)).unwrap();

    let late = seg("late", 1, 9_000_000_000, "遅れて到着した発話です。", true);
    app.reduce(UiEvent::SessionEvent(envelope_with(late)));
    assert!(
        app.wrap_cache
            .contains_key(&("late".to_string(), 1, app.wrap_width)),
        "upsert must populate the wrap cache"
    );
    app.dirty = true;
    terminal.draw(|f| shiina::ui::render(f, &mut app)).unwrap();
    let text = buffer_to_string(&terminal);
    let flat = compact(&text);
    assert!(
        flat.contains("遅れて到着した発話"),
        "cache-hit segment text missing:\n{text}"
    );
    assert!(
        !flat.contains("Speaker03Speaker03"),
        "speaker label duplicated for cache-hit segment:\n{text}"
    );

    // Cache is bounded even when far more segments stream through than the
    // retention window keeps (evicted entries are dead weight).
    for i in 0..5000u64 {
        let s = seg(
            &format!("n{i}"),
            1,
            10_000_000_000 + (i as i64) * 1_000_000_000,
            "text",
            true,
        );
        app.reduce(UiEvent::SessionEvent(envelope_with(s)));
    }
    assert!(
        app.wrap_cache.len() <= 4096,
        "wrap cache grew past cap: {}",
        app.wrap_cache.len()
    );
}

/// Locate `needle` in the rendered buffer and return the style of its first
/// cell. CJK graphemes leave a trailing blank cell in the raw buffer (see
/// [`compact`]), so both the text and the cell mapping skip blank symbols.
fn find_cell_style(t: &Terminal<TestBackend>, needle: &str) -> Option<(Color, Modifier)> {
    let area = t.backend().size().unwrap();
    let mut compact = String::new();
    let mut cell_of_char: Vec<usize> = Vec::new();
    let mut styles: Vec<(Color, Modifier)> = Vec::new();
    for y in 0..area.height {
        for x in 0..area.width {
            if let Some(c) = t.backend().buffer().cell((x, y)) {
                #[allow(deprecated)]
                let skip = c.skip;
                if skip {
                    continue;
                }
                let idx = styles.len();
                styles.push((c.fg, c.modifier));
                for ch in c.symbol().chars() {
                    if ch != ' ' {
                        compact.push(ch);
                        cell_of_char.push(idx);
                    }
                }
            }
        }
    }
    let byte = compact.find(needle)?;
    let char_idx = compact[..byte].chars().count();
    let cell = *cell_of_char.get(char_idx)?;
    styles.get(cell).copied()
}

#[test]
fn partial_and_final_segments_have_distinct_styles() {
    let (t, _text) = draw_at(100, 30);
    // app_with_transcript renders a partial ("まだ確定していない文字列") and a
    // final ("おはよう…") segment; their body styles must differ as designed.
    let (fg, modifier) = find_cell_style(&t, "まだ確定").expect("partial text found");
    assert_eq!(fg, DIM, "partial body must use dim fg");
    assert!(
        modifier.contains(Modifier::ITALIC),
        "partial body must be italic"
    );
    let (fg2, modifier2) = find_cell_style(&t, "おはよう").expect("final text found");
    assert_eq!(fg2, FG, "final body must use normal fg");
    assert!(
        !modifier2.contains(Modifier::ITALIC),
        "final body must not be italic"
    );
}

#[test]
fn canvas_background_is_left_to_the_terminal() {
    for (name, theme) in [
        ("mocha", shiina::theme::Theme::mocha()),
        ("latte", shiina::theme::Theme::latte()),
    ] {
        let mut app = AppState::new("ja-JP".to_string(), false, 30, theme);
        app.reduce(UiEvent::HandshakeOk {
            mock: true,
            caps: Capabilities::default(),
        });
        app.reduce(UiEvent::Resized {
            width: 80,
            height: 24,
        });
        app.reduce(UiEvent::Tick(1.0));
        app.dirty = true;
        let mut t = Terminal::new(TestBackend::new(80, 24)).unwrap();
        t.draw(|f| shiina::ui::render(f, &mut app)).unwrap();
        let blank = t.backend().buffer().cell((40, 10)).unwrap();
        assert_eq!(
            blank.bg,
            Color::Reset,
            "{name}: canvas must not paint the terminal background"
        );
        let status = t.backend().buffer().cell((79, 23)).unwrap();
        assert_eq!(
            status.bg,
            Color::Reset,
            "{name}: status bar must be transparent"
        );
    }
}

#[test]
fn renders_at_80x24() {
    let (_t, text) = draw_at(80, 24);
    assert!(last_nonempty_line(&text).starts_with(" 00:00:00"));
    assert!(compact(&text).contains("おはようございます。"));
}

#[test]
fn renders_at_60x16() {
    let (_t, text) = draw_at(60, 16);
    assert!(
        last_nonempty_line(&text).starts_with(" 00:00:00"),
        "status time should survive small sizes:\n{text}"
    );
}

#[test]
fn degrades_to_resize_prompt_when_tiny() {
    let mut app = app_with_transcript();
    app.reduce(UiEvent::Resized {
        width: 30,
        height: 8,
    });
    app.dirty = true;
    let mut terminal = Terminal::new(TestBackend::new(30, 8)).unwrap();
    terminal.draw(|f| shiina::ui::render(f, &mut app)).unwrap();
    let text = buffer_to_string(&terminal);
    assert!(
        text.contains("resize"),
        "tiny size should prompt to resize:\n{text}"
    );
}

#[test]
fn partial_segment_renders_italic_marker() {
    let mut app = app_with_transcript();
    app.reduce(UiEvent::Resized {
        width: 120,
        height: 30,
    });
    app.dirty = true;
    let mut terminal = Terminal::new(TestBackend::new(120, 30)).unwrap();
    terminal.draw(|f| shiina::ui::render(f, &mut app)).unwrap();
    let text = buffer_to_string(&terminal);
    assert!(
        compact(&text).contains("まだ確定していない文字列"),
        "partial text visible:\n{text}"
    );
}

fn cell_at(t: &Terminal<TestBackend>, x: u16, y: u16) -> (Color, Color, Modifier) {
    let c = t
        .backend()
        .buffer()
        .cell((x, y))
        .expect("cell must exist inside the buffer");
    (c.fg, c.bg, c.modifier)
}

fn find_symbol(t: &Terminal<TestBackend>, symbol: &str) -> Option<(u16, u16)> {
    let area = t.backend().size().unwrap();
    for y in 0..area.height {
        for x in 0..area.width {
            if let Some(c) = t.backend().buffer().cell((x, y)) {
                if c.symbol() == symbol {
                    return Some((x, y));
                }
            }
        }
    }
    None
}

fn find_text(t: &Terminal<TestBackend>, needle: &str) -> Option<(u16, u16)> {
    let area = t.backend().size().unwrap();
    for y in 0..area.height {
        let mut row = String::new();
        for x in 0..area.width {
            if let Some(c) = t.backend().buffer().cell((x, y)) {
                row.push_str(c.symbol());
            }
        }
        if let Some(byte) = row.find(needle) {
            let col = row[..byte].chars().count() as u16;
            return Some((col, y));
        }
    }
    None
}

fn find_text_from(t: &Terminal<TestBackend>, needle: &str, min_y: u16) -> Option<(u16, u16)> {
    let area = t.backend().size().unwrap();
    for y in min_y..area.height {
        let mut row = String::new();
        for x in 0..area.width {
            if let Some(c) = t.backend().buffer().cell((x, y)) {
                row.push_str(c.symbol());
            }
        }
        if let Some(byte) = row.find(needle) {
            let col = row[..byte].chars().count() as u16;
            return Some((col, y));
        }
    }
    None
}

fn last_nonempty_line(text: &str) -> &str {
    text.lines()
        .rev()
        .find(|line| !line.trim().is_empty())
        .expect("at least one non-empty line")
}

fn find_all_symbols(t: &Terminal<TestBackend>, symbol: &str) -> Vec<(u16, u16)> {
    let area = t.backend().size().unwrap();
    let mut hits = Vec::new();
    for y in 0..area.height {
        for x in 0..area.width {
            if let Some(c) = t.backend().buffer().cell((x, y)) {
                if c.symbol() == symbol {
                    hits.push((x, y));
                }
            }
        }
    }
    hits
}

#[test]
fn pending_partial_cells_are_dim_italic_with_cursor() {
    let (t, _text) = draw_at(100, 30);
    // 確 is unique to the pending segment (final text has 始めます).
    let (x, y) = find_symbol(&t, "確").expect("pending CJK text cell");
    let (fg, _bg, modifier) = cell_at(&t, x, y);
    assert_eq!(fg, DIM, "pending text must use the dim role");
    assert!(
        modifier.contains(Modifier::ITALIC),
        "pending must be italic"
    );
    // The meter bar also draws a ▌ peak marker; the transcript cursor is the
    // one on/below the pending text row.
    let cursor = find_all_symbols(&t, "▌")
        .into_iter()
        .find(|(_x, cy)| *cy >= y)
        .expect("pending cursor");
    let (cfg, _cbg, _cm) = cell_at(&t, cursor.0, cursor.1);
    assert_eq!(cfg, DIM, "cursor must use the dim role");
}

#[test]
fn final_text_cells_use_plain_fg_without_italic() {
    let (t, _text) = draw_at(100, 30);
    let (x, y) = find_symbol(&t, "お").expect("final CJK text cell");
    let (fg, _bg, modifier) = cell_at(&t, x, y);
    assert_eq!(fg, FG, "final text must use the plain fg role");
    assert!(
        !modifier.contains(Modifier::ITALIC),
        "final must not be italic"
    );
}

#[test]
fn source_badge_cells_use_badge_colors() {
    let (t, _text) = draw_at(100, 30);
    let transcript_y = find_text(&t, "TRANSCRIPT").expect("transcript pane").1;
    let (x, y) = find_text_from(&t, "SYS", transcript_y + 1).expect("SYS badge");
    for dx in 0..3u16 {
        let (fg, bg, _modifier) = cell_at(&t, x + dx, y);
        assert_eq!(fg, BADGE_SYS_FG, "badge fg at dx={dx}");
        assert_eq!(bg, BADGE_SYS_BG, "badge bg at dx={dx}");
    }
}

#[test]
fn main_layout_is_audio_transcript_status() {
    let (t, text) = draw_at(100, 40);
    let audio_y = find_text(&t, "AUDIO").expect("AUDIO pane").1;
    let transcript_y = find_text(&t, "TRANSCRIPT").expect("TRANSCRIPT pane").1;
    assert!(
        audio_y < transcript_y,
        "panes must stack AUDIO -> TRANSCRIPT: {audio_y}, {transcript_y}"
    );
    assert!(
        find_text(&t, "LOG").is_none(),
        "LOG pane must be gone:\n{text}"
    );
    assert!(
        !text.contains("SOURCES"),
        "SOURCES pane must be gone:\n{text}"
    );
    assert!(
        !text.contains("SPEAKERS"),
        "SPEAKERS pane must be gone:\n{text}"
    );
    assert!(
        transcript_y == audio_y + 4,
        "AUDIO must be four rows (two meters plus borders): {audio_y} -> {transcript_y}"
    );
    assert!(
        !text.contains("diag lag"),
        "cryptic diagnostics footer must be gone:\n{text}"
    );
}

#[test]
fn transcript_pane_border_and_title_are_mauve() {
    let (t, _text) = draw_at(100, 40);
    let theme = shiina::theme::Theme::mocha();
    let (x, y) = find_text(&t, "TRANSCRIPT").expect("transcript title");
    let (title_fg, _bg, _) = cell_at(&t, x, y);
    assert_eq!(
        title_fg, theme.transcript_border,
        "transcript title must use Catppuccin mauve"
    );
    let (border_fg, _bg, _) = cell_at(&t, 0, y);
    assert_eq!(
        border_fg, theme.transcript_border,
        "transcript border must use Catppuccin mauve"
    );
}

#[test]
fn audio_pane_and_status_bar_use_transcript_timestamp_color() {
    let (t, text) = draw_at(100, 40);
    let theme = shiina::theme::Theme::mocha();
    let (ts_x, ts_y) = find_text(&t, "00:00:00").expect("transcript timestamp");
    let (ts_fg, _bg, _) = cell_at(&t, ts_x, ts_y);
    assert_eq!(
        ts_fg, theme.dim,
        "transcript timestamp must remain the base dim role"
    );

    let (x, y) = find_text(&t, "AUDIO").expect("audio title");
    let (title_fg, _bg, modifier) = cell_at(&t, x, y);
    assert_eq!(
        title_fg, theme.dim,
        "AUDIO title must use the transcript timestamp color"
    );
    assert!(
        !modifier.contains(Modifier::BOLD),
        "AUDIO title must not be emphasized"
    );
    let (border_fg, _bg, _) = cell_at(&t, 0, y);
    assert_eq!(
        border_fg, theme.dim,
        "AUDIO border must use the transcript timestamp color"
    );

    let area = t.backend().size().unwrap();
    let status_y = area.height - 1;
    let status_line = last_nonempty_line(&text);
    assert!(
        status_line.starts_with(" 00:00:00"),
        "status must show the clock without a label:\n{status_line}"
    );
    let (fg, bg, modifier) = cell_at(&t, 1, status_y);
    assert_eq!(
        fg, theme.dim,
        "status bar text must use the transcript timestamp color"
    );
    assert_eq!(bg, Color::Reset, "status bar must not paint a background");
    assert!(!modifier.contains(Modifier::BOLD));
    assert_eq!(
        t.backend().buffer().cell((0, status_y)).unwrap().symbol(),
        " ",
        "left padding cell must stay blank"
    );
    assert_eq!(
        t.backend()
            .buffer()
            .cell((area.width - 1, status_y))
            .unwrap()
            .symbol(),
        " ",
        "right padding cell must stay blank"
    );
    let (seg_x, _) = find_text(&t, "segments 3").expect("segments counter");
    assert_eq!(
        seg_x as usize + "segments 3".len(),
        area.width as usize - 1,
        "right-aligned text must stop one cell before the edge"
    );
}

#[test]
fn status_bar_shows_abnormal_connection_state() {
    let mut app = app_with_transcript();
    app.reduce(UiEvent::WorkerExited(7));
    app.reduce(UiEvent::Resized {
        width: 100,
        height: 40,
    });
    app.dirty = true;
    let mut terminal = Terminal::new(TestBackend::new(100, 40)).unwrap();
    terminal.draw(|f| shiina::ui::render(f, &mut app)).unwrap();
    let text = buffer_to_string(&terminal);
    let status = text
        .lines()
        .rev()
        .find(|line| !line.trim().is_empty())
        .expect("status bar row");
    assert!(
        status.contains("FAILED") && status.trim_end().ends_with("segments 3"),
        "abnormal connection state must remain visible:\n{status}"
    );
}

#[test]
fn audio_meter_shows_rms_db_beside_the_percent() {
    let (_t, text) = draw_at(100, 40);
    assert!(
        text.contains("-20.0dB"),
        "AUDIO meter must show the RMS dBFS value:\n{text}"
    );
}

#[test]
fn wide_transcript_inlines_the_label_and_first_line() {
    let (_t, text) = draw_at(100, 40);
    let row = text
        .lines()
        .find(|line| line.contains("SYS") && line.contains("00:00:00"))
        .expect("SYS label row");
    let flat = compact(row);
    assert!(
        flat.contains("00:00:00") && flat.contains("おはようございます。"),
        "wide terminal should keep timestamp, badge, and text on one line:\n{flat}"
    );
    assert!(
        row.matches(':').count() >= 4,
        "label must include elapsed and wall-clock timestamps:\n{row}"
    );
    assert!(
        flat.contains("1.0s"),
        "label must include the segment duration:\n{flat}"
    );
}

#[test]
fn wrapped_inline_text_hangs_under_the_body_column() {
    let mut app = app_with_transcript();
    let mut long = seg(
        "wrap-long",
        1,
        10_000_000_000,
        "START word word word word word word word word word word word ¤",
        true,
    );
    long.time.end_ns = long.time.start_ns + 2_000_000_000;
    app.reduce(UiEvent::SessionEvent(envelope_with(long)));
    app.reduce(UiEvent::Resized {
        width: 80,
        height: 40,
    });
    app.dirty = true;
    let mut terminal = Terminal::new(TestBackend::new(80, 40)).unwrap();
    terminal.draw(|f| shiina::ui::render(f, &mut app)).unwrap();
    let (start_x, _) = find_text(&terminal, "START").expect("first body line");
    let (_, end_y) = find_text(&terminal, "¤")
        .unwrap_or_else(|| panic!("wrapped body line missing\n{}", buffer_to_string(&terminal)));
    let area = terminal.backend().size().unwrap();
    let first_x = (1..area.width - 1)
        .find(|&x| {
            terminal
                .backend()
                .buffer()
                .cell((x, end_y))
                .is_some_and(|c| c.symbol() != " ")
        })
        .expect("wrapped line content");
    assert_eq!(
        first_x, start_x,
        "wrapped text must hang under the body column, not the timestamp column"
    );
}

#[test]
fn narrow_transcript_keeps_the_separate_label_line() {
    let (_t, text) = draw_at(40, 30);
    let row = text
        .lines()
        .find(|line| line.contains("SYS") && line.contains("00:00:00"))
        .expect("SYS label row");
    assert!(
        !compact(row).contains("おはようございます。"),
        "narrow terminal should keep the label line separate:\n{}",
        compact(row)
    );
}

#[test]
fn meter_track_is_a_surface_background_without_dots() {
    let (t, _text) = draw_at(100, 40);
    let (x, y) = find_text(&t, "MIC").expect("MIC meter");
    let (_fg, bg, _) = cell_at(&t, x + 10, y);
    assert_eq!(
        bg,
        shiina::theme::Theme::mocha().surface,
        "meter track must use the surface background"
    );
    let area = t.backend().size().unwrap();
    for col in 0..area.width {
        if let Some(c) = t.backend().buffer().cell((col, y)) {
            assert_ne!(c.symbol(), "░", "power meter must not use dot glyphs");
        }
    }
}

#[test]
fn transcript_scrollback_moves_the_visible_window() {
    let mut app = app_with_transcript();
    for i in 0..60usize {
        let segment = seg(
            &format!("scroll{i}"),
            1,
            20_000_000_000 + i as i64 * 1_000_000_000,
            &format!("スクロール発話 {i}"),
            true,
        );
        app.reduce(UiEvent::SessionEvent(envelope_with(segment)));
    }
    app.reduce(UiEvent::Resized {
        width: 100,
        height: 40,
    });
    app.reduce(UiEvent::Tick(1.0));
    app.dirty = true;
    let mut terminal = Terminal::new(TestBackend::new(100, 40)).unwrap();
    terminal.draw(|f| shiina::ui::render(f, &mut app)).unwrap();
    let bottom = buffer_to_string(&terminal);
    assert!(
        compact(&bottom).contains("スクロール発話59"),
        "newest segment should be visible in follow mode:\n{bottom}"
    );

    for _ in 0..20 {
        app.reduce(UiEvent::Key(shiina::ui::keys::KeyAction::ScrollUp));
    }
    app.dirty = true;
    terminal.draw(|f| shiina::ui::render(f, &mut app)).unwrap();
    let scrolled = buffer_to_string(&terminal);
    assert!(!app.viewport.follow, "scroll must leave follow mode");
    assert_eq!(app.viewport.scroll_back, 20);
    assert!(
        !compact(&scrolled).contains("スクロール発話59"),
        "newest segment should be scrolled out:\n{scrolled}"
    );
    assert!(
        !compact(&scrolled).contains("スクロール発話58"),
        "second newest segment should be scrolled out:\n{scrolled}"
    );

    app.reduce(UiEvent::Key(shiina::ui::keys::KeyAction::Bottom));
    app.dirty = true;
    terminal.draw(|f| shiina::ui::render(f, &mut app)).unwrap();
    assert!(app.viewport.follow, "End must return to follow mode");
    let ended = buffer_to_string(&terminal);
    assert!(
        compact(&ended).contains("スクロール発話59"),
        "End should show the newest segment:\n{ended}"
    );
}

#[test]
fn scroll_down_after_overscroll_responds_immediately() {
    let mut app = app_with_transcript();
    for i in 0..60usize {
        let segment = seg(
            &format!("overscroll{i}"),
            1,
            20_000_000_000 + i as i64 * 1_000_000_000,
            &format!("オーバースクロール {i}"),
            true,
        );
        app.reduce(UiEvent::SessionEvent(envelope_with(segment)));
    }
    app.reduce(UiEvent::Resized {
        width: 100,
        height: 40,
    });
    app.dirty = true;
    let mut terminal = Terminal::new(TestBackend::new(100, 40)).unwrap();
    terminal.draw(|f| shiina::ui::render(f, &mut app)).unwrap();

    // Top used to leave scroll_back at usize::MAX; repeated ups at the top
    // accumulated as well. The render pass must clamp to the real scroll
    // range so the next down moves the viewport.
    app.reduce(UiEvent::Key(shiina::ui::keys::KeyAction::Top));
    app.dirty = true;
    terminal.draw(|f| shiina::ui::render(f, &mut app)).unwrap();
    let top = app.viewport.scroll_back;
    assert!(
        top < 10_000,
        "overscroll must clamp to the transcript length, got {top}"
    );
    for _ in 0..20 {
        app.reduce(UiEvent::Key(shiina::ui::keys::KeyAction::ScrollUp));
        app.dirty = true;
        terminal.draw(|f| shiina::ui::render(f, &mut app)).unwrap();
    }
    assert_eq!(
        app.viewport.scroll_back, top,
        "scrolling up at the top must not accumulate invisible overscroll"
    );

    app.reduce(UiEvent::Key(shiina::ui::keys::KeyAction::ScrollDown));
    app.dirty = true;
    terminal.draw(|f| shiina::ui::render(f, &mut app)).unwrap();
    assert_eq!(
        app.viewport.scroll_back,
        top - 1,
        "one scroll-down must move one line immediately"
    );
}

#[test]
fn transcript_columns_align_for_different_durations() {
    let mut app = app_with_transcript();
    let mut short = seg("align-short", 1, 10_000_000_000, "ALIGN-SHORT", true);
    short.source = AudioSourceKind::File;
    short.time.end_ns = short.time.start_ns + 1_000_000_000;
    let mut long = seg("align-long", 1, 20_000_000_000, "ALIGN-LONG", true);
    long.time.end_ns = long.time.start_ns + 62_400_000_000;
    app.reduce(UiEvent::SessionEvent(envelope_with(short)));
    app.reduce(UiEvent::SessionEvent(envelope_with(long)));
    app.reduce(UiEvent::Resized {
        width: 120,
        height: 40,
    });
    app.dirty = true;
    let mut terminal = Terminal::new(TestBackend::new(120, 40)).unwrap();
    terminal.draw(|f| shiina::ui::render(f, &mut app)).unwrap();
    let text = buffer_to_string(&terminal);
    assert!(
        text.contains("62.4s"),
        "durations above 60 seconds must stay compact:\n{text}"
    );
    let (short_x, _) = find_text(&terminal, "ALIGN-SHORT").expect("short body");
    let (long_x, _) = find_text(&terminal, "ALIGN-LONG").expect("long body");
    assert_eq!(
        short_x, long_x,
        "body text must start on the same column regardless of duration"
    );
}

#[test]
fn speaker_labels_are_never_displayed() {
    let mut app = app_with_transcript();
    let mut mic = seg("mic-self", 1, 10_000_000_000, "マイク入力", false);
    mic.source = AudioSourceKind::Microphone;
    mic.speaker = SpeakerAttribution {
        kind: SpeakerKind::Self_,
        speaker_ids: vec![],
        confidence: None,
        display_name: None,
    };
    mic.speaker_final = false;
    app.reduce(UiEvent::SessionEvent(envelope_with(mic)));
    app.reduce(UiEvent::Resized {
        width: 100,
        height: 40,
    });
    app.dirty = true;
    let mut terminal = Terminal::new(TestBackend::new(100, 40)).unwrap();
    terminal.draw(|f| shiina::ui::render(f, &mut app)).unwrap();
    let text = buffer_to_string(&terminal);
    assert!(
        compact(&text).contains("マイク入力"),
        "mic body missing:\n{text}"
    );
    for label in ["Self (assumed)", "speaker pending", "Speaker 01"] {
        assert!(
            !text.contains(label),
            "speaker labels must not be displayed: {label}:\n{text}"
        );
    }
}

#[test]
fn help_modal_shows_key_contract() {
    let mut app = app_with_transcript();
    app.reduce(shiina::app::UiEvent::Key(shiina::ui::keys::map(
        crossterm::event::KeyEvent::from(crossterm::event::KeyCode::Char('?')),
    )));
    app.dirty = true;
    let mut terminal = Terminal::new(TestBackend::new(100, 30)).unwrap();
    terminal.draw(|f| shiina::ui::render(f, &mut app)).unwrap();
    let text = buffer_to_string(&terminal);
    for key in ["c", "a", "f", "t", "e", "?", "Esc", "q", "Ctrl-C"] {
        assert!(text.contains(key), "help modal missing key {key}:\n{text}");
    }
    assert!(text.contains("PgUp"), "help modal missing PgUp:\n{text}");
    assert!(text.contains("Home"), "help modal missing Home:\n{text}");
    assert!(
        !text.contains("start session"),
        "start key must be gone:\n{text}"
    );
    assert!(
        !text.contains("stop session"),
        "stop key must be gone:\n{text}"
    );
}

#[test]
fn quit_modal_explains_the_consequence_without_clipping() {
    let mut app = app_with_transcript();
    app.reduce(shiina::app::UiEvent::Key(shiina::ui::keys::map(
        crossterm::event::KeyEvent::from(crossterm::event::KeyCode::Char('q')),
    )));
    app.dirty = true;
    let mut terminal = Terminal::new(TestBackend::new(100, 40)).unwrap();
    terminal.draw(|f| shiina::ui::render(f, &mut app)).unwrap();
    let text = buffer_to_string(&terminal);
    assert!(
        text.contains("The active session will be stopped."),
        "quit modal clipped the consequence:\n{text}"
    );
    assert!(
        text.contains("again to quit"),
        "quit modal clipped the confirmation hint:\n{text}"
    );
}

#[test]
fn audio_panel_uses_file_config_before_telemetry() {
    let mut app = AppState::new(
        "ja-JP".to_string(),
        false,
        30,
        shiina::theme::Theme::mocha(),
    );
    app.reduce(UiEvent::HandshakeOk {
        mock: false,
        caps: Capabilities::default(),
    });
    app.reduce(UiEvent::SessionStarted {
        session_id: "sess".to_string(),
        config: Some(SessionConfig {
            locale_identifier: "ja-JP".to_string(),
            remote: CaptureSelection::File {
                path: "sample.m4a".to_string(),
                pace: "realtime".to_string(),
            },
            microphone_device_uid: None,
            diarization: "off".to_string(),
            require_diarization: None,
            storage: StorageConfig { enabled: false },
        }),
        wall: None,
    });
    app.reduce(UiEvent::Resized {
        width: 100,
        height: 40,
    });
    app.reduce(UiEvent::Tick(1.0));
    app.dirty = true;
    let mut terminal = Terminal::new(TestBackend::new(100, 40)).unwrap();
    terminal.draw(|f| shiina::ui::render(f, &mut app)).unwrap();
    let text = buffer_to_string(&terminal);
    assert!(text.contains("FILE"), "file meter label missing:\n{text}");
    assert!(!text.contains("FFT"), "FFT display must be gone:\n{text}");
}

#[test]
fn audio_panel_uses_file_source_for_meter() {
    // File input reports source "file", not "remote"; the AUDIO meter must
    // follow the active remote-side source or file sessions show nothing.
    let mut app = AppState::new(
        "ja-JP".to_string(),
        false,
        30,
        shiina::theme::Theme::mocha(),
    );
    app.reduce(UiEvent::HandshakeOk {
        mock: false,
        caps: Capabilities::default(),
    });
    app.reduce(UiEvent::SessionStarted {
        session_id: "sess".to_string(),
        config: None,
        wall: None,
    });
    app.now = 1.0;
    app.reduce(UiEvent::Telemetry(TelemetryAudio {
        session_id: "sess".to_string(),
        stream_id: "st".to_string(),
        source: AudioSourceKind::File,
        at_ns: 1_000_000,
        rms_dbfs: Some(-20.0),
        peak_dbfs: Some(-10.0),
    }));
    app.reduce(UiEvent::Resized {
        width: 100,
        height: 40,
    });
    app.reduce(UiEvent::Tick(1.0));
    app.dirty = true;
    let mut terminal = Terminal::new(TestBackend::new(100, 40)).unwrap();
    terminal.draw(|f| shiina::ui::render(f, &mut app)).unwrap();
    let text = buffer_to_string(&terminal);
    assert!(text.contains("FILE"), "file meter label missing:\n{text}");
    assert!(!text.contains("FFT"), "FFT display must be gone:\n{text}");
}
