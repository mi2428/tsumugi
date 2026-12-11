//! Main loop per SPEC_TUI 8: input, events, telemetry watch, render tick, signals.

use std::io;
use std::process::ExitCode;
use std::sync::Arc;
use std::time::Duration;

use crossterm::event::{Event as CEvent, EventStream};
use crossterm::tty::IsTty;
use futures_util::StreamExt;
use shiina::app::{AppState, SessionPhase, UiEvent};
use shiina::cli::{discover_worker, parse, CliOptions, SourceKind};
use shiina::config::{self, Config};
use shiina::rpc::client::{ClientError, ClientEvent, HANDSHAKE_TIMEOUT, QUERY_TIMEOUT};
use shiina::rpc::dto::{
    CaptureSelection, ClientInfo, InitializeParams, SessionConfig, StorageConfig,
};
use shiina::terminal::TuiGuard;
use shiina::theme::Theme;
use shiina::ui::keys;
use shiina::worker::{drain_stderr, spawn_worker, terminate_worker, StderrCapture};

const RENDER_DRAIN_BUDGET_MS: u64 = 4;
const RENDER_DRAIN_MAX_EVENTS: usize = 64;
const SHUTDOWN_RPC_TIMEOUT: Duration = Duration::from_secs(5);
const ENDED_WAIT: Duration = Duration::from_secs(3);

fn main() -> ExitCode {
    let args: Vec<std::ffi::OsString> = std::env::args_os().collect();
    let opts = match parse(args) {
        Ok(o) => o,
        Err(e) => {
            eprintln!("shiina: {e}");
            return ExitCode::from(2);
        }
    };
    if !io::stdin().is_tty() {
        eprintln!(
            "shiina: stdin is not a TTY; the TUI requires an interactive terminal and never enters raw mode on a pipe (exit 2)"
        );
        return ExitCode::from(2);
    }
    match run(opts) {
        Ok(()) => ExitCode::SUCCESS,
        Err(code) => code,
    }
}

fn run(opts: CliOptions) -> Result<(), ExitCode> {
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .map_err(|e| {
            eprintln!("shiina: failed to start tokio runtime: {e}");
            ExitCode::from(1)
        })?;
    runtime.block_on(async_run(opts))
}

fn resolve_theme(opts: &CliOptions) -> Result<Theme, String> {
    let config: Config = config::load()?;
    let env = std::env::var("SHIINA_THEME").ok();
    shiina::theme::resolve(opts.theme, env.as_deref(), config.theme)
}

fn resolve_argv(opts: &CliOptions) -> Result<Vec<String>, String> {
    let exe_dir = std::env::current_exe()
        .ok()
        .and_then(|p| p.parent().map(|d| d.to_path_buf()));
    let cwd = std::env::current_dir().ok();
    let env = std::env::var("TSUMUGI_WORKER").ok();
    let path_var = std::env::var("PATH").ok();
    match discover_worker(
        opts.worker_path.as_deref(),
        env.as_deref(),
        exe_dir.as_deref(),
        cwd.as_deref(),
        path_var.as_deref(),
    ) {
        Some((path, _source)) => Ok(vec![path]),
        None => Err(
            "no worker found; pass --worker PATH or set TSUMUGI_WORKER (searched \
             sibling tsumugi-worker, .build/release/, PATH)"
                .to_string(),
        ),
    }
}

fn build_config(opts: &CliOptions) -> SessionConfig {
    let remote = match &opts.source {
        Some(SourceKind::Bundle(b)) => CaptureSelection::BundleId {
            bundle_id: b.clone(),
        },
        Some(SourceKind::System) => CaptureSelection::SystemWide,
        Some(SourceKind::InputDevice(uid)) => CaptureSelection::InputDevice { uid: uid.clone() },
        Some(SourceKind::File(path)) => CaptureSelection::File {
            path: path.clone(),
            pace: opts.pace.as_str().to_string(),
        },
        None => CaptureSelection::SystemWide,
    };
    SessionConfig {
        locale_identifier: opts.locale.clone(),
        remote,
        microphone_device_uid: opts.mic.clone().filter(|m| m != "default"),
        diarization: opts.diarization.clone(),
        require_diarization: None,
        storage: StorageConfig {
            enabled: !opts.no_save,
        },
    }
}

