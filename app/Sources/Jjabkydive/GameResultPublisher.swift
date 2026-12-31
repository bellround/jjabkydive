import Foundation
import CoreFoundation

/// Main-thread owned, one-shot adapter for one already-produced result. The
/// caller retains the coordinator and revokes/invalidate on lifecycle changes.
/// `enqueue` must be a main-thread Bridge adapter with the same pre-queue throw
/// contract as Bridge.publishGuardedResult: throwing must not leave a ticket
/// enqueued. A violating adapter cannot be made safe by this component.
final class GameResultPublisher {
    typealias Binding = GuardedResultCoordinator.Binding
    typealias Exposure = GuardedResultCoordinator.Exposure
    typealias Enqueue = ([String: Any], UInt64, ChildFrameWriter.Validation, UInt64,
                         @escaping (ChildFrameWriter.Publication) -> Void) throws -> ChildFrameWriter.Ticket
    /// Runs synchronously under the authority fence; must only check Safety and
    /// invoke write at most once under its lock. Never dispatch, call AX or UI.
    typealias PublishKey = @Sendable (Int, Int, Int, Int32, () -> Void) -> Bool

    private let message: [String: Any]
    private let requestID: Int
    private let queue: DispatchQueue
    private let live: @Sendable (Binding) -> Bool
    private let publishKey: PublishKey
    private let enqueue: Enqueue
    private var used = false

    init(message: [String: Any], requestID: Int, validationQueue: DispatchQueue,
         live: @escaping @Sendable (Binding) -> Bool,
         publishKey: @escaping PublishKey, enqueue: @escaping Enqueue) {
        self.message = message
        self.requestID = requestID
        self.queue = validationQueue
        self.live = live
        self.publishKey = publishKey
        self.enqueue = enqueue
    }

    enum Failure: Error { case alreadyUsed, invalidBinding, invalidPayload }

    private static func integer(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFNumberGetTypeID(),
              "csilqCSILQ".contains(String(cString: number.objCType)) else { return nil }
        return Int(number.stringValue)
    }

    /// Compatible with GameResultCoordinator.Publisher. Worker closures capture
    /// only immutable scope and injected thread-safe dependencies, not this
    /// main-owned adapter. No input effect is executed or replayed here.
    func publish(_ binding: Binding, _ authority: ResultAuthority, _ until: UInt64,
                 _ completion: @escaping (Exposure) -> Void) throws -> GuardedResultCoordinator.Ticket {
        precondition(Thread.isMainThread)
        guard !used else { throw Failure.alreadyUsed }
        used = true
        let a = authority.binding
        guard binding.task > 0, binding.pid > 0, let revision = Int(exactly: binding.revision),
              a.task == binding.task, a.generation == binding.generation, a.uiEpoch == binding.uiEpoch else {
            throw Failure.invalidBinding
        }
        guard message["type"] as? String == "result", Self.integer(message["task"]) == binding.task,
              Self.integer(message["id"]) == requestID else { throw Failure.invalidPayload }
        let live = self.live, publishKey = self.publishKey
        let validation = ChildFrameWriter.Validation(queue: queue, live: { live(binding) }, withPublicationFence: { write in
            _ = authority.withFence {
                _ = publishKey(binding.task, revision, binding.targetEpoch, binding.pid, write)
            }
        })
        // This state is accessed only on main, including for synchronous and
        // off-main enqueue callbacks. Always defer beyond ticket installation.
        let delivery = Delivery(completion)
        let writerTicket: ChildFrameWriter.Ticket
        do {
            writerTicket = try enqueue(message, binding.generation, validation, until) { result in
                DispatchQueue.main.async { delivery.receive(result) }
            }
        } catch {
            // If an adapter violates the pre-queue throw contract we cannot
            // revoke its lost ticket or undo a write. Revoke authority as a
            // fail-closed measure; the coordinator treats exposure as unknown.
            delivery.failed = true
            authority.invalidate()
            throw error
        }
        delivery.ticket = writerTicket
        return .init(revoke: {
            let result = writerTicket.revoke()
            return Self.exposure(result, bytes: writerTicket.bytesWritten)
        })
    }

    private final class Delivery: @unchecked Sendable {
        var ticket: ChildFrameWriter.Ticket?
        var failed = false
        var delivered = false
        let completion: (Exposure) -> Void
        init(_ completion: @escaping (Exposure) -> Void) { self.completion = completion }
        func receive(_ result: ChildFrameWriter.Publication) {
            precondition(Thread.isMainThread)
            guard !failed, !delivered, let ticket else { return }
            delivered = true
            // The writer ticket is the source of truth, not a potentially early
            // or duplicate adapter callback. Ignore callbacks before settlement.
            guard let publication = ticket.publication else { delivered = false; return }
            completion(GameResultPublisher.exposure(publication, bytes: ticket.bytesWritten))
        }
    }

    private static func exposure(_ result: ChildFrameWriter.Publication, bytes: Int) -> Exposure {
        if case .published = result { return .full }
        return bytes == 0 ? .none : .partial
    }
}
