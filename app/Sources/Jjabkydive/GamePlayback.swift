import Foundation

/// Per invocation, not evidence that the OS accepted an event or a game acted.
/// A missing/untrusted result must be treated by callers as unknown, never replayed.
final class GameInputEffect: @unchecked Sendable {
    enum Status: String { case noPostAttempted = "no_post_attempted", postAttempted = "post_attempted", unknown }
    private let lock = NSLock()
    private var attempted = false
    var status: Status { lock.lock(); defer { lock.unlock() }; return attempted ? .postAttempted : .noPostAttempted }

    func attempt<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock(); attempted = true; lock.unlock()
        return try body()
    }
}

/// Own only effects that reached the event sink. The short lock serializes
/// cancellation, publication and release; no caller AX/Main guard runs here.
final class GamePosts<Control: Hashable, Event>: @unchecked Sendable {
    struct Closed: Error {}
    private let lock = NSLock()
    private let send: (Event) -> Void
    private let admit: (() -> Void) -> Bool
    private var releases: [(Control, Event)] = []
    private var ended: String?
    private var _postedCount = 0

    init(send: @escaping (Event) -> Void, admit: @escaping (() -> Void) -> Bool = { effect in effect(); return true }) {
        self.send = send
        self.admit = admit
    }

    var end: String? { lock.lock(); defer { lock.unlock() }; return ended }
    var postedCount: Int { lock.lock(); defer { lock.unlock() }; return _postedCount }

    /// Run slow target validation outside both the ownership and admission
    /// locks; cancellation can release prior downs while that check is stuck.
    @discardableResult func postValidated(owning release: (Control, Event), validate: () throws -> Void,
                                          ready: () -> Bool = { true }, make: () -> Event?) throws -> Bool {
        try validate()
        return try post(owning: release, ready: ready, make: make)
    }


    /// `ready`, `make` and `update` must be short and must not call back into
    /// the owner or admission fence. A nil event (late tick) is not a post.
    @discardableResult func post(owning release: (Control, Event)? = nil, ready: () -> Bool = { true },
                                make: () -> Event?, update: (Control, inout Event) -> Void = { _, _ in }) throws -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard ended == nil else { throw Closed() }
        if let (control, _) = release, releases.contains(where: { $0.0 == control }) { throw Closed() }
        var invalid = false, posted = false
        let allowed = admit {
            guard ready() else { invalid = true; return }
            guard let event = make() else { return }
            send(event)
            _postedCount += 1
            if let release { releases.append(release) }
            for i in releases.indices { update(releases[i].0, &releases[i].1) }
            posted = true
        }
        guard allowed, !invalid else {
            finishLocked("Game input permission expired.")
            throw Closed()
        }
        return posted
    }

    func release(_ control: Control) {
        lock.lock(); defer { lock.unlock() }
        if let index = releases.firstIndex(where: { $0.0 == control }) { send(releases.remove(at: index).1) }
    }

    func finish(_ reason: String = "") {
        lock.lock(); defer { lock.unlock() }
        finishLocked(reason)
    }

    private func finishLocked(_ reason: String) {
        guard ended == nil else { return }
        ended = reason
        while let (_, event) = releases.popLast() { send(event) }
    }
}

/// The current native cursor and HID queries may block and cannot be used as
/// an atomic ownership witness. Probe outside the ownership lock, then decline
/// restoration: a user move can occur between a probe and a warp. A future
/// nonblocking, revocable movement witness could safely admit restoration.
struct GameCursorRestore<Point: Equatable, Stamp: Equatable> {
    let original, owned: Point
    let stamp: Stamp

    @discardableResult func restore<Control, Event>(on player: GamePosts<Control, Event>,
        foreground: () -> Bool, position: () -> Point?, movement: () -> Stamp?, warp: (Point) -> Void) -> Bool {
        guard foreground() else { return false }
        guard position() == owned, movement() == stamp else { return false }
        // No safe locally readable movement witness exists at the effect
        // fence. Never warp based only on these stale-able samples.
        return false
    }
}

/// Separate lanes: even a stuck WindowServer query cannot stall the local
/// permission/frame watchdog. Neither lane calls AX, Main or the worker.
final class GameWatchdog: @unchecked Sendable {
    private let localTimer: DispatchSourceTimer
    private let frontTimer: DispatchSourceTimer

    init(active: @escaping () -> Bool, localLoss: @escaping () -> String?, frontLoss: @escaping () -> String?,
         stop: @escaping (String) -> Void) {
        func timer(_ label: String, every milliseconds: Int) -> DispatchSourceTimer {
            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: label, qos: .userInteractive))
            timer.schedule(deadline: .now(), repeating: .milliseconds(milliseconds), leeway: .milliseconds(1))
            return timer
        }
        localTimer = timer("game.permission", every: 5)
        frontTimer = timer("game.foreground", every: 16)
        func poll(_ loss: @escaping () -> String?) -> () -> Void {
            { [weak self] in
                guard let self else { return }
                if !active() { self.cancel(); return }
                if let reason = loss() { stop(reason); self.cancel() }
            }
        }
        localTimer.setEventHandler(handler: poll(localLoss))
        frontTimer.setEventHandler(handler: poll(frontLoss))
        localTimer.resume()
        frontTimer.resume()
    }

    func cancel() { localTimer.cancel(); frontTimer.cancel() }
    deinit { cancel() }
}

/// The clock used at preview is only a hint. `post` resamples inside the
/// actual ownership/admission fence, after the slow endpoint validation.
struct GameMotionRun {
    private let start: UInt64
    private let now: () -> UInt64
    private let plan: GameMotionPlan
    private var cursor: GameMotionPlan.Cursor

    init(_ plan: GameMotionPlan, start: UInt64, now: @escaping () -> UInt64) {
        self.plan = plan
        self.start = start
        self.now = now
        cursor = plan.makeCursor()
    }

    var deadline: UInt64 { start + plan.durationNanoseconds }
    var expired: Bool { now() >= deadline }
    func preview() -> GameMotionPlan.Tick? { cursor.dueTick(elapsedNanoseconds: now() - start) }

    mutating func post<Control, Event>(_ tick: GameMotionPlan.Tick, event: Event, on owner: GamePosts<Control, Event>,
                                        ready: () -> Bool = { true }, update: (Control, inout Event) -> Void = { _, _ in }) throws -> Bool {
        try owner.post(ready: ready, make: {
            cursor.takeDue(elapsedNanoseconds: now() - start, matching: tick) == nil ? nil : event
        }, update: update)
    }
}
