// Session event reduction, polling, and projection helpers for the GUI model.

import Foundation
import TsumugiCore

extension ShiinaAppModel {
    // MARK: - Event application

    func runEventTask(_ stream: AsyncStream<SessionEvent>) {
        eventTask = Task { [weak self] in
            for await event in stream {
                guard let self else { return }
                self.apply(event: event)
            }
            guard let self else { return }
            await self.eventStreamEnded()
        }
    }

    func eventStreamEnded() async {
        guard !isShuttingDown, let session else { return }
        if state == .finished || state == .failed {
            return
        }
        let snapshot = await session.snapshot()
        apply(snapshot: snapshot)
        let subscription = await session.subscribe(resumeAfter: snapshot.lastSequence)
        for event in subscription.replay {
            apply(event: event)
        }
        runEventTask(subscription.events)
    }

    func apply(snapshot: SessionSnapshot) {
        lastSequence = max(lastSequence, snapshot.lastSequence)
        if !(state == .failed && snapshot.state == .finished) {
            state = snapshot.state
        }
        configuration = snapshot.configuration
        startedAt = snapshot.startedAt
        gapCount = max(gapCount, snapshot.gapCount)
        droppedFramesTotal = snapshot.droppedFramesTotal
        actualSources = snapshot.sources
        diarizationActive = snapshot.diarizationActive
        transcript.replace(
            final: snapshot.finalSegments,
            volatile: snapshot.volatileSegments
        )
        rebuildRows()
    }

    func apply(event: SessionEvent) {
        if event.sequence > 0 {
            guard event.sequence > lastSequence else { return }
            lastSequence = event.sequence
        }
        switch event.payload {
        case .sessionStarted(let payload):
            startedAt = payload.startWallTime
            configuration = payload.configuration
            actualSources = payload.actualSources
        case .stateChanged(let newState, _):
            if !(state == .failed && newState == .finished) {
                state = newState
            }
        case .segmentUpsert(let segment):
            if transcript.upsert(segment) {
                rebuildRows()
            }
        case .segmentRemove(let id, let revision, _):
            if transcript.remove(id: id, revision: revision) {
                rebuildRows()
            }
        case .audioGap(let gap):
            gapCount += 1
            transcript.addMarker(
                GapMarker(
                    startNs: gap.range.startNs,
                    source: gap.source,
                    label: "audio gap (\(gap.droppedFrames) frames, \(gap.reason))"
                )
            )
            rebuildRows()
        case .sourceChanged(let payload):
            if let format = payload.format {
                audioFormats[payload.source] = format
            }
        case .warning(let warning):
            warnings.append("\(warning.code.rawValue): \(warning.message)")
            if warnings.count > 50 {
                warnings.removeFirst(warnings.count - 50)
            }
        case .error(let payload):
            errorMessage = payload.message
            errorCode = payload.code
            errorDismissed = false
            needsAssets = payload.code == .assetsMissing
            if payload.fatal {
                state = .failed
            }
        case .metrics(let metrics):
            self.metrics = metrics
            droppedFramesTotal = metrics.droppedFramesTotal
        case .sessionEnded(let ended):
            endedDurationNs = ended.durationNs
            gapCount = max(gapCount, ended.gapCount)
            if state != .failed {
                state = .finished
            }
            pollTask?.cancel()
            pollTask = nil
            session = nil
            eventTask = nil
            audio.stopLive(now: Date())
        }
        now = Date()
    }

    func handleStartError(_ error: Error) {
        let tsumugi = error as? TsumugiError
        errorMessage = tsumugi?.message ?? String(describing: error)
        errorCode = tsumugi?.code
        needsAssets = tsumugi?.code == .assetsMissing
        errorDismissed = false
        state = .failed
        pollTask?.cancel()
        pollTask = nil
        eventTask?.cancel()
        eventTask = nil
        session = nil
        audio.stopLive(now: Date())
    }

    // MARK: - Live telemetry

    func runPollTask(_ session: Session) {
        let interval = Duration.milliseconds(Int64(max(16, 1000 / max(options.fps, 15))))
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            var previous = Date()
            while !Task.isCancelled {
                let levels = await session.currentAudioLevels()
                let readings = await session.currentSpectrum()
                guard let self else { return }
                let current = Date()
                self.ingest(
                    levels: levels,
                    spectra: readings,
                    now: current,
                    deltaTime: current.timeIntervalSince(previous)
                )
                previous = current
                do {
                    try await Task.sleep(for: interval)
                } catch {
                    break
                }
            }
        }
    }

    func ingest(
        levels: [AudioLevelReading],
        spectra: [SpectrumReading],
        now: Date,
        deltaTime: TimeInterval
    ) {
        var store = audio
        store.ingest(
            levels: levels,
            spectra: spectra,
            now: now,
            deltaTime: deltaTime,
            reducedMotion: options.reducedMotion
        )
        audio = store
        self.now = now
    }

    // MARK: - Projection helpers

    func resetForNewSession() {
        transcript = TranscriptStore()
        rows = []
        segmentsTotal = 0
        transcriptRevision &+= 1
        audio = AudioTelemetryStore()
        metrics = nil
        gapCount = 0
        warnings = []
        startedAt = nil
        endedDurationNs = nil
        lastSequence = 0
        state = .idle
        actualSources = []
        diarizationActive = false
        droppedFramesTotal = 0
        audioFormats.removeAll()
        selectedSegmentID = nil
        isShuttingDown = false
        now = Date()
    }

    func rebuildRows() {
        rows = transcript.rows(filter: filter)
        segmentsTotal = transcript.count
        transcriptRevision &+= 1
    }

    static func primarySource(for selection: CaptureSelection) -> AudioSourceKind {
        if case .file = selection { return .file }
        return .remote
    }
}
