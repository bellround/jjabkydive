import Foundation

@main
enum UIRegression {
    static let deadline = SubmissionDeadline(2_000)!

    static func stdoutEOF() throws {
        struct FakeProcess {
            var gate = ChildChannelGate(generation: 1)
            var timing = TimingHandshake()
            var pending = 1, failures = 0, writes = 0, childRunning = true

            mutating func begin() { timing.start(generation: gate.generation, nonce: "fresh", now: 0) }
            mutating func eof(_ source: ChildChannelGate, expected: UInt64) {
                // The background reader closes its own gate first; the main
                // callback only settles the matching current process/generation.
                guard source.close(), source.belongs(to: gate, generation: expected) else { return }
                timing.invalidate()
                failures += pending
                pending = 0
            }
            mutating func write() -> Bool {
                do { _ = try gate.attempt { writes += 1; return 1 }; return true } catch { return false }
            }
        }
        var current = FakeProcess()
        current.begin()
        let source = current.gate
        current.eof(source, expected: 1)
        precondition(current.childRunning && current.failures == 1 && current.pending == 0)
        precondition(!current.write() && current.writes == 0)
        precondition(current.timing.profile(generation: 1, native: (true, true)) == nil)
        current.eof(source, expected: 1)
        precondition(current.failures == 1) // no double completion

        var replacement = FakeProcess()
        let old = replacement.gate
        replacement.gate = ChildChannelGate(generation: 2)
        replacement.begin()
        replacement.eof(old, expected: 1)
        precondition(replacement.pending == 1 && replacement.failures == 0 && replacement.gate.isOpen)
        precondition(replacement.write() && replacement.writes == 1)
        precondition(!old.belongs(to: replacement.gate, generation: 2))
    }

    static func stalledWriter() throws {
        let old = ChildChannelGate(generation: 1), replacement = ChildChannelGate(generation: 2)
        let started = DispatchSemaphore(value: 0), closed = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var attempts = 0, failures = 0
        try old.enqueue(Data([1, 2]), attempt: { _, _ in
            lock.lock(); attempts += 1; lock.unlock()
            started.signal()
            return 0 // permanently unwritable, without blocking the syscall
        }, failure: { lock.lock(); failures += 1; lock.unlock() })
        precondition(started.wait(timeout: .now() + 2) == .success)
        DispatchQueue.global().async { old.close(); closed.signal() }
        precondition(closed.wait(timeout: .now() + 2) == .success)
        lock.lock(); let atClose = attempts; lock.unlock()
        Thread.sleep(forTimeInterval: 0.05)
        lock.lock(); let afterClose = attempts, failureCount = failures; lock.unlock()
        precondition(afterClose == atClose && failureCount == 0)
        precondition(!old.belongs(to: replacement, generation: 2) && replacement.isOpen)
        precondition((try? old.attempt { 1 }) == nil)
        let result = try replacement.attempt { 1 }
        precondition(result == 1)
        let delivered = DispatchSemaphore(value: 0)
        try replacement.enqueue(Data([3]), attempt: { _, _ in delivered.signal(); return 1 }, failure: { preconditionFailure() })
        precondition(delivered.wait(timeout: .now() + 2) == .success)

        let timed = ChildChannelGate(generation: 3), failed = DispatchSemaphore(value: 0)
        try timed.enqueue(Data([4]), attempt: { _, _ in 0 }, failure: { failed.signal() })
        precondition(failed.wait(timeout: .now() + 3) == .success)
        precondition(!timed.isOpen && !timed.close())
    }

