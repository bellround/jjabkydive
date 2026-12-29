import Foundation

@main
enum HistoryRegression {
    static func row(_ kind: String, _ text: Any, task: Any? = nil, time: Any = 1) throws -> Data {
        var object: [String: Any] = ["time": time, "kind": kind, "text": text]
        object["task"] = task
        return try JSONSerialization.data(withJSONObject: object) + Data([10])
    }

    static func evidence(_ status: String, origin: Any = 7, task: Any? = nil) throws -> Data {
        let json = try JSONSerialization.data(withJSONObject: ["submission": status, "submission_task": origin, "extra": "UNTRUSTED"])
        return try row("submission", String(decoding: json, as: UTF8.self), task: task)
    }

    static func redaction() throws {
        let draft = "password:\nFICTIONAL_VALUE"
        let examples = [draft, "inline password=FICTIONAL_VALUE end", "api_key = 'FICTIONAL_VALUE with spaces'",
                        "Authorization: Bearer FICTIONAL_VALUE", "Bearer FICTIONAL_VALUE", "token: FICTIONAL_VALUE",
                        "https://user:FICTIONAL_VALUE@example.invalid/path", "https://example.invalid/?access_token=FICTIONAL_VALUE",
                        "{\"secret\":\"FICTIONAL_VALUE\"}", "비밀번호: FICTIONAL_VALUE", "sk-FICTIONAL_VALUE",
                        "cookie: session=FICTIONAL_VALUE", "-----BEGIN PRIVATE KEY-----\nFICTIONAL_VALUE\n-----END PRIVATE KEY-----"]
        for sample in examples {
            let copy = HistoryText.sanitized(sample)
            precondition(!copy.contains("FICTIONAL_VALUE") && copy.contains("[masked]"))
            for kind in ["ask", "did", "failed", "refused", "said", "error", "stopped"] {
                let entries = Entry.parse(try row(kind, sample))
                precondition(entries.count == 1 && entries[0].text == copy)
                precondition(entries.compactMap(\.recall) == (kind == "ask" ? [copy] : []))
            }
        }
        precondition(draft == "password:\nFICTIONAL_VALUE")
        precondition(HistoryText.sanitized("오늘 일정 알려줘 👋") == "오늘 일정 알려줘 👋")

        var assignments = [
            ("password:\n\nFICTIONAL_VALUE\nkeep", "password:\n\n[masked]\nkeep"),
            ("password:\nFICTIONAL FIRST_SECOND\nkeep", "password:\n[masked]\nkeep"),
            ("secret: \"FIRST\nFICTIONAL_SECOND\" keep", "secret: [masked]\n keep"),
            ("password:\t\r\n \t\r\n FICTIONAL FIRST_SECOND\r\nkeep", "password:\t\r\n \t\r\n [masked]\r\nkeep"),
            ("secret: \"FIRST\\\"\r\nFICTIONAL_SECOND\" keep", "secret: [masked]\r\n keep"),
            ("secret value='FIRST\\'\nFICTIONAL_SECOND' keep", "secret value=[masked]\n keep"),
            ("secret=\"FIRST\\\"\nFICTIONAL_SECOND\\", "secret=[masked]\n"),
            ("secret='FIRST\\'\r\nFICTIONAL_SECOND", "secret=[masked]\r\n"),
            ("Authorization: Bearer\r\n\tFICTIONAL_TOKEN", "Authorization: [masked]\r\n"),
            ("Authorization: Bearer FICTIONAL_TOKEN\r\nkeep", "Authorization: [masked]\r\nkeep")
        ]
        for lineBreak in ["\n", "\r\n"] {
            for scheme in ["Bearer", "bAsIc"] {
                assignments.append(("Authorization: \(scheme) \t\(lineBreak)\tFICTIONAL_TOKEN\(lineBreak)keep",
                                    "Authorization: [masked]\(lineBreak)\(lineBreak)keep"))
                assignments.append(("Authorization: \(scheme)\(lineBreak) \t\(lineBreak) FICTIONAL_TOKEN\(lineBreak)keep",
                                    "Authorization: [masked]\(lineBreak)\(lineBreak)\(lineBreak)keep"))
            }
            for label in ["session_id", "session-id", "sessionid"] {
                let prefix = "\(label):\(lineBreak) \t\(lineBreak)\t"
                assignments.append((prefix + "FICTIONAL_TOKEN" + lineBreak + "keep",
                                    prefix + "[masked]" + lineBreak + "keep"))
            }
        }
        for (sample, expected) in assignments {
            let entries = Entry.parse(try row("ask", sample) + row("said", sample))
            precondition(entries.map(\.text) == [expected, expected])
            precondition(entries.compactMap(\.recall) == [expected])
            precondition(HistoryText.sanitized(sample) == expected && HistoryText.sanitized(expected) == expected)
        }
    }

