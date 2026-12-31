// Compile with ChildTransport.swift and the unchanged Safety declaration extracted
// from Actions.swift into a temporary Swift file prefixed with `import Foundation`.
// This exercises the real writer and Safety fence, not App's AX/live checks.
import Foundation
import Darwin

@main enum ResultFenceInterleavings {
    private final class Fixture: @unchecked Sendable {
        let safety = Safety()
        let task = 41, pid: pid_t = 123
        var revision = 0, epoch = 0
        var now: UInt64 = 0
        var jobs: [(UInt64, () -> Void)] = []
        var validations: [() -> Void] = []
        var callbacks: [() -> Void] = []
        var bytes = Data(), attempts = 0, closes = 0, checks = 0, fences = 0
        var script: [Int] = []
        var beforeFence: () -> Void = {}
        var duringLive: () -> Void = {}

        init() {
            safety.prepare(); safety.target = pid; safety.begin(task)
            revision = safety.permission(task)!
            epoch = safety.keyboardTargetEpoch
        }
        lazy var writer = ChildFrameWriter(generation: 1, sender: .init(pipeBuffer: Int(PIPE_BUF), attempt: { [unowned self] data, range in
            precondition(closes == 0)
            attempts += 1
            let n = script.isEmpty ? range.count : script.removeFirst()
            precondition(n >= 0 && n <= range.count)
            bytes.append(data.subdata(in: range).prefix(n))
            return n
        }, close: { [unowned self] in closes += 1 }), schedule: .init(now: { self.now }, work: { delay, job in
            self.jobs.append((self.now + delay, job))
        }, deliver: { self.callbacks.append($0) }, validate: { _, job in self.validations.append(job) }))

        var validation: ChildFrameWriter.Validation {
            .init(queue: DispatchQueue(label: "offline-validation"), live: {
                self.checks += 1; self.duringLive(); return true
            }, withPublicationFence: { write in
                self.fences += 1; self.beforeFence()
                _ = self.safety.publishKey(task: self.task, revision: self.revision, epoch: self.epoch, pid: self.pid, write)
            })
        }
        func retarget() {
            precondition(safety.retarget(456, task))
            precondition(safety.retarget(pid, task))
            precondition(safety.keyboardTargetEpoch != epoch && safety.permission(task) == revision)
        }
        func work() {
            while let i = jobs.firstIndex(where: { $0.0 <= now }) { jobs.remove(at: i).1() }
        }
        func validate() { precondition(!validations.isEmpty); validations.removeFirst()() }
        func deliver() { while !callbacks.isEmpty { callbacks.removeFirst()() } }
    }

    static func main() throws {
        let small = try ChildFrameWriter.line(["type": "result", "text": "offline"])
        let large = try ChildFrameWriter.line(["type": "result", "text": String(repeating: "x", count: 6000)])
        // Live validation succeeds, but A -> B -> A occurs before the real fence.
        do {
            let f = Fixture(); var results: [ChildFrameWriter.Publication] = []
            let t = try f.writer.enqueue(small, validation: f.validation) { results.append($0) }
            f.work(); f.beforeFence = { f.retarget() }; f.validate(); f.work(); f.deliver()
            precondition(t.publication == .failed(.validationRejected) && results == [.failed(.validationRejected)])
            precondition(f.bytes.isEmpty && f.attempts == 0 && f.fences == 1)
        }
        // EAGAIN is not publication; the retry must revalidate and refence.
        do {
            let f = Fixture(); f.script = [0]
            let t = try f.writer.enqueue(small, validation: f.validation)
            f.work(); f.validate(); precondition(f.attempts == 1 && f.bytes.isEmpty)
            f.retarget(); f.now = 10_000_000; f.work(); f.validate(); f.work()
            precondition(t.publication == .failed(.validationRejected) && f.attempts == 1 && f.bytes.isEmpty && f.checks == 2)
        }
        // A partial frame must close, without writing even a complete JSON tail.
        do {
            let f = Fixture(); let t = try f.writer.enqueue(large, validation: f.validation)
            f.work(); f.validate(); f.work()
            precondition(f.bytes == large.dropLast(2) && t.publication == nil)
            let prefix = f.bytes; f.retarget(); f.validate(); f.work(); f.deliver()
            precondition(t.publication == .failed(.validationRejected) && !f.writer.isOpen && f.closes == 1)
            precondition(f.bytes == prefix && !f.bytes.contains(10) && f.bytes.last != 125 && f.attempts == 1)
            precondition((try? f.writer.enqueue(small)) == nil)
        }
        // A completed write cannot be withdrawn by a later retarget.
        do {
            let f = Fixture(); let t = try f.writer.enqueue(small, validation: f.validation)
            f.work(); f.validate(); f.work(); f.retarget(); f.deliver()
            precondition(t.publication == .published(at: 0) && t.revoke() == .published(at: 0) && f.bytes == small)
        }
        // Model a stalled live check by driving the watchdog before it returns.
        do {
            let f = Fixture(); var results: [ChildFrameWriter.Publication] = []
            let t = try f.writer.enqueue(small, until: 70, validation: f.validation) { results.append($0) }
            f.work(); f.duringLive = { f.now = 70; f.work(); f.deliver() }
            f.validate(); f.work(); f.deliver()
            precondition(t.publication == .failed(.deadline) && results == [.failed(.deadline)])
            precondition(f.bytes.isEmpty && f.attempts == 0 && f.fences == 0)
        }
        print("Offline result fence interleavings passed (synthetic live validation; no native events or AX)")
    }
}
