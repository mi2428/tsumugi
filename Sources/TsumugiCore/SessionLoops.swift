// Result pumps: ASR results -> assembler ops -> events; diarization updates
// -> speaker attribution -> segment upserts. Run as pump tasks owned by the
// session.

import Foundation

extension Session {
    func runResultsLoop(_ box: StreamPipelineBox) async {
        let stream = box.pipeline.asrStream
        do {
            for try await result in stream.results {
                await applyASRResult(result)
            }
        } catch {
            await recognitionFailed(source: box.pipeline.source, error: error)
        }
    }

    private func recognitionFailed(source: AudioSourceKind, error: Error) async {
        await fail(
            with: TsumugiError(
                code: .recognitionFailed, message: "recognition stream failed",
                fatal: true, source: source, underlying: String(describing: error)))
    }

    private func applyASRResult(_ result: ASRResult) async {
        let ops = assembler.apply(result)
        for op in ops {
            await applyOp(op)
        }
        if result.isFinal, diarizationActive,
            let segment = assembler.finals.last(where: {
                $0.source == result.source && $0.streamID == result.streamID
                    && $0.time == result.range
            })
        {
            await attributeSegment(segmentID: segment.id)
        }
    }

    private func applyOp(_ op: AssemblerOp) async {
        switch op {
        case .upsert(let segment):
            await emit(.segmentUpsert(segment))
        case .remove(let segmentID, let revision, let source):
            await emit(.segmentRemove(segmentID: segmentID, revision: revision, source: source))
        }
    }

    func runDiarizationLoop(_ stream: any DiarizationStream) async {
        var received = 0
        do {
            for try await update in stream.updates {
                received += 1
                if received % 50 == 1 {
                    FileHandle.standardError.write(Data("dia.received \(received) intervals=\(update.intervals.count)\n".utf8))
                }
                await applyDiarizationUpdate(update)
            }
        } catch {
            await diarizationFailed(source: .remote, reason: String(describing: error))
        }
    }

    private func applyDiarizationUpdate(_ update: DiarizationUpdate) async {
        // The finish-path timeline drain re-emits segments already committed
        // by streaming updates; duplicates would make every token look
        // multi-speaker and collapse attributions to overlap. Dedupe by
        // (time, speakerIndex) before committing.
        var added = 0
        for interval in update.intervals
        where !committedIntervals.contains(where: {
            $0.time == interval.time && $0.speakerIndex == interval.speakerIndex
        }) {
            committedIntervals.append(interval)
            _ = registry.label(forIndex: interval.speakerIndex)
            added += 1
        }
        committedWatermarkNs = max(committedWatermarkNs, update.watermarkNs)
        pruneIntervals()

        // Re-attribute everything that is not speaker-final yet, plus
        // anything the update touches: late intervals routinely land on
        // segments whose text finalized earlier.
        let updateStart = update.intervals.map(\.time.startNs).min() ?? Int64.max
        let affected = (assembler.finals + Array(assembler.volatiles.values)).filter {
            !$0.speakerFinal || $0.time.endNs > updateStart
        }
        for segment in affected {
            await attributeSegment(segmentID: segment.id)
        }
    }

    /// Committed intervals only matter for attribution of nearby segments;
    /// keeping a bounded window bounds memory on long sessions.
    private func pruneIntervals() {
        guard let newestEnd = committedIntervals.map(\.time.endNs).max() else { return }
        let windowNs: Int64 = 300_000_000_000
        committedIntervals.removeAll { $0.time.endNs < newestEnd - windowNs }
    }

    private func attributeSegment(segmentID: UUID) async {
        guard let segment = assembler.finals.first(where: { $0.id == segmentID })
            ?? assembler.volatiles[segmentID]
        else { return }
        guard let attribution = SpeakerJoin.attribute(
            segment: segment, intervals: committedIntervals,
            labeler: { self.registry.label(forIndex: $0) }, config: SpeakerJoinConfig())
        else { return }
        let speakerFinal = segment.time.endNs <= committedWatermarkNs
        if let op = assembler.applySpeaker(
            segmentID: segmentID, speaker: attribution, speakerFinal: speakerFinal)
        {
            await applyOp(op)
        }
    }
}
