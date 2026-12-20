// Session runtime: per-stream worker that owns one capture pipeline end to
// end (ring -> chunk -> convert -> ASR feed + diarization feed). Workers run
// off the session actor and report back through actor methods. Mutable
// counters live in a Mutex; stop signaling is atomic; no shared mutable
// pipeline state.

import Accelerate
import Foundation
import Synchronization

/// Everything a session needs to run. Built by the composition root
/// (TsumugiNative) or tests; Core never constructs concrete adapters.
public struct SessionComponents: Sendable {
    public var remoteCapture: any AudioCapture
    /// Required when configuration.microphoneDeviceUID != nil.
    public var micCapture: (any AudioCapture)?
    public var speech: any SpeechRecognitionBackend
    public var diarization: (any SpeakerDiarizationBackend)?
    public var journal: (any TranscriptJournal)?
    public var clock: any SessionClock

    public init(
        remoteCapture: any AudioCapture, micCapture: (any AudioCapture)?,
        speech: any SpeechRecognitionBackend, diarization: (any SpeakerDiarizationBackend)?,
        journal: (any TranscriptJournal)?, clock: any SessionClock
    ) {
        self.remoteCapture = remoteCapture
        self.micCapture = micCapture
        self.speech = speech
        self.diarization = diarization
        self.journal = journal
        self.clock = clock
    }
}

/// Shared stop/draining flags between the session actor and worker tasks.
final class RunState: Sendable {
    private let draining = Atomic<Bool>(false)

    func beginDrain() { draining.store(true, ordering: .releasing) }
    var isDraining: Bool { draining.load(ordering: .acquiring) }
}

/// Immutable per-stream pipeline pieces. Everything mutable is inside
/// StreamWorker's mutex-protected state.
struct StreamPipeline {
    let source: AudioSourceKind
    let streamID: UUID
    let selection: CaptureSelection
    let capture: any AudioCapture
    let ring: SPSCByteRing
    let writer: RingFrameWriter
    let asrStream: any SpeechRecognitionStream
    let diarizationStream: (any DiarizationStream)?
    let asrConverter: SampleConverter?
    let diarizationConverter: SampleConverter?
    let mapper: SessionTimeMapper
    let chunkCapacityBytes: Int
}

final class StreamWorker: @unchecked Sendable {
    struct MutableState {
        var epoch: Int
        var nextSequence: Int64 = 0
        var lastDroppedTotal: UInt64 = 0
        var lastSessionTimeNs: Int64 = 0
        var lastLevelEmitNs: Int64 = 0
        /// Set when diarization feeding failed; ASR feeding continues.
        var diarizationDisabled = false
    }

    let session: Session
    let pipeline: StreamPipeline
    let runState: RunState
    private let state: Mutex<MutableState>
    private let scratch: UnsafeMutableRawPointer
    private let scratchCapacity: Int

    init(session: Session, pipeline: StreamPipeline, runState: RunState, epoch: Int) {
        self.session = session
        self.pipeline = pipeline
        self.runState = runState
        self.state = Mutex(MutableState(epoch: epoch))
        self.scratchCapacity = pipeline.chunkCapacityBytes
        self.scratch = UnsafeMutableRawPointer.allocate(
            byteCount: scratchCapacity, alignment: 64)
    }

    deinit {
        scratch.deallocate()
    }

    var streamID: UUID { pipeline.streamID }
    var source: AudioSourceKind { pipeline.source }

