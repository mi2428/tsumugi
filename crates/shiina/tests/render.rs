use ratatui::backend::Backend;
use ratatui::backend::TestBackend;
use ratatui::style::{Color, Modifier};
use ratatui::Terminal;
use shiina::app::{AppState, UiEvent};
use shiina::rpc::client::TelemetrySlot;
use shiina::rpc::dto::{
    AudioSourceKind, Capabilities, CaptureSelection, SessionConfig, SpeakerAttribution,
    SpeakerKind, SpectrumTelemetry, StorageConfig, TelemetryAudio, TimeSpan, TranscriptSegment,
};

const DIM: Color = Color::Rgb(166, 173, 200);
const FG: Color = Color::Rgb(205, 214, 244);
const BADGE_SYS_FG: Color = Color::Rgb(17, 17, 27);
const BADGE_SYS_BG: Color = Color::Rgb(116, 199, 236);
const SPEAKER1: Color = Color::Rgb(137, 180, 250);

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
    let (_t, text) = draw_at(100, 30);
    let flat = compact(&text);
    assert!(text.contains("SIMULATION"), "mock badge missing:\n{text}");
    assert!(text.contains("SYSTEM"), "SYSTEM panel missing:\n{text}");
    assert!(text.contains("MIC"), "MIC panel missing:\n{text}");
    assert!(!text.contains("REMOTE"), "legacy REMOTE label:\n{text}");
    assert!(!compact(&text).contains("[ME]"), "legacy ME label:\n{text}");
    assert!(text.contains("[SYS]"), "source badge missing:\n{text}");
    assert!(
        text.contains("TRANSCRIPT"),
        "transcript block missing:\n{text}"
    );
    assert!(
        flat.contains("おはようございます。"),
        "CJK text missing:\n{text}"
    );
    assert!(flat.contains("Speaker01"), "speaker label missing:\n{text}");
    assert!(
        flat.contains("ANSI"),
        "sanitized text should keep visible chars:\n{text}\n---flat---\n{flat}"
    );
    assert!(
        !text.chars().any(|c| c.is_control() && c != '\n'),
        "control chars must be sanitized away"
    );
    assert!(text.contains("q:quit"), "key hints missing:\n{text}");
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
        text.contains("TRANSCRIPT [SYS]"),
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
        text2.contains("TRANSCRIPT [MIC]"),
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
        text3.contains("TRANSCRIPT") && !text3.contains("TRANSCRIPT ["),
        "unfiltered title expected:\n{text3}"
    );
    assert!(compact(&text3).contains("おはようございます"));
    assert!(compact(&text3).contains("マイクからの発話"));
}

