//! CLI parsing without clap, per the SPEC_TUI option table.

use std::ffi::OsString;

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
    pub mock: bool,
    pub locale: String,
    pub source: Option<SourceKind>,
    pub pace: PaceKind,
    pub mic: Option<String>,
    pub diarization: String,
    pub no_save: bool,
    pub fps: u32,
    pub reduced_motion: bool,
    pub seed: u64,
    pub speed: f64,
}

impl Default for CliOptions {
    fn default() -> Self {
        CliOptions {
            worker_path: None,
            mock: false,
            locale: "ja-JP".to_string(),
            source: None,
            pace: PaceKind::Realtime,
            mic: None,
            diarization: "off".to_string(),
            no_save: false,
            fps: 30,
            reduced_motion: false,
            seed: 1,
            speed: 1.0,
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

USAGE: shiina [--worker PATH | --mock] [OPTIONS]

OPTIONS:
  --worker PATH        Spawn PATH as the worker process (argv, no shell)
  --mock               Spawn the mock worker (build with --features mock)
  --locale LOCALE      ja-JP (default) | en-US
  --app BUNDLE_ID      Capture an application by bundle ID
  --system             Capture the whole system
  --input-device UID   Capture an input device by UID
  --file PATH          Capture from an audio file
  --pace MODE          File input pace: realtime (default) | asFastAsPossible
  --mic UID            Microphone device UID, or \"default\"
  --diarization MODE   off (default) | streaming
  --no-save            Disable session storage on the worker
  --fps N              Render rate: 15 | 30 | 60 (default 30)
  --reduced-motion     Disable pulse/gradient/blink animation
  --seed N             Mock worker RNG seed (mock only)
  --speed F            Mock pacing multiplier; 0 = no pacing (mock only)
  -h, --help           Show this help
  --version            Show version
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
            "--mock" => {
                #[cfg(feature = "mock")]
                {
                    opts.mock = true;
                }
                #[cfg(not(feature = "mock"))]
                {
                    return Err(CliError(
                        "--mock requires building with --features mock".to_string(),
                    ));
                }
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
            "--seed" => {
                opts.seed = need(&mut i, "--seed")?
                    .parse()
                    .map_err(|_| CliError("--seed must be an unsigned integer".to_string()))?;
            }
            "--speed" => {
                let v: f64 = need(&mut i, "--speed")?
                    .parse()
                    .map_err(|_| CliError("--speed must be a number".to_string()))?;
                if v < 0.0 {
                    return Err(CliError("--speed must be >= 0".to_string()));
                }
                opts.speed = v;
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
        assert!(!o.mock);
        assert_eq!(o.diarization, "off");
    }

    #[cfg(feature = "mock")]
    #[test]
    fn accepts_mock_with_feature() {
        assert!(parse_str(&args(&["--mock"])).unwrap().mock);
    }

    #[cfg(not(feature = "mock"))]
    #[test]
    fn rejects_mock_without_feature() {
        assert!(parse_str(&args(&["--mock"])).is_err());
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
            "--seed",
            "42",
            "--speed",
            "4",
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
        assert_eq!(o.seed, 42);
        assert_eq!(o.speed, 4.0);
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
        assert!(parse_str(&args(&["--bogus"])).is_err());
    }
}
