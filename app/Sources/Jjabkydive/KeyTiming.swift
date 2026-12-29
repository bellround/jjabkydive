import Foundation
import CoreFoundation
import CoreGraphics

struct KeyPlan {
    struct Step {
        let combo: String
        let code: Int
        let flags: CGEventFlags
        let hold, wait: Int
    }

    let leading: Int
    let steps: [Step]
    let explicit: Int
    var timed: Bool { explicit > 0 }

    init(_ tool: String, _ args: [String: Any]) throws {
        let invalid = Failure("Invalid key timing plan.")
        let keys: [String]
        if tool == "press_key", let key = args["key"] as? String, args["keys"] == nil { keys = [key] }
        else if tool == "press_keys", let list = args["keys"] as? [String], args["key"] == nil { keys = list }
        else { throw invalid }
        guard keys.count <= 60 else { throw invalid }

        func integer(_ value: Any, in range: ClosedRange<Int>) throws -> Int {
            guard let number = value as? NSNumber, CFGetTypeID(number) == CFNumberGetTypeID(),
                  ["c", "s", "i", "l", "q", "C", "S", "I", "L", "Q"].contains(String(cString: number.objCType)),
                  let n = Int(number.stringValue), range.contains(n) else { throw invalid }
            return n
        }
        func parallel(_ name: String, _ max: Int) throws -> [Int] {
            guard let value = args[name] else { return Array(repeating: 0, count: keys.count) }
            guard let list = value as? [Any], list.count == keys.count else { throw invalid }
            return try list.map { try integer($0, in: 0...max) }
        }
        let leading = try args["leadingWaitMs"].map { try integer($0, in: 1...10_000) } ?? 0
        let holds = try parallel("holds", 3_000), waits = try parallel("waits", 10_000)
        let explicit = leading + holds.reduce(0, +) + waits.reduce(0, +)
        guard (!keys.isEmpty || leading > 0), explicit <= 10_000 else { throw invalid }
        self.leading = leading
        self.explicit = explicit
        let modifiers = ["ctrl", "alt", "shift", "cmd"]
        steps = try keys.enumerated().map { i, key in
            guard key.utf8.prefix(33).count <= 32 else { throw invalid }
            let parts = key.components(separatedBy: "+"), mods = parts.dropLast()
            guard key == key.lowercased(), !key.contains(where: \.isWhitespace),
                  Array(mods) == modifiers.filter({ mods.contains($0) }),
                  let name = parts.last, !["return", "backspace", "esc"].contains(name) else { throw invalid }
            let (code, flags) = try Actions.keyCode(key)
            return Step(combo: key, code: code, flags: flags, hold: holds[i], wait: waits[i])
        }
    }

    static func bound(_ tool: String, _ args: [String: Any]) -> KeyPlan? {
        guard let plan = try? Self(tool, args), !plan.timed, plan.steps.count == 1,
              ["enter", "cmd+enter", "ctrl+enter"].contains(plan.steps[0].combo) else { return nil }
        return plan
    }
}

/// A timed plan never borrows an already-held key or modifier. The up event
/// mirrors only this plan's down, including its modifier flags.
struct TimedKeyState {
    static let modifiers: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate, .maskShift]
    static func available(hidKey: Bool, combinedKey: Bool, hidFlags: CGEventFlags, combinedFlags: CGEventFlags) -> Bool {
        !hidKey && !combinedKey && hidFlags.isDisjoint(with: modifiers) && combinedFlags.isDisjoint(with: modifiers)
    }
}

/// A plan owns at most one posted down at a time. Timers and the worker use
/// the same lock, so a stop or expiry cannot race a later key publication.
final class TimedKeyOwnership: @unchecked Sendable {
    struct Scheduler {
        let arm: (_ maxHold: Int, _ poll: @escaping () -> Void, _ expire: @escaping () -> Void) -> () -> Void

        static let live = Self { maxHold, poll, expire in
            let queue = DispatchQueue(label: "timed-key-watchdog", qos: .userInteractive)
            let timer = DispatchSource.makeTimerSource(queue: queue)
            let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(maxHold) * 1_000_000
            timer.schedule(deadline: .now() + .milliseconds(5), repeating: .milliseconds(5), leeway: .milliseconds(1))
            timer.setEventHandler {
                if DispatchTime.now().uptimeNanoseconds >= deadline { expire() }
                else { poll() }
            }
            timer.resume()
            return { timer.cancel() }
        }
    }

    private let lock = NSLock()
    private let scheduler: Scheduler
    private let valid: () -> Bool // lock-safe, no AX or main-thread dispatch
    private let admit: (@escaping () -> Void) -> Bool
    private var held: (generation: Int, release: () -> Void, disarm: () -> Void)?
    private var generation = 0
    private var stopped = false

