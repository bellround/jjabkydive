import Foundation

// A single attempt. All calls must be serialized by the owner. This type does not
// perform publication, validate a window, enforce a deadline, or deliver callbacks.
struct ResumeTransaction {
    struct Scope: Equatable {
        let task: String
        let generation: UInt64
        let epoch: UInt64
    }

    struct Callback: Equatable {
        let id: UInt64
        let scope: Scope
        let resumeID: UUID?
        let isEmptyLook: Bool
    }

    enum Phase: Equatable {
        case reserved, resumePublished, reading, resultPublished, committing, complete, retired
    }

    enum Reason: Equatable {
        case invalidated, timeout, ambiguous, failure, mismatch, duplicate, overflow, outOfOrder
    }

    enum Decision: Equatable {
        case proceed
        case beginRead(Callback)
        case buffered
        case completed([Callback])
        case retired(Reason)
        case ignored
    }

    let nonce: UUID
    let scope: Scope
    let capacity: Int
    private(set) var phase: Phase = .reserved
    private(set) var retirement: Reason?
    private var lastID: UInt64?
    private var pending: [Callback] = []
    private var publicationNotificationSeen = false

    init(scope: Scope, capacity: Int) {
        precondition(capacity > 0 && capacity <= 1024)
        self.scope = scope
        self.capacity = capacity
        self.nonce = UUID()
    }

    private mutating func retire(_ reason: Reason) -> Decision {
        guard phase != .complete && phase != .retired else { return .ignored }
        pending.removeAll()
        phase = .retired
        retirement = reason
        return .retired(reason)
    }

    // The caller proves actual publication at the transport boundary, not merely
    // that a write was queued or that its completion callback arrived.
    mutating func resumePublished(scope live: Scope) -> Decision {
        guard phase != .complete && phase != .retired else { return .ignored }
        guard live == scope else { return retire(.invalidated) }
        guard !publicationNotificationSeen else { return retire(.duplicate) }
        publicationNotificationSeen = true
        switch phase {
        case .reserved: phase = .resumePublished; return .proceed
        // A callback can observe the publication ticket before the writer's
        // notification; that notification is not a second publication.
        case .reading, .resultPublished, .committing: return .proceed
        default: return retire(.duplicate)
        }
    }

    // publicationProven is meaningful only for the initial callback, and must
    // reflect this attempt's actual published ticket, never callback ordering.
    mutating func receive(_ callback: Callback, publicationProven: Bool = false) -> Decision {
        guard phase != .complete && phase != .retired else { return .ignored }
        guard callback.scope == scope else { return retire(.mismatch) }
        if let last = lastID, callback.id <= last {
            return retire(callback.id == last ? .duplicate : .outOfOrder)
        }
        switch phase {
        case .reserved, .resumePublished:
            guard phase == .resumePublished || publicationProven else { return retire(.ambiguous) }
            guard callback.isEmptyLook, callback.resumeID == nonce else { return retire(.mismatch) }
            lastID = callback.id
            phase = .reading
            return .beginRead(callback)
        case .resultPublished, .committing:
            // A second tagged look is never an ordinary callback.
            guard callback.resumeID == nil else { return retire(.duplicate) }
            guard pending.count < capacity else { return retire(.overflow) }
            lastID = callback.id
            pending.append(callback)
            return .buffered
        case .reading:
            return retire(.ambiguous)
        case .complete, .retired:
            return .ignored
        }
    }

    mutating func resultPublished(scope live: Scope) -> Decision {
        guard phase != .complete && phase != .retired else { return .ignored }
        guard live == scope else { return retire(.invalidated) }
        guard phase == .reading else { return retire(.ambiguous) }
        phase = .resultPublished
        return .proceed
    }

    mutating func beginCommit(scope live: Scope) -> Decision {
        guard phase != .complete && phase != .retired else { return .ignored }
        guard live == scope else { return retire(.invalidated) }
        guard phase == .resultPublished else { return retire(.ambiguous) }
        phase = .committing
        return .proceed
    }

    // Returning the FIFO authorizes delivery only after the caller's successful
    // native commit and a fresh scope check. Publication is not child acceptance.
    mutating func commitSucceeded(scope live: Scope) -> Decision {
        guard phase != .complete && phase != .retired else { return .ignored }
        guard live == scope else { return retire(.invalidated) }
        guard phase == .committing else { return retire(.ambiguous) }
        let callbacks = pending
        pending.removeAll()
        phase = .complete
        return .completed(callbacks)
    }

    mutating func invalidate() -> Decision { retire(.invalidated) }
    mutating func timeout() -> Decision { retire(.timeout) }
    mutating func fail() -> Decision { retire(.failure) }
    mutating func publicationAmbiguous() -> Decision { retire(.ambiguous) }
}
