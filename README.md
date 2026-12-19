# tsumugi

macOS-native, on-device real-time speech recognition (STT) with optional streaming speaker diarization, packaged as a UI-independent Swift library.

## Architecture

`tsumugi` is the Swift library and worker that provide on-device STT and streaming diarization, and `shiina` is its sample Rust client implemented as a Ratatui TUI.
`shiina` talks to `tsumugi-worker` over the versioned stdio JSON-RPC protocol, while the Swift worker owns capture, recognition, diarization, and storage.
`tsumugi-dev` is a direct library consumer used for asset installation and headless verification.

```mermaid
flowchart TB
  subgraph Processes["Executables"]
    Shiina["shiina<br/>sample Rust TUI client"]
    Worker["tsumugi-worker<br/>Swift stdio worker"]
    Dev["tsumugi-dev<br/>asset + harness CLI"]
  end

  subgraph Protocol["protocol/v1"]
    Schema["wire.schema.json<br/>JSONL fixtures"]
  end

  subgraph RPC["TsumugiRPC"]
    Dispatcher["Dispatcher + Operations"]
    Bridge["SessionBridge"]
  end

  subgraph Native["TsumugiNative"]
    Factory["NativeSessionMaker<br/>composition root"]
  end

  subgraph Core["TsumugiCore"]
    Session["Session actor<br/>pumps · assembler · EventHub"]
  end

  subgraph Adapters["Adapter modules"]
    Audio["TsumugiAudio<br/>process tap · mic · file"]
    Speech["TsumugiAppleSpeech<br/>SpeechAnalyzer"]
    Diar["TsumugiDiarization<br/>FluidAudio"]
    Storage["TsumugiStorage<br/>journal · exports"]
  end

  Shiina -->|requests| Dispatcher
  Dispatcher -->|responses + events| Shiina
  Schema -.->|contract| Shiina
  Schema -.->|contract| Dispatcher
  Worker --> Dispatcher
  Worker --> Bridge
  Worker --> Factory
  Bridge --> Factory
  Dev --> Factory
  Dev --> Storage
  Factory --> Session
  Factory --> Audio
  Factory --> Speech
  Factory --> Diar
  Factory --> Storage
  Session -.->|audio| Audio
  Session -.->|speech| Speech
  Session -.->|diarization| Diar
  Session -.->|journal| Storage
  Bridge --> Storage
```

## Getting started with the CLI

The Makefile keeps Cargo and SwiftPM build products outside the checkout and installs the runtime and asset-install CLI into `~/.local/bin` by default.

```console
$ make            # show targets and paths
$ make install    # build and install shiina, tsumugi-worker, tsumugi-dev
```

Build products go to `~/.cache/tsumugi` unless `BUILD_ROOT` is overridden.
Use `make install PREFIX=/some/prefix` to change the install prefix.

Run the TUI:

```console
$ ~/.local/bin/shiina --worker ~/.local/bin/tsumugi-worker
```

Install speech assets once with:

```console
$ ~/.local/bin/tsumugi-dev install --locale ja-JP
```

Sessions start automatically.
The status bar shows elapsed time on the left and the number of retained transcript segments on the right.

Capture system audio plus the built-in microphone without saving:

```console
$ ~/.local/bin/shiina --worker ~/.local/bin/tsumugi-worker --system --mic BuiltInMicrophoneDevice --no-save
```

Capture from a file at full speed:

```console
$ ~/.local/bin/shiina --worker ~/.local/bin/tsumugi-worker --file sample.m4a --pace asFastAsPossible --no-save
```

For the complete option list:

```console
$ shiina --help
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
  --mic UID            Microphone device UID, or "default"
  --diarization MODE   off (default) | streaming (experimental; emits speaker
                       attribution on the wire and in exports)
  --no-save            Disable session storage on the worker
  --fps N              Render rate: 15 | 30 | 60 (default 30)
  --reduced-motion     Disable pulse/gradient/blink animation
  -h, --help           Show this help
  --version            Show version

DEV: shiina-mock-worker (built with --features mock) is a --worker target;
drive it with TS_MOCK_SEED / TS_MOCK_SPEED / TS_MOCK_REPEAT env.
```

> [!NOTE]
> Requires macOS 26 or later, microphone and Speech Recognition permissions, and installed speech assets.
> The hosting terminal must declare `NSSpeechRecognitionUsageDescription`, or `SHIINA_TERMINAL_INFO_PLIST` must point to an Info.plist that does.

## License

MIT
