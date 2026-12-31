import Foundation
#if !RESUME_TRANSPORT_FIXTURE
import CryptoKit
#endif

#if !RESUME_TRANSPORT_FIXTURE || AUTHORITY_LIFECYCLE_FIXTURE
/// Main-thread ownership of the authority for one accepted job. Retirement
/// callbacks carry a generation and can never revoke a successor generation.
final class ResultAuthorityLifecycle {
    private(set) var current: ResultAuthority?

    @discardableResult func accept(task: Int, uiEpoch: Int, generation: UInt64) -> ResultAuthority {
        invalidateCurrent()
        let authority = ResultAuthority(binding: .init(task: task, job: UUID(), uiEpoch: uiEpoch, generation: generation))
        current = authority
        return authority
    }

    func invalidateCurrent() {
        let old = current
        current = nil
        old?.invalidate()
    }

    func retire(generation: UInt64) {
        guard let authority = current, authority.binding.generation == generation else { return }
        current = nil
        authority.invalidate()
    }
}

/// Called on the Bridge owner thread after admission is disabled. Close may
/// wait for the writer fence; authority is never held while it does so.
enum ChannelRetirement {
    static func run(generation: UInt64, close: () -> Void, retired: (UInt64) -> Void) {
        close()
        retired(generation)
    }
}
#endif

/// Transport seam only: caller must bind validation to the exact task and
/// generation, retain/revoke the ticket on invalidation, and recheck before
/// acting on completion. Publication means a complete write, not receipt.
enum GuardedResumeTransport {
    struct Frame {
        let task: Int
        let generation: UInt64
        let resumeID: String
    }

    @discardableResult static func publish(_ frame: Frame, writer: ChildFrameWriter,
                                           validation: ChildFrameWriter.Validation, until: UInt64,
                                           completion: @escaping (ChildFrameWriter.Publication) -> Void) throws -> ChildFrameWriter.Ticket {
        // Opaque caller-generated identifier: 1...128 printable ASCII bytes,
        // without whitespace. The caller must generate a fresh ID per attempt.
        let id = frame.resumeID.utf8
        guard frame.task > 0, (1...128).contains(id.count),
              id.allSatisfy({ (0x21...0x7e).contains($0) }) else {
            throw ChildFrameWriter.Failure.invalidFrame
        }
        guard writer.generation == frame.generation, writer.isOpen else { throw ChildFrameWriter.Failure.closed }
        return try writer.enqueue(ChildFrameWriter.line(["type": "resume", "task": frame.task, "resume_id": frame.resumeID]),
                                  until: until, validation: validation, completion: completion)
    }
}