    static func timingHandshakeAndPendingAsk() {
        let native = (wait: true, hold: true)
        let ack: [String: Any] = ["type": "timing_hello_ack", "handshakeVersion": 1, "nonce": "fresh", "timingProfileVersion": 1]
        var state = TimingHandshake()
        state.start(generation: 1, nonce: "fresh", now: 0)
        precondition(state.profile(generation: 1, native: native) == nil)
        precondition(!state.receive(ack, generation: 0, now: 10)) // old child callback
        precondition(state.receive(ack, generation: 1, now: 20))
        precondition(!state.receive(ack, generation: 1, now: 21)) // duplicate
        let profile = state.profile(generation: 1, native: native)!
        precondition(profile["version"] as? Int == 1 && profile["wait"] as? Bool == true && profile["hold"] as? Bool == true)
        precondition(state.profile(generation: 2, native: native) == nil)
        let restricted = state.profile(generation: 1, native: (wait: true, hold: false))!
        precondition(restricted["wait"] as? Bool == true && restricted["hold"] as? Bool == false)

        for bad: [String: Any] in [
            ["type": "timing_hello_ack", "handshakeVersion": 1, "nonce": "old", "timingProfileVersion": 1],
            ["type": "timing_hello_ack", "handshakeVersion": 1, "nonce": "fresh", "timingProfileVersion": 2],
            ["type": "timing_hello_ack", "handshakeVersion": true, "nonce": "fresh", "timingProfileVersion": 1],
            ["type": "timing_hello_ack", "handshakeVersion": 1, "nonce": "fresh", "timingProfileVersion": 1, "task": 1],
            ["type": "timing_hello_ack", "handshakeVersion": 1, "nonce": "fresh"]
        ] {
            state.start(generation: 2, nonce: "fresh", now: 0)
            precondition(!state.receive(bad, generation: 2, now: 10))
            precondition(state.profile(generation: 2, native: native) == nil)
        }
        state.start(generation: 3, nonce: "fresh", now: 0)
        state.expire(now: 499_999_999)
        if case .pending = state.state {} else { preconditionFailure() }
        state.expire(now: 500_000_000)
        precondition(!state.receive(ack, generation: 3, now: 500_000_000))
        precondition(state.profile(generation: 3, native: native) == nil)
        state.start(generation: 4, nonce: "fresh", now: 0)
        state.invalidate() // write failure or child exit
        precondition(!state.receive(ack, generation: 4, now: 1))

        let guardAsk = PendingAskGuard(task: 7, revision: 8, generation: 9, target: 10)
        func allowed(_ task: Int = 7, _ revision: Int? = 8, _ generation: UInt64 = 9, _ target: Int32? = 10,
                     _ busy: Bool = true, _ paused: Bool = false, _ sent: Bool = false, _ draft: Bool = false,
                     _ valid: Bool = true, _ connected: Bool = true) -> Bool {
            guardAsk.permits(task: task, revision: revision, generation: generation, target: target, busy: busy,
                             paused: paused, sent: sent, draft: draft, captureValid: valid, connected: connected)
        }
        precondition(allowed())
        precondition(!allowed(8) && !allowed(7, nil) && !allowed(7, 9) && !allowed(7, 8, 10))
        precondition(!allowed(7, 8, 9, 11) && !allowed(7, 8, 9, 10, false))
        precondition(!allowed(7, 8, 9, 10, true, true) && !allowed(7, 8, 9, 10, true, false, true))
        precondition(!allowed(7, 8, 9, 10, true, false, false, true))
        precondition(!allowed(7, 8, 9, 10, true, false, false, false, false))
        precondition(!allowed(7, 8, 9, 10, true, false, false, false, true, false))
        var job = TaskUI(id: 7, focused: false)
        var ask = job.ask("wait@500", mode: "once", fields: [:], screen: nil)!
        state.start(generation: 5, nonce: "fresh", now: 0)
        precondition(state.receive(ack, generation: 5, now: 1))
        ask["timingProfile"] = state.profile(generation: 5, native: native)
        precondition(ask["text"] as? String == "wait@500" && (ask["timingProfile"] as? [String: Any])?["wait"] as? Bool == true)
        job.sent = true
        job.pause()
        precondition(!job.permits("look", task: 7) && !TaskUI.allowsOutbound("resume"))
    }

