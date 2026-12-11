//! CLI parsing without clap, per the SPEC_TUI option table.

use std::ffi::OsString;

use crate::theme::ThemeChoice;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SourceKind {
    Bundle(String),
    System,
    InputDevice(String),
    File(String),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum PaceKind {
    #[default]
    Realtime,
    AsFastAsPossible,
}

impl PaceKind {
    pub fn as_str(self) -> &'static str {
        match self {
            PaceKind::Realtime => "realtime",
            PaceKind::AsFastAsPossible => "asFastAsPossible",
        }
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct CliOptions {
    pub worker_path: Option<String>,
    pub theme: Option<ThemeChoice>,
    pub locale: String,
    pub source: Option<SourceKind>,
    pub pace: PaceKind,
    pub mic: Option<String>,
    pub diarization: String,
    pub no_save: bool,
    pub fps: u32,
    pub reduced_motion: bool,
}

impl Default for CliOptions {
    fn default() -> Self {
        CliOptions {
            worker_path: None,
            theme: None,
            locale: "ja-JP".to_string(),
            source: None,
            pace: PaceKind::Realtime,
            mic: None,
            diarization: "off".to_string(),
            no_save: false,
            fps: 30,
            reduced_motion: false,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CliError(pub String);

impl std::fmt::Display for CliError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{}", self.0)
    }
}

pub const USAGE: &str = "\
shiina -- Ratatui TUI for the tsumugi wire protocol v1

USAGE: shiina [--worker PATH] [OPTIONS]

OPTIONS:
  --worker PATH        Spawn PATH as the worker process (argv, no shell);
                       omitted: TSUMUGI_WORKER env, then a sibling
                       tsumugi-worker binary, then .build/release/, then PATH
  --theme THEME        auto (default) | mocha | latte; SHIINA_THEME env and
                       ~/.config/shiina/config.toml fill in below the flag
  --locale LOCALE      ja-JP (default) | en-US
  --app BUNDLE_ID      Capture an application by bundle ID
  --system             Capture the whole system
  --input-device UID   Capture an input device by UID
  --file PATH          Capture from an audio file
  --pace MODE          File input pace: realtime (default) | asFastAsPossible
  --mic UID            Microphone device UID, or \"default\"
  --diarization MODE   off (default) | streaming (experimental; speaker labels
                       and the Speakers panel enable only with this)
  --no-save            Disable session storage on the worker
  --fps N              Render rate: 15 | 30 | 60 (default 30)
  --reduced-motion     Disable pulse/gradient/blink animation
  -h, --help           Show this help
  --version            Show version

DEV: shiina-mock-worker (built with --features mock) is a --worker target;
drive it with TS_MOCK_SEED / TS_MOCK_SPEED / TS_MOCK_REPEAT env.
";

const FPS_CHOICES: [u32; 3] = [15, 30, 60];
const LOCALES: [&str; 2] = ["ja-JP", "en-US"];

pub fn parse<I: IntoIterator<Item = OsString>>(args: I) -> Result<CliOptions, CliError> {
    let argv: Vec<String> = args
        .into_iter()
        .map(|a| {
            a.into_string()
                .map_err(|_| CliError("non-UTF-8 argument".to_string()))
        })
        .collect::<Result<_, _>>()?;
    parse_str(&argv)
}

fn parse_str(argv: &[String]) -> Result<CliOptions, CliError> {
    let mut opts = CliOptions::default();
    let mut i = 0;
    let mut source_count = 0;
    while i < argv.len() {
        let arg = &argv[i];
        if i == 0 && !arg.starts_with('-') {
            i += 1;
            continue;
        }
        let need = |i: &mut usize, name: &str| -> Result<String, CliError> {
            *i += 1;
            argv.get(*i)
                .cloned()
                .ok_or_else(|| CliError(format!("{name} requires a value")))
        };
        match arg.as_str() {
            "-h" | "--help" => {
                print!("{USAGE}");
                std::process::exit(0);
            }
            "--version" => {
                println!("shiina {}", env!("CARGO_PKG_VERSION"));
                std::process::exit(0);
            }
            "--worker" => {
                opts.worker_path = Some(need(&mut i, "--worker")?);
            }
            "--theme" => {
                let v = need(&mut i, "--theme")?;
                opts.theme = Some(ThemeChoice::parse(&v).ok_or_else(|| {
                    CliError(format!(
                        "unsupported theme {v}; choose one of {:?}",
                        ThemeChoice::ALL
                    ))
                })?);
            }
            "--locale" => {
                let v = need(&mut i, "--locale")?;
                if !LOCALES.contains(&v.as_str()) {
                    return Err(CliError(format!(
                        "unsupported locale {v}; choose ja-JP or en-US"
                    )));
                }
                opts.locale = v;
            }
            "--app" => {
                opts.source = Some(SourceKind::Bundle(need(&mut i, "--app")?));
                source_count += 1;
            }
            "--system" => {
                opts.source = Some(SourceKind::System);
                source_count += 1;
            }
            "--input-device" => {
                opts.source = Some(SourceKind::InputDevice(need(&mut i, "--input-device")?));
                source_count += 1;
            }
            "--file" => {
                opts.source = Some(SourceKind::File(need(&mut i, "--file")?));
                source_count += 1;
            }
            "--pace" => {
                let v = need(&mut i, "--pace")?;
                opts.pace = match v.as_str() {
                    "realtime" => PaceKind::Realtime,
                    "asFastAsPossible" => PaceKind::AsFastAsPossible,
                    _ => {
                        return Err(CliError(format!(
                            "unsupported pace {v}; choose realtime or asFastAsPossible"
                        )))
                    }
                };
            }
            "--mic" => {
                opts.mic = Some(need(&mut i, "--mic")?);
            }
            "--diarization" => {
                let v = need(&mut i, "--diarization")?;
                if v != "off" && v != "streaming" {
                    return Err(CliError(format!(
                        "unsupported diarization mode {v}; choose off or streaming"
                    )));
                }
                opts.diarization = v;
            }
            "--no-save" => {
                opts.no_save = true;
            }
            "--fps" => {
                let v: u32 = need(&mut i, "--fps")?
                    .parse()
                    .map_err(|_| CliError(format!("--fps must be one of {FPS_CHOICES:?}")))?;
                if !FPS_CHOICES.contains(&v) {
                    return Err(CliError(format!("--fps must be one of {FPS_CHOICES:?}")));
                }
                opts.fps = v;
            }
            "--reduced-motion" => {
                opts.reduced_motion = true;
            }
            other => {
                return Err(CliError(format!("unknown option {other} (see --help)")));
            }
        }
        i += 1;
    }
    if source_count > 1 {
        return Err(CliError(
            "--app / --system / --input-device / --file are mutually exclusive".to_string(),
        ));
    }
    Ok(opts)
}

/// Worker discovery chain: explicit --worker, TSUMUGI_WORKER, a tsumugi-worker
/// next to this binary, .build/release next to cwd or the binary, then $PATH.
pub fn discover_worker(
    cli: Option<&str>,
    env: Option<&str>,
    exe_dir: Option<&std::path::Path>,
    cwd: Option<&std::path::Path>,
    path_var: Option<&str>,
) -> Option<(String, &'static str)> {
    if let Some(p) = cli {
        return Some((p.to_string(), "--worker"));
    }
    if let Some(p) = env {
        if !p.is_empty() {
            return Some((p.to_string(), "TSUMUGI_WORKER"));
        }
    }
    if let Some(dir) = exe_dir {
        let sibling = dir.join("tsumugi-worker");
        if sibling.is_file() {
            return Some((sibling.to_string_lossy().into_owned(), "sibling binary"));
        }
        for dir in dir.ancestors().skip(1) {
            let candidate = dir.join(".build/release/tsumugi-worker");
            if candidate.is_file() {
                return Some((candidate.to_string_lossy().into_owned(), ".build/release"));
            }
        }
    }
    if let Some(dir) = cwd {
        let candidate = dir.join(".build/release/tsumugi-worker");
        if candidate.is_file() {
            return Some((candidate.to_string_lossy().into_owned(), ".build/release"));
        }
    }
    if let Some(path) = path_var {
        for dir in std::env::split_paths(path) {
            let candidate = dir.join("tsumugi-worker");
            if candidate.is_file() {
                return Some((candidate.to_string_lossy().into_owned(), "PATH"));
            }
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    fn args(list: &[&str]) -> Vec<String> {
        list.iter().map(|s| s.to_string()).collect()
    }

    #[test]
    fn defaults() {
        let o = parse_str(&args(&[])).unwrap();
        assert_eq!(o.locale, "ja-JP");
        assert_eq!(o.fps, 30);
        assert_eq!(o.pace, PaceKind::Realtime);
        assert_eq!(o.worker_path, None);
        assert_eq!(o.theme, None);
        assert_eq!(o.diarization, "off");
    }

    #[test]
    fn parses_all_options() {
        let o = parse_str(&args(&[
            "--locale",
            "en-US",
            "--app",
            "com.example.app",
            "--pace",
            "asFastAsPossible",
            "--mic",
            "default",
            "--diarization",
            "streaming",
            "--no-save",
            "--fps",
            "60",
            "--reduced-motion",
            "--theme",
            "mocha",
            "--worker",
            "/bin/true",
        ]))
        .unwrap();
        assert_eq!(o.locale, "en-US");
        assert_eq!(o.source, Some(SourceKind::Bundle("com.example.app".into())));
        assert_eq!(o.pace, PaceKind::AsFastAsPossible);
        assert_eq!(o.mic, Some("default".into()));
        assert_eq!(o.diarization, "streaming");
        assert!(o.no_save);
        assert_eq!(o.fps, 60);
        assert!(o.reduced_motion);
        assert_eq!(o.theme, Some(ThemeChoice::Mocha));
        assert_eq!(o.worker_path, Some("/bin/true".into()));
    }

    #[test]
    fn rejects_removed_mock_flags() {
        assert!(parse_str(&args(&["--mock"])).is_err());
        assert!(parse_str(&args(&["--seed", "7"])).is_err());
        assert!(parse_str(&args(&["--speed", "4"])).is_err());
    }

    #[test]
    fn rejects_exclusive_sources() {
        let err = parse_str(&args(&["--system", "--app", "x"])).unwrap_err();
        assert!(err.0.contains("mutually exclusive"));
    }

    #[test]
    fn rejects_bad_values() {
        assert!(parse_str(&args(&["--locale", "fr-FR"])).is_err());
        assert!(parse_str(&args(&["--fps", "45"])).is_err());
        assert!(parse_str(&args(&["--diarization", "hybrid"])).is_err());
        assert!(parse_str(&args(&["--pace", "fast"])).is_err());
        assert!(parse_str(&args(&["--worker"])).is_err());
        assert!(parse_str(&args(&["--theme", "nord"])).is_err());
        assert!(parse_str(&args(&["--bogus"])).is_err());
    }

    fn dir(name: &str) -> std::path::PathBuf {
        std::env::temp_dir().join(format!("shiina-test-{name}-{}", std::process::id()))
    }

    #[test]
    fn discovery_prefers_cli_then_env() {
        assert_eq!(
            discover_worker(
                Some("/explicit"),
                Some("/env"),
                Some(&dir("a")),
                Some(&dir("a")),
                Some("/usr/bin")
            )
            .unwrap()
            .0,
            "/explicit"
        );
        assert_eq!(
            discover_worker(
                None,
                Some("/env"),
                Some(&dir("b")),
                Some(&dir("b")),
                Some("/usr/bin")
            )
            .unwrap()
            .0,
            "/env"
        );
    }

    #[test]
    fn discovery_finds_sibling_then_build_dir_then_path() {
        let root = dir("disc");
        let exe_dir = root.join("target/release");
        let _ = std::fs::create_dir_all(&exe_dir);
        let _ = std::fs::create_dir_all(root.join(".build/release"));
        let build_worker = root.join(".build/release/tsumugi-worker");
        std::fs::write(&build_worker, b"").unwrap();
        let sibling = exe_dir.join("tsumugi-worker");
        std::fs::write(&sibling, b"").unwrap();

        let (found, source) =
            discover_worker(None, None, Some(exe_dir.as_path()), Some(&root), None).unwrap();
        assert_eq!(source, "sibling binary", "found {found}");

        std::fs::remove_file(&sibling).unwrap();
        let (found, source) =
            discover_worker(None, None, Some(exe_dir.as_path()), Some(&root), None).unwrap();
        assert_eq!(source, ".build/release", "found {found}");

        std::fs::remove_file(&build_worker).unwrap();
        assert!(discover_worker(None, None, Some(exe_dir.as_path()), Some(&root), None).is_none());
        let _ = std::fs::remove_dir_all(root);
    }
}
