/// A capture lease in monotonic clock units. The pixels and the latest evidence that they
/// still describe the game are separate: idle delivery can renew only an existing picture.
struct GameFrameFreshness<Picture> {
    enum Loss: Error, Equatable {
        case noInitialFrame, stalled, invalid, blank, suspended, stopped, oldDecision
    }

    enum Delivery {
        case picture(Picture), idle, unavailable(Loss)
    }

    struct Snapshot {
        let picture: Picture
        let displayTime: UInt64
    }

    enum State {
        case waiting, live(Snapshot), lost(Loss)
    }

    private let startedAt: UInt64, startupGrace: UInt64, lifetime: UInt64
    private var latest: Snapshot?
    private var loss: Loss?

    init(startedAt: UInt64, startupGrace: UInt64, lifetime: UInt64) {
        self.startedAt = startedAt
        self.startupGrace = startupGrace
        self.lifetime = lifetime
    }

    private func young(_ time: UInt64, at now: UInt64, within limit: UInt64) -> Bool {
        time <= now && now - time < limit
    }

    private mutating func lose(_ reason: Loss) -> State {
        latest = nil
        loss = reason
        return .lost(reason)
    }

    mutating func state(at now: UInt64, decision: Snapshot? = nil) -> State {
        if let loss { return .lost(loss) }
        if let latest {
            guard young(latest.displayTime, at: now, within: lifetime) else { return lose(.stalled) }
            // A new delivery does not make a slow decision based on older evidence safe.
            if let decision, !young(decision.displayTime, at: now, within: lifetime) {
                return .lost(.oldDecision)
            }
            return .live(latest)
        }
        return young(startedAt, at: now, within: startupGrace) ? .waiting : lose(.noInitialFrame)
    }

    mutating func receive(_ delivery: Delivery, displayedAt time: UInt64?, at now: UInt64) {
        guard loss == nil else { return }
        if case .unavailable(.stopped) = delivery { _ = lose(.stopped); return }
        // Don't bridge an expired lease, even if the worker hadn't checked it yet.
        if case .lost = state(at: now) { return }
        if case .unavailable(let reason) = delivery {
            if latest != nil { _ = lose(reason) }  // grace is only before the first picture
            return
        }
        guard let time, time > 0, time <= now else {
            if latest != nil { _ = lose(.invalid) }
            return
        }
        guard young(time, at: now, within: lifetime), latest.map({ time > $0.displayTime }) ?? true else { return }
        switch delivery {
        case .picture(let picture): latest = Snapshot(picture: picture, displayTime: time)
        case .idle:
            if let latest { self.latest = Snapshot(picture: latest.picture, displayTime: time) }
        case .unavailable: break  // handled above
        }
    }
}

/// Run outside capture/Player locks: the caller guard may block. Check local cancellation
/// and capture again on return, before handing off a new effect (never for a key-up).
func withGameEffectChecks(_ check: () throws -> Void, guarded: () throws -> Void, _ effect: () throws -> Void) rethrows {
    try check()
    try guarded()
    try check()
    try effect()
}
