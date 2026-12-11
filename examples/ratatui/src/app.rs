//! Application state and the reducer: a single owner of all mutable TUI state.

use crate::animation::AudioMeter;
use crate::rpc::dto::{
    Capabilities, EndedPayload, SessionConfig, SnapshotResult, TelemetryAudio, TelemetryMetrics,
    TranscriptSegment, WarningPayload,
};
use crate::rpc::{client::TelemetrySlot, dto::SourceRecord};
use crate::transcript::{SortKey, TranscriptStore};
use std::collections::{BTreeMap, HashMap, VecDeque};
use unicode_width::UnicodeWidthStr;

pub const MAX_WARNINGS: usize = 100;
pub const STALE_AUDIO_WARN_MS: i64 = 1_000;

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

#[derive(Debug)]
pub struct AppState {
    pub locale: String,
    pub reduced_motion: bool,
    pub fps: u32,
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
    pub warnings: WarningLog,
    pub gap_count: u64,
    pub viewport: ViewportState,
    pub modal: Option<ModalKind>,
    pub modal_cursor: usize,
    pub export_result: Option<ExportResultView>,
    pub stderr_tail: Vec<String>,
    pub stderr_totals: (u64, u64),
    pub wrap_width: u16,
    pub wrap_cache: HashMap<(String, i64, u16), Vec<String>>,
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
    Tick(f64),
    Resized {
        width: u16,
        height: u16,
    },
}

impl AppState {
    pub fn new(locale: String, reduced_motion: bool, fps: u32) -> Self {
        AppState {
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
            warnings: WarningLog::default(),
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
            session_start_wall: None,
            now: 0.0,
            dirty: true,
            quit_requested: false,
        }
    }

    pub fn reduce(&mut self, ev: UiEvent) {
        match ev {
            UiEvent::HandshakeOk { mock, caps } => {
                self.conn = ConnState::Ready;
                self.mock = mock;
                self.caps = Some(caps);
                self.dirty = true;
            }
            UiEvent::HandshakeFailed(reason) => {
                self.conn = ConnState::Failed(reason);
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
                self.phase = SessionPhase::Starting;
                self.dirty = true;
            }
            UiEvent::SessionEvent(env) => self.apply_session_event(env),
            UiEvent::Telemetry(t) => self.apply_audio(&t),
            UiEvent::Metrics(m) => {
                self.metrics = Some(m);
                self.dirty = true;
            }
            UiEvent::TelemetrySlot(slot) => {
                if let Some(a) = slot.audio {
                    self.apply_audio(&a);
                }
                if let Some(m) = slot.metrics {
                    self.metrics = Some(m);
                    self.dirty = true;
                }
            }
            UiEvent::Sources(list) => {
                self.sources = list;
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
                }
                self.dirty = true;
            }
            UiEvent::Snapshot(snap) => self.apply_snapshot(snap),
            UiEvent::Export(res) => {
                self.export_result = Some(res);
                self.modal = Some(ModalKind::ExportResult);
                self.dirty = true;
            }
            UiEvent::StderrTail(tail, totals) => {
                self.stderr_tail = tail;
                self.stderr_totals = totals;
                self.dirty = true;
            }
            UiEvent::WorkerExited(code) => {
                self.conn = ConnState::Failed(format!("worker exited with code {code}"));
                self.dirty = true;
            }
            UiEvent::Key(action) => self.apply_key(action),
            UiEvent::Tick(now) => {
                self.now = now;
                self.advance_meters(now);
            }
            UiEvent::Resized { width, height } => {
                self.wrap_width = transcript_width(width, height);
                self.wrap_cache.clear();
                self.dirty = true;
            }
        }
    }

    fn apply_session_event(&mut self, env: crate::rpc::dto::SessionEventEnvelope) {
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
                    self.dirty = true;
                }
            }
            "warning" => {
                if let Some(p) = ev.as_warning() {
                    self.warnings.push(p);
                    self.dirty = true;
                }
            }
            "error" => {
                if let Some(p) = ev.as_error() {
                    if p.fatal {
                        self.phase = SessionPhase::Failed(format!("{}: {}", p.code, p.message));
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
        self.last_delivery = snap.delivery_baseline;
        self.transcript.apply_snapshot(snap.segments);
        self.wrap_cache.clear();
        self.needs_resync = false;
        self.dirty = true;
    }

    pub fn insert_wrapped(&mut self, seg: &TranscriptSegment) {
        if self.wrap_width == 0 {
            return;
        }
        let key = (seg.id.clone(), seg.revision, self.wrap_width);
        if !self.wrap_cache.contains_key(&key) {
            let lines = self.layout_segment(seg);
            self.wrap_cache.insert(key, lines);
        }
    }

    fn layout_segment(&self, seg: &TranscriptSegment) -> Vec<String> {
        let width = self.wrap_width.max(1) as usize;
        let label = seg.speaker_label();
        let mut out = vec![label];
        let clean = crate::ui::sanitize_text(&seg.text);
        out.extend(crate::ui::wrap_text(&clean, width.saturating_sub(2)));
        out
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
            K::Start => {}
            K::Stop => {}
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
