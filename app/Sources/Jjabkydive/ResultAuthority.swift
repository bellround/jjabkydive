import Foundation

/// A revocable binding, not authorization to perform an effect by itself.
final class ResultAuthority {
    struct Binding: Equatable {
        let task: Int
        let job: UUID
        let uiEpoch: Int
        let generation: UInt64
    }

    let binding: Binding
    private let lock = NSLock()
    private var valid = true

    init(binding: Binding) {
        self.binding = binding
    }

    var isValid: Bool {
        lock.lock()
        defer { lock.unlock() }
        return valid
    }

    /// Idempotent and irreversible. Does not invoke callbacks.
    func invalidate() {
        lock.lock()
        valid = false
        lock.unlock()
    }

    /// Runs a bounded caller write synchronously while revocation is excluded.
    /// Lock order is authority → Safety → writer. The body must not call back
    /// into this authority, invoke callbacks or AX, or dispatch work. It must
    /// not block on work that could need any of these locks.
    @discardableResult
    func withFence(_ write: () throws -> Void) rethrows -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard valid else { return false }
        try write()
        return true
    }
}
