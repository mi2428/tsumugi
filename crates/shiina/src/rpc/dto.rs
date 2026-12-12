//! Wire protocol v1 DTOs mirroring `protocol/v1/schemas/wire.schema.json`.
//!
//! Flat event payloads, dotted type strings, Int64 nanoseconds. Field names
//! are camelCase on the wire. Additional properties are allowed and ignored
//! (forward compatibility).

use serde::{Deserialize, Serialize};
use serde_json::Value;

pub const PROTOCOL_VERSION: i64 = 1;
pub const CORE_SCHEMA_VERSION: i64 = 1;

fn default_schema_version() -> i64 {
    CORE_SCHEMA_VERSION
}

fn default_zero() -> i64 {
    0
}

#[derive(Debug, Clone, Serialize)]
pub struct InitializeParams {
    #[serde(rename = "protocolVersion")]
    pub protocol_version: i64,
    pub client: ClientInfo,
}

#[derive(Debug, Clone, Serialize)]
pub struct ClientInfo {
    pub name: String,
    pub version: Option<String>,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct InitializeResult {
    pub protocol_version: i64,
    pub worker_version: String,
    pub core_schema_version: i64,
    pub mock: bool,
    #[serde(default)]
    pub capabilities: Capabilities,
}

#[derive(Debug, Clone, Default, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Capabilities {
    #[serde(default)]
    pub locales: Vec<String>,
    #[serde(default)]
    pub diarization: bool,
    #[serde(default)]
    pub microphone: bool,
    #[serde(default)]
    pub audio_levels: bool,
    #[serde(default)]
    pub spectrum: bool,
    /// Unknown capability keys are treated as false by clients (spec 4.1).
    #[serde(flatten)]
    pub extra: Value,
}

/// `sources.list` record (loose shape; kind strings are typed on the wire).
#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SourceRecord {
    pub kind: String,
    pub id: String,
    #[serde(default)]
    pub pid: Option<i64>,
    #[serde(rename = "bundleID", default)]
    pub bundle_id: Option<String>,
    #[serde(default)]
    pub display_name: Option<String>,
    #[serde(default)]
    pub device_uid: Option<String>,
}

#[derive(Debug, Clone, Default, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SourcesListResult {
    #[serde(default)]
    pub sources: Vec<SourceRecord>,
}

/// `snapshot`-style source record per `audioSourceInfo` in the schema.
#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AudioSourceInfo {
    pub kind: String,
    pub id: String,
    #[serde(default)]
    pub pid: Option<i64>,
    #[serde(rename = "bundleID", default)]
    pub bundle_id: Option<String>,
    #[serde(default)]
    pub display_name: Option<String>,
    #[serde(default)]
    pub device_uid: Option<String>,
}

#[derive(Debug, Clone, Default, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PreflightResult {
    pub can_start: bool,
    #[serde(default)]
    pub blockers: Vec<Value>,
    #[serde(default)]
    pub asset_states: Vec<Value>,
    #[serde(default)]
    pub permission_states: Vec<Value>,
}

#[derive(Debug, Clone, Default, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AssetsStatusResult {
    #[serde(default)]
    pub assets: Vec<Value>,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SessionConfig {
    pub locale_identifier: String,
    pub remote: CaptureSelection,
    #[serde(default, rename = "microphoneDeviceUID")]
    pub microphone_device_uid: Option<String>,
    #[serde(default = "default_diarization")]
    pub diarization: String,
    #[serde(default)]
    pub require_diarization: Option<bool>,
    pub storage: StorageConfig,
}

fn default_diarization() -> String {
    "off".to_string()
}

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct StorageConfig {
    pub enabled: bool,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(tag = "kind")]
