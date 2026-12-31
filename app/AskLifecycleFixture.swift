import Foundation

@main enum AskLifecycleFixture {
    final class Request {}
    typealias Life = AskLifecycle<Request>

    static func main() {
        let target = Life.Target(revision: 3, epoch: 4, pid: 5)
        func staged() -> (Life, Request) {
            let life = Life(task: 1, original: "draft", editorRevision: 2), request = Request()
            precondition(life.prepare(target))
            precondition(!life.stage(request, task: 1, generation: 2, expected: 3))
            precondition(life.stage(request, task: 1, generation: 3, expected: 3))
            precondition(!life.matches(Request(), task: 1, generation: 3))
            precondition(life.ready(request))
            return (life, request)
        }
        do {
            let (life, request) = staged()
            precondition(!life.publish(request, live: nil, captureValid: true))
            precondition(life.retire { _ in false } == .unsent)
            precondition(!life.matches(request, task: 1, generation: 3))
        }
        for disclosure in [Life.Disclosure.partial, .full] {
            let (life, request) = staged()
            precondition(life.publish(request, live: target, captureValid: true))
            let outcome = life.retire(disclosure: { _ in disclosure }) { _ in false }
            switch disclosure {
            case .partial: precondition(outcome == .partialDisclosure)
            case .full: precondition(outcome == .fullDisclosure)
            case .none: preconditionFailure()
            }
            precondition(life.restore(outcome, editorRevision: 2, hasDraft: false) == nil)
            precondition(!life.payloadPublished(request, live: target))
        }
        do {
            let (life, request) = staged()
            precondition(life.publish(request, live: target, captureValid: true))
            precondition(life.payloadPublished(request, live: target))
            precondition(life.retire(disclosure: { _ in .full }) { _ in true } == .acceptanceUnknown)
        }
        do {
            let (life, request) = staged()
            var job = TaskUI(id: 1, focused: false)
            precondition(!life.accept(request, live: target, job: &job) && !job.sent)
            precondition(life.publish(request, live: target, captureValid: true))
            precondition(life.payloadPublished(request, live: target))
            precondition(life.accept(request, live: target, job: &job) && job.sent)
            precondition(life.retire { _ in true } == .accepted)
        }
        precondition(TaskUI.askLocked && !TaskUI.allowsOutbound("resume") && !TaskUI.guardedResultsEnabled)
        print("ask lifecycle fixture passed")
    }
}
