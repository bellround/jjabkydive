// Compile with TaskUI.swift and ChildTransport.swift. No AppKit or child process.
import Foundation

@main enum AskLifecycleRegression {
    private typealias Ask = AskLifecycle<ChildAskTransport.Request>

    private final class Fixture {
        let target = Ask.Target(revision: 7, epoch: 2, pid: 123)
        let original = "  offline\n한글 😀  "
        var job = TaskUI(id: 41, focused: false)
        var worker: [() -> Void] = [], callbacks: [() -> Void] = [], checks: [() -> Void] = []
        var frames: [String] = [], live: Ask.Target?, recalled: [String] = []
        var failures = 0
        lazy var state = Ask(task: job.id, original: original, editorRevision: 3)
        lazy var writer = ChildFrameWriter(generation: 9, sender: .init(pipeBuffer: 512, attempt: { [unowned self] bytes, range in
            let record = try JSONSerialization.jsonObject(with: bytes.subdata(in: range)) as! [String: Any]
            frames.append(record["type"] as! String)
            return range.count
        }, close: {}), schedule: .init(now: { 0 }, work: { [unowned self] delay, run in
            if delay == 0 { worker.append(run) }
        }, deliver: { [unowned self] run in callbacks.append(run) }, validate: { [unowned self] _, run in checks.append(run) }))
        lazy var transport = ChildAskTransport(writer: writer, now: { 0 }, later: { [unowned self] delay, run in
            if delay == 0 { callbacks.append(run) }
        })

        func drain() {
            while !worker.isEmpty { worker.removeFirst()() }
            while !callbacks.isEmpty { callbacks.removeFirst()() }
        }

        func stage() throws -> ChildAskTransport.Request {
            live = target
            precondition(state.prepare(target))
            let request = try transport.submit(["type": "ask", "task": job.id, "text": original], task: job.id) { [unowned self] request, event in
                guard state.matches(request, task: job.id, generation: request.generation) else { return }
                switch event {
                case .ready: precondition(state.ready(request))
                case .accepted:
                    if state.accept(request, live: live, job: &job) { recalled.append(state.original) }
                case .failed: failures += 1 // fixtures explicitly settle and assert the revoke evidence
                }
            }
            precondition(!state.stage(request, task: job.id + 1, generation: 9, expected: 9))
            precondition(!state.stage(request, task: job.id, generation: 9, expected: 8))
            precondition(state.stage(request, task: request.task, generation: request.generation, expected: 9))
            drain()
            precondition(frames == ["ask_prepare"] && !job.sent && recalled.isEmpty)
            return request
        }

        func signal(_ type: String, _ request: ChildAskTransport.Request) {
            transport.receive(["type": type, "version": 1, "task": request.task, "requestId": request.requestId], from: writer)
        }

        func queueCommit(_ request: ChildAskTransport.Request) throws {
            signal("ask_ready", request)
            precondition(!state.commit(request, live: live, captureValid: false))
            precondition(!state.commit(request, live: .init(revision: 8, epoch: 2, pid: 123), captureValid: true))
            precondition(!state.commit(request, live: .init(revision: 7, epoch: 3, pid: 123), captureValid: true))
            precondition(!state.commit(request, live: .init(revision: 7, epoch: 2, pid: 321), captureValid: true))
            precondition(state.commit(request, live: live, captureValid: true))
            try request.requestCommit(validation: .init(queue: .global(), live: { true }, withPublicationFence: { [unowned self] write in
                if live == target { write() }
            }))
            drain() // writer asks the synthetic owner queue; nothing committed yet
            precondition(checks.count == 1 && !job.sent && recalled.isEmpty)
        }

        func retire(_ exact: ChildAskTransport.Request) -> Ask.Outcome {
            state.retire { request in
                precondition(request === exact && state.matches(request, task: job.id, generation: 9))
                return request.revoke(stopIfCommitted: true) == .committed
            }
        }
    }