    static func askLock() throws {
        precondition(TaskUI.askLocked && !TaskUI.allowsOutbound("ask"))
        let job = TaskUI(id: 42, focused: false)
        let plain = job.ask("질문", mode: "once", fields: [:], screen: nil)!
        var timed = job.ask("wait@500", mode: "once", fields: ["model": "offline"], screen: "fixture",
                            capture: ["id": "test"], app: "test", window: "test", circled: ["image": "fixture"])!
        timed["timingProfile"] = ["version": 1, "wait": true]
        var fallback = timed
        fallback.removeValue(forKey: "timingProfile")

        var launches = 0, serialized = 0, enqueues = 0, writes = 0
        var pending: [[String: Any]] = []
        func send(_ message: [String: Any], prepared: Bool) throws {
            try TaskUI.requireOutbound(prepared ? "ask" : message["type"] as? String)
            launches += 1
            _ = try JSONSerialization.data(withJSONObject: message)
            serialized += 1
            enqueues += 1
            writes += 1
        }
        func rejected(_ body: () throws -> Void) throws {
            do { try body(); preconditionFailure("locked request admitted") }
            catch TaskUI.OutboundError.locked {}
        }
        var handshake = TimingHandshake()
        handshake.start(generation: 1, nonce: "late", now: 0)
        for message in [plain, timed, fallback] {
            try rejected {
                try TaskUI.requireOutbound("ask")
                pending.append(message)
            }
            try rejected { try send(message, prepared: false) }
            try rejected { try send(message, prepared: true) }
        }
        func settle() throws {
            precondition(pending.isEmpty)
            for message in pending { try send(message, prepared: true) }
            precondition(launches == 0 && serialized == 0 && enqueues == 0 && writes == 0)
        }
        handshake.expire(now: 500_000_000)
        try settle()
        let ack: [String: Any] = ["type": "timing_hello_ack", "nonce": "late", "handshakeVersion": 1, "timingProfileVersion": 1]
        precondition(!handshake.receive(ack, generation: 1, now: 500_000_001))
        try settle()
        handshake.start(generation: 2, nonce: "late", now: 600_000_000)
        precondition(handshake.receive(ack, generation: 2, now: 600_000_001))
        try settle()
        try send(["type": "stop", "task": 42], prepared: false)
        precondition(enqueues == 1 && writes == 1)
    }

    // Protocol-only fixture below the outbound policy; does not model admission.
    static func fakeProcessDelivery() {
        struct Fake {
            var handshake = TimingHandshake(), generation: UInt64 = 1, connected = true, writes: [[String: Any]] = []
            var pending = false
            let native = (wait: true, hold: true)
            mutating func start(_ nonce: String) { handshake.start(generation: generation, nonce: nonce, now: 0) }
            mutating func submit() { precondition(!pending); pending = true }
            mutating func deliver(now: UInt64, task: Int = 1, revision: Int? = 2, target: Int32? = 3,
                                  paused: Bool = false, connected: Bool = true, capture: Bool = true, writeOK: Bool = true) {
                guard pending else { return }
                handshake.expire(now: now)
                if case .pending = handshake.state { return }
                pending = false
                let gate = PendingAskGuard(task: 1, revision: 2, generation: 1, target: 3)
                guard gate.permits(task: task, revision: revision, generation: generation, target: target, busy: true,
                                   paused: paused, sent: false, draft: false, captureValid: capture,
                                   connected: connected && self.connected) else { return }
                guard writeOK else { self.connected = false; handshake.invalidate(); return }
                var message: [String: Any] = ["type": "ask", "text": "wait@500"]
                message["timingProfile"] = handshake.profile(generation: generation, native: native)
                writes.append(message)
            }
        }
        let ack: [String: Any] = ["type": "timing_hello_ack", "handshakeVersion": 1, "nonce": "fresh", "timingProfileVersion": 1]
        var process = Fake()
        process.start("fresh"); process.submit()
        process.deliver(now: 100)
        precondition(process.writes.isEmpty && process.pending)
        precondition(process.handshake.receive(ack, generation: 1, now: 200))
        process.deliver(now: 200); process.deliver(now: 201)
        precondition(process.writes.count == 1 && (process.writes[0]["timingProfile"] as? [String: Any])?["hold"] as? Bool == true)

        var oldAgent = Fake()
        oldAgent.start("fresh"); oldAgent.submit(); oldAgent.deliver(now: 500_000_000)
        precondition(oldAgent.writes.count == 1 && oldAgent.writes[0]["timingProfile"] == nil)
        precondition(!oldAgent.handshake.receive(ack, generation: 1, now: 500_000_001))
        for reason in 0..<6 {
            var cancelled = Fake()
            cancelled.start("fresh"); cancelled.submit()
            precondition(cancelled.handshake.receive(ack, generation: 1, now: 1))
            switch reason {
            case 0: cancelled.deliver(now: 2, task: 2) // stopped/new task
            case 1: cancelled.deliver(now: 2, revision: nil) // pause
            case 2: cancelled.deliver(now: 2, target: 4)
            case 3: cancelled.deliver(now: 2, capture: false)
            case 4: cancelled.generation = 2; cancelled.deliver(now: 2) // child replacement
            default: cancelled.deliver(now: 2, writeOK: false)
            }
            cancelled.deliver(now: 3)
            precondition(cancelled.writes.isEmpty && !cancelled.pending)
        }
    }

