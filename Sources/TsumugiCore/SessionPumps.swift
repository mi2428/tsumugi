// Pipeline assembly + result/diarization pumps. Extension of Session (same
// module) so the worker loops can reach internal emission methods.

import Foundation

final class StreamPipelineBox: Sendable {
    let pipeline: StreamPipeline
    let worker: StreamWorker

    init(pipeline: StreamPipeline, worker: StreamWorker) {
        self.pipeline = pipeline
        self.worker = worker
    }
}

final class AudioSessionReporter: AudioEventReporting, Sendable {
    private let session: Session
    private let source: AudioSourceKind
    private let streamID: UUID

    init(session: Session, source: AudioSourceKind, streamID: UUID) {
        self.session = session
        self.source = source
        self.streamID = streamID
    }

    func reportGap(_ gap: AudioGapPayload) async {
        await session.reportGap(
            source: source, streamID: streamID, epoch: gap.epoch, range: gap.range,
            reason: gap.reason, droppedFrames: gap.droppedFrames)
    }

    func reportSourceChanged(_ change: SourceChangedPayload) async {
        await session.emit(
            .sourceChanged(
                SourceChangedPayload(
                    source: change.source == .remote && source != .remote ? source : change.source,
                    streamID: change.streamID == UUID.zero ? streamID : change.streamID,
                    action: change.action, newEpoch: change.newEpoch, format: change.format,
                    detail: change.detail)))
        // The file adapter reports EOF as a detach after the last chunk is
        // queued; drain the ring/results and end with reason.fileEof.
        if source == .file, change.action == .detached {
            await session.stopAfterFileEof()
        }
    }

    func reportWarning(_ warning: WarningPayload) async {
        await session.emit(
            .warning(
                WarningPayload(
                    code: warning.code, message: warning.message,
                    source: warning.source ?? source, recoverable: warning.recoverable)))
    }

    func reportLevel(_ levelDb: Double) async {
        await session.reportMetrics(
            MetricsPayload(
                queueDepth: nil, queueHighWater: nil, inputLevelDb: levelDb, asrLagNs: nil,
                diarizationBacklogNs: nil, droppedFramesTotal: 0))
    }
}

extension Session {
    func openPipelines() async throws {
        let remoteSource = sourceKind(for: configuration.remote)
        let remoteBox = try await openStream(
            selection: configuration.remote, source: remoteSource,
            capture: components.remoteCapture, wantsDiarization: !diarizationDegraded)
        pipelines.append(remoteBox)

        if let micUID = configuration.microphoneDeviceUID, let micCapture = components.micCapture
        {
            let micBox = try await openStream(
                selection: .inputDevice(uid: micUID), source: .microphone, capture: micCapture,
                wantsDiarization: false)
            pipelines.append(micBox)
            micActive = true
        }

        for box in pipelines {
            workerTasks.append(Task { await box.worker.run() })
            pumpTasks.append(Task { await runResultsLoop(box) })
        }

        if let diarizationStream = remoteBox.pipeline.diarizationStream {
            diarizationActive = true
            pumpTasks.append(Task { await runDiarizationLoop(diarizationStream) })
        }
    }

    private func openStream(
        selection: CaptureSelection, source: AudioSourceKind, capture: any AudioCapture,
        wantsDiarization: Bool
    ) async throws -> StreamPipelineBox {
        let format = try await capture.resolveFormat(for: selection)
        let streamID = UUID()
        let reporter = AudioSessionReporter(session: self, source: source, streamID: streamID)
        let fiveSecondsOfFrames = Int((format.sampleRate * 5.0).rounded(.up))
        let ringBytes = max(
            1 << 18,
            fiveSecondsOfFrames * format.channelCount * MemoryLayout<Float>.size
                + RingDecoder.maxChunkBytes)
        let ring = SPSCByteRing(capacityBytes: ringBytes)
        let writer = RingFrameWriter(ring: ring, maxRecordBytes: RingDecoder.maxChunkBytes)

        let locale = Locale(identifier: configuration.localeIdentifier)
        let preferred = try await components.speech.preferredFormat(locale: locale)
        let asrConverter = try SampleConverter(from: format, to: preferred)
        let diarizationStream: (any DiarizationStream)?
        if wantsDiarization, configuration.diarization == .streaming,
            let backend = components.diarization
        {
            do {
                diarizationStream = try await backend.makeStream(streamID: streamID)
            } catch {
                if configuration.requireDiarization {
                    throw error
                }
                await diarizationFailed(source: source, reason: String(describing: error))
                diarizationStream = nil
            }
        } else {
            diarizationStream = nil
        }
        let diarizationConverter: SampleConverter? =
            diarizationStream != nil
            ? try SampleConverter(
                from: format, to: AudioFormat(sampleRate: 16_000, channelCount: 1))
            : nil
        let asrStream = try await components.speech.makeStream(
            locale: locale, source: source, streamID: streamID)
        let mapper = SessionTimeMapper(originNs: originNs)

        let pipeline = StreamPipeline(
            source: source, streamID: streamID, selection: selection, capture: capture,
            ring: ring, writer: writer, asrStream: asrStream,
            diarizationStream: diarizationStream, asrConverter: asrConverter,
            diarizationConverter: diarizationConverter, mapper: mapper,
            chunkCapacityBytes: RingDecoder.maxChunkBytes + 64)
        let worker = StreamWorker(session: self, pipeline: pipeline, runState: runState, epoch: 0)
        try await capture.start(
            selection, source: source, timeOriginNs: originNs, writer: writer,
            reporter: reporter)

        let resolvedSources = (try? await capture.listSources()) ?? []
        if actualSources.isEmpty { actualSources = resolvedSources }
        emitCaptureWarnings(source: source, selection: selection)
        return StreamPipelineBox(pipeline: pipeline, worker: worker)
    }

    private func emitCaptureWarnings(source: AudioSourceKind, selection: CaptureSelection) {
        switch selection {
        case .systemWide:
            emitSync(
                .warning(
                    WarningPayload(
                        code: TsumugiWarningCode.systemWideIncludesAllAudio,
                        message: "system-wide capture includes notifications, music, and every app's output",
                        source: source, recoverable: true)))
        case .bundleID:
            emitSync(
                .warning(
                    WarningPayload(
                        code: TsumugiWarningCode.bundleCaptureIncludesWholeApp,
                        message: "bundle capture includes all audio processes of the app; tab isolation is not guaranteed",
                        source: source, recoverable: true)))
        default:
            break
        }
        if source == .microphone {
            emitSync(
                .warning(
                    WarningPayload(
                        code: TsumugiWarningCode.micIndependentOfAppMute,
                        message: "the physical microphone stays live even when the meeting app mutes you; a headset avoids double pickup",
                        source: source, recoverable: true)))
            if case .file = configuration.remote { return }
            emitSync(
                .warning(
                    WarningPayload(
                        code: TsumugiWarningCode.headsetRecommended,
                        message: "microphone echo is cancelled through voice processing against the default output device; matching results are also dropped",
                        source: source, recoverable: true)))
        }
    }

    private func emitSync(_ payload: SessionEvent.Payload) {
        Task { await emit(payload) }
    }

    func sourceKind(for selection: CaptureSelection) -> AudioSourceKind {
        if case .file = selection { return .file }
        return .remote
    }
}
