//! Deterministic mock worker for the tsumugi wire protocol v1 (scripted
//! lifecycle, synthetic transcript, telemetry at 20 Hz / 1 Hz, clean exit).

use serde_json::{json, Value};
use std::io::{BufRead, BufReader, Write};
use std::sync::mpsc;
use std::time::{Duration, Instant};

const SESSION_ID: &str = "69594710-f68b-47a4-a1ca-fb17416f3d15";
const STREAM_ID: &str = "5765cb51-fdc0-4568-9904-06db78e66880";
const BASE_WALL: &str = "2026-12-11T06:00:00Z";
const WORKER_VERSION: &str = "0.1.0";

#[derive(Debug, Clone)]
struct MockArgs {
    seed: u64,
    speed: f64,
    /// Extra script rounds after the first (0 = single pass). Round r>0 emits
    /// fresh segment ids `seg-{round}-{n}` with time offsets, so retention in
    /// the consumer is stressed over a long session.
    repeat: u64,
}

fn parse_args() -> MockArgs {
    let mut seed = std::env::var("TS_MOCK_SEED")
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(1u64);
    let mut speed = std::env::var("TS_MOCK_SPEED")
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(1.0f64);
    let mut repeat = std::env::var("TS_MOCK_REPEAT")
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(0u64);
    let argv: Vec<String> = std::env::args().collect();
    let mut i = 0;
    while i < argv.len() {
        match argv[i].as_str() {
            "--seed" => {
                i += 1;
                if let Some(v) = argv.get(i) {
                    seed = v.parse().unwrap_or(1);
                }
            }
            "--speed" => {
                i += 1;
                if let Some(v) = argv.get(i) {
                    speed = v.parse().unwrap_or(1.0);
                }
            }
            "--repeat" => {
                i += 1;
                if let Some(v) = argv.get(i) {
                    repeat = v.parse().unwrap_or(0);
                }
            }
            "--help" | "-h" => {
                print!("shiina-mock-worker [--seed N] [--speed F] [--repeat N]");
                std::process::exit(0);
            }
            _ => {}
        }
        i += 1;
    }
    MockArgs {
        seed,
        speed,
        repeat,
    }
}

fn emit(out: &mut impl Write, frame: &Value) -> std::io::Result<()> {
    let mut line = serde_json::to_string(frame)?;
    line.push('\n');
    if let Ok(path) = std::env::var("TS_MOCK_TRACE") {
        if let Ok(mut f) = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(path)
        {
            let _ = f.write_all(line.as_bytes());
        }
    }
    out.write_all(line.as_bytes())?;
    out.flush()
}

fn response(id: &str, result: Value) -> Value {
    json!({"jsonrpc": "2.0", "id": id, "result": result})
}

fn null_id_response(code: i64, message: &str, data: Value) -> Value {
    json!({"jsonrpc": "2.0", "id": null, "error": {"code": code, "message": message, "data": data}})
}

fn error_response(id: &str, code: i64, message: &str, data: Value) -> Value {
    json!({"jsonrpc": "2.0", "id": id, "error": {"code": code, "message": message, "data": data}})
}

fn notification(method: &str, params: Value) -> Value {
    json!({"jsonrpc": "2.0", "method": method, "params": params})
}

fn session_event(generation: i64, seq: i64, event_type: &str, payload: Value) -> Value {
    notification(
        "session.event",
        json!({
            "generation": generation,
            "deliverySequence": seq,
            "event": {
                "schemaVersion": 1,
                "sessionID": SESSION_ID,
                "sequence": seq,
                "type": event_type,
                "emittedAt": BASE_WALL,
                "payload": payload,
            }
        }),
    )
}

