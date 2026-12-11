//! Minimal config file at `$XDG_CONFIG_HOME|~/.config/shiina/config.toml`.

use std::path::PathBuf;

use crate::theme::ThemeChoice;

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Config {
    pub theme: Option<ThemeChoice>,
}

pub fn config_path() -> Option<PathBuf> {
    if let Ok(xdg) = std::env::var("XDG_CONFIG_HOME") {
        if !xdg.is_empty() {
            return Some(PathBuf::from(xdg).join("shiina").join("config.toml"));
        }
    }
    std::env::var("HOME")
        .ok()
        .filter(|h| !h.is_empty())
        .map(|h| {
            PathBuf::from(h)
                .join(".config")
                .join("shiina")
                .join("config.toml")
        })
}

pub fn parse(text: &str) -> Result<Config, String> {
    let mut cfg = Config::default();
    for (n, raw) in text.lines().enumerate() {
        let line = raw.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        let Some((key, value)) = line.split_once('=') else {
            return Err(format!("config line {}: expected key = value", n + 1));
        };
        let key = key.trim();
        let value = value.trim();
        let value = if let Some(rest) = value.strip_prefix('"') {
            rest.split('"').next().unwrap_or(rest)
        } else {
            value.split('#').next().unwrap_or("").trim()
        };
        if key == "theme" {
            cfg.theme = Some(
                ThemeChoice::parse(value)
                    .ok_or_else(|| format!("config line {}: unknown theme '{value}'", n + 1))?,
            );
        }
    }
    Ok(cfg)
}

pub fn load() -> Result<Config, String> {
    match config_path() {
        Some(path) if path.exists() => {
            let text = std::fs::read_to_string(&path)
                .map_err(|e| format!("cannot read {}: {e}", path.display()))?;
            parse(&text)
        }
        _ => Ok(Config::default()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_theme_and_ignores_unknown_keys() {
        let cfg = parse("# comment\n\ntheme = \"mocha\"\nfuture_key = 3\n").unwrap();
        assert_eq!(cfg.theme, Some(ThemeChoice::Mocha));
    }

    #[test]
    fn parses_bare_values_and_comments() {
        let cfg = parse("theme = latte # trailing\n").unwrap();
        assert_eq!(cfg.theme, Some(ThemeChoice::Latte));
    }

    #[test]
    fn rejects_malformed_and_unknown_theme() {
        assert!(parse("no_equals_here\n").is_err());
        assert!(parse("theme = \"nord\"\n").is_err());
    }

    #[test]
    fn empty_text_is_default() {
        assert_eq!(parse("").unwrap(), Config::default());
    }
}