    /// Pop-drain loop. Exits when draining and the ring is empty, or on
    /// cancellation. Bounded 4 ms idle poll keeps latency low without a
    /// wakeup channel from the realtime callback.
    func run() async {
        while !Task.isCancelled {
            var poppedAny = false
            while !Task.isCancelled {
                guard await popAndProcessOne() else { break }
                poppedAny = true
            }
            if Task.isCancelled { break }
            if poppedAny { continue }
            if runState.isDraining { break }
            try? await Task.sleep(nanoseconds: 4_000_000)
        }
        await pipeline.asrStream.finish()
        await pipeline.diarizationStream?.finish()
    }
    /// Pops one record and processes it. False when the ring is empty.
    private func popAndProcessOne() async -> Bool {
        var recordBody: UnsafeRawBufferPointer?
        let popped = pipeline.ring.popRecord(
            scratch: scratch, scratchCapacity: scratchCapacity
        ) { body in
            recordBody = UnsafeRawBufferPointer(
                start: body.baseAddress, count: body.count)
        }
        guard popped, let body = recordBody,
            let (header, samples) = RingDecoder.decode(body)
        else { return false }

        let sessionTimeNs = pipeline.mapper.sessionTime(header.hostTimeNs)
        let sequence = state.withLock { s -> Int64 in
            let seq = s.nextSequence
            s.nextSequence += 1
            s.lastSessionTimeNs = sessionTimeNs
            return seq
        }

        await reportOverflowGaps(header: header, sessionTimeNs: sessionTimeNs)
        await emitTelemetry(
            samples: samples, sessionTimeNs: sessionTimeNs,
            sampleRate: header.sampleRate, channelCount: Int(header.channelCount))

        let chunk = AudioChunk(
            source: pipeline.source, streamID: pipeline.streamID, epoch: Int(header.epoch),
            sequence: sequence, hostTimeNs: header.hostTimeNs, sessionTimeNs: sessionTimeNs,
            format: AudioFormat(
                sampleRate: header.sampleRate, channelCount: Int(header.channelCount)),
            frameCount: Int(header.frameCount), samples: Array(samples))

        await feed(chunk: chunk)
        return true
    }

    private func feed(chunk: AudioChunk) async {
        let asrReady: AudioChunk
        if let converter = pipeline.asrConverter {
            do {
                asrReady = try converter.convert(chunk)
            } catch {
                Task { await session.reportWorkerError(source: pipeline.source, error: error) }
                return
            }
        } else {
            asrReady = chunk
        }
        do {
            try await pipeline.asrStream.feed(asrReady)
        } catch {
            Task { await session.reportWorkerError(source: pipeline.source, error: error) }
            return
        }

        let diarState = state.withLock { $0.diarizationDisabled }
        if !diarState, let diarizationStream = pipeline.diarizationStream {
            let diaReady: AudioChunk
            if let converter = pipeline.diarizationConverter {
                do {
                    diaReady = try converter.convert(chunk)
                } catch {
                    await disableDiarization(reason: "conversion failed: \(error)")
                    return
                }
            } else {
                diaReady = chunk
            }
            if ProcessInfo.processInfo.environment["TSUMUGI_TRACE"] == "1" {
                FileHandle.standardError.write(Data("worker.dia seq=\(chunk.sequence)\n".utf8))
            }
            do {
                try await diarizationStream.feed(diaReady)
            } catch {
                await disableDiarization(reason: "\(error)")
            }
        }
    }

    /// Fail-open: diarization trouble never stops STT. Disable the
    /// fan-out, warn once; the session decides whether it is fatal.
    private func disableDiarization(reason: String) async {
        let shouldReport = state.withLock { s -> Bool in
            if s.diarizationDisabled { return false }
            s.diarizationDisabled = true
            return true
        }
        guard shouldReport else { return }
        await session.diarizationFailed(source: pipeline.source, reason: reason)
    }

    private func reportOverflowGaps(header: RingRecordHeader, sessionTimeNs: Int64) async {
        let droppedTotal = pipeline.ring.totalDroppedFrames
        let lastSeen = state.withLock { $0.lastDroppedTotal }
        guard droppedTotal > lastSeen else { return }
        state.withLock { $0.lastDroppedTotal = droppedTotal }
        let delta = Int(droppedTotal - lastSeen)
        let rangeStart = state.withLock { $0.lastSessionTimeNs }
        let range = TimeSpan(startNs: rangeStart, endNs: sessionTimeNs)
        await session.reportGap(
            source: pipeline.source, streamID: pipeline.streamID, epoch: Int(header.epoch),
            range: range, reason: "ring buffer overflow", droppedFrames: delta)
    }

