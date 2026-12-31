// From repo root:
// swiftc -swift-version 5 -D RESUME_TRANSPORT_FIXTURE app/Sources/Jjabkydive/ChildTransport.swift app/Sources/Jjabkydive/Bridge.swift app/OfflineTests/ResumeWireRegression.swift -o /tmp/resume-wire && /tmp/resume-wire /absolute/path/to/agent/python
import Darwin
import Foundation

@main enum ResumeWireRegression {
    struct Check: Error { let message: String; init(_ message: String) { self.message = message } }
    static func require(_ value: Bool, _ message: String) throws { if !value { throw Check(message) } }

    static func main() throws {
        let args = CommandLine.arguments
        guard args.count == 2, args[1].hasPrefix("/") else { throw Check("expected absolute Python path") }
        let input = Pipe(), output = Pipe(), peer = Process()
        peer.executableURL = URL(fileURLWithPath: args[1])
        peer.arguments = ["-E", "-s", "-B", "agent/test_macos_resume_wire_peer.py"]
        peer.environment = ["HOME": URL(fileURLWithPath: args[0]).deletingLastPathComponent().path, "PATH": "/usr/bin:/bin"]
        peer.standardInput = input; peer.standardOutput = output
        let writer = ChildFrameWriter(generation: 7, sender: try .pipe(input.fileHandleForWriting))
        defer { writer.close() }
        let fd = output.fileHandleForReading.fileDescriptor, flags = fcntl(output.fileHandleForReading.fileDescriptor, F_GETFL)
        try require(flags >= 0 && fcntl(fd, F_SETFL, flags | O_NONBLOCK) != -1, "nonblocking pipe")
        try peer.run()
        defer { if peer.isRunning { _ = kill(peer.processIdentifier, SIGKILL) } }
        var buffer = Data(), replies: [[String: Any]] = [], eof = false
        var bytes = [UInt8](repeating: 0, count: 4096)
        let deadline = DispatchTime.now() + .seconds(10)
        func pump() throws {
            guard !eof else { return }
            let n = bytes.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if n < 0 { if errno == EAGAIN || errno == EINTR { return }; throw Check("read errno \(errno)") }
            if n == 0 { try require(buffer.isEmpty, "partial JSONL"); eof = true; return }
            buffer.append(contentsOf: bytes.prefix(n))
            while let end = buffer.firstIndex(of: 10) {
                guard let object = try JSONSerialization.jsonObject(with: Data(buffer[..<end])) as? [String: Any] else { throw Check("invalid reply") }
                buffer.removeSubrange(...end); replies.append(object)
            }
        }
        func wait(_ label: String, _ done: () -> Bool) throws {
            while !done() && !eof {
                guard DispatchTime.now() < deadline else { throw Check("timeout \(label): \(replies)") }
                try pump(); _ = RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.005))
            }
            try require(done(), "EOF at \(label): \(replies)")
        }
        func send(_ msg: [String: Any]) throws {
            let ticket = try writer.enqueue(ChildFrameWriter.line(msg))
            try wait("send") { ticket.publication != nil }
            guard case .published? = ticket.publication else { throw Check("send failed") }
        }
        let validation = ChildFrameWriter.Validation(queue: DispatchQueue(label: "resume-validation"), live: { true }, withPublicationFence: { $0() })
        func resume(_ task: Int, _ token: String) throws {
            let ticket = try GuardedResumeTransport.publish(.init(task: task, generation: 7, resumeID: token), writer: writer,
                validation: validation, until: DispatchTime.now().uptimeNanoseconds + 1_000_000_000, completion: { _ in })
            try wait("resume publication") { ticket.publication != nil }
            guard case .published? = ticket.publication else { throw Check("resume failed") }
        }
        func state() throws -> [String: Any] {
            let count = replies.count
            try send(["type": "fixture_state"])
            try wait("state") { replies.count > count }
            let result = replies[count]
            try require(result["type"] as? String == "fixture_state", "unexpected state reply: \(result)")
            return result
        }
        try send(["type": "pause", "task": 7])
        var s = try state()
        try require(s["paused"] as? Bool == true && s["needs_look"] as? Bool == true, "pause: \(s)")
        try resume(8, "wrong")
        s = try state(); try require(s["paused"] as? Bool == true && s["permit"] is NSNull, "wrong task: \(s)")
        try resume(7, "nonce-one")
        try resume(7, "duplicate")
        s = try state(); try require(s["paused"] as? Bool == false && s["permit"] as? String == "nonce-one", "duplicate: \(s)")
        let index = replies.count
        try send(["type": "fixture_look"])
        try wait("call") { replies.count > index }
        let call = replies[index]
        try require(call["type"] as? String == "call" && call["task"] as? Int == 7 && call["tool"] as? String == "look" && (call["args"] as? [String: Any])?.isEmpty == true && call["resume_id"] as? String == "nonce-one", "call: \(call)")
        guard let id = call["id"] as? Int else { throw Check("missing id") }
        try send(["type": "result", "task": 8, "id": id, "ok": true, "screen": "wrong"])
        try send(["type": "result", "task": 7, "id": id + 1, "ok": true, "screen": "wrong"])
        s = try state(); try require(s["needs_look"] as? Bool == true, "wrong result resolved call")
        let done = replies.count
        try send(["type": "result", "task": 7, "id": id, "ok": true, "screen": "app: App\nwindow: Window\n1 text \"fresh\""])
        try wait("provider result") { replies.count > done }
        try require(replies[done]["type"] as? String == "fixture_done" && replies[done]["task"] as? Int == 7, "result: \(replies)")
        try send(["type": "pause", "task": 7])
        try resume(7, "nonce-one")
        s = try state(); try require(s["paused"] as? Bool == true && s["permit"] is NSNull, "old token: \(s)")
        try send(["type": "stop", "task": 7])
        try resume(7, "late")
        s = try state(); try require(s["stopped"] as? Bool == true && s["permit"] is NSNull, "stop: \(s)")
        writer.close()
        try wait("peer exit") { eof && !peer.isRunning }
        try require(peer.terminationReason == .exit && peer.terminationStatus == 0, "peer failed: \(peer.terminationStatus)")
        try require(replies.filter { $0["type"] as? String == "call" }.count == 1, "extra call: \(replies)")
        print("offline Swift/Python resume wire checks passed")
    }
}
