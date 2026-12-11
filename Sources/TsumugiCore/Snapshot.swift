// Point-in-time session state for consumers (SPEC 4.1: level, mic state,
// active sources, diarization state, times, storage, gaps, lag are all
// observable here or via events).

import Foundation

public struct SessionSnapshot: Codable, Sendable, Equatable {
    public var sessionID: UUID
    public var state: SessionState
    public var configuration: SessionConfiguration
    /// Sequence of the last event this snapshot incorporates. A consumer
    /// passing it to subscribe(resumeAfter:) misses nothing between the
    /// snapshot and the live stream.
    public var lastSequence: Int64
    public var finalSegments: [TranscriptSegment]
    public var volatileSegments: [TranscriptSegment]
    public var sources: [AudioSourceInfo]
    public var micActive: Bool
    public var diarizationActive: Bool
    public var diarizationDegraded: Bool
    public var gapCount: Int
    public var droppedFramesTotal: Int64
    public var startedAt: Date?
    public var incomplete: Bool

    public init(
        sessionID: UUID, state: SessionState, configuration: SessionConfiguration,
        lastSequence: Int64, finalSegments: [TranscriptSegment],
        volatileSegments: [TranscriptSegment], sources: [AudioSourceInfo], micActive: Bool,
        diarizationActive: Bool, diarizationDegraded: Bool, gapCount: Int,
        droppedFramesTotal: Int64, startedAt: Date?, incomplete: Bool
    ) {
        self.sessionID = sessionID
        self.state = state
        self.configuration = configuration
        self.lastSequence = lastSequence
        self.finalSegments = finalSegments
        self.volatileSegments = volatileSegments
        self.sources = sources
        self.micActive = micActive
        self.diarizationActive = diarizationActive
        self.diarizationDegraded = diarizationDegraded
        self.gapCount = gapCount
        self.droppedFramesTotal = droppedFramesTotal
        self.startedAt = startedAt
        self.incomplete = incomplete
    }
}