async fn async_run(opts: CliOptions) -> Result<(), ExitCode> {
    let theme = match resolve_theme(&opts) {
        Ok(t) => t,
        Err(e) => {
            eprintln!("shiina: {e}");
            return Err(ExitCode::from(2));
        }
    };
    let argv = match resolve_argv(&opts) {
        Ok(a) => a,
        Err(e) => {
            eprintln!("shiina: {e}");
            return Err(ExitCode::from(1));
        }
    };
    let mut worker = match spawn_worker(&argv).await {
        Ok(w) => w,
        Err(e) => {
            eprintln!("shiina: failed to spawn worker {}: {e}", argv[0]);
            return Err(ExitCode::from(1));
        }
    };
    let stderr_capture = Arc::new(StderrCapture::default());
    tokio::spawn(drain_stderr(worker.stderr, stderr_capture.clone()));

    let (client, mut events_rx, mut telemetry_rx, _reader_handle) =
        shiina::rpc::client::RpcClient::spawn(worker.stdout, worker.stdin);

    let mut app = AppState::new(opts.locale.clone(), opts.reduced_motion, opts.fps, theme);
    app.speakers_enabled = opts.diarization == "streaming";
    app.conn = shiina::app::ConnState::Handshaking;

    let init_params = serde_json::to_value(InitializeParams {
        protocol_version: shiina::rpc::dto::PROTOCOL_VERSION,
        client: ClientInfo {
            name: "shiina".to_string(),
            version: Some(env!("CARGO_PKG_VERSION").to_string()),
        },
    })
    .unwrap_or_default();

    let handshake = client
        .request("initialize", init_params, HANDSHAKE_TIMEOUT)
        .await;
    match handshake {
        Ok(result) => match serde_json::from_value::<shiina::rpc::dto::InitializeResult>(result) {
            Ok(init) => {
                if init.protocol_version != shiina::rpc::dto::PROTOCOL_VERSION {
                    let _ = client
                        .request(
                            "worker.shutdown",
                            serde_json::json!({}),
                            SHUTDOWN_RPC_TIMEOUT,
                        )
                        .await;
                    eprintln!(
                        "shiina: worker protocol v{} unsupported (want v1)",
                        init.protocol_version
                    );
                    drop(client);
                    terminate_worker(&mut worker.child).await;
                    return Err(ExitCode::from(1));
                }
                app.reduce(UiEvent::HandshakeOk {
                    mock: init.mock,
                    caps: init.capabilities,
                });
            }
            Err(e) => {
                app.reduce(UiEvent::HandshakeFailed(format!(
                    "undecodable initializeResult: {e}"
                )));
            }
        },
        Err(e) => {
            app.reduce(UiEvent::HandshakeFailed(e.to_string()));
        }
    }

    let (sources_tx, mut sources_rx) = tokio::sync::mpsc::unbounded_channel();
    {
        let client = client.clone();
        tokio::spawn(async move {
            let result = client
                .request("sources.list", serde_json::json!({}), QUERY_TIMEOUT)
                .await;
            let _ = sources_tx.send(result);
        });
    }

    let mut tui = match TuiGuard::new() {
        Ok(g) => g,
        Err(e) => {
            eprintln!("shiina: terminal init failed: {e}");
            let _ = client
                .request(
                    "worker.shutdown",
                    serde_json::json!({}),
                    SHUTDOWN_RPC_TIMEOUT,
                )
                .await;
            drop(client);
            terminate_worker(&mut worker.child).await;
            return Err(ExitCode::from(1));
        }
    };

    let mut events = EventStream::new();
    let mut tick = tokio::time::interval(Duration::from_millis((1000 / opts.fps.max(1)) as u64));
    tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
    let (ui_tx, mut ui_rx) = tokio::sync::mpsc::channel::<UiEvent>(32);

    // Signals are forwarded as UiEvent::Key(Quit) through ui_tx so the main
    // select loop owns the single shutdown path; a dedicated task survives
    // even when the EventStream side is busy (fixes missed SIGINT stalls).
    {
        let tx = ui_tx.clone();
        tokio::spawn(async move {
            let _ = tokio::signal::ctrl_c().await;
            let _ = tx.send(UiEvent::Key(keys::KeyAction::Quit)).await;
        });
    }
    {
        let tx = ui_tx.clone();
        tokio::spawn(async move {
            let mut sigterm =
                tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())
                    .expect("SIGTERM handler");
            sigterm.recv().await;
            let _ = tx.send(UiEvent::Key(keys::KeyAction::Quit)).await;
        });
    }

    let bench = std::env::var("TSUMUGI_BENCH").is_ok();
    let mut frame_times: Vec<Duration> = Vec::new();
    let snapshot_in_flight = Arc::new(std::sync::atomic::AtomicBool::new(false));
    loop {
        if app.dirty {
            let draw_start = std::time::Instant::now();
            let _ = tui.terminal.draw(|f| shiina::ui::render(f, &mut app));
            if bench {
                frame_times.push(draw_start.elapsed());
            }
            app.dirty = false;
        }
        tokio::select! {
            biased;
            ev = events.next() => {
                match ev {
                    Some(Ok(CEvent::Key(k))) => {
                        let action = keys::map(k);
                        handle_key_action(action, &client, &mut app, &opts, &ui_tx);
                        if action == keys::KeyAction::Quit && app.quit_requested {
                            break;
                        }
                    }
                    Some(Ok(CEvent::Resize(w, h))) => {
                        app.reduce(UiEvent::Resized { width: w, height: h });
                    }
                    Some(Ok(CEvent::Mouse(m))) => {
                        use crossterm::event::MouseButton;
                        use shiina::app::MouseAction;
                        let action = match m.kind {
                            crossterm::event::MouseEventKind::ScrollUp => Some(MouseAction::ScrollUp),
                            crossterm::event::MouseEventKind::ScrollDown => {
                                Some(MouseAction::ScrollDown)
                            }
                            crossterm::event::MouseEventKind::Down(MouseButton::Left) => {
                                Some(MouseAction::Click(m.column, m.row))
                            }
                            _ => None,
                        };
                        if let Some(action) = action {
                            app.reduce(UiEvent::Mouse(action));
                        }
                    }
                    Some(Ok(_)) => {}
                    Some(Err(e)) => eprintln!("shiina: input error: {e}"),
                    None => {}
                }
            }
            ev = events_rx.recv() => {
                match ev {
                    Some(ClientEvent::SessionEvent(env)) => {
                        app.reduce(UiEvent::SessionEvent(env));
                    }
                    Some(ClientEvent::OperationEvent(v)) => {
                        eprintln!("shiina: operation.event: {v}");
                    }
                    Some(ClientEvent::UnknownNotification { method, .. }) => {
                        eprintln!("shiina: unknown notification: {method}");
                    }
                    None => {
                        app.reduce(UiEvent::WorkerExited(-1));
                        break;
                    }
                }
                drain_events(&mut events_rx, &mut app);
            }
            changed = telemetry_rx.changed() => {
                if changed.is_ok() {
                    let slot = telemetry_rx.borrow().clone();
                    app.reduce(UiEvent::TelemetrySlot(slot));
                } else {
                    app.reduce(UiEvent::WorkerExited(-1));
                    break;
                }
            }
            Some(res) = sources_rx.recv() => {
                match res {
                    Ok(value) => {
                        if let Ok(list) =
                            serde_json::from_value::<shiina::rpc::dto::SourcesListResult>(value)
                        {
                            app.reduce(UiEvent::Sources(list.sources));
                        }
                    }
                    Err(e) => eprintln!("shiina: sources.list failed: {e}"),
                }
            }
            ev = ui_rx.recv() => {
                if let Some(ev) = ev {
                    app.reduce(ev);
                }
            }
            _ = tick.tick() => {
                let now = now_seconds();
                app.reduce(UiEvent::Tick(now));
                drain_events(&mut events_rx, &mut app);
            }
        }
        if app.quit_requested {
            break;
        }
        if (app.needs_snapshot || app.needs_resync)
            && !snapshot_in_flight.swap(true, std::sync::atomic::Ordering::Relaxed)
        {
            app.needs_snapshot = false;
            let client = client.clone();
            let tx = ui_tx.clone();
            let in_flight = snapshot_in_flight.clone();
            tokio::spawn(async move {
                let result = client
                    .request("session.snapshot", serde_json::json!({}), QUERY_TIMEOUT)
                    .await;
                if let Ok(value) = result {
                    if let Ok(snap) =
                        serde_json::from_value::<shiina::rpc::dto::SnapshotResult>(value)
                    {
                        tx.send(UiEvent::Snapshot(snap)).await.ok();
                    }
                }
                in_flight.store(false, std::sync::atomic::Ordering::Relaxed);
            });
        }
    }

    let exit_code = shutdown_sequence(&mut worker.child, client, &mut app).await;
    if bench && !frame_times.is_empty() {
        let mut sorted = frame_times.clone();
        sorted.sort();
        let p = |q: f64| sorted[((sorted.len() as f64 - 1.0) * q).round() as usize].as_micros();
        eprintln!(
            "TUI-BENCH frames={} p50={}us p95={}us p99={}us max={}us",
            frame_times.len(),
            p(0.50),
            p(0.95),
            p(0.99),
            sorted.last().unwrap().as_micros()
        );
    }
    exit_code
}

