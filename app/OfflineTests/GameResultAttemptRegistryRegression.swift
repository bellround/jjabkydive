import Foundation

@main enum GameResultAttemptRegistryRegression {
    final class Attempt {
        var onCancel: (() -> Void)?
        var cancellations = 0
        func cancel() { cancellations += 1; onCancel?() }
    }

    static func main() {
        let registry = GameResultAttemptRegistry<Attempt>()
        let firstID = UUID(), secondID = UUID()
        var first: Attempt? = Attempt()
        weak let retained = first
        let second = Attempt(), successor = Attempt()
        registry.start(id: firstID, generation: 1, coordinator: first!, cancel: { $0.cancel() }) { _ in }
        registry.start(id: secondID, generation: 2, coordinator: second, cancel: { $0.cancel() }) { _ in }
        first = nil
        precondition(retained != nil)
        retained!.onCancel = {
            // Cancellation is reentrant; install a successor under the old key.
            registry.start(id: firstID, generation: 2, coordinator: successor, cancel: { $0.cancel() }) { _ in }
            registry.remove(id: firstID, coordinator: retained!)
        }
        registry.cancelAll(generation: 1)
        precondition(retained == nil && second.cancellations == 0 && successor.cancellations == 0)
        registry.cancelAll(generation: 1)
        precondition(second.cancellations == 0 && successor.cancellations == 0)
        registry.cancelAll()
        precondition(second.cancellations == 1 && successor.cancellations == 1)

        let inline = Attempt(), inlineID = UUID()
        registry.start(id: inlineID, generation: 3, coordinator: inline, cancel: { $0.cancel() }) {
            registry.remove(id: inlineID, coordinator: $0)
        }
        registry.cancelAll()
        precondition(inline.cancellations == 0)
        print("GameResultAttemptRegistryRegression passed")
    }
}
