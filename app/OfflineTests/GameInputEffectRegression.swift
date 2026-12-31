import Foundation

@main struct GameInputEffectRegression {
    enum Failure: Error { case rejected, sink, cancelled }
    static func main() throws {
        do {
            let effect = GameInputEffect()
            let owner = GamePosts<String, Int>(send: { _ in effect.attempt {} }, admit: { _ in false })
            do { try owner.post(make: { 1 }); fatalError("expected rejection") } catch {}
            precondition(effect.status == .noPostAttempted)
        }
        do {
            let effect = GameInputEffect()
            do { try effect.attempt { throw Failure.sink }; fatalError("expected failure") } catch {}
            precondition(effect.status == .postAttempted)
        }
        do {
            let effect = GameInputEffect()
            var events: [Int] = []
            let owner = GamePosts<String, Int>(send: { event in effect.attempt { events.append(event) } })
            try owner.post(owning: ("key", 2), make: { 1 })
            do { try owner.postValidated(owning: ("other", 4), validate: { throw Failure.rejected }, make: { 3 }); fatalError("expected failure") } catch {}
            owner.finish()
            precondition(events == [1, 2] && effect.status == .postAttempted)
        }
        do {
            let effect = GameInputEffect()
            let owner = GamePosts<String, Int>(send: { _ in effect.attempt {} })
            owner.finish("cancelled")
            do { try owner.post(make: { 1 }); fatalError("expected cancellation") } catch {}
            precondition(effect.status == .noPostAttempted)
        }
        do {
            let effect = GameInputEffect()
            var events: [Int] = []
            let owner = GamePosts<String, Int>(send: { event in effect.attempt { events.append(event) } })
            try owner.post(owning: ("key", 2), make: { 1 })
            owner.finish("cancelled")
            precondition(events == [1, 2] && effect.status == .postAttempted)
        }
        do {
            let effect = GameInputEffect()
            var events: [Int] = []
            let owner = GamePosts<String, Int>(send: { event in effect.attempt { events.append(event) } })
            try owner.post(owning: ("key", 2), make: { 1 })
            owner.finish()
            precondition(events == [1, 2] && effect.status == .postAttempted)
        }
        precondition(GameInputEffect.Status.unknown.rawValue == "unknown")
        print("GameInputEffectRegression passed")
    }
}
