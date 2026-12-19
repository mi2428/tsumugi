# tsumugi

macOS-native, on-device real-time speech recognition (STT) with optional streaming speaker diarization, packaged as a UI-independent Swift library.

## Shiina

Shiina is the Ratatui terminal UI for the tsumugi wire protocol. It talks to
the Swift `tsumugi-worker` over stdio and can also run against a deterministic
mock worker for development.

Build the TUI and the worker:

```sh
cargo build -p shiina --release
swift build -c release --product tsumugi-worker
```

Run:

```sh
./target/release/shiina --worker .build/release/tsumugi-worker
```

Capture from a file, optionally at full speed:

```sh
./target/release/shiina --worker .build/release/tsumugi-worker \
  --file sample.m4a --pace asFastAsPossible
```

Mock demo (requires the `mock` feature; the deterministic worker is a separate
binary):

```sh
cargo build -p shiina --features mock
./target/debug/shiina --worker ./target/debug/shiina-mock-worker
```

Common options: `--theme auto|mocha|latte` (also `SHIINA_THEME` or
`~/.config/shiina/config.toml`), `--fps 15|30|60`, `--reduced-motion`, and
`--diarization streaming` (EXPERIMENTAL; enables the SPEAKERS panel with
speaker talk-time stats; the real worker computes a real vDSP FFT and
reports `spectrum: true`, so the AUDIO panel shows live frequency bins).
