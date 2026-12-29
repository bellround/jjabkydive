import Foundation
import CryptoKit
import Darwin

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
    private var process: Process?
    private var input: FileHandle?
    private var channelValid = false
    private var channelGate: ChildChannelGate?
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
        connected && channelValid && generation == expected && channelGate?.generation == expected && channelGate?.isOpen == true
    }

    func sendPrepared(_ message: [String: Any], generation expected: UInt64) throws {
        try TaskUI.requireOutbound("ask")
        guard isCurrent(expected) else { throw CocoaError(.fileWriteUnknown) }
        var safe = message
        safe.removeValue(forKey: "timingProfile")
        timing.expire(now: now)
        safe["timingProfile"] = timing.profile(generation: expected, native: nativeTiming)
        try write(safe)
    }

    private func settleWaiting() {
        let callbacks = waiting
        waiting.removeAll()
        for (expected, callback) in callbacks {
            callback(expected, isCurrent(expected) ? timing.profile(generation: expected, native: nativeTiming) : nil)
        }
    }

    private func write(_ message: [String: Any]) throws {
        // Policy rejection is not a transport failure: leave cleanup available.
        try TaskUI.requireOutbound(message["type"] as? String)
        do {
            var line = try JSONSerialization.data(withJSONObject: message)
            line.append(10)
            guard isCurrent(generation), let input, let gate = channelGate else { throw CocoaError(.fileWriteUnknown) }
            let expected = generation, fd = input.fileDescriptor
            try gate.enqueue(line, attempt: { data, offset in
                let result = data.withUnsafeBytes { bytes in
                    Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), data.count - offset)
                }
                if result < 0 {
                    if errno == EAGAIN || errno == EINTR { return 0 }
                    throw CocoaError(.fileWriteUnknown)
                }
                return result
            }, failure: { [weak self, weak gate] in
                DispatchQueue.main.async {
                    guard let self, let gate, gate.belongs(to: self.channelGate, generation: self.generation),
                          self.generation == expected, self.channelValid else { return }
                    self.channelValid = false
                    self.timing.invalidate()
                    self.settleWaiting()
                    self.onExit()
                }
            })
        } catch {
            channelValid = false
            channelGate?.close()
            timing.invalidate()
            settleWaiting()
            throw error
        }
    }

    func send(_ message: [String: Any]) throws {
        try TaskUI.requireOutbound(message["type"] as? String)
        if !connected {
            guard let type = message["type"] as? String, ["ask", "warm", "new_chat"].contains(type) else { throw CocoaError(.fileReadUnknown) }
            try start()
        }
        guard isCurrent(generation) else { throw CocoaError(.fileWriteUnknown) }
        try write(message)
    }

    func quit() {
        timing.invalidate()
        channelValid = false
        channelGate?.close()
        settleWaiting()
        process?.terminationHandler = nil
        try? input?.close()  // the agent shuts Claude down when its input ends
    }

    private func start() throws {
        guard let script = Bundle.main.url(forResource: "agent", withExtension: "py"),
              let agent = loaded.agent, agent == Self.fingerprint(script) else {
            throw CocoaError(.fileNoSuchFile)
        }
        channelValid = false
        channelGate?.close()
        timing.invalidate()
        settleWaiting()
        let process = Process(), stdin = Pipe(), stdout = Pipe()
        let fd = stdin.fileHandleForWriting.fileDescriptor
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) != -1,
              fcntl(fd, F_SETNOSIGPIPE, 1) != -1 else { throw CocoaError(.fileWriteUnknown) }
        let expected = generation &+ 1
        let gate = ChildChannelGate(generation: expected)
        process.executableURL = Self.home.appending(path: "venv/bin/python")
        process.arguments = ["-B", script.path]
        process.currentDirectoryURL = Self.home
        process.standardInput = stdin
        process.standardOutput = stdout
        let log = Self.home.appending(path: "agent.log")
        FileManager.default.createFile(atPath: log.path, contents: nil, attributes: [.posixPermissions: 0o600])
        process.standardError = try FileHandle(forWritingTo: log)

        var buffer = Data()
        stdout.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                guard gate.close() else { return }
                DispatchQueue.main.async { [weak self, weak process] in
                    guard let self, let process, self.process === process, self.generation == expected, self.channelValid,
                          gate.belongs(to: self.channelGate, generation: self.generation) else { return }
                    self.channelValid = false
                    self.timing.invalidate()
                    self.settleWaiting()
                    self.onExit()
                }
                return
            }
            buffer.append(data)
            while let end = buffer.firstIndex(of: 10) {
                let line = buffer[buffer.startIndex..<end]
                if let message = try? JSONSerialization.jsonObject(with: line) as? [String: Any] {
                    DispatchQueue.main.async { [weak process] in
                        guard let self, let process, self.process === process, self.generation == expected,
                              gate.belongs(to: self.channelGate, generation: self.generation), self.isCurrent(expected) else { return }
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
        process.terminationHandler = { [weak self] ended in
            DispatchQueue.main.async {
                guard let self, self.process === ended, self.generation == expected,
                      gate.belongs(to: self.channelGate, generation: self.generation) else { return }
                let notify = self.channelValid
                gate.close()
                self.process = nil
                self.input = nil
                self.channelValid = false
                self.timing.invalidate()
                self.settleWaiting()
                if notify { self.onExit() }
            }
        }
        try process.run()
        generation = expected
        self.process = process
        input = stdin.fileHandleForWriting
        channelGate = gate
        channelValid = true
        guard gate.isOpen else {
            channelValid = false
            timing.invalidate()
            throw CocoaError(.fileReadUnknown)
        }
        let nonce = UUID().uuidString
        timing.start(generation: expected, nonce: nonce, now: now)
        do {
            try write(["type": "timing_hello", "handshakeVersion": 1, "nonce": nonce])
        } catch {
            // A broken channel must not deliver an ask to this child.
            input = nil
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
