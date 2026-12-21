// Partial/final transcript assembler. Reference type owned by the
// session actor: apply() updates the internal transcript state AND returns
// the ops to broadcast. Finals are immutable once written; only speaker
// attribution may revise them later (revision bump, text untouched), plus
// one withdrawal: a microphone final that the remote copy later identifies
// as speaker echo is removed, never rewritten.

import Foundation

public enum AssemblerOp: Equatable, Sendable {
    case upsert(TranscriptSegment)
    case remove(segmentID: UUID, revision: Int64, source: AudioSourceKind)
}

struct AssemblerKey: Hashable, Sendable {
    var source: AudioSourceKind
    var streamID: UUID
    var epoch: Int
}

public final class TranscriptAssembler {
    public let sessionID: UUID
    public let locale: String
    /// Oldest volatile segments are removed once a stream exceeds this.
    public let maxVolatilesPerStream: Int
    /// Retention cap for finals kept in memory; the journal keeps history.
    public let retentionLimit: Int
    /// With diarization off, remote/self default labels are final on arrival.
    /// With it on, attribution waits for the watermark.
    public let speakersFinalByDefault: Bool
    public private(set) var finals: [TranscriptSegment] = []
    public private(set) var volatiles: [UUID: TranscriptSegment] = [:]

    public init(
        sessionID: UUID, locale: String, maxVolatilesPerStream: Int = 8, retentionLimit: Int = 2000,
        speakersFinalByDefault: Bool = true
    ) {
        self.sessionID = sessionID
        self.locale = locale
        self.maxVolatilesPerStream = maxVolatilesPerStream
        self.retentionLimit = retentionLimit
        self.speakersFinalByDefault = speakersFinalByDefault
    }

    public var allSegments: [TranscriptSegment] {
        finals + Array(volatiles.values)
    }

    /// Apply one recognizer result; returns the mutations to broadcast.
    /// Duplicate delivery of the same final (same range + text) is a no-op.
    /// Microphone results that duplicate remote speech from the same moment
    /// are speaker echo and never reach the transcript.
    @discardableResult
    public func apply(_ result: ASRResult) -> [AssemblerOp] {
        guard !result.text.isEmpty || result.isFinal else { return [] }
        if result.source == .microphone,
            MicEcho.matches(
                result.text, at: result.range, references: remoteReferences(near: result.range))
        {
            return dropEcho(result)
        }
        var ops = result.isFinal ? applyFinal(result) : applyVolatile(result)
        if result.isFinal, result.source == .remote {
            ops.append(contentsOf: retractEcho(against: result))
        }
        return ops
    }

    /// Attach (or update) speaker attribution without touching text. Bumps
    /// the revision; nil when the segment is unknown or nothing changed.
    public func applySpeaker(
        segmentID: UUID, speaker: SpeakerAttribution, speakerFinal: Bool
    ) -> AssemblerOp? {
        if let idx = volatiles.index(forKey: segmentID) {
            var updated = volatiles.values[idx]
            guard speaker != updated.speaker || speakerFinal != updated.speakerFinal else {
                return nil
            }
            updated.revision += 1
            updated.speaker = speaker
            updated.speakerFinal = speakerFinal
            volatiles.updateValue(updated, forKey: segmentID)
            return .upsert(updated)
        }
        if let idx = finals.firstIndex(where: { $0.id == segmentID }) {
            var updated = finals[idx]
            guard speaker != updated.speaker || speakerFinal != updated.speakerFinal else {
                return nil
            }
            updated.revision += 1
            updated.speaker = speaker
            updated.speakerFinal = speakerFinal
            finals[idx] = updated
            return .upsert(updated)
        }
        return nil
    }

    /// Remote text still relevant to a microphone result at this moment. Only
    /// live system capture can be heard through the speakers; file input is
    /// never played into the room.
    private func remoteReferences(near range: TimeSpan) -> [EchoReference] {
        var references: [EchoReference] = []
        func consider(_ segment: TranscriptSegment) {
            guard segment.source == .remote,
                abs(segment.time.startNs - range.startNs) <= MicEcho.maxStartSkewNs
            else { return }
            references.append(EchoReference(text: segment.text, range: segment.time))
        }
        finals.forEach(consider)
        volatiles.values.forEach(consider)
        return references
    }

    /// Echo never reaches the transcript; any partial of the same utterance
    /// that surfaced before the remote text was ready goes with it.
    private func dropEcho(_ result: ASRResult) -> [AssemblerOp] {
        var ops: [AssemblerOp] = []
        for segment in overlappingVolatiles(of: result) {
            volatiles[segment.id] = nil
            ops.append(
                .remove(segmentID: segment.id, revision: segment.revision, source: segment.source))
        }
        return ops
    }

    /// A remote final landing after the microphone copy already surfaced
    /// takes that copy back out: speakers and microphone heard one utterance.
    private func retractEcho(against result: ASRResult) -> [AssemblerOp] {
        let references = [EchoReference(text: result.text, range: result.range)]
        func isEcho(_ segment: TranscriptSegment) -> Bool {
            segment.source == .microphone
                && MicEcho.matches(segment.text, at: segment.time, references: references)
        }
        let finalEchoes = finals.filter(isEcho)
        let volatileEchoes = volatiles.values.filter(isEcho)
        guard !finalEchoes.isEmpty || !volatileEchoes.isEmpty else { return [] }
        finals.removeAll(where: isEcho)
        for segment in volatileEchoes { volatiles[segment.id] = nil }
        return (finalEchoes + volatileEchoes).map {
            .remove(segmentID: $0.id, revision: $0.revision, source: $0.source)
        }
    }

