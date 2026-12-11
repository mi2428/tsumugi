// Line framing for the stdio JSON-RPC profile (SPEC_TUI 4.1): one JSON
// object per line, LF-terminated, CRLF tolerated, max 4 MiB per frame
// excluding LF, bounded read buffer. Oversized lines and invalid UTF-8 are
// non-resyncable framing errors: the buffer is reset and the transport must
// disconnect (the line boundary is unrecoverable).

import Foundation

public enum FrameError: Error, Equatable, Sendable {
    case oversizedFrame
    case invalidUTF8
}

public struct LineFramer: Sendable {
    public static let maxFrameBytes = 4 * 1024 * 1024

    private var buffer: [UInt8] = []
    private var scannedUpTo = 0

    public init() {}

    public var bufferedByteCount: Int { buffer.count }

    /// Feed raw bytes; returns every complete line in order (LF stripped,
    /// trailing CR stripped). Throws on a frame over 4 MiB or on invalid
    /// UTF-8; both leave the framer empty and require a disconnect.
    public mutating func feed(_ bytes: ArraySlice<UInt8>) throws -> [String] {
        buffer.append(contentsOf: bytes)
        var lines: [String] = []
        var searchFrom = scannedUpTo
        while let lfIndex = buffer[searchFrom...].firstIndex(of: UInt8(ascii: "\n")) {
            var lineBytes = buffer[buffer.startIndex..<lfIndex]
            if lineBytes.last == UInt8(ascii: "\r") {
                lineBytes = lineBytes[..<(lineBytes.endIndex - 1)]
            }
            guard let line = String(bytes: lineBytes, encoding: .utf8) else {
                reset()
                throw FrameError.invalidUTF8
            }
            lines.append(line)
            buffer.removeFirst(lfIndex + 1)
            searchFrom = buffer.startIndex
        }
        scannedUpTo = buffer.count
        if buffer.count > Self.maxFrameBytes {
            reset()
            throw FrameError.oversizedFrame
        }
        return lines
    }

    public mutating func feed(_ data: Data) throws -> [String] {
        try feed([UInt8](data)[...])
    }

    private mutating func reset() {
        buffer.removeAll(keepingCapacity: false)
        scannedUpTo = 0
    }
}
