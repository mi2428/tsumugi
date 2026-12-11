// Bounded broadcast event delivery with snapshot-resync (SPEC 4.1, 9).
// Each subscriber owns a bounded queue; the consumer's next() hand-off keeps
// memory bounded. Volatile events (partials, metrics) may be dropped under
// pressure; a durable event that cannot fit marks the subscriber stale and
// ends its stream after a stale warning — never a silent drop.

import Foundation
import Synchronization

public struct SubscriptionPolicy: Sendable, Equatable {
    /// Max events buffered per subscriber before volatile events are
    /// coalesced/dropped. Durable events never drop; pressure marks the
    /// subscriber stale instead.
    public var capacity: Int

    public init(capacity: Int = 512) {
        precondition(capacity >= 16)
        self.capacity = capacity
    }
}

final class SubscriberBox: Sendable {
    struct State {
        var buffer: [SessionEvent] = []
        var pending: CheckedContinuation<SessionEvent?, Never>?
        var stale = false
        var finished = false
    }

    let id = UUID()
    let policy: SubscriptionPolicy
    let stream: AsyncStream<SessionEvent>
    private let state = Mutex(State())

    init(policy: SubscriptionPolicy) {
        self.policy = policy
        var boxRef: SubscriberBox?
        self.stream = AsyncStream(unfolding: { await boxRef?.dequeue() ?? nil }) { boxRef = nil }
        boxRef = self
    }

    /// Consumer side: waits for the next event; nil ends the stream (stale or
    /// finished).
    func dequeue() async -> SessionEvent? {
        enum Outcome {
            case event(SessionEvent)
            case end
            case suspend
        }
        return await withCheckedContinuation {
            (continuation: CheckedContinuation<SessionEvent?, Never>) in
            let outcome: Outcome = state.withLock { s -> Outcome in
                if let event = s.buffer.first {
                    s.buffer.removeFirst()
                    return .event(event)
                }
                if s.stale || s.finished {
                    return .end
                }
                s.pending = continuation
                return .suspend
            }
            switch outcome {
            case .event(let event):
                continuation.resume(returning: event)
            case .end:
                continuation.resume(returning: nil)
            case .suspend:
                break
            }
        }
    }

    /// Producer side. Returns false when the subscriber is stale or finished
    /// and must not receive further events.
    func enqueue(_ event: SessionEvent) -> Bool {
        let resume: CheckedContinuation<SessionEvent?, Never>? = state.withLock { s in
            if s.stale || s.finished { return nil }
            if let pending = s.pending {
                s.pending = nil
                return pending
            }
            if s.buffer.count >= policy.capacity {
                if event.isVolatile, s.buffer.contains(where: { $0.isVolatile }) {
                    if let idx = s.buffer.firstIndex(where: { $0.isVolatile }) {
                        s.buffer.remove(at: idx)
                    }
                    s.buffer.append(event)
                    return nil
                }
                if event.isVolatile {
                    return nil
                }
                s.stale = true
                return nil
            }
            s.buffer.append(event)
            return nil
        }
        if let resume = resume {
            resume.resume(returning: event)
        }
        return isReceiving
    }

    var isReceiving: Bool {
        state.withLock { !$0.stale && !$0.finished }
    }

    /// Terminal path for a stale subscriber: everything accepted so far, then
    /// the stale warning, then end-of-stream.
    func terminateWithStale(_ warning: SessionEvent) {
        let resume: CheckedContinuation<SessionEvent?, Never>? = state.withLock { s in
            s.stale = true
            s.buffer.append(warning)
            let pending = s.pending
            s.pending = nil
            return pending
        }
        resume?.resume(returning: nil)
    }

    func finish() {
        let resume: CheckedContinuation<SessionEvent?, Never>? = state.withLock { s in
            s.finished = true
            let pending = s.pending
            s.pending = nil
            // Buffered events are still delivered: the consumer drains the
            // queue first; dequeue returns nil only once the buffer is empty
            // and finished. Never discard durable buffered events.
            if s.buffer.isEmpty {
                return pending
            }
            return nil
        }
        resume?.resume(returning: nil)
    }
}

/// Fan-out point owned by the session actor. Sequences are assigned by the
/// session before publish. Retention keeps the newest durable events so
/// late/resubscribing consumers can replay.
public final class EventHub: Sendable {
    private struct State {
        var subscribers: [SubscriberBox] = []
        var retention: [SessionEvent] = []
    }

    private let state = Mutex(State())
    private let retentionLimit: Int

    public init(retentionLimit: Int = 4096) {
        self.retentionLimit = retentionLimit
    }

    public var retentionCount: Int {
        state.withLock { $0.retention.count }
    }

    /// Publish to all live subscribers. A subscriber that cannot accept a
    /// durable event is terminated with the stale warning; the consumer
    /// resyncs via snapshot + subscribe(resumeAfter:).
    public func publish(_ event: SessionEvent, sessionID: UUID) {
        var staleBoxes: [SubscriberBox] = []
        state.withLock { s in
            if !event.isVolatile {
                s.retention.append(event)
                if s.retention.count > retentionLimit {
                    s.retention.removeFirst(s.retention.count - retentionLimit)
                }
            }
            var remaining: [SubscriberBox] = []
            for box in s.subscribers {
                if box.enqueue(event) {
                    remaining.append(box)
                } else {
                    staleBoxes.append(box)
                }
            }
            s.subscribers = remaining
        }
        if !staleBoxes.isEmpty {
            let warning = SessionEvent(
                sessionID: sessionID, sequence: -1,
                payload: .warning(
                    WarningPayload(
                        code: TsumugiWarningCode.subscriberStale,
                        message: "delivery stale; resubscribe with snapshot", source: nil,
                        recoverable: false)))
            for box in staleBoxes {
                box.terminateWithStale(warning)
            }
        }
    }

    /// Atomic resync pair: replay retained durable events with a greater
    /// sequence into the new stream, then live events follow in order.
    /// Internal: consumers go through Session.subscribe.
    func resync(
        sessionID: UUID, resumeAfter: Int64?, policy: SubscriptionPolicy
    ) -> (replay: [SessionEvent], stream: AsyncStream<SessionEvent>, box: SubscriberBox) {
        let box = SubscriberBox(policy: policy)
        let replay: [SessionEvent] = state.withLock { s in
            s.subscribers.append(box)
            if let after = resumeAfter {
                return s.retention.filter { $0.sequence > after }
            }
            return []
        }
        for event in replay {
            box.enqueue(event)
        }
        return (replay, box.stream, box)
    }

    public func finishAll() {
        let boxes = state.withLock { s -> [SubscriberBox] in
            let all = s.subscribers
            s.subscribers = []
            return all
        }
        for box in boxes {
            box.finish()
        }
    }
}