    private func emitTelemetry(
        samples: UnsafeBufferPointer<Float>, sessionTimeNs: Int64,
        sampleRate: Double, channelCount: Int
    ) async {
        // Per-chunk volatile level and spectrum (natural chunk cadence ≈
        // 20-50 Hz), plus the throttled metrics event.
        var sumSquares: Double = 0
        var peakLinear: Float = 0
        for sample in samples {
            sumSquares += Double(sample) * Double(sample)
            let magnitude = abs(sample)
            if magnitude > peakLinear { peakLinear = magnitude }
        }
        let rms = (sumSquares / Double(max(1, samples.count))).squareRoot()
        let rmsDb = rms > 0 ? 20 * log10(rms) : nil
        let peakDb = peakLinear > 0 ? 20 * log10(Double(peakLinear)) : nil
        await session.reportAudioLevel(
            AudioLevelReading(
                source: pipeline.source, streamID: pipeline.streamID, rmsDbfs: rmsDb,
                peakDbfs: peakDb, atNs: sessionTimeNs))
        let spectrumBins = SpeechSpectrum.bins(
            samples: samples, sampleRate: sampleRate, channelCount: channelCount)
        await session.reportSpectrum(
            source: pipeline.source, streamID: pipeline.streamID, bins: spectrumBins,
            atNs: sessionTimeNs, sampleRate: sampleRate)
        let last = state.withLock { $0.lastLevelEmitNs }
        guard sessionTimeNs - last >= 500_000_000 else { return }
        state.withLock { $0.lastLevelEmitNs = sessionTimeNs }
        let db = rmsDb ?? -120
        await session.reportMetrics(
            MetricsPayload(
                queueDepth: nil, queueHighWater: nil, inputLevelDb: db, asrLagNs: nil,
                diarizationBacklogNs: nil,
                droppedFramesTotal: Int64(pipeline.ring.totalDroppedFrames)))
    }
}

/// Real-speech magnitude spectrum for telemetry: Hann-windowed vDSP FFT over
/// one decoded chunk, folded to `bandCount` equal-width linear bands spanning
/// 0 Hz..Nyquist of the capture sample rate, normalized so a full-scale tone
/// peaks at ~1.0 and digital silence stays at 0. Latest-value telemetry only;
/// never journaled.
enum SpeechSpectrum {
    static let bandCount = 64

    /// vDSP FFT setups are expensive to create (tens to hundreds of
    /// microseconds); capture chunks repeat a handful of FFT lengths, so keep
    /// one setup per length. Bounded by the distinct chunk sizes a capture
    /// produces.
    private static let setups = Mutex<[Int: OpaquePointer]>([:])

    private static func setup(log2n: vDSP_Length) -> OpaquePointer? {
        let key = Int(log2n)
        return setups.withLock { cache in
            if let existing = cache[key] { return existing }
            guard let created = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else {
                return nil
            }
            cache[key] = created
            return created
        }
    }

    /// The fold is rate-independent (bands are fractions of Nyquist);
    /// `sampleRate` is the capture rate the bands span (375 Hz/bin at 48 kHz).
    /// Capture chunks are interleaved, so multichannel sources are mixed to
    /// mono first: treating `L,R,L,R` as one stream at the frame rate would
    /// halve every measured frequency.
    static func bins(
        samples: UnsafeBufferPointer<Float>, sampleRate: Double, channelCount: Int
    ) -> [Double] {
        let zero = [Double](repeating: 0, count: bandCount)
        let channels = max(1, channelCount)
        guard sampleRate > 0, let base = samples.baseAddress else { return zero }
        let frames = samples.count / channels
        guard frames >= 2 else { return zero }
        if channels == 1 {
            return bins(
                mono: UnsafeBufferPointer(start: base, count: frames),
                sampleRate: sampleRate)
        }
        // Averaging keeps a correlated stereo tone at its full amplitude.
        var mono = [Float](repeating: 0, count: frames)
        for frame in 0..<frames {
            let offset = frame * channels
            var sum: Float = 0
            for channel in 0..<channels {
                sum += base[offset + channel]
            }
            mono[frame] = sum / Float(channels)
        }
        return mono.withUnsafeBufferPointer { buffer in
            bins(mono: buffer, sampleRate: sampleRate)
        }
    }

