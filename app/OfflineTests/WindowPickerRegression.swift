// Standalone: swiftc Sources/Jjabkydive/WindowPicker.swift OfflineTests/WindowPickerRegression.swift -o /tmp/window-picker-fixture
import Foundation

@MainActor
private final class FakePicker {
    let coordinator: WindowPickerCoordinator
    let owner = UUID()
    var state = WindowPickerState()
    var completions = 0
    var onCompletion: (() -> Void)?

    init(_ coordinator: WindowPickerCoordinator) { self.coordinator = coordinator }

    func present() -> WindowPickerCoordinator.Start {
        let result = coordinator.begin(owner)
        if case .started = result { precondition(state.begin()) }
        return result
    }

    func finish() {
        guard state.finish(), coordinator.finish(owner) else { return }
        completions += 1
        onCompletion?()
    }
}

@main enum WindowPickerRegression {
    @MainActor static func main() {
        var state = WindowPickerState()
        precondition(!state.finish())
        precondition(state.begin())
        precondition(!state.begin())
        precondition(state.finish())
        precondition(!state.finish()) // late selection, cancellation, or failure
        precondition(!state.begin()) // no ambiguous callback from an earlier request
        precondition(WindowPickerState.accepts(windowStyle: true, includedWindowCount: 1))
        precondition(WindowPickerState.accepts(windowStyle: true, includedWindowCount: nil))
        precondition(!WindowPickerState.accepts(windowStyle: false, includedWindowCount: 1))
        precondition(!WindowPickerState.accepts(windowStyle: true, includedWindowCount: 0))
        precondition(!WindowPickerState.accepts(windowStyle: true, includedWindowCount: 2))

        // The same fake coordinator models the process-wide singleton for two instances.
        let coordinator = WindowPickerCoordinator()
        let first = FakePicker(coordinator), second = FakePicker(coordinator)
        second.finish() // cancel before start must not retire somebody else's request
        if case .started = first.present() {} else { preconditionFailure() }
        second.finish() // nor may it finish the active owner's request
        if case .busy = second.present() {} else { preconditionFailure() }
        first.onCompletion = {
            if case .retired = second.present() {} else { preconditionFailure("reentrant presentation") }
        }
        first.finish() // success, retirement precedes completion
        first.finish() // late or duplicate callback
        second.finish()
        precondition(first.completions == 1 && second.completions == 0)
        if case .retired = second.present() {} else { preconditionFailure() }

        // Cancellation and start failure each retire the process just like success.
        for _ in 0..<2 {
            let shared = WindowPickerCoordinator()
            let active = FakePicker(shared), next = FakePicker(shared)
            if case .started = active.present() {} else { preconditionFailure() }
            active.finish()
            active.finish()
            if case .retired = next.present() {} else { preconditionFailure() }
            precondition(active.completions == 1)
        }
        print("Window picker state fixture passed")
    }
}