fn segment(
    id: &str,
    revision: i64,
    start_ns: i64,
    end_ns: i64,
    text: &str,
    speaker: &str,
    text_final: bool,
) -> Value {
    let (kind, ids) = if speaker == "S1" || speaker == "S2" {
        ("identified", vec![speaker])
    } else {
        ("remote", vec![])
    };
    json!({
        "id": id,
        "revision": revision,
        "sessionID": SESSION_ID,
        "source": "remote",
        "streamID": STREAM_ID,
        "streamEpoch": 0,
        "time": {"startNs": start_ns, "endNs": end_ns},
        "locale": "ja-JP",
        "text": text,
        "words": null,
        "speaker": {
            "kind": kind,
            "speakerIDs": ids,
            "confidence": null,
            "displayName": null
        },
        "textFinal": text_final,
        "speakerFinal": text_final
    })
}

#[derive(Clone, Copy, PartialEq)]
enum ScriptStep {
    Started,
    Running,
    S1Partial,
    S1Final,
    S2Partial,
    S2Final,
    S1Long,
    S1LongFinal,
    Gap,
    S2Partial2,
    S2Removed,
    S1After,
}

const SCRIPT: [(u64, ScriptStep); 12] = [
    (0, ScriptStep::Started),
    (500, ScriptStep::Running),
    (1000, ScriptStep::S1Partial),
    (1500, ScriptStep::S1Final),
    (3000, ScriptStep::S2Partial),
    (3500, ScriptStep::S2Final),
    (5000, ScriptStep::S1Long),
    (6000, ScriptStep::S1LongFinal),
    (7000, ScriptStep::Gap),
    (8000, ScriptStep::S2Partial2),
    (8300, ScriptStep::S2Removed),
    (9000, ScriptStep::S1After),
];

struct Rng(u64);

impl Rng {
    fn next(&mut self) -> u64 {
        self.0 = self
            .0
            .wrapping_mul(6364136223846793005)
            .wrapping_add(1442695040888963407);
        self.0
    }

    fn unit(&mut self) -> f64 {
        (self.next() >> 11) as f64 / (1u64 << 53) as f64
    }
}