pub enum CaptureSelection {
    #[serde(rename = "bundleID", rename_all = "camelCase")]
    BundleId {
        #[serde(rename = "bundleID")]
        bundle_id: String,
    },
    #[serde(rename = "processIDs", rename_all = "camelCase")]
    ProcessIds {
        #[serde(rename = "processIDs")]
        process_ids: Vec<i32>,
    },
    #[serde(rename = "systemWide")]
    SystemWide,
    #[serde(rename = "inputDevice", rename_all = "camelCase")]
    InputDevice { uid: String },
    #[serde(rename = "file", rename_all = "camelCase")]
    File {
        path: String,
        #[serde(default = "default_pace")]
        pace: String,
    },
}

fn default_pace() -> String {
    "realtime".to_string()
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Deserialize, Serialize)]
pub enum AudioSourceKind {
    #[serde(rename = "remote")]
    Remote,
    #[serde(rename = "microphone")]
    Microphone,
    #[serde(rename = "file")]
    File,
}

impl AudioSourceKind {
    pub fn as_str(self) -> &'static str {
        match self {
            AudioSourceKind::Remote => "remote",
            AudioSourceKind::Microphone => "microphone",
            AudioSourceKind::File => "file",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize, Serialize)]
pub enum SpeakerKind {
    #[serde(rename = "self")]
    Self_,
    #[serde(rename = "remote")]
    Remote,
    #[serde(rename = "identified")]
    Identified,
    #[serde(rename = "unknown")]
    Unknown,
    #[serde(rename = "overlap")]
    Overlap,
}

#[derive(Debug, Clone, PartialEq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SpeakerAttribution {
    pub kind: SpeakerKind,
    #[serde(rename = "speakerIDs", default)]
    pub speaker_ids: Vec<String>,
    #[serde(default)]
    pub confidence: Option<f64>,
    #[serde(default)]
    pub display_name: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TimeSpan {
    pub start_ns: i64,
    pub end_ns: i64,
}

#[derive(Debug, Clone, PartialEq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TimedToken {
    pub text: String,
    pub time: TimeSpan,
    #[serde(default)]
    pub confidence: Option<f64>,
}

#[derive(Debug, Clone, PartialEq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TranscriptSegment {
    pub id: String,
    pub revision: i64,
    #[serde(rename = "sessionID")]
    pub session_id: String,
    pub source: AudioSourceKind,
    #[serde(rename = "streamID")]
    pub stream_id: String,
    #[serde(default)]
    pub stream_epoch: i64,
    pub time: TimeSpan,
    pub locale: String,
    #[serde(default)]
    pub text: String,
    #[serde(default)]
    pub words: Option<Vec<TimedToken>>,
    #[serde(default = "default_speaker")]
    pub speaker: SpeakerAttribution,
    #[serde(default)]
    pub text_final: bool,
    #[serde(default)]
    pub speaker_final: bool,
}

fn default_speaker() -> SpeakerAttribution {
    SpeakerAttribution {
        kind: SpeakerKind::Unknown,
        speaker_ids: Vec::new(),
        confidence: None,
        display_name: None,
    }
}

impl TranscriptSegment {
    /// Estimated retained bytes: text plus a fixed overhead estimate.
    pub fn estimated_bytes(&self) -> usize {
        self.text.len()
            + self
                .words
                .as_ref()
                .map(|w| w.iter().map(|t| t.text.len() + 48).sum::<usize>())
                .unwrap_or(0)
            + 256
    }

    /// Stable speaker label for display; never a real name. Mic self
    /// attribution is recognizer-assumed, so label it as such.
    pub fn speaker_label(&self) -> String {
        match self.speaker.kind {
            SpeakerKind::Self_ => "Self (assumed)".to_string(),
            SpeakerKind::Remote if self.speaker.speaker_ids.is_empty() => "Remote".to_string(),
            SpeakerKind::Unknown if self.speaker.speaker_ids.is_empty() => "Unknown".to_string(),
            SpeakerKind::Overlap => "Overlap".to_string(),
            _ => {
                let mut ids = self.speaker.speaker_ids.clone();
                ids.sort();
                if ids.len() == 1 {
                    let n = ids[0]
                        .chars()
                        .filter(|c| c.is_ascii_digit())
                        .collect::<String>()
                        .trim_start_matches('0')
                        .to_string();
                    if n.is_empty() {
                        format!("Speaker {}", ids[0])
                    } else {
                        format!("Speaker {:0>2}", n)
                    }
                } else {
                    format!("Speakers {}", ids.join("+"))
                }
            }
        }
    }

