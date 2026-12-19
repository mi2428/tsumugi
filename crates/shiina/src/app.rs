//! Application state and the reducer: a single owner of all mutable TUI state.

use crate::animation::AudioMeter;
use crate::rpc::dto::{
    Capabilities, EndedPayload, SessionConfig, SnapshotResult, TelemetryAudio, TelemetryMetrics,
    TranscriptSegment, WarningPayload,
};
use crate::rpc::{client::TelemetrySlot, dto::SourceRecord};
use crate::theme::Theme;
use crate::transcript::{SortKey, TranscriptStore};
use ratatui::layout::Rect;
use ratatui::style::Color;
use ratatui::text::Line;
use std::collections::{BTreeMap, HashMap, VecDeque};
use unicode_width::UnicodeWidthStr;

pub const MAX_WARNINGS: usize = 100;
pub const STALE_AUDIO_WARN_MS: i64 = 1_000;
pub const MAX_METRICS_HISTORY: usize = 120;
pub const MAX_LOG_LINES: usize = 200;

fn unix_now() -> f64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs_f64())
        .unwrap_or(0.0)
}

#[derive(Debug, Clone, PartialEq)]
pub enum ConnState {
    Connecting,
    Handshaking,
    Ready,
    Failed(String),
}

#[derive(Debug, Clone, PartialEq)]
pub enum SessionPhase {
    Idle,
    Starting,
    Running,
    Stopping,
    Finished(Box<EndedPayload>),
    Failed(String),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ModalKind {
    Help,
    Diagnostics,
    ConfirmQuit,
    Sources,
    Assets,
    ExportResult,
}

#[derive(Debug, Clone)]
pub struct WarningEntry {
    pub code: String,
    pub message: String,
    pub count: u64,
}

#[derive(Debug, Clone, Default)]
pub struct WarningLog {
    entries: VecDeque<WarningEntry>,
    suppressed_total: u64,
}

impl WarningLog {
    pub fn push(&mut self, w: WarningPayload) {
        let key = w.code.clone();
        if let Some(existing) = self.entries.back_mut() {
            if existing.code == key {
                existing.count += 1;
                existing.message = w.message;
                return;
            }
        }
        if self.entries.len() >= MAX_WARNINGS {
            self.entries.pop_front();
            self.suppressed_total += 1;
        }
        self.entries.push_back(WarningEntry {
            code: w.code,
            message: w.message,
            count: 1,
        });
    }

    pub fn iter(&self) -> impl Iterator<Item = &WarningEntry> {
        self.entries.iter()
    }

