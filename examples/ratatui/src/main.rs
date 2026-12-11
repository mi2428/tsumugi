//! Main loop per SPEC_TUI 8: input, events, telemetry watch, render tick, signals.

use std::io;
use std::process::ExitCode;
use std::sync::Arc;
use std::time::Duration;

use crossterm::event::{Event as CEvent, EventStream};
use crossterm::tty::IsTty;
use futures_util::StreamExt;
use tsumugi_tui::app::{AppState, SessionPhase, UiEvent};
use tsumugi_tui::cli::{parse, CliOptions, SourceKind};
use tsumugi_tui::rpc::client::{
    ClientError, ClientEvent, HANDSHAKE_TIMEOUT, QUERY_TIMEOUT,
};
use tsumugi_tui::rpc::dto::{
    CaptureSelection, ClientInfo, InitializeParams, SessionConfig, StorageConfig,
};
use tsumugi_tui::terminal::TuiGuard;
use tsumugi_tui::ui::keys;
use tsumugi_tui::worker::{
    drain_stderr, spawn_worker, terminate_worker, StderrCapture,
};

const RENDER_DRAIN_BUDGET_MS: u64 = 4;
const RENDER_DRAIN_MAX_EVENTS: usize = 64;
const SHUTDOWN_RPC_TIMEOUT: Duration = Duration::from_secs(5);
const ENDED_WAIT: Duration = Duration::from_secs(3);

fn main() -> ExitCode {
    let args: Vec<std::ffi::OsString> = std::env::args_os().collect();
    let opts = match parse(args) {
        Ok(o) => o,
        Err(e) => {
            eprintln!("tsumugi-tui: {e}");
            return ExitCode::from(2);
        }
    };
    if !io::stdin().is_tty() {
        eprintln!(
            "tsumugi-tui: stdin is not a TTY; the TUI requires an interactive terminal and never enters raw mode on a pipe (exit 2)"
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
            eprintln!("tsumugi-tui: failed to start tokio runtime: {e}");
            ExitCode::from(1)
        })?;
    runtime.block_on(async_run(opts))
}

fn resolve_argv(opts: &CliOptions) -> Result<Vec<String>, String> {
    if opts.mock {
        let exe = std::env::current_exe()
            .map_err(|e| format!("cannot resolve current exe: {e}"))?
            .parent()
            .ok_or("no parent dir for current exe")?
            .join("tsumugi-mock-worker");
        if !exe.exists() {
            return Err(format!("mock worker not found at {}", exe.display()));
        }
        let mut argv = vec![exe.to_string_lossy().to_string()];
        argv.push("--seed".to_string());
        argv.push(opts.seed.to_string());
        argv.push("--speed".to_string());
        argv.push(format!("{}", opts.speed));
        return Ok(argv);
    }
    let path = opts
        .worker_path
        .clone()
        .ok_or("either --worker PATH or --mock is required")?;
    Ok(vec![path])
}

fn build_config(opts: &CliOptions) -> SessionConfig {
    let remote = match &opts.source {
        Some(SourceKind::Bundle(b)) => CaptureSelection::BundleId { bundle_id: b.clone() },
        Some(SourceKind::System) => CaptureSelection::SystemWide,
        Some(SourceKind::InputDevice(uid)) => CaptureSelection::InputDevice { uid: uid.clone() },
        Some(SourceKind::File(path)) => CaptureSelection::File {
            path: path.clone(),
            pace: "realtime".to_string(),
        },
        None => CaptureSelection::SystemWide,
    };
    SessionConfig {
        locale_identifier: opts.locale.clone(),
        remote,
        microphone_device_uid: opts.mic.clone().filter(|m| m != "default"),
        diarization: opts.diarization.clone(),
        require_diarization: None,
        storage: StorageConfig { enabled: !opts.no_save },
    }
}

