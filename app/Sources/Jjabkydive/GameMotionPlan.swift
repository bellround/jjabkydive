/// Opt-in relative motion for one hold. No clock reads, event construction or posting.
struct GameMotionPlan: Sendable {
    static let deltaRange = -1000...1000
    static let durationRange = 1...2000 // milliseconds
    private static let cadenceHz = 60
    static let minimumSpacingNanoseconds: UInt64 = (1_000_000_000 + UInt64(cadenceHz) - 1) / UInt64(cadenceHz)

    struct Tick: Equatable, Sendable {
        let offsetNanoseconds: UInt64
        let dx, dy: Int
    }

    let durationNanoseconds: UInt64
    let ticks: [Tick]

    /// Takes the same bounded values as GameInput, including zero motion for a keys/button-only hold.
    init(dx: Int, dy: Int, milliseconds: Int) {
        precondition(Self.deltaRange.contains(dx) && Self.deltaRange.contains(dy) && Self.durationRange.contains(milliseconds))
        durationNanoseconds = UInt64(milliseconds) * 1_000_000
        // Budget whole cadence slots, but let a short hold move once at its start.
        let slots = max(1, milliseconds * Self.cadenceHz / 1000)
        // Spread small totals across the hold without emitting empty ticks. The
        // larger axis contributes at least one unit per tick; cumulative integer
        // differences preserve both signed totals exactly without drift.
        let count = min(slots, max(abs(dx), abs(dy)))
        ticks = (0..<count).map { index in
            Tick(offsetNanoseconds: UInt64(index * slots / count) * Self.minimumSpacingNanoseconds,
                 dx: (index + 1) * dx / count - index * dx / count,
                 dy: (index + 1) * dy / count - index * dy / count)
        }
    }

    func makeCursor() -> Cursor { Cursor(plan: self) }

    /// Use one cursor on a serial worker for the hold. Elapsed time is monotonic
    /// nanoseconds since the same start used for the independent hold deadline.
    struct Cursor {
        private let plan: GameMotionPlan
        private var nextIndex = 0
        private var notBefore: UInt64 = 0

        fileprivate init(plan: GameMotionPlan) { self.plan = plan }

        /// Preview the tick whose endpoint the caller will validate. After a
        /// blocking guard, pass this tick to `takeDue(..., matching:)`.
        func dueTick(elapsedNanoseconds: UInt64) -> Tick? {
            var preview = self
            return preview.takeDue(elapsedNanoseconds: elapsedNanoseconds)
        }

        /// Take at most one tick, using a fresh timestamp at the guarded send
        /// boundary. Missed slots are dropped, not replayed or merged. Enforcing
        /// spacing from the actual take time also prevents two adjacent slots
        /// from firing back-to-back after a delayed check. A taken tick is never
        /// retried; only the full plan is guaranteed to sum to the requested total.
        /// With a preview, a different due tick stays pending for its own guard.
        mutating func takeDue(elapsedNanoseconds elapsed: UInt64, matching expected: Tick? = nil) -> Tick? {
            guard elapsed < plan.durationNanoseconds else {
                nextIndex = plan.ticks.count
                return nil
            }
            guard elapsed >= notBefore else { return nil }
            while nextIndex < plan.ticks.count {
                let tick = plan.ticks[nextIndex]
                guard elapsed >= tick.offsetNanoseconds else { return nil }
                guard elapsed - tick.offsetNanoseconds < GameMotionPlan.minimumSpacingNanoseconds else {
                    nextIndex += 1
                    continue
                }
                if let expected, tick != expected { return nil }
                nextIndex += 1
                notBefore = elapsed + GameMotionPlan.minimumSpacingNanoseconds
                return tick
            }
            return nil
        }
    }
}
