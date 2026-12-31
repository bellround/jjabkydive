// Standalone: swiftc -swift-version 5 app/Sources/Jjabkydive/ChildTransport.swift app/OfflineTests/TransportRegression.swift -o <scratch>/transport
import Foundation
import Darwin

@main enum TransportRegression {
    private final class Clock {
        var now: UInt64 = 0
        var worker: [(UInt64, () -> Void)] = []
        var main: [() -> Void] = []
        var timers: [(UInt64, () -> Void)] = []
        var validators: [() -> Void] = []
        var schedule: ChildFrameWriter.Schedule {
            .init(now: { self.now }, work: { delay, job in self.worker.append((self.now + delay, job)) },
                  deliver: { self.main.append($0) }, validate: { _, job in self.validators.append(job) })
        }
        func later(_ delay: UInt64, _ job: @escaping () -> Void) {
            if delay == 0 { main.append(job) }
            else { timers.append((now + delay, job)) }
        }
        @discardableResult func step() -> Bool {
            guard let i = worker.firstIndex(where: { $0.0 <= now }) else { return false }
            worker.remove(at: i).1()
            return true
        }
        func write() { while step() {} }
        func validate() { validators.removeFirst()() }
        func callbacks() { while !main.isEmpty { main.removeFirst()() } }
        func expire() {
            while let i = timers.firstIndex(where: { $0.0 <= now }) { timers.remove(at: i).1() }
        }
    }

    private final class Guard: @unchecked Sendable { // fake scheduler drives all jobs on one test thread
        var isLive = true, isCurrent = true, checks = 0, fences = 0
        var duringCheck: () -> Void = {}
        var enteringFence: () -> Void = {}
        var validation: ChildFrameWriter.Validation {
            .init(queue: DispatchQueue(label: "fake-validation"), live: {
                self.checks += 1
                self.duringCheck()
                return self.isLive
            }, withPublicationFence: { write in
                self.fences += 1
                self.enteringFence()
                if self.isCurrent { write() }
            })
        }
    }

    private final class Wire {
        let clock = Clock()
        var bytes = Data(), calls: [Data] = [], closes = 0
        // An empty script writes all offered bytes; 0 is EAGAIN; negative is a broken pipe.
        var next: [Int] = []
        let generation: UInt64
        init(_ generation: UInt64 = 1) { self.generation = generation }
        lazy var writer = ChildFrameWriter(generation: generation, sender: .init(pipeBuffer: Int(PIPE_BUF), attempt: { [unowned self] data, range in
            precondition(closes == 0)
            let chunk = data.subdata(in: range)
            calls.append(chunk)
            let n = next.isEmpty ? chunk.count : next.removeFirst()
            guard n >= 0 else { throw ChildFrameWriter.Failure.io }
            bytes.append(chunk.prefix(n))
            return n
        }, close: { [unowned self] in closes += 1 }), schedule: clock.schedule)
        lazy var asks = ChildAskTransport(writer: writer, now: { [unowned self] in clock.now }, later: clock.later)

        var objects: [[String: Any]] {
            bytes.split(separator: 10).map { try! JSONSerialization.jsonObject(with: Data($0)) as! [String: Any] }
        }
        var kinds: [String] { objects.map { $0["type"] as! String } }
    }

    private static func ask(_ task: Int = 41, text: String = "a\nb 😀") -> [String: Any] {
        ["type": "ask", "task": task, "text": text, "screen": "fixture"]
    }
    private static func reply(_ type: String, _ request: ChildAskTransport.Request) -> [String: Any] {
        ["type": type, "version": 1, "task": request.task, "requestId": request.requestId]
    }

    private static func askTransactions() throws {
        for scenario in ["success", "cancel", "scope", "partial", "replace", "commit-scope"] {
            let wire = Wire(), replacement = Wire(2), guarder = Guard()
            var events: [ChildAskTransport.Event] = []
            let request = try wire.asks.submit(task: 41) { _, event in events.append(event) }
            wire.clock.write()
            precondition(Set(wire.objects[0].keys) == ["type", "version", "task", "requestId"])
            precondition(wire.asks.receive(reply("ask_ready", request), from: replacement.writer) && events.isEmpty)
            wire.asks.receive(reply("ask_ready", request), from: wire.writer)
            let content = ask(text: scenario == "partial" ? String(repeating: "x", count: 6000) : "fixture")
            let ticket = try request.publishPayload(content, validation: guarder.validation, until: 2_000_000_000)
            precondition((try? request.requestCommit(validation: guarder.validation, until: 2_000_000_000)) == nil)
            wire.clock.write()
            if scenario == "cancel" { request.revoke() }
            if scenario == "scope" { guarder.isCurrent = false }
            if scenario == "replace" { wire.asks.channelEnded() }
            wire.clock.validate(); wire.clock.write(); wire.clock.callbacks()
            if scenario == "partial" {
                precondition(request.disclosure == .partial && ticket.publication == nil)
                request.revoke(); wire.clock.write(); wire.clock.callbacks()
                precondition(!wire.writer.isOpen && wire.closes == 1 && wire.bytes.last != 10)
            } else if scenario == "success" || scenario == "commit-scope" {
                precondition(request.disclosure == .full && events == [.ready, .payloadPublished])
                precondition((wire.objects[1]["ask"] as? NSDictionary) == content as NSDictionary)
                try request.requestCommit(validation: guarder.validation, until: 2_000_000_000)
                wire.clock.write()
                if scenario == "commit-scope" { guarder.isLive = false }
                wire.clock.validate(); wire.clock.write(); wire.clock.callbacks(); wire.clock.write()
                if scenario == "success" {
                    precondition(wire.kinds == ["ask_prepare", "ask_payload", "ask_commit"])
                    wire.asks.receive(reply("ask_accepted", request), from: wire.writer)
                    precondition(events.last == .accepted)
                } else { precondition(wire.kinds == ["ask_prepare", "ask_payload", "ask_abort"]) }
            } else {
                precondition(request.disclosure == .none && !wire.kinds.contains("ask_payload"))
            }
            precondition(replacement.bytes.isEmpty)
        }
    }

