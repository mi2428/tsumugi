//! JSON-RPC client: request map with string IDs, unordered responses, bounded
//! pending (32), timeouts per call, reader/writer/stderr tasks, telemetry as a
//! latest-value watch slot.

use crate::rpc::dto::{
    Incoming, RpcError, SessionEventEnvelope, SpectrumTelemetry, TelemetryAudio, TelemetryMetrics,
};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::io::{AsyncRead, AsyncWrite};
use tokio::sync::{mpsc, oneshot, watch};
use tokio::task::JoinHandle;

pub const MAX_PENDING_REQUESTS: usize = 32;
pub const MAX_PENDING_TIMEOUT: Duration = Duration::from_secs(5);
pub const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(5);
pub const QUERY_TIMEOUT: Duration = Duration::from_secs(5);

#[derive(Debug, Clone, PartialEq)]
pub enum ClientError {
    Timeout,
    Closed,
    Rpc(RpcError),
    PendingLimit,
    Serialize,
}

impl std::fmt::Display for ClientError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            ClientError::Timeout => write!(f, "request timed out"),
            ClientError::Closed => write!(f, "worker closed the stream"),
            ClientError::Rpc(e) => write!(f, "rpc error {}: {}", e.code, e.message),
            ClientError::PendingLimit => write!(f, "too many pending requests"),
            ClientError::Serialize => write!(f, "failed to serialize request"),
        }
    }
}

impl std::error::Error for ClientError {}

type PendingResult = Result<Value, ClientError>;

#[derive(Debug, Clone, Default, PartialEq)]
pub struct TelemetrySlot {
    pub audio: Option<TelemetryAudio>,
    pub metrics: Option<TelemetryMetrics>,
    pub spectrum: Option<SpectrumTelemetry>,
}

#[derive(Debug, Clone)]
pub enum ClientEvent {
    SessionEvent(SessionEventEnvelope),
    OperationEvent(Value),
    UnknownNotification { method: String, params: Value },
}

struct ClientInner {
    next_id: AtomicU64,
    pending: Mutex<HashMap<String, oneshot::Sender<PendingResult>>>,
    request_tx: mpsc::Sender<Vec<u8>>,
    events_tx: Mutex<Option<mpsc::Sender<ClientEvent>>>,
    telemetry_tx: watch::Sender<TelemetrySlot>,
}

#[derive(Clone)]
pub struct RpcClient {
    inner: Arc<ClientInner>,
}

impl RpcClient {
    pub fn spawn<R, W>(
        reader: R,
        writer: W,
    ) -> (
        RpcClient,
        mpsc::Receiver<ClientEvent>,
        watch::Receiver<TelemetrySlot>,
        JoinHandle<()>,
    )
    where
        R: AsyncRead + Unpin + Send + 'static,
        W: AsyncWrite + Unpin + Send + 'static,
    {
        let (request_tx, request_rx) = mpsc::channel::<Vec<u8>>(256);
        let (events_tx, events_rx) = mpsc::channel::<ClientEvent>(256);
        let (telemetry_tx, telemetry_rx) = watch::channel(TelemetrySlot::default());
        let inner = Arc::new(ClientInner {
            next_id: AtomicU64::new(1),
            pending: Mutex::new(HashMap::new()),
            request_tx,
            events_tx: Mutex::new(Some(events_tx)),
            telemetry_tx,
        });
        let reader_handle = tokio::spawn(reader_task(reader, inner.clone()));
        let _writer_handle = tokio::spawn(writer_task(writer, request_rx));
        (RpcClient { inner }, events_rx, telemetry_rx, reader_handle)
    }

    fn next_id(&self) -> String {
        self.inner
            .next_id
            .fetch_add(1, Ordering::Relaxed)
            .to_string()
    }

    pub async fn request(
        &self,
        method: &str,
        params: Value,
        timeout: Duration,
    ) -> Result<Value, ClientError> {
        let id = self.next_id();
        let frame = json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params});
        let bytes =
            crate::rpc::framing::encode_frame(&frame).map_err(|_| ClientError::Serialize)?;

        let (tx, rx) = oneshot::channel();
        {
            let mut pending = self.inner.pending.lock().unwrap();
            if pending.len() >= MAX_PENDING_REQUESTS {
                return Err(ClientError::PendingLimit);
            }
            pending.insert(id.clone(), tx);
        }
        if self.inner.request_tx.send(bytes).await.is_err() {
            self.inner.pending.lock().unwrap().remove(&id);
            return Err(ClientError::Closed);
        }

        match tokio::time::timeout(timeout, rx).await {
            Ok(Ok(res)) => res,
            Ok(Err(_recv)) => Err(ClientError::Closed),
            Err(_elapsed) => {
                self.inner.pending.lock().unwrap().remove(&id);
                Err(ClientError::Timeout)
            }
        }
    }

    /// Kept for symmetry; unused in this profile because worker-initiated
    /// requests are rejected per spec 4.1.
    #[allow(dead_code)]
    pub async fn send_raw(&self, frame: &Value) -> Result<(), ClientError> {
        let bytes = crate::rpc::framing::encode_frame(frame).map_err(|_| ClientError::Serialize)?;
        self.inner
            .request_tx
            .send(bytes)
            .await
            .map_err(|_| ClientError::Closed)
    }
}

