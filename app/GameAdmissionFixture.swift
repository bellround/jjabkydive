import Foundation

@main enum GameAdmissionFixture {
    static func main() {
        let safety = Safety(), task = 1
        safety.prepare(); safety.begin(task); safety.target = 101
        let revision = safety.permission(task)!
        func capture() -> AdmittedGameTarget? {
            AdmittedGameTarget.capture(revision: revision, permission: { safety.permission(task) },
                                       epoch: { safety.keyboardTargetEpoch }, target: { safety.target })
        }
        var posts = 0, attempts = 0
        func execute(_ admitted: AdmittedGameTarget) -> Bool {
            admitted.run { epoch, pid in
                attempts += 1
                return safety.publishKey(task: task, revision: revision, epoch: epoch, pid: pid) { posts += 1 }
            }
        }
        let stale = capture()!
        precondition(safety.retarget(202, task) && safety.retarget(101, task))
        precondition(safety.permission(task) == revision)
        precondition(!execute(stale) && posts == 0)
        let valid = capture()!
        precondition(execute(valid) && posts == 1 && attempts == 2)
        safety.target = nil
        precondition(capture() == nil && posts == 1)
        precondition(AdmittedGameTarget.capture(revision: revision, permission: { revision }, epoch: { 0 }, target: { 0 }) == nil)
        precondition(!TaskUI.guardedResultsEnabled)
        print("game admission fixture passed")
    }
}
