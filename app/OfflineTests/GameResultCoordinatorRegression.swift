import Foundation

@main enum GameResultCoordinatorRegression {
    typealias C = GameResultCoordinator
    final class Fake {
        var time: UInt64 = 0
        var timers: [(UInt64, () -> Void)] = []
        var callback: ((C.Exposure) -> Void)?
        var exposure: C.Exposure = .none
        var retired: [UInt64] = []
        var outcomes: [C.Outcome] = []
        var sends = 0
        var revokes = 0
        var targetEpoch = 9
        var revision: UInt64 = 3
        var pid: Int32 = 42
        var fail = false
        enum Failure: Error { case sender }
        func make(_ call: C.Call = .gameInput, effect: C.InputEffect = .attempted) -> C {
            let b = C.Binding(task: 2, generation: 7, revision: 3, pid: 42, uiEpoch: 4, targetEpoch: 9)
            let a = ResultAuthority(binding: .init(task: 2, job: UUID(), uiEpoch: 4, generation: 7))
            return C(binding: b, call: call, inputEffect: effect, authority: a,
                now: { self.time }, later: { self.timers.append((self.time + $0, $1)) },
                validate: { $0.targetEpoch == self.targetEpoch && $0.revision == self.revision && $0.pid == self.pid },
                publish: { _, _, _, callback in
                    self.sends += 1
                    if self.fail { throw Failure.sender }
                    self.callback = callback
                    return .init(revoke: { self.revokes += 1; return self.exposure })
                }, retire: { self.retired.append($0) }, completion: { self.outcomes.append($0) })
        }
        func advance(_ delta: UInt64) {
            time += delta
            while let i = timers.firstIndex(where: { $0.0 <= time }) { timers.remove(at: i).1() }
        }
    }
    static func main() {
        do {
            let f = Fake(), c = f.make(); precondition(c.start(timeout: 10))
            f.callback?(.full); c.cancel(); f.advance(10)
            precondition(f.outcomes == [.init(reason: .published, exposure: .full, inputEffect: .attempted)])
            precondition(!c.start(timeout: 10) && f.sends == 1 && f.retired.isEmpty)
        }
        for exposure in [C.Exposure.none, .partial, .full, .unknown] {
            let f = Fake(), c = f.make(); precondition(c.start(timeout: 10))
            f.exposure = exposure; c.cancel(); f.callback?(.full); f.advance(10)
            precondition(f.outcomes == [.init(reason: .cancelled, exposure: exposure, inputEffect: .attempted)])
            precondition(f.revokes == 1 && f.retired == (exposure == .none ? [] : [7]))
        }
        do {
            let f = Fake(), c = f.make(); precondition(c.start(timeout: 10))
            f.callback?(.partial)
            precondition(f.outcomes == [.init(reason: .failed, exposure: .partial, inputEffect: .attempted)] && f.retired == [7])
        }
        do {
            let f = Fake(), c = f.make(); f.fail = true; precondition(!c.start(timeout: 10))
            precondition(f.outcomes == [.init(reason: .failed, exposure: .unknown, inputEffect: .attempted)] && f.retired == [7])
        }
        for change in 0..<3 {
            let f = Fake(), c = f.make(); precondition(c.start(timeout: 10))
            if change == 0 { f.targetEpoch += 1 } else if change == 1 { f.revision += 1 } else { f.pid += 1 }
            f.exposure = .partial; f.callback?(.full)
            precondition(f.outcomes == [.init(reason: .rejected, exposure: .partial, inputEffect: .attempted)] && f.retired == [7])
        }
        do {
            let f = Fake(), c = f.make(); precondition(c.start(timeout: 10))
            c.generationRetired(8); precondition(f.outcomes.isEmpty)
            f.advance(10); f.callback?(.full)
            precondition(f.outcomes == [.init(reason: .timedOut, exposure: .none, inputEffect: .attempted)])
        }
        do {
            let f = Fake(), c = f.make(.unsupported, effect: .unknown)
            precondition(!c.start(timeout: 10)); c.cancel(); precondition(!c.start(timeout: 10))
            precondition(f.sends == 0 && f.retired == [7])
            precondition(f.outcomes == [.init(reason: .unsupported, exposure: .none, inputEffect: .unknown)])
        }
        print("GameResultCoordinatorRegression passed")
    }
}
