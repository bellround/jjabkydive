import Foundation

@main enum GuardedResultCoordinatorRegression {
    static func main() {
        typealias C = GuardedResultCoordinator
        final class Fake {
            var time: UInt64 = 0
            var timers: [(UInt64, () -> Void)] = []
            var callback: ((C.Exposure) -> Void)?
            var exposure: C.Exposure = .none
            var revoked = 0
            var retired: [UInt64] = []
            var outcomes: [C.Outcome] = []
            var valid = true
            var targetEpoch = 9
            func advance(_ delta: UInt64) {
                time += delta
                while let index = timers.firstIndex(where: { $0.0 <= time }) {
                    let run = timers.remove(at: index).1; run()
                }
            }
            func make(_ generation: UInt64 = 7, uiEpoch: Int = 4, targetEpoch: Int = 9) -> (C, ResultAuthority) {
                let authority = ResultAuthority(binding: .init(task: 2, job: UUID(), uiEpoch: 4, generation: generation))
                let binding = C.Binding(task: 2, generation: generation, revision: 3, pid: 42, uiEpoch: uiEpoch, targetEpoch: targetEpoch)
                let coordinator = C(binding: binding, authority: authority, now: { self.time },
                    later: { self.timers.append((self.time + $0, $1)) }, validate: { self.valid && $0.targetEpoch == self.targetEpoch },
                    publish: { _, _, _, callback in
                        self.callback = callback
                        return C.Ticket { self.revoked += 1; return self.exposure }
                    }, retire: { self.retired.append($0) }, completion: { self.outcomes.append($0) })
                return (coordinator, authority)
            }
        }
        do {
            let f = Fake(), (c, _) = f.make()
            precondition(c.start(timeout: 10)); f.exposure = .full; f.callback?(.full)
            precondition(f.outcomes == [.init(reason: .published, exposure: .full)])
            c.cancel(); f.advance(10); precondition(!c.start(timeout: 10) && f.retired.isEmpty)
        }
        for exposure in [C.Exposure.none, .partial, .full, .unknown] {
            let f = Fake(), (c, _) = f.make()
            precondition(c.start(timeout: 10)); f.exposure = exposure
            c.generationRetired(8); precondition(f.revoked == 0)
            f.advance(10); f.callback?(.full)
            precondition(f.outcomes == [.init(reason: .timedOut, exposure: exposure)])
            precondition(f.revoked == 1 && f.retired == (exposure == .none ? [] : [7]))
        }
        do {
            let f = Fake(), (c, authority) = f.make()
            precondition(c.start(timeout: 100)); f.exposure = .partial
            authority.invalidate(); f.callback?(.full)
            precondition(f.outcomes == [.init(reason: .rejected, exposure: .partial)] && f.retired == [7])
        }
        do {
            let f = Fake(), (c, _) = f.make()
            precondition(c.start(timeout: 100)); c.cancel(); c.generationRetired(7)
            precondition(f.outcomes == [.init(reason: .cancelled, exposure: .none)])
        }
        do {
            let f = Fake(), (c, _) = f.make(); f.valid = false
            precondition(!c.start(timeout: 1) && f.callback == nil)
            precondition(f.outcomes == [.init(reason: .rejected, exposure: .none)])
        }
        do {
            // UI and Safety epochs are independently scoped, not comparable.
            let f = Fake(), (c, _) = f.make(uiEpoch: 4, targetEpoch: 9)
            precondition(c.start(timeout: 10)); f.callback?(.full)
            precondition(f.outcomes == [.init(reason: .published, exposure: .full)])
        }
        do {
            let f = Fake(), (c, _) = f.make(uiEpoch: 5, targetEpoch: 9)
            precondition(!c.start(timeout: 10) && f.callback == nil)
            precondition(f.outcomes == [.init(reason: .rejected, exposure: .none)])
        }
        do {
            let f = Fake(), (c, _) = f.make(uiEpoch: 4, targetEpoch: 10)
            precondition(!c.start(timeout: 10) && f.callback == nil)
            precondition(f.outcomes == [.init(reason: .rejected, exposure: .none)])
        }
        for exposure in [C.Exposure.none, .partial, .full, .unknown] {
            let authority = ResultAuthority(binding: .init(task: 2, job: UUID(), uiEpoch: 4, generation: 7))
            let binding = C.Binding(task: 2, generation: 7, revision: 3, pid: 42, uiEpoch: 4, targetEpoch: 9)
            var coordinator: C!
            var outcomes: [C.Outcome] = [], retired: [UInt64] = []
            var revoked = 0, canWrite = true, lateWrites = 0
            var callback: ((C.Exposure) -> Void)?
            coordinator = C(binding: binding, authority: authority, now: { 0 }, later: { _, _ in },
                validate: { _ in true }, publish: { _, _, _, complete in
                    callback = complete
                    coordinator.generationRetired(8)
                    coordinator.cancel()
                    complete(.full)
                    coordinator.cancel()
                    precondition(outcomes.isEmpty && retired.isEmpty && revoked == 0)
                    return C.Ticket {
                        revoked += 1; canWrite = false
                        coordinator.cancel(); complete(.full)
                        return exposure
                    }
                }, retire: { retired.append($0) }, completion: { outcomes.append($0) })
            precondition(coordinator.start(timeout: 10))
            if canWrite { lateWrites += 1 }
            callback?(.full); coordinator.generationRetired(7)
            precondition(revoked == 1 && lateWrites == 0)
            precondition(outcomes == [.init(reason: .cancelled, exposure: exposure)])
            precondition(retired == (exposure == .none ? [] : [7]))
        }
        do {
            enum Failure: Error { case failed }
            let authority = ResultAuthority(binding: .init(task: 2, job: UUID(), uiEpoch: 4, generation: 7))
            let binding = C.Binding(task: 2, generation: 7, revision: 3, pid: 42, uiEpoch: 4, targetEpoch: 9)
            var coordinator: C!, outcomes: [C.Outcome] = [], retired: [UInt64] = []
            coordinator = C(binding: binding, authority: authority, now: { 0 }, later: { _, _ in },
                validate: { _ in true }, publish: { _, _, _, complete in
                    coordinator.cancel(); complete(.full)
                    precondition(outcomes.isEmpty && retired.isEmpty)
                    throw Failure.failed
                }, retire: { retired.append($0) }, completion: { outcomes.append($0) })
            precondition(!coordinator.start(timeout: 10))
            precondition(outcomes == [.init(reason: .cancelled, exposure: .unknown)] && retired == [7])
        }
        do {
            let authority = ResultAuthority(binding: .init(task: 2, job: UUID(), uiEpoch: 4, generation: 7))
            let binding = C.Binding(task: 2, generation: 7, revision: 3, pid: 42, uiEpoch: 4, targetEpoch: 9)
            var time: UInt64 = 0, outcomes: [C.Outcome] = [], revoked = 0
            let coordinator = C(binding: binding, authority: authority, now: { time }, later: { _, _ in },
                validate: { _ in true }, publish: { _, _, _, complete in
                    complete(.full); time = 10
                    precondition(outcomes.isEmpty)
                    return C.Ticket { revoked += 1; return .partial }
                }, retire: { _ in }, completion: { outcomes.append($0) })
            precondition(coordinator.start(timeout: 10))
            precondition(revoked == 1 && outcomes == [.init(reason: .timedOut, exposure: .partial)])
        }
        print("GuardedResultCoordinatorRegression passed")
    }
}