fn main() -> std::process::ExitCode {
    let args = parse_args();
    let stdin = std::io::stdin();
    let stdout = std::io::stdout();
    let mut out = stdout.lock();
    let (req_tx, req_rx) = mpsc::channel::<(Option<String>, String, Value)>();

    let _reader = std::thread::spawn(move || {
        let reader = BufReader::new(stdin.lock());
        for line in reader.lines() {
            let Ok(line) = line else { break };
            let v: Value = match serde_json::from_str(&line) {
                Ok(v) => v,
                Err(_) => {
                    let _ = req_tx.send((None, "__parse_error__".to_string(), Value::Null));
                    continue;
                }
            };
            let id = v.get("id").and_then(Value::as_str).map(|s| s.to_string());
            let method = v
                .get("method")
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_string();
            let params = v.get("params").cloned().unwrap_or(Value::Null);
            let _ = req_tx.send((id, method, params));
        }
    });

    let mut rng = Rng(args.seed);
    let start = Instant::now();
    let mut session_running = false;
    let mut diar_on = false;
    // Worker's retained-segment view, so session.snapshot can honestly return
    // the live tail instead of a lying empty list (SPEC 4.4).
    let mut retained = RetainedSegments::default();
    let mut cursor = ScriptCursor {
        last_step: 0,
        round: 0,
        rounds_remaining: args.repeat,
        seq: 0,
        delivery: 0,
    };
    let mut last_audio_ms = 0u128;
    let mut last_metrics_ms = 0u128;
    let mut shutdown = false;

    loop {
        let (id, method, params) = match req_rx.recv_timeout(Duration::from_millis(10)) {
            Ok(req) => req,
            Err(mpsc::RecvTimeoutError::Timeout) => (None, String::new(), Value::Null),
            Err(mpsc::RecvTimeoutError::Disconnected) => break,
        };
        match (id.as_deref(), method.as_str()) {
            (Some(id), "initialize") => {
                let _ = emit(
                    &mut out,
                    &response(
                        id,
                        json!({
                            "protocolVersion": 1,
                            "workerVersion": WORKER_VERSION,
                            "coreSchemaVersion": 1,
                            "mock": true,
                            "capabilities": {
                                "locales": ["ja-JP", "en-US"],
                                "diarization": true,
                                "microphone": true,
                                "audioLevels": true,
                                "spectrum": true
                            }
                        }),
                    ),
                );
            }
            (Some(id), "sources.list") => {
                let _ = emit(
                    &mut out,
                    &response(
                        id,
                        json!({
                            "sources": [
                                {"kind": "application", "id": "mock-app-1", "displayName": "Mock Meeting App (SIMULATED)", "bundleID": "com.example.mock-meeting", "pid": 4242},
                                {"kind": "inputDevice", "id": "Mock Input (SIMULATED)", "displayName": "Mock Input (SIMULATED)", "deviceUID": "mock-input-uid"}
                            ]
                        }),
                    ),
                );
            }
            (Some(id), "preflight.check" | "assets.status") => {
                let _ = emit(
                    &mut out,
                    &response(
                        id,
                        json!({
                            "canStart": true,
                            "blockers": [],
                            "assetStates": [{"assetId": format!("speech:{}", params.get("config").and_then(|c| c.get("localeIdentifier")).and_then(Value::as_str).unwrap_or("ja-JP")), "status": "ready", "progress": null}],
                            "permissionStates": [{"kind": "systemAudio", "status": "unknown"}]
                        }),
                    ),
                );
            }
            (Some(id), "assets.install") => {
                let _ = emit(&mut out, &response(id, json!({"operationId": "mock-op-1"})));
            }
            (Some(id), "operations.cancel") => {
                let _ = emit(&mut out, &response(id, json!({"accepted": true})));
            }
            (Some(id), "permissions.request") => {
                let _ = emit(
                    &mut out,
                    &response(id, json!({"status": "unknown", "userAction": null})),
                );
            }
            (Some(id), "session.start") => {
                if session_running {
                    let _ = emit(
                        &mut out,
                        &error_response(
                            id,
                            -32002,
                            "a session is already active",
                            json!({"code": "invalidState", "recoverable": true, "userAction": "stop the active session first", "details": null}),
                        ),
                    );
                } else {
                    session_running = true;
                    // Respect the requested diarization mode (client sends
                    // SessionConfig under params.config; default off).
                    diar_on = params
                        .get("config")
                        .and_then(|c| c.get("diarization"))
                        .and_then(Value::as_str)
                        .map(|m| m == "streaming")
                        .unwrap_or(false);
                    cursor = ScriptCursor {
                        last_step: 0,
                        round: 0,
                        rounds_remaining: args.repeat,
                        seq: 0,
                        delivery: 0,
                    };
                    let _ = emit(
                        &mut out,
                        &response(id, json!({"sessionId": SESSION_ID, "accepted": true})),
                    );
                }
            }
            (Some(id), "session.snapshot") => {
                let _ = emit(
                    &mut out,
                    &response(
                        id,
                        json!({
                            "sessionId": SESSION_ID,
                            "generation": 1,
                            "state": if session_running { "running" } else { "idle" },
                            "configuration": null,
                            "sources": [],
                            "micActive": false,
                            "diarizationActive": diar_on,
                            "diarizationDegraded": false,
                            "gapCount": 1,
                            "droppedFramesTotal": 12,
                            "lastSequence": cursor.seq,
                            "startedAt": BASE_WALL,
                            "incomplete": false,
                            "deliveryBaseline": cursor.delivery,
                            "segments": retained.segments(),
                            "truncated": false,
                            "truncatedBeforeNs": null,
                            "warnings": [],
                            "storage": null
                        }),
                    ),
                );
            }
            (Some(id), "session.stop") => {
                if !session_running {
                    let _ = emit(
                        &mut out,
                        &error_response(
                            id,
                            -32003,
                            "no active session",
                            json!({"code": "invalidState", "recoverable": true, "userAction": "start a session first", "details": null}),
                        ),
                    );
                } else {
                    let _ = emit(
                        &mut out,
                        &response(id, json!({"sessionId": SESSION_ID, "accepted": true})),
                    );
                    let _ = emit(
                        &mut out,
                        &session_event(
                            1,
                            next_seq(&mut cursor),
                            "state.changed",
                            json!({"state": "stopping", "reason": "stopRequested"}),
                        ),
                    );
                    let _ = emit(
                        &mut out,
                        &session_event(
                            1,
                            next_seq(&mut cursor),
                            "session.ended",
                            json!({
                                "reason": "consumerStop",
                                "durationNs": start.elapsed().as_nanos() as i64,
                                "finalSegmentCount": 4,
                                "gapCount": 1,
                                "incomplete": false,
                                "detail": null
                            }),
                        ),
                    );
                    session_running = false;
                    diar_on = false;
                }
            }
            (Some(id), "session.export") => {
                let _ = emit(
                    &mut out,
                    &error_response(
                        id,
                        -32006,
                        "mock worker does not implement session.export",
                        json!({"code": "unsupportedCapability", "recoverable": true, "userAction": "use the real worker for export", "details": null}),
                    ),
                );
            }
            (Some(id), "worker.shutdown") => {
                let _ = emit(&mut out, &response(id, json!({"accepted": true})));
                shutdown = true;
            }
            (Some(id), _) => {
                let _ = emit(
                    &mut out,
                    &error_response(
                        id,
                        -32601,
                        &format!("method not found: {method}"),
                        json!({"code": "internal", "recoverable": false, "userAction": null, "details": null}),
                    ),
                );
            }
            (None, "__parse_error__") => {
                let _ = emit(
                    &mut out,
                    &null_id_response(
                        -32700,
                        "parse error",
                        json!({"code": "internal", "recoverable": false, "userAction": null, "details": null}),
                    ),
                );
            }
            (None, _) => {}
        }

        if shutdown {
            break;
        }

        if session_running {
            run_script(&args, &start, &mut cursor, diar_on, &mut retained, &mut out);
            emit_telemetry(
                &args,
                &start,
                &mut rng,
                &mut last_audio_ms,
                &mut last_metrics_ms,
                diar_on,
                &mut out,
            );
        }
    }

    drop(req_rx);
    // Do not join the reader thread: it blocks on stdin EOF, and the shutdown
    // contract is to exit promptly on worker.shutdown. The thread dies with
    // the process.
    std::process::ExitCode::SUCCESS
}