    static func timingUnknownAndBundleStatus() {
        let initial = BundleFileSnapshot(executable: "native-a", agent: "agent-a")
        precondition(initial.status(comparedTo: initial) == "시작 시점 대비 번들 파일 변경 없음")
        precondition(!initial.status(comparedTo: initial).contains("재시작 불필요"))
        for changed in [BundleFileSnapshot(executable: "native-b", agent: "agent-a"),
                        BundleFileSnapshot(executable: "native-a", agent: "agent-b")] {
            precondition(initial.status(comparedTo: changed).contains("변경됨"))
            precondition(changed.status(comparedTo: initial).contains("재시작 권장"))
        }
        for unknown in [BundleFileSnapshot(executable: nil, agent: "agent-a"),
                        BundleFileSnapshot(executable: "native-a", agent: nil)] {
            precondition(initial.status(comparedTo: unknown).contains("비교 불가"))
            precondition(unknown.status(comparedTo: initial).contains("비교 불가"))
        }
        precondition(BundleFileSnapshot.scopeNotice.contains("의존성") && BundleFileSnapshot.scopeNotice.contains("제공자"))

        // Mock matching or mismatching advertised claims. Without a negotiated
        // running-process handshake, none may become an ask capability.
        let matching: [String: Any] = ["version": 1, "wait": true, "hold": true]
        let partial: [String: Any] = ["version": 1, "wait": true, "hold": false]
        let incompatible: [String: Any] = ["version": 2, "wait": true, "hold": true]
        for mockedAgent in [matching, partial, incompatible, [:]] {
            let job = TaskUI(id: 33, focused: false)
            let ask = job.ask("질문", mode: "once", fields: ["timingProfile": "unverified"], screen: nil)!
            precondition(!mockedAgent.isEmpty || ask["timingProfile"] == nil)
            precondition(ask["timingProfile"] == nil)
        }
        var paused = TaskUI(id: 33, focused: false)
        paused.sent = true
        paused.pause()
        precondition(TaskUI.pauseNotice.contains("재개할 수 없어") && !paused.permits("look", task: 33))
        precondition(!TaskUI.allowsOutbound("resume") && paused.stopRequest(task: 33) == 33)
    }

    static func submissionDeadlineAndCheckpoint() throws {
        for invalid: Any? in [nil, true, "2000", NSNull(), 0, -1, 2_000.25, Double.infinity, UInt64.max] {
            precondition(SubmissionDeadline(invalid) == nil)
        }
        let wire = try JSONSerialization.jsonObject(with: Data("{\"integer\":2000,\"fraction\":2000.5,\"float\":2000.0,\"exponent\":2e3}".utf8)) as! [String: Any]
        precondition(SubmissionDeadline(wire["integer"])?.milliseconds == 2_000)
        precondition(["fraction", "float", "exponent"].allSatisfy { SubmissionDeadline(wire[$0]) == nil })
        var time: Int64 = 1_999, effects = 0
        let queued = SubmissionDispatch()
        precondition(deadline.isLive(at: time))
        time = 2_000
        precondition(!queued.claim(before: deadline, now: { time }))
        precondition(!queued.perform(before: deadline, now: { time }) { effects += 1 })
        time = 1_999
        precondition(!queued.claim(before: deadline, now: { time }))
        let expiredAtEffect = SubmissionDispatch()
        precondition(expiredAtEffect.claim(before: deadline, now: { time }))
        time = 2_000
        precondition(!expiredAtEffect.perform(before: deadline, now: { time }) { effects += 1 })
        precondition(effects == 0 && expiredAtEffect.attempted)

        var job = TaskUI(id: 31, focused: false)
        job.sent = true
        func done(_ outcome: String, task: Int = 31, source: Int = 31) -> [String: Any] {
            ["type": "done", "task": task, "submission_task": source, "submission": outcome]
        }
        job.recordCompletion(done("message_observed", source: 30))
        job.recordCompletion(done("reply_observed", task: 30))
        precondition(job.evidence.isEmpty)
        job.recordCompletion(done("dispatch_unknown"))
        precondition(job.evidence == "전송 실행 여부 미확인")
        job.recordCompletion(done("attempted_unconfirmed")) // no local claim / ACK
        precondition(job.evidence == "전송 실행 여부 미확인")
        job.recordCompletion(done("not_dispatched"))
        precondition(job.completionNotice(answer: "전송했어!") == "이 작업에서 메시지 전송을 실행하지 않았어.")

        time = 1_999
        precondition(job.submission.claim(before: deadline, now: { time }))
        // A missing ACK adds nothing; a local claim still makes the outcome uncertain.
        job.recordCompletion(["type": "done", "task": 31])
        precondition(job.evidence == "전송 시도 · 결과 미확인")
        job.recordCompletion(done("attempted_unconfirmed"))
        job.recordCompletion(done("not_dispatched"))
        precondition(job.evidence == "전송 시도 · 결과 미확인")
        job.recordCompletion(done("reply_observed")) // claim alone is not evidence of any effect
        precondition(job.evidence == "전송 시도 · 결과 미확인")
        precondition(!job.submission.perform(before: SubmissionDeadline(2_001)!, now: { time }) { effects += 1 })
        precondition(job.submission.perform(before: deadline, now: { time }) {})
        job.recordCompletion(done("message_observed"))
        precondition(job.evidence == "메시지 표시 확인")
        job.recordCompletion(done("reply_observed"))
        job.recordCompletion(done("dispatch_unknown"))
        job.recordCompletion(done("message_observed"))
        precondition(job.completionNotice(answer: "") == "답변 확인")
        job.submission.close()
        precondition(!job.submission.perform(before: deadline, now: { time }) { effects += 1 } && effects == 0)
    }