    static func outcomes() throws {
        for (status, label) in [("dispatch_unknown", "전송 실행 여부 미확인"), ("not_dispatched", "전송 실행 안 함"),
                                ("attempted_unconfirmed", "전송 시도 · 결과 미확인"), ("message_observed", "메시지 표시 확인"),
                                ("reply_observed", "답변 확인")] {
            let current = Entry.parse(try evidence(status, task: 7))
            precondition(current == [Entry(time: 1, kind: .submission, text: label)] && current[0].recall == nil)
            let carried = Entry.parse(try evidence(status, task: 8))
            precondition(carried.map(\.text) == ["이전 작업 기록 · " + label])
            let legacy = Entry.parse(try evidence(status))
            precondition(legacy.map(\.text) == ["과거 기록 · " + label])
        }
        var data = try row("said", "unrelated") + row("ask", "질문") + row("said", "전송 완료")
        data += try row("time", "{}") + row("error", "오류") + evidence("dispatch_unknown")
        data += try row("ask", "다음") + row("said", "another", task: 9) + evidence("not_dispatched", task: 7)
        data += try row("ask", "계속", task: 8) + row("said", "wrong", task: 8) + evidence("reply_observed", task: 8)
        data += try row("said", "last")
        let parsed = Entry.parse(data)
        precondition(parsed.filter { $0.kind == .said }.map(\.text) == ["unrelated", "another", "last"])
        precondition(parsed.compactMap(\.recall) == ["질문", "다음", "계속"] && parsed.contains { $0.text == "오류" })
    }

    static func files() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: folder) }
        var data = try row("ask", "first")
        data += Data("null\n[]\n{bad\n".utf8) + Data([0xff, 0xfe, 10])
        for invalid: Any in [true, "1", NSNull(), [], [:]] {
            data += try row("ask", "bad", time: invalid) + row("ask", "bad", task: invalid)
            data += try evidence("message_observed", origin: invalid)
        }
        for invalid: Any in [true, NSNull(), 42, [], [:]] { data += try row("ask", invalid) }
        data += try evidence("forged") + row("submission", "not JSON") + row("ask", "second")
        let first = folder.appendingPathComponent("2026-12-24.jsonl")
        let third = folder.appendingPathComponent("2026-12-27.jsonl")
        try data.write(to: first)
        try fm.createDirectory(at: folder.appendingPathComponent("2026-12-25.jsonl"), withIntermediateDirectories: false)
        try fm.createSymbolicLink(at: folder.appendingPathComponent("2026-12-26.jsonl"), withDestinationURL: folder.appendingPathComponent("missing"))
        try row("ask", "third").write(to: third)
        var reader = HistoryReader()
        precondition(reader.reload(folder)?.map(\.text) == ["first", "second", "third"])
        try row("ask", "recovered").write(to: first)
        precondition(reader.reload(folder)?.compactMap(\.recall) == ["recovered", "third"])
        let previous = try row("ask", "midnight") + row("said", "conflicting")
        try previous.write(to: folder.appendingPathComponent("2026-12-30.jsonl"))
        try evidence("dispatch_unknown").write(to: folder.appendingPathComponent("2026-12-31.jsonl"))
        let partial = reader.reload(folder) { url in
            if url.lastPathComponent == third.lastPathComponent { throw CocoaError(.fileReadNoPermission) }
            return try Data(contentsOf: url)
        }
        precondition(partial?.map(\.text) == ["recovered", "midnight", "과거 기록 · 전송 실행 여부 미확인"])
        precondition(reader.reload(folder)?.compactMap(\.recall) == ["recovered", "third", "midnight"])
    }

    static func attribution() throws {
        let matching = try row("ask", "질문", task: 3) + row("said", "conflicts", task: 3)
        let unrelated = try row("said", "keep task 12", task: 12)
        let checkpoint = try evidence("not_dispatched", origin: 3, task: 3)
        let invalidAsk = try row("ask", NSNull(), task: 3)
        let said: (Data) -> [String] = { Entry.parse($0).filter { $0.kind == .said }.map(\.text) }
        precondition(said(matching + unrelated + checkpoint) == ["keep task 12"])
        precondition(said(matching + unrelated + invalidAsk + checkpoint) == ["conflicts", "keep task 12"])
        let ambiguous = try row("ask", "legacy") + row("said", "one") + row("said", "two")
        precondition(said(ambiguous + checkpoint) == ["one", "two"])

        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: folder) }
        try (matching + unrelated).write(to: folder.appendingPathComponent("2026-12-29.jsonl"))
        let middle = folder.appendingPathComponent("2026-12-30.jsonl")
        let last = folder.appendingPathComponent("2026-12-31.jsonl")
        try checkpoint.write(to: last)
        var reader = HistoryReader()
        precondition(reader.reload(folder)?.filter { $0.kind == .said }.map(\.text) == ["conflicts", "keep task 12"])
        try invalidAsk.write(to: middle)
        let unreadable = reader.reload(folder) { url in
            if url.lastPathComponent == middle.lastPathComponent { throw CocoaError(.fileReadNoPermission) }
            return try Data(contentsOf: url)
        }
        precondition(unreadable?.filter { $0.kind == .said }.map(\.text) == ["conflicts", "keep task 12"])
        precondition(reader.reload(folder)?.filter { $0.kind == .said }.map(\.text) == ["conflicts", "keep task 12"])
        try (matching + unrelated).write(to: middle)
        try fm.removeItem(at: folder.appendingPathComponent("2026-12-29.jsonl"))
        precondition(reader.reload(folder)?.filter { $0.kind == .said }.map(\.text) == ["keep task 12"])
    }

    static func main() throws {
        try redaction()
        try outcomes()
        try files()
        try attribution()
        print("Synthetic history parser and recall regressions passed")
    }
}
