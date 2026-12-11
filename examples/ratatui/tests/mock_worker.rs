use serde_json::{json, Value};
use std::time::Duration;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::process::{Child, ChildStdin, Command};
use tokio::time::timeout;

const READ_TIMEOUT: Duration = Duration::from_secs(10);

struct MockSession {
    child: Child,
    stdin: ChildStdin,
    stdout: tokio::io::Lines<BufReader<tokio::process::ChildStdout>>,
}

impl Drop for MockSession {
    fn drop(&mut self) {
        let _ = self.child.start_kill();
    }
}

impl MockSession {
    async fn start(speed: &str) -> Self {
        let mut child = Command::new(env!("CARGO_BIN_EXE_tsumugi-mock-worker"))
            .args(["--speed", speed])
            .stdin(std::process::Stdio::piped())
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::piped())
            .spawn()
            .expect("spawn mock worker");
        let stdin = child.stdin.take().unwrap();
        let stdout = BufReader::new(child.stdout.take().unwrap()).lines();
        MockSession {
            child,
            stdin,
            stdout,
        }
    }

    async fn send(&mut self, frame: &Value) {
        let mut line = serde_json::to_string(frame).unwrap();
        line.push('\n');
        self.stdin.write_all(line.as_bytes()).await.unwrap();
        self.stdin.flush().await.unwrap();
    }

    async fn read(&mut self) -> Value {
        let line = timeout(READ_TIMEOUT, self.stdout.next_line())
            .await
            .expect("read timed out")
            .expect("io error")
            .expect("worker stdout EOF");
        serde_json::from_str(line.trim()).expect("frame is valid json")
    }

    async fn read_until_response(&mut self) -> Value {
        loop {
            let frame = self.read().await;
            if frame.get("id").is_some() {
                return frame;
            }
        }
    }

    async fn drain_and_wait_exit(&mut self) -> std::process::ExitStatus {
        let mut tail = String::new();
        loop {
            match timeout(Duration::from_secs(2), self.stdout.next_line()).await {
                Ok(Ok(Some(line))) => tail.push_str(&line),
                Ok(Ok(None)) | Ok(Err(_)) => break,
                Err(_) => break,
            }
        }
        assert!(
            tail.trim().is_empty(),
            "no trailing frames after shutdown ack, got: {tail}"
        );
        self.child.wait().await.expect("wait child")
    }
}

fn request(id: &str, method: &str, params: Value) -> Value {
    json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params})
}

#[tokio::test]
async fn mock_worker_full_lifecycle_and_clean_exit() {
    let mut s = MockSession::start("0").await;

    s.send(&request(
        "1",
        "initialize",
        json!({"protocolVersion": 1, "client": {"name": "test"}}),
    ))
    .await;
    let init = s.read_until_response().await;
    assert_eq!(init["id"], "1");
    assert_eq!(init["result"]["protocolVersion"], 1);
    assert_eq!(init["result"]["mock"], true);
    assert!(init["result"]["capabilities"]["audioLevels"]
        .as_bool()
        .unwrap());

    s.send(&request("2", "sources.list", json!({}))).await;
    let sources = s.read_until_response().await;
    assert_eq!(sources["id"], "2");
    let list = sources["result"]["sources"].as_array().unwrap();
    assert!(!list.is_empty());
    assert!(list[0]["displayName"]
        .as_str()
        .unwrap()
        .contains("SIMULATED"));

    s.send(&request(
        "3",
        "session.start",
        json!({"config": {"localeIdentifier": "ja-JP", "remote": {"kind": "bundleID", "bundleID": "com.example.mock-meeting"}, "diarization": "streaming", "storage": {"enabled": true}}}),
    ))
    .await;
    let started_resp = s.read_until_response().await;
    assert_eq!(started_resp["id"], "3");
    assert_eq!(started_resp["result"]["accepted"], true);
    let session_id = started_resp["result"]["sessionId"]
        .as_str()
        .unwrap()
        .to_string();

    let mut saw_started = false;
    let mut saw_running = false;
    let mut saw_gap = false;
    let mut saw_remove = false;
    let mut upserts = 0usize;
    let mut last_delivery = 0i64;
    let mut partials: Vec<(String, i64)> = Vec::new();

    loop {
        let frame = s.read().await;
        if frame.get("id").is_some() {
            break;
        }
        if frame["method"] != "session.event" {
            continue;
        }
        let env = &frame["params"];
        let ds = env["deliverySequence"].as_i64().unwrap();
        assert_eq!(env["generation"].as_i64(), Some(1));
        assert!(
            ds > last_delivery,
            "deliverySequence must strictly increase"
        );
        last_delivery = ds;
        match env["event"]["type"].as_str().unwrap() {
            "session.started" => saw_started = true,
            "state.changed" if env["event"]["payload"]["state"] == "running" => saw_running = true,
            "segment.upsert" => {
                upserts += 1;
                let id = env["event"]["payload"]["id"].as_str().unwrap().to_string();
                let rev = env["event"]["payload"]["revision"].as_i64().unwrap();
                partials.push((id, rev));
            }
            "audio.gap" => saw_gap = true,
            "segment.remove" => saw_remove = true,
            _ => {}
        }
        if saw_started && saw_running && saw_gap && saw_remove && upserts >= 7 {
            break;
        }
    }
    assert!(saw_started && saw_running && saw_gap && saw_remove);
    assert!(upserts >= 7);
    assert!(
        partials.iter().any(|(id, r)| id == "seg-1" && *r == 1)
            && partials.iter().any(|(id, r)| id == "seg-1" && *r == 2),
        "partial must be followed by higher revision of same id: {partials:?}"
    );

    s.send(&request(
        "4",
        "session.stop",
        json!({"sessionId": session_id}),
    ))
    .await;
    let stop_resp = s.read_until_response().await;
    assert_eq!(stop_resp["id"], "4");
    assert_eq!(stop_resp["result"]["accepted"], true);

    let mut saw_stopping = false;
    loop {
        let frame = s.read().await;
        if frame.get("id").is_some() {
            panic!("unexpected response before session.ended");
        }
        if frame["method"] != "session.event" {
            continue;
        }
        let t = frame["params"]["event"]["type"].as_str().unwrap();
        if t == "state.changed" {
            assert_eq!(frame["params"]["event"]["payload"]["state"], "stopping");
            saw_stopping = true;
        }
        if t == "session.ended" {
            assert_eq!(
                frame["params"]["event"]["payload"]["reason"],
                "consumerStop"
            );
            break;
        }
    }
    assert!(saw_stopping);

    s.send(&request(
        "5",
        "session.export",
        json!({"sessionId": session_id, "format": "md"}),
    ))
    .await;
    let export = s.read_until_response().await;
    assert_eq!(export["id"], "5");
    assert_eq!(export["error"]["data"]["code"], "unsupportedCapability");

    s.send(&request("6", "worker.shutdown", json!({}))).await;
    let shutdown = s.read_until_response().await;
    assert_eq!(shutdown["id"], "6");
    assert_eq!(shutdown["result"]["accepted"], true);

    let status = s.drain_and_wait_exit().await;
    assert!(status.success(), "worker must exit cleanly, got {status}");
}

