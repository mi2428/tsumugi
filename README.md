# tsumugi

macOS-native, on-device real-time speech recognition (STT) with optional
streaming speaker diarization, packaged as a UI-independent Swift library.

## Requirements

- macOS 26 or later. Full simultaneous SYS + MIC analysis uses the macOS 27
  analyzer resource-limit override.
- Microphone and Speech Recognition permissions for the hosting terminal app.
- A terminal whose app declares `NSSpeechRecognitionUsageDescription` (or set
  `SHIINA_TERMINAL_INFO_PLIST` to an Info.plist that does).
- Speech assets for the selected locale installed by the worker or
  `tsumugi-dev`.

## Build and install

The Makefile keeps Cargo and SwiftPM build products outside the checkout and
installs the runtime and asset-install CLI into `~/.local/bin` by default.

```sh
make            # show targets and paths
make install    # build and install shiina, tsumugi-worker, tsumugi-dev
```

Build products go to `~/.cache/tsumugi` unless `BUILD_ROOT` is overridden.
Use `make install PREFIX=/some/prefix` to change the install prefix.

## Run

```sh
~/.local/bin/shiina \
  --worker ~/.local/bin/tsumugi-worker
```

Install speech assets once with:

```sh
~/.local/bin/tsumugi-dev install --locale ja-JP
```

Sessions start automatically. The status bar shows elapsed time on the left
and the number of retained transcript segments on the right.

Capture system audio plus the built-in microphone without saving:

```sh
~/.local/bin/shiina \
  --worker ~/.local/bin/tsumugi-worker \
  --system \
  --mic BuiltInMicrophoneDevice \
  --no-save
```

Capture from a file at full speed:

```sh
~/.local/bin/shiina \
  --worker ~/.local/bin/tsumugi-worker \
  --file sample.m4a \
  --pace asFastAsPossible \
  --no-save
```

## Options

- `--theme auto|mocha|latte` (`SHIINA_THEME`, `~/.config/shiina/config.toml`)
- `--locale ja-JP|en-US`
- `--system`, `--app BUNDLE_ID`, `--input-device UID`, or `--file PATH`
- `--pace realtime|asFastAsPossible` for file input
- `--mic UID` for a separate microphone stream
- `--diarization streaming` (experimental; speaker attribution is emitted on
  the wire and in exports, but the TUI does not render speaker labels)
- `--no-save`
- `--fps 15|30|60`
- `--reduced-motion`

Use `shiina --help` for the complete list.

## Development checks

```sh
make check
```

This runs Rust formatting, clippy, Rust tests, and Swift tests using the
external build cache.

## License

MIT
