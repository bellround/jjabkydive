import Foundation

/// Runs the Python agent and exchanges one JSON object per line with it. Use from the main thread.
final class Bridge {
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

    func send(_ message: [String: Any]) throws {
        if process?.isRunning != true { try start() }
        var line = try JSONSerialization.data(withJSONObject: message)
        line.append(10)
        try input?.write(contentsOf: line)
    }

    func quit() {
        process?.terminationHandler = nil
        try? input?.close()  // the agent shuts Claude down when its input ends
    }

    private func start() throws {
        guard let script = Bundle.main.url(forResource: "agent", withExtension: "py") else {
            throw CocoaError(.fileNoSuchFile)
        }
        let process = Process(), stdin = Pipe(), stdout = Pipe()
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
            if data.isEmpty { handle.readabilityHandler = nil; return }
            buffer.append(data)
            while let end = buffer.firstIndex(of: 10) {
                let line = buffer[buffer.startIndex..<end]
                if let message = try? JSONSerialization.jsonObject(with: line) as? [String: Any] {
                    DispatchQueue.main.async { self?.onMessage(message) }
                }
                buffer.removeSubrange(buffer.startIndex...end)
            }
        }
        process.terminationHandler = { [weak self] ended in
            DispatchQueue.main.async {
                guard let self, self.process === ended else { return }
                self.process = nil
                self.onExit()
            }
        }
        try process.run()
        self.process = process
        input = stdin.fileHandleForWriting
    }
}