    private static func bins(
        mono: UnsafeBufferPointer<Float>, sampleRate: Double
    ) -> [Double] {
        let zero = [Double](repeating: 0, count: bandCount)
        let n = mono.count
        guard n >= 2, let base = mono.baseAddress else { return zero }
        let log2n = vDSP_Length(Int(ceil(log2(Double(n)))))
        let fftLength = 1 << Int(log2n)
        let half = fftLength / 2
        guard let fftSetup = setup(log2n: log2n) else { return zero }

        var window = [Float](repeating: 0, count: n)
        vDSP_hann_window(&window, vDSP_Length(n), Int32(vDSP_HANN_DENORM))
        var windowSum: Float = 0
        vDSP_sve(window, 1, &windowSum, vDSP_Length(n))
        guard windowSum > 0 else { return zero }
        // vDSP's forward transform carries a 2x gain relative to the signed
        // DFT; dividing by half the window sum maps a full-scale tone near a
        // bin center to ~1.0.
        let scale = 2 / windowSum

        // Complex FFT of the real chunk: imags stay zero, so no real-FFT
        // packing quirks; the one-sided magnitudes are bins 0..fftLength/2.
        var reals = [Float](repeating: 0, count: fftLength)
        memcpy(&reals, base, n * MemoryLayout<Float>.size)
        var windowed = [Float](repeating: 0, count: fftLength)
        vDSP_vmul(reals, 1, window, 1, &windowed, 1, vDSP_Length(n))

        var imags = [Float](repeating: 0, count: fftLength)
        var magnitudes = [Float](repeating: 0, count: half + 1)
        windowed.withUnsafeMutableBufferPointer { realPtr in
            imags.withUnsafeMutableBufferPointer { imagPtr in
                var split = DSPSplitComplex(
                    realp: realPtr.baseAddress!, imagp: imagPtr.baseAddress!)
                vDSP_fft_zip(fftSetup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                magnitudes.withUnsafeMutableBufferPointer { magPtr in
                    vDSP_zvabs(&split, 1, magPtr.baseAddress!, 1, vDSP_Length(half + 1))
                }
            }
        }

        // Fold magnitudes into bandCount equal-width bands over 0..Nyquist.
        var bands = [Double](repeating: 0, count: bandCount)
        for band in 0..<bandCount {
            var lo = band * half / bandCount
            var hi = (band + 1) * half / bandCount
            if band == bandCount - 1 { hi = half + 1 }  // top band includes Nyquist
            if hi <= lo { hi = lo + 1 }  // narrower FFT than bands: keep one bin
            lo = min(lo, half)
            hi = min(hi, half + 1)
            var peak: Float = 0
            for k in lo..<hi where magnitudes[k] > peak { peak = magnitudes[k] }
            bands[band] = min(Double(peak) * Double(scale), 1.0)
        }
        return bands
    }
}

enum RingDecoder {
    static let maxChunkBytes =
        2 * 960 * 8 * MemoryLayout<Float>.size + MemoryLayout<RingRecordHeader>.stride + 64

    static func decode(
        _ body: UnsafeRawBufferPointer
    ) -> (header: RingRecordHeader, samples: UnsafeBufferPointer<Float>)? {
        let headerSize = MemoryLayout<RingRecordHeader>.stride
        guard body.count >= headerSize else { return nil }
        let header = body.load(as: RingRecordHeader.self)
        let samplesBytes = body.count - headerSize
        guard samplesBytes % MemoryLayout<Float>.size == 0 else { return nil }
        let pointer = body.baseAddress!.advanced(by: headerSize)
        let count = samplesBytes / MemoryLayout<Float>.size
        return (header, UnsafeBufferPointer(start: pointer.assumingMemoryBound(to: Float.self), count: count))
    }
}

extension UUID {
    /// Module-internal all-zero stream id for single-stream producers.
    static let zero = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
}
