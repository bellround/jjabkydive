// Standalone: compile with GameMotionPlan.swift only. No clock or desktop access.
@main enum GameMotionRegression {
    private struct FakeClock {
        let start: UInt64 = 8_000_000_000
        var now: UInt64 = 8_000_000_000
        var elapsed: UInt64 { now - start }

        mutating func advance(to elapsed: UInt64) {
            precondition(start + elapsed >= now)
            now = start + elapsed
        }
    }

    static func main() {
        planInvariants()
        sparseAndShortHolds()
        onTimeWorker()
        lateWorkerAndDeadline()
        print("Game motion regression passed")
    }

    static func planInvariants() {
        let totals = [(-1000, 1000), (1000, -1000), (-1000, -1000), (-173, 91), (17, -39), (0, -5), (2, -1), (0, 0)]
        let spacing = GameMotionPlan.minimumSpacingNanoseconds
        precondition(spacing == 16_666_667)
        for duration in 1...2000 {
            for (dx, dy) in totals {
                let plan = GameMotionPlan(dx: dx, dy: dy, milliseconds: duration)
                let ticks = plan.ticks
                let slots = max(1, duration * 60 / 1000)
                precondition(plan.durationNanoseconds == UInt64(duration) * 1_000_000)
                precondition(ticks.count == min(slots, max(abs(dx), abs(dy))))
                precondition(ticks.reduce(0) { $0 + $1.dx } == dx)
                precondition(ticks.reduce(0) { $0 + $1.dy } == dy)
                var previous: UInt64?
                for tick in ticks {
                    precondition(tick.dx != 0 || tick.dy != 0)
                    precondition((min(0, dx)...max(0, dx)).contains(tick.dx))
                    precondition((min(0, dy)...max(0, dy)).contains(tick.dy))
                    precondition(tick.offsetNanoseconds < plan.durationNanoseconds)
                    if let previous {
                        precondition(tick.offsetNanoseconds >= previous + spacing)
                    } else {
                        precondition(tick.offsetNanoseconds == 0)
                    }
                    previous = tick.offsetNanoseconds
                }
            }
        }
        let maxHold = GameMotionPlan(dx: 1000, dy: -1000, milliseconds: 2000)
        precondition(maxHold.ticks.count == 120)
        precondition(maxHold.ticks == GameMotionPlan(dx: 1000, dy: -1000, milliseconds: 2000).ticks)
        let odd = GameMotionPlan(dx: -7, dy: 3, milliseconds: 50)
        precondition(odd.ticks.map(\.dx) == [-2, -2, -3] && odd.ticks.map(\.dy) == [1, 1, 1])
    }

    static func sparseAndShortHolds() {
        let short = GameMotionPlan(dx: -1000, dy: 999, milliseconds: 1)
        precondition(short.ticks == [.init(offsetNanoseconds: 0, dx: -1000, dy: 999)])
        let unit = GameMotionPlan(dx: 0, dy: -1, milliseconds: 2000)
        precondition(unit.ticks == [.init(offsetNanoseconds: 0, dx: 0, dy: -1)])
        let sparse = GameMotionPlan(dx: -2, dy: 1, milliseconds: 2000)
        precondition(sparse.ticks == [.init(offsetNanoseconds: 0, dx: -1, dy: 0),
                                     .init(offsetNanoseconds: 60 * GameMotionPlan.minimumSpacingNanoseconds, dx: -1, dy: 1)])
        var idle = GameMotionPlan(dx: 0, dy: 0, milliseconds: 100).makeCursor()
        precondition(idle.takeDue(elapsedNanoseconds: 0) == nil)
    }

    static func onTimeWorker() {
        let plan = GameMotionPlan(dx: -173, dy: 91, milliseconds: 2000)
        var cursor = plan.makeCursor()
        var clock = FakeClock()
        for tick in plan.ticks {
            if tick.offsetNanoseconds > 0 {
                clock.advance(to: tick.offsetNanoseconds - 1)
                precondition(cursor.takeDue(elapsedNanoseconds: clock.elapsed) == nil)
            }
            clock.advance(to: tick.offsetNanoseconds)
            precondition(cursor.dueTick(elapsedNanoseconds: clock.elapsed) == tick)
            precondition(cursor.dueTick(elapsedNanoseconds: clock.elapsed) == tick) // nonconsuming
            precondition(cursor.takeDue(elapsedNanoseconds: clock.elapsed, matching: tick) == tick)
            precondition(cursor.takeDue(elapsedNanoseconds: clock.elapsed) == nil)
        }
    }

    static func lateWorkerAndDeadline() {
        let plan = GameMotionPlan(dx: -39, dy: 17, milliseconds: 100)
        let spacing = GameMotionPlan.minimumSpacingNanoseconds
        var cursor = plan.makeCursor()
        var clock = FakeClock()
        let preview = plan.ticks[0]
        precondition(cursor.dueTick(elapsedNanoseconds: clock.elapsed) == preview)

        clock.advance(to: 4 * spacing - 1) // Worker was blocked across three slots.
        precondition(cursor.takeDue(elapsedNanoseconds: clock.elapsed, matching: preview) == nil)
        let resumed = plan.ticks[3]
        precondition(cursor.dueTick(elapsedNanoseconds: clock.elapsed) == resumed)
        precondition(cursor.takeDue(elapsedNanoseconds: clock.elapsed, matching: resumed) == resumed)
        precondition(cursor.takeDue(elapsedNanoseconds: clock.elapsed) == nil)
        clock.advance(to: 4 * spacing)
        precondition(cursor.takeDue(elapsedNanoseconds: clock.elapsed) == nil) // No adjacent-slot burst.
        clock.advance(to: 5 * spacing - 1)
        precondition(cursor.takeDue(elapsedNanoseconds: clock.elapsed) == plan.ticks[4])

        clock.advance(to: plan.durationNanoseconds - 1)
        precondition(cursor.dueTick(elapsedNanoseconds: clock.elapsed) == nil) // Pacing outlasts the hold.
        var deadlineCursor = plan.makeCursor()
        precondition(deadlineCursor.dueTick(elapsedNanoseconds: clock.elapsed) == plan.ticks[5])
        clock.advance(to: plan.durationNanoseconds)
        precondition(deadlineCursor.takeDue(elapsedNanoseconds: clock.elapsed, matching: plan.ticks[5]) == nil)
        clock.advance(to: plan.durationNanoseconds + 1)
        precondition(deadlineCursor.takeDue(elapsedNanoseconds: clock.elapsed) == nil)

        let short = GameMotionPlan(dx: 1, dy: 0, milliseconds: 1)
        var before = short.makeCursor(), at = short.makeCursor()
        precondition(before.takeDue(elapsedNanoseconds: short.durationNanoseconds - 1) == short.ticks[0])
        precondition(at.takeDue(elapsedNanoseconds: short.durationNanoseconds) == nil)

        let sparse = GameMotionPlan(dx: -2, dy: 1, milliseconds: 2000)
        var sparseCursor = sparse.makeCursor()
        precondition(sparseCursor.takeDue(elapsedNanoseconds: spacing) == nil) // The old tick does not survive a sparse gap.
        precondition(sparseCursor.takeDue(elapsedNanoseconds: sparse.ticks[1].offsetNanoseconds) == sparse.ticks[1])
    }
}