#if !RESUME_TRANSPORT_FIXTURE
/// Runs the Python agent and exchanges one JSON object per line with it. Use from the main thread.
final class Bridge {
    // Snapshot this bundle at startup, not a checkout or the latest build directory.
    private static func fingerprint(_ url: URL?) -> String? {
        guard let url, let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
    private static func snapshot() -> BundleFileSnapshot {
        BundleFileSnapshot(executable: fingerprint(Bundle.main.executableURL),
                           agent: fingerprint(Bundle.main.url(forResource: "agent", withExtension: "py")))
    }
    private let loaded = snapshot()
    var buildStatus: String {
        loaded.status(comparedTo: Self.snapshot())
    }
    var connected: Bool { process?.isRunning == true }
    static let home: URL = {
        let mathbong = Bundle.main.url(forResource: "mathbong", withExtension: "enabled") != nil
        return FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support")
            .appending(path: mathbong ? "jjabkydive-mathbong" : "jjabkydive")
    }()

    var onMessage: ([String: Any]) -> Void = { _ in }
    var onExit: () -> Void = {}
    var onRetireGeneration: (UInt64) -> Void = { _ in }
    private var process: Process?
    private var channelValid = false
    private var writer: ChildFrameWriter?
    private var asks: ChildAskTransport?
    private var committedTaskFloor = 0
    private var starting = false
    private var generation: UInt64 = 0
    private var timing = TimingHandshake()
    private var waiting: [(UInt64, (UInt64, [String: Any]?) -> Void)] = []
    private var nativeTiming: (wait: Bool, hold: Bool) {
        // Probe the code loaded into this process, not a source file or bundle on disk.
        let wait = (try? KeyPlan("press_keys", ["keys": [], "leadingWaitMs": 500]))?.leading == 500
        let hold = (try? KeyPlan("press_keys", ["keys": ["a"], "holds": [1]]))?.steps.first?.hold == 1
        return (wait, hold)
    }
    var timingStatus: String {
        guard isCurrent(generation), timing.generation == generation else { return "대기·길게 누르기 · 호환 여부 미확인" }
        if case .supported = timing.state {
            let native = nativeTiming
            return "타이밍 호환 확인 · 대기 \(native.wait ? "지원" : "미지원") · 길게 누르기 \(native.hold ? "지원" : "미지원")"
        }
        return "대기·길게 누르기 · 호환 여부 미확인"
    }

    private var now: UInt64 { DispatchTime.now().uptimeNanoseconds }

    /// Returns on the main thread, at most once, and never starts a replacement
    /// child for a queued ask. The caller performs its final safety checks.
    func prepareAsk(_ callback: @escaping (UInt64, [String: Any]?) -> Void) throws {
        try TaskUI.requireOutbound("ask")
        if !connected { try start() }
        guard isCurrent(generation) else { throw CocoaError(.fileWriteUnknown) }
        let expected = generation
        timing.expire(now: now)
        if case .pending = timing.state {
            waiting.append((expected, callback))
        } else {
            callback(expected, timing.profile(generation: expected, native: nativeTiming))
        }
    }

    func isCurrent(_ expected: UInt64) -> Bool {
        connected && channelValid && generation == expected && writer?.generation == expected && writer?.isOpen == true
    }

    private enum OutboundError: Error { case transactionRequired, reservedFrame }

    // Keep the pre-integration App call compiling but fail closed, even if the
    // production ask lock is accidentally lifted before integration.
    func sendPrepared(_: [String: Any], generation _: UInt64) throws {
        try TaskUI.requireOutbound("ask")
        throw OutboundError.transactionRequired
    }

    /// Call after prepareAsk provides the child generation. Retain the request
    /// for the task lifetime, revoke on every invalidating transition, and
    /// publishPayload after ready with mandatory scoped validation, then call
    /// requestCommit only after full publication with a separate validation.
    /// Events describe transport only; App must ignore callbacks for retired
    /// tasks, including a matching ACK that arrives after Stop.
    @discardableResult func submitPreparedAsk(task: Int, generation expected: UInt64,
                                               events: @escaping (ChildAskTransport.Request, ChildAskTransport.Event) -> Void) throws
        -> ChildAskTransport.Request {
        try TaskUI.requireOutbound("ask")
        guard isCurrent(expected), let asks else { throw ChildFrameWriter.Failure.closed }
        guard task > committedTaskFloor else { throw ChildAskTransport.Failure.invalidAsk }
        return try asks.submit(task: task, events: events)
    }

    /// Result publication only, not Resume admission. App installs the ticket
    /// on the current task in the same main-thread turn and revokes it on any
    /// invalidation. Scoped results supply `validation` for every write
    /// attempt. `until` is absolute monotonic uptime in nanoseconds.
    /// Recheck task/revision before using a success callback.
    /// Pre-queue failures throw; an enqueued frame always settles via callback.
    @discardableResult func publishGuardedResult(_ message: [String: Any], generation expected: UInt64,
                                                  validation: ChildFrameWriter.Validation? = nil, until: UInt64 = .max,
                                                  completion: @escaping (ChildFrameWriter.Publication) -> Void) throws
        -> ChildFrameWriter.Ticket {
        guard message["type"] as? String == "result" else { throw OutboundError.reservedFrame }
        try TaskUI.requireOutbound("result")
        guard isCurrent(expected), let writer else { throw ChildFrameWriter.Failure.closed }
        return try writer.enqueue(ChildFrameWriter.line(message), until: until, validation: validation, completion: completion)
    }

    /// Currently blocked by TaskUI's production resume policy. An eventual
    /// integration must opt in there explicitly, install/revoke the returned
    /// ticket on the task, and fence task/revision/generation in validation.
    /// App supplies a fresh unique resumeID for each attempt: 1...128 printable
    /// ASCII bytes without whitespace; the transport does not enforce uniqueness.
    @discardableResult func publishGuardedResume(task: Int, generation expected: UInt64, resumeID: String,
                                                  validation: ChildFrameWriter.Validation, until: UInt64,
                                                  completion: @escaping (ChildFrameWriter.Publication) -> Void) throws
        -> ChildFrameWriter.Ticket {
        try TaskUI.requireOutbound("resume")
        guard isCurrent(expected), let writer else { throw ChildFrameWriter.Failure.closed }
        return try GuardedResumeTransport.publish(.init(task: task, generation: expected, resumeID: resumeID), writer: writer,
                                                   validation: validation, until: until, completion: completion)
    }

    private func settleWaiting() {
        let callbacks = waiting
        waiting.removeAll()
        for (expected, callback) in callbacks {
            callback(expected, isCurrent(expected) ? timing.profile(generation: expected, native: nativeTiming) : nil)
        }
    }

    private func write(_ message: [String: Any]) throws {
        try TaskUI.requireOutbound(message["type"] as? String)
        guard isCurrent(generation), let writer else { throw ChildFrameWriter.Failure.closed }
        do { try writer.enqueue(ChildFrameWriter.line(message), closeOnTimeout: true) }
        catch {
            // Existing unguarded callers have no per-frame callback. Fail the
            // channel rather than silently continuing after a dropped frame.
            endChannel(notify: false)
            throw error
        }
    }

    func send(_ message: [String: Any]) throws {
        let type = message["type"] as? String ?? ""
        try TaskUI.requireOutbound(type.isEmpty ? nil : type)
        guard type != "ask" else { throw OutboundError.transactionRequired }
        guard type != "resume", !ChildAskTransport.frameTypes.contains(type) else { throw OutboundError.reservedFrame }
        if !connected {
            guard ["warm", "new_chat"].contains(type) else { throw CocoaError(.fileReadUnknown) }
            try start()
        }
        try write(message)
    }

    func quit() {
        process?.terminationHandler = nil
        endChannel(notify: false)
    }

    /// Close only the existing channel that owned an ambiguous result; never
    /// start or affect a replacement generation.
    func retireResultGeneration(_ expected: UInt64) {
        guard generation == expected, channelValid, writer?.generation == expected else { return }
        endChannel(notify: false)
    }

    private func endChannel(notify: Bool) {
        let wasValid = channelValid, oldAsks = asks, ended = generation
        let callbacks = waiting
        waiting.removeAll()
        channelValid = false
        ChannelRetirement.run(generation: ended, close: { _ = writer?.close() }, retired: onRetireGeneration)
        writer = nil
        asks = nil
        timing.invalidate()
        oldAsks?.channelEnded { committedTaskFloor = max(committedTaskFloor, $0) }
        for (expected, callback) in callbacks { callback(expected, nil) }
        if notify && wasValid && generation == ended { onExit() }
    }

    private func start() throws {
        guard !starting else { throw ChildFrameWriter.Failure.closed }
        starting = true
        defer { starting = false }
        guard let script = Bundle.main.url(forResource: "agent", withExtension: "py"),
              let agent = loaded.agent, agent == Self.fingerprint(script) else {
            throw CocoaError(.fileNoSuchFile)
        }
        endChannel(notify: false)
        let process = Process(), stdin = Pipe(), stdout = Pipe()
        let sender = try ChildFrameWriter.Sender.pipe(stdin.fileHandleForWriting)
        guard generation < UInt64.max else { throw ChildFrameWriter.Failure.closed }
        let expected = generation + 1
        let writer = ChildFrameWriter(generation: expected, sender: sender, onClose: { [weak self, weak process] in
            guard let self, let process, self.process === process, self.generation == expected else { return }
            self.endChannel(notify: true)
        })
        process.executableURL = Self.home.appending(path: "venv/bin/python")
        process.arguments = ["-B", script.path]
        process.currentDirectoryURL = Self.home
        process.standardInput = stdin
        process.standardOutput = stdout
        let log = Self.home.appending(path: "agent.log")
        FileManager.default.createFile(atPath: log.path, contents: nil, attributes: [.posixPermissions: 0o600])
        process.standardError = try FileHandle(forWritingTo: log)

        var buffer = Data()
        stdout.fileHandleForReading.readabilityHandler = { [weak self, weak process] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                writer.close()
                return
            }
            buffer.append(data)
            while let end = buffer.firstIndex(of: 10) {
                let line = buffer[buffer.startIndex..<end]
                if let message = try? JSONSerialization.jsonObject(with: line) as? [String: Any] {
                    DispatchQueue.main.async { [weak self, weak process] in
                        guard let self, let process, self.process === process, self.generation == expected,
                              self.writer === writer else { return }
                        // A complete ACK read before EOF may already be queued
                        // on main when the background reader closes the writer.
                        if self.asks?.receive(message, from: writer) == true { return }
                        guard self.isCurrent(expected) else { return }
                        if message["type"] as? String == "timing_hello_ack" {
                            _ = self.timing.receive(message, generation: self.generation, now: self.now)
                            if case .pending = self.timing.state { return }
                            self.settleWaiting()
                            return
                        }
                        self.onMessage(message)
                    }
                }
                buffer.removeSubrange(buffer.startIndex...end)
            }
        }
        // Also fence a dead process whose stdout pipe has not reached EOF yet.
        // If an ACK has not been read/enqueued before close, report unknown.
        process.terminationHandler = { _ in writer.close() }
        do { try process.run() } catch {
            stdout.fileHandleForReading.readabilityHandler = nil
            writer.close()
            throw error
        }
        generation = expected
        self.process = process
        self.writer = writer
        asks = ChildAskTransport(writer: writer)
        channelValid = true
        guard writer.isOpen else {
            endChannel(notify: false)
            throw CocoaError(.fileReadUnknown)
        }
        let nonce = UUID().uuidString
        timing.start(generation: expected, nonce: nonce, now: now)
        do {
            try write(["type": "timing_hello", "handshakeVersion": 1, "nonce": nonce])
        } catch {
            // A broken channel must not deliver an ask to this child.
            endChannel(notify: false)
            throw error
        }
        scheduleTimeout(for: process, generation: expected)
    }

    private func scheduleTimeout(for process: Process, generation expected: UInt64) {
        guard case let .pending(_, until) = timing.state else { return }
        let remaining = until > now ? until - now : 0
        DispatchQueue.main.asyncAfter(deadline: .now() + .nanoseconds(Int(min(remaining, 500_000_000)))) { [weak self, weak process] in
            guard let self, let process, self.process === process, self.isCurrent(expected) else { return }
            self.timing.expire(now: self.now)
            if case .pending = self.timing.state { self.scheduleTimeout(for: process, generation: expected) }
            else { self.settleWaiting() }
        }
    }
}
#endif
