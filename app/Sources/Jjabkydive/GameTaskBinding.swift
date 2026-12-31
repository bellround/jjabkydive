import Foundation

/// A one-shot handoff, confined to the main thread. A stamp is advisory: its
/// owner must make `isCurrent` reject expired or invalidated stamps.
/// Capture and input values are independent; this establishes no identity link.
final class GameTaskBinding<Capture, Candidate: AnyObject, Stamp, TaskID: Equatable, Scope: Equatable> {
    struct Binding {
        let capture: Capture
        let candidate: Candidate
        let stamp: Stamp
        let task: TaskID
        let scope: Scope
    }

    typealias Current = (_ task: TaskID, _ scope: Scope, _ candidate: Candidate, _ stamp: Stamp) -> Bool
    typealias Validate = (_ candidate: Candidate, _ stamp: Stamp, _ completion: @escaping (Bool) -> Void) -> Void

    private enum Phase { case ready, validating, finished }
    private var phase: Phase = .ready
    private var pending: Binding?
    private let isCurrent: Current
    private let validate: Validate

    /// Construct only from a confirmation already granted for this task and scope.
    /// Each confirmation must be handed to at most one coordinator by the caller.
    init(capture: Capture, candidate: Candidate, stamp: Stamp, task: TaskID, scope: Scope,
         isCurrent: @escaping Current, validate: @escaping Validate) {
        pending = Binding(capture: capture, candidate: candidate, stamp: stamp, task: task, scope: scope)
        self.isCurrent = isCurrent
        self.validate = validate
    }

    /// Consumes the confirmation even on failure. The validator must invoke its
    /// callback on the main thread; late or duplicate callbacks are ignored.
    @discardableResult
    func consume(task: TaskID, scope: Scope, completion: @escaping (Binding?) -> Void) -> Bool {
        precondition(Thread.isMainThread)
        guard phase == .ready, let binding = pending else { return false }
        phase = .validating
        guard binding.task == task, binding.scope == scope,
              isCurrent(task, scope, binding.candidate, binding.stamp), phase == .validating else {
            phase = .finished
            pending = nil
            completion(nil)
            return true
        }
        validate(binding.candidate, binding.stamp) { [weak self] valid in
            precondition(Thread.isMainThread)
            guard let self, self.phase == .validating, let retained = self.pending else { return }
            guard valid, self.isCurrent(retained.task, retained.scope, retained.candidate, retained.stamp),
                  self.phase == .validating else {
                self.phase = .finished
                self.pending = nil
                completion(nil)
                return
            }
            self.phase = .finished
            self.pending = nil
            completion(retained)
        }
        return true
    }

    /// Terminal; does not call completion or reacquire a selection.
    func stop() {
        precondition(Thread.isMainThread)
        phase = .finished
        pending = nil
    }
}
