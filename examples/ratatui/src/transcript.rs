//! Transcript reducer state: identity/revision versioning, tombstones,
//! stable sort, retention, gap markers.

use crate::rpc::dto::{AudioSourceKind, TranscriptSegment};
use std::collections::{BTreeMap, HashMap};

pub const MAX_SEGMENTS: usize = 1000;
pub const MAX_RETAINED_BYTES: usize = 8 * 1024 * 1024;
pub const MAX_MARKERS: usize = 128;

#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord)]
pub struct SortKey {
    pub start_ns: i64,
    pub source: AudioSourceKind,
    pub stream_id: String,
    pub id: String,
}

impl SortKey {
    pub fn of(seg: &TranscriptSegment) -> Self {
        SortKey {
            start_ns: seg.time.start_ns,
            source: seg.source,
            stream_id: seg.stream_id.clone(),
            id: seg.id.clone(),
        }
    }
}

#[derive(Debug, Clone)]
pub struct GapMarker {
    pub key: SortKey,
    pub label: String,
}

#[derive(Debug, Default)]
pub struct TranscriptStore {
    entries: BTreeMap<SortKey, TranscriptSegment>,
    by_id: HashMap<String, SortKey>,
    tombstones: HashMap<String, i64>,
    markers: Vec<GapMarker>,
    bytes: usize,
    pub evictions: u64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ApplyOutcome {
    Applied,
    IgnoredStale,
    IgnoredTombstoned,
    Truncated,
}

impl TranscriptStore {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn len(&self) -> usize {
        self.entries.len()
    }

    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }

    pub fn retained_bytes(&self) -> usize {
        self.bytes
    }

    pub fn get(&self, id: &str) -> Option<&TranscriptSegment> {
        self.by_id.get(id).and_then(|k| self.entries.get(k))
    }

    pub fn segments(&self) -> impl Iterator<Item = (&SortKey, &TranscriptSegment)> {
        self.entries.iter()
    }

    pub fn markers(&self) -> &[GapMarker] {
        &self.markers
    }

    pub fn apply_upsert(&mut self, seg: TranscriptSegment) -> ApplyOutcome {
        if let Some(&t) = self.tombstones.get(&seg.id) {
            if seg.revision <= t {
                return ApplyOutcome::IgnoredTombstoned;
            }
        }
        if let Some(key) = self.by_id.get(&seg.id) {
            if let Some(existing) = self.entries.get(key) {
                if seg.revision <= existing.revision {
                    return ApplyOutcome::IgnoredStale;
                }
            }
            if let Some(old) = self.entries.remove(key) {
                self.bytes = self.bytes.saturating_sub(old.estimated_bytes());
            }
            self.by_id.remove(&seg.id);
        }
        let key = SortKey::of(&seg);
        self.bytes += seg.estimated_bytes();
        self.by_id.insert(seg.id.clone(), key.clone());
        self.entries.insert(key, seg);
        self.enforce_retention()
    }

    pub fn apply_remove(&mut self, id: &str, revision: i64) -> ApplyOutcome {
        if let Some(&t) = self.tombstones.get(id) {
            if revision <= t {
                return ApplyOutcome::IgnoredTombstoned;
            }
        }
        self.tombstones.insert(id.to_string(), revision);
        if let Some(key) = self.by_id.remove(id) {
            if let Some(old) = self.entries.remove(&key) {
                self.bytes = self.bytes.saturating_sub(old.estimated_bytes());
                return ApplyOutcome::Applied;
            }
        }
        ApplyOutcome::Applied
    }

    pub fn add_marker(&mut self, key: SortKey, label: String) {
        self.markers.push(GapMarker { key, label });
        self.markers.sort_by(|a, b| a.key.cmp(&b.key));
        if self.markers.len() > MAX_MARKERS {
            let drop_n = self.markers.len() - MAX_MARKERS;
            self.markers.drain(..drop_n);
        }
    }

    pub fn apply_snapshot(&mut self, segments: Vec<TranscriptSegment>) {
        self.entries.clear();
        self.by_id.clear();
        self.tombstones.clear();
        self.markers.clear();
        self.bytes = 0;
        self.evictions = 0;
        for seg in segments {
            self.apply_upsert(seg);
        }
    }

