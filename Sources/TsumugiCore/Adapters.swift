// Adapter contracts (SPEC 4.1). Concrete SDK types stay inside adapter
// modules; Core sees only these abstractions. Every protocol is injectable
// with fakes.

import Foundation

/// Interleaved linear PCM format of an audio chunk.
public struct AudioFormat: Codable, Sendable, Equatable {
    public var sampleRate: Double
    public var channelCount: Int

    public init(sampleRate: Double, channelCount: Int) {
        self.sampleRate = sampleRate
        self.channelCount = channelCount
    }
}

/// A description of an audio source the consumer can capture. Contains no
/// Apple SDK types; adapter-specific handles stay in the adapters.
public struct AudioSourceInfo: Codable, Sendable, Equatable, Identifiable {
    public enum Kind: String, Codable, Sendable {
        case outputProcess
        case inputDevice
        case file
    }
    public var id: String
    public var kind: Kind
    /// Process id for outputProcess sources; nil otherwise.
    public var pid: Int32?
    public var bundleID: String?
    public var name: String?
    public var uid: String?

    public init(
        id: String, kind: Kind, pid: Int32? = nil, bundleID: String? = nil, name: String? = nil,
        uid: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.pid = pid
        self.bundleID = bundleID
        self.name = name
        self.uid = uid
    }
}

/// One owned block of audio on the session timeline. `samples` is owned
/// (value-copied) by this struct — the producer's ring memory is never
/// aliased. `sequence` is per-stream monotonic; `epoch` increments on
/// reconnection.
public struct AudioChunk: Sendable {
    public var source: AudioSourceKind
    public var streamID: UUID
    public var epoch: Int
    public var sequence: Int64
    /// Host time converted to nanoseconds.
    public var hostTimeNs: Int64
    /// Session-relative time of the first frame (ns since session start).
    public var sessionTimeNs: Int64
    public var format: AudioFormat
    public var frameCount: Int
    /// Interleaved Float32 samples; count == frameCount * channelCount.
    public var samples: [Float]

    public init(
        source: AudioSourceKind, streamID: UUID, epoch: Int, sequence: Int64, hostTimeNs: Int64,
        sessionTimeNs: Int64, format: AudioFormat, frameCount: Int, samples: [Float]
    ) {
        self.source = source
        self.streamID = streamID
        self.epoch = epoch
        self.sequence = sequence
        self.hostTimeNs = hostTimeNs
        self.sessionTimeNs = sessionTimeNs
        self.format = format
        self.frameCount = frameCount
        self.samples = samples
    }

    public var time: TimeSpan {
        let frameNs = Int64((1_000_000_000.0 / format.sampleRate).rounded())
        return TimeSpan(startNs: sessionTimeNs, endNs: sessionTimeNs + frameNs * Int64(frameCount))
    }
}

/// Realtime-safe writer handed to an AudioCapture. Implementations must not
/// allocate, lock (beyond SPSC atomics), log, or block.
public protocol AudioChunkWriter: Sendable {
    /// Returns false when the ring is full; the writer must then count the
    /// dropped frames (surface as audio.gap) and continue.
    func write(
        streamID: UUID, epoch: Int, sequence: Int64, hostTimeNs: Int64, sampleRate: Double,
        channelCount: Int, frames: UnsafeBufferPointer<Float>
    ) -> Bool

    /// Free capacity in bytes. Non-realtime producers (file input) poll this
    /// for source-side backpressure; realtime producers must not wait on it.
    var freeBytes: Int { get }
}

/// Async reporting channel for capture-side events (gaps, source changes,
/// levels). Never called from the realtime callback.
public protocol AudioEventReporting: Sendable {
    func reportGap(_ gap: AudioGapPayload) async
    func reportSourceChanged(_ change: SourceChangedPayload) async
    func reportWarning(_ warning: WarningPayload) async
    func reportLevel(_ levelDb: Double) async
}

/// An audio capture adapter for one source kind.
public protocol AudioCapture: Sendable {
    /// Enumerate capturable sources for consumer display.
    func listSources() async throws -> [AudioSourceInfo]
    /// Resolve the concrete capture format for a selection (validates it:
    /// throws captureFailed for unknown PIDs/devices, capturePermissionDenied
    /// when the platform refuses). Called before start; ring capacity derives
    /// from the returned format.
    func resolveFormat(for selection: CaptureSelection) async throws -> AudioFormat
    /// Start capturing `selection` into the provided writer/reporter. Returns
    /// after capture is live. Re-validates the selection at start time.
    /// `timeOriginNs` is the session clock origin: realtime captures use the
    /// mach clock (same epoch), paced file captures derive sample times from
    /// it so timestamps follow audio content, not pacing jitter.
    func start(
        _ selection: CaptureSelection, source: AudioSourceKind, timeOriginNs: Int64,
        writer: any AudioChunkWriter, reporter: any AudioEventReporting
    ) async throws
    /// Stop and release every owned HAL object. Idempotent.
    func stop() async
}

public struct SpeechSupportReport: Codable, Sendable, Equatable {
    public struct LocaleSupport: Codable, Sendable, Equatable {
        public var identifier: String
        public var assetsInstalled: Bool
        public var assetInstallRequired: Bool
        public var directlySupported: Bool
        public var equivalentLocales: [String]

        public init(
            identifier: String, assetsInstalled: Bool, assetInstallRequired: Bool,
            directlySupported: Bool, equivalentLocales: [String]
        ) {
            self.identifier = identifier
            self.assetsInstalled = assetsInstalled
            self.assetInstallRequired = assetInstallRequired
            self.directlySupported = directlySupported
            self.equivalentLocales = equivalentLocales
        }
    }
    public var locales: [LocaleSupport]
    public var detail: String?

