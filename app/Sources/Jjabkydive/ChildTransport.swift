import Foundation
import CoreFoundation
import Darwin

/// A single child generation owns the sender for its entire lifetime. The seam's
/// attempt must be one nonblocking write; 0 means retry (EAGAIN/EINTR).
final class ChildFrameWriter: @unchecked Sendable {
    enum Failure: Error, Equatable { case closed, revoked, deadline, io, capacity, invalidFrame, validationRejected }
    enum Publication: Equatable {
        case published(at: UInt64)
        case failed(Failure)
    }

    struct Sender {
        let pipeBuffer: Int
        let attempt: (Data, Range<Int>) throws -> Int
        let close: () -> Void

        /// Sole ownership of writing/closing this handle passes to the writer.
        static func pipe(_ handle: FileHandle) throws -> Self {
            let fd = handle.fileDescriptor, flags = fcntl(fd, F_GETFL)
            guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) != -1,
                  fcntl(fd, F_SETNOSIGPIPE, 1) != -1 else { throw Failure.io }
            return Self(pipeBuffer: Int(PIPE_BUF), attempt: { data, bytes in
                let count = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress!.advanced(by: bytes.lowerBound), bytes.count) }
                if count >= 0 { return count }
                if errno == EAGAIN || errno == EINTR { return 0 }
                throw Failure.io
            }, close: { try? handle.close() })
        }
    }

    struct Validation: Sendable {
        // A non-main owner queue (serial if sharing AX state). Live checks
        // may use AX; never sync to main or hold the publication fence here.
        let queue: DispatchQueue
        let live: @Sendable () -> Bool
        // On that queue, take the short native invalidation lock, check the
        // captured scope/revision, and call write synchronously once iff valid.
        // Hold that lock through write. Only this order nests locks (native ->
        // writer). No AX, serialization, dispatch/waits or callbacks here.
        let withPublicationFence: @Sendable (_ write: () -> Void) -> Void
    }

    struct Schedule {
        let now: () -> UInt64
        // All schedulers defer execution; none calls back under the fence.
        let work: (UInt64, @escaping @Sendable () -> Void) -> Void
        let deliver: (@escaping @Sendable () -> Void) -> Void
        let validate: (DispatchQueue, @escaping @Sendable () -> Void) -> Void

        init(now: @escaping () -> UInt64, work: @escaping (UInt64, @escaping @Sendable () -> Void) -> Void,
             deliver: @escaping (@escaping @Sendable () -> Void) -> Void,
             validate: @escaping (DispatchQueue, @escaping @Sendable () -> Void) -> Void = { $0.async(execute: $1) }) {
            self.now = now
            self.work = work
            self.deliver = deliver
            self.validate = validate
        }

        static func live() -> Self {
            let queue = DispatchQueue(label: "child-frame-writer")
            return Self(now: { DispatchTime.now().uptimeNanoseconds }, work: { delay, run in
                if delay == 0 { queue.async(execute: run) }
                else { queue.asyncAfter(deadline: .now() + .nanoseconds(Int(delay)), execute: run) }
            }, deliver: { DispatchQueue.main.async(execute: $0) })
        }
    }

    fileprivate final class State: @unchecked Sendable {
        var publication: Publication?
        var bytesWritten = 0
    }

    private final class Attempt: Sendable {
        let state: State
        init(_ state: State) { self.state = state }
    }

    /// Thread-safe, one-shot. A successful publication is a full JSONL write,
    /// not a receipt. Revocation returns the decision at the write fence.
    final class Ticket {
        private let writer: ChildFrameWriter
        private let state: State
        fileprivate init(_ writer: ChildFrameWriter, _ state: State) {
            self.writer = writer
            self.state = state
        }
        var publication: Publication? { writer.withFence { state.publication } }
        var bytesWritten: Int { writer.withFence { state.bytesWritten } }
        var progress: (Publication?, Int) { writer.withFence { (state.publication, state.bytesWritten) } }
        @discardableResult func revoke() -> Publication { writer.revoke(state) }
    }

    private struct Frame {
        let data: Data
        let state: State
        let deadline: UInt64
        let closeOnTimeout: Bool
        let validation: Validation?
        let completion: (Publication) -> Void
        var offset = 0
    }

    static let writeBudget: UInt64 = 1_000_000_000
    private static let maxBytes = 8 * 1024 * 1024
    private static let maxFrames = 128
    private static let chunk = 64 * 1024
    private static let retry: UInt64 = 10_000_000

    let generation: UInt64
    private let sender: Sender
    private let schedule: Schedule
    private let onClose: () -> Void
    private let fence = NSLock()
    private var open = true
    private var scheduled = false
    private var validating: Attempt?
    private var frames: [Frame] = []
    private var queuedBytes = 0

    init(generation: UInt64, sender: Sender, schedule: Schedule = .live(), onClose: @escaping () -> Void = {}) {
        self.generation = generation
        self.sender = sender
        self.schedule = schedule
        self.onClose = onClose
    }

    private func withFence<T>(_ body: () throws -> T) rethrows -> T {
        fence.lock(); defer { fence.unlock() }
        return try body()
    }

    var isOpen: Bool { withFence { open } }

    @discardableResult func close() -> Bool {
        withFence {
            guard open else { return false }
            closeLocked()
            return true
        }
    }

    static func line(_ object: [String: Any]) throws -> Data {
        guard JSONSerialization.isValidJSONObject(object) else { throw Failure.invalidFrame }
        var data = try JSONSerialization.data(withJSONObject: object)
        data.append(10)
        return data
    }

    @discardableResult func enqueue(_ data: Data, atomic: Bool = false, until: UInt64 = .max,
                                    closeOnTimeout: Bool = false, validation: Validation? = nil,
                                    completion: @escaping (Publication) -> Void = { _ in }) throws -> Ticket {
        // Only encoded JSON objects, ending in }\n. Never split that tail:
        // even a reader that parses its unterminated last line at EOF must
        // not see a complete object when a partial frame is revoked.
        guard data.count <= Self.maxBytes else { throw Failure.capacity }
        guard data.first == 123, data.suffix(2).elementsEqual([125, 10]),
              !data.dropLast().contains(10), sender.pipeBuffer >= 2,
              !atomic || data.count <= sender.pipeBuffer else { throw Failure.invalidFrame }
        return try withFence {
            guard open else { throw Failure.closed }
            guard frames.count < Self.maxFrames, data.count <= Self.maxBytes - queuedBytes else { throw Failure.capacity }
            let now = schedule.now(), deadline = min(until, now + Self.writeBudget)
            guard now < deadline else { throw Failure.deadline }
            let state = State()
            let frame = Frame(data: data, state: state, deadline: deadline,
                              closeOnTimeout: closeOnTimeout, validation: validation, completion: completion)
            frames.append(frame)
            queuedBytes += data.count
            if validation != nil { watchDeadlineLocked(state, until: deadline) }
            armLocked()
            return Ticket(self, state)
        }
    }

    private func revoke(_ state: State) -> Publication {
        withFence {
            if let publication = state.publication { return publication }
            let index = frames.firstIndex { $0.state === state }!
            let partial = frames[index].offset != 0
            finishLocked(index, .failed(.revoked))
            if partial { closeLocked() }
            else { armLocked() }
            return .failed(.revoked)
        }
    }

    private func finishLocked(_ index: Int, _ result: Publication) {
        let frame = frames.remove(at: index)
        if validating?.state === frame.state { validating = nil }
        queuedBytes -= frame.data.count
        frame.state.publication = result
        let completion = frame.completion
        schedule.deliver { completion(result) }
    }

    private func closeLocked() {
        open = false // no future syscall can use this descriptor
        // Closing the original handle is deferred, never done by UI callers.
        // It must run even if Bridge has already installed a replacement.
        let close = sender.close
        schedule.work(0) { close() }
        while !frames.isEmpty { finishLocked(0, .failed(.closed)) }
        let notify = onClose
        schedule.deliver { notify() }
    }

    private func armLocked(after delay: UInt64 = 0) {
        guard open, !scheduled, validating == nil, !frames.isEmpty else { return }
        scheduled = true
        schedule.work(delay) { self.step() }
    }

    private func step() {
        let job: (Attempt, DispatchQueue)? = withFence {
            scheduled = false
            guard open, let frame = frames.first else { return nil }
            guard schedule.now() < frame.deadline else {
                rejectLocked(frame, .deadline)
                return nil
            }
            guard let validation = frame.validation else {
                attemptLocked(frame)
                return nil
            }
            let attempt = Attempt(frame.state)
            validating = attempt
            return (attempt, validation.queue)
        }
        if let (attempt, queue) = job {
            schedule.validate(queue) { [weak self, weak attempt] in
                guard let attempt, let validation = self?.beginValidation(attempt) else { return }
                // No writer/native fence (or strong writer reference) across AX.
                let valid = validation.live()
                self?.completeValidation(attempt, validation: validation, valid: valid)
            }
        }
    }

    // The writer worker, not the AX queue, owns the timeout and physical
    // close. A wedged AX call may outlive its ticket. FIFO traffic waits only
    // until this frame expires, is explicitly revoked, or the writer closes.
    private func watchDeadlineLocked(_ state: State, until deadline: UInt64) {
        let delay = deadline - min(schedule.now(), deadline)
        schedule.work(delay) { [weak self, weak state] in
            guard let self, let state else { return }
            self.withFence {
                guard self.open, state.publication == nil,
                      let index = self.frames.firstIndex(where: { $0.state === state }) else { return }
                if self.schedule.now() >= deadline { self.rejectLocked(self.frames[index], .deadline, at: index) }
                else { self.watchDeadlineLocked(state, until: deadline) }
            }
        }
    }

    private func liveHeadLocked(_ attempt: Attempt) -> Frame? {
        guard open, validating === attempt, let frame = frames.first, frame.state === attempt.state else { return nil }
        if schedule.now() >= frame.deadline {
            rejectLocked(frame, .deadline)
            return nil
        }
        return frame
    }

    // Each attempt (including EAGAIN retries and the final tail) gets a
    // fresh check. Nothing from live() is cached across writes.
    private func beginValidation(_ attempt: Attempt) -> Validation? {
        withFence { liveHeadLocked(attempt)?.validation }
    }

    private func completeValidation(_ attempt: Attempt, validation: Validation, valid: Bool) {
        if valid, withFence({ liveHeadLocked(attempt) != nil }) {
            validation.withPublicationFence {
                withFence {
                    guard let frame = liveHeadLocked(attempt) else { return }
                    attemptLocked(frame)
                }
            }
        }
        withFence {
            // Still ours only if the live check or caller's fence rejected it.
            guard let frame = liveHeadLocked(attempt) else { return }
            rejectLocked(frame, .validationRejected)
        }
    }

    private func rejectLocked(_ frame: Frame, _ reason: Failure, at index: Int = 0) {
        finishLocked(index, .failed(reason))
        if frame.offset != 0 || (reason == .deadline && frame.closeOnTimeout) { closeLocked() }
        else { armLocked() }
    }

    private func attemptLocked(_ frame: Frame) {
        validating = nil
        let remaining = frame.data.count - frame.offset
        let atomic = remaining <= sender.pipeBuffer
        let size = atomic ? remaining : min(Self.chunk, remaining - 2)
        do {
            let count = try sender.attempt(frame.data, frame.offset..<(frame.offset + size))
            guard count == 0 || (count > 0 && count <= size && (!atomic || count == size)) else { throw Failure.io }
            if count == 0 { armLocked(after: Self.retry); return }
            frame.state.bytesWritten += count
            if count == remaining { finishLocked(0, .published(at: schedule.now())) }
            else { frames[0].offset += count }
            armLocked()
        } catch {
            finishLocked(0, .failed(.io))
            closeLocked()
        }
    }
}