    private func applyFinal(_ result: ASRResult) -> [AssemblerOp] {
        let key = AssemblerKey(
            source: result.source, streamID: result.streamID, epoch: result.epoch)
        let overlappingFinals = finals.filter {
            keyFor($0) == key && $0.time.intersection(with: result.range) != nil
        }
        if overlappingFinals.contains(where: {
            $0.time == result.range && $0.text == result.text
        }) {
            return []
        }
        if overlappingFinals.contains(where: { $0.time == result.range && $0.text != result.text })
        {
            // A finalized range re-recognized with different text would break
            // the finals-never-rewritten contract; drop it.
            return []
        }
        let overlappingVolatiles = overlappingVolatiles(of: result)
        var ops: [AssemblerOp] = []
        // A finalized range over a growing partial keeps the partial's stable
        // id (revision bump, final time span replaces the partial's) so the
        // UI sees one evolving segment instead of a remove + fresh final.
        var reused: (id: UUID, revision: Int64)?
        if overlappingVolatiles.count == 1, let prior = overlappingVolatiles.first {
            volatiles[prior.id] = nil
            reused = (prior.id, prior.revision + 1)
        } else {
            ops = overlappingVolatiles.map {
                volatiles[$0.id] = nil
                return .remove(segmentID: $0.id, revision: $0.revision, source: $0.source)
            }
        }
        let segment = TranscriptSegment(
            id: reused?.id ?? UUID(),
            revision: reused?.revision ?? 0,
            sessionID: sessionID,
            source: result.source,
            streamID: result.streamID,
            streamEpoch: result.epoch,
            time: result.range,
            locale: locale,
            text: result.text,
            words: result.tokens,
            speaker: defaultSpeaker(for: result.source),
            textFinal: true,
            speakerFinal: speakersFinalByDefault
        )
        finals.append(segment)
        if finals.count > retentionLimit {
            finals.removeFirst(finals.count - retentionLimit)
        }
        ops.append(.upsert(segment))
        return ops
    }

    private func applyVolatile(_ result: ASRResult) -> [AssemblerOp] {
        let overlapping = overlappingVolatiles(of: result)
        let overlapsFinal = finals.contains {
            keyFor($0) == AssemblerKey(
                source: result.source, streamID: result.streamID, epoch: result.epoch)
                && $0.time.intersection(with: result.range) != nil
        }
        if overlapsFinal { return [] }

        // A growing utterance keeps ONE stable segment id: reuse the prior
        // partial's id with a revision bump even when the range start moved -
        // the progressive recognizer ranges are the same growing utterance.
        if overlapping.count == 1, let prior = overlapping.first {
            var updated = prior
            updated.revision += 1
            updated.time = result.range
            updated.text = result.text
            updated.words = result.tokens
            volatiles[updated.id] = updated
            return [.upsert(updated)]
        }

        // Multiple overlapping partials are the same utterance re-segmented:
        // merge into the newest (keep its id), remove the others.
        if overlapping.count > 1, let newest = overlapping.max(by: {
            $0.time.startNs == $1.time.startNs
                ? $0.time.endNs < $1.time.endNs
                : $0.time.startNs < $1.time.startNs
        }) {
            var ops: [AssemblerOp] = overlapping.filter { $0.id != newest.id }.map {
                volatiles[$0.id] = nil
                return .remove(segmentID: $0.id, revision: $0.revision, source: $0.source)
            }
            var updated = newest
            updated.revision += 1
            updated.time = result.range
            updated.text = result.text
            updated.words = result.tokens
            volatiles[updated.id] = updated
            ops.append(.upsert(updated))
            return ops
        }

        var ops: [AssemblerOp] = overlapping.map {
            volatiles[$0.id] = nil
            return .remove(segmentID: $0.id, revision: $0.revision, source: $0.source)
        }
        let segment = TranscriptSegment(
            sessionID: sessionID,
            source: result.source,
            streamID: result.streamID,
            streamEpoch: result.epoch,
            time: result.range,
            locale: locale,
            text: result.text,
            words: result.tokens,
            speaker: defaultSpeaker(for: result.source),
            textFinal: false,
            speakerFinal: false
        )
        volatiles[segment.id] = segment
        ops.append(.upsert(segment))

        let streamKey = keyFor(segment)
        let streamVolatiles = volatiles.values.filter { keyFor($0) == streamKey }
        if streamVolatiles.count > maxVolatilesPerStream,
            let oldest = streamVolatiles.min(by: { $0.time.startNs < $1.time.startNs })
        {
            volatiles[oldest.id] = nil
            ops.insert(
                .remove(segmentID: oldest.id, revision: oldest.revision, source: oldest.source),
                at: 0)
        }
        return ops
    }

    private func overlappingVolatiles(of result: ASRResult) -> [TranscriptSegment] {
        volatiles.values.filter {
            $0.source == result.source && $0.streamID == result.streamID
                && $0.streamEpoch == result.epoch
                && $0.time.intersection(with: result.range) != nil
        }
    }

    private func keyFor(_ segment: TranscriptSegment) -> AssemblerKey {
        AssemblerKey(source: segment.source, streamID: segment.streamID, epoch: segment.streamEpoch)
    }

    private func defaultSpeaker(for source: AudioSourceKind) -> SpeakerAttribution {
        switch source {
        case .microphone: return .selfDefault()
        case .remote, .file: return .remoteDefault()
        }
    }
}