    static func stopBeforeDispatch() {
        var job = TaskUI(id: 21, focused: false)
        job.sent = true
        // The agent emits this stage before making the native submission call.
        job.recordProgress("전송 시도")
        precondition(job.progressLabel == "전송 준비 중" && job.awaitingSubmissionEvidence)
        job.submission.close()
        precondition(!job.submission.claim(before: deadline, now: { 1_999 })) // dequeued only after Stop
        precondition(job.stopNotice == "멈췄어. · 이 작업에서 메시지 전송을 실행하지 않았어.",
                     "Stopping before native dispatch must not report an attempted send")
        precondition(job.completionNotice(answer: "전송했어!") == "이 작업에서 메시지 전송을 실행하지 않았어.")
    }

    static func stopLifecycle() {
        var active: TaskUI? = TaskUI(id: 22, focused: false)
        active?.sent = true
        precondition(active?.accept(1, task: 22) == true)
        _ = active?.present(["text": "보낼까?", "preview": "[masked]"], id: 1)
        precondition(active?.permitsDecision(1, task: 22) == true)
        precondition(active?.stopNotice == "멈췄어. · 대기 중인 승인을 취소했어.")
        precondition(active?.stopRequest(task: 22) == 22)
        let stoppedApproval = active!.submission
        stoppedApproval.close()
        active = nil
        precondition(!stoppedApproval.claim(before: deadline, now: { 1_999 }))
        precondition(!TaskUI.acceptsCallback(job: active, task: 22))

        active = TaskUI(id: 23, focused: false)
        active?.sent = true
        // The agent can reuse an approval ID in a new process; task ID must still match.
        _ = active?.present(["text": "새 승인"], id: 1)
        precondition(active?.permitsDecision(1, task: 22) == false)
        precondition(active?.permitsDecision(1, task: 23) == true)
        active?.clearApproval()
        precondition(active?.permitsDecision(1, task: 23) == false)
        active?.recordProgress("전송 시도")
        var dispatches = 0
        for _ in 0..<2 where active?.submission.claim(before: deadline, now: { 1_999 }) == true { dispatches += 1 }
        precondition(dispatches == 1)
        precondition(active?.awaitingSubmissionEvidence == true)
        precondition(active?.completionNotice(answer: "전송했어!") == "전송 시도 · 결과 미확인\n다시 보내지 말고 대화창에서 확인해줘.")
        precondition(active?.submission.perform(before: deadline, now: { 1_999 }) {} == true)

        for (progress, expected) in [(nil, "전송 시도 · 결과 미확인"),
                                     ("메시지 표시 확인", "메시지 표시 확인"), ("답변 확인", "답변 확인")] {
            var stopped = active!
            if let progress { stopped.recordProgress(progress) }
            stopped.recordProgress("다른 작업 중")  // does not erase evidence
            stopped.submission.close()
            precondition(stopped.stopNotice == "멈췄어. · " + expected)
            precondition(stopped.awaitingSubmissionEvidence == (progress == nil))
            precondition(stopped.stopRequest(task: 23) == 23 && !stopped.submission.claim(before: deadline, now: { 1_999 }))
        }
        let next = TaskUI(id: 24, focused: false)
        active = next
        // Late call/result, approval, progress, error and done all use the same task guard.
        precondition(!TaskUI.acceptsCallback(job: active, task: 23))
        precondition(!TaskUI.acceptsCallback(job: active, task: 24)) // not yet sent
        active?.sent = true
        precondition(TaskUI.acceptsCallback(job: active, task: 24))
        active?.recordProgress("답변 확인") // confirmation without a native attempt is not evidence
        precondition(active?.evidence.isEmpty == true)
        precondition(active?.completionNotice(answer: "정상 답변") == "정상 답변")
    }

