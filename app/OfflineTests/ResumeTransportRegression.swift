// swiftc -swift-version 5 -D RESUME_TRANSPORT_FIXTURE app/Sources/Jjabkydive/ChildTransport.swift app/Sources/Jjabkydive/Bridge.swift app/OfflineTests/ResumeTransportRegression.swift -o /tmp/resume-transport && /tmp/resume-transport
import Foundation
import Darwin

@main enum ResumeTransportRegression {
    final class Fixture: @unchecked Sendable {
        var now: UInt64 = 0
        var jobs: [(UInt64, () -> Void)] = []
        var validators: [() -> Void] = []
        var callbacks: [() -> Void] = []
        var bytes = Data()
        var live = true, current = true
        lazy var writer = ChildFrameWriter(generation: 7, sender: .init(pipeBuffer: Int(PIPE_BUF), attempt: { [unowned self] data, range in
            bytes.append(data.subdata(in: range)); return range.count
        }, close: {}), schedule: .init(now: { self.now }, work: { delay, job in
            self.jobs.append((self.now + delay, job))
        }, deliver: { self.callbacks.append($0) }, validate: { _, job in self.validators.append(job) }))
        var validation: ChildFrameWriter.Validation {
            .init(queue: DispatchQueue(label: "fixture"), live: { self.live }, withPublicationFence: { write in
                if self.current { write() }
            })
        }
        func work() { while let i = jobs.firstIndex(where: { $0.0 <= now }) { jobs.remove(at: i).1() } }
        func validate() { validators.removeFirst()() }
        func deliver() { while !callbacks.isEmpty { callbacks.removeFirst()() } }
        func publish(_ task: Int = 42, _ generation: UInt64 = 7, resumeID: String = "opaque-\"id\\1", until: UInt64 = 100,
                     completion: @escaping (ChildFrameWriter.Publication) -> Void = { _ in }) throws -> ChildFrameWriter.Ticket {
            try GuardedResumeTransport.publish(.init(task: task, generation: generation, resumeID: resumeID), writer: writer,
                                               validation: validation, until: until, completion: completion)
        }
    }

    static func main() throws {
        do {
            let f = Fixture(); var result: ChildFrameWriter.Publication?
            let ticket = try f.publish { result = $0 }
            f.work(); f.validate(); f.work(); f.deliver()
            let object = try JSONSerialization.jsonObject(with: f.bytes) as! [String: Any]
            precondition(Set(object.keys) == ["type", "task", "resume_id"] && object["type"] as? String == "resume" && object["task"] as? Int == 42 && object["resume_id"] as? String == "opaque-\"id\\1")
            precondition(ticket.publication == .published(at: 0) && result == ticket.publication)
        }
        do {
            let f = Fixture(); let ticket = try f.publish()
            f.work(); f.current = false; f.validate(); f.deliver()
            precondition(f.bytes.isEmpty && ticket.publication == .failed(.validationRejected))
        }
        do {
            let f = Fixture(); let ticket = try f.publish()
            f.work(); precondition(ticket.revoke() == .failed(.revoked)); f.validate(); f.work()
            precondition(f.bytes.isEmpty)
        }
        do {
            let f = Fixture()
            do { _ = try f.publish(42, 8); preconditionFailure() } catch ChildFrameWriter.Failure.closed {}
            do { _ = try f.publish(0); preconditionFailure() } catch ChildFrameWriter.Failure.invalidFrame {}
            f.writer.close()
            do { _ = try f.publish(); preconditionFailure() } catch ChildFrameWriter.Failure.closed {}
            precondition(f.bytes.isEmpty)
        }
        do {
            let f = Fixture(); let ticket = try f.publish(until: 10)
            f.work(); f.now = 10; f.work(); f.validate()
            precondition(f.bytes.isEmpty && ticket.publication == .failed(.deadline))
        }
        do {
            let f = Fixture()
            for id in ["", " ", "a b", "a\n", "\u{0}", "é", String(repeating: "a", count: 129)] {
                do { _ = try f.publish(resumeID: id); preconditionFailure("accepted malformed ID") }
                catch ChildFrameWriter.Failure.invalidFrame {}
            }
            precondition(f.bytes.isEmpty && f.jobs.isEmpty)
            let id = String(repeating: "z", count: 128)
            _ = try f.publish(resumeID: id)
            f.work(); f.validate(); f.work()
            let object = try JSONSerialization.jsonObject(with: f.bytes) as! [String: Any]
            precondition(object["resume_id"] as? String == id)
        }
        print("resume transport regression passed")
    }
}
