// End-to-end worker binary test: spawns the actual tsumugi-worker over real
// pipes, drives initialize + worker.shutdown, and asserts a clean exit.
// Skipped when the binary has not been built yet. Every child is reaped and
// every wait is time-bounded.

import Foundation
import TsumugiRPC
import XCTest

final class WorkerBinaryTests: XCTestCase {
    private func workerBinaryURL() -> URL? {
        let root = TestPaths.repoRoot()
        var candidates = [root.appendingPathComponent(".build/debug/tsumugi-worker")]
        let buildRoot = root.appendingPathComponent(".build", isDirectory: true)
        if let entries = try? FileManager.default.contentsOfDirectory(
            at: buildRoot, includingPropertiesForKeys: nil)
        {
            for entry in entries
            where entry.lastPathComponent.hasSuffix("-apple-macosx") {
                candidates.append(entry.appendingPathComponent("debug/tsumugi-worker"))
            }
        }
        return candidates.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// Bounded line read from a raw pipe fd; nil on timeout.
    private func readLine(
        from fd: Int32, timeoutNs: UInt64
    ) async -> String? {
        await withTaskGroup(of: String?.self) { group in
            group.addTask {
                var line: [UInt8] = []
                var byte: UInt8 = 0
                while true {
                    var pollfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                    let ready = poll(&pollfd, 1, 100)
                    if ready <= 0 {
                        if pollfd.revents & (Int16(POLLHUP) | Int16(POLLERR)) != 0, ready >= 0 {
                            if line.isEmpty { return nil }
                            return String(decoding: line, as: UTF8.self)
                        }
                        continue
                    }
                    let count = read(fd, &byte, 1)
                    if count <= 0 { return line.isEmpty ? nil : String(decoding: line, as: UTF8.self) }
                    if byte == UInt8(ascii: "\n") { return String(decoding: line, as: UTF8.self) }
                    line.append(byte)
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: timeoutNs)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    func testHandshakeAndCleanShutdownOverRealPipes() async throws {
        guard let binary = workerBinaryURL() else {
            throw XCTSkip("tsumugi-worker not built; run swift build first")
        }
        let process = Process()
        process.executableURL = binary
        let stdin = Pipe()
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        try process.run()
        defer {
            if process.isRunning {
                process.terminate()
            }
            process.waitUntilExit()
        }
        let readFd = stdout.fileHandleForReading.fileDescriptor
        let writeHandle = stdin.fileHandleForWriting

        let initialize =
            #"{"jsonrpc":"2.0","id":"1","method":"initialize","params":{"protocolVersion":1,"client":{"name":"shiina","version":"0.1.0"}}}"#
        writeHandle.write(Data(initialize.utf8) + Data([UInt8(ascii: "\n")]))

        let handshakeLine = await readLine(from: readFd, timeoutNs: 10_000_000_000)
        let handshake = JSONValue.parse(handshakeLine ?? "")
        XCTAssertNotNil(handshake, "worker must answer initialize: \(handshakeLine ?? "nil")")
        XCTAssertEqual(handshake?["id"], .string("1"))
        XCTAssertEqual(handshake?["result"]?["protocolVersion"], .int(1))
        XCTAssertEqual(handshake?["result"]?["coreSchemaVersion"], .int(1))
        XCTAssertEqual(handshake?["result"]?["mock"], .bool(false))

        let shutdown =
            #"{"jsonrpc":"2.0","id":"2","method":"worker.shutdown","params":{}}"#
        writeHandle.write(Data(shutdown.utf8) + Data([UInt8(ascii: "\n")]))

        let shutdownLine = await readLine(from: readFd, timeoutNs: 10_000_000_000)
        let shutdownResult = JSONValue.parse(shutdownLine ?? "")
        XCTAssertEqual(shutdownResult?["id"], .string("2"))
        XCTAssertEqual(shutdownResult?["result"]?["accepted"], .bool(true))

        let eofLine = await readLine(from: readFd, timeoutNs: 10_000_000_000)
        XCTAssertNil(eofLine, "worker must close stdout after graceful shutdown, got: \(eofLine ?? "")")

        let exited = await withTimeout(seconds: 10) {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                DispatchQueue.global().async {
                    process.waitUntilExit()
                    continuation.resume(returning: true)
                }
            }
        }
        XCTAssertEqual(exited, true, "worker must exit after worker.shutdown")
        if exited == true {
            XCTAssertEqual(process.terminationStatus, 0, "graceful shutdown exits 0")
        }
        let stderrText = String(
            decoding: stderr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertTrue(
            !stderrText.contains("session.event"),
            "protocol traffic must never leak to stderr")
    }
}