    static func pauseLock() {
        precondition(!TaskUI.allowsOutbound("resume"))
        for type in ["pause", "stop", "result", "reply"] { precondition(TaskUI.allowsOutbound(type)) }
        var job = TaskUI(id: 13, focused: false)
        var preparing = TaskUI(id: 12, focused: false)
        preparing.pause()
        precondition(preparing.stopRequest(task: 12) == nil && preparing.stopNotice.contains("보내지 않았어"))
        precondition(preparing.ask("질문", mode: "once", fields: [:], screen: nil) == nil)
        job.sent = true
        let receiptEpoch = job.epoch
        precondition(job.allowsAutomaticFinish)
        precondition(job.permits("look", task: 13) && job.permitsDelivery(task: 13, receivedEpoch: receiptEpoch))
        job.recordProgress("전송 시도")
        precondition(job.submission.claim(before: deadline, now: { 1_999 }))
        job.pause()
        precondition(!job.allowsAutomaticFinish)
        for tool in ["look", "click", "type_text", "press_key", "own", "events"] { precondition(!job.permits(tool, task: 13)) }
        precondition(!job.permitsDelivery(task: 13, receivedEpoch: receiptEpoch)) // old queued result
        precondition(!job.permitsDelivery(task: 13, receivedEpoch: job.epoch)) // even a new callback
        job.recordProgress("메시지 표시 확인")
        job.recordProgress("답변 확인")
        precondition(job.outcome == "전송 시도 · 결과 미확인")
        precondition(job.stopNotice == "멈췄어. · 전송 시도 · 결과 미확인")
        precondition(job.stopRequest(task: 13) == 13 && job.stopRequest(task: 14) == nil)

        var next = TaskUI(id: 14, focused: false)
        precondition(DraftAction.enter(job: nil, marked: false, shift: false, picked: false, repeating: false) == .submit)
        precondition(next.ask("새 요청", mode: "once", fields: [:], screen: nil)?["task"] as? Int == 14)
        next.sent = true
        precondition(next.allowsAutomaticFinish)
        precondition(!next.permitsDelivery(task: 13, receivedEpoch: receiptEpoch))
        precondition(next.permits("look", task: 14))
        precondition(next.submission.claim(before: deadline, now: { 1_999 }))
        precondition(next.submission.perform(before: deadline, now: { 1_999 }) {})
        next.recordProgress("메시지 표시 확인")
        precondition(next.outcome == "메시지 표시 확인")
        next.pause()
        next.recordProgress("전송 시도")
        precondition(next.stopNotice == "멈췄어. · 메시지 표시 확인")

        var delayedAttempt = TaskUI(id: 15, focused: false)
        delayedAttempt.sent = true
        delayedAttempt.pause()
        delayedAttempt.recordProgress("답변 확인")
        precondition(delayedAttempt.outcome == "결과 미확인")
        delayedAttempt.recordProgress("전송 시도")
        precondition(delayedAttempt.stopNotice == "멈췄어. · 결과 미확인" && !delayedAttempt.submission.claim(before: deadline, now: { 1_999 }))
    }

    static func submissionGuards() {
        var job = TaskUI(id: 11, focused: false)
        func checkBlocked(_ active: TaskUI) {
            // Both Return paths must exit before clearDraft, selection changes or onSend.
            for picked in [false, true] {
                precondition(DraftAction.enter(job: active, marked: false, shift: false, picked: picked, repeating: false) == .keep)
                precondition(DraftAction.enter(job: active, marked: true, shift: false, picked: picked, repeating: false) == .commitMarked)
            }
            precondition(DraftAction.enter(job: active, marked: false, shift: true, picked: false, repeating: false) == .newline)
            precondition(DraftAction.suggestion(job: active) == .keep)
        }
        checkBlocked(job) // preparing
        job.sent = true
        checkBlocked(job)
        job.approval = 9
        checkBlocked(job)
        job.pause()
        checkBlocked(job) // paused Return, stale picked command and mouse-up
        precondition(DraftAction.enter(job: nil, marked: false, shift: false, picked: false, repeating: true) == .keep)
        precondition(DraftAction.enter(job: nil, marked: false, shift: false, picked: false, repeating: false) == .submit)
        precondition(DraftAction.enter(job: nil, marked: true, shift: false, picked: false, repeating: false) == .commitMarked)
        precondition(DraftAction.suggestion(job: nil) == .choose)
    }

