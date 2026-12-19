//! Pure animation math: attack/release smoothing, peak hold, stale decay,
//! ribbon rendering. All functions take explicit `now` seconds so tests can
//! drive a fake clock.

use std::collections::VecDeque;
use unicode_width::UnicodeWidthStr;

pub const HISTORY_LEN: usize = 128;
pub const ATTACK_TAU_S: f64 = 0.040;
pub const RELEASE_TAU_S: f64 = 0.180;
pub const PEAK_HOLD_S: f64 = 0.300;
pub const STALE_AFTER_S: f64 = 1.0;
pub const MAX_DT_S: f64 = 0.250;
pub const DBFS_FLOOR: f64 = -60.0;

#[derive(Debug, Clone)]
pub struct AudioMeter {
    pub target: f64,
    pub display: f64,
    pub peak: f64,
    pub peak_hold_until: Option<f64>,
    /// Latest finite RMS reading in dBFS, kept for the numeric readout.
    pub last_rms_dbfs: Option<f64>,
    /// Sticky: once the signal touches full scale, keep the clip flag until
    /// the meter is reset with a new session.
    pub clipped: bool,
    pub last_sample_now: Option<f64>,
    pub last_at_ns: Option<i64>,
    pub history: VecDeque<f64>,
}

impl Default for AudioMeter {
    fn default() -> Self {
        AudioMeter {
            target: 0.0,
            display: 0.0,
            peak: 0.0,
            peak_hold_until: None,
            last_rms_dbfs: None,
            clipped: false,
            last_sample_now: None,
            last_at_ns: None,
            history: VecDeque::with_capacity(HISTORY_LEN),
        }
    }
}

/// Map dBFS to 0..1; `None`/invalid values have no level here. A received
/// telemetry frame with `None` means silence and is handled by `push_sample`.
pub fn map_dbfs(db: Option<f64>) -> Option<f64> {
    match db {
        Some(d) if d.is_finite() && (-120.0..=0.0).contains(&d) => {
            Some(((d.clamp(DBFS_FLOOR, 0.0) - DBFS_FLOOR) / -DBFS_FLOOR).clamp(0.0, 1.0))
        }
        _ => None,
    }
}

impl AudioMeter {
    /// Record a new telemetry sample (out-of-order / duplicate atNs ignored).
    pub fn push_sample(
        &mut self,
        now: f64,
        at_ns: i64,
        rms_dbfs: Option<f64>,
        peak_dbfs: Option<f64>,
    ) {
        if let Some(last) = self.last_at_ns {
            if at_ns <= last {
                return;
            }
        }
        self.last_at_ns = Some(at_ns);
        self.last_sample_now = Some(now);
        // A received telemetry frame with nil/out-of-range RMS means silence,
        // not a missing sample: drive the meter to zero instead of holding
        // the previous level forever while silent frames keep arriving.
        let level = map_dbfs(rms_dbfs).unwrap_or(0.0);
        self.target = level;
        self.last_rms_dbfs = rms_dbfs.filter(|db| db.is_finite() && *db >= DBFS_FLOOR);
        self.history.push_back(level);
        while self.history.len() > HISTORY_LEN {
            self.history.pop_front();
        }
        if let Some(p) = map_dbfs(peak_dbfs) {
            if p >= self.peak || self.peak_hold_until.is_none_or(|h| now >= h) {
                self.peak = p;
            }
            if p >= 0.995 {
                self.clipped = true;
            }
            self.peak_hold_until = Some(now + PEAK_HOLD_S);
        }
    }

    /// Advance the display toward the target; decays to zero when stale and
    /// runs peak decay. Called once per render tick, not per sample.
    pub fn advance(&mut self, now: f64) {
        let dt = match self.last_sample_now {
            Some(last) => (now - last).clamp(0.0, MAX_DT_S),
            None => 0.0,
        };
        let stale = self
            .last_sample_now
            .is_none_or(|last| now - last > STALE_AFTER_S);
        let target = if stale { 0.0 } else { self.target };
        if target > self.display {
            self.display += (target - self.display) * (1.0 - (-dt / ATTACK_TAU_S).exp());
        } else {
            self.display += (target - self.display) * (1.0 - (-dt / RELEASE_TAU_S).exp());
        }
        if self.peak_hold_until.is_some_and(|h| now > h) {
            self.peak = (self.peak - 0.02).max(self.display);
        }
        if stale {
            self.peak = (self.peak - 0.02).max(0.0);
        }
    }

    pub fn is_stale(&self, now: f64) -> bool {
        self.last_sample_now
            .is_none_or(|last| now - last > STALE_AFTER_S)
    }
}

const RIBBON_CHARS: [char; 9] = [' ', '▁', '▂', '▃', '▄', '▅', '▆', '▇', '█'];