/// macOS v1 ask transaction. Used on the main thread (including inbound
/// messages and callbacks); only the writer's short fence crosses threads.
final class ChildAskTransport {
    enum Failure: Error, Equatable {
        case busy, invalidAsk, notReady, revoked, readyTimeout, commitTimeout
        case write(ChildFrameWriter.Failure)
        case acceptanceUnknown
    }
    enum Event: Equatable { case ready, payloadPublished, accepted, failed(Failure) }
    enum Revocation: Equatable { case notCommitted, committed }
    enum Disclosure: Equatable { case none, partial, full }

    final class Request {
        var generation: UInt64 { owner.writer.generation }
        let requestId = UUID().uuidString
        let task: Int
        fileprivate let owner: ChildAskTransport
        fileprivate var prepare: ChildFrameWriter.Ticket?
        fileprivate var payload: ChildFrameWriter.Ticket?
        fileprivate var commit: ChildFrameWriter.Ticket?
        fileprivate var stopRequested = false
        fileprivate var ready = false
        fileprivate var deadline: UInt64 = 0
        fileprivate var stageDeadline: UInt64 = 0
        fileprivate var events: ((Request, Event) -> Void)?

        fileprivate init(owner: ChildAskTransport, task: Int, events: @escaping (Request, Event) -> Void) {
            self.owner = owner
            self.task = task
            self.events = events
        }