    public init(locales: [LocaleSupport], detail: String?) {
        self.locales = locales
        self.detail = detail
    }
}

public struct AssetInstallProgress: Codable, Sendable, Equatable {
    public enum Phase: String, Codable, Sendable {
        case waiting
        case downloading
        case installing
        case completed
        case failed
        case cancelled
    }
    public var phase: Phase
    public var progress: Double?
    public var detail: String?

    public init(phase: Phase, progress: Double?, detail: String?) {
        self.phase = phase
        self.progress = progress
        self.detail = detail
    }
}

/// One finalized or volatile recognition result already mapped to session
/// time. Adapters translate SDK result types into this; Core never sees the
/// SDK.
public struct ASRResult: Sendable, Equatable {
    public var source: AudioSourceKind
    public var streamID: UUID
    public var epoch: Int
    public var range: TimeSpan
    public var text: String
    public var isFinal: Bool
    public var tokens: [TimedToken]?

    public init(
        source: AudioSourceKind, streamID: UUID, epoch: Int, range: TimeSpan, text: String,
        isFinal: Bool, tokens: [TimedToken]? = nil
    ) {
        self.source = source
        self.streamID = streamID
        self.epoch = epoch
        self.range = range
        self.text = text
        self.isFinal = isFinal
        self.tokens = tokens
    }
}

/// A single-locale transcription stream. `feed` is ordered; `finish` closes
/// the input; `results` must be consumed concurrently by the caller.
public protocol SpeechRecognitionStream: Sendable {
    func feed(_ chunk: AudioChunk) async throws
    func finish() async
    var results: AsyncThrowingStream<ASRResult, Error> { get }
}

public protocol SpeechRecognitionBackend: Sendable {
    /// Locale + asset availability for the support surface.
    func support() async -> SpeechSupportReport
    /// Explicit asset installation. Never called implicitly by session start.
    func installAssets(locale: Locale) async throws
    func assetInstallProgress(locale: Locale) -> AsyncStream<AssetInstallProgress>
    /// The audio format this backend wants fed. Conversion is done by the
    /// pipeline worker, never by force-resampling the capture.
    func preferredFormat(locale: Locale) async throws -> AudioFormat
    func makeStream(locale: Locale, source: AudioSourceKind, streamID: UUID) async throws
        -> any SpeechRecognitionStream
}

public struct DiarizationAssetStatus: Codable, Sendable, Equatable {
    public var installed: Bool
    public var installRequired: Bool
    public var detail: String?

    public init(installed: Bool, installRequired: Bool, detail: String?) {
        self.installed = installed
        self.installRequired = installRequired
        self.detail = detail
    }
}

public struct SpeakerInterval: Sendable, Equatable {
    public var time: TimeSpan
    public var speakerIndex: Int

    public init(time: TimeSpan, speakerIndex: Int) {
        self.time = time
        self.speakerIndex = speakerIndex
    }
}

/// Committed diarization output on the session timeline. `watermarkNs` is
/// the exclusive lower bound of anything still volatile: all intervals that
/// end at or before it are final from the model's perspective.
public struct DiarizationUpdate: Sendable, Equatable {
    public var streamID: UUID
    public var epoch: Int
    public var intervals: [SpeakerInterval]
    public var watermarkNs: Int64

    public init(streamID: UUID, epoch: Int, intervals: [SpeakerInterval], watermarkNs: Int64) {
        self.streamID = streamID
        self.epoch = epoch
        self.intervals = intervals
        self.watermarkNs = watermarkNs
    }
}

public protocol DiarizationStream: Sendable {
    func feed(_ chunk: AudioChunk) async throws
    func finish() async
    var updates: AsyncThrowingStream<DiarizationUpdate, Error> { get }
}

public protocol SpeakerDiarizationBackend: Sendable {
    func status() async -> DiarizationAssetStatus
    func installAssets() async throws
    func assetInstallProgress() -> AsyncStream<AssetInstallProgress>
    func makeStream(streamID: UUID) async throws -> any DiarizationStream
}

/// Append-only durable event journal. Implementations buffer and flush per
/// their own policy; `flush` must reach durable storage before returning.
public protocol TranscriptJournal: Sendable {
    func append(_ event: SessionEvent) async throws
    func flush() async throws
    func close() async throws
}

/// Monotonic nanosecond clock with an arbitrary fixed origin.
public protocol SessionClock: Sendable {
    func monotonicNs() -> Int64
}

/// Volatile audio-level reading for one capture stream. Produced by the
/// capture worker per chunk (~20-50 Hz, natural chunk cadence); consumed as
/// latest-value telemetry by RPC clients. Not a durable event; never
/// journaled, never part of the snapshot.
public struct AudioLevelReading: Codable, Sendable, Equatable {
    public var source: AudioSourceKind
    public var streamID: UUID
    /// dBFS; nil marks pure digital silence (distinct from a missing value).
    public var rmsDbfs: Double?
    public var peakDbfs: Double?
    /// Session-relative time of the measured chunk (last frame's timestamp).
    public var atNs: Int64

    public init(
        source: AudioSourceKind, streamID: UUID, rmsDbfs: Double?, peakDbfs: Double?,
        atNs: Int64
    ) {
        self.source = source
        self.streamID = streamID
        self.rmsDbfs = rmsDbfs
        self.peakDbfs = peakDbfs
        self.atNs = atNs
    }
}