fn next_seq(cursor: &mut ScriptCursor) -> i64 {
    cursor.seq += 1;
    cursor.delivery += 1;
    cursor.seq
}

fn pacing(args: &MockArgs, target_ms: u128, start: &Instant) -> bool {
    if args.speed == 0.0 {
        return true;
    }
    let elapsed_ms = start.elapsed().as_millis() as f64 * args.speed;
    elapsed_ms >= target_ms as f64
}

/// Replay state for the scripted lifecycle: position in SCRIPT, the current
/// repeat round, and how many extra rounds remain.
struct ScriptCursor {
    last_step: usize,
    round: u64,
    rounds_remaining: u64,
    seq: i64,
    delivery: i64,
}

/// Worker's retained-segment view so session.snapshot honestly returns the
/// live tail (SPEC 4.4) instead of a lying empty list. Bounded like a Core
/// retention cap: the most recent 64 segments survive.
#[derive(Default)]
struct RetainedSegments {
    map: std::collections::HashMap<String, Value>,
    order: std::collections::VecDeque<String>,
}

impl RetainedSegments {
    fn track(&mut self, frame: &Value) {
        match frame["params"]["event"]["type"].as_str() {
            Some("segment.upsert") => {
                let payload = frame["params"]["event"]["payload"].clone();
                if let Some(id) = payload.get("id").and_then(Value::as_str) {
                    let id = id.to_string();
                    if self.map.insert(id.clone(), payload).is_none() {
                        self.order.push_back(id);
                    }
                    if self.order.len() > 64 {
                        if let Some(old) = self.order.pop_front() {
                            self.map.remove(&old);
                        }
                    }
                }
            }
            Some("segment.remove") => {
                if let Some(id) = frame["params"]["event"]["payload"]["id"].as_str() {
                    let id = id.to_string();
                    self.map.remove(&id);
                    self.order.retain(|k| k != &id);
                }
            }
            _ => {}
        }
    }

    fn segments(&self) -> Vec<Value> {
        self.map.values().cloned().collect()
    }
}