        /// Call after the ready-time checks; scoped callers supply fresh
        /// publication-time validation. `until` is absolute monotonic time.
        var disclosure: Disclosure {
            guard let payload else { return .none }
            let (publication, bytes) = payload.progress
            if case .published? = publication { return .full }
            return bytes == 0 ? .none : .partial
        }

        @discardableResult func publishPayload(_ ask: [String: Any], validation: ChildFrameWriter.Validation, until: UInt64) throws -> ChildFrameWriter.Ticket {
            try owner.publishPayload(self, ask: ask, validation: validation, until: until)
        }

        func requestCommit(validation: ChildFrameWriter.Validation, until: UInt64) throws {
            try owner.commit(self, validation: validation, until: until)
        }

        /// Revokes synchronously. If commit already published, optionally queue
        /// Stop to this exact child; never starts or writes to a replacement.
        /// stopCompletion is called only when this call requests the first Stop
        /// for a published commit. Its success means written, not acknowledged.
        @discardableResult func revoke(stopIfCommitted: Bool = false,
                                       stopCompletion: @escaping (ChildFrameWriter.Publication) -> Void = { _ in }) -> Revocation {
            owner.revoke(self, stopIfCommitted: stopIfCommitted, stopCompletion: stopCompletion)
        }

        fileprivate func line(_ type: String, ask: [String: Any]? = nil) throws -> Data {
            var frame: [String: Any] = ["type": type, "version": 1, "requestId": requestId, "task": task]
            if let ask { frame["ask"] = ask }
            return try ChildFrameWriter.line(frame)
        }
    }

