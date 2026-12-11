use ratatui::backend::Backend;
use ratatui::backend::TestBackend;
use ratatui::Terminal;
use tsumugi_tui::app::{AppState, UiEvent};
use tsumugi_tui::rpc::dto::{
    AudioSourceKind, Capabilities, SpeakerAttribution, SpeakerKind, TelemetryAudio, TimeSpan,
    TranscriptSegment,
};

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
    let mut app = AppState::new("ja-JP".to_string(), false, 30);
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

fn envelope_with(seg: TranscriptSegment) -> tsumugi_tui::rpc::dto::SessionEventEnvelope {
    tsumugi_tui::rpc::dto::SessionEventEnvelope {
        generation: 1,
        delivery_sequence: seg.time.start_ns / 1_000_000_000 + 1,
        event: tsumugi_tui::rpc::dto::CoreEvent {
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
    terminal.draw(|f| tsumugi_tui::ui::render(f, &app)).unwrap();
    let text = buffer_to_string(&terminal);
    (terminal, text)
}

#[test]
fn renders_at_100x30() {
    let (_t, text) = draw_at(100, 30);
    let flat = compact(&text);
    assert!(text.contains("SIMULATION"), "mock badge missing:\n{text}");
    assert!(text.contains("REMOTE"), "audio panel missing:\n{text}");
    assert!(text.contains("ME"), "ME panel missing:\n{text}");
    assert!(
        text.contains("transcript"),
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
    terminal.draw(|f| tsumugi_tui::ui::render(f, &app)).unwrap();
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
        width: 100,
        height: 30,
    });
    app.dirty = true;
    let mut terminal = Terminal::new(TestBackend::new(100, 30)).unwrap();
    terminal.draw(|f| tsumugi_tui::ui::render(f, &app)).unwrap();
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

#[test]
fn help_modal_shows_key_contract() {
    let mut app = app_with_transcript();
    app.reduce(tsumugi_tui::app::UiEvent::Key(tsumugi_tui::ui::keys::map(
        crossterm::event::KeyEvent::from(crossterm::event::KeyCode::Char('?')),
    )));
    app.dirty = true;
    let mut terminal = Terminal::new(TestBackend::new(100, 30)).unwrap();
    terminal.draw(|f| tsumugi_tui::ui::render(f, &app)).unwrap();
    let text = buffer_to_string(&terminal);
    for key in ["s", "x", "c", "a", "f", "d", "e", "?", "Esc", "q", "Ctrl-C"] {
        assert!(text.contains(key), "help modal missing key {key}:\n{text}");
    }
    assert!(text.contains("PgUp"), "help modal missing PgUp:\n{text}");
    assert!(text.contains("Home"), "help modal missing Home:\n{text}");
}