/// Render the amplitude ribbon from history plus the interpolated current
/// value. Static full-height meter when reduced motion is on.
pub fn render_ribbon(m: &AudioMeter, width: usize, reduced_motion: bool, now: f64) -> String {
    let width = width.max(1);
    if reduced_motion {
        let filled = (m.display * width as f64).round() as usize;
        let mut s = String::new();
        for i in 0..width {
            s.push(if i < filled { '█' } else { ' ' });
        }
        return s;
    }
    let hist_len = m.history.len();
    let mut cells: Vec<f64> = Vec::with_capacity(width);
    if hist_len == 0 {
        cells.resize(width, 0.0);
    } else {
        for c in 0..width {
            let idx = (c * hist_len) / width;
            cells.push(m.history[idx]);
        }
        let last = *cells.last().unwrap();
        let cur = m.display.max(last);
        *cells.last_mut().unwrap() = cur;
    }
    let stale = m.is_stale(now);
    let scale = if stale { 0.0 } else { 1.0 };
    let mut s = String::new();
    for v in cells {
        let level = ((v * scale) * (RIBBON_CHARS.len() - 1) as f64).round() as usize;
        s.push(RIBBON_CHARS[level.min(RIBBON_CHARS.len() - 1)]);
    }
    s
}

pub fn display_width(s: &str) -> usize {
    s.width()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn meter() -> AudioMeter {
        AudioMeter::default()
    }

    #[test]
    fn dbfs_mapping_clamps_and_rejects_invalid() {
        assert_eq!(map_dbfs(Some(0.0)), Some(1.0));
        assert_eq!(map_dbfs(Some(-60.0)), Some(0.0));
        assert_eq!(map_dbfs(Some(-18.0)), Some(0.7));
        assert_eq!(map_dbfs(Some(-120.0)), Some(0.0));
        assert_eq!(map_dbfs(Some(5.0)), None);
        assert_eq!(map_dbfs(Some(f64::NAN)), None);
        assert_eq!(map_dbfs(None), None);
    }

    #[test]
    fn out_of_order_samples_ignored() {
        let mut m = meter();
        m.push_sample(1.0, 200, Some(-20.0), None);
        m.push_sample(1.1, 100, Some(-10.0), None);
        assert_eq!(m.last_at_ns, Some(200));
        assert_eq!(m.history.len(), 1);
    }

    #[test]
    fn attack_faster_than_release() {
        let mut up = meter();
        up.push_sample(0.0, 0, Some(-6.0), None);
        up.advance(0.1);
        let after_attack = up.display;
        let mut down = meter();
        down.display = 1.0;
        down.target = 0.0;
        down.last_sample_now = Some(0.0);
        down.advance(0.1);
        let after_release = down.display;
        assert!(
            after_attack > 0.3,
            "attack should close most of the gap: {after_attack}"
        );
        assert!(
            (1.0 - after_release) < after_attack,
            "release travel {amount:.3} should be less than attack travel {after_attack:.3}",
            amount = 1.0 - after_release
        );
    }

    #[test]
    fn silent_samples_release_the_meter() {
        let mut m = meter();
        m.push_sample(0.0, 0, Some(-6.0), Some(-3.0));
        m.advance(0.1);
        assert!(m.display > 0.5);
        m.push_sample(1.0, 1, None, None);
        assert_eq!(m.target, 0.0, "silence must clear the target");
        assert!(
            m.last_rms_dbfs.is_none(),
            "silence must not keep the previous dBFS readout"
        );
        for i in 0..10 {
            m.advance(1.2 + f64::from(i) * 0.1);
        }
        assert!(
            m.display < 0.05,
            "silent telemetry must release the bar: {}",
            m.display
        );
    }

    #[test]
    fn stale_decays_to_zero() {
        let mut m = meter();
        m.push_sample(0.0, 0, Some(-6.0), None);
        m.advance(0.1);
        assert!(m.display > 0.5);
        for i in 0..40 {
            m.advance(1.0 + i as f64 * 0.1);
        }
        assert!(m.is_stale(1.5));
        assert!(m.display < 0.01, "stale display should reach zero");
    }

    #[test]
    fn peak_holds_then_decays() {
        let mut m = meter();
        m.push_sample(0.0, 0, Some(-12.0), Some(-6.0));
        assert_eq!(m.peak, 0.9);
        m.advance(0.2);
        assert_eq!(m.peak, 0.9);
        m.advance(0.5);
        assert!(m.peak < 0.9, "peak should decay after hold window");
    }

    #[test]
    fn ribbon_width_and_reduced_motion() {
        let mut m = meter();
        m.push_sample(0.0, 0, Some(-30.0), None);
        m.advance(0.05);
        let ribbon = render_ribbon(&m, 10, false, 0.05);
        assert_eq!(ribbon.chars().count(), 10);
        let static_bar = render_ribbon(&m, 10, true, 0.05);
        assert_eq!(static_bar.chars().count(), 10);
        assert!(static_bar.chars().all(|c| c == '█' || c == ' '));
    }

    #[test]
    fn history_bounded() {
        let mut m = meter();
        for i in 0..300 {
            m.push_sample(i as f64, i * 50, Some(-20.0), None);
        }
        assert_eq!(m.history.len(), HISTORY_LEN);
    }
}
