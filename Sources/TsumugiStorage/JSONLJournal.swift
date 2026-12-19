// JSONL journal: one event per line, UTF-8, buffered with a flush
// budget <= 1 s, atomic-ish recovery of a truncated trailing line. Truncated
// tails are ignored (recoverable); corruption in the middle is reported, not
// silently skipped.

import Foundation
import Synchronization
import TsumugiCore

public final class JSONLJournal: TranscriptJournal, Sendable {
    private struct State {
        var handle: FileHandle?
        var buffer: [String] = []
        var pendingBytes = 0
        var lastFlushAt = Date.distantPast
        var failed = false
    }

    public static let flushBudgetNs: UInt64 = 1_000_000_000
    private static let maxBufferBytes = 1 << 20

    private let url: URL
    private let state = Mutex(State())
    private let encoder = JSONEncoder()

    public init(url: URL) {
        self.url = url
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
    }

    public func append(_ event: SessionEvent) async throws {
        let line: String
        do {
            line = String(decoding: try encoder.encode(event), as: UTF8.self)
        } catch {
            throw TsumugiError(
                code: .storageFailed, message: "event encoding failed",
                underlying: String(describing: error))
        }
        let shouldFlush = state.withLock { s -> Bool in
            guard !s.failed else { return false }
            s.buffer.append(line)
            s.pendingBytes += line.utf8.count + 1
            return s.pendingBytes >= Self.maxBufferBytes
                || Date().timeIntervalSince(s.lastFlushAt) > 0.9
        }
        if shouldFlush {
            try await flush()
        }
    }

    public func flush() async throws {
        let lines: [String]
        let handle: FileHandle
        do {
            let opened = try ensureOpened()
            lines = state.withLock { s -> [String] in
                let drained = s.buffer
                s.buffer = []
                s.pendingBytes = 0
                s.lastFlushAt = Date()
                return drained
            }
            handle = opened
        } catch {
            state.withLock { $0.failed = true }
            throw error
        }
        guard !lines.isEmpty else { return }
        let payload = lines.map { $0 + "\n" }.joined(separator: "")
        do {
            try handle.write(contentsOf: Data(payload.utf8))
        } catch {
            state.withLock { s in
                s.buffer.insert(contentsOf: lines, at: 0)
                s.pendingBytes += payload.utf8.count
                s.failed = true
            }
            throw TsumugiError(
                code: .storageFailed, message: "journal write failed",
                underlying: String(describing: error))
        }
    }

    public func close() async throws {
        try await flush()
        state.withLock { s in
            try? s.handle?.close()
            s.handle = nil
        }
    }

    private func ensureOpened() throws -> FileHandle {
        try state.withLock { s -> FileHandle in
            if let existing = s.handle { return existing }
            let directory = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o700], ofItemAtPath: directory.path)
            if !FileManager.default.fileExists(atPath: url.path) {
                FileManager.default.createFile(atPath: url.path, contents: nil)
            }
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: url.path)
            let handle = try FileHandle(forWritingTo: url)
            _ = try? handle.seekToEnd()
            s.handle = handle
            return handle
        }
    }

    /// Reads a journal back for recovery/projection. A truncated trailing
    /// line (crash mid-write) is skipped; malformed lines before the tail
    /// are reported as `corruptLines` and must not be silently dropped.
    public static func read(
        url: URL
    ) throws -> (events: [SessionEvent], truncatedTail: Bool, corruptLines: [Int]) {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return ([], false, [])
        }
        let data = try Data(contentsOf: url)
        var events: [SessionEvent] = []
        var corrupt: [Int] = []
        var truncatedTail = false
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        var lines = data.split(separator: UInt8(ascii: "\n"))
        if let last = lines.last, !last.isEmpty,
            (try? JSONSerialization.jsonObject(with: Data(last))) == nil
        {
            truncatedTail = true
            lines.removeLast()
        }
        for (index, rawLine) in lines.enumerated() where !rawLine.isEmpty {
            do {
                events.append(try decoder.decode(SessionEvent.self, from: Data(rawLine)))
            } catch {
                corrupt.append(index)
            }
        }
        return (events, truncatedTail, corrupt)
    }
}
