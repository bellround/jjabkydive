import Foundation
import Dispatch

@main
struct ResultPublicationRegression {
    static func main() {
        let registry = ResultPublicationRegistry()
        let task = UUID()
        let old = ResultPublicationBinding(task: task, generation: 1, revision: 2, targetEpoch: 3)
        let new = ResultPublicationBinding(task: UUID(), generation: 1, revision: 2, targetEpoch: 3)
        var results: [(ResultPublicationRegistry.Ticket, ResultPublicationOutcome)] = []
        let record: (ResultPublicationRegistry.Ticket, ResultPublicationOutcome) -> Void = { results.append(($0, $1)) }
        let first = registry.register(binding: old, revoke: { .notStarted }, settled: record)
        let second = registry.register(binding: old, revoke: { .partialExposed }, settled: record)
        precondition(registry.revoke(first))
        precondition(registry.complete(second, outcome: .fullyPublished))
        precondition(!registry.complete(first, outcome: .fullyPublished))
        precondition(results.map { $0.1 } == [.notStarted, .fullyPublished])

        let later = registry.register(binding: new, revoke: { .unknown }, settled: record)
        precondition(!registry.complete(second, outcome: .partialExposed))
        precondition(registry.revoke(later))
        precondition(results.last?.0.binding == new && results.last?.1 == .unknown)

        var synchronous: ResultPublicationRegistry.Ticket!
        synchronous = registry.register(binding: old, revoke: {
            precondition(!registry.complete(synchronous, outcome: .fullyPublished))
            return .partialExposed
        }, settled: { ticket, outcome in
            precondition(outcome == .partialExposed)
            precondition(!registry.revoke(ticket))
        })
        precondition(registry.revoke(synchronous))

        // Hold the revoker in flight while completion attempts to race it.
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)
        let resultLock = NSLock()
        var raceResults: [ResultPublicationOutcome] = []
        let racing = registry.register(binding: old, revoke: {
            entered.signal()
            release.wait()
            return .partialExposed
        }, settled: { _, outcome in
            resultLock.lock()
            raceResults.append(outcome)
            resultLock.unlock()
        })
        DispatchQueue.global().async {
            precondition(registry.revoke(racing))
            done.signal()
        }
        entered.wait()
        precondition(!registry.complete(racing, outcome: .fullyPublished))
        release.signal()
        done.wait()
        resultLock.lock()
        precondition(raceResults == [.partialExposed])
        resultLock.unlock()

        // Completion may also win first; revocation must not run afterward.
        let completed = registry.register(binding: old, revoke: {
            preconditionFailure("retired ticket was revoked")
        }, settled: record)
        precondition(registry.complete(completed, outcome: .fullyPublished))
        precondition(!registry.revoke(completed))
        print("ResultPublicationRegression passed")
    }
}