    pub fn suppressed_total(&self) -> u64 {
        self.suppressed_total
    }
}

#[derive(Debug, Clone, Default)]
pub struct ViewportState {
    pub follow: bool,
    pub anchor: Option<(String, usize)>,
    pub scroll_back: usize,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ExportResultView {
    pub path: Option<String>,
    pub error: Option<String>,
    pub incomplete: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LogKind {
    Info,
    Warn,
    Error,
}

#[derive(Debug, Clone)]
pub struct LogEntry {
    /// Unix wall-clock seconds when the entry was recorded.
    pub at: f64,
    pub kind: LogKind,
    pub text: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MouseAction {
    ScrollUp,
    ScrollDown,
    Click(u16, u16),
}

/// Geometry of the transcript viewport, refreshed every draw; lets mouse
/// clicks map a terminal row back to the rendered segment.
/// Wrap-cache bound: retained transcripts hold <= 1000 segments (plus
/// partial-revision churn); entries for evicted/old-revision segments are
/// dead weight, so the cache is wholesale-cleared past this cap and
/// repopulated lazily from the retained set.
const WRAP_CACHE_CAP: usize = 4096;

#[derive(Debug, Clone)]
pub struct TranscriptHit {
    pub area: Rect,
    pub line_to_seg: Vec<Option<String>>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct TranscriptCacheKey {
    pub(crate) epoch: u64,
    pub(crate) filter: Option<crate::rpc::dto::AudioSourceKind>,
    pub(crate) selected: Option<String>,
    pub(crate) wrap_width: u16,
}

#[derive(Debug, Clone)]
pub struct SpeakerStat {
    pub label: String,
    pub color: Color,
    pub talk_secs: u64,
    pub last_end_ns: i64,
    pub segments: usize,
}

#[derive(Debug)]
pub struct AppState {
    pub theme: Theme,
    pub locale: String,
    pub reduced_motion: bool,
    pub fps: u32,
    pub speakers_enabled: bool,
    pub conn: ConnState,
    pub caps: Option<Capabilities>,
    pub mock: bool,
    pub phase: SessionPhase,
    pub session_id: Option<String>,
    pub config: Option<SessionConfig>,
    pub sources: Vec<SourceRecord>,
    pub chosen_bundle: Option<String>,
    pub transcript: TranscriptStore,
    pub generation: i64,
    pub last_delivery: i64,
    pub needs_resync: bool,
    pub audio: BTreeMap<String, AudioMeter>,
    pub metrics: Option<TelemetryMetrics>,
    pub metrics_history: VecDeque<TelemetryMetrics>,
    pub selected_segment: Option<String>,
    pub transcript_filter: Option<crate::rpc::dto::AudioSourceKind>,
    pub session_started_at: Option<f64>,
    pub dropped_frames_total: Option<i64>,
    pub needs_snapshot: bool,
    pub layout_hit: Option<std::rc::Rc<TranscriptHit>>,
    pub warnings: WarningLog,
    pub log: VecDeque<LogEntry>,
    pub gap_count: u64,
    pub viewport: ViewportState,
    pub modal: Option<ModalKind>,
    pub modal_cursor: usize,
    pub export_result: Option<ExportResultView>,
    pub stderr_tail: Vec<String>,
    pub stderr_totals: (u64, u64),
    pub wrap_width: u16,
    pub wrap_cache: HashMap<(String, i64, u16), Vec<String>>,
    pub(crate) transcript_epoch: u64,
    pub(crate) transcript_lines: Vec<Line<'static>>,
    pub(crate) transcript_line_to_seg: Vec<Option<String>>,
    pub(crate) transcript_cache_key: Option<TranscriptCacheKey>,
    pub session_start_wall: Option<String>,
    pub now: f64,
    pub dirty: bool,
    pub quit_requested: bool,
}

#[derive(Debug, Clone)]
pub enum UiEvent {
    HandshakeOk {
        mock: bool,
        caps: Capabilities,
    },
    HandshakeFailed(String),
    SessionStarted {
        session_id: String,
        config: Option<SessionConfig>,
        wall: Option<String>,
    },
    SessionEvent(crate::rpc::dto::SessionEventEnvelope),
    Telemetry(TelemetryAudio),
    Metrics(TelemetryMetrics),
    TelemetrySlot(TelemetrySlot),
    Sources(Vec<SourceRecord>),
    Preflight(crate::rpc::dto::PreflightResult),
    Snapshot(SnapshotResult),
    Export(ExportResultView),
    StderrTail(Vec<String>, (u64, u64)),
    WorkerExited(i32),
    Key(crate::ui::keys::KeyAction),
    Mouse(MouseAction),
    Tick(f64),
    Resized {
        width: u16,
        height: u16,
    },
}

impl AppState {
    pub fn new(locale: String, reduced_motion: bool, fps: u32, theme: Theme) -> Self {
        AppState {
            theme,
            locale,
            reduced_motion,
            fps,
            conn: ConnState::Connecting,
            caps: None,
            mock: false,
            phase: SessionPhase::Idle,
            session_id: None,
            config: None,
            sources: Vec::new(),
            chosen_bundle: None,
            transcript: TranscriptStore::new(),
            generation: 0,
            last_delivery: 0,
            needs_resync: false,
            audio: BTreeMap::new(),
            metrics: None,
            metrics_history: VecDeque::new(),
            selected_segment: None,
            transcript_filter: None,
            session_started_at: None,
            dropped_frames_total: None,
            needs_snapshot: false,
            layout_hit: None,
            warnings: WarningLog::default(),
            log: VecDeque::new(),
            gap_count: 0,
            viewport: ViewportState {
                follow: true,
                anchor: None,
                scroll_back: 0,
            },
            modal: None,
            modal_cursor: 0,
            export_result: None,
            stderr_tail: Vec::new(),
            stderr_totals: (0, 0),
            wrap_width: 0,
            wrap_cache: HashMap::new(),
            transcript_epoch: 0,
            transcript_lines: Vec::new(),
            transcript_line_to_seg: Vec::new(),
            transcript_cache_key: None,
            session_start_wall: None,
            now: 0.0,
            dirty: true,
            quit_requested: false,
            speakers_enabled: false,
        }
    }

    /// ALL -> SYS -> MIC -> FILE (only when file input is present) ->
    /// ALL; hides non-matching segments in the transcript panel. Selection is
    /// by segment id so it survives filters.
    pub fn cycle_transcript_filter(&mut self) {
        use crate::rpc::dto::AudioSourceKind;
        self.transcript_filter = match self.transcript_filter {
            None => Some(AudioSourceKind::Remote),
            Some(AudioSourceKind::Remote) => Some(AudioSourceKind::Microphone),
            Some(AudioSourceKind::Microphone) => {
                let has_file = self.audio.contains_key("file")
                    || self
                        .transcript
                        .segments()
                        .any(|(_, segment)| segment.source == AudioSourceKind::File);
                if has_file {
                    Some(AudioSourceKind::File)
                } else {
                    None
                }
            }
            _ => None,
        };
        self.invalidate_transcript();
        self.dirty = true;
    }

    pub fn reduce(&mut self, ev: UiEvent) {
        match ev {
            UiEvent::HandshakeOk { mock, caps } => {
                self.conn = ConnState::Ready;
                self.mock = mock;
                self.caps = Some(caps);
                self.push_log(
                    LogKind::Info,
                    format!("connected{}", if mock { " [simulation]" } else { "" }),
                );
                self.dirty = true;
            }
            UiEvent::HandshakeFailed(reason) => {
                self.conn = ConnState::Failed(reason.clone());
                self.push_log(LogKind::Error, format!("handshake failed: {reason}"));
                self.dirty = true;
            }
            UiEvent::SessionStarted {
                session_id,
                config,
                wall,
            } => {
                self.session_id = Some(session_id);
                self.config = config;
                self.session_start_wall = wall;
                // The session.start response can beat the first tick; using
                // zero as the epoch would make the header/log clocks jump to
                // decades once ticks start.
                if self.now <= 0.0 {
                    self.now = unix_now();
                }
                self.session_started_at = Some(self.now);
                self.dropped_frames_total = None;
                self.needs_snapshot = true;
                // Events can land before this response (the response hops
                // through a spawned task while notifications stream
                // directly) and may already have advanced the phase; never
                // downgrade it back to Starting.
                if self.phase == SessionPhase::Idle {
                    self.phase = SessionPhase::Starting;
                }
                if let Some(cfg) = &self.config {
                    let route = route_label(&cfg.remote);
                    let diarization = cfg.diarization.clone();
                    self.push_log(LogKind::Info, format!("capture: {route}"));
                    self.push_log(LogKind::Info, format!("diarization: {diarization}"));
                }
                let id = self.session_id.as_deref().unwrap_or("?").to_string();
                self.push_log(LogKind::Info, format!("session {id} started"));
                self.dirty = true;
            }
            UiEvent::SessionEvent(env) => self.apply_session_event(env),
            UiEvent::Telemetry(t) => self.apply_audio(&t),
            UiEvent::Metrics(m) => {
                self.apply_metrics(&m);
            }
            UiEvent::TelemetrySlot(slot) => {
                if let Some(a) = slot.audio {
                    self.apply_audio(&a);
                }
                if let Some(m) = slot.metrics {
                    self.apply_metrics(&m);
                }
            }
            UiEvent::Sources(list) => {
                self.sources = list;
                let apps = self
                    .sources
                    .iter()
                    .filter(|s| s.kind == "application")
                    .count();
                let inputs = self
                    .sources
                    .iter()
                    .filter(|s| s.kind == "inputDevice" || s.kind == "input-device")
                    .count();
                self.push_log(
                    LogKind::Info,
                    format!(
                        "sources: {} (applications {}, inputs {})",
                        self.sources.len(),
                        apps,
                        inputs
                    ),
                );
                self.dirty = true;
            }
            UiEvent::Preflight(p) => {
                if p.can_start {
                    self.warnings.push(crate::rpc::dto::WarningPayload {
                        code: "preflight.ok".into(),
                        message: "preflight passed".into(),
                        source: None,
                        recoverable: true,
                    });
                    self.push_log(LogKind::Info, "preflight passed");
                } else {
                    self.push_log(
                        LogKind::Warn,
                        format!("preflight: {} blocker(s)", p.blockers.len()),
                    );
                }
                self.dirty = true;
            }
            UiEvent::Snapshot(snap) => {
                self.push_log(
                    LogKind::Info,
                    format!(
                        "snapshot loaded: {} (generation {})",
                        snap.state, snap.generation
                    ),
                );
                self.dropped_frames_total = snap.dropped_frames_total;
                self.apply_snapshot(snap);
            }
            UiEvent::Mouse(action) => self.apply_mouse(action),
            UiEvent::Export(res) => {
                match (&res.path, &res.error) {
                    (Some(path), _) => self.push_log(LogKind::Info, format!("exported: {path}")),
                    (_, Some(error)) => {
                        self.push_log(LogKind::Error, format!("export failed: {error}"))
                    }
                    _ => self.push_log(LogKind::Info, "export: no result"),
                }
                self.export_result = Some(res);
                self.modal = Some(ModalKind::ExportResult);
                self.dirty = true;
            }
            UiEvent::StderrTail(tail, totals) => {
                if self.stderr_totals != totals {
                    self.push_log(
                        LogKind::Info,
                        format!("worker stderr: {} lines / {}B", totals.0, totals.1),
                    );
                }
                self.stderr_tail = tail;
                self.stderr_totals = totals;
                self.dirty = true;
            }
            UiEvent::WorkerExited(code) => {
                self.conn = ConnState::Failed(format!("worker exited with code {code}"));
                self.push_log(LogKind::Error, format!("worker exited with code {code}"));
                self.dirty = true;
            }
            UiEvent::Key(action) => self.apply_key(action),
            UiEvent::Tick(now) => {
                self.now = now;
                self.advance_meters(now);
            }
            UiEvent::Resized { width, height } => {
                let wrap_width = transcript_width(width, height);
                if wrap_width != self.wrap_width {
                    self.wrap_width = wrap_width;
                    self.wrap_cache.clear();
                    self.invalidate_transcript();
                }
                self.dirty = true;
            }
        }
    }

    fn apply_session_event(&mut self, env: crate::rpc::dto::SessionEventEnvelope) {
        // Events can land before the session.start response resolves
        // (responses hop through a spawned task while notifications stream
        // directly to the UI), so adopt the event's session instead of
        // dropping pre-SessionStarted traffic. A response for a different
        // session is still ignored below.
        if self.session_id.is_none() {
            self.session_id = Some(env.event.session_id.clone());
            if self.phase == SessionPhase::Idle {
                self.phase = SessionPhase::Running;
            }
            self.dirty = true;
        }
        let expected = match &self.session_id {
            Some(id) => id.clone(),
            None => return,
        };
        if env.event.session_id != expected {
            return;
        }
        if env.generation < self.generation {
            return;
        }
        if env.generation > self.generation {
            if self.generation == 0 {
                self.generation = env.generation;
            } else {
                self.needs_resync = true;
                return;
            }
        }
        if env.delivery_sequence <= self.last_delivery {
            return;
        }
        self.last_delivery = env.delivery_sequence;
        self.invalidate_transcript();
        let ev = &env.event;
        match ev.event_type.as_str() {
            "state.changed" => {
                if let Some(p) = ev.as_state_changed() {
                    self.phase = match p.state.as_str() {
                        "running" => SessionPhase::Running,
                        "stopping" => SessionPhase::Stopping,
                        "ended" => SessionPhase::Finished(Box::default()),
                        other => SessionPhase::Failed(format!("unknown state {other}")),
                    };
                    self.push_log(LogKind::Info, format!("state -> {}", p.state));
                    self.dirty = true;
                }
            }
            "segment.upsert" => {
                if let Some(seg) = ev.as_segment_upsert() {
                    self.insert_wrapped(&seg);
                    let _ = self.transcript.apply_upsert(seg);
                    self.dirty = true;
                }
            }
            "segment.remove" => {
                if let Some(p) = ev.as_remove() {
                    let _ = self.transcript.apply_remove(&p.id, p.revision);
                    self.dirty = true;
                }
            }
            "audio.gap" => {
                if let Some(p) = ev.as_gap() {
                    self.gap_count += 1;
                    let key = SortKey {
                        start_ns: p.range.start_ns,
                        source: p.source,
                        stream_id: p.stream_id,
                        id: format!("__gap_{}", self.gap_count),
                    };
                    self.transcript.add_marker(
                        key,
                        format!(
                            "audio gap ({} dropped frames, reason {})",
                            p.dropped_frames, p.reason
                        ),
                    );
                    self.push_log(
                        LogKind::Warn,
                        format!(
                            "audio gap: {} ({} dropped frames)",
                            p.reason, p.dropped_frames
                        ),
                    );
                    self.dirty = true;
                }
            }
            "source.changed" => {
                if let Some(p) = ev.as_source_changed() {
                    self.warnings.push(crate::rpc::dto::WarningPayload {
                        code: format!("source.{}", p.action),
                        message: format!("{} {}", p.source.as_str(), p.stream_id),
                        source: None,
                        recoverable: true,
                    });
                    self.push_log(
                        LogKind::Info,
                        format!("source {}: {} {}", p.action, p.source.as_str(), p.stream_id),
                    );
                    self.dirty = true;
                }
            }
            "warning" => {
                if let Some(p) = ev.as_warning() {
                    self.push_log(LogKind::Warn, format!("{}: {}", p.code, p.message));
                    self.warnings.push(p);
                    self.dirty = true;
                }
            }
            "error" => {
                if let Some(p) = ev.as_error() {
                    self.push_log(LogKind::Error, format!("{}: {}", p.code, p.message));
                    if p.fatal {
                        let detail = match p.underlying.as_deref() {
                            Some(underlying) => {
                                format!("{}: {} ({underlying})", p.code, p.message)
                            }
                            None => format!("{}: {}", p.code, p.message),
                        };
                        self.phase = SessionPhase::Failed(detail.clone());
                        let source = match p.source.as_deref() {
                            Some("microphone") => crate::rpc::dto::AudioSourceKind::Microphone,
                            Some("file") => crate::rpc::dto::AudioSourceKind::File,
                            _ => crate::rpc::dto::AudioSourceKind::Remote,
                        };
                        let key = SortKey {
                            start_ns: (self.now * 1_000_000_000.0) as i64,
                            source,
                            stream_id: String::new(),
                            id: format!("__fatal_{}", self.generation),
                        };
                        self.transcript
                            .add_marker(key, format!("session failed: {detail}"));
                    } else {
                        self.warnings.push(crate::rpc::dto::WarningPayload {
                            code: p.code,
                            message: p.message,
                            source: p.source,
                            recoverable: true,
                        });
                    }
                    self.dirty = true;
                }
            }
            "session.ended" => {
                if let Some(p) = ev.as_ended() {
                    self.push_log(
                        LogKind::Info,
                        format!(
                            "session ended: {} (final {}, gaps {})",
                            p.reason, p.final_segment_count, p.gap_count
                        ),
                    );
                    self.gap_count = p.gap_count.max(0) as u64;
                    self.phase = SessionPhase::Finished(Box::new(p));
                    self.dirty = true;
                }
            }
            "session.started" | "metrics" => {}
            _ => {}
        }
    }

    fn apply_audio(&mut self, t: &TelemetryAudio) {
        let key = t.source.as_str().to_string();
        let meter = self.audio.entry(key).or_default();
        meter.push_sample(self.now, t.at_ns, t.rms_dbfs, t.peak_dbfs);
        self.dirty = true;
    }

    fn apply_metrics(&mut self, m: &TelemetryMetrics) {
        self.metrics = Some(m.clone());
        self.metrics_history.push_back(m.clone());
        while self.metrics_history.len() > MAX_METRICS_HISTORY {
            self.metrics_history.pop_front();
        }
        self.dirty = true;
    }

    /// Append one line to the LOG pane tail. Timestamps are absolute
    /// wall-clock time so startup and session events share one clock.
    pub fn push_log(&mut self, kind: LogKind, text: impl Into<String>) {
        let at = if self.now > 0.0 { self.now } else { unix_now() };
        if self.log.len() >= MAX_LOG_LINES {
            self.log.pop_front();
        }
        self.log.push_back(LogEntry {
            at,
            kind,
            text: text.into(),
        });
        self.dirty = true;
    }

    fn apply_mouse(&mut self, action: MouseAction) {
        match action {
            MouseAction::ScrollUp => {
                self.viewport.follow = false;
                self.viewport.scroll_back = self.viewport.scroll_back.saturating_add(3);
            }
            MouseAction::ScrollDown => {
                self.viewport.scroll_back = self.viewport.scroll_back.saturating_sub(3);
                if self.viewport.scroll_back == 0 {
                    self.viewport.follow = true;
                }
            }
            MouseAction::Click(x, y) => {
                if let Some(hit) = self.layout_hit.clone() {
                    let inside = x >= hit.area.x
                        && x < hit.area.x.saturating_add(hit.area.width)
                        && y >= hit.area.y
                        && y < hit.area.y.saturating_add(hit.area.height);
                    if inside {
                        let row = (y - hit.area.y) as usize;
                        let seg = hit.line_to_seg.get(row).cloned().flatten();
                        match (&seg, &self.selected_segment) {
                            (Some(id), Some(sel)) if id == sel => self.selected_segment = None,
                            (Some(id), _) => self.selected_segment = Some(id.clone()),
                            (None, _) => self.selected_segment = None,
                        }
                    } else {
                        self.selected_segment = None;
                    }
                    self.invalidate_transcript();
                }
            }
        }
        self.dirty = true;
    }

    /// Speaker summary from final transcript intervals; diarization-off runs
    /// come back empty apart from the unknown bucket.
    pub fn speaker_stats(&self) -> Vec<SpeakerStat> {
        let mut order: Vec<String> = Vec::new();
        let mut by_key: HashMap<String, SpeakerStat> = HashMap::new();
        for (_, seg) in self.transcript.segments() {
            if !seg.text_final {
                continue;
            }
            let Some(label) = seg.speaker_display() else {
                continue;
            };
            let key = match seg.speaker.kind {
                crate::rpc::dto::SpeakerKind::Overlap => "__overlap".to_string(),
                _ => seg
                    .speaker
                    .speaker_ids
                    .first()
                    .cloned()
                    .unwrap_or_else(|| label.clone()),
            };
            let color = seg.speaker_color(&self.theme);
            let dur = (seg.time.end_ns - seg.time.start_ns).max(0) / 1_000_000_000;
            let entry = by_key.entry(key.clone()).or_insert_with(|| {
                order.push(key.clone());
                SpeakerStat {
                    label,
                    color,
                    talk_secs: 0,
                    last_end_ns: 0,
                    segments: 0,
                }
            });
            entry.talk_secs += dur as u64;
            entry.last_end_ns = entry.last_end_ns.max(seg.time.end_ns);
            entry.segments += 1;
        }
        order
            .into_iter()
            .map(|k| by_key.remove(&k).unwrap())
            .collect()
    }

    fn advance_meters(&mut self, now: f64) {
        for m in self.audio.values_mut() {
            let before = (m.display * 1000.0) as i64;
            m.advance(now);
            let after = (m.display * 1000.0) as i64;
            if before != after {
                self.dirty = true;
            }
        }
    }

    fn apply_snapshot(&mut self, snap: SnapshotResult) {
        self.generation = snap.generation;
        // Reflect the worker's own view of the session; a client that only
        // adopted events so far learns the authoritative state here.
        if self.session_id.is_none() {
            self.session_id = Some(snap.session_id.clone());
        }
        if matches!(self.phase, SessionPhase::Idle | SessionPhase::Starting) {
            self.phase = match snap.state.as_str() {
                "running" => SessionPhase::Running,
                "stopping" => SessionPhase::Stopping,
                "ended" => SessionPhase::Finished(Box::default()),
                _ => self.phase.clone(),
            };
        }
        // The snapshot is the authoritative retained tail: it replaces the
        // local transcript wholesale, and the delivery counter follows the
        // worker's view (it resets on generation changes during resync).
        self.last_delivery = snap.delivery_baseline;
        self.transcript.apply_snapshot(snap.segments);
        self.wrap_cache.clear();
        self.invalidate_transcript();
        self.needs_resync = false;
        self.dirty = true;
    }

    pub(crate) fn invalidate_transcript(&mut self) {
        self.transcript_epoch = self.transcript_epoch.wrapping_add(1);
    }

    pub(crate) fn cache_wrapped(&mut self, key: (String, i64, u16), lines: Vec<String>) {
        if self.wrap_cache.len() >= WRAP_CACHE_CAP {
            self.wrap_cache.clear();
        }
        self.wrap_cache.insert(key, lines);
    }

    pub fn insert_wrapped(&mut self, seg: &TranscriptSegment) {
        if self.wrap_width == 0 {
            return;
        }
        let key = (seg.id.clone(), seg.revision, self.wrap_width);
        if !self.wrap_cache.contains_key(&key) {
            let lines = self.layout_segment(seg);
            self.cache_wrapped(key, lines);
        }
    }

    fn layout_segment(&self, seg: &TranscriptSegment) -> Vec<String> {
        // Body lines only: the label (timestamp + badge + speaker) is rendered
        // separately by the transcript panel, so a label-prefixed cache entry
        // would duplicate the speaker name as the first body line.
        let width = self.wrap_width.max(1) as usize;
        let clean = crate::ui::sanitize_text(&seg.text);
        crate::ui::wrap_text(&clean, width)
    }

    fn apply_key(&mut self, action: crate::ui::keys::KeyAction) {
        use crate::ui::keys::KeyAction as K;
        match action {
            K::Quit => {
                if self.modal == Some(ModalKind::ConfirmQuit) {
                    self.quit_requested = true;
                } else {
                    self.modal = Some(ModalKind::ConfirmQuit);
                }
                self.dirty = true;
            }
            K::ForceQuit => self.quit_requested = true,
            K::Esc => {
                self.modal = None;
                self.dirty = true;
            }
            K::Help => {
                self.modal = Some(ModalKind::Help);
                self.dirty = true;
            }
            K::Diagnostics => {
                self.modal = Some(ModalKind::Diagnostics);
                self.dirty = true;
            }
            K::Assets => {
                self.modal = Some(ModalKind::Assets);
                self.dirty = true;
            }
            K::Sources => {
                self.modal = Some(ModalKind::Sources);
                self.modal_cursor = 0;
                self.dirty = true;
            }
            K::FollowToggle | K::FollowToggleAlt => {
                self.viewport.follow = !self.viewport.follow;
                if self.viewport.follow {
                    self.viewport.anchor = None;
                }
                self.dirty = true;
            }
            K::TranscriptFilter => self.cycle_transcript_filter(),
            K::ScrollUp => {
                self.viewport.follow = false;
                self.viewport.scroll_back = self.viewport.scroll_back.saturating_add(1);
                self.dirty = true;
            }
            K::ScrollDown => {
                self.viewport.scroll_back = self.viewport.scroll_back.saturating_sub(1);
                if self.viewport.scroll_back == 0 {
                    self.viewport.follow = true;
                }
                self.dirty = true;
            }
            K::PageUp => {
                self.viewport.follow = false;
                self.viewport.scroll_back = self.viewport.scroll_back.saturating_add(20);
                self.dirty = true;
            }
            K::PageDown => {
                self.viewport.scroll_back = self.viewport.scroll_back.saturating_sub(20);
                self.dirty = true;
            }
            K::Top => {
                self.viewport.follow = false;
                self.viewport.scroll_back = usize::MAX;
                self.dirty = true;
            }
            K::Bottom => {
                self.viewport.follow = true;
                self.viewport.scroll_back = 0;
                self.dirty = true;
            }
            K::Export => {}
            K::ModalNext => {
                self.modal_cursor = self.modal_cursor.saturating_add(1);
                self.dirty = true;
            }
            K::ModalPrev => {
                self.modal_cursor = self.modal_cursor.saturating_sub(1);
                self.dirty = true;
            }
            K::Confirm => {
                if self.modal == Some(ModalKind::Sources) && self.modal_cursor < self.sources.len()
                {
                    self.chosen_bundle = self.sources[self.modal_cursor].bundle_id.clone();
                    self.modal = None;
                    self.dirty = true;
                }
            }
            K::Noop => {}
        }
    }

    pub fn is_stale_audio(&self, source: &str) -> bool {
        self.audio
            .get(source)
            .map(|m| m.is_stale(self.now))
            .unwrap_or(true)
    }
}

pub fn route_label(selection: &crate::rpc::dto::CaptureSelection) -> String {
    use crate::rpc::dto::CaptureSelection;
    match selection {
        CaptureSelection::BundleId { bundle_id } => format!("app {bundle_id}"),
        CaptureSelection::ProcessIds { process_ids } => format!("pids {process_ids:?}"),
        CaptureSelection::SystemWide => "system-wide".to_string(),
        CaptureSelection::InputDevice { uid } => format!("device {uid}"),
        CaptureSelection::File { path, .. } => format!("file {path}"),
    }
}

pub fn transcript_width(term_w: u16, _term_h: u16) -> u16 {
    term_w.saturating_sub(4).max(8)
}

pub fn wrapped_len(
    cache: &HashMap<(String, i64, u16), Vec<String>>,
    seg: &TranscriptSegment,
    width: u16,
) -> usize {
    cache
        .get(&(seg.id.clone(), seg.revision, width))
        .map(|l| l.len())
        .unwrap_or_else(|| seg.text.width().div_ceil(width.max(1) as usize).max(1) + 1)
}