    init(scheduler: Scheduler = .live, valid: @escaping () -> Bool,
         admit: @escaping (@escaping () -> Void) -> Bool) {
        self.scheduler = scheduler
        self.valid = valid
        self.admit = admit
    }

    private func releaseLocked() {
        guard let current = held else { return }
        held = nil
        current.disarm()
        current.release()
    }

    func cancel() {
        lock.lock(); defer { lock.unlock() }
        stopped = true
        releaseLocked()
    }

    func check() throws {
        lock.lock(); defer { lock.unlock() }
        guard !stopped, valid() else {
            stopped = true
            releaseLocked()
            throw Failure("Timed key sequence interrupted.")
        }
    }

    func post(hold: Int, down: @escaping () -> Void, up: @escaping () -> Void) throws {
        lock.lock(); defer { lock.unlock() }
        guard !stopped, held == nil, valid() else {
            stopped = true
            releaseLocked()
            throw Failure("Timed key sequence interrupted.")
        }
        generation += 1
        let stamp = generation
        // Allow a small scheduling margin after the requested hold. Even a
        // blocked AX guard has an independent absolute release deadline.
        let disarm = scheduler.arm(max(100, hold + 100), { [weak self] in self?.poll(stamp) },
                                   { [weak self] in self?.expire(stamp) })
        guard admit({ self.held = (stamp, up, disarm); down() }) else {
            disarm()
            stopped = true
            throw Failure("Timed key sequence interrupted.")
        }
    }

    func release() {
        lock.lock(); defer { lock.unlock() }
        releaseLocked()
    }

    private func poll(_ stamp: Int) {
        lock.lock(); defer { lock.unlock() }
        guard held?.generation == stamp, !valid() else { return }
        stopped = true
        releaseLocked()
    }

    private func expire(_ stamp: Int) {
        lock.lock(); defer { lock.unlock() }
        guard held?.generation == stamp else { return }
        stopped = true
        releaseLocked()
    }
}

/// All sleep is sliced and measured against a monotonic clock. The plan's
/// explicit duration plus a fixed allowance for native checks/pacing bounds
/// admission of new effects, even after an unexpectedly long sleep/AX call.
struct KeyTiming {
    struct Clock {
        let now: () -> UInt64
        let sleep: (UInt64) -> Void
        static let live = Self(now: { DispatchTime.now().uptimeNanoseconds },
                               sleep: { Thread.sleep(forTimeInterval: Double($0) / 1_000_000_000) })
    }

    let clock: Clock
    private let start, limit: UInt64
    private var last: UInt64

    init(_ plan: KeyPlan, clock: Clock = .live) {
        self.clock = clock
        start = clock.now()
        last = start
        limit = UInt64(plan.explicit + 3_000) * 1_000_000
    }

    private mutating func elapsed() throws -> UInt64 {
        let now = clock.now()
        guard now >= last, now - start < limit else { throw Failure("Key timing ran over its limit. Stopped.") }
        last = now
        return now - start
    }

    mutating func checked(_ guardAction: () throws -> Void) throws {
        _ = try elapsed()
        try guardAction()
        _ = try elapsed()
    }

    mutating func wait(_ ms: Int, check: () throws -> Void) throws {
        let end = try elapsed() + UInt64(ms) * 1_000_000
        while true {
            try checked(check)
            let now = try elapsed()
            guard now < end else { return }
            clock.sleep(min(30_000_000, end - now))
            guard try elapsed() > now else { throw Failure("Key timing clock stalled. Stopped.") }
        }
    }

    mutating func keys(_ plan: KeyPlan, ownership: TimedKeyOwnership, check: () throws -> Void,
                       prepare: (KeyPlan.Step, Int) throws -> (down: () -> Void, up: () -> Void),
                       beforeDown: (KeyPlan.Step) throws -> Void = { _ in }) throws {
        defer { ownership.cancel() }
        func safe() throws { try ownership.check(); try check(); try ownership.check() }
        for (index, step) in plan.steps.enumerated() {
            if index > 0 { try wait(40, check: safe) }
            try checked(safe)
            let events = try prepare(step, index)
            try checked {
                try safe()
                try beforeDown(step)
            }
            do {
                try ownership.post(hold: step.hold, down: events.down, up: events.up)
                defer { ownership.release() }
                if step.hold > 0 { try wait(step.hold, check: safe) }
            }
            if step.wait > 0 { try wait(step.wait, check: safe) }
        }
        try ownership.check()
    }
}
