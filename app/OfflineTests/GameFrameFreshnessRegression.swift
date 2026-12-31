@main
enum GameFrameFreshnessRegression {
    typealias Lease = GameFrameFreshness<[UInt8]>
    static let frame: [UInt8] = [12, 34, 56, 255]

    struct FakeClock {
        var now: UInt64 = 1_000
        mutating func advance(_ ticks: UInt64) { now += ticks }
    }

    static func lease(_ clock: FakeClock) -> Lease { Lease(startedAt: clock.now, startupGrace: 200, lifetime: 50) }

    static func live(_ state: Lease.State, time: UInt64) -> Lease.Snapshot {
        guard case .live(let snapshot) = state else { preconditionFailure("expected a live frame") }
        precondition(snapshot.picture == frame && snapshot.displayTime == time)
        return snapshot
    }

    static func lost(_ state: Lease.State, _ expected: Lease.Loss) {
        guard case .lost(let reason) = state else { preconditionFailure("expected capture loss: \(expected)") }
        precondition(reason == expected)
    }

    static func startup() {
        var clock = FakeClock(), capture = lease(FakeClock())
        capture.receive(.idle, displayedAt: clock.now, at: clock.now)
        capture.receive(.unavailable(.invalid), displayedAt: nil, at: clock.now)
        capture.receive(.picture(frame), displayedAt: clock.now - 50, at: clock.now)
        capture.receive(.picture(frame), displayedAt: nil, at: clock.now)
        capture.receive(.picture(frame), displayedAt: clock.now + 1, at: clock.now)
        clock.advance(199)
        guard case .waiting = capture.state(at: clock.now) else { preconditionFailure("startup granted effects without a viable frame") }
        var successful = capture
        successful.receive(.picture(frame), displayedAt: clock.now, at: clock.now)
        _ = live(successful.state(at: clock.now), time: clock.now)
        clock.advance(1)
        lost(capture.state(at: clock.now), .noInitialFrame)
        capture.receive(.picture(frame), displayedAt: clock.now, at: clock.now)
        lost(capture.state(at: clock.now), .noInitialFrame)
    }

    static func stillnessAndStall() {
        var clock = FakeClock(), capture = lease(FakeClock())
        capture.receive(.picture(frame), displayedAt: clock.now, at: clock.now)
        for delivery: Lease.Delivery in [.picture(frame), .idle, .idle, .picture(frame), .idle, .idle] {
            clock.advance(40)  // identical pixels, but the delivery clock advances past startup grace
            capture.receive(delivery, displayedAt: clock.now, at: clock.now)
            _ = live(capture.state(at: clock.now), time: clock.now)
        }
        let last = clock.now
        clock.advance(49)
        capture.receive(.idle, displayedAt: last, at: clock.now)
        capture.receive(.picture(frame), displayedAt: last - 1, at: clock.now)
        _ = live(capture.state(at: clock.now), time: last)
        clock.advance(1)
        // Neither a delayed sample nor a fresh callback can hide an already expired lease.
        capture.receive(.picture(frame), displayedAt: last + 1, at: clock.now)
        capture.receive(.picture(frame), displayedAt: clock.now, at: clock.now)
        lost(capture.state(at: clock.now), .stalled)
    }

    static func delayedFirstDelivery() {
        var clock = FakeClock(), capture = lease(FakeClock())
        let displayed = clock.now
        clock.advance(49)
        capture.receive(.picture(frame), displayedAt: displayed, at: clock.now)
        _ = live(capture.state(at: clock.now), time: displayed)
        clock.advance(1)
        lost(capture.state(at: clock.now), .stalled)
    }

    static func unavailable() {
        let clock = FakeClock()
        for reason: Lease.Loss in [.blank, .suspended, .invalid, .stopped] {
            var capture = lease(clock)
            capture.receive(.picture(frame), displayedAt: clock.now, at: clock.now)
            capture.receive(.unavailable(reason), displayedAt: nil, at: clock.now)
            capture.receive(.picture(frame), displayedAt: clock.now + 1, at: clock.now + 1)
            lost(capture.state(at: clock.now + 1), reason)
        }
        var capture = lease(clock)
        capture.receive(.unavailable(.stopped), displayedAt: nil, at: clock.now)
        lost(capture.state(at: clock.now), .stopped)
        capture = lease(clock)
        capture.receive(.picture(frame), displayedAt: clock.now, at: clock.now)
        capture.receive(.idle, displayedAt: nil, at: clock.now)
        lost(capture.state(at: clock.now), .invalid)
    }

    static func effectBoundary() throws {
        enum Cancelled: Error { case stop }
        var clock = FakeClock(), capture = lease(FakeClock()), halted = false, posts: [String] = []
        capture.receive(.picture(frame), displayedAt: clock.now, at: clock.now)
        let decision = live(capture.state(at: clock.now), time: clock.now)
        func check() throws {
            if halted { throw Cancelled.stop }
            if case .lost(let reason) = capture.state(at: clock.now, decision: decision) { throw reason }
        }
        try withGameEffectChecks(check, guarded: {}) { posts.append("down") }
        do {
            try withGameEffectChecks(check, guarded: {
                clock.advance(40)
                capture.receive(.picture(frame), displayedAt: clock.now, at: clock.now)
                clock.advance(10)
            }) { posts.append("late click") }
            preconditionFailure("fresh delivery laundered a stale decision")
        } catch Lease.Loss.oldDecision {}
        precondition(posts == ["down"])

        let current = live(capture.state(at: clock.now), time: clock.now - 10)
        func checkCurrent() throws {
            if halted { throw Cancelled.stop }
            if case .lost(let reason) = capture.state(at: clock.now, decision: current) { throw reason }
        }
        do {
            try withGameEffectChecks(checkCurrent, guarded: { halted = true }) { posts.append("cancelled down") }
            preconditionFailure("stop during the guard was ignored")
        } catch Cancelled.stop {}
        do {
            try withGameEffectChecks(checkCurrent, guarded: { preconditionFailure("guard called after stop") }) { posts.append("extra down") }
            preconditionFailure("stop before the guard was ignored")
        } catch Cancelled.stop {}
        precondition(posts == ["down"])
    }

    static func main() throws {
        startup()
        stillnessAndStall()
        delayedFirstDelivery()
        unavailable()
        try effectBoundary()
        print("Game frame freshness regression passed")
    }
}
