import XCTest
import TsumugiCore
@testable import TsumugiNative

final class SessionLifecycleTests: XCTestCase {
    func makeComponents(
        bursts: [FakeAudioCapture.Burst], results: [ASRResult],
        diarization: FakeDiarizationBackend? = nil
    ) -> SessionComponents {
        let support = SpeechSupportReport(
            locales: [
                .init(
                    identifier: "ja-JP", assetsInstalled: true, assetInstallRequired: false,
                    directlySupported: true, equivalentLocales: [])
            ], detail: nil)
        return SessionComponents(
            remoteCapture: FakeAudioCapture(bursts: bursts),
            micCapture: nil,
            speech: FakeSpeechBackend(scriptedResults: results, supportReport: support),
            diarization: diarization, journal: MemoryJournal(), clock: FakeClock())
    }

    func makeSegment(
        _ text: String, startNs: Int64, endNs: Int64, isFinal: Bool, streamID: UUID = UUID()
    ) -> ASRResult {
        ASRResult(
            source: .remote, streamID: streamID, epoch: 0,
            range: TimeSpan(startNs: startNs, endNs: endNs), text: text, isFinal: isFinal)
    }

    func testLifecycleAndEventFlowWithFakeAdapters() async throws {
        let burst = FakeAudioCapture.Burst(
            source: .remote, sampleRate: 48_000, channelCount: 2,
            samples: [Float](repeating: 0.1, count: 96_000))
        let stream = UUID()
        let results = [
            makeSegment("部分的", startNs: 0, endNs: 1_000_000_000, isFinal: false, streamID: stream),
            makeSegment("部分的", startNs: 0, endNs: 1_200_000_000, isFinal: false, streamID: stream),
            makeSegment(
                "部分的なテキスト", startNs: 0, endNs: 1_200_000_000, isFinal: true,
                streamID: stream),
        ]
        let components = makeComponents(bursts: [burst], results: results)
        let configuration = SessionConfiguration(
            localeIdentifier: "ja-JP", remote: .systemWide,
            storage: StoragePolicy(mode: .memoryOnly))
        let session = TsumugiFactory.makeSession(
            components: components, configuration: configuration)
        try await session.prepare()
        let subscription = await session.subscribe()
        var iterator = subscription.events.makeAsyncIterator()

        try await session.start()
        let snapshotBefore = await session.snapshot()
        XCTAssertEqual(snapshotBefore.state, .running)

        try await Task.sleep(nanoseconds: 300_000_000)
        await session.stop()

        let finalSnapshot = await session.snapshot()
        XCTAssertEqual(finalSnapshot.state, .finished)
        XCTAssertEqual(finalSnapshot.finalSegments.count, 1)
        XCTAssertTrue(finalSnapshot.finalSegments.first?.textFinal ?? false)
        var collected: [SessionEvent] = []
        while let event = await iterator.next() {
            collected.append(event)
            if event.type == .sessionEnded { break }
        }
        XCTAssertTrue(collected.contains { $0.type == .sessionStarted })
        XCTAssertTrue(
            collected.contains { event in
                if case .stateChanged(let state, _) = event.payload { return state == .running }
                return false
            })
        XCTAssertTrue(
            collected.contains { event in
                if case .segmentUpsert(let segment) = event.payload { return segment.textFinal }
                return false
            })
        let upserts: [TranscriptSegment] = collected.compactMap { event -> TranscriptSegment? in
            guard case .segmentUpsert(let segment) = event.payload else { return nil }
            return segment
        }
        XCTAssertEqual(upserts.count, 3, "two partial revisions and one final")
        if upserts.count == 3 {
            XCTAssertEqual(upserts[1].id, upserts[0].id, "partial revisions keep one id")
            XCTAssertEqual(upserts[2].id, upserts[0].id, "the final keeps the partial's id")
            XCTAssertGreaterThan(upserts[2].revision, upserts[1].revision)
        }
        XCTAssertTrue(collected.contains { $0.type == .sessionEnded })
        let sequences = collected.map(\.sequence)
        XCTAssertEqual(sequences, sequences.sorted())
        XCTAssertEqual(Set(sequences).count, sequences.count, "sequence numbers must be unique")
    }

