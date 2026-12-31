import Foundation

@main
enum GameTaskBindingRegression {
    final class Candidate { let pid: Int; init(_ pid: Int) { self.pid = pid } }
    typealias Coordinator = GameTaskBinding<String, Candidate, Int, String, String>

    final class Fake {
        let original = Candidate(42)
        var current: Candidate
        var task = "task"
        var scope = "scope"
        var stamp = 1
        var alive = true
        var callback: ((Bool) -> Void)?
        var validations = 0
        init() { current = original }
        func make() -> Coordinator {
            Coordinator(capture: "capture", candidate: original, stamp: 1, task: "task", scope: "scope", isCurrent: { [self] task, scope, candidate, stamp in
                alive && self.task == task && self.scope == scope && current === candidate && self.stamp == stamp
            }, validate: { [self] candidate, stamp, callback in
                precondition(candidate === original && stamp == 1)
                validations += 1
                self.callback = callback
            })
        }
    }

    static func main() {
        do {
            let f = Fake(), c = f.make()
            var result: Coordinator.Binding?
            var calls = 0
            precondition(c.consume(task: "task", scope: "scope") { result = $0; calls += 1 })
            precondition(!c.consume(task: "task", scope: "scope") { _ in preconditionFailure() })
            precondition(result == nil && f.validations == 1)
            f.callback?(true)
            precondition(result?.capture == "capture" && result?.candidate === f.original && calls == 1)
            f.callback?(true)
            precondition(calls == 1)
        }
        do {
            let f = Fake(), c = f.make(); var calls = 0
            precondition(c.consume(task: "task", scope: "scope") { value in precondition(value == nil); calls += 1 })
            f.task = "other"; f.callback?(true)
            precondition(calls == 1 && !c.consume(task: "task", scope: "scope") { _ in })
        }
        do {
            let f = Fake(), c = f.make(); var calls = 0
            precondition(c.consume(task: "task", scope: "scope") { value in precondition(value == nil); calls += 1 })
            f.current = Candidate(42); f.callback?(true)
            precondition(calls == 1)
        }
        do {
            let f = Fake(), c = f.make(); var calls = 0
            precondition(c.consume(task: "task", scope: "scope") { value in precondition(value == nil); calls += 1 })
            f.alive = false; f.callback?(true)
            precondition(calls == 1)
        }
        do {
            let f = Fake(), c = f.make(); var calls = 0
            precondition(c.consume(task: "task", scope: "scope") { _ in calls += 1 })
            c.stop(); f.callback?(true)
            precondition(calls == 0 && !c.consume(task: "task", scope: "scope") { _ in })
        }
        do {
            let f = Fake(), c = f.make(); var calls = 0
            precondition(c.consume(task: "wrong", scope: "scope") { value in precondition(value == nil); calls += 1 })
            precondition(calls == 1 && f.validations == 0 && !c.consume(task: "task", scope: "scope") { _ in })
        }
        print("Game task binding regressions passed")
    }
}
