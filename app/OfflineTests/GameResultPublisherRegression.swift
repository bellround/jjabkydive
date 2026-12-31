import Foundation

@main enum GameResultPublisherRegression {
    final class Harness: @unchecked Sendable {
        var work: [(UInt64, @Sendable () -> Void)] = []
        var deliveries: [@Sendable () -> Void] = []
        var checks: [@Sendable () -> Void] = []
        var attempts = 0
        var mode = 0 // zero = EAGAIN, one = full, two = partial
        var epoch = 3
        var live = true
        var effects = 0
        var schedule: ChildFrameWriter.Schedule {
            .init(now: { 0 }, work: { self.work.append(($0, $1)) },
                  deliver: { self.deliveries.append($0) }, validate: { _, run in self.checks.append(run) })
        }
        func step() {
            let index = work.firstIndex { $0.0 == 0 || $0.0 == 10_000_000 }!
            work.remove(at: index).1()
            if !checks.isEmpty { checks.removeFirst()() }
        }
        func drain() {
            while !deliveries.isEmpty { deliveries.removeFirst()() }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.005))
        }
    }
    static func main() throws {
        let binding = GuardedResultCoordinator.Binding(task: 1, generation: 2, revision: 4, pid: 5, uiEpoch: 6, targetEpoch: 3)
        func authority() -> ResultAuthority { .init(binding: .init(task: 1, job: UUID(), uiEpoch: 6, generation: 2)) }
        func make(_ h: Harness, _ writer: ChildFrameWriter, _ text: String = "x") -> GameResultPublisher {
            .init(message: ["type": "result", "task": 1, "id": 7, "value": text], requestID: 7, validationQueue: DispatchQueue(label: "validation"),
                  live: { _ in h.live }, publishKey: { task, revision, epoch, pid, write in
                      guard task == 1, revision == 4, epoch == h.epoch, pid == 5 else { return false }
                      write(); return true
                  }, enqueue: { message, generation, validation, until, completion in
                      guard generation == writer.generation, writer.isOpen else { throw ChildFrameWriter.Failure.closed }
                      return try writer.enqueue(ChildFrameWriter.line(message), until: until, validation: validation, completion: completion)
                  })
        }
        func writer(_ h: Harness) -> ChildFrameWriter {
            .init(generation: 2, sender: .init(pipeBuffer: 32, attempt: { _, range in
                h.attempts += 1
                if h.mode == 0 { return 0 }
                if h.mode == 2 { return min(2, range.count) }
                return range.count
            }, close: {}), schedule: h.schedule)
        }
        do {
            let h = Harness(), w = writer(h), a = authority(), p = make(h, w)
            var result: GuardedResultCoordinator.Exposure?
            let t = try p.publish(binding, a, 100, { result = $0 })
            h.step(); precondition(h.attempts == 1) // EAGAIN gets fresh validation
            a.invalidate(); h.step(); h.drain()
            precondition(result == GuardedResultCoordinator.Exposure.none && t.revoke() == .none && h.attempts == 1)
            do { _ = try p.publish(binding, a, 100, { _ in }); preconditionFailure() } catch {}
            precondition(h.effects == 0)
        }
        do {
            let h = Harness(), w = writer(h), a = authority(), p = make(h, w)
            h.mode = 1
            var result: GuardedResultCoordinator.Exposure?
            let t = try p.publish(binding, a, 100, { result = $0 })
            h.epoch = 4; h.step(); h.drain()
            h.epoch = 3 // A→B→A cannot revive rejected ticket
            precondition(result == GuardedResultCoordinator.Exposure.none && t.revoke() == .none && h.attempts == 0)
        }
        do {
            let h = Harness(), w = writer(h), a = authority(), p = make(h, w, String(repeating: "x", count: 100))
            h.mode = 2
            var result: GuardedResultCoordinator.Exposure?
            let t = try p.publish(binding, a, 100, { result = $0 })
            h.step(); h.live = false; h.step(); h.drain()
            precondition(result == .partial && t.revoke() == .partial && !w.isOpen)
        }
        do {
            let h = Harness(), w = writer(h), a = authority(), p = make(h, w)
            h.mode = 1
            var result: GuardedResultCoordinator.Exposure?
            let t = try p.publish(binding, a, 100, { result = $0 })
            while result == nil { h.step(); h.drain() }
            h.drain(); precondition(result == .full && t.revoke() == .full)
            w.close()
            let replacement = writer(h)
            do { _ = try make(h, w).publish(binding, authority(), 100, { _ in }); preconditionFailure() } catch {}
            precondition(replacement.isOpen && h.effects == 0)
        }
        do {
            let h = Harness(), w = writer(h)
            var enqueued = 0
            for message: [String: Any] in [
                ["type": "result", "task": 2, "id": 7],
                ["type": "result", "task": 1, "id": 8],
                ["type": "result", "task": true, "id": 7]
            ] {
                let p = GameResultPublisher(message: message, requestID: 7, validationQueue: .global(),
                    live: { _ in true }, publishKey: { _, _, _, _, write in write(); return true },
                    enqueue: { _, _, _, _, _ in enqueued += 1; throw ChildFrameWriter.Failure.closed })
                do { _ = try p.publish(binding, authority(), 100, { _ in }); preconditionFailure() }
                catch GameResultPublisher.Failure.invalidPayload {} 
            }
            precondition(enqueued == 0 && w.isOpen)
        }
        for offMain in [false, true] {
            let h = Harness(), w = writer(h), a = authority()
            h.mode = 1
            let p = GameResultPublisher(message: ["type": "result", "task": 1, "id": 7], requestID: 7,
                validationQueue: .global(), live: { _ in true },
                publishKey: { _, _, _, _, write in write(); return true },
                enqueue: { message, _, validation, until, callback in
                    let ticket = try w.enqueue(ChildFrameWriter.line(message), until: until, validation: validation)
                    while ticket.publication == nil { h.step() }
                    let result = ticket.publication!
                    if offMain {
                        let done = DispatchSemaphore(value: 0)
                        DispatchQueue.global().async { callback(result); done.signal() }
                        done.wait()
                    } else { callback(result) }
                    return ticket
                })
            var result: GuardedResultCoordinator.Exposure?
            let ticket = try p.publish(binding, a, 100) { value in
                precondition(Thread.isMainThread); result = value
            }
            precondition(result == nil)
            h.drain(); precondition(result == .full && ticket.revoke() == .full)
        }
        do {
            let h = Harness(), a = authority()
            let p = GameResultPublisher(message: ["type": "result", "task": 1, "id": 7], requestID: 7,
                validationQueue: .global(), live: { _ in true },
                publishKey: { _, _, _, _, write in write(); return true },
                enqueue: { _, _, _, _, callback in
                    callback(.failed(.closed)); throw ChildFrameWriter.Failure.closed
                })
            var called = false
            do { _ = try p.publish(binding, a, 100, { _ in called = true }); preconditionFailure() } catch {}
            h.drain(); precondition(!called && !a.isValid)
            do { _ = try p.publish(binding, a, 100, { _ in }); preconditionFailure() } catch {}
        }
        print("GameResultPublisherRegression passed")
    }
}
