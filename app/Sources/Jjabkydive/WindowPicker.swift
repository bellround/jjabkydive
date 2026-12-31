import Foundation
import ScreenCaptureKit

// Callbacks have no request ID. This prevents confusion between our own
// presentations, but cannot establish provenance if other code uses shared.
@MainActor
final class WindowPickerCoordinator {
    enum Start { case started, busy, retired }
    private enum Phase { case unused, active(UUID), retired }
    private var phase: Phase = .unused

    func begin(_ owner: UUID) -> Start {
        switch phase {
        case .unused: phase = .active(owner); return .started
        case .active: return .busy
        case .retired: return .retired
        }
    }

    func finish(_ owner: UUID) -> Bool {
        guard case .active(let current) = phase, current == owner else { return false }
        phase = .retired
        return true
    }
}

struct WindowPickerState {
    enum Phase { case ready, waiting, finished }
    private(set) var phase: Phase = .ready

    mutating func begin() -> Bool {
        guard phase == .ready else { return false }
        phase = .waiting
        return true
    }

    mutating func finish() -> Bool {
        guard phase == .waiting else { return false }
        phase = .finished
        return true
    }

    static func accepts(windowStyle: Bool, includedWindowCount: Int?) -> Bool {
        windowStyle && (includedWindowCount == nil || includedWindowCount == 1)
    }
}

@MainActor
final class WindowPicker: NSObject, SCContentSharingPickerObserver {
    enum PickerError: LocalizedError {
        case alreadyUsed, busy, retired, cancelled, invalidSelection

        var errorDescription: String? {
            switch self {
            case .alreadyUsed: return "This window picker request has already been used."
            case .busy: return "A window picker request is already active; wait for it to finish."
            case .retired: return "The window picker is unavailable for the rest of this process; use another available capture workflow."
            case .cancelled: return "Window selection was cancelled."
            case .invalidSelection: return "The selection is not a single window."
            }
        }
    }
    private static let coordinator = WindowPickerCoordinator()
    private let owner = UUID()
    private var state = WindowPickerState()
    private var completion: ((Result<SCContentFilter, Error>) -> Void)?
    private let picker = SCContentSharingPicker.shared
    private var oldConfiguration: SCContentSharingPickerConfiguration?
    private var wasActive = false

    // A selected filter is capture metadata, not proof of foreground or AX identity.
    func present(completion: @escaping (Result<SCContentFilter, Error>) -> Void) {
        switch Self.coordinator.begin(owner) {
        case .busy: completion(.failure(PickerError.busy)); return
        case .retired: completion(.failure(PickerError.retired)); return
        case .started: break
        }
        guard state.begin() else { completion(.failure(PickerError.alreadyUsed)); return }
        self.completion = completion
        oldConfiguration = picker.defaultConfiguration
        wasActive = picker.isActive
        var configuration = picker.defaultConfiguration
        configuration.allowedPickerModes = [.singleWindow]
        picker.defaultConfiguration = configuration
        picker.add(self)
        picker.isActive = true
        picker.present(using: .window)
    }

    func cancel() { finish(.failure(PickerError.cancelled)) }

    private func finish(_ result: Result<SCContentFilter, Error>) {
        guard state.finish() else { return }
        guard Self.coordinator.finish(owner) else { return }
        picker.remove(self)
        picker.isActive = wasActive
        if let oldConfiguration { picker.defaultConfiguration = oldConfiguration }
        oldConfiguration = nil
        let callback = completion
        completion = nil
        callback?(result)
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        guard stream == nil else { return }
        Task { @MainActor in self.finish(.failure(PickerError.cancelled)) }
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter, for stream: SCStream?) {
        guard stream == nil else { return }
        Task { @MainActor in
            let count: Int?
            if #available(macOS 15.2, *) { count = filter.includedWindows.count } else { count = nil }
            guard WindowPickerState.accepts(windowStyle: filter.style == .window, includedWindowCount: count) else {
                self.finish(.failure(PickerError.invalidSelection))
                return
            }
            self.finish(.success(filter))
        }
    }

    nonisolated func contentSharingPickerStartDidFailWithError(_ error: Error) {
        Task { @MainActor in self.finish(.failure(error)) }
    }
}