    static let frameTypes: Set<String> = ["ask_prepare", "ask_ready", "ask_payload", "ask_commit", "ask_accepted", "ask_abort"]
    // Agent staging lasts 15 s and teardown can take two 5 s waits. Bound
    // our own staging from submit (including queuing) to before agent expiry.
    private static let readyBudget: UInt64 = 12_000_000_000
    private static let stageBudget: UInt64 = 14_000_000_000
    private static let replyBudget: UInt64 = 3_000_000_000
    private let writer: ChildFrameWriter
    private let now: () -> UInt64
    private let later: (UInt64, @escaping () -> Void) -> Void
    private var pending: Request?
    private(set) var lastCommittedTask = 0

    init(writer: ChildFrameWriter, now: @escaping () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
         later: @escaping (UInt64, @escaping () -> Void) -> Void = { delay, run in
             DispatchQueue.main.asyncAfter(deadline: .now() + .nanoseconds(Int(delay)), execute: run)
         }) {
        self.writer = writer
        self.now = now
        self.later = later
    }

    private static func integer(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFNumberGetTypeID(),
              "csilqCSILQ".contains(String(cString: number.objCType)) else { return nil }
        return Int(number.stringValue)
    }

    func submit(task: Int, events: @escaping (Request, Event) -> Void) throws -> Request {
        guard pending == nil else { throw Failure.busy }
        guard task > lastCommittedTask else { throw Failure.invalidAsk }
        let request = Request(owner: self, task: task, events: events)
        let line = try request.line("ask_prepare")
        let time = now()
        request.deadline = time + Self.readyBudget
        request.stageDeadline = time + Self.stageBudget
        request.prepare = try writer.enqueue(line, until: request.deadline) { [weak self, weak request] result in
            guard let self, let request, case let .failed(reason) = result else { return }
            self.finish(request, .failed(.write(reason)))
        }
        pending = request
        arm(request, until: request.deadline) { $0.expireBeforeCommit($1) }
        return request
    }

    /// Returns false for ordinary IPC; reserved transaction frames are consumed
    /// even if stale/malformed so they never look like application messages.
    @discardableResult func receive(_ message: [String: Any], from source: ChildFrameWriter) -> Bool {
        guard let type = message["type"] as? String, Self.frameTypes.contains(type) else { return false }
        guard source === writer, let request = pending,
              Set(message.keys) == ["type", "version", "task", "requestId"],
              Self.integer(message["version"]) == 1, Self.integer(message["task"]) == request.task,
              message["requestId"] as? String == request.requestId else { return true }
        switch type {
        case "ask_ready":
            guard !request.ready, writer.isOpen, case .published? = request.prepare?.publication else { break }
            guard now() < request.deadline else { expireBeforeCommit(request); break }
            request.ready = true
            request.deadline = min(now() + Self.replyBudget, request.stageDeadline)
            arm(request, until: request.deadline) { $0.expireBeforeCommit($1) }
            request.events?(request, .ready)
        case "ask_accepted":
            guard case let .published(at)? = request.commit?.publication else { break }
            finish(request, now() < at + Self.replyBudget ? .accepted : .failed(.acceptanceUnknown))
        default: break
        }
        return true
    }