    func testPrepareFailsWithoutInstalledAssets() async {
        let support = SpeechSupportReport(
            locales: [
                .init(
                    identifier: "en-US", assetsInstalled: false, assetInstallRequired: true,
                    directlySupported: true, equivalentLocales: [])
            ], detail: nil)
        let components = SessionComponents(
            remoteCapture: FakeAudioCapture(bursts: []), micCapture: nil,
            speech: FakeSpeechBackend(scriptedResults: [], supportReport: support),
            diarization: nil, journal: nil, clock: FakeClock())
        let configuration = SessionConfiguration(localeIdentifier: "en-US", remote: .systemWide)
        let session = TsumugiFactory.makeSession(
            components: components, configuration: configuration)
        do {
            try await session.prepare()
            XCTFail("expected assetsMissing")
        } catch let error as TsumugiError {
            XCTAssertEqual(error.code, .assetsMissing)
        } catch {
            XCTFail("unexpected error type \(error)")
        }
        let snapshot = await session.snapshot()
        XCTAssertEqual(snapshot.state, .failed)
    }

    func testDiarizationFailureDegradesButSTTContinues() async throws {
        let burst = FakeAudioCapture.Burst(
            source: .remote, sampleRate: 48_000, channelCount: 2,
            samples: [Float](repeating: 0.05, count: 96_000))
        let results = [
            makeSegment("聞こえています", startNs: 0, endNs: 500_000_000, isFinal: true)
        ]
        let support = SpeechSupportReport(
            locales: [
                .init(
                    identifier: "ja-JP", assetsInstalled: true, assetInstallRequired: false,
                    directlySupported: true, equivalentLocales: [])
            ], detail: nil)
        let components = SessionComponents(
            remoteCapture: FakeAudioCapture(bursts: [burst]), micCapture: nil,
            speech: FakeSpeechBackend(scriptedResults: results, supportReport: support),
            diarization: FakeDiarizationBackend(
                behavior: .failsToStart,
                installedStatus: DiarizationAssetStatus(installed: true, installRequired: false, detail: nil)),
            journal: nil, clock: FakeClock())
        let configuration = SessionConfiguration(
            localeIdentifier: "ja-JP", remote: .systemWide, diarization: .streaming)
        let session = TsumugiFactory.makeSession(
            components: components, configuration: configuration)
        try await session.prepare()
        let subscription = await session.subscribe()
        var iterator = subscription.events.makeAsyncIterator()
        try await session.start()
        try await Task.sleep(nanoseconds: 250_000_000)
        await session.stop()
        let snapshot = await session.snapshot()
        XCTAssertEqual(snapshot.state, .finished)
        XCTAssertEqual(snapshot.diarizationDegraded, true)
        XCTAssertEqual(snapshot.finalSegments.count, 1)
        var sawDegradedWarning = false
        while let event = await iterator.next() {
            if case .warning(let payload) = event.payload,
                payload.code == TsumugiWarningCode.diarizationDegraded
            {
                sawDegradedWarning = true
            }
            if event.type == .sessionEnded { break }
        }
        XCTAssertTrue(sawDegradedWarning)
    }

    func testSpeakerAttributionArrivesAfterFinalWithoutTouchingText() async throws {
        let burst = FakeAudioCapture.Burst(
            source: .remote, sampleRate: 48_000, channelCount: 2,
            samples: [Float](repeating: 0.1, count: 96_000))
        let results = [
            makeSegment("誰の話か", startNs: 0, endNs: 1_000_000_000, isFinal: true)
        ]
        let intervals = [
            SpeakerInterval(time: TimeSpan(startNs: 0, endNs: 1_500_000_000), speakerIndex: 0)
        ]
        let support = SpeechSupportReport(
            locales: [
                .init(
                    identifier: "ja-JP", assetsInstalled: true, assetInstallRequired: false,
                    directlySupported: true, equivalentLocales: [])
            ], detail: nil)
        let components = SessionComponents(
            remoteCapture: FakeAudioCapture(bursts: [burst]), micCapture: nil,
            speech: FakeSpeechBackend(scriptedResults: results, supportReport: support),
            diarization: FakeDiarizationBackend(
                behavior: .updatesPerChunk([(intervals: intervals, watermarkNs: 1_500_000_000)]),
                installedStatus: DiarizationAssetStatus(installed: true, installRequired: false, detail: nil)),
            journal: nil, clock: FakeClock())
        let configuration = SessionConfiguration(
            localeIdentifier: "ja-JP", remote: .systemWide, diarization: .streaming)
        let session = TsumugiFactory.makeSession(
            components: components, configuration: configuration)
        try await session.prepare()
        _ = await session.subscribe()
        try await session.start()
        try await Task.sleep(nanoseconds: 400_000_000)
        await session.stop()
        let snapshot = await session.snapshot()
        let attributed = snapshot.finalSegments.first
        XCTAssertEqual(attributed?.speaker.kind, .identified)
        XCTAssertEqual(attributed?.speaker.speakerIDs, ["S1"])
        XCTAssertTrue(attributed?.speakerFinal ?? false)
        XCTAssertEqual(attributed?.text, "誰の話か")
    }
}
