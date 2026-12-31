import Foundation

@main enum LookAttemptRegression {
    static func main() {
        var job = TaskUI(id: 1, focused: false)
        let deadline = SubmissionDeadline(NSNumber(value: 100))!
        precondition(job.submission.claim(before: deadline, now: { 1 }))
        precondition(job.submission.perform(before: deadline, now: { 1 }, {}))
        precondition(job.outcome == "전송 시도 · 결과 미확인")
        let initialEvidence = job.outcome
        var generation: UInt64 = 7, task = 1
        var timers: [() -> Void] = [], callbacks = 0, transitions = 0
        var retired: [LookAttemptCoordinator.Exposure] = []
        let coordinator = LookAttemptCoordinator { binding, exposure in
            callbacks += 1
            guard binding.task == task, binding.job == ObjectIdentifier(job.submission), binding.generation == generation else { return }
            retired.append(exposure)
            precondition(LookAttemptCoordinator.notice(exposure, evidence: job.outcome).contains("전송 시도 · 결과 미확인"))
        }
        func binding() -> LookAttemptCoordinator.Binding {
            .init(task: task, job: ObjectIdentifier(job.submission), generation: generation, epoch: job.epoch)
        }
        func begin() -> LookAttemptCoordinator.Token { coordinator.begin(binding()) { timers.append($0) } }
        let failure = begin(); coordinator.fail(failure); coordinator.fail(failure)
        precondition(retired == [.zero] && callbacks == 1)
        let partial = begin(); coordinator.attach(partial) { .partial }; coordinator.complete(partial, published: false)
        precondition(retired.last == .partial)
        let full = begin(); coordinator.attach(full) { .full }; coordinator.complete(full, published: true)
        coordinator.fail(full); precondition(retired.count == 2)
        let early = begin(); coordinator.complete(early, published: true)
        var revokedLate = false
        coordinator.attach(early) { revokedLate = true; return .full }
        precondition(revokedLate && retired.count == 2)
        let timed = begin(); coordinator.attach(timed) { .full }; timers.last?()
        precondition(retired.last == .full)
        let old = begin()
        var order: [String] = []
        coordinator.attach(old) { order.append("revoke"); coordinator.fail(old); return .partial }
        job = TaskUI(id: 2, focused: false); task = 2; generation = 8
        let pending = coordinator.detachAndRevoke()
        let exposure = LookAttemptCoordinator.currentExposure(pending, task: task, job: ObjectIdentifier(job.submission), generation: generation)
        if exposure == nil { transitions += 1; order.append("transition") }
        precondition(exposure == nil && transitions == 1 && callbacks == 3 && order == ["revoke", "transition"])
        timers.last?(); precondition(callbacks == 3)
        let current = begin(); coordinator.attach(current) { .unknown }
        let currentPending = coordinator.detachAndRevoke()
        precondition(LookAttemptCoordinator.currentExposure(currentPending, task: task, job: ObjectIdentifier(job.submission), generation: generation) == .unknown)
        precondition(LookAttemptCoordinator.currentExposure(currentPending, task: task, job: ObjectIdentifier(job.submission), generation: 9) == nil)
        precondition(LookAttemptCoordinator.notice(.partial, evidence: "E").contains("일부 바이트"))
        precondition(LookAttemptCoordinator.notice(.full, evidence: "E").contains("받았는지는 확인되지"))
        precondition(LookAttemptCoordinator.notice(.zero, evidence: "E").contains("쓰이지 않았어"))
        precondition(LookAttemptCoordinator.notice(.unknown, evidence: "E").contains("확인할 수 없어"))
        for (reason, value) in [("오류", LookAttemptCoordinator.Exposure.partial), ("완료", .full)] {
            let token = begin(); coordinator.attach(token) { value }
            let detached = coordinator.detachAndRevoke()
            let exposure = LookAttemptCoordinator.currentExposure(detached, task: task, job: ObjectIdentifier(job.submission), generation: generation)
            let terminal = LookAttemptCoordinator.Terminal(exposure: exposure, evidence: initialEvidence)
            let rendered = terminal.render(reason)
            precondition(rendered.contains(reason) && rendered.contains(initialEvidence))
            precondition(rendered.contains(value == .partial ? "일부 바이트" : "받았는지는 확인되지"))
            coordinator.fail(token)
        }
        let a = begin(), b = begin()
        coordinator.attach(a) { .partial }; coordinator.attach(b) { .full }
        let merged = LookAttemptCoordinator.currentExposure(coordinator.detachAndRevoke(), task: task, job: ObjectIdentifier(job.submission), generation: generation)
        precondition(merged == .unknown && LookAttemptCoordinator.merge(merged, .zero) == .unknown)
        print("look attempt coordinator fixture passed")
    }
}
