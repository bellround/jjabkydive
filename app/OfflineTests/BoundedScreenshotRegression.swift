// swiftc -D GUARDED_LOOK_FIXTURE Sources/Jjabkydive/*.swift OfflineTests/BoundedScreenshotRegression.swift -o .build/bounded-shot-fixture
import Foundation
import CoreGraphics

@main enum BoundedScreenshotRegression {
    static func main() throws {
        let frame = CGRect(x: 10, y: 20, width: 300, height: 200)
        let scope = BoundedShotScope(windowID: 17, pid: 42, window: "window", root: "window", focus: "field",
                                     task: 1, revision: 2, generation: 3, targetEpoch: 4, frame: frame)
        let target = BoundedShotCandidate(id: 17, pid: 42, frame: frame)
        let other = BoundedShotCandidate(id: 18, pid: 42, frame: frame)
        func accepted(_ candidates: [BoundedShotCandidate], _ current: BoundedShotScope<String>?, _ safe: Bool) -> Bool {
            (try? BoundedShot.select(scope, candidates: candidates, current: current, safe: safe)) != nil
        }
        let selected = try BoundedShot.select(scope, candidates: [other, target], current: scope, safe: true)
        precondition(selected == 1)
        precondition(!accepted([other], scope, true))
        precondition(!accepted([target, target], scope, true))
        precondition(!accepted([BoundedShotCandidate(id: 17, pid: 43, frame: frame)], scope, true))
        precondition(!accepted([BoundedShotCandidate(id: 17, pid: 42, frame: frame.offsetBy(dx: 1, dy: 0))], scope, true))
        precondition(!accepted([target], nil, true) && !accepted([target], scope, false))
        let changed = BoundedShotScope(windowID: 17, pid: 42, window: "window", root: "window", focus: "other",
                                       task: 1, revision: 2, generation: 3, targetEpoch: 4, frame: frame)
        var captures = 0
        func fakeCapture(after: BoundedShotScope<String>?, safeAfter: Bool) -> Bool {
            guard accepted([target], scope, true) else { return false }
            captures += 1 // No ScreenCaptureKit capture is performed.
            return accepted([target], after, safeAfter)
        }
        precondition(fakeCapture(after: scope, safeAfter: true))
        precondition(!fakeCapture(after: changed, safeAfter: true))
        precondition(!fakeCapture(after: scope, safeAfter: false))
        precondition(captures == 3)
        print("Bounded screenshot fixture passed")
    }
}
