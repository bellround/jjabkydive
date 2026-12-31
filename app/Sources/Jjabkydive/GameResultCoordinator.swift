import Foundation

/// Routes one already-produced GAME tool result. It never executes or reverses
/// input. All methods and callbacks run on main; retain until completion.
/// A logical result must not be retried using another instance.
final class GameResultCoordinator {
    typealias Binding = GuardedResultCoordinator.Binding
    typealias Exposure = GuardedResultCoordinator.Exposure
    typealias Publisher = GuardedResultCoordinator.Publisher
    typealias Scheduler = GuardedResultCoordinator.Scheduler

    enum Call { case gameInput, otherSupported, unsupported }
    /// Describes input effects separately from bytes sent to the result stream.
    /// `attempted` does not assert whether the game received or applied input.
    enum InputEffect: Equatable { case notAttempted, attempted, unknown }
    enum Reason: Equatable { case published, rejected, failed, timedOut, cancelled, retired, unsupported }
    struct Outcome: Equatable {
        let reason: Reason
        let exposure: Exposure
        let inputEffect: InputEffect
    }

    private let binding: Binding
    private let call: Call
    private let inputEffect: InputEffect
    private let retire: (UInt64) -> Void
    private let completion: (Outcome) -> Void
    private var guarded: GuardedResultCoordinator?
    private var started = false
    private var finished = false

    init(binding: Binding, call: Call, inputEffect: InputEffect,
         authority: ResultAuthority, now: @escaping () -> UInt64,
         later: @escaping Scheduler, validate: @escaping (Binding) -> Bool,
         publish: @escaping Publisher, retire: @escaping (UInt64) -> Void,
         completion: @escaping (Outcome) -> Void) {
        self.binding = binding
        self.call = call
        self.inputEffect = inputEffect
        self.retire = retire
        self.completion = completion
        guarded = GuardedResultCoordinator(binding: binding, authority: authority,
            now: now, later: later, validate: validate, publish: publish,
            retire: retire, completion: { [weak self] outcome in
                self?.complete(outcome)
            })
    }

    @discardableResult func start(timeout: UInt64) -> Bool {
        precondition(Thread.isMainThread)
        guard !started, !finished else { return false }
        started = true
        if case .unsupported = call {
            // No result is sent for an unrecognized call. Retire this exact
            // generation so the peer cannot remain waiting on the stream.
            finished = true
            guarded = nil
            retire(binding.generation)
            completion(Outcome(reason: .unsupported, exposure: .none, inputEffect: inputEffect))
            return false
        }
        return guarded!.start(timeout: timeout)
    }

    func cancel() {
        precondition(Thread.isMainThread)
        guard !finished else { return }
        guarded?.cancel()
    }

    func generationRetired(_ generation: UInt64) {
        precondition(Thread.isMainThread)
        guard !finished else { return }
        guarded?.generationRetired(generation)
    }

    private func complete(_ result: GuardedResultCoordinator.Outcome) {
        precondition(Thread.isMainThread)
        guard !finished else { return }
        finished = true
        let reason: Reason
        switch result.reason {
        case .published: reason = .published
        case .rejected: reason = .rejected
        case .failed: reason = .failed
        case .timedOut: reason = .timedOut
        case .cancelled: reason = .cancelled
        case .retired: reason = .retired
        }
        completion(Outcome(reason: reason, exposure: result.exposure, inputEffect: inputEffect))
    }
}
