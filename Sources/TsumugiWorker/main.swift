// tsumugi-worker: stdio JSON-RPC child process (SPEC_TUI 4, 8). stdin
// carries client requests; stdout carries ONLY wire frames (single writer
// task); diagnostics go to stderr. SIGINT/SIGTERM, stdin EOF, and
// worker.shutdown all converge on the same graceful path: stop the active
// session, flush the journal, drain the writer, then exit. 10 s shutdown
// deadline -> exit(3).

import Foundation
import TsumugiCore
import TsumugiNative
import TsumugiRPC

let arguments = Array(CommandLine.arguments.dropFirst())
if arguments.contains("--help") || arguments.contains("-h") {
    print(
        """
        tsumugi-worker - stdio JSON-RPC worker for tsumugi
        USAGE: tsumugi-worker
        Reads JSON-RPC frames on stdin and writes them on stdout. No options.
          --help     Show this help
          --version  Show the worker version
        """)
    exit(0)
}
if arguments.contains("--version") {
    print("tsumugi-worker \(TsumugiRPC.workerVersion)")
    exit(0)
}
if !arguments.isEmpty {
    diag("unknown option(s): \(arguments.joined(separator: " "))")
    diag("usage: tsumugi-worker [--help] [--version]")
    exit(2)
}

func diag(_ message: String) {
    FileHandle.standardError.write(Data("[tsumugi-worker] \(message)\n".utf8))
}

func installSignalHandlers(_ signals: [Int32]) -> AsyncStream<Int32> {
    AsyncStream { continuation in
        let queue = DispatchQueue(label: "tsumugi-worker.signals")
        let sources: [DispatchSourceSignal] = signals.map { signalNumber in
            signal(signalNumber, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: queue)
            source.setEventHandler {
                continuation.yield(signalNumber)
            }
            source.resume()
            return source
        }
        continuation.onTermination = { _ in
            for source in sources { source.cancel() }
        }
    }
}

// MARK: - Bootstrap

let out = Outbound()
let maker = NativeSessionMaker()
let installer = NativeAssetInstaller()
let bridge = SessionBridge(out: out, maker: maker, installer: installer)
let operations = Operations(out: out, installer: installer)
let dispatcher = Dispatcher(out: out, bridge: bridge, operations: operations)
let sink = StdoutSink()

let writerTask = Task { () -> Bool in
    let completed = await runWriter(out: out, sink: sink)
    if !completed {
        diag("stdout writer failed or stalled; controlled disconnect")
    }
    return completed
}

let writerWatchTask = Task {
    if await !writerTask.value {
        _ = await bridge.requestShutdown()
    }
}

let readerTask = Task {
    await StdioReader.run(
        framer: LineFramer(),
        onLine: { line in
            await dispatcher.handleLine(line)
        },
        onFrameError: { error in
            diag("framing error \(error); disconnecting")
            await out.close()
            _ = await bridge.requestShutdown()
        },
        onEOF: {
            await bridge.stdinClosed()
        })
}

let signalTask = Task {
    for await signalNumber in installSignalHandlers([SIGINT, SIGTERM]) {
        diag("received signal \(signalNumber); shutting down")
        _ = await bridge.requestShutdown()
    }
}

// Block until a shutdown was requested (worker.shutdown, stdin EOF, signal)
// or the writer disconnected.
await bridge.waitShutdown()

let graceful = await bridge.gracefulShutdown(deadlineSeconds: 10)
await out.close()
let writerSucceeded = await writerTask.value
readerTask.cancel()
signalTask.cancel()
writerWatchTask.cancel()

if writerSucceeded && graceful {
    exit(0)
} else if !writerSucceeded {
    exit(1)
} else {
    diag("shutdown deadline exceeded")
    exit(3)
}
