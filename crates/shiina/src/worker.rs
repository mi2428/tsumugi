//! Worker process lifecycle: argv spawn, pipes, bounded stderr drain, tiered shutdown.

use std::collections::VecDeque;
use std::process::Stdio;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::io::{AsyncBufReadExt, BufReader};
use tokio::process::{Child, ChildStderr, ChildStdin, ChildStdout, Command};
use tokio::time::Instant;

pub const STDERR_TAIL_LINES: usize = 64;
pub const STDERR_LINE_TRUNCATE: usize = 512;
pub const GRACEFUL_WAIT: Duration = Duration::from_secs(10);
pub const SIGTERM_WAIT: Duration = Duration::from_secs(2);
pub const SHUTDOWN_BUDGET: Duration = Duration::from_secs(20);

#[derive(Debug)]
pub struct WorkerProcess {
    pub child: Child,
    pub stdin: ChildStdin,
    pub stdout: ChildStdout,
    pub stderr: ChildStderr,
}

pub async fn spawn_worker(argv: &[String]) -> std::io::Result<WorkerProcess> {
    if argv.is_empty() {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidInput,
            "empty worker argv",
        ));
    }
    let mut cmd = Command::new(&argv[0]);
    cmd.args(&argv[1..])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);
    let mut child = cmd.spawn()?;
    let stdin = child
        .stdin
        .take()
        .ok_or_else(|| std::io::Error::other("worker stdin not captured"))?;
    let stdout = child
        .stdout
        .take()
        .ok_or_else(|| std::io::Error::other("worker stdout not captured"))?;
    let stderr = child
        .stderr
        .take()
        .ok_or_else(|| std::io::Error::other("worker stderr not captured"))?;
    Ok(WorkerProcess {
        child,
        stdin,
        stdout,
        stderr,
    })
}

#[derive(Debug, Default)]
pub struct StderrCapture {
    lines: Mutex<VecDeque<String>>,
    total_lines: AtomicU64,
    total_bytes: AtomicU64,
}

impl StderrCapture {
    pub fn snapshot_tail(&self) -> Vec<String> {
        self.lines.lock().unwrap().iter().cloned().collect()
    }

    pub fn totals(&self) -> (u64, u64) {
        (
            self.total_lines.load(Ordering::Relaxed),
            self.total_bytes.load(Ordering::Relaxed),
        )
    }

    fn push(&self, raw: &str) {
        let truncated: String = raw.chars().take(STDERR_LINE_TRUNCATE).collect();
        self.total_lines.fetch_add(1, Ordering::Relaxed);
        self.total_bytes
            .fetch_add(truncated.len() as u64, Ordering::Relaxed);
        let mut q = self.lines.lock().unwrap();
        q.push_back(truncated);
        while q.len() > STDERR_TAIL_LINES {
            q.pop_front();
        }
    }
}

pub async fn drain_stderr(stderr: ChildStderr, capture: Arc<StderrCapture>) {
    let mut lines = BufReader::new(stderr).lines();
    while let Ok(Some(line)) = lines.next_line().await {
        capture.push(&line);
    }
}

/// The RPC-level shutdown (stop -> ended -> shutdown) must already be done
/// before calling this, or pending session events are lost.
pub async fn terminate_worker(child: &mut Child) -> Option<std::process::ExitStatus> {
    let deadline = Instant::now() + SHUTDOWN_BUDGET;
    let graceful = tokio::time::timeout(GRACEFUL_WAIT, child.wait()).await;
    if let Ok(Ok(status)) = graceful {
        return Some(status);
    }
    if Instant::now() >= deadline {
        let _ = child.start_kill();
        return child.wait().await.ok();
    }
    send_sigterm(child.id());
    match tokio::time::timeout(SIGTERM_WAIT, child.wait()).await {
        Ok(Ok(status)) => Some(status),
        _ => {
            let _ = child.start_kill();
            child.wait().await.ok()
        }
    }
}

/// Force quit: signal immediately, then kill if the worker does not exit in
/// a fraction of a second. Ctrl-C must not wait for the graceful drain.
pub async fn terminate_worker_force(child: &mut Child) -> Option<std::process::ExitStatus> {
    send_sigterm(child.id());
    match tokio::time::timeout(Duration::from_millis(500), child.wait()).await {
        Ok(Ok(status)) => Some(status),
        _ => {
            let _ = child.start_kill();
            child.wait().await.ok()
        }
    }
}

fn send_sigterm(pid: Option<u32>) {
    if let Some(pid) = pid {
        unsafe {
            libc::kill(pid as i32, libc::SIGTERM);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn stderr_capture_bounds() {
        let capture = Arc::new(StderrCapture::default());
        for i in 0..100 {
            capture.push(&format!("line {i} {}", "x".repeat(1000)));
        }
        let tail = capture.snapshot_tail();
        assert_eq!(tail.len(), STDERR_TAIL_LINES);
        assert!(tail
            .iter()
            .all(|l| l.chars().count() <= STDERR_LINE_TRUNCATE));
        let (lines, bytes) = capture.totals();
        assert_eq!(lines, 100);
        assert!(bytes > 0);
    }

    #[test]
    fn spawn_rejects_empty_argv() {
        let rt = tokio::runtime::Runtime::new().unwrap();
        let err = rt.block_on(spawn_worker(&[])).unwrap_err();
        assert_eq!(err.kind(), std::io::ErrorKind::InvalidInput);
    }
}
