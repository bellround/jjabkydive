import Foundation

@main enum AuthorityLifecycleRegression {
    final class FakeWriter: @unchecked Sendable {
        var work: [(UInt64, () -> Void)] = [], callbacks: [() -> Void] = []
        var validations: [() -> Void] = []
        var attempts = 0
        var authority: ResultAuthority!
        lazy var writer = ChildFrameWriter(generation: 20, sender: .init(pipeBuffer: 4096, attempt: { [self] _, range in
            attempts += 1
            return range.count
        }, close: {}), schedule: .init(now: { 0 }, work: { [self] delay, action in
            work.append((delay, action))
        }, deliver: { [self] in callbacks.append($0) }, validate: { [self] _, action in validations.append(action) }))
        var validation: ChildFrameWriter.Validation {
            .init(queue: DispatchQueue(label: "fake"), live: { true }, withPublicationFence: { [self] write in
                _ = authority.withFence(write)
            })
        }
        func runWork() { while let i = work.firstIndex(where: { $0.0 == 0 }) { work.remove(at: i).1() } }
        func validate() { precondition(!validations.isEmpty); validations.removeFirst()() }
    }

    static func main() throws {
        let life = ResultAuthorityLifecycle()
        let first = life.accept(task: 1, uiEpoch: 4, generation: 10)
        precondition(first.isValid && first.binding.task == 1 && first.binding.uiEpoch == 4)
        life.invalidateCurrent() // pause, stop, draft, finish, termination or replacement
        precondition(!first.isValid)
        let second = life.accept(task: 2, uiEpoch: 0, generation: 11)
        precondition(second.binding.job != first.binding.job)
        life.retire(generation: 10) // delayed old close
        precondition(second.isValid && life.current === second)

        // A close-first internal failure rejects writes before deferred notification.
        var open = false, writes = 0
        precondition(!open && writes == 0 && second.isValid)
        life.retire(generation: 11)
        precondition(!second.isValid)

        // Write first, including a partial write: close is terminal; retirement
        // happens for notify:false just as it does for a notified exit.
        let third = life.accept(task: 3, uiEpoch: 2, generation: 12)
        open = true
        precondition(third.withFence { if open { writes += 1 } })
        var order: [String] = []
        ChannelRetirement.run(generation: 12, close: { open = false; order.append("close") }, retired: {
            order.append("retire"); life.retire(generation: $0)
        })
        precondition(order == ["close", "retire"] && !third.isValid && writes == 1)
        let successor = life.accept(task: 4, uiEpoch: 0, generation: 13)
        life.retire(generation: 12)
        precondition(successor.isValid && successor.binding.job != third.binding.job)

        // Simulate a writer fence held by a syscall under authority. Retirement
        // must not hold authority while waiting for that writer fence.
        let writer = NSLock(), entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0), closed = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            _ = successor.withFence {
                writer.lock(); entered.signal(); release.wait(); writer.unlock()
            }
            finished.signal()
        }
        precondition(entered.wait(timeout: .now() + 2) == .success)
        DispatchQueue.global().async {
            ChannelRetirement.run(generation: 13, close: { writer.lock(); writer.unlock() }, retired: { _ in closed.signal() })
        }
        release.signal()
        precondition(finished.wait(timeout: .now() + 2) == .success)
        precondition(closed.wait(timeout: .now() + 2) == .success)
        life.retire(generation: 13)
        precondition(!successor.isValid)

        // Real writer with synthetic scheduling: interrupt a partial frame,
        // then deliver its deferred close after a successor has been minted.
        let f = FakeWriter(), old = life.accept(task: 5, uiEpoch: 0, generation: 20)
        f.authority = old
        let frame = try ChildFrameWriter.line(["type": "result", "text": String(repeating: "x", count: 6000)])
        let ticket = try f.writer.enqueue(frame, validation: f.validation)
        f.runWork(); f.validate(); f.runWork()
        precondition(ticket.bytesWritten > 0 && ticket.publication == nil && f.attempts == 1)
        life.invalidateCurrent()
        _ = ticket.revoke()
        precondition(!f.writer.isOpen && !old.isValid)
        let latest = life.accept(task: 6, uiEpoch: 0, generation: 21)
        f.runWork()
        while !f.callbacks.isEmpty { f.callbacks.removeFirst()() }
        life.retire(generation: 20)
        precondition(latest.isValid && f.attempts == 1)
        print("authority lifecycle regression passed")
    }
}