    fn enforce_retention(&mut self) -> ApplyOutcome {
        let mut truncated = false;
        while self.entries.len() > MAX_SEGMENTS || self.bytes > MAX_RETAINED_BYTES {
            let Some((key, seg)) = self
                .entries
                .iter()
                .next()
                .map(|(k, v)| (k.clone(), v.clone()))
            else {
                break;
            };
            self.bytes = self.bytes.saturating_sub(seg.estimated_bytes());
            self.tombstones.insert(seg.id.clone(), seg.revision);
            self.by_id.remove(&seg.id);
            self.entries.remove(&key);
            self.evictions += 1;
            truncated = true;
        }
        if truncated {
            ApplyOutcome::Truncated
        } else {
            ApplyOutcome::Applied
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::rpc::dto::{SpeakerAttribution, SpeakerKind, TimeSpan};

    fn seg(id: &str, revision: i64, start_ns: i64, text: &str) -> TranscriptSegment {
        TranscriptSegment {
            id: id.to_string(),
            revision,
            session_id: "s".to_string(),
            source: AudioSourceKind::Remote,
            stream_id: "st".to_string(),
            stream_epoch: 0,
            time: TimeSpan {
                start_ns,
                end_ns: start_ns + 1_000_000_000,
            },
            locale: "ja-JP".to_string(),
            text: text.to_string(),
            words: None,
            speaker: SpeakerAttribution {
                kind: SpeakerKind::Identified,
                speaker_ids: vec!["S1".to_string()],
                confidence: None,
                display_name: None,
            },
            text_final: false,
            speaker_final: false,
        }
    }

    #[test]
    fn upsert_full_replacement_and_stale_ignore() {
        let mut store = TranscriptStore::new();
        assert_eq!(
            store.apply_upsert(seg("a", 1, 0, "one")),
            ApplyOutcome::Applied
        );
        assert_eq!(
            store.apply_upsert(seg("a", 2, 0, "one two")),
            ApplyOutcome::Applied
        );
        assert_eq!(
            store.apply_upsert(seg("a", 1, 0, "stale")),
            ApplyOutcome::IgnoredStale
        );
        assert_eq!(store.get("a").unwrap().text, "one two");
        assert_eq!(store.len(), 1);
    }

    #[test]
    fn tombstone_blocks_old_partial_revival() {
        let mut store = TranscriptStore::new();
        store.apply_upsert(seg("a", 1, 0, "partial"));
        store.apply_remove("a", 2);
        assert_eq!(
            store.apply_upsert(seg("a", 2, 0, "late partial")),
            ApplyOutcome::IgnoredTombstoned
        );
        assert_eq!(
            store.apply_upsert(seg("a", 3, 0, "newer")),
            ApplyOutcome::Applied
        );
        assert_eq!(store.get("a").unwrap().text, "newer");
    }

    #[test]
    fn start_time_change_moves_key() {
        let mut store = TranscriptStore::new();
        store.apply_upsert(seg("a", 1, 0, "x"));
        store.apply_upsert(seg("b", 1, 1_000_000_000, "y"));
        store.apply_upsert(seg("a", 2, 2_000_000_000, "x"));
        let order: Vec<&str> = store.segments().map(|(_, s)| s.id.as_str()).collect();
        assert_eq!(order, vec!["b", "a"]);
    }

    #[test]
    fn retention_drops_oldest_and_tombstones() {
        let mut store = TranscriptStore::new();
        for i in 0..(MAX_SEGMENTS + 5) {
            store.apply_upsert(seg(&format!("s{i}"), 1, i as i64, "t"));
        }
        assert_eq!(store.len(), MAX_SEGMENTS);
        assert!(store.evictions >= 5);
        assert!(store.get("s0").is_none());
        assert!(store.get(&format!("s{}", MAX_SEGMENTS + 4)).is_some());
        assert_eq!(
            store.apply_upsert(seg("s0", 1, 0, "revived")),
            ApplyOutcome::IgnoredTombstoned
        );
        store.apply_upsert(seg("s0", 2, MAX_SEGMENTS as i64 + 100, "legit update"));
        assert_eq!(store.get("s0").unwrap().text, "legit update");
        assert!(store.len() <= MAX_SEGMENTS);
    }

    #[test]
    fn snapshot_reset_replaces_state() {
        let mut store = TranscriptStore::new();
        store.apply_upsert(seg("a", 1, 0, "old"));
        store.apply_remove("b", 3);
        store.apply_snapshot(vec![seg("c", 1, 5, "snap")]);
        assert_eq!(store.len(), 1);
        assert!(store.get("a").is_none());
        assert_eq!(
            store.apply_upsert(seg("b", 3, 9, "replay after snapshot")),
            ApplyOutcome::Applied
        );
    }
}
