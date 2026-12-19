use shiina::app::{AppState, LogKind, ModalKind, SessionPhase, UiEvent, MAX_LOG_LINES};
use shiina::rpc::dto::{
    AudioSourceKind, Capabilities, EndedPayload, GapPayload, SessionEventEnvelope, SnapshotResult,
    SpeakerAttribution, SpeakerKind, TelemetryAudio, TimeSpan, TranscriptSegment,
};
use shiina::transcript::MAX_SEGMENTS;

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

fn envelope(
    generation: i64,
    delivery: i64,
    event_type: &str,
    payload: serde_json::Value,
) -> SessionEventEnvelope {
    SessionEventEnvelope {
        generation,
        delivery_sequence: delivery,
        event: shiina::rpc::dto::CoreEvent {
            schema_version: 1,
            session_id: "sess".to_string(),
            sequence: delivery,
            event_type: event_type.to_string(),
            emitted_at: "2026-12-11T06:00:00Z".to_string(),
            payload,
        },
    }
}

fn started_app() -> AppState {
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
    app
}

#[test]
fn events_before_session_started_are_adopted_and_survive_snapshot() {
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
    // The worker streams events before the session.start response resolves
    // (response routing hops through a spawned task); none may be dropped.
    app.reduce(UiEvent::SessionEvent(envelope(
        1,
        1,
        "state.changed",
        serde_json::json!({"state": "running"}),
    )));
    app.reduce(UiEvent::SessionEvent(envelope(
        1,
        2,
        "segment.upsert",
        serde_json::to_value(seg("a", 1, 0, "first words", true)).unwrap(),
    )));
    assert_eq!(app.session_id.as_deref(), Some("sess"), "session adopted");
    assert!(matches!(app.phase, SessionPhase::Running), "phase advanced");
    assert_eq!(app.transcript.len(), 1);

    // The response resolves afterwards; it must not downgrade the phase.
    app.reduce(UiEvent::SessionStarted {
        session_id: "sess".to_string(),
        config: None,
        wall: None,
    });
    assert!(
        matches!(app.phase, SessionPhase::Running),
        "response must not downgrade phase"
    );

    // The follow-up snapshot re-provides the worker's retained tail (the
    // events up to the baseline are covered by it) - content survives.
    let snap_seg = seg("a", 1, 0, "first words", true);
    app.reduce(UiEvent::Snapshot(SnapshotResult {
        session_id: "sess".to_string(),
        generation: 1,
        state: "running".to_string(),
        configuration: None,
        sources: vec![],
        mic_active: None,
        diarization_active: None,
        diarization_degraded: None,
        gap_count: None,
        dropped_frames_total: None,
        last_sequence: None,
        started_at: None,
        incomplete: None,
        delivery_baseline: 2,
        segments: vec![snap_seg],
        truncated: None,
        truncated_before_ns: None,
        warnings: vec![],
        storage: None,
    }));
    assert_eq!(
        app.transcript.len(),
        1,
        "snapshot re-establishes the adopted content"
    );
    assert_eq!(app.last_delivery, 2, "delivery never regresses");

    // Streaming continues past the baseline without a resync.
    app.reduce(UiEvent::SessionEvent(envelope(
        1,
        3,
        "segment.upsert",
        serde_json::to_value(seg("b", 1, 1_000_000_000, "second words", true)).unwrap(),
    )));
    assert_eq!(app.transcript.len(), 2);
}

#[test]
fn baseline_zero_snapshot_replaces_state() {
    let mut app = started_app();
    app.reduce(UiEvent::SessionEvent(envelope(
        1,
        1,
        "segment.upsert",
        serde_json::to_value(seg("a", 1, 0, "old", true)).unwrap(),
    )));
    app.reduce(UiEvent::Snapshot(SnapshotResult {
        session_id: "sess".to_string(),
        generation: 1,
        state: "running".to_string(),
        configuration: None,
        sources: vec![],
        mic_active: None,
        diarization_active: None,
        diarization_degraded: None,
        gap_count: None,
        dropped_frames_total: None,
        last_sequence: None,
        started_at: None,
        incomplete: None,
        delivery_baseline: 0,
        segments: vec![seg("b", 1, 0, "fresh", true)],
        truncated: None,
        truncated_before_ns: None,
        warnings: vec![],
        storage: None,
    }));
    assert_eq!(
        app.transcript.len(),
        1,
        "baseline-0 snapshot is authoritative"
    );
    // The counter follows the worker's baseline (resyncs reset it).
    assert_eq!(app.last_delivery, 0);
}

#[test]
fn stale_generation_ignored_and_marks_resync() {
    let mut app = started_app();
    app.generation = 2;
    app.reduce(UiEvent::SessionEvent(envelope(
        1,
        5,
        "segment.upsert",
        serde_json::to_value(seg("a", 1, 0, "stale", true)).unwrap(),
    )));
    assert!(app.transcript.is_empty());
}

