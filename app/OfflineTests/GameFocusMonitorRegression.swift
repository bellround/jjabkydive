import Foundation

@main
enum GameFocusMonitorRegression {
    final class Token: GameFocusMonitor.Registration {
        var cancellations = 0
        func cancel() { cancellations += 1 }
    }
    enum Failure: Error { case registration }
    static func main() {
        var now: UInt64 = 100
        let failed = GameFocusMonitor(pid: 1, lifetime: 10, clock: { now }, register: { _, _ in throw Failure.registration })
        precondition(failed.stamp() == nil)
        var deliver: ((GameFocusMonitor.Event) -> Void)?
        let token = Token()
        let monitor = GameFocusMonitor(pid: 1, lifetime: 10, clock: { now }, register: { _, callback in deliver = callback; return token })
        let first = monitor.stamp()!
        precondition(monitor.isCurrent(first))
        deliver?(.changed)
        precondition(!monitor.isCurrent(first))
        let second = monitor.stamp()!
        now += 10
        precondition(!monitor.isCurrent(second))
        now = 99
        precondition(!monitor.isCurrent(second))
        now = 111
        let third = monitor.stamp()!
        deliver?(.processExited)
        precondition(!monitor.isCurrent(third) && monitor.stamp() == nil && token.cancellations == 1)
        deliver?(.changed)
        monitor.stop()
        precondition(token.cancellations == 1 && monitor.stamp() == nil)
        let stoppedToken = Token()
        var stale: ((GameFocusMonitor.Event) -> Void)?
        let stopped = GameFocusMonitor(pid: 1, lifetime: 10, clock: { now }, register: { _, callback in stale = callback; return stoppedToken })
        let stamp = stopped.stamp()!
        stopped.stop()
        stale?(.changed)
        stale?(.processExited)
        precondition(!stopped.isCurrent(stamp) && stoppedToken.cancellations == 1)
        let synchronousToken = Token()
        let synchronous = GameFocusMonitor(pid: 1, lifetime: 10, clock: { now }, register: { _, callback in callback(.processExited); return synchronousToken })
        precondition(synchronous.stamp() == nil && synchronousToken.cancellations == 1)
        var teardownToken: Token? = Token()
        weak var weakToken = teardownToken
        var temporary: GameFocusMonitor? = GameFocusMonitor(pid: 1, lifetime: 10, clock: { now }, register: { _, _ in teardownToken! })
        precondition(temporary?.stamp() != nil)
        temporary = nil
        precondition(teardownToken?.cancellations == 1)
        teardownToken = nil
        precondition(weakToken == nil)
        print("Game focus monitor regression passed")
    }
}
