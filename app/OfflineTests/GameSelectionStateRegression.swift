import Foundation

@main
enum GameSelectionStateRegression {
    static func main() {
        var state = GameSelectionState()
        var presented: [String] = []
        precondition(state.begin(token: "one", task: 7) { presented.append($0) })
        precondition(presented == ["one"])
        precondition(!state.begin(token: "two", task: 7) { presented.append($0) })
        precondition(!state.selected(token: "old", task: 7))
        precondition(!state.selected(token: "one", task: 8))
        precondition(state.selected(token: "one", task: 7))
        precondition(!state.selected(token: "one", task: 7))
        state.invalidate()
        precondition(state.phase == .stale && !state.finish(token: "old"))
        precondition(state.finish(token: "one"))
        precondition(!state.finish(token: "one"))
        precondition(!state.begin(token: "two", task: 8) { _ in })
        var cancelled = GameSelectionState()
        precondition(cancelled.begin(token: "pick", task: 0) { _ in })
        cancelled.invalidate()
        precondition(!cancelled.selected(token: "pick", task: 0))
        precondition(!cancelled.begin(token: "next", task: 0) { _ in })
        var failed = GameSelectionState()
        precondition(!failed.begin(token: "", task: 0) { _ in })
        precondition(failed.begin(token: "failure", task: 0) { _ in })
        precondition(failed.finish(token: "failure"))
        func ready() -> GameSelectionState {
            var s = GameSelectionState()
            precondition(s.begin(token: "t", task: 4) { _ in })
            precondition(s.selected(token: "t", task: 4))
            precondition(s.bindRevision(9, token: "t"))
            precondition(!s.bindRevision(10, token: "t"))
            return s
        }
        var race = ready()
        precondition(!race.confirm(token: "t", revision: 9, task: 4))
        precondition(!race.check(token: "bad", revision: 9, attempt: 1, task: 4))
        precondition(!race.check(token: "t", revision: 10, attempt: 1, task: 4))
        precondition(!race.check(token: "t", revision: 9, attempt: 2, task: 4))
        precondition(race.check(token: "t", revision: 9, attempt: 1, task: 4))
        precondition(!race.acquired(token: "t", revision: 9, attempt: 2, task: 4, success: true))
        precondition(!race.acquired(token: "t", revision: 9, attempt: 1, task: 5, success: true))
        precondition(race.acquired(token: "t", revision: 9, attempt: 1, task: 4, success: true))
        precondition(race.check(token: "t", revision: 9, attempt: 2, task: 4))
        precondition(!race.acquired(token: "t", revision: 9, attempt: 1, task: 4, success: true))
        precondition(race.acquired(token: "t", revision: 9, attempt: 2, task: 4, success: true))
        precondition(!race.confirm(token: "t", revision: 10, task: 4))
        precondition(race.confirm(token: "t", revision: 9, task: 4))
        precondition(!race.validated(token: "t", revision: 9, attempt: 1, task: 4, success: true, stamp: 0, focusStampAtValidation: 1, focusStampAtInstall: 1, deadline: 10, now: 1))
        precondition(!race.validated(token: "bad", revision: 9, attempt: 2, task: 4, success: true, stamp: 0, focusStampAtValidation: 1, focusStampAtInstall: 1, deadline: 10, now: 1))
        precondition(race.validated(token: "t", revision: 9, attempt: 2, task: 4, success: true, stamp: 0, focusStampAtValidation: 1, focusStampAtInstall: 1, deadline: 10, now: 1))
        precondition(race.phase == .confirmed)
        race.invalidate()
        precondition(race.phase == .finished)
        var revoked = ready()
        precondition(revoked.check(token: "t", revision: 9, attempt: 1, task: 4))
        revoked.invalidate()
        precondition(!revoked.acquired(token: "t", revision: 9, attempt: 1, task: 4, success: true))
        precondition(!revoked.cancel(token: "t", revision: 10))
        precondition(revoked.cancel(token: "t", revision: 9))
        var validationFailure = ready()
        precondition(validationFailure.check(token: "t", revision: 9, attempt: 1, task: 4))
        precondition(validationFailure.acquired(token: "t", revision: 9, attempt: 1, task: 4, success: true))
        precondition(validationFailure.confirm(token: "t", revision: 9, task: 4))
        precondition(validationFailure.validated(token: "t", revision: 9, attempt: 1, task: 4, success: false, stamp: 0, focusStampAtValidation: 1, focusStampAtInstall: 1, deadline: 10, now: 1))
        precondition(validationFailure.phase == .finished)
        var duringValidation = ready()
        precondition(duringValidation.check(token: "t", revision: 9, attempt: 1, task: 4))
        precondition(duringValidation.acquired(token: "t", revision: 9, attempt: 1, task: 4, success: true))
        precondition(duringValidation.confirm(token: "t", revision: 9, task: 4))
        duringValidation.invalidate()
        precondition(!duringValidation.validated(token: "t", revision: 9, attempt: 1, task: 4, success: true, stamp: 0, focusStampAtValidation: 1, focusStampAtInstall: 1, deadline: 10, now: 1))
        func validating() -> GameSelectionState {
            var s = ready()
            precondition(s.check(token: "t", revision: 9, attempt: 1, task: 4))
            precondition(s.acquired(token: "t", revision: 9, attempt: 1, task: 4, success: true))
            precondition(s.confirm(token: "t", revision: 9, task: 4))
            return s
        }
        // Fake same-PID AX focus changes A -> B after validation, before delivery.
        var samePID = validating()
        let selectionStamp = samePID.invalidationStamp
        var fakeFocusStamp: UInt64 = 7
        let validationFocusStamp = fakeFocusStamp
        fakeFocusStamp += 1
        precondition(samePID.validated(token: "t", revision: 9, attempt: 1, task: 4, success: true,
            stamp: selectionStamp, focusStampAtValidation: validationFocusStamp, focusStampAtInstall: fakeFocusStamp, deadline: 10, now: 1))
        precondition(samePID.phase == .finished)
        var noObserver = validating()
        precondition(noObserver.validated(token: "t", revision: 9, attempt: 1, task: 4, success: true,
            stamp: 0, focusStampAtValidation: nil, focusStampAtInstall: nil, deadline: 10, now: 1))
        precondition(noObserver.phase == .finished)
        var expired = validating()
        precondition(expired.validated(token: "t", revision: 9, attempt: 1, task: 4, success: true,
            stamp: 0, focusStampAtValidation: 1, focusStampAtInstall: 1, deadline: 10, now: 10))
        precondition(expired.phase == .finished)
        var wrongStamp = validating()
        precondition(wrongStamp.validated(token: "t", revision: 9, attempt: 1, task: 4, success: true,
            stamp: 1, focusStampAtValidation: 1, focusStampAtInstall: 1, deadline: 10, now: 1))
        precondition(wrongStamp.phase == .finished)
        var stopped = validating()
        precondition(stopped.cancel(token: "t", revision: 9))
        precondition(!stopped.validated(token: "t", revision: 9, attempt: 1, task: 4, success: true,
            stamp: 0, focusStampAtValidation: 1, focusStampAtInstall: 1, deadline: 10, now: 1))
        final class FakeMonitor {
            var generation = 0, now = 0, active = true
            func stamp() -> Int? { active ? generation : nil }
            func current(_ stamp: Int) -> Bool { active && stamp == generation && now < 10 }
        }
        let fake = FakeMonitor()
        let handoff = GameFocusHandoff(stamp: fake.stamp(), current: fake.current)!
        precondition(handoff.isCurrent())
        // Same PID, different window between queue validation and main delivery.
        fake.generation += 1
        precondition(!handoff.isCurrent())
        var delayed = validating()
        precondition(delayed.validated(token: "t", revision: 9, attempt: 1, task: 4, success: true,
            stamp: delayed.invalidationStamp, focusStampAtValidation: 1,
            focusStampAtInstall: handoff.isCurrent() ? 1 : nil, deadline: 10, now: 1))
        precondition(delayed.phase == .finished)
        let expiredMonitor = FakeMonitor()
        let expiring = GameFocusHandoff(stamp: expiredMonitor.stamp(), current: expiredMonitor.current)!
        expiredMonitor.now = 10
        precondition(!expiring.isCurrent())
        let failedMonitor = FakeMonitor()
        failedMonitor.active = false
        precondition(GameFocusHandoff(stamp: failedMonitor.stamp(), current: failedMonitor.current) == nil)
        let oldMonitor = FakeMonitor(), replacement = FakeMonitor()
        let oldHandoff = GameFocusHandoff(stamp: oldMonitor.stamp(), current: oldMonitor.current)!
        let newHandoff = GameFocusHandoff(stamp: replacement.stamp(), current: replacement.current)!
        oldMonitor.active = false
        oldMonitor.generation += 1 // stale callback from the retired monitor
        precondition(!oldHandoff.isCurrent() && newHandoff.isCurrent())
        replacement.active = false // cancellation / termination
        precondition(!newHandoff.isCurrent())
        print("Game selection state regressions passed")
    }
}
