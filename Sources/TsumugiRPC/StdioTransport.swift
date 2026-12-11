// stdio transport (SPEC_TUI 4.1, 8): stdin is a poll-based line reader (EOF
// detection, no blocking of the cooperative pool), stdout is a dedicated
// writer sink with a stall deadline. Only wire frames may reach stdout; all
// diagnostics go to stderr. Non-resyncable framing errors disconnect.

import Foundation

/// One serialized stdout write per call. Returns false on write failure,
/// broken pipe, or a stall beyond the sink's limit; the writer then performs
/// a controlled disconnect (SPEC_TUI 4.4).
public protocol LineSink: Sendable {
    @discardableResult
    func write(_ line: String) -> Bool
}

public final class StdoutSink: LineSink, @unchecked Sendable {
    private let fd: Int32
    private let stallLimitNs: UInt64

    public init(fd: Int32 = STDOUT_FILENO, stallLimitNs: UInt64 = 5_000_000_000) {
        self.fd = fd
        self.stallLimitNs = stallLimitNs
        let flags = fcntl(fd, F_GETFL)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
    }

    public func write(_ line: String) -> Bool {
        var bytes = Array(line.utf8)
        bytes.append(UInt8(ascii: "\n"))
        var offset = 0
        let deadline = DispatchTime.now().uptimeNanoseconds + stallLimitNs
        while offset < bytes.count {
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadline else { return false }
            let remainingMs = Int32(min((deadline - now) / 1_000_000, 100))
            var pollfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let ready = poll(&pollfd, 1, remainingMs)
            if ready < 0 {
                if errno == EINTR { continue }
                return false
            }
            if ready == 0 { continue }
            if pollfd.revents & (Int16(POLLERR) | Int16(POLLHUP) | Int16(POLLNVAL)) != 0 {
                return false
            }
            let written = bytes.withUnsafeBytes { raw in
                Darwin.write(fd, raw.baseAddress!.advanced(by: offset), bytes.count - offset)
            }
            if written < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                return false
            }
            offset += written
        }
        return true
    }
}

public enum StdioReader {
    public static let chunkSize = 1 << 16

    /// Read stdin lines until EOF. `onFrameError` fires for oversized or
    /// non-UTF-8 input; the caller disconnects (no resync within a line).
    public static func run(
        fd: Int32 = STDIN_FILENO,
        framer: LineFramer,
        onLine: @Sendable (String) async -> Void,
        onFrameError: @Sendable (FrameError) async -> Void,
        onEOF: @Sendable () async -> Void
    ) async {
        var framer = framer
        let flags = fcntl(fd, F_GETFL)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
        var sawEOF = false
        while !sawEOF {
            if Task.isCancelled {
                return
            }
            var pollfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pollfd, 1, 200)
            if ready < 0 {
                if errno == EINTR { continue }
                break
            }
            if ready == 0 { continue }
            if pollfd.revents & Int16(POLLNVAL) != 0 { break }
            var buffer = [UInt8](repeating: 0, count: chunkSize)
            let read_count = buffer.withUnsafeMutableBytes { raw in
                read(fd, raw.baseAddress, chunkSize)
            }
            if read_count < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                break
            }
            if read_count == 0 {
                sawEOF = true
                break
            }
            do {
                for line in try framer.feed(buffer[0..<read_count]) {
                    await onLine(line)
                }
            } catch let error as FrameError {
                await onFrameError(error)
                return
            } catch {
                await onFrameError(.invalidUTF8)
                return
            }
        }
        if Task.isCancelled { return }
        await onEOF()
    }
}
