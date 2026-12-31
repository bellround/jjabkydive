// Standalone: GamePlayback.swift, GameMotionPlan.swift and GameFrameFreshness.swift only.
import Foundation

@main enum GamePlaybackRegression {
    private enum Event: Equatable { case down(String), up(String, Int), motion(Int, Int) }
    private typealias Posts = GamePosts<String, Event>

    private final class Fixture: @unchecked Sendable {
        private let lock = NSLock()
        private var time: UInt64 = 1_000_000_000, events: [Event] = []
        private var permission = true, front = true
        private var lease = GameFrameFreshness<Int>(startedAt: 1_000_000_000, startupGrace: 2_000_000_000, lifetime: 500_000_000)

        private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }
        func now() -> UInt64 { locked { time } }
        func advance(_ ns: UInt64) { locked { time += ns } }
        func send(_ event: Event) { locked { events.append(event) } }
        var trace: [Event] { locked { events } }
        var allowed: Bool { locked { permission } }
        var isFront: Bool { locked { front } }
        func revoke() { locked { permission = false } }
        func leave() { locked { front = false } }
        func picture() { locked { lease.receive(.picture(1), displayedAt: time, at: time) } }
        func localLoss() -> String? {
            locked {
                if !permission { return "permission" }
                if case .lost = lease.state(at: time) { return "capture" }
                return nil
            }
        }
    }

    private static func simultaneous() throws {
        let f = Fixture(), posts = Posts(send: f.send)
        let plan = GameMotionPlan(dx: -21, dy: 12, milliseconds: 100)
        var run = GameMotionRun(plan, start: f.now(), now: f.now), x = 0
        try posts.post(owning: ("w", .up("w", 0)), make: { .down("w") })
        try posts.post(owning: ("right", .up("right", 0)), make: { .down("right") })
        var elapsed: UInt64 = 0
        for tick in plan.ticks {
            f.advance(tick.offsetNanoseconds - elapsed)
            elapsed = tick.offsetNanoseconds
            precondition(run.preview() == tick)
            x += tick.dx
            let posted = try run.post(tick, event: .motion(tick.dx, tick.dy), on: posts, update: { control, up in
                if control == "right" { up = .up(control, x) }
            })
            precondition(posted)
        }
        f.advance(plan.durationNanoseconds - elapsed)
        precondition(run.expired && run.preview() == nil)
        posts.finish()
        posts.release("w"); posts.release("right"); posts.finish("racing cleanup")
        precondition(f.trace == [.down("w"), .down("right")] + plan.ticks.map { .motion($0.dx, $0.dy) } + [.up("right", -21), .up("w", 0)])
        print("Simultaneous W + right button, 6 camera ticks totaling (-21, 12), then exactly two ups")
    }

    private static func actualBoundary() throws {
        let f = Fixture(), spacing = GameMotionPlan.minimumSpacingNanoseconds
        let plan = GameMotionPlan(dx: 30, dy: -18, milliseconds: 100)
        var delayAtAdmit: UInt64 = 3 * spacing
        let posts = Posts(send: f.send, admit: { effect in f.advance(delayAtAdmit); effect(); return true })
        var run = GameMotionRun(plan, start: f.now(), now: f.now)
        let old = run.preview()!
        let postedOld = try run.post(old, event: .motion(old.dx, old.dy), on: posts)
        precondition(!postedOld && f.trace.isEmpty)
        delayAtAdmit = 0
        let resumed = run.preview()!
        precondition(resumed == plan.ticks[3])
        let posted = try run.post(resumed, event: .motion(resumed.dx, resumed.dy), on: posts)
        precondition(posted && run.preview() == nil)
        f.advance(spacing)
        let finalAttempt = run.preview()!
        delayAtAdmit = run.deadline - f.now()
        let postedAtDeadline = try run.post(finalAttempt, event: .motion(finalAttempt.dx, finalAttempt.dy), on: posts)
        precondition(!postedAtDeadline && f.trace == [.motion(resumed.dx, resumed.dy)])

        let rejected = Posts(send: f.send, admit: { _ in false })
        precondition((try? rejected.post(owning: ("never", .up("never", 0)), make: { .down("never") })) == nil)
        rejected.release("never"); rejected.finish()
        precondition(f.trace == [.motion(resumed.dx, resumed.dy)])
        print("Skipped expired preview at actual sink fence, continued with its own tick, and posted nothing at deadline or on denied admission")
    }

    private static func blockedWorker() throws {
        for reason in ["capture", "permission", "foreground", "deadline"] {
            let f = Fixture(), posts = Posts(send: f.send)
            f.picture()
            try posts.post(owning: ("w", .up("w", 0)), make: { .down("w") })
            try posts.post(owning: ("left", .up("left", 0)), make: { .down("left") })
            let entered = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
            let done = DispatchSemaphore(value: 0), released = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                // The real worker makes its AX/Main queries before ownership.
                entered.signal(); precondition(resume.wait(timeout: .now() + 3) == .success)
                precondition((try? posts.post(owning: ("late", .up("late", 0)), make: { .down("late") })) == nil)
                posts.release("late"); posts.release("w"); posts.release("left"); posts.finish()
                done.signal()
            }
            precondition(entered.wait(timeout: .now() + 3) == .success)
            let watchdog = GameWatchdog(active: { posts.end == nil }, localLoss: {
                if reason == "deadline" && f.now() >= 1_500_000_000 { return "deadline" }
                return f.localLoss()
            }, frontLoss: { f.isFront ? nil : "foreground" }, stop: {
                posts.finish($0); released.signal()
            })
            switch reason {
            case "capture", "deadline": f.advance(500_000_000)
            case "permission": f.revoke()
            default: f.leave()
            }
            precondition(released.wait(timeout: .now() + 2) == .success)
            precondition(posts.end == reason)
            let trace: [Event] = [.down("w"), .down("left"), .up("left", 0), .up("w", 0)]
            precondition(f.trace == trace && done.wait(timeout: .now()) == .timedOut)
            resume.signal()
            precondition(done.wait(timeout: .now() + 2) == .success && f.trace == trace)
            watchdog.cancel()
        }
        print("Independent watchdog released during a blocked guard: capture stall, permission loss, foreground loss and deadline; no late down/up or duplicate cleanup")
    }

    private static func continuation() throws {
        let f = Fixture(), posts = Posts(send: f.send)
        f.picture()
        for _ in 0..<5 {
            try posts.post(owning: ("w", .up("w", 0)), ready: { f.localLoss() == nil }, make: { .down("w") })
            f.advance(400_000_000)
            f.picture()
            precondition(f.localLoss() == nil && posts.end == nil)
            posts.release("w")
        }
        posts.finish()
        precondition(f.trace == Array(repeating: [.down("w"), .up("w", 0)], count: 5).flatMap { $0 })
    }

    private static func blockedForegroundPoll() throws {
        let f = Fixture(), posts = Posts(send: f.send)
        let probing = DispatchSemaphore(value: 0), unblock = DispatchSemaphore(value: 0), released = DispatchSemaphore(value: 0)
        try posts.post(owning: ("w", .up("w", 0)), make: { .down("w") })
        let watchdog = GameWatchdog(active: { posts.end == nil }, localLoss: f.localLoss, frontLoss: {
            probing.signal(); precondition(unblock.wait(timeout: .now() + 3) == .success)
            return nil
        }, stop: { posts.finish($0); released.signal() })
        precondition(probing.wait(timeout: .now() + 2) == .success)
        f.revoke()
        precondition(released.wait(timeout: .now() + 2) == .success && f.trace == [.down("w"), .up("w", 0)])
        watchdog.cancel()
        unblock.signal()
    }

    private static func perDownWindow() throws {
        enum Lost: Error { case window }
        let f = Fixture(), posts = Posts(send: f.send)
        func post(_ key: String) throws {
            try posts.postValidated(owning: (key, .up(key, 0)), validate: {
                guard f.isFront else { throw Lost.window }
            }, make: { .down(key) })
        }
        try post("w")
        f.leave() // Foreground changes before the next down, not via watchdog.
        do { try post("right"); preconditionFailure("second down escaped the window check") }
        catch Lost.window { posts.finish("lost") }
        posts.finish(); posts.release("w"); posts.release("right")
        precondition(f.trace == [.down("w"), .up("w", 0)])
        let blocked = Posts(send: f.send), entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)
        try blocked.post(owning: ("a", .up("a", 0)), make: { .down("a") })
        DispatchQueue.global().async {
            precondition((try? blocked.postValidated(owning: ("b", .up("b", 0)), validate: {
                entered.signal(); precondition(release.wait(timeout: .now() + 2) == .success)
            }, make: { .down("b") })) == nil)
            done.signal()
        }
        precondition(entered.wait(timeout: .now() + 2) == .success)
        blocked.finish("stop while AX is blocked")
        precondition(f.trace == [.down("w"), .up("w", 0), .down("a"), .up("a", 0)])
        release.signal()
        precondition(done.wait(timeout: .now() + 2) == .success)
        precondition(f.trace == [.down("w"), .up("w", 0), .down("a"), .up("a", 0)])
        print("Per-down original-window validation: foreground flipped after W; no button down, exactly one W up")
    }

    private static func cursorRestore() throws {
        final class Cursor: @unchecked Sendable {
            private let lock = NSLock()
            private var whereNow = 20, movementStamp = 1, front = true, warps: [Int] = []
            func position() -> Int? { lock.lock(); defer { lock.unlock() }; return whereNow }
            func stamp() -> Int? { lock.lock(); defer { lock.unlock() }; return movementStamp }
            func foreground() -> Bool { lock.lock(); defer { lock.unlock() }; return front }
            func warp(_ point: Int) { lock.lock(); whereNow = point; warps.append(point); lock.unlock() }
            func moveAwayAndBack() { lock.lock(); movementStamp += 2; lock.unlock() }
            func leave() { lock.lock(); front = false; lock.unlock() }
            var log: [Int] { lock.lock(); defer { lock.unlock() }; return warps }
        }
        func restore(_ cursor: Cursor, _ player: Posts, foreground: (() -> Bool)? = nil) -> Bool {
            GameCursorRestore(original: 10, owned: 20, stamp: 1).restore(on: player,
                foreground: foreground ?? cursor.foreground, position: cursor.position,
                movement: cursor.stamp, warp: cursor.warp)
        }
        let cursor = Cursor(), player = Posts(send: { _ in })
        precondition(!restore(cursor, player) && cursor.log.isEmpty) // no atomic movement witness: fail closed
        let moved = Cursor(), movementPlayer = Posts(send: { _ in })
        moved.moveAwayAndBack() // final point matches, but real movement occurred
        precondition(!restore(moved, movementPlayer) && moved.log.isEmpty)
        let lost = Cursor(), lostPlayer = Posts(send: { _ in })
        lost.leave()
        precondition(!restore(lost, lostPlayer) && lost.log.isEmpty)

        for replacement in [false, true] {
            let blocked = Cursor(), old = Posts(send: { _ in })
            let entered = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                let restored = restore(blocked, old) {
                    entered.signal(); precondition(resume.wait(timeout: .now() + 3) == .success)
                    return blocked.foreground()
                }
                precondition(!restored)
                done.signal()
            }
            precondition(entered.wait(timeout: .now() + 2) == .success)
            old.finish() // Stop/replacement revokes this generation before guard returns.
            let next = Posts(send: { _ in })
            resume.signal()
            precondition(done.wait(timeout: .now() + 2) == .success)
            precondition(blocked.log.isEmpty)
            if replacement { precondition(!restore(blocked, next) && blocked.log.isEmpty) }
        }
        for blockedProbe in ["position", "movement"] {
            let cursor = Cursor(), f = Fixture(), owner = Posts(send: f.send)
            try owner.post(owning: ("w", .up("w", 0)), make: { .down("w") })
            let entered = DispatchSemaphore(value: 0), unblock = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                let result = GameCursorRestore(original: 10, owned: 20, stamp: 1).restore(on: owner,
                    foreground: cursor.foreground, position: {
                        if blockedProbe == "position" {
                            entered.signal(); precondition(unblock.wait(timeout: .now() + 3) == .success)
                        }
                        return cursor.position()
                    }, movement: {
                        if blockedProbe == "movement" {
                            entered.signal(); precondition(unblock.wait(timeout: .now() + 3) == .success)
                        }
                        return cursor.stamp()
                    }, warp: cursor.warp)
                precondition(!result)
                done.signal()
            }
            precondition(entered.wait(timeout: .now() + 2) == .success)
            owner.finish("stop")
            precondition(f.trace == [.down("w"), .up("w", 0)] && done.wait(timeout: .now()) == .timedOut)
            unblock.signal()
            precondition(done.wait(timeout: .now() + 2) == .success && cursor.log.isEmpty)
            owner.release("w"); owner.finish()
            precondition(f.trace == [.down("w"), .up("w", 0)])
        }
        print("Cursor restore fail-closed: blocked position and movement probes did not delay W-up; no later warp")
    }

    static func main() throws {
        try simultaneous()
        try actualBoundary()
        try blockedWorker()
        try blockedForegroundPoll()
        try continuation()
        try perDownWindow()
        try cursorRestore()
        print("Game playback regression passed (including blocked foreground poll and fresh-frame continuation)")
    }
}