    private func publishPayload(_ request: Request, ask: [String: Any], validation: ChildFrameWriter.Validation, until: UInt64) throws -> ChildFrameWriter.Ticket {
        guard pending === request, request.ready, request.payload == nil, request.commit == nil else { throw Failure.notReady }
        guard now() < request.deadline else { expireBeforeCommit(request); throw Failure.commitTimeout }
        guard ask["type"] as? String == "ask", Self.integer(ask["task"]) == request.task,
              ask["text"] is String, ask["approval"] == nil || ask["approval"] is String else { throw Failure.invalidAsk }
        let ticket = try writer.enqueue(request.line("ask_payload", ask: ask), until: min(until, request.deadline), validation: validation) { [weak self, weak request] result in
            guard let self, let request, self.pending === request else { return }
            switch result {
            case .published: request.events?(request, .payloadPublished)
            case let .failed(reason): self.abort(request); self.finish(request, .failed(.write(reason)))
            }
        }
        request.payload = ticket
        return ticket
    }

    private func commit(_ request: Request, validation: ChildFrameWriter.Validation, until: UInt64) throws {
        guard pending === request, request.ready, request.commit == nil,
              case .published? = request.payload?.publication else { throw Failure.notReady }
        guard now() < request.deadline else { expireBeforeCommit(request); throw Failure.commitTimeout }
        do {
            request.commit = try writer.enqueue(request.line("ask_commit"), atomic: true,
                                                until: min(until, request.deadline), validation: validation) { [weak self, weak request] result in
                guard let self, let request, self.pending === request else { return }
                switch result {
                case let .published(at):
                    self.arm(request, until: at + Self.replyBudget) { $0.finish($1, .failed(.acceptanceUnknown)) }
                case let .failed(reason):
                    self.abort(request)
                    self.finish(request, .failed(.write(reason)))
                }
            }
        } catch {
            abort(request)
            finish(request, .failed(.write(error as? ChildFrameWriter.Failure ?? .io)))
            throw error
        }
    }

    private func arm(_ request: Request, until: UInt64, effect: @escaping (ChildAskTransport, Request) -> Void) {
        let time = now()
        later(until > time ? until - time : 0) { [weak self, weak request] in
            guard let self, let request, self.pending === request else { return }
            if self.now() < until { self.arm(request, until: until, effect: effect) }
            else { effect(self, request) }
        }
    }

    private func expireBeforeCommit(_ request: Request) {
        guard request.commit == nil, now() >= request.deadline else { return }
        abort(request)
        finish(request, .failed(request.ready ? .commitTimeout : .readyTimeout))
    }

    private func abort(_ request: Request) {
        _ = request.payload?.revoke()
        guard case .published? = request.prepare?.revoke() else { return }
        // If prepare was partial, revoke closed its original writer instead.
        // Abort is best effort after a full prepare; without commit the agent
        // cannot admit it and its staged copy expires independently.
        _ = try? writer.enqueue(request.line("ask_abort"), atomic: true)
    }

    private func revoke(_ request: Request, stopIfCommitted: Bool,
                        stopCompletion: @escaping (ChildFrameWriter.Publication) -> Void) -> Revocation {
        if case .published? = request.commit?.revoke() {
            if stopIfCommitted, !request.stopRequested {
                request.stopRequested = true
                do {
                    try writer.enqueue(ChildFrameWriter.line(["type": "stop", "task": request.task]), atomic: true,
                                       closeOnTimeout: true, completion: stopCompletion)
                } catch {
                    writer.close() // fail closed (EOF) if Stop could not be queued
                    later(0) { stopCompletion(.failed(error as? ChildFrameWriter.Failure ?? .io)) }
                }
            }
            return .committed
        }
        if pending === request {
            abort(request)
            // Do not call back inline while App is retiring its task.
            let notify = takeCompletion(request)
            later(0) { notify?(request, .failed(.revoked)) }
        }
        return .notCommitted
    }

    /// EOF/replacement are terminal; a published commit is never retried.
    func channelEnded(recordCommit: (Int) -> Void = { _ in }) {
        writer.close()
        guard let request = pending else { recordCommit(lastCommittedTask); return }
        let outcome: Event
        if case .published? = request.commit?.publication { outcome = .failed(.acceptanceUnknown) }
        else { outcome = .failed(.write(.closed)) }
        let notify = takeCompletion(request)
        recordCommit(lastCommittedTask)
        notify?(request, outcome)
    }

    private func takeCompletion(_ request: Request) -> ((Request, Event) -> Void)? {
        guard pending === request else { return nil }
        if request.disclosure != .none { lastCommittedTask = max(lastCommittedTask, request.task) }
        pending = nil
        defer { request.events = nil }
        return request.events
    }

    private func finish(_ request: Request, _ event: Event) { takeCompletion(request)?(request, event) }
}