    private static func queuedDeadlineAndCapacity() throws {
        let wire = Wire()
        let line = try ChildFrameWriter.line(["type": "result"])
        let tickets = try (0..<128).map { _ in try wire.writer.enqueue(line) }
        do {
            try wire.writer.enqueue(line)
            preconditionFailure("unbounded frame queue")
        } catch ChildFrameWriter.Failure.capacity {}
        wire.clock.now = ChildFrameWriter.writeBudget
        wire.clock.write(); wire.clock.callbacks()
        precondition(wire.calls.isEmpty && tickets.allSatisfy { $0.publication == .failed(.deadline) })
        let next = try wire.writer.enqueue(line)
        wire.clock.write()
        precondition(next.publication == .published(at: wire.clock.now) && wire.bytes == line)

        let absolute = Wire()
        let ticket = try absolute.writer.enqueue(line, until: 5)
        absolute.clock.now = 5
        absolute.clock.write()
        precondition(ticket.publication == .failed(.deadline) && absolute.calls.isEmpty)
    }

    private static func guardedFrames() throws {
        let large = try ChildFrameWriter.line(["type": "result", "text": String(repeating: "x", count: 100_000)])
        for failure in [ChildFrameWriter.Failure.revoked, .deadline, .io] {
            let wire = Wire(), replacement = Wire(2)
            var results: [ChildFrameWriter.Publication] = []
            let ticket = try wire.writer.enqueue(large) { results.append($0) }
            let waiting = try wire.writer.enqueue(ChildFrameWriter.line(["type": "stop"])) { results.append($0) }
            wire.next = [5000, 0]
            wire.clock.write()
            precondition(wire.bytes == large.prefix(5000) && wire.bytes.last != 10 && wire.closes == 0)
            switch failure {
            case .revoked: precondition(ticket.revoke() == .failed(.revoked) && !wire.writer.isOpen && wire.closes == 0)
            case .deadline: wire.clock.now = ChildFrameWriter.writeBudget
            default: wire.clock.now = 10_000_000; wire.next = [-1]
            }
            try replacement.writer.enqueue(ChildFrameWriter.line(["type": "result", "ok": true]))
            wire.clock.write(); replacement.clock.write(); wire.clock.callbacks()
            precondition(wire.closes == 1 && wire.bytes == large.prefix(5000) && replacement.kinds == ["result"])
            precondition(waiting.publication == .failed(.closed) && results == [.failed(failure), .failed(.closed)])
            precondition(ticket.revoke() == .failed(failure) && !wire.writer.close())
        }

        // Result success is full-byte publication; revoking after it cannot unsend it.
        let wire = Wire()
        var results: [ChildFrameWriter.Publication] = []
        let revoked = try wire.writer.enqueue(large) { results.append($0) }
        let published = try wire.writer.enqueue(large) { results.append($0) }
        revoked.revoke()
        wire.clock.write(); wire.clock.callbacks()
        precondition(published.revoke() == .published(at: 0) && wire.bytes == large && wire.calls.count > 1)
        precondition(results == [.failed(.revoked), .published(at: 0)] && wire.writer.isOpen)
        precondition((try? wire.writer.enqueue(large, atomic: true)) == nil)
        precondition((try? wire.writer.enqueue(Data("{}".utf8))) == nil)
        precondition((try? wire.writer.enqueue(Data("{}\n{}\n".utf8))) == nil)

    }

