// Compile with -D GUARDED_LOOK_FIXTURE and all Sources/Jjabkydive/*.swift.
import Foundation

@main enum GuardedLookRegression {
    final class Fixture: @unchecked Sendable {
        let safety = Safety()
        var jobs: [() -> Void] = []
        var validators: [() -> Void] = []
        var callbacks: [() -> Void] = []
        var writes = 0
        let generation: UInt64 = 7
        lazy var writer = ChildFrameWriter(generation: generation, sender: .init(pipeBuffer: 4096, attempt: { [self] _, range in
            writes += 1
            return range.count
        }, close: {}), schedule: .init(now: { 0 }, work: { [self] delay, job in
            if delay == 0 { jobs.append(job) }
        }, deliver: { [self] in callbacks.append($0) }, validate: { [self] _, job in validators.append(job) }))

        func enqueue(expected: UInt64) throws -> ChildFrameWriter.Ticket {
            guard expected == writer.generation else { throw ChildFrameWriter.Failure.closed }
            let revision = safety.permission(1)!, epoch = safety.keyboardTargetEpoch, pid = safety.target!
            let validation = ChildFrameWriter.Validation(queue: DispatchQueue(label: "fixture"), live: { [self] in
                safety.permission(1) == revision && safety.target == pid && safety.keyboardTargetEpoch == epoch
            }, withPublicationFence: { [self] write in
                _ = safety.publishKey(task: 1, revision: revision, epoch: epoch, pid: pid, write)
            })
            return try writer.enqueue(ChildFrameWriter.line(["type": "result", "task": 1]), validation: validation)
        }

        func setup() { safety.prepare(); safety.target = 42; safety.begin(1) }
        func startValidation() { jobs.removeFirst()() }
        func validate() { validators.removeFirst()() }
    }

    static func main() throws {
        let retarget = Fixture(); retarget.setup()
        let first = try retarget.enqueue(expected: 7)
        retarget.startValidation()
        _ = retarget.safety.retarget(43, 1)
        retarget.validate()
        precondition(retarget.writes == 0 && first.publication == .failed(.validationRejected))

        let cancel = Fixture(); cancel.setup()
        let second = try cancel.enqueue(expected: 7)
        cancel.startValidation(); second.revoke(); cancel.validate()
        precondition(cancel.writes == 0 && second.publication == .failed(.revoked))

        let mismatch = Fixture(); mismatch.setup()
        do { _ = try mismatch.enqueue(expected: 8); preconditionFailure("generation mismatch") }
        catch ChildFrameWriter.Failure.closed { }
        precondition(mismatch.writes == 0)
        print("guarded look transport fixture passed")
    }
}
