import Foundation

/// Identity is supplied by the owner and must not be reused for a later target epoch.
struct ResultPublicationBinding: Hashable {
    let task: UUID
    let generation: UInt64
    let revision: UInt64
    let targetEpoch: UInt64
}

/// Evidence supplied by the publication adapter, not inferred from a write returning.
enum ResultPublicationOutcome: Equatable {
    case notStarted
    case partialExposed
    case fullyPublished
    case unknown
}

/// An isolated bookkeeping helper. It neither performs publication nor proves receipt.
final class ResultPublicationRegistry {
    struct Ticket: Hashable {
        fileprivate let id: UUID
        let binding: ResultPublicationBinding
    }

    private struct Entry {
        let ticket: Ticket
        let revoke: () -> ResultPublicationOutcome
        let settled: (Ticket, ResultPublicationOutcome) -> Void
    }

    private let lock = NSLock()
    private var entries: [UUID: Entry] = [:]

    /// Install before starting the operation, so even synchronous completion can retire it.
    /// The adapter must coordinate starting with its own revocation mechanism.
    func register(binding: ResultPublicationBinding,
                  revoke: @escaping () -> ResultPublicationOutcome,
                  settled: @escaping (Ticket, ResultPublicationOutcome) -> Void) -> Ticket {
        let ticket = Ticket(id: UUID(), binding: binding)
        lock.lock()
        entries[ticket.id] = Entry(ticket: ticket, revoke: revoke, settled: settled)
        lock.unlock()
        return ticket
    }

    /// Returns true only for the caller that claimed settlement. Callback runs unlocked.
    @discardableResult
    func complete(_ ticket: Ticket, outcome: ResultPublicationOutcome) -> Bool {
        guard let entry = take(ticket) else { return false }
        entry.settled(entry.ticket, outcome)
        return true
    }

    /// Claims settlement before invoking the adapter, which may synchronously reenter.
    /// Revocation is best effort; its outcome must conservatively describe the evidence.
    @discardableResult
    func revoke(_ ticket: Ticket) -> Bool {
        guard let entry = take(ticket) else { return false }
        let outcome = entry.revoke()
        entry.settled(entry.ticket, outcome)
        return true
    }

    private func take(_ ticket: Ticket) -> Entry? {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = entries[ticket.id], entry.ticket == ticket else { return nil }
        entries.removeValue(forKey: ticket.id)
        return entry
    }
}
