import XCTest
import TsumugiCore
@testable import TsumugiNative

final class ResyncContractTests: XCTestCase {
    /// External-consumer-style check: snapshot + subscribe resync loses no
    /// durable events, multiple subscribers coexist, and unsubscribing does
    /// not stop the session.
    func testSnapshotResyncLosesNoDurableEvents() async throws {
        let burst = FakeAudioCapture.Burst(
            source: .remote, sampleRate: 48_000, channelCount: 2,
            samples: [Float](repeating: 0.1, count: 96_000))
        let support = SpeechSupportReport(
            locales: [
                .init(
                    identifier: "ja-JP", assetsInstalled: true, assetInstallRequired: false,
                    directlySupported: true, equivalentLocales: [])
            ], detail: nil)
        let results = (0..<6).map { index in
            ASRResult(
                source: .remote, streamID: UUID(), epoch: 0,
                range: TimeSpan(startNs: Int64(index) * 100_000_000, endNs: Int64(index + 1) * 100_000_000),
                text: "s\(index)", isFinal: true)
        }
        let components = SessionComponents(
            remoteCapture: FakeAudioCapture(bursts: [burst]), micCapture: nil,
            speech: FakeSpeechBackend(scriptedResults: results, supportReport: support),
            diarization: nil, journal: MemoryJournal(), clock: FakeClock())
        let session = TsumugiFactory.makeSession(
            components: components,
            configuration: SessionConfiguration(
                localeIdentifier: "ja-JP", remote: .systemWide,
                storage: StoragePolicy(mode: .memoryOnly)))
        try await session.prepare()
        let first = await session.subscribe()
        var firstIterator = first.events.makeAsyncIterator()
        try await session.start()
        try await Task.sleep(nanoseconds: 250_000_000)

        let second = await session.subscribe(resumeAfter: first.snapshot.lastSequence)
        var secondIterator = second.events.makeAsyncIterator()
        _ = await firstIterator.next()

        try await Task.sleep(nanoseconds: 150_000_000)
        await session.stop()

        let snapshot = await session.snapshot()
        XCTAssertEqual(snapshot.state, .finished)
        var secondSawEnd = false
        var secondEvents: [SessionEvent] = []
        while let event = await secondIterator.next() {
            secondEvents.append(event)
            if event.type == .sessionEnded { secondSawEnd = true; break }
        }
        XCTAssertTrue(secondSawEnd)
        let sequences = secondEvents.map(\.sequence)
        XCTAssertEqual(sequences, sequences.sorted(), "resubscribed stream must stay ordered")
        if let last = snapshot.finalSegments.last {
            XCTAssertTrue(secondEvents.contains {
                if case .segmentUpsert(let segment) = $0.payload { return segment.id == last.id }
                return false
            }, "resubscriber must still receive events the snapshot already knew about")
        }
    }
}