    static func lockedEditor() {
        let commands = ["/설정", "/기록", "/게임", "/새대화"]
        for draft in ["/private-note", "/기", "/", "/없음"] {
            precondition(DraftRoute.classify(draft, commands: commands) == .help)
            precondition(DraftRoute.classify(draft, commands: commands, dismissed: true) == .stale)
            precondition(DraftRoute.classify(draft, commands: commands, marked: true) == .stale)
        }
        for text in ["/새대화", "안녕하세요", "한글 조합 중", "/Users/me", "/기록 열어"] {
            for marked in [true, false] {
                precondition(DraftRoute.classify(text, commands: commands, marked: marked) == .locked)
            }
        }
        precondition(DraftRoute.classify("/새대화", commands: []) == .locked)
        for name in ["/기록", "/설정", "/게임"] {
            precondition(DraftRoute.classify(name, commands: commands) == .local)
            precondition(DraftRoute.classify(name, commands: commands, dismissed: true) == .stale)
            precondition(DraftRoute.classify(name, commands: commands, marked: true) == .stale)
        }
        func choose(_ name: String = "/기록", source: String = "/기", editor: String = "/기",
                    dismissed: Bool = false, marked: Bool = false, revision: Int = 2) -> DraftRoute {
            DraftRoute.selection(name, commands: commands, rows: ["/기록", "/새대화", "/private-note"],
                                 source: source, draft: "/기", editor: editor, dismissed: dismissed,
                                 marked: marked, revision: revision, current: 2)
        }
        precondition(choose() == .local && choose("/새대화") == .locked)
        precondition(choose("/private-note") == .stale && choose("/게임") == .stale)
        precondition(choose(source: "/") == .stale && choose(editor: "다른 내용") == .stale)
        precondition(choose(dismissed: true) == .stale && choose(marked: true) == .stale && choose(revision: 1) == .stale)
    }

    static func dismissedCommands() {
        let commands = ["/종료", "/기록", "/설정"]
        for code: UInt16 in [36, 76] {
            precondition(DraftAction.isReturn(code))
            for name in commands {
                var state = SuggestionDismissal()
                var dispatched = [String]()
                func attempt(_ text: String, picked: Bool, marked: Bool = false, revision: Int = 2) {
                    guard DraftAction.isReturn(code) else { return }
                    let action = DraftAction.enter(job: nil, marked: marked, shift: false, picked: picked, repeating: false)
                    let route: DraftRoute
                    switch action {
                    case .choose:
                        route = DraftRoute.selection(text, commands: commands, rows: [text], source: text,
                                                     draft: text, editor: text, dismissed: state.dismissed,
                                                     marked: marked, revision: revision, current: 2)
                    case .submit, .commitMarked:
                        route = DraftRoute.classify(text, commands: commands, dismissed: state.dismissed, marked: marked)
                    default: preconditionFailure()
                    }
                    if route == .local || route == .ask { dispatched.append(text) }
                }
                state.dismiss()
                precondition(!state.edited(from: name, to: name))
                for marked in [false, true] {
                    attempt(name, picked: false, marked: marked)
                    attempt(name, picked: true, marked: marked)
                }
                precondition(state.dismissed && dispatched.isEmpty)
                state.reopen()
                attempt(name, picked: true, revision: 1)
                precondition(dispatched.isEmpty)
                attempt(name, picked: true)
                precondition(dispatched == [name])
                state.dismiss()
                precondition(state.edited(from: name, to: "/"))
                precondition(state.edited(from: "/", to: name))
                attempt(name, picked: false)
                precondition(dispatched == [name, name])
            }
        }
    }