fn close_events(inner: &ClientInner) {
    let _ = inner.events_tx.lock().unwrap().take();
}

fn send_event(inner: &ClientInner, event: ClientEvent) {
    if let Some(tx) = inner.events_tx.lock().unwrap().as_ref() {
        let _ = tx.try_send(event);
    }
}

fn fail_all_pending(inner: &ClientInner, err: ClientError) {
    let mut pending = inner.pending.lock().unwrap();
    for (_, tx) in pending.drain() {
        let _ = tx.send(Err(err.clone()));
    }
}

async fn reader_task<R: AsyncRead + Unpin>(mut reader: R, inner: Arc<ClientInner>) {
    let result = crate::rpc::framing::read_all_frames(&mut reader, |line| {
        dispatch_line(&inner, &line);
    })
    .await;
    match result {
        Ok(()) => {
            fail_all_pending(&inner, ClientError::Closed);
            close_events(&inner);
        }
        Err(e) => {
            fail_all_pending(&inner, ClientError::Closed);
            close_events(&inner);
            eprintln!("shiina: worker stdout reader ended: {e}");
        }
    }
}

fn dispatch_line(inner: &Arc<ClientInner>, line: &str) {
    let v: Value = match serde_json::from_str(line) {
        Ok(v) => v,
        Err(_) => {
            eprintln!("shiina: malformed frame ignored ({})", abbreviate(line));
            return;
        }
    };
    match Incoming::classify(&v) {
        Incoming::Response { id, result, error } => {
            let reply: PendingResult = match (result, error) {
                (Some(r), None) => Ok(r),
                (None, Some(e)) => Err(ClientError::Rpc(e)),
                (None, None) => Err(ClientError::Rpc(RpcError {
                    code: -32603,
                    message: "response has neither result nor error".to_string(),
                    data: None,
                })),
                (Some(_), Some(_)) => Err(ClientError::Rpc(RpcError {
                    code: -32603,
                    message: "response has both result and error".to_string(),
                    data: None,
                })),
            };
            if let Some(tx) = inner.pending.lock().unwrap().remove(&id) {
                let _ = tx.send(reply);
            } else {
                eprintln!("shiina: response for unknown id {id} ignored");
            }
        }
        Incoming::Notification { method, params } => {
            dispatch_notification(inner, &method, params);
        }
        Incoming::Request { .. } => {
            eprintln!("shiina: worker-initiated request rejected (out of profile)");
        }
        Incoming::Malformed(reason) => {
            eprintln!("shiina: unclassifiable frame ignored: {reason}");
        }
    }
}

fn dispatch_notification(inner: &Arc<ClientInner>, method: &str, params: Value) {
    match method {
        "session.event" => {
            if let Ok(env) = serde_json::from_value::<SessionEventEnvelope>(params) {
                send_event(inner, ClientEvent::SessionEvent(env));
            } else {
                eprintln!("shiina: undecodable session.event ignored");
            }
        }
        "telemetry.audio" => {
            if let Ok(t) = serde_json::from_value::<TelemetryAudio>(params) {
                inner.telemetry_tx.send_modify(|slot| slot.audio = Some(t));
            }
        }
        "telemetry.metrics" => {
            if let Ok(m) = serde_json::from_value::<TelemetryMetrics>(params) {
                inner
                    .telemetry_tx
                    .send_modify(|slot| slot.metrics = Some(m));
            }
        }
        "telemetry.spectrum" => {
            if let Ok(s) = serde_json::from_value::<SpectrumTelemetry>(params) {
                inner
                    .telemetry_tx
                    .send_modify(|slot| slot.spectrum = Some(s));
            }
        }
        "operation.event" => {
            send_event(inner, ClientEvent::OperationEvent(params));
        }
        other => {
            send_event(
                inner,
                ClientEvent::UnknownNotification {
                    method: other.to_string(),
                    params,
                },
            );
        }
    }
}

async fn writer_task<W: AsyncWrite + Unpin>(
    mut writer: W,
    mut request_rx: mpsc::Receiver<Vec<u8>>,
) {
    use tokio::io::AsyncWriteExt;
    while let Some(bytes) = request_rx.recv().await {
        if writer.write_all(&bytes).await.is_err() {
            break;
        }
        if writer.flush().await.is_err() {
            break;
        }
    }
    let _ = writer.flush().await;
}

fn abbreviate(line: &str) -> String {
    if line.len() <= 120 {
        line.to_string()
    } else {
        let mut s: String = line.chars().take(117).collect();
        s.push_str("...");
        s
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;

    #[tokio::test]
    async fn reader_eof_closes_the_event_stream() {
        let (client, mut events, _telemetry, _reader) =
            RpcClient::spawn(tokio::io::empty(), tokio::io::sink());
        let closed = tokio::time::timeout(Duration::from_secs(1), events.recv()).await;
        assert!(
            matches!(closed, Ok(None)),
            "worker EOF must close the event receiver: {closed:?}"
        );
        drop(client);
    }
}
