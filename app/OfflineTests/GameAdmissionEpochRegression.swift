import Foundation

@main enum GameAdmissionEpochRegression {
    static func main() throws {
        let safety = Safety(), task = 17, a: pid_t = 101, b: pid_t = 202
        safety.prepare(); safety.begin(task); safety.target = a
        let revision = safety.permission(task)!, epoch = safety.keyboardTargetEpoch
        let effect = GameInputEffect()
        var events: [String] = []
        func owner() -> GamePosts<String, String> {
            GamePosts(send: { event in effect.attempt { events.append(event) } },
                      admit: { body in safety.publishKey(task: task, revision: revision, epoch: epoch, pid: a, body) })
        }
        // retarget intentionally leaves revision unchanged, exercising the ABA epoch.
        precondition(safety.retarget(b, task) && safety.retarget(a, task))
        precondition(safety.permission(task) == revision && safety.keyboardTargetEpoch != epoch)
        let stale = owner()
        do { try stale.post(owning: ("w", "up-w"), make: { "down-w" }); fatalError("stale admission posted") } catch {}
        precondition(events.isEmpty && effect.status == .noPostAttempted)
        // No retry or recapture of newer authority for the stale invocation.
        stale.finish()
        precondition(events.isEmpty)

        let currentEpoch = safety.keyboardTargetEpoch
        var liveEvents: [String] = []
        let live = GamePosts<String, String>(send: { liveEvents.append($0) }, admit: { body in
            safety.publishKey(task: task, revision: revision, epoch: currentEpoch, pid: a, body)
        })
        try live.post(owning: ("w", "up-w"), make: { "down-w" })
        precondition(liveEvents == ["down-w"])
        precondition(safety.retarget(b, task) && safety.retarget(a, task))
        precondition(safety.permission(task) == revision && safety.keyboardTargetEpoch != currentEpoch)
        do { try live.post(owning: ("d", "up-d"), make: { "down-d" }); fatalError("second down posted") } catch {}
        // Cleanup release is allowed despite revoked admission, exactly once.
        live.finish(); live.release("w")
        precondition(liveEvents == ["down-w", "up-w"])
        print("GameAdmissionEpochRegression passed")
    }
}
