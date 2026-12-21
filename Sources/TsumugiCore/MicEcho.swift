// Microphone echo gate. With speakers instead of a headset the physical
// microphone re-recognizes the remote side's speech, so one utterance lands
// twice: once on the remote stream and, a beat later, again on the
// microphone stream. The two captures never share audio, so echo is decided
// on text plus capture time: microphone text matching remote text from the
// same moment is the same speech heard twice, not a second speaker.

import Foundation

/// Remote text offered as an echo reference.
struct EchoReference: Sendable {
    var text: String
    var range: TimeSpan
}

enum MicEcho {
    /// Speaker output reaches the microphone within one buffer plus the room
    /// delay; segment boundaries can still drift by about a second between
    /// the two recognizers.
    static let maxStartSkewNs: Int64 = 2_000_000_000
    /// Short phrases are too common to match fuzzily; only an exact text
    /// match counts as echo, so a real backchannel survives.
    static let exactMatchLimit = 5
    /// Longer utterances survive recognition differences; call it the same
    /// speech once this much of the shorter text aligns in order.
    static let coverageThreshold = 0.72
    /// Per-pair comparison cost is bounded; a duplicate longer than this
    /// aligns on its prefix anyway.
    static let comparisonLimit = 160

    static func matches(_ text: String, at range: TimeSpan, references: [EchoReference]) -> Bool {
        let mic = Array(normalized(text).prefix(comparisonLimit))
        guard !mic.isEmpty else { return false }
        for reference in references {
            // A long remote segment can end far from its own start; overlap
            // catches the microphone copy of its tail.
            guard abs(reference.range.startNs - range.startNs) <= maxStartSkewNs
                || reference.range.intersection(with: range) != nil
            else { continue }
            let remote = Array(normalized(reference.text).prefix(comparisonLimit))
            guard !remote.isEmpty else { continue }
            let shorter = min(mic.count, remote.count)
            if shorter <= exactMatchLimit {
                if mic == remote { return true }
                continue
            }
            let shared = longestCommonSubsequence(mic, remote)
            if Double(shared) / Double(shorter) >= coverageThreshold { return true }
        }
        return false
    }

    /// Case- and punctuation-insensitive characters: recognizers disagree on
    /// punctuation and spacing far more than on the words themselves.
    static func normalized(_ text: String) -> [Character] {
        text.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    /// Length of the longest in-order common run of characters.
    static func longestCommonSubsequence(_ first: [Character], _ second: [Character]) -> Int {
        let shorter = first.count <= second.count ? first : second
        let longer = first.count <= second.count ? second : first
        guard !shorter.isEmpty else { return 0 }
        var previous = [Int](repeating: 0, count: shorter.count + 1)
        var current = previous
        for character in longer {
            for index in 1...shorter.count {
                current[index] =
                    shorter[index - 1] == character
                    ? previous[index - 1] + 1
                    : max(current[index - 1], previous[index])
            }
            swap(&previous, &current)
        }
        return previous[shorter.count]
    }
}
