# tsumugi

macOS-native, on-device real-time speech recognition (STT) with optional streaming speaker diarization, packaged as a UI-independent Swift library.

## Architecture

`tsumugi` is the Swift library and worker that provide on-device STT and streaming diarization.
`shiina` is its sample Rust client implemented as a Ratatui TUI, and `shiina-gui` is the native SwiftUI client.
`shiina` talks to `tsumugi-worker` over the versioned stdio JSON-RPC protocol, while the Swift worker owns capture, recognition, diarization, and storage.
`shiina-gui` is a direct library consumer: it builds a `Session` through `TsumugiNative` in-process and never spawns the worker.
`tsumugi-dev` is a direct library consumer used for asset installation and headless verification.

```mermaid
flowchart TB
  subgraph Processes["Executables"]
    Shiina["shiina<br/>sample Rust TUI client"]
    Gui["shiina-gui<br/>native SwiftUI client"]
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
  Gui --> Factory
```

The GUI keeps the TUI's pane grammar and Catppuccin palette.
Its AUDIO pane adds a 12-second RMS time series and a live 64-band FFT; the TRANSCRIPT pane is a scrollable, selectable feed with source and speaker badges.

## Getting started

The Makefile keeps Cargo and SwiftPM build products outside the checkout and installs the runtime and asset-install CLI into `~/.local/bin` by default.

```console
$ make            # show targets and paths
$ make install    # build and install shiina, tsumugi-worker, tsumugi-dev
```

Build products go to `~/.cache/tsumugi` unless `BUILD_ROOT` is overridden.
Use `make install PREFIX=/some/prefix` to change the install prefix.

Install speech assets and the diarization model once with:

```console
$ ~/.local/bin/tsumugi-dev install --locale ja-JP
$ ~/.local/bin/tsumugi-dev install --locale ja-JP --diarization
```

### Native GUI

Build and open the app bundle:

```console
$ make app
$ make run-gui
```

`make app` writes `Shiina.app` under the build root and ad-hoc signs it.
`make install-app` copies it to `~/Applications/Shiina.app`.
The app declares its speech, microphone, and system-audio usage descriptions, so macOS prompts the app itself instead of the terminal.
The ad-hoc signature is local development convenience; rebuilding can make macOS ask for permissions again.
Pass capture flags through `open`:

```console
$ make run-gui GUI_ARGS="--file $PWD/sample.m4a --no-save --theme latte"
```

For the complete GUI option list, run the bundled executable:

```console
$ bundle=$(make -s env | sed -n 's/^APP_DIR=//p')
$ "$bundle/Contents/MacOS/shiina-gui" --help
shiina-gui -- native GUI for on-device transcription

USAGE: shiina-gui [OPTIONS]

OPTIONS:
  --theme THEME        auto (default) | mocha | latte
  --locale LOCALE      ja-JP (default) | en-US | any supported locale
  --app BUNDLE_ID      Capture an application by bundle ID
  --system             Capture the whole system (default)
  --input-device UID   Capture an input device by UID
  --file PATH          Capture from an audio file
  --pace MODE          File input pace: realtime (default) | asFastAsPossible
  --mic UID            Microphone device UID, or "default"
  --diarization MODE   off (default) | streaming
  --no-save            Keep transcript text in memory only
  --fps N              Repaint rate: 15 | 30 | 60 (default 30)
  --reduced-motion     Disable blinking and pulsing animation
  -h, --help           Show this help
  --version            Show version
```

### TUI

Run the TUI:

```console
$ ~/.local/bin/shiina --worker ~/.local/bin/tsumugi-worker
```

Sessions start automatically.
The status bar shows elapsed time on the left and the number of retained transcript segments on the right.

Capture system audio plus the built-in microphone without saving:

```console
$ ~/.local/bin/shiina --worker ~/.local/bin/tsumugi-worker --system --mic BuiltInMicrophoneDevice --no-save
```

The microphone is captured through Apple's voice-processing I/O, the echo canceller FaceTime uses: macOS subtracts what the default output device is playing from the microphone signal, so meeting audio stays out of the microphone track.
Cancellation is route-dependent, so audio played on a non-default output is not cancelled; microphone results that still match remote text are dropped as a backstop.
If voice processing starts but delivers no microphone audio (another app may hold it), capture falls back to the raw microphone and reports `echo.cancellation.unavailable`.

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
> The GUI app bundle declares its permission usage descriptions.
> The TUI requires the hosting terminal to declare `NSSpeechRecognitionUsageDescription`, or `SHIINA_TERMINAL_INFO_PLIST` must point to an Info.plist that does.

## License

MIT
