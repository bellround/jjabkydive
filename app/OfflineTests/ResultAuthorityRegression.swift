// Standalone: swiftc Sources/Jjabkydive/ResultAuthority.swift OfflineTests/ResultAuthorityRegression.swift -o /tmp/result-authority-regression
import Foundation
import Dispatch

@main enum ResultAuthorityRegression {
    static func wait(_ semaphore: DispatchSemaphore) {
        precondition(semaphore.wait(timeout: .now() + 5) == .success, "timed out")
    }

    static func main() {
        let binding = ResultAuthority.Binding(task: 7, job: UUID(), uiEpoch: 3, generation: 42)
        let revoked = ResultAuthority(binding: binding)
        precondition(revoked.binding == binding && revoked.isValid)
        revoked.invalidate()
        revoked.invalidate()
        var called = false
        precondition(!revoked.withFence { called = true } && !called && !revoked.isValid)

        // A write already inside the fence completes before invalidation returns.
        let winner = ResultAuthority(binding: binding)
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let wrote = DispatchSemaphore(value: 0)
        let invalidated = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            winner.withFence {
                entered.signal()
                wait(release) // Test-only coordination; production writes must be bounded.
                wrote.signal()
            }
        }
        wait(entered)
        DispatchQueue.global().async {
            winner.invalidate()
            invalidated.signal()
        }
        precondition(invalidated.wait(timeout: .now() + .milliseconds(50)) == .timedOut)
        release.signal()
        wait(wrote)
        wait(invalidated)
        precondition(!winner.isValid && !winner.withFence { preconditionFailure("revived") })

        // Concurrent fences serialize, and invalidate never runs a client callback.
        let concurrent = ResultAuthority(binding: binding)
        let group = DispatchGroup()
        var count = 0 // Accessed only within the authority fence.
        for _ in 0..<200 {
            group.enter()
            DispatchQueue.global().async {
                concurrent.withFence { count += 1 }
                group.leave()
            }
        }
        precondition(group.wait(timeout: .now() + 5) == .success)
        precondition(count == 200)
        concurrent.invalidate()
        // A subsequent access on another thread completes: invalidate leaves no
        // lock held and has no callback hook that can reenter the authority.
        let checked = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            precondition(!concurrent.isValid)
            precondition(!concurrent.withFence { preconditionFailure("revived") })
            concurrent.invalidate()
            checked.signal()
        }
        wait(checked)
        print("Result authority regression passed")
    }
}