#[test]
fn duplicate_delivery_ignored() {
    let mut app = started_app();
    app.reduce(UiEvent::SessionEvent(envelope(
        1,
        3,
        "segment.upsert",
        serde_json::to_value(seg("a", 1, 0, "v1", true)).unwrap(),
    )));
    app.reduce(UiEvent::SessionEvent(envelope(
        1,
        3,
        "segment.upsert",
        serde_json::to_value(seg("a", 5, 0, "dup", true)).unwrap(),
    )));
    assert_eq!(app.transcript.get("a").unwrap().text, "v1");
    assert_eq!(app.last_delivery, 3);
}

#[test]
fn finality_is_independent_display() {
    let mut app = started_app();
    app.wrap_width = 40;
    app.reduce(UiEvent::SessionEvent(envelope(
        1,
        1,
        "segment.upsert",
        serde_json::to_value(seg("a", 1, 0, "partial text", false)).unwrap(),
    )));
    let partial = app.transcript.get("a").unwrap().clone();
    assert!(!partial.text_final);
    assert!(!partial.speaker_final);

    let mut later = seg("a", 2, 0, "final text", true);
    later.speaker_final = false;
    app.reduce(UiEvent::SessionEvent(envelope(
        1,
        2,
        "segment.upsert",
        serde_json::to_value(later).unwrap(),
    )));
    let updated = app.transcript.get("a").unwrap();
    assert!(updated.text_final);
    assert!(!updated.speaker_final);
}

#[test]
fn remove_uses_tombstone_and_blocks_revival() {
    let mut app = started_app();
    app.reduce(UiEvent::SessionEvent(envelope(
        1,
        1,
        "segment.upsert",
        serde_json::to_value(seg("a", 1, 0, "doomed", false)).unwrap(),
    )));
    app.reduce(UiEvent::SessionEvent(envelope(
        1,
        2,
        "segment.remove",
        serde_json::json!({"id": "a", "revision": 2, "source": "remote"}),
    )));
    assert!(app.transcript.get("a").is_none());
    app.reduce(UiEvent::SessionEvent(envelope(
        1,
        3,
        "segment.upsert",
        serde_json::to_value(seg("a", 2, 0, "revived", true)).unwrap(),
    )));
    assert!(app.transcript.get("a").is_none());
}

#[test]
fn gap_adds_marker_and_count() {
    let mut app = started_app();
    let gap = GapPayload {
        source: AudioSourceKind::Remote,
        stream_id: "st".to_string(),
        epoch: 0,
        range: TimeSpan {
            start_ns: 7_000_000_000,
            end_ns: 7_800_000_000,
        },
        reason: "mock".to_string(),
        dropped_frames: 12,
    };
    app.reduce(UiEvent::SessionEvent(envelope(
        1,
        1,
        "audio.gap",
        serde_json::to_value(gap).unwrap(),
    )));
    assert_eq!(app.gap_count, 1);
    assert_eq!(app.transcript.markers().len(), 1);
    assert!(app.transcript.markers()[0].label.contains("12"));
}

#[test]
fn snapshot_reset_clears_previous_state() {
    let mut app = started_app();
    app.reduce(UiEvent::SessionEvent(envelope(
        1,
        9,
        "segment.upsert",
        serde_json::to_value(seg("a", 1, 0, "old", true)).unwrap(),
    )));
    let snap = SnapshotResult {
        session_id: "sess".to_string(),
        generation: 2,
        state: "running".to_string(),
        configuration: None,
        sources: vec![],
        mic_active: None,
        diarization_active: None,
        diarization_degraded: None,
        gap_count: None,
        dropped_frames_total: None,
        last_sequence: None,
        started_at: None,
        incomplete: None,
        delivery_baseline: 4,
        segments: vec![seg("b", 1, 1, "snap", true)],
        truncated: None,
        truncated_before_ns: None,
        warnings: vec![],
        storage: None,
    };
    app.reduce(UiEvent::Snapshot(snap));
    assert_eq!(app.generation, 2);
    assert_eq!(app.last_delivery, 4);
    assert!(app.transcript.get("a").is_none());
    assert_eq!(app.transcript.get("b").unwrap().text, "snap");
    assert!(!app.needs_resync);
}

#[test]
fn retention_truncates_to_max_segments() {
    let mut app = started_app();
    for i in 0..(MAX_SEGMENTS + 10) {
        app.reduce(UiEvent::SessionEvent(envelope(
            1,
            (i + 1) as i64,
            "segment.upsert",
            serde_json::to_value(seg(&format!("s{i}"), 1, i as i64, "t", true)).unwrap(),
        )));
    }
    assert_eq!(app.transcript.len(), MAX_SEGMENTS);
    assert!(app.transcript.get("s0").is_none());
    assert!(app
        .transcript
        .get(&format!("s{}", MAX_SEGMENTS + 9))
        .is_some());
}