fn now_seconds() -> f64 {
    use std::time::{SystemTime, UNIX_EPOCH};
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs_f64()
}

fn handle_key_action(
    action: keys::KeyAction,
    client: &shiina::rpc::client::RpcClient,
    app: &mut AppState,
    opts: &CliOptions,
    ui_tx: &tokio::sync::mpsc::Sender<UiEvent>,
) {
    use keys::KeyAction as K;
    app.reduce(UiEvent::Key(action));
    match action {
        K::Start => {
            if app.session_id.is_none() && app.phase == shiina::app::SessionPhase::Idle {
                let config = build_config(opts);
                let params = serde_json::json!({"config": config});
                let client = client.clone();
                let tx = ui_tx.clone();
                tokio::spawn(async move {
                    match client
                        .request("session.start", params, SHUTDOWN_RPC_TIMEOUT)
                        .await
                    {
                        Ok(v) => {
                            let session_id = v
                                .get("sessionId")
                                .and_then(serde_json::Value::as_str)
                                .unwrap_or("")
                                .to_string();
                            tx.send(UiEvent::SessionStarted {
                                session_id,
                                config: Some(config),
                                wall: None,
                            })
                            .await
                            .ok();
                        }
                        Err(e) => {
                            eprintln!("shiina: session.start failed: {e}");
                        }
                    }
                });
            }
        }
        K::Stop => {
            if let Some(session_id) = app.session_id.clone() {
                if app.phase == shiina::app::SessionPhase::Running {
                    let client = client.clone();
                    tokio::spawn(async move {
                        let _ = client
                            .request(
                                "session.stop",
                                serde_json::json!({"sessionId": session_id}),
                                SHUTDOWN_RPC_TIMEOUT,
                            )
                            .await;
                    });
                }
            }
        }
        K::Export => {
            if let Some(session_id) = app.session_id.clone() {
                if app.export_result.is_none()
                    && matches!(app.phase, shiina::app::SessionPhase::Finished(_))
                {
                    let client = client.clone();
                    let tx = ui_tx.clone();
                    tokio::spawn(async move {
                        let result = client
                            .request(
                                "session.export",
                                serde_json::json!({"sessionId": session_id, "format": "md"}),
                                QUERY_TIMEOUT,
                            )
                            .await;
                        let view = match result {
                            Ok(v) => shiina::app::ExportResultView {
                                path: v
                                    .get("path")
                                    .and_then(serde_json::Value::as_str)
                                    .map(String::from),
                                error: None,
                                incomplete: v
                                    .get("incomplete")
                                    .and_then(serde_json::Value::as_bool)
                                    .unwrap_or(false),
                            },
                            Err(e) => shiina::app::ExportResultView {
                                path: None,
                                error: Some(e.to_string()),
                                incomplete: false,
                            },
                        };
                        tx.send(UiEvent::Export(view)).await.ok();
                    });
                }
            }
        }
        _ => {}
    }
}