    private static func validatedResults() throws {
        let large = try ChildFrameWriter.line(["type": "result", "text": String(repeating: "x", count: 6000)])
        let small = try ChildFrameWriter.line(["type": "result", "text": "fixture"])
        for scenario in ["tail", "partial-timeout", "partial-revoke", "fence-deadline", "ok"] {
            let wire = Wire(), guarder = Guard()
            var results: [ChildFrameWriter.Publication] = []
            let ticket = try wire.writer.enqueue(large, validation: guarder.validation) { results.append($0) }
            wire.clock.write(); wire.clock.validate(); wire.clock.write()
            precondition(wire.bytes == large.dropLast(2) && ticket.publication == nil)
            let following = try wire.writer.enqueue(small)
            if scenario == "tail" { guarder.isLive = false }
            if scenario == "partial-timeout" { guarder.duringCheck = { wire.clock.now = ChildFrameWriter.writeBudget } }
            if scenario == "partial-revoke" { guarder.duringCheck = { precondition(ticket.revoke() == .failed(.revoked)) } }
            if scenario == "fence-deadline" { guarder.enteringFence = { wire.clock.now = ChildFrameWriter.writeBudget } }
            wire.clock.validate(); wire.clock.write(); wire.clock.callbacks()
            precondition(guarder.checks == 2)
            if scenario == "ok" {
                precondition(guarder.fences == 2 && wire.calls.count == 3 && wire.calls[1] == Data([125, 10]))
                precondition(results == [.published(at: 0)] && wire.bytes == large + small && wire.writer.isOpen)
                precondition(following.publication == .published(at: 0))
            } else {
                let reason: ChildFrameWriter.Failure = scenario == "tail" ? .validationRejected :
                    scenario == "partial-revoke" ? .revoked : .deadline
                precondition(guarder.fences == (scenario == "fence-deadline" ? 2 : 1))
                precondition(wire.calls.count == 1 && wire.bytes == large.dropLast(2))
                precondition(results == [.failed(reason)] && wire.closes == 1 && !wire.writer.isOpen)
                precondition(following.publication == .failed(.closed))
            }
        }

        // Simulate a live check returning only after a watchdog, explicit
        // revoke, or generation replacement. Those paths cannot wait for AX.
        for scenario in ["watchdog", "revoke", "replace"] {
            let wire = Wire(), replacement = Wire(2), guarder = Guard()
            var results: [ChildFrameWriter.Publication] = []
            let ticket = try wire.writer.enqueue(small, until: 70, validation: guarder.validation) { results.append($0) }
            let stop = try wire.writer.enqueue(ChildFrameWriter.line(["type": "stop"]), closeOnTimeout: true)
            wire.clock.write()
            guarder.duringCheck = {
                switch scenario {
                case "watchdog": wire.clock.now = 70
                case "revoke": precondition(ticket.revoke() == .failed(.revoked))
                default: wire.asks.channelEnded()
                }
                wire.clock.write(); wire.clock.callbacks()
                if scenario == "replace" {
                    precondition(wire.closes == 1 && stop.publication == .failed(.closed))
                    _ = try! replacement.writer.enqueue(small)
                    replacement.clock.write()
                } else {
                    precondition(stop.publication == .published(at: wire.clock.now) && wire.kinds == ["stop"])
                }
                let reason: ChildFrameWriter.Failure = scenario == "watchdog" ? .deadline : scenario == "revoke" ? .revoked : .closed
                precondition(results == [.failed(reason)])
            }
            wire.clock.validate(); wire.clock.write(); wire.clock.callbacks()
            precondition(results.count == 1 && guarder.fences == 0)
            if scenario == "replace" { precondition(wire.bytes.isEmpty && replacement.bytes == small) }
            guarder.duringCheck = {}
        }

        // A shorter deadline on a queued frame must also settle while a
        // different validation owns the head. It never starts its AX check.
        let wire = Wire(), head = Guard(), queued = Guard()
        let pending = try wire.writer.enqueue(small, validation: head.validation)
        let expired = try wire.writer.enqueue(small, until: 70, validation: queued.validation)
        wire.clock.write()
        head.duringCheck = {
            wire.clock.now = 70
            wire.clock.write()
            precondition(expired.publication == .failed(.deadline) && pending.publication == nil)
        }
        wire.clock.validate(); wire.clock.write()
        precondition(pending.publication == .published(at: 70) && queued.checks == 0 && wire.bytes == small)
        head.duringCheck = {}
    }

    private static func realPipe() throws {
        let pipe = Pipe(), clock = Clock()
        let writer = ChildFrameWriter(generation: 9, sender: try .pipe(pipe.fileHandleForWriting), schedule: clock.schedule)
        let first = try ChildFrameWriter.line(["type": "fixture"])
        let ticket = try writer.enqueue(first, atomic: true)
        clock.write()
        precondition(ticket.publication == .published(at: 0))
        let result = try ChildFrameWriter.line(["type": "result", "text": String(repeating: "x", count: 1_000_000)])
        let partial = try writer.enqueue(result)
        clock.write() // fill the pipe with no reader, until nonblocking EAGAIN
        precondition(partial.publication == nil && partial.revoke() == .failed(.revoked) && !writer.isOpen)
        clock.write() // physical close -> EOF on this pipe
        let observed = try pipe.fileHandleForReading.readToEnd()!
        precondition(observed.starts(with: first) && observed.count > first.count && observed.count < first.count + result.count)
        precondition(observed.filter { $0 == 10 }.count == 1)
        precondition((try? JSONSerialization.jsonObject(with: observed.dropFirst(first.count))) == nil)
    }

    static func main() throws {
        try askTransactions()
        try guardedFrames()
        try validatedResults()
        try queuedDeadlineAndCapacity()
        try realPipe()
        print("Offline transport checks passed")
    }
}