fn run_script(
    args: &MockArgs,
    start: &Instant,
    cursor: &mut ScriptCursor,
    diar_on: bool,
    retained: &mut RetainedSegments,
    out: &mut impl Write,
) {
    if cursor.last_step >= SCRIPT.len() {
        if cursor.rounds_remaining == 0 {
            return;
        }
        cursor.rounds_remaining -= 1;
        cursor.round += 1;
        cursor.last_step = 0;
    }
    let round_offset_ns = (cursor.round as i64) * 10_000_000_000i64;
    // Capture the round up front: seg_id must not borrow cursor, which
    // next_seq(&mut cursor) advances inside the loop.
    let seg_round = cursor.round;
    let seg_id = |n: u64| -> String {
        if seg_round == 0 {
            format!("seg-{n}")
        } else {
            format!("seg-{}-{n}", seg_round)
        }
    };
    while cursor.last_step < SCRIPT.len() {
        let (at_ms, step) = SCRIPT[cursor.last_step];
        if !pacing(args, at_ms as u128 + 10_000 * (cursor.round as u128), start) {
            break;
        }
        let seq = next_seq(cursor);
        let frame = match step {
            ScriptStep::Started => session_event(
                1,
                seq,
                "session.started",
                json!({
                    "actualSources": [
                        {"kind": "outputProcess", "id": "mock-app-1", "displayName": "Mock Meeting App (SIMULATED)", "bundleID": "com.example.mock-meeting", "pid": 4242}
                    ],
                    "startWallTime": BASE_WALL,
                    "configuration": {
                        "localeIdentifier": "ja-JP",
                        "remote": {"kind": "bundleID", "bundleID": "com.example.mock-meeting"},
                        "microphoneDeviceUID": null,
                        "diarization": if diar_on { "streaming" } else { "off" },
                        "storage": {"enabled": true}
                    }
                }),
            ),
            ScriptStep::Running => session_event(1, seq, "state.changed", json!({"state": "running", "reason": "startRequested"})),
            ScriptStep::S1Partial => session_event(1, seq, "segment.upsert", segment(&seg_id(1), 1, 1_000_000_000 + round_offset_ns, 2_000_000_000 + round_offset_ns, "おはようございます、", "S1", false)),
            ScriptStep::S1Final => session_event(1, seq, "segment.upsert", segment(&seg_id(1), 2, 1_000_000_000 + round_offset_ns, 2_000_000_000 + round_offset_ns, "おはようございます。会議を始めます。", "S1", true)),
            ScriptStep::S2Partial => session_event(1, seq, "segment.upsert", segment(&seg_id(2), 1, 3_000_000_000 + round_offset_ns, 4_000_000_000 + round_offset_ns, "それでは、", "S2", false)),
            ScriptStep::S2Final => session_event(1, seq, "segment.upsert", segment(&seg_id(2), 2, 3_000_000_000 + round_offset_ns, 4_000_000_000 + round_offset_ns, "それでは、議題に入りましょう。", "S2", true)),
            ScriptStep::S1Long => session_event(1, seq, "segment.upsert", segment(&seg_id(3), 1, 5_000_000_000 + round_offset_ns, 6_000_000_000 + round_offset_ns, "本日の議題は三つあります。まず予算について、次にスケジュール、最後に人事の件についてです。", "S1", false)),
            ScriptStep::S1LongFinal => session_event(1, seq, "segment.upsert", segment(&seg_id(3), 2, 5_000_000_000 + round_offset_ns, 6_000_000_000 + round_offset_ns, "本日の議題は三つあります。まず予算について、次にスケジュール、最後に人事の件についてです。", "S1", true)),
            ScriptStep::Gap => session_event(1, seq, "audio.gap", json!({
                "source": "remote",
                "streamID": STREAM_ID,
                "epoch": 0,
                "range": {"startNs": 7_000_000_000i64 + round_offset_ns, "endNs": 7_800_000_000i64 + round_offset_ns},
                "reason": "mock-gap",
                "droppedFrames": 12
            })),
            ScriptStep::S2Partial2 => session_event(1, seq, "segment.upsert", segment(&seg_id(4), 1, 8_000_000_000 + round_offset_ns, 9_000_000_000 + round_offset_ns, "これは削除されるセグメントです。", "S2", false)),
            ScriptStep::S2Removed => session_event(1, seq, "segment.remove", json!({"id": seg_id(4), "revision": 2, "source": "remote"})),
            ScriptStep::S1After => session_event(1, seq, "segment.upsert", segment(&seg_id(5), 1, 9_000_000_000 + round_offset_ns, 10_000_000_000 + round_offset_ns, "ご清聴ありがとうございました。", "S1", true)),
        };
        // With diarization off the script's S1/S2 attribution is suppressed:
        // segments stream as unattributed (unknown, no ids) so the UI stays
        // source-badge only, mirroring what Core reports in that mode.
        let mut frame = frame;
        if !diar_on {
            if let Some(speaker) = frame
                .get_mut("params")
                .and_then(|p| p.get_mut("event"))
                .and_then(|e| e.get_mut("payload"))
                .and_then(|p| p.get_mut("speaker"))
            {
                *speaker = json!({
                    "kind": "unknown",
                    "speakerIDs": [],
                    "confidence": null,
                    "displayName": null
                });
            }
        }
        retained.track(&frame);
        if emit(out, &frame).is_err() {
            break;
        }
        cursor.last_step += 1;
    }
}

