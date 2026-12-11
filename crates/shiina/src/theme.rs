//! Semantic color theme: Catppuccin Mocha (dark) and Latte (light).
//!
//! Every UI color comes from a semantic role on [`Theme`]; hardcoded
//! `Color::Cyan`-style values are banned outside this module. Theme selection:
//! `--theme` flag > `SHIINA_THEME` env > config file > auto-detect
//! (macOS interface style → COLORFGBG → Mocha fallback).

use ratatui::style::Color;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ThemeChoice {
    Auto,
    Mocha,
    Latte,
}

impl ThemeChoice {
    pub fn parse(s: &str) -> Option<Self> {
        match s {
            "auto" => Some(ThemeChoice::Auto),
            "mocha" => Some(ThemeChoice::Mocha),
            "latte" => Some(ThemeChoice::Latte),
            _ => None,
        }
    }

    pub const ALL: [&'static str; 3] = ["auto", "mocha", "latte"];
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Theme {
    pub name: &'static str,

    pub bg: Color,
    pub fg: Color,
    pub bg_alt: Color,
    pub surface: Color,
    pub surface_alt: Color,
    pub dim: Color,
    pub faint: Color,

    pub border: Color,
    pub border_active: Color,
    pub accent: Color,
    pub selection_bg: Color,
    pub selection_fg: Color,

    pub ok: Color,
    pub warn: Color,
    pub error: Color,

    pub meter_sys: Color,
    pub meter_mic: Color,
    pub meter_low: Color,
    pub meter_mid: Color,
    pub meter_high: Color,
    pub clipping: Color,
    pub peak_hold: Color,
    pub stale: Color,
    /// Level chart area fill under the RMS line (dim surface on both themes).
    pub level_fill: Color,

    pub header_fg: Color,
    pub header_bg: Color,
    pub header_sim_fg: Color,
    pub header_sim_bg: Color,

    // Source badges on the wire map remote→SYS, microphone→MIC, file→FILE.
    pub badge_sys_fg: Color,
    pub badge_sys_bg: Color,
    pub badge_mic_fg: Color,
    pub badge_mic_bg: Color,
    pub badge_file_fg: Color,
    pub badge_file_bg: Color,

    pub speaker_palette: [Color; 4],
    pub speaker_self: Color,
    pub speaker_unknown: Color,
    pub speaker_overlap: Color,

    pub animation_fg: Color,
}

const fn rgb(hex: u32) -> Color {
    Color::Rgb(
        ((hex >> 16) & 0xff) as u8,
        ((hex >> 8) & 0xff) as u8,
        (hex & 0xff) as u8,
    )
}

impl Theme {
    pub const fn mocha() -> Self {
        Theme {
            name: "mocha",
            bg: rgb(0x1e1e2e),
            fg: rgb(0xcdd6f4),
            bg_alt: rgb(0x181825),
            surface: rgb(0x313244),
            surface_alt: rgb(0x45475a),
            dim: rgb(0xa6adc8),
            faint: rgb(0x6c7086),
            border: rgb(0x45475a),
            border_active: rgb(0xb4befe),
            accent: rgb(0xb4befe),
            selection_bg: rgb(0x585b70),
            selection_fg: rgb(0xcdd6f4),
            ok: rgb(0xa6e3a1),
            warn: rgb(0xf9e2af),
            error: rgb(0xf38ba8),
            meter_sys: rgb(0x74c7ec),
            meter_mic: rgb(0x94e2d5),
            meter_low: rgb(0x94e2d5),
            meter_mid: rgb(0xf9e2af),
            meter_high: rgb(0xfab387),
            clipping: rgb(0xf38ba8),
            peak_hold: rgb(0xf5e0dc),
            stale: rgb(0x6c7086),
            level_fill: rgb(0x3a3e54),
            header_fg: rgb(0x11111b),
            header_bg: rgb(0xb4befe),
            header_sim_fg: rgb(0x11111b),
            header_sim_bg: rgb(0xfab387),
            badge_sys_fg: rgb(0x11111b),
            badge_sys_bg: rgb(0x74c7ec),
            badge_mic_fg: rgb(0x11111b),
            badge_mic_bg: rgb(0x94e2d5),
            badge_file_fg: rgb(0xcdd6f4),
            badge_file_bg: rgb(0x585b70),
            speaker_palette: [rgb(0x89b4fa), rgb(0xfab387), rgb(0xa6e3a1), rgb(0xcba6f7)],
            speaker_self: rgb(0x89dceb),
            speaker_unknown: rgb(0x7f849c),
            speaker_overlap: rgb(0xeba0ac),
            animation_fg: rgb(0xcdd6f4),
        }
    }

    pub const fn latte() -> Self {
        Theme {
            name: "latte",
            bg: rgb(0xeff1f5),
            fg: rgb(0x4c4f69),
            bg_alt: rgb(0xe6e9ef),
            surface: rgb(0xccd0da),
            surface_alt: rgb(0xbcc0cc),
            dim: rgb(0x6c6f85),
            faint: rgb(0x9ca0b0),
            border: rgb(0xbcc0cc),
            border_active: rgb(0x7287fd),
            accent: rgb(0x7287fd),
            selection_bg: rgb(0xacb0be),
            selection_fg: rgb(0x4c4f69),
            ok: rgb(0x40a02b),
            warn: rgb(0xdf8e1d),
            error: rgb(0xd20f39),
            meter_sys: rgb(0x209fb5),
            meter_mic: rgb(0x179299),
            meter_low: rgb(0x179299),
            meter_mid: rgb(0xdf8e1d),
            meter_high: rgb(0xfe640b),
            clipping: rgb(0xd20f39),
            peak_hold: rgb(0xdc8a78),
            stale: rgb(0x9ca0b0),
            level_fill: rgb(0xcdd2dc),
            header_fg: rgb(0xdce0e8),
            header_bg: rgb(0x7287fd),
            header_sim_fg: rgb(0xdce0e8),
            header_sim_bg: rgb(0xfe640b),
            badge_sys_fg: rgb(0xdce0e8),
            badge_sys_bg: rgb(0x209fb5),
            badge_mic_fg: rgb(0xdce0e8),
            badge_mic_bg: rgb(0x179299),
            badge_file_fg: rgb(0x4c4f69),
            badge_file_bg: rgb(0xacb0be),
            speaker_palette: [rgb(0x1e66f5), rgb(0xfe640b), rgb(0x40a02b), rgb(0x8839ef)],
            speaker_self: rgb(0x04a5e5),
            speaker_unknown: rgb(0x8c8fa1),
            speaker_overlap: rgb(0xe64553),
            animation_fg: rgb(0x4c4f69),
        }
    }

    pub fn from_choice(choice: ThemeChoice) -> Self {
        match choice {
            ThemeChoice::Mocha => Theme::mocha(),
            ThemeChoice::Latte | ThemeChoice::Auto => Theme::latte(),
        }
    }

    /// Deterministic speaker color from a speaker id, cycling the theme
    /// palette. S1/S2 stay first/second for the common two-speaker case.
    pub fn speaker_color(&self, id: &str) -> Color {
        if id == "S1" {
            return self.speaker_palette[0];
        }
        if id == "S2" {
            return self.speaker_palette[1];
        }
        let h: u64 = id.bytes().map(|b| b as u64).sum();
        self.speaker_palette[(h as usize) % self.speaker_palette.len()]
    }
}

/// Pure auto-detection from already-read inputs; I/O lives in [`auto_detect`].
/// `interface_style` is the stdout of `defaults read -g AppleInterfaceStyle`
/// (present only in dark mode), `colorfgbg` the COLORFGBG env value.
pub fn detect_from(interface_style: Option<&str>, colorfgbg: Option<&str>) -> ThemeChoice {
    match interface_style {
        Some(s) if s.contains("Dark") => return ThemeChoice::Mocha,
        Some(_) => return ThemeChoice::Latte,
        None => {}
    }
    if let Some(v) = colorfgbg {
        if let Some(bg) = v
            .rsplit(';')
            .next()
            .and_then(|b| b.trim().parse::<i64>().ok())
        {
            return if bg >= 8 {
                ThemeChoice::Latte
            } else {
                ThemeChoice::Mocha
            };
        }
    }
    ThemeChoice::Mocha
}

/// Read macOS appearance; `Err` when light mode (key absent) or non-macOS.
fn read_interface_style() -> std::io::Result<String> {
    let out = std::process::Command::new("defaults")
        .args(["read", "-g", "AppleInterfaceStyle"])
        .stderr(std::process::Stdio::null())
        .output()?;
    if out.status.success() {
        Ok(String::from_utf8_lossy(&out.stdout).trim().to_string())
    } else {
        // Exit non-zero when the key is absent = light mode.
        Err(std::io::Error::other("AppleInterfaceStyle not set"))
    }
}

pub fn auto_detect() -> ThemeChoice {
    let style = read_interface_style().ok();
    let colorfgbg = std::env::var("COLORFGBG").ok();
    detect_from(style.as_deref(), colorfgbg.as_deref())
}

/// Resolve the theme: CLI flag > env > config > auto.
pub fn resolve(
    cli: Option<ThemeChoice>,
    env: Option<&str>,
    config: Option<ThemeChoice>,
) -> Result<Theme, String> {
    let unknown = |s: &str| format!("unknown theme '{s}'; choose one of {:?}", ThemeChoice::ALL);
    let choice = if let Some(c) = cli {
        c
    } else if let Some(v) = env {
        ThemeChoice::parse(v).ok_or_else(|| unknown(v))?
    } else if let Some(c) = config {
        c
    } else {
        auto_detect()
    };
    Ok(match choice {
        ThemeChoice::Mocha => Theme::mocha(),
        ThemeChoice::Latte => Theme::latte(),
        ThemeChoice::Auto => Theme::from_choice(auto_detect()),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn palettes_are_dark_and_light() {
        let m = Theme::mocha();
        let l = Theme::latte();
        // Mocha bg is dark, Latte bg is light.
        // Mocha bg is dark, Latte bg is light; both themes set Rgb colors.
        if let Color::Rgb(r, g, b) = m.bg {
            let sum = r as u32 + g as u32 + b as u32;
            assert!(sum < 200, "mocha bg must be dark: {sum}");
        } else {
            panic!("mocha bg must be Rgb");
        }
        if let Color::Rgb(r, g, b) = l.bg {
            let sum = r as u32 + g as u32 + b as u32;
            assert!(sum > 500, "latte bg must be light: {sum}");
        } else {
            panic!("latte bg must be Rgb");
        }
        assert_eq!(m.name, "mocha");
        assert_eq!(l.name, "latte");
    }

    #[test]
    fn speaker_colors_are_stable_and_semantic() {
        let t = Theme::mocha();
        assert_eq!(t.speaker_color("S1"), t.speaker_palette[0]);
        assert_eq!(t.speaker_color("S2"), t.speaker_palette[1]);
        assert_eq!(t.speaker_color("S1"), t.speaker_color("S1"));
        let c = t.speaker_color("weird-id");
        assert!(t.speaker_palette.contains(&c));
    }

    #[test]
    fn parse_choices() {
        assert_eq!(ThemeChoice::parse("auto"), Some(ThemeChoice::Auto));
        assert_eq!(ThemeChoice::parse("mocha"), Some(ThemeChoice::Mocha));
        assert_eq!(ThemeChoice::parse("latte"), Some(ThemeChoice::Latte));
        assert_eq!(ThemeChoice::parse("nord"), None);
    }

    #[test]
    fn auto_detect_prefers_macos_style() {
        assert_eq!(detect_from(Some("Dark"), Some("15;0")), ThemeChoice::Mocha);
        // Light mode = key absent from defaults → Err(None at I/O layer); here
        // Some("") models an unexpected empty value → treat as light.
        assert_eq!(detect_from(Some(""), None), ThemeChoice::Latte);
    }

    #[test]
    fn auto_detect_falls_back_to_colorfgbg() {
        assert_eq!(detect_from(None, Some("15;0")), ThemeChoice::Mocha);
        assert_eq!(detect_from(None, Some("0;15")), ThemeChoice::Latte);
        assert_eq!(detect_from(None, Some("7")), ThemeChoice::Mocha);
        assert_eq!(detect_from(None, Some("8")), ThemeChoice::Latte);
    }

    #[test]
    fn auto_detect_final_fallback_is_mocha() {
        assert_eq!(detect_from(None, None), ThemeChoice::Mocha);
        assert_eq!(detect_from(None, Some("junk")), ThemeChoice::Mocha);
    }

    #[test]
    fn resolve_precedence_cli_env_config() {
        assert_eq!(
            resolve(
                Some(ThemeChoice::Latte),
                Some("mocha"),
                Some(ThemeChoice::Mocha)
            )
            .unwrap()
            .name,
            "latte"
        );
        assert_eq!(
            resolve(None, Some("mocha"), Some(ThemeChoice::Latte))
                .unwrap()
                .name,
            "mocha"
        );
        assert_eq!(
            resolve(None, None, Some(ThemeChoice::Latte)).unwrap().name,
            "latte"
        );
    }

    #[test]
    fn resolve_rejects_unknown_env() {
        let err = resolve(None, Some("nord"), None).unwrap_err();
        assert!(err.contains("unknown theme"));
    }
}