    static func main() throws {
        precondition(TaskUI.askLocked && !TaskUI.allowsOutbound("ask") && !TaskUI.allowsOutbound("resume"))

        // The pre-transport states retire without manufacturing dispatch.
        do {
            let untouched = Ask(task: 1, original: "  preserved  ", editorRevision: 0)
            let outcome = untouched.retire { _ in fatalError("no request exists") }
            precondition(outcome == .unsent && untouched.restore(outcome, editorRevision: 0, hasDraft: false) == "  preserved  ")
            let preparing = Ask(task: 2, original: "pending", editorRevision: 4)
            precondition(preparing.prepare(.init(revision: 1, epoch: 2, pid: 3)))
            let stopped = preparing.retire { _ in fatalError("no request exists") }
            precondition(stopped == .unsent && preparing.restore(stopped, editorRevision: 5, hasDraft: false) == nil)
        }

        // EOF settles the exact staged request once. Delayed callbacks from
        // that child cannot mutate a retired request or its replacement.
        for committed in [false, true] {
            let f = Fixture(), request = try f.stage()
            if committed {
                try f.queueCommit(request)
                f.checks.removeFirst()()
                f.drain()
            }
            f.transport.channelEnded()
            precondition(f.failures == 1)
            let result = f.retire(request)
            precondition(result == (committed ? .acceptanceUnknown : .unsent))
            f.transport.channelEnded()
            f.signal("ask_accepted", request)
            f.drain()
            precondition(f.failures == 1 && !f.job.sent && f.recalled.isEmpty)
        }

        // Invalidation while waiting for the owner queue, or after an off-main
        // revision change wins the publication fence, proves no commit.
        for revokeFirst in [true, false] {
            let f = Fixture(), request = try f.stage()
            try f.queueCommit(request)
            if !revokeFirst {
                f.live = .init(revision: 7, epoch: 3, pid: f.target.pid)
                f.checks.removeFirst()()
                f.drain()
            }
            let outcome = f.retire(request)
            precondition(outcome == .unsent && f.state.restore(outcome, editorRevision: 3, hasDraft: false) == f.original)
            precondition(f.state.restore(outcome, editorRevision: 4, hasDraft: false) == nil)
            precondition(f.state.restore(outcome, editorRevision: 3, hasDraft: true) == nil)
            if revokeFirst { f.checks.removeFirst()() }
            f.drain()
            f.signal("ask_accepted", request)
            precondition(!f.frames.contains("ask_commit") && !f.job.sent && f.recalled.isEmpty)
        }

        for ackBeforeStop in [true, false] {
            let f = Fixture(), request = try f.stage()
            try f.queueCommit(request)
            f.checks.removeFirst()()
            f.drain()
            precondition(f.frames == ["ask_prepare", "ask_commit"] && !f.job.sent && f.recalled.isEmpty)
            if ackBeforeStop { f.signal("ask_accepted", request) }
            let stale = Fixture(), replacement = try stale.stage()
            precondition(!f.state.matches(replacement, task: f.job.id, generation: 9))
            let outcome = f.retire(request)
            precondition(outcome == (ackBeforeStop ? .accepted : .acceptanceUnknown))
            precondition(f.state.restore(outcome, editorRevision: 3, hasDraft: false) == nil)
            f.signal("ask_accepted", request) // duplicate or late same-child ACK cannot change UI
            f.drain()
            precondition(f.frames == ["ask_prepare", "ask_commit", "stop"])
            precondition(f.job.sent == ackBeforeStop && f.recalled == (ackBeforeStop ? [f.original] : []))
            precondition(stale.frames == ["ask_prepare"] && !stale.job.sent)
        }

        // A matching ACK after Safety invalidation cannot make sent or recall
        // true; synchronous revoke must still report a published commit.
        do {
            let f = Fixture(), request = try f.stage()
            try f.queueCommit(request)
            f.checks.removeFirst()()
            f.drain()
            f.live = nil
            f.signal("ask_accepted", request)
            precondition(!f.job.sent && f.recalled.isEmpty)
            let result = f.retire(request)
            precondition(result == .acceptanceUnknown && f.state.restore(result, editorRevision: 3, hasDraft: false) == nil)
            f.drain()
            precondition(f.frames == ["ask_prepare", "ask_commit", "stop"])
        }
        print("Offline ask lifecycle checks passed")
    }
}