    static func lockedLabels() {
        for first in [false, true] {
            precondition(!RequestLabels.prompt(drawing: first).contains("물어봐"))
            for second in [false, true] {
                for focused in [false, true] {
                    let status = RequestLabels.status(connected: first, game: second, focused: focused)
                    precondition(status == "AI 요청 일시 중단 · 게임 입력 사용 불가")
                }
                let permissions = RequestLabels.permissions(accessibility: first, capture: second)
                precondition(permissions == "손쉬운 사용 \(first ? "허용" : "미허용") · 화면 녹음 \(second ? "허용" : "미허용")")
                let notice = RequestLabels.onboarding(accessibility: first, capture: second, app: "Test")
                precondition((notice == nil) == second)
                if let notice {
                    precondition(notice.contains("AI 요청은 일시 중단") && notice.contains("대비") && !notice.contains("다시 실행"))
                }
            }
        }
        for label in ["모델", "게임 모드", "승인"] { precondition(RequestLabels.preference(label).contains("설정만 저장")) }
    }

    static func main() throws {
        lockedEditor()
        dismissedCommands()
        lockedLabels()
        try stdoutEOF()
        try stalledWriter()
        try askLock()
        timingHandshakeAndPendingAsk()
        fakeProcessDelivery()
        timingUnknownAndBundleStatus()
        try submissionDeadlineAndCheckpoint()
        submissionGuards()
        pauseLock()
        stopBeforeDispatch()
        stopLifecycle()
        var job = TaskUI(id: 7, focused: true)
        let fields = ["model": "game", "window": "never"]
        let path = "Focus / AXTextField", seen = "targetPath: \(path)\n1 text 테스트"
        precondition(job.ask("질문", mode: "once", fields: fields, screen: seen) == nil)
        job.path = path
        precondition(job.ask("질문", mode: "once", fields: fields, screen: nil) == nil)
        precondition(job.ask("질문", mode: "once", fields: fields, screen: "app: wide") == nil)
        let ask = job.ask("질문", mode: "once", fields: fields, screen: seen, app: "never", window: "never", circled: ["image": "never"])!
        precondition(ask["focusOnly"] as? Bool == true && ask["targetPath"] as? String == path)
        let capture: [String: Any] = ["id": "native", "acquisitionComplete": false, "cutReasons": ["byteBudget"]]
        let observed = job.ask("질문", mode: "once", fields: fields, screen: seen, capture: capture)!
        precondition(observed["screen"] as? String == seen && (observed["capture"] as? [String: Any])?["id"] as? String == "native")
        let whole = TaskUI(id: 8, focused: false)
        precondition(whole.ask("질문", mode: "once", fields: fields, screen: nil, capture: capture)?["capture"] == nil)
        precondition((whole.ask("질문", mode: "once", fields: fields, screen: "app: test", capture: capture)?["capture"] as? [String: Any])?["id"] as? String == "native")
        precondition(ask["capabilities"] as? [String] == ["game_input", "focus", "progress"])
        precondition(JSONSerialization.isValidJSONObject(ask) && ["window", "app", "circled", "image"].allSatisfy { ask[$0] == nil })
        precondition(!job.accept(1, task: 7))
        job.sent = true
        precondition(!job.accept(1, task: 6) && job.accept(1, task: 7) && !job.accept(1, task: 7))
        precondition(!job.permits("look", task: 6))
        for tool in ["game_input", "own", "events", "screenshot", "open_app"] { precondition(!job.permits(tool, task: 7)) }
        let full = String(repeating: "한글👨‍👩‍👧‍👧\n", count: 800) + "[masked]"
        let question = job.present(["text": "전송할까?\n---\n\(full)\n---", "preview": full, "target": "대상"], id: 1)
        precondition(question == "전송할까?" && job.preview == full && job.target == "대상" && !job.permits("type_text", task: 7))
        job.expanded = true
        job.pause()
        precondition(!job.expanded && job.preview.isEmpty && job.target.isEmpty && job.approval == nil)
        precondition(job.ask("질문", mode: "once", fields: fields, screen: seen) == nil)
        precondition(!job.permits("type_text", task: 7) && !job.permits("look", task: 7))
        precondition(!job.accept(1, task: 7) && job.accept(2, task: 7))
        precondition(TaskUI.typing(code: 0, pid: 0, command: false, control: false))
        precondition(TaskUI.typing(code: 9, pid: 0, command: true, control: false))
        precondition(!TaskUI.typing(code: 0, pid: 99, command: false, control: false))
        precondition(!TaskUI.typing(code: 0, pid: 0, command: true, control: false))
        precondition(!TaskUI.typing(code: 126, pid: 0, command: false, control: false))
        print("TaskUI offline regressions passed")
    }
}
