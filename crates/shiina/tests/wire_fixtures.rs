use serde_json::Value;
use shiina::rpc::dto::{Incoming, InitializeResult, SnapshotResult};
use shiina::rpc::framing::FrameReader;
use std::io::BufRead;

const FIXTURE_DIR: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/../../protocol/v1/fixtures");

fn fixture_lines(name: &str) -> Vec<String> {
    let path = format!("{FIXTURE_DIR}/{name}");
    let f = std::fs::File::open(&path).unwrap_or_else(|e| panic!("open {path}: {e}"));
    std::io::BufReader::new(f)
        .lines()
        .map(|l| l.unwrap())
        .collect()
}

fn decode(line: &str) -> Value {
    let mut fr = FrameReader::new();
    let mut bytes = line.as_bytes().to_vec();
    bytes.push(b'\n');
    let frames = fr.feed(&bytes).expect("framing");
    assert_eq!(frames.len(), 1);
    assert!(!fr.has_partial());
    serde_json::from_str(&frames[0]).expect("valid json")
}

#[test]
fn lifecycle_fixture_decodes_all_20_frames() {
    let lines = fixture_lines("lifecycle.jsonl");
    assert_eq!(lines.len(), 20);
    for line in &lines {
        let v = decode(line);
        match Incoming::classify(&v) {
            Incoming::Request { id, method, .. } => {
                assert!(!id.is_empty());
                assert!(!method.is_empty());
            }
            Incoming::Response { id, result, error } => {
                assert!(
                    result.is_some() ^ error.is_none() || (result.is_some() && error.is_none())
                );
                let _ = id;
            }
            Incoming::Notification { method, params } => {
                assert!(!method.is_empty());
                assert!(params.is_object());
            }
            Incoming::Malformed(r) => panic!("lifecycle frame malformed: {r}"),
        }
    }
}

#[test]
fn lifecycle_initialize_result_shape() {
    let lines = fixture_lines("lifecycle.jsonl");
    let v = decode(&lines[1]);
    let init: InitializeResult = serde_json::from_value(v["result"].clone()).unwrap();
    assert_eq!(init.protocol_version, 1);
    assert_eq!(init.worker_version, "0.1.0");
    assert_eq!(init.core_schema_version, 1);
    assert!(!init.mock);
    assert_eq!(init.capabilities.locales, vec!["ja-JP", "en-US"]);
    assert!(init.capabilities.diarization);
    assert!(init.capabilities.audio_levels);
    assert!(!init.capabilities.spectrum);
}

#[test]
fn lifecycle_segment_upserts_have_identity_and_revision() {
    let lines = fixture_lines("lifecycle.jsonl");
    let seg1 = decode(&lines[10]);
    let seg2 = decode(&lines[11]);
    let p1 = &seg1["params"]["event"]["payload"];
    let p2 = &seg2["params"]["event"]["payload"];
    assert_eq!(p1["id"].as_str().unwrap(), p2["id"].as_str().unwrap());
    assert_eq!(p1["revision"].as_i64(), Some(1));
    assert_eq!(p2["revision"].as_i64(), Some(2));
    assert_eq!(p1["textFinal"].as_bool(), Some(false));
    assert_eq!(p2["textFinal"].as_bool(), Some(true));
    assert_eq!(p2["speaker"]["speakerIDs"][0].as_str(), Some("S1"));
    let decoded: shiina::rpc::dto::TranscriptSegment =
        serde_json::from_value(p2.clone()).unwrap_or_else(|e| panic!("segment decodes: {e}"));
    assert!(decoded.text_final);
    assert_eq!(decoded.speaker_label(), "Speaker 01");
}

#[test]
fn lifecycle_telemetry_audio_shape() {
    let lines = fixture_lines("lifecycle.jsonl");
    let v = decode(&lines[12]);
    let t: shiina::rpc::dto::TelemetryAudio = serde_json::from_value(v["params"].clone()).unwrap();
    assert_eq!(t.source, shiina::rpc::dto::AudioSourceKind::Remote);
    assert_eq!(t.at_ns, 1_200_000_000);
    assert!((t.rms_dbfs.unwrap() - (-18.4)).abs() < 1e-9);
    assert!((t.peak_dbfs.unwrap() - (-6.2)).abs() < 1e-9);
}

#[test]
fn lifecycle_session_ended_shape() {
    let lines = fixture_lines("lifecycle.jsonl");
    let v = decode(&lines[15]);
    let ended: shiina::rpc::dto::EndedPayload =
        serde_json::from_value(v["params"]["event"]["payload"].clone()).unwrap();
    assert_eq!(ended.reason, "consumerStop");
    assert_eq!(ended.duration_ns, 90_000_000_000);
    assert!(!ended.incomplete);
}