fn drain_events(events_rx: &mut tokio::sync::mpsc::Receiver<ClientEvent>, app: &mut AppState) {
    let start = std::time::Instant::now();
    let mut n = 0;
    while n < RENDER_DRAIN_MAX_EVENTS
        && start.elapsed().as_millis() < RENDER_DRAIN_BUDGET_MS as u128
    {
        match events_rx.try_recv() {
            Ok(ClientEvent::SessionEvent(env)) => app.reduce(UiEvent::SessionEvent(env)),
            Ok(_) => {}
            Err(tokio::sync::mpsc::error::TryRecvError::Empty) => break,
            Err(tokio::sync::mpsc::error::TryRecvError::Disconnected) => break,
        }
        n += 1;
    }
}

async fn shutdown_sequence(
    child: &mut tokio::process::Child,
    client: shiina::rpc::client::RpcClient,
    app: &mut AppState,
) -> Result<(), ExitCode> {
    if let Some(session_id) = app.session_id.clone() {
        if matches!(app.phase, SessionPhase::Running | SessionPhase::Starting) {
            let stop = client
                .request(
                    "session.stop",
                    serde_json::json!({"sessionId": session_id}),
                    SHUTDOWN_RPC_TIMEOUT,
                )
                .await;
            match stop {
                Ok(_) => {
                    let _ = tokio::time::timeout(ENDED_WAIT, wait_for_ended(app)).await;
                }
                Err(ClientError::Timeout | ClientError::Closed | ClientError::Rpc(_)) => {
                    eprintln!("shiina: session.stop failed; terminating worker");
                }
                Err(e) => eprintln!("shiina: session.stop failed: {e}"),
            }
        }
    }
    let _ = client
        .request(
            "worker.shutdown",
            serde_json::json!({}),
            SHUTDOWN_RPC_TIMEOUT,
        )
        .await;
    drop(client);
    let status = terminate_worker(child).await;
    match status {
        Some(s) if s.success() => Ok(()),
        Some(s) => {
            eprintln!("shiina: worker exited with {s}");
            Err(ExitCode::from(1))
        }
        None => {
            eprintln!("shiina: worker did not terminate cleanly");
            Err(ExitCode::from(1))
        }
    }
}

async fn wait_for_ended(app: &mut AppState) {
    loop {
        if matches!(app.phase, SessionPhase::Finished(_)) {
            return;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
}