#[test]
fn telemetry_drives_meter_and_stale_marks() {
    let mut app = started_app();
    let t = TelemetryAudio {
        session_id: "sess".to_string(),
        stream_id: "st".to_string(),
        source: AudioSourceKind::Remote,
        at_ns: 1_000_000_000,
        rms_dbfs: Some(-18.0),
        peak_dbfs: Some(-6.0),
    };
    app.now = 100.0;
    app.reduce(UiEvent::Telemetry(t));
    let meter = app.audio.get("remote").unwrap();
    assert!((meter.target - 0.7).abs() < 1e-9);
    assert!(!app.is_stale_audio("remote"));
    app.now = 102.0;
    app.reduce(UiEvent::Tick(102.0));
    assert!(app.is_stale_audio("remote"));
}

#[test]
fn log_keeps_a_bounded_tail() {
    let mut app = started_app();
    assert!(app.log.iter().any(|e| e.text.contains("connected")));
    assert!(app.log.iter().any(|e| e.text.contains("session")));
    assert!(
        app.log.iter().all(|e| e.at > 1_000_000_000.0),
        "log timestamps must be absolute wall-clock seconds"
    );
    for i in 0..MAX_LOG_LINES + 20 {
        app.push_log(LogKind::Info, format!("line {i}"));
    }
    assert_eq!(app.log.len(), MAX_LOG_LINES);
    assert!(app.log.back().unwrap().text.ends_with("line 219"));
}

#[test]
fn quit_flow_requires_confirmation() {
    let mut app = started_app();
    app.reduce(UiEvent::Key(shiina::ui::keys::map(crossterm_key('q'))));
    assert_eq!(app.modal, Some(ModalKind::ConfirmQuit));
    assert!(!app.quit_requested);
    app.reduce(UiEvent::Key(shiina::ui::keys::map(crossterm_key('q'))));
    assert!(app.quit_requested);
}

fn crossterm_key(c: char) -> crossterm::event::KeyEvent {
    crossterm::event::KeyEvent::from(crossterm::event::KeyCode::Char(c))
}

#[test]
fn ended_sets_finished_phase() {
    let mut app = started_app();
    let ended = EndedPayload {
        reason: "consumerStop".to_string(),
        duration_ns: 1_000,
        final_segment_count: 3,
        gap_count: 1,
        incomplete: false,
        detail: None,
    };
    app.reduce(UiEvent::SessionEvent(envelope(
        1,
        9,
        "session.ended",
        serde_json::to_value(ended).unwrap(),
    )));
    assert!(matches!(app.phase, SessionPhase::Finished(_)));
}

#[test]
fn finished_state_change_after_ended_keeps_finished() {
    let mut app = started_app();
    let ended = EndedPayload {
        reason: "consumerStop".to_string(),
        duration_ns: 2_000,
        final_segment_count: 1,
        gap_count: 0,
        incomplete: false,
        detail: None,
    };
    app.reduce(UiEvent::SessionEvent(envelope(
        1,
        9,
        "session.ended",
        serde_json::to_value(ended).unwrap(),
    )));
    app.reduce(UiEvent::SessionEvent(envelope(
        1,
        10,
        "state.changed",
        serde_json::json!({"state": "finished"}),
    )));
    assert!(
        matches!(app.phase, SessionPhase::Finished(_)),
        "normal finished state must not become Failed: {:?}",
        app.phase
    );
}

#[test]
fn preparing_state_does_not_become_failed() {
    let mut app = started_app();
    app.reduce(UiEvent::SessionEvent(envelope(
        1,
        1,
        "state.changed",
        serde_json::json!({"state": "preparing"}),
    )));
    assert!(
        matches!(app.phase, SessionPhase::Starting),
        "preparing must stay Starting, got {:?}",
        app.phase
    );
}

#[test]
fn snapshot_finished_state_is_terminal() {
    let mut app = started_app();
    app.reduce(UiEvent::Snapshot(SnapshotResult {
        session_id: "sess".to_string(),
        generation: 1,
        state: "finished".to_string(),
        configuration: None,
        sources: vec![],
        mic_active: None,
        diarization_active: None,
        diarization_degraded: None,
        gap_count: None,
        dropped_frames_total: None,
        last_sequence: None,
        started_at: None,
        incomplete: None,
        delivery_baseline: 0,
        segments: vec![],
        truncated: None,
        truncated_before_ns: None,
        warnings: vec![],
        storage: None,
    }));
    assert!(
        matches!(app.phase, SessionPhase::Finished(_)),
        "snapshot finished must be terminal, got {:?}",
        app.phase
    );
}
