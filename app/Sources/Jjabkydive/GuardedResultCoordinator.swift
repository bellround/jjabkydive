import Foundation

/// One coordinator owns one immutable result attempt. All methods, scheduler
/// deliveries and publisher completions must run on the main thread. The
/// publisher must return promptly and never publish
/// after its ticket's synchronous revoke returns. It must perform live checks
/// off main and enforce authority -> Safety -> writer at every write fence,
/// using binding.targetEpoch for Safety, independently of binding.uiEpoch;
/// neither those checks nor callbacks may run under an authority/writer lock.
final class GuardedResultCoordinator {
    struct Binding: Equatable {
        let task: Int
        let generation: UInt64
        let revision: UInt64
        let pid: Int32
        let uiEpoch: Int
        let targetEpoch: Int
    }

    enum Exposure: Equatable { case none, partial, full, unknown }
    enum Reason: Equatable { case published, rejected, failed, timedOut, cancelled, retired }
    struct Outcome: Equatable {
        let reason: Reason
        let exposure: Exposure
    }
    /// Like ChildFrameWriter.Ticket.revoke: synchronously decides at the
    /// write fence and reports the final exposure, including a winning write.
    struct Ticket {
        let revoke: () -> Exposure
    }
    typealias Publisher = (Binding, ResultAuthority, UInt64, @escaping (Exposure) -> Void) throws -> Ticket
    typealias Scheduler = (UInt64, @escaping () -> Void) -> Void

    private let binding: Binding
    private let authority: ResultAuthority
    private let now: () -> UInt64
    private let later: Scheduler
    private let validate: (Binding) -> Bool
    private let publish: Publisher
    private let retire: (UInt64) -> Void
    private let completion: (Outcome) -> Void
    private var started = false
    private var finished = false
    private var ticket: Ticket?
    private var publishing = false
    private var pendingStop: Reason?
    private var pendingExposure: Exposure?
    private var deadline: UInt64 = 0

    /// `timeout` is nanoseconds, capped at one second. Instances are one-shot;
    /// callers must not construct another instance to replay the same result.
    static let maximumTimeout: UInt64 = 1_000_000_000
    init(binding: Binding, authority: ResultAuthority, now: @escaping () -> UInt64,
         later: @escaping Scheduler, validate: @escaping (Binding) -> Bool,
         publish: @escaping Publisher, retire: @escaping (UInt64) -> Void,
         completion: @escaping (Outcome) -> Void) {
        self.binding = binding
        self.authority = authority
        self.now = now
        self.later = later
        self.validate = validate
        self.publish = publish
        self.retire = retire
        self.completion = completion
    }

    @discardableResult func start(timeout: UInt64) -> Bool {
        precondition(Thread.isMainThread)
        guard !started, !finished else { return false }
        started = true
        let a = authority.binding
        guard timeout > 0, binding.task > 0, binding.pid > 0,
              a.task == binding.task, a.generation == binding.generation,
              a.uiEpoch == binding.uiEpoch, authority.isValid, validate(binding) else {
            finish(.rejected, .none); return false
        }
        let time = now(), budget = min(timeout, Self.maximumTimeout)
        guard time <= UInt64.max - budget else { finish(.rejected, .none); return false }
        deadline = time + budget
        publishing = true
        do {
            let returned = try publish(binding, authority, deadline) { [weak self] exposure in
                self?.published(exposure)
            }
            publishing = false
            ticket = returned
            if let reason = pendingStop {
                pendingStop = nil
                stop(reason)
            } else if let exposure = pendingExposure {
                pendingExposure = nil
                published(exposure)
            }
        } catch {
            publishing = false
            // A throwing publisher cannot prove that no bytes escaped.
            let reason = pendingStop ?? .failed
            pendingStop = nil
            finish(reason, .unknown)
            return false
        }
        if !finished { arm() }
        return true
    }

    func cancel() { stop(.cancelled) }

    /// A stale channel retirement must not affect a replacement generation.
    func generationRetired(_ generation: UInt64) {
        precondition(Thread.isMainThread)
        guard generation == binding.generation else { return }
        stop(.retired)
    }

    private func arm() {
        let time = now()
        later(deadline > time ? deadline - time : 0) { [weak self] in
            guard let self, !self.finished else { return }
            precondition(Thread.isMainThread)
            if self.now() < self.deadline { self.arm() }
            else { self.stop(.timedOut) }
        }
    }

    private func published(_ exposure: Exposure) {
        precondition(Thread.isMainThread)
        guard started, !finished else { return }
        if publishing {
            // No safety decision is final until the returned ticket is installed.
            if pendingStop == nil && pendingExposure == nil { pendingExposure = exposure }
            return
        }
        // Completion can be queued before expiry or invalidation and delivered
        // afterward. Revoke to obtain the actual decision at the write fence.
        if now() >= deadline { stop(.timedOut); return }
        if !authority.isValid || !validate(binding) { stop(.rejected); return }
        ticket = nil
        finish(exposure == .full ? .published : .failed, exposure)
    }

    private func stop(_ reason: Reason) {
        precondition(Thread.isMainThread)
        guard !finished else { return }
        if publishing {
            if pendingStop == nil { pendingStop = reason }
            pendingExposure = nil
            return
        }
        // Mark terminal before invoking external code, including reentrancy.
        finished = true
        let current = ticket
        ticket = nil
        let exposure = current?.revoke() ?? .none
        settle(reason, exposure)
    }

    private func finish(_ reason: Reason, _ exposure: Exposure) {
        guard !finished else { return }
        finished = true
        ticket = nil
        settle(reason, exposure)
    }

    private func settle(_ reason: Reason, _ exposure: Exposure) {
        // A failed/aborted exposed result cannot safely share its stream.
        if reason != .published && exposure != .none { retire(binding.generation) }
        completion(Outcome(reason: reason, exposure: exposure))
    }
}