    /// Speaker shown in the transcript only when diarization actually
    /// attributed one; diarization-off runs stay source-badge only.
    pub fn speaker_display(&self) -> Option<String> {
        match self.speaker.kind {
            SpeakerKind::Self_ => Some("Self (assumed)".to_string()),
            SpeakerKind::Overlap => Some("Overlap".to_string()),
            SpeakerKind::Identified | SpeakerKind::Remote
                if !self.speaker.speaker_ids.is_empty() =>
            {
                Some(self.speaker_label())
            }
            _ => None,
        }
    }

    pub fn speaker_color(&self, theme: &crate::theme::Theme) -> ratatui::style::Color {
        match self.speaker.kind {
            SpeakerKind::Self_ => theme.speaker_self,
            SpeakerKind::Overlap => theme.speaker_overlap,
            SpeakerKind::Unknown if self.speaker.speaker_ids.is_empty() => theme.speaker_unknown,
            _ => {
                let mut ids = self.speaker.speaker_ids.clone();
                ids.sort();
                theme.speaker_color(ids.first().map(String::as_str).unwrap_or("?"))
            }
        }
    }
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SessionEventEnvelope {
    pub generation: i64,
    pub delivery_sequence: i64,
    pub event: CoreEvent,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CoreEvent {
    #[serde(rename = "schemaVersion", default = "default_schema_version")]
    pub schema_version: i64,
    #[serde(rename = "sessionID")]
    pub session_id: String,
    #[serde(default = "default_zero")]
    pub sequence: i64,
    #[serde(rename = "type")]
    pub event_type: String,
    #[serde(default)]
    pub emitted_at: String,
    #[serde(default)]
    pub payload: Value,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct StartedPayload {
    #[serde(default)]
    pub actual_sources: Vec<AudioSourceInfo>,
    #[serde(default)]
    pub start_wall_time: String,
    #[serde(default)]
    pub configuration: Option<SessionConfig>,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct StateChangedPayload {
    pub state: String,
    #[serde(default)]
    pub reason: Option<String>,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct RemovePayload {
    pub id: String,
    pub revision: i64,
    pub source: AudioSourceKind,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct GapPayload {
    pub source: AudioSourceKind,
    #[serde(rename = "streamID")]
    pub stream_id: String,
    pub epoch: i64,
    pub range: TimeSpan,
    pub reason: String,
    pub dropped_frames: i64,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SourceChangedPayload {
    pub source: AudioSourceKind,
    #[serde(rename = "streamID")]
    pub stream_id: String,
    pub action: String,
    #[serde(default)]
    pub new_epoch: Option<i64>,
    #[serde(default)]
    pub format: Option<Value>,
    #[serde(default)]
    pub detail: Option<String>,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct WarningPayload {
    pub code: String,
    pub message: String,
    #[serde(default)]
    pub source: Option<String>,
    pub recoverable: bool,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ErrorPayload {
    pub code: String,
    pub message: String,
    pub fatal: bool,
    #[serde(default)]
    pub source: Option<String>,
    #[serde(default)]
    pub underlying: Option<String>,
}

#[derive(Debug, Clone, Default, PartialEq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct EndedPayload {
    pub reason: String,
    pub duration_ns: i64,
    pub final_segment_count: i64,
    pub gap_count: i64,
    pub incomplete: bool,
    #[serde(default)]
    pub detail: Option<String>,
}

impl CoreEvent {
    pub fn as_segment_upsert(&self) -> Option<TranscriptSegment> {
        if self.event_type == "segment.upsert" {
            serde_json::from_value(self.payload.clone()).ok()
        } else {
            None
        }
    }

    pub fn as_remove(&self) -> Option<RemovePayload> {
        if self.event_type == "segment.remove" {
            serde_json::from_value(self.payload.clone()).ok()
        } else {
            None
        }
    }

    pub fn as_started(&self) -> Option<StartedPayload> {
        if self.event_type == "session.started" {
            serde_json::from_value(self.payload.clone()).ok()
        } else {
            None
        }
    }

    pub fn as_state_changed(&self) -> Option<StateChangedPayload> {
        if self.event_type == "state.changed" {
            serde_json::from_value(self.payload.clone()).ok()
        } else {
            None
        }
    }

    pub fn as_gap(&self) -> Option<GapPayload> {
        if self.event_type == "audio.gap" {
            serde_json::from_value(self.payload.clone()).ok()
        } else {
            None
        }
    }

    pub fn as_source_changed(&self) -> Option<SourceChangedPayload> {
        if self.event_type == "source.changed" {
            serde_json::from_value(self.payload.clone()).ok()
        } else {
            None
        }
    }

    pub fn as_warning(&self) -> Option<WarningPayload> {
        if self.event_type == "warning" {
            serde_json::from_value(self.payload.clone()).ok()
        } else {
            None
        }
    }

    pub fn as_error(&self) -> Option<ErrorPayload> {
        if self.event_type == "error" {
            serde_json::from_value(self.payload.clone()).ok()
        } else {
            None
        }
    }

    pub fn as_ended(&self) -> Option<EndedPayload> {
        if self.event_type == "session.ended" {
            serde_json::from_value(self.payload.clone()).ok()
        } else {
            None
        }
    }
}

#[derive(Debug, Clone, PartialEq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TelemetryAudio {
    pub session_id: String,
    pub stream_id: String,
    pub source: AudioSourceKind,
    pub at_ns: i64,
    #[serde(default)]
    pub rms_dbfs: Option<f64>,
    #[serde(default)]
    pub peak_dbfs: Option<f64>,
}

/// Additive `telemetry.spectrum`: normalized magnitude bins (0..1), newest
/// frame replaces the previous one. Workers that cannot compute it never send
/// the method and report `capabilities.spectrum` false (schema 4.3).
#[derive(Debug, Clone, PartialEq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SpectrumTelemetry {
    pub session_id: String,
    pub stream_id: String,
    pub source: AudioSourceKind,
    pub at_ns: i64,
    #[serde(default)]
    pub bins: Vec<f64>,
}

#[derive(Debug, Clone, Default, PartialEq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TelemetryMetrics {
    pub session_id: String,
    #[serde(default)]
    pub cpu_percent: Option<f64>,
    #[serde(default)]
    pub rss_bytes: Option<i64>,
    #[serde(default)]
    pub asr_lag_ms: Option<f64>,
    #[serde(default)]
    pub gap_count: Option<i64>,
    #[serde(default)]
    pub diarization_state: Option<String>,
    #[serde(default)]
    pub queue_high_water: Option<i64>,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SnapshotResult {
    pub session_id: String,
    pub generation: i64,
    pub state: String,
    #[serde(default)]
    pub configuration: Option<SessionConfig>,
    #[serde(default)]
    pub sources: Vec<AudioSourceInfo>,
    #[serde(default)]
    pub mic_active: Option<bool>,
    #[serde(default)]
    pub diarization_active: Option<bool>,
    #[serde(default)]
    pub diarization_degraded: Option<bool>,
    #[serde(default)]
    pub gap_count: Option<i64>,
    #[serde(default)]
    pub dropped_frames_total: Option<i64>,
    #[serde(default)]
    pub last_sequence: Option<i64>,
    #[serde(default)]
    pub started_at: Option<String>,
    #[serde(default)]
    pub incomplete: Option<bool>,
    pub delivery_baseline: i64,
    #[serde(default)]
    pub segments: Vec<TranscriptSegment>,
    #[serde(default)]
    pub truncated: Option<bool>,
    #[serde(default)]
    pub truncated_before_ns: Option<i64>,
    #[serde(default)]
    pub warnings: Vec<Value>,
    #[serde(default)]
    pub storage: Option<Value>,
}

#[derive(Debug, Clone, PartialEq, Deserialize, Serialize)]
pub struct RpcError {
    pub code: i64,
    pub message: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub data: Option<ErrorData>,
}

#[derive(Debug, Clone, PartialEq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ErrorData {
    pub code: String,
    pub recoverable: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub user_action: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub details: Option<Value>,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SessionStartResult {
    pub session_id: String,
    pub accepted: bool,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SessionStopResult {
    pub session_id: String,
    pub accepted: bool,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SessionExportResult {
    pub session_id: String,
    pub format: String,
    #[serde(default)]
    pub path: Option<String>,
    #[serde(default)]
    pub incomplete: Option<bool>,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct WorkerShutdownResult {
    pub accepted: bool,
}

/// One incoming frame classified by JSON-RPC 2.0 shape.
#[derive(Debug, Clone)]
pub enum Incoming {
    Request {
        id: String,
        method: String,
        params: Value,
    },
    Response {
        id: String,
        result: Option<Value>,
        error: Option<RpcError>,
    },
    Notification {
        method: String,
        params: Value,
    },
    /// A JSON value that is none of the above (protocol violation).
    Malformed(String),
}

impl Incoming {
    /// Classify a decoded line. `line` must be valid JSON.
    pub fn classify(v: &Value) -> Incoming {
        if !v.is_object() {
            return Incoming::Malformed("frame is not a JSON object".to_string());
        }
        let jsonrpc = v.get("jsonrpc").and_then(Value::as_str);
        if jsonrpc != Some("2.0") {
            return Incoming::Malformed("missing or wrong jsonrpc field".to_string());
        }
        let method = v.get("method").and_then(Value::as_str);
        let id = v.get("id");
        match (method, id) {
            (Some(m), Some(id_v)) => match id_string(id_v) {
                Some(id) => Incoming::Request {
                    id,
                    method: m.to_string(),
                    params: v.get("params").cloned().unwrap_or(Value::Null),
                },
                None => Incoming::Malformed("request id is not a string".to_string()),
            },
            (Some(m), None) => Incoming::Notification {
                method: m.to_string(),
                params: v.get("params").cloned().unwrap_or(Value::Null),
            },
            (None, Some(id_v)) => match id_string(id_v) {
                Some(id) => Incoming::Response {
                    id,
                    result: v.get("result").cloned(),
                    error: v
                        .get("error")
                        .and_then(|e| serde_json::from_value(e.clone()).ok()),
                },
                None => Incoming::Malformed("response id is not a string".to_string()),
            },
            (None, None) => Incoming::Malformed("frame has neither method nor id".to_string()),
        }
    }
}

fn id_string(v: &Value) -> Option<String> {
    match v {
        Value::String(s) => Some(s.clone()),
        Value::Number(n) => Some(n.to_string()),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::{CaptureSelection, SessionConfig, StorageConfig};

    #[test]
    fn microphone_uid_uses_the_wire_acronym() {
        let config = SessionConfig {
            locale_identifier: "ja-JP".to_string(),
            remote: CaptureSelection::SystemWide,
            microphone_device_uid: Some("default".to_string()),
            diarization: "off".to_string(),
            require_diarization: None,
            storage: StorageConfig { enabled: false },
        };
        let value = serde_json::to_value(&config).unwrap();
        assert_eq!(value["microphoneDeviceUID"].as_str(), Some("default"));
        assert!(value.get("microphoneDeviceUid").is_none());
    }
}