async fn async_run(opts: CliOptions) -> Result<(), ExitCode> {
    let argv = match resolve_argv(&opts) {
        Ok(a) => a,
        Err(e) => {
            eprintln!("tsumugi-tui: {e}");
            return Err(ExitCode::from(1));
        }
    };
    let mut worker = match spawn_worker(&argv).await {
        Ok(w) => w,
        Err(e) => {
            eprintln!("tsumugi-tui: failed to spawn worker: {e}");
            return Err(ExitCode::from(1));
        }
    };
    let stderr_capture = Arc::new(StderrCapture::default());
    tokio::spawn(drain_stderr(worker.stderr, stderr_capture.clone()));

    let (client, mut events_rx, mut telemetry_rx, reader_handle) =
        tsumugi_tui::rpc::client::RpcClient::spawn(worker.stdout, worker.stdin);

    let mut app = AppState::new(
        opts.locale.clone(),
        opts.reduced_motion,
        opts.fps,
    );
    app.conn = tsumugi_tui::app::ConnState::Handshaking;

    let init_params = serde_json::to_value(InitializeParams {
        protocol_version: tsumugi_tui::rpc::dto::PROTOCOL_VERSION,
        client: ClientInfo {
            name: "tsumugi-tui".to_string(),
            version: Some(env!("CARGO_PKG_VERSION").to_string()),
        },
    })
    .unwrap_or_default();

    let handshake = client.request("initialize", init_params, HANDSHAKE_TIMEOUT).await;
    match handshake {
        Ok(result) => match serde_json::from_value::<tsumugi_tui::rpc::dto::InitializeResult>(result) {
            Ok(init) => {
                if init.protocol_version != tsumugi_tui::rpc::dto::PROTOCOL_VERSION {
                    let _ = client
                        .request(
                            "worker.shutdown",
                            serde_json::json!({}),
                            SHUTDOWN_RPC_TIMEOUT,
                        )
                        .await;
                    eprintln!(
                        "tsumugi-tui: worker protocol v{} unsupported (want v1)",
                        init.protocol_version
                    );
                    terminate_worker(&mut worker.child, &mut worker.stdin).await;
                    return Err(ExitCode::from(1));
                }
                app.reduce(UiEvent::HandshakeOk { mock: init.mock, caps: init.capabilities });
            }
            Err(e) => {
                app.reduce(UiEvent::HandshakeFailed(format!("undecodable initializeResult: {e}")));
            }
        },
        Err(e) => {
            app.reduce(UiEvent::HandshakeFailed(e.to_string()));
        }
    }

    let mut sources_rx = {
        let client = client.clone();
        tokio::spawn(async move {
            client
                .request("sources.list", serde_json::json!({}), QUERY_TIMEOUT)
                .await
        })
    };

    let mut tui = match TuiGuard::new() {
        Ok(g) => g,
        Err(e) => {
            eprintln!("tsumugi-tui: terminal init failed: {e}");
            let _ = client
                .request("worker.shutdown", serde_json::json!({}), SHUTDOWN_RPC_TIMEOUT)
                .await;
            terminate_worker(&mut worker.child, &mut worker.stdin).await;
            return Err(ExitCode::from(1));
        }
    };

    let mut events = EventStream::new();
    let mut tick = tokio::time::interval(Duration::from_millis((1000 / opts.fps.max(1)) as u64));
    tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
    let mut sigterm = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())
        .expect("SIGTERM handler");
    let mut sigint = tokio::signal::ctrl_c();
    let mut started = false;

    loop {
        if app.dirty {
            let _ = tui
                .terminal
                .draw(|f| tsumugi_tui::ui::render(f, &app));
            app.dirty = false;
        }
        tokio::select! {
            biased;
            _ = &mut sigint => app.quit_requested = true,
            _ = sigterm.recv() => app.quit_requested = true,
            ev = events.next() => {
                match ev {
                    Some(Ok(CEvent::Key(k))) => {
                        let action = keys::map(k);
                        app.reduce(UiEvent::Key(action));
                        if action == keys::KeyAction::Quit && app.quit_requested {
                            break;
                        }
                    }
                    Some(Ok(CEvent::Resize(w, h))) => {
                        app.reduce(UiEvent::Resized { width: w, height: h });
                    }
                    Some(Ok(_)) => {}
                    Some(Err(e)) => eprintln!("tsumugi-tui: input error: {e}"),
                    None => {}
                }
            }
            ev = events_rx.recv() => {
                match ev {
                    Some(ClientEvent::SessionEvent(env)) => {
                        if !started && matches!(env.event.event_type.as_str(), "session.started") {
                            started = true;
                        }
                        app.reduce(UiEvent::SessionEvent(env));
                    }
                    Some(ClientEvent::OperationEvent(v)) => {
                        eprintln!("tsumugi-tui: operation.event: {v}");
                    }
                    Some(ClientEvent::UnknownNotification { method, .. }) => {
                        eprintln!("tsumugi-tui: unknown notification: {method}");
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
            res = &mut sources_rx => {
                match res {
                    Ok(Ok(value)) => {
                        if let Ok(list) =
                            serde_json::from_value::<tsumugi_tui::rpc::dto::SourcesListResult>(value)
                        {
                            app.reduce(UiEvent::Sources(list.sources));
                        }
                    }
                    Ok(Err(e)) => eprintln!("tsumugi-tui: sources.list failed: {e}"),
                    Err(_) => {}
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
    }

    let exit_code = shutdown_sequence(&mut worker, &client, &mut app).await;
    drop(reader_handle);
    exit_code
}

fn now_seconds() -> f64 {
    use std::time::{SystemTime, UNIX_EPOCH};
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs_f64()
}

fn drain_events(events_rx: &mut tokio::sync::mpsc::Receiver<ClientEvent>, app: &mut AppState) {
    let start = std::time::Instant::now();
    let mut n = 0;
    while n < RENDER_DRAIN_MAX_EVENTS && start.elapsed().as_millis() < RENDER_DRAIN_BUDGET_MS {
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
    worker: &mut tsumugi_tui::worker::WorkerProcess,
    client: &tsumugi_tui::rpc::client::RpcClient,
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
                Err(ClientError::Timeout) | Err(ClientError::Closed) | Err(ClientError::Rpc(_)) => {
                    eprintln!("tsumugi-tui: session.stop failed; terminating worker");
                }
                Err(e) => eprintln!("tsumugi-tui: session.stop failed: {e}"),
            }
        }
    }
    let _ = client
        .request("worker.shutdown", serde_json::json!({}), SHUTDOWN_RPC_TIMEOUT)
        .await;
    let status = terminate_worker(&mut worker.child, &mut worker.stdin).await;
    match status {
        Some(s) if s.success() => Ok(()),
        Some(s) => {
            eprintln!("tsumugi-tui: worker exited with {s}");
            Err(ExitCode::from(1))
        }
        None => {
            eprintln!("tsumugi-tui: worker did not terminate cleanly");
            Err(ExitCode::from(1))
        }
    }
}

async fn wait_for_ended(app: &mut AppState) {
    while !matches!(app.phase, SessionPhase::Finished(_)) {
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
}