fn emit_telemetry(
    args: &MockArgs,
    start: &Instant,
    rng: &mut Rng,
    last_audio_ms: &mut u128,
    last_metrics_ms: &mut u128,
    diar_on: bool,
    out: &mut impl Write,
) {
    let now_ms = start.elapsed().as_millis();
    let audio_due = args.speed == 0.0 || now_ms.saturating_sub(*last_audio_ms) >= 50;
    if audio_due {
        *last_audio_ms = now_ms;
        let t = now_ms as f64 / 1000.0;
        let jitter = (rng.unit() - 0.5) * 2.0;
        let rms = -30.0 + 12.0 * (t * 3.0).sin() + jitter;
        let peak = rms + 8.0 + jitter.abs();
        let at_ns = (now_ms * 1_000_000) as i64;
        let frame = notification(
            "telemetry.audio",
            json!({
                "sessionId": SESSION_ID,
                "streamId": STREAM_ID,
                "source": "remote",
                "atNs": at_ns,
                "rmsDbfs": rms,
                "peakDbfs": peak
            }),
        );
        let _ = emit(out, &frame);
        let spectrum = spectrum_bins(t);
        let frame = notification(
            "telemetry.spectrum",
            json!({
                "sessionId": SESSION_ID,
                "streamId": STREAM_ID,
                "source": "remote",
                "atNs": at_ns,
                "bins": spectrum
            }),
        );
        let _ = emit(out, &frame);
    }
    let metrics_due = args.speed == 0.0 || now_ms.saturating_sub(*last_metrics_ms) >= 1000;
    if metrics_due {
        *last_metrics_ms = now_ms;
        let frame = notification(
            "telemetry.metrics",
            json!({
                "sessionId": SESSION_ID,
                "cpuPercent": 12.3,
                "rssBytes": 48_000_000i64,
                "asrLagMs": 800.0,
                "gapCount": 1,
                "diarizationState": if diar_on { "active" } else { "off" },
                "queueHighWater": 3
            }),
        );
        let _ = emit(out, &frame);
    }
}

/// Synthetic 64-bin spectrum: a moving speech-like bump plus harmonic
/// ripples, normalized to 0..1.
fn spectrum_bins(t: f64) -> Vec<f64> {
    let center = 8.0 + 6.0 * (t * 0.9).sin();
    let width = 5.0 + 2.0 * (t * 1.7).cos().abs();
    (0..64)
        .map(|i| {
            let x = i as f64;
            let bump = (-(x - center).powi(2) / (2.0 * width * width)).exp();
            let ripple = 0.08 * (x * 0.9 + t * 6.0).sin().abs();
            (bump + ripple).clamp(0.0, 1.0)
        })
        .collect()
}