#[tokio::test]
async fn telemetry_present_with_20hz_audio_and_1hz_metrics() {
    let mut s = MockSession::start("0").await;
    s.send(&request("1", "session.start", json!({"config": {"localeIdentifier": "ja-JP", "remote": {"kind": "bundleID", "bundleID": "x"}, "diarization": "off", "storage": {"enabled": false}}}))).await;
    let _ = s.read_until_response().await;
    let mut audio = 0;
    let mut metrics = 0;
    let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
    while tokio::time::Instant::now() < deadline && (audio < 5 || metrics < 1) {
        let frame = timeout(Duration::from_secs(2), s.read())
            .await
            .expect("telemetry timed out");
        match frame["method"].as_str().unwrap() {
            "telemetry.audio" => {
                assert!(frame["params"]["atNs"].as_i64().is_some());
                assert!(frame["params"]["rmsDbfs"].as_f64().is_some());
                audio += 1;
            }
            "telemetry.metrics" => {
                assert!(
                    frame["params"]["sessionID"].as_str().is_some()
                        || frame["params"]["sessionId"].as_str().is_some()
                );
                metrics += 1;
            }
            _ => {}
        }
    }
    s.send(&request("9", "worker.shutdown", json!({}))).await;
    let _ = s.read_until_response().await;
    let status = s.drain_and_wait_exit().await;
    assert!(status.success());
    assert!(
        audio >= 5,
        "expected several audio samples at 20 Hz, got {audio}"
    );
    assert!(metrics >= 1, "expected at least one metrics sample");
}

#[tokio::test]
async fn mock_worker_rejects_unknown_method_and_bad_state() {
    let mut s = MockSession::start("0").await;

    s.send(&request("1", "nosuch.method", json!({}))).await;
    let resp = s.read_until_response().await;
    assert_eq!(resp["error"]["code"], -32601);

    s.send(&request("2", "session.stop", json!({"sessionId": "x"})))
        .await;
    let resp = s.read_until_response().await;
    assert_eq!(resp["error"]["code"], -32003);

    s.send(&request("3", "worker.shutdown", json!({}))).await;
    let resp = s.read_until_response().await;
    assert_eq!(resp["result"]["accepted"], true);
    let status = s.drain_and_wait_exit().await;
    assert!(status.success());
}

#[tokio::test]
async fn mock_worker_is_deterministic_with_same_seed() {
    let run_once = || async {
        let mut s = MockSession::start("0").await;
        s.send(&request(
            "1",
            "initialize",
            json!({"protocolVersion": 1, "client": {"name": "t"}}),
        ))
        .await;
        let a = s.read_until_response().await;
        s.send(&request("9", "worker.shutdown", json!({}))).await;
        let _ = s.read_until_response().await;
        let status = s.drain_and_wait_exit().await;
        assert!(status.success());
        a.to_string()
    };
    let a = run_once().await;
    let b = run_once().await;
    assert_eq!(a, b, "same seed must produce byte-identical handshake");
}
