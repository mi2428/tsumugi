import Foundation
import TsumugiRPC

// tsumugi-worker: stdio JSON-RPC child process (SPEC_TUI.md). Bootstrap,
// signal handling, and stdio drains land with the TsumugiRPC implementation.
TsumugiRPC.protocolVersion  // touch the module until the real main lands
fputs("tsumugi-worker: not yet implemented\n", stderr)
exit(2)