#[test]
fn wrap_cache_hit_does_not_duplicate_speaker_label_and_stays_bounded() {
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

    let mut late = seg("late", 1, 9_000_000_000, "遅れて到着した発話です。", true);
    late.speaker.speaker_ids = vec!["S3".to_string()];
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
fn canvas_is_fully_painted_with_theme_background() {
    for (name, theme, bg) in [
        (
            "mocha",
            shiina::theme::Theme::mocha(),
            Color::Rgb(30, 30, 46),
        ),
        (
            "latte",
            shiina::theme::Theme::latte(),
            Color::Rgb(239, 241, 245),
        ),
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
        for y in 0..24u16 {
            for x in 0..80u16 {
                let c = t.backend().buffer().cell((x, y)).unwrap();
                assert_ne!(
                    c.bg,
                    Color::Reset,
                    "{name}: cell {x},{y} fell back to the terminal default"
                );
            }
        }
        // The panel interiors carry the theme bg (spot-check one blank cell).
        let c = t.backend().buffer().cell((79, 23)).unwrap();
        assert_eq!(c.bg, bg, "{name}: canvas bg mismatch");
    }
}

#[test]
fn renders_at_80x24() {
    let (_t, text) = draw_at(80, 24);
    assert!(text.contains("SIMULATION"));
    assert!(compact(&text).contains("おはようございます。"));
}

#[test]
fn renders_at_60x16() {
    let (_t, text) = draw_at(60, 16);
    assert!(
        text.contains("SIMULATION"),
        "badge should survive small sizes:\n{text}"
    );
    assert!(
        text.contains("Speaker 01"),
        "labels should survive small sizes:\n{text}"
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
    assert!(
        text.contains("speaker pending"),
        "pending speaker label:\n{text}"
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
    let (x, y) = find_text(&t, "[SYS]").expect("[SYS] badge");
    for dx in 0..5u16 {
        let (fg, bg, _modifier) = cell_at(&t, x + dx, y);
        assert_eq!(fg, BADGE_SYS_FG, "badge fg at dx={dx}");
        assert_eq!(bg, BADGE_SYS_BG, "badge bg at dx={dx}");
    }
}

#[test]
fn speaker_label_cells_use_speaker_color_and_bold() {
    let (t, _text) = draw_at(100, 30);
    let (x, y) = find_text(&t, "Speaker 01").expect("speaker label");
    let (fg, _bg, modifier) = cell_at(&t, x, y);
    assert_eq!(fg, SPEAKER1, "speaker label must use the S1 palette color");
    assert!(
        modifier.contains(Modifier::BOLD),
        "speaker label must be bold"
    );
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
    for key in ["s", "x", "c", "a", "f", "d", "e", "?", "Esc", "q", "Ctrl-C"] {
        assert!(text.contains(key), "help modal missing key {key}:\n{text}");
    }
    assert!(text.contains("PgUp"), "help modal missing PgUp:\n{text}");
    assert!(text.contains("Home"), "help modal missing Home:\n{text}");
}

#[test]
fn audio_panel_shows_fft_bars_and_no_fallback_text() {
    // Before the first spectrum frame the panel shows a faint waiting line;
    // the time-series "FFT n/a" ribbon fallback must never appear.
    let mut app = app_with_transcript();
    app.reduce(UiEvent::HandshakeOk {
        mock: true,
        caps: Capabilities {
            spectrum: true,
            ..Default::default()
        },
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
    assert!(
        !text.contains("FFT n/a"),
        "fallback text must be gone:\n{text}"
    );
    assert!(
        text.contains("FFT waiting..."),
        "waiting line missing:\n{text}"
    );

    // Feed a real spectrum frame: bars render and the waiting line clears.
    let bins: Vec<f64> = (0..64)
        .map(|i| 0.2 + 0.6 * ((i % 8) as f64 / 8.0))
        .collect();
    app.reduce(UiEvent::TelemetrySlot(shiina::rpc::client::TelemetrySlot {
        spectrum: Some(SpectrumTelemetry {
            session_id: "sess".to_string(),
            stream_id: "st".to_string(),
            source: AudioSourceKind::Remote,
            at_ns: 1_000_000,
            bins,
        }),
        ..Default::default()
    }));
    app.dirty = true;
    terminal.draw(|f| shiina::ui::render(f, &mut app)).unwrap();
    let text2 = buffer_to_string(&terminal);
    assert!(
        !text2.contains("FFT n/a"),
        "fallback text must be gone with bins present:\n{text2}"
    );
    assert!(
        !text2.contains("FFT waiting..."),
        "waiting line must clear once bins arrive:\n{text2}"
    );
    let (_x, label_y) = find_text(&terminal, "FFT").expect("FFT label");
    // The AUDIO panel occupies the left 32 columns; bars are drawn below the
    // FFT label row (meter rows sit above it).
    let bar_cells: usize = ((label_y + 1)..40)
        .map(|yy| {
            (0..32u16)
                .filter(|&xx| {
                    terminal
                        .backend()
                        .buffer()
                        .cell((xx, yy))
                        .map(|c| c.symbol() == "\u{2588}")
                        .unwrap_or(false)
                })
                .count()
        })
        .sum();
    assert!(
        bar_cells > 0,
        "no spectrum bars rendered below the FFT label at y={label_y}:\n{text2}"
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
        caps: Capabilities {
            spectrum: true,
            ..Default::default()
        },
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
    assert!(
        text.contains("FFT waiting..."),
        "supported file session should wait for its first frame:\n{text}"
    );
}

#[test]
fn audio_panel_uses_file_source_for_meter_and_spectrum() {
    // File input reports source "file", not "remote"; the AUDIO panel must
    // follow the active remote-side source or file sessions show nothing.
    let mut app = AppState::new(
        "ja-JP".to_string(),
        false,
        30,
        shiina::theme::Theme::mocha(),
    );
    app.reduce(UiEvent::HandshakeOk {
        mock: false,
        caps: Capabilities {
            spectrum: true,
            ..Default::default()
        },
    });
    app.reduce(UiEvent::SessionStarted {
        session_id: "sess".to_string(),
        config: None,
        wall: None,
    });
    app.now = 1.0;
    app.reduce(UiEvent::TelemetrySlot(TelemetrySlot {
        audio: Some(TelemetryAudio {
            session_id: "sess".to_string(),
            stream_id: "st".to_string(),
            source: AudioSourceKind::File,
            at_ns: 1_000_000,
            rms_dbfs: Some(-20.0),
            peak_dbfs: Some(-10.0),
        }),
        spectrum: Some(SpectrumTelemetry {
            session_id: "sess".to_string(),
            stream_id: "st".to_string(),
            source: AudioSourceKind::File,
            at_ns: 1_000_000,
            bins: (0..64)
                .map(|i| 0.2 + 0.6 * ((i % 8) as f64 / 8.0))
                .collect(),
        }),
        ..Default::default()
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
    assert!(
        !text.contains("FFT waiting..."),
        "file spectrum must not wait:\n{text}"
    );
    let (_x, label_y) = find_text(&terminal, "FFT").expect("FFT label");
    let bar_cells: usize = ((label_y + 1)..40)
        .map(|yy| {
            (0..32u16)
                .filter(|&xx| {
                    terminal
                        .backend()
                        .buffer()
                        .cell((xx, yy))
                        .map(|c| c.symbol() == "\u{2588}")
                        .unwrap_or(false)
                })
                .count()
        })
        .sum();
    assert!(bar_cells > 0, "no file spectrum bars rendered:\n{text}");
}

#[test]
fn audio_panel_marks_spectrum_unsupported_when_caps_false() {
    // A worker that reports spectrum:false never sends a frame; the panel
    // must say so instead of waiting forever.
    let mut app = app_with_transcript();
    app.reduce(UiEvent::Resized {
        width: 100,
        height: 40,
    });
    app.reduce(UiEvent::Tick(1.0));
    app.dirty = true;
    let mut terminal = Terminal::new(TestBackend::new(100, 40)).unwrap();
    terminal.draw(|f| shiina::ui::render(f, &mut app)).unwrap();
    let text = buffer_to_string(&terminal);
    assert!(
        text.contains("FFT n/a"),
        "missing unsupported label:\n{text}"
    );
    assert!(
        !text.contains("FFT waiting..."),
        "unsupported spectrum must not wait:\n{text}"
    );
}