#[test]
fn resync_snapshot_decodes_with_segments() {
    let lines = fixture_lines("resync.jsonl");
    assert_eq!(lines.len(), 3);
    let snap_v = decode(&lines[1]);
    let snap: SnapshotResult = serde_json::from_value(snap_v["result"].clone()).unwrap();
    assert_eq!(snap.generation, 2);
    assert_eq!(snap.delivery_baseline, 0);
    assert_eq!(snap.segments.len(), 1);
    assert_eq!(snap.segments[0].speaker.speaker_ids, vec!["S1"]);
    assert_eq!(snap.gap_count, Some(1));
    assert_eq!(snap.dropped_frames_total, Some(96));

    let ev = decode(&lines[2]);
    let env: shiina::rpc::dto::SessionEventEnvelope =
        serde_json::from_value(ev["params"].clone()).unwrap();
    assert_eq!(env.generation, 2);
    assert_eq!(env.delivery_sequence, 1);
    let seg = env.event.as_segment_upsert().expect("segment.upsert");
    assert_eq!(seg.speaker.speaker_ids, vec!["S2"]);
}

#[test]
fn errors_fixture_shapes() {
    let lines = fixture_lines("errors.jsonl");
    assert_eq!(lines.len(), 8);
    let expected: [(i64, &str); 4] = [
        (-32601, "method not found"),
        (-32602, "unsupported locale fr-FR"),
        (-32002, "a session is already active"),
        (-32001, "incompatible protocol version 99"),
    ];
    for (i, (code, msg_prefix)) in expected.iter().enumerate() {
        let v = decode(&lines[i * 2 + 1]);
        let resp = match Incoming::classify(&v) {
            Incoming::Response { id, result, error } => {
                assert!(result.is_none());
                let e = error.expect("error object");
                assert_eq!(e.code, *code);
                assert!(e.message.starts_with(msg_prefix), "line {i}: {}", e.message);
                let data = e.data.as_ref().expect("error data");
                assert!(!data.code.is_empty());
                assert_eq!(id, format!("{}", 20 + i as i64));
                (id, e)
            }
            other => panic!("expected response, got {other:?}"),
        };
        let _ = resp;
    }
    for i in 0..4 {
        let v = decode(&lines[i * 2]);
        assert!(matches!(Incoming::classify(&v), Incoming::Request { .. }));
    }
}

#[test]
fn encode_initialize_result_semantically_matches_fixture() {
    let lines = fixture_lines("lifecycle.jsonl");
    let fixture: Value = decode(&lines[1])["result"].clone();
    let init = InitializeResult {
        protocol_version: 1,
        worker_version: "0.1.0".to_string(),
        core_schema_version: 1,
        mock: false,
        capabilities: shiina::rpc::dto::Capabilities {
            locales: vec!["ja-JP".to_string(), "en-US".to_string()],
            diarization: true,
            microphone: true,
            audio_levels: true,
            spectrum: false,
            extra: Value::Null,
        },
    };
    let encoded = serde_json::to_value(&init).unwrap();
    let a = serde_json::to_string(&encoded).unwrap();
    let b = serde_json::to_string(&fixture).unwrap();
    let av: Value = serde_json::from_str(&a).unwrap();
    let bv: Value = serde_json::from_str(&b).unwrap();
    assert_eq!(
        av, bv,
        "encoded DTO must serialize semantically identical to fixture"
    );
}

#[test]
fn encode_worker_shutdown_response_matches_fixture() {
    let lines = fixture_lines("lifecycle.jsonl");
    let fixture: Value = decode(&lines[19])["result"].clone();
    let encoded = serde_json::json!({"accepted": true});
    assert_eq!(encoded, fixture);
}

#[test]
fn spectrum_fixture_decodes_optional_telemetry() {
    let lines = fixture_lines("spectrum.jsonl");
    assert_eq!(lines.len(), 2);

    let v = decode(&lines[0]);
    assert_eq!(v["method"], "telemetry.spectrum");
    let t: shiina::rpc::dto::SpectrumTelemetry =
        serde_json::from_value(v["params"].clone()).unwrap();
    assert_eq!(t.session_id, "sess-spectrum-1");
    assert_eq!(t.source, shiina::rpc::dto::AudioSourceKind::Microphone);
    assert_eq!(t.bins.len(), 64);
    assert!(t.bins.iter().all(|b| (0.0..=1.0).contains(b)));

    let v2 = decode(&lines[1]);
    let t2: shiina::rpc::dto::SpectrumTelemetry =
        serde_json::from_value(v2["params"].clone()).unwrap();
    assert_eq!(t2.source, shiina::rpc::dto::AudioSourceKind::Remote);
    assert_eq!(t2.bins.len(), 32);
    assert!(t2.bins.iter().all(|b| (0.0..=1.0).contains(b)));
}
