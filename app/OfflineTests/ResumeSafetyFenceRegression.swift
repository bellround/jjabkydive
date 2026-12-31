// Compile with the Safety declaration extracted unchanged from Actions.swift.
// No AppKit, AX, input, child process or external data is used.
import Foundation

@main enum ResumeSafetyFenceRegression {
    static func make() -> (Safety, Safety.ResumePermit) {
        let safety = Safety()
        safety.prepare()
        safety.target = 123
        safety.begin(7)
        precondition(safety.setPaused(true, task: 7))
        let permit = safety.reserveResume(task: 7, pid: 123, epoch: safety.keyboardTargetEpoch, scope: 9)!
        return (safety, permit)
    }

    static func publishing(_ safety: Safety, _ permit: Safety.ResumePermit) {
        precondition(safety.beginResume(permit))
        precondition(safety.beginResumePublication(permit))
    }

    static func main() {
        do {
            let (s, p) = make()
            var writes = 0
            precondition(!s.publishReservedResume(p, task: 8, scope: 9) { writes += 1 })
            precondition(!s.publishReservedResume(p, task: 7, scope: 10) { writes += 1 })
            precondition(s.publishReservedResume(p, task: 7, scope: 9) { writes += 1 })
            precondition(writes == 1 && s.isPaused(7) && s.permission(7) == nil)
            precondition(s.beginResume(p))
            precondition(!s.publishReservedResume(p, task: 7, scope: 9) { writes += 1 })
            precondition(s.beginResumePublication(p))
            precondition(!s.publishReservedResume(p, task: 7, scope: 9) { writes += 1 })
            precondition(writes == 1)
        }
        for kind in 0..<7 {
            let (s, p) = make()
            switch kind {
            case 0: s.cancelResume(p)
            case 1: precondition(s.setDraft(true, task: 7))
            case 2: s.block()
            case 3: s.target = 456
            case 4: s.intervened()
            case 5: s.menuOpen = true
            default: precondition(s.setPaused(true, task: 7))
            }
            precondition(!s.publishReservedResume(p, task: 7, scope: 9) { fatalError("invalid reserved write") })
        }
        do {
            let (s, old) = make()
            s.intervened()
            let fresh = s.reserveResume(task: 7, pid: 123, epoch: s.keyboardTargetEpoch, scope: 9)!
            precondition(!s.publishReservedResume(old, task: 7, scope: 9) { fatalError("stale reserved permit") })
            precondition(s.publishReservedResume(fresh, task: 7, scope: 9) {})
        }
        // Race a bounded fake writer against cancellation. Either may win,
        // but no write can occur after cancellation has returned.
        for _ in 0..<100 {
            let (s, p) = make()
            let gate = DispatchSemaphore(value: 0), finished = DispatchGroup()
            let sink = NSLock()
            var cancelled = false, writes = 0
            finished.enter()
            DispatchQueue.global().async {
                gate.wait()
                _ = s.publishReservedResume(p, task: 7, scope: 9) {
                    sink.lock(); precondition(!cancelled); writes += 1; sink.unlock()
                }
                finished.leave()
            }
            finished.enter()
            DispatchQueue.global().async {
                gate.wait()
                s.cancelResume(p)
                sink.lock(); cancelled = true; sink.unlock()
                finished.leave()
            }
            gate.signal(); gate.signal()
            precondition(finished.wait(timeout: .now() + 2) == .success)
            sink.lock(); let count = writes; sink.unlock()
            precondition(count <= 1 && s.isPaused(7) && s.permission(7) == nil)
            precondition(!s.publishReservedResume(p, task: 7, scope: 9) { fatalError("late reserved write") })
        }
        do {
            let (s, p) = make()
            var writes = 0
            precondition(!s.publishResume(p, task: 7, scope: 9) { writes += 1 })
            precondition(s.beginResume(p))
            precondition(!s.publishResume(p, task: 7, scope: 9) { writes += 1 })
            precondition(s.beginResumePublication(p))
            precondition(!s.publishResume(p, task: 8, scope: 9) { writes += 1 })
            precondition(!s.publishResume(p, task: 7, scope: 10) { writes += 1 })
            precondition(s.publishResume(p, task: 7, scope: 9) { writes += 1 })
            precondition(writes == 1 && s.isPaused(7) && s.permission(7) == nil)
            precondition(s.endResumePublication(p))
            precondition(!s.publishResume(p, task: 7, scope: 9) { writes += 1 })
            precondition(s.isPaused(7) && writes == 1)
        }
        for kind in 0..<5 {
            let (s, p) = make()
            publishing(s, p)
            switch kind {
            case 0: s.cancelResume(p)
            case 1: precondition(s.setDraft(true, task: 7))
            case 2: s.block()
            case 3: s.target = 456
            default: s.intervened() // revision expiry
            }
            precondition(!s.publishResume(p, task: 7, scope: 9) { fatalError("invalid write") })
        }
        do {
            let (s, old) = make()
            publishing(s, old)
            s.intervened()
            let fresh = s.reserveResume(task: 7, pid: 123, epoch: s.keyboardTargetEpoch, scope: 9)!
            publishing(s, fresh)
            precondition(!s.publishResume(old, task: 7, scope: 9) { fatalError("old permit") })
            precondition(s.publishResume(fresh, task: 7, scope: 9) {})
        }
        // A stalled synthetic AX probe is outside Safety: cancellation can
        // complete before the probe returns and its later fence is rejected.
        do {
            let (s, p) = make()
            publishing(s, p)
            let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
            let finished = DispatchSemaphore(value: 0), cancelled = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                entered.signal()
                release.wait()
                precondition(!s.publishResume(p, task: 7, scope: 9) { fatalError("cancelled probe") })
                finished.signal()
            }
            precondition(entered.wait(timeout: .now() + 2) == .success)
            DispatchQueue.global().async { s.cancelResume(p); cancelled.signal() }
            precondition(cancelled.wait(timeout: .now() + 2) == .success)
            release.signal()
            precondition(finished.wait(timeout: .now() + 2) == .success)
        }
        // Model the native -> writer ordering with a bounded fake sink. Once
        // the write starts, cancellation must serialize after its completion.
        do {
            let (s, p) = make()
            publishing(s, p)
            let sink = NSLock(), started = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)
            let cancelDone = DispatchSemaphore(value: 0)
            var bytes = 0
            DispatchQueue.global().async {
                precondition(s.publishResume(p, task: 7, scope: 9) {
                    sink.lock(); bytes += 1; sink.unlock()
                    started.signal()
                })
                done.signal()
            }
            precondition(started.wait(timeout: .now() + 2) == .success)
            DispatchQueue.global().async { s.cancelResume(p); cancelDone.signal() }
            precondition(done.wait(timeout: .now() + 2) == .success)
            precondition(cancelDone.wait(timeout: .now() + 2) == .success)
            sink.lock(); let count = bytes; sink.unlock()
            precondition(count == 1 && s.isPaused(7))
            precondition(!s.publishResume(p, task: 7, scope: 9) { fatalError("late write") })
        }
        print("Offline resume Safety fence checks passed")
    }
}
