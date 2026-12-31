// From repo root: compile with ChildTransport.swift, then run with an absolute
// path to an already provisioned agent Python (no installs during this test).
import Darwin
import Foundation

@main enum AskWireRegression {
    private struct Check: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    private static func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw Check(message) }
    }

    static func main() throws {
        let args = CommandLine.arguments
        guard args.count == 2, args[1].hasPrefix("/") else { throw Check("expected absolute path to agent Python") }
        let input = Pipe(), output = Pipe(), peer = Process()
        peer.executableURL = URL(fileURLWithPath: args[1])
        peer.arguments = ["-E", "-s", "-B", "agent/test_macos_ask_wire_peer.py"]
        // Run the test binary from a scratch build; do not expose user's HOME or credentials.
        peer.environment = ["HOME": URL(fileURLWithPath: args[0]).deletingLastPathComponent().path,
                            "PATH": "/usr/bin:/bin"]
        peer.standardInput = input
        peer.standardOutput = output
        let writer = ChildFrameWriter(generation: 1, sender: try .pipe(input.fileHandleForWriting))
        defer { writer.close() }
        let fd = output.fileHandleForReading.fileDescriptor
        let flags = fcntl(fd, F_GETFL)
        try require(flags >= 0 && fcntl(fd, F_SETFL, flags | O_NONBLOCK) != -1, "nonblocking stdout pipe")
        try peer.run()
        defer { if peer.isRunning { _ = kill(peer.processIdentifier, SIGKILL) } }

        let asks = ChildAskTransport(writer: writer)
        var replies: [[String: Any]] = [], buffer = Data(), eof = false
        var bytes = [UInt8](repeating: 0, count: 4096)
        func pump() throws {
            guard !eof else { return }
            let count = bytes.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if count < 0 {
                if errno == EINTR || errno == EAGAIN { return }
                throw Check("reading peer stdout: errno \(errno)")
            }
            if count == 0 {
                try require(buffer.isEmpty, "unterminated peer JSONL")
                eof = true
                return
            }
            buffer.append(contentsOf: bytes.prefix(count))
            while let end = buffer.firstIndex(of: 10) {
                guard let message = try JSONSerialization.jsonObject(with: Data(buffer[..<end])) as? [String: Any] else {
                    throw Check("expected peer JSON object")
                }
                buffer.removeSubrange(...end)
                replies.append(message)
                asks.receive(message, from: writer)
            }
        }
        let deadline = DispatchTime.now() + .seconds(10)
        func wait(_ phase: String, until done: () -> Bool) throws {
            while !done() {
                guard DispatchTime.now() < deadline else { throw Check("timeout at \(phase); replies: \(replies)") }
                try pump()
                _ = RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.005))
            }
        }

        let text = "offline\n한글 😀"
        func ask(_ task: Int) -> [String: Any] { ["type": "ask", "task": task, "text": text, "approval": "once"] }
        let validation = ChildFrameWriter.Validation(queue: .global(), live: { true }, withPublicationFence: { $0() })
        func until() -> UInt64 { DispatchTime.now().uptimeNanoseconds + 2_000_000_000 }
        func frame(_ type: String, _ request: ChildAskTransport.Request, id: String? = nil) -> [String: Any] {
            ["type": type, "version": 1, "requestId": id ?? request.requestId, "task": request.task]
        }
        func raw(_ message: [String: Any]) throws {
            _ = try writer.enqueue(ChildFrameWriter.line(message))
        }
        var first: [ChildAskTransport.Event] = [], second: [ChildAskTransport.Event] = [], third: [ChildAskTransport.Event] = []
        let committed = try asks.submit(task: 41) { _, event in first.append(event) }
        try wait("first ready") { !first.isEmpty || eof }
        try require(first == [.ready], "first ready: \(first), wire: \(replies)")
        _ = try committed.publishPayload(ask(41), validation: validation, until: until())
        try wait("first payload") { first.count >= 2 || eof }
        try require(first == [.ready, .payloadPublished] && committed.disclosure == .full, "first payload: \(first)")
        try raw(frame("ask_commit", committed, id: "wrong-request"))
        try committed.requestCommit(validation: validation, until: until())
        try wait("first accepted and fake answer") { (first.count >= 2 && replies.count >= 3) || eof }
        try require(first == [.ready, .payloadPublished, .accepted] && asks.lastCommittedTask == 41, "first events: \(first), wire: \(replies)")
        try require(replies.count >= 3 && replies[2]["task"] as? Int == 41 && replies[2]["text"] as? String == text,
                    "fake answer payload: \(replies)")

        let revoked = try asks.submit(task: 42) { _, event in second.append(event) }
        try wait("second ready") { !second.isEmpty || eof }
        try require(second == [.ready], "second ready: \(second), wire: \(replies)")
        try require(revoked.revoke() == .notCommitted, "second ask unexpectedly committed")
        try require(revoked.disclosure == .none, "pre-payload revoke disclosed data")
        try raw(frame("ask_prepare", revoked))
        try raw(frame("ask_commit", revoked))
        let probe = try writer.enqueue(ChildFrameWriter.line(ask(42))) // legacy replay
        try wait("revocation callback and probe publication") { (second.count >= 2 && probe.publication != nil) || eof }
        guard case .published? = probe.publication else { throw Check("raw replay probe was not written") }
        try require(second == [.ready, .failed(.revoked)], "revocation events: \(second)")
        let postPayload = try asks.submit(task: 43) { _, event in third.append(event) }
        try wait("third ready") { !third.isEmpty || eof }
        try require(third == [.ready], "third ready: \(third)")
        _ = try postPayload.publishPayload(ask(43), validation: validation, until: until())
        try wait("third payload") { third.count >= 2 || eof }
        try require(third == [.ready, .payloadPublished] && postPayload.disclosure == .full, "third payload: \(third)")
        try require(postPayload.revoke() == .notCommitted, "third ask unexpectedly committed")
        try raw(frame("ask_prepare", postPayload))
        try raw(frame("ask_commit", postPayload))
        try raw(ask(43))
        try wait("third revocation") { third.count >= 3 || eof }
        try require(third == [.ready, .payloadPublished, .failed(.revoked)], "third revocation events: \(third)")
        writer.close() // input EOF; allow the adapter to finish and report its assertions via exit status
        try wait("peer EOF and exit") { eof && !peer.isRunning }
        var floor = 0
        asks.channelEnded { floor = $0 }
        try require(peer.terminationReason == .exit && peer.terminationStatus == 0, "peer exit: \(peer.terminationStatus)")
        // Disclosure advances the transport floor even when the commit was revoked.
        try require(floor == 43 && first == [.ready, .payloadPublished, .accepted] && second == [.ready, .failed(.revoked)] && third == [.ready, .payloadPublished, .failed(.revoked)], "late events or incorrect disclosure floor at EOF")
        try require(replies.compactMap { $0["type"] as? String } == ["ask_ready", "ask_accepted", "fixture_answered", "ask_ready", "ask_ready"]
                    && replies.count == 5, "unexpected peer replies: \(replies)")
        print("Offline Swift/Python ask wire checks passed")
    }
}
