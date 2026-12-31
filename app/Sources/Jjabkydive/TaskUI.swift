import Foundation
import CoreFoundation

/// Fingerprints compare only files in the current bundle. They do not inspect
/// the checkout, dependencies, provider, or a previously running process.
struct BundleFileSnapshot: Equatable {
    let executable: String?
    let agent: String?

    var known: Bool { executable != nil && agent != nil }

    func status(comparedTo disk: Self) -> String {
        guard known, disk.known else { return "시작 시점 대비 번들 파일 비교 불가" }
        return self == disk ? "시작 시점 대비 번들 파일 변경 없음" : "시작 시점 대비 번들 파일 변경됨 · 재시작 권장"
    }

    static let scopeNotice = "번들 실행 파일·agent.py만 비교 · 소스·의존성·제공자 미확인"
}

/// One instance per child, shared with its stdout reader. Closing an old
/// child's instance cannot change the replacement child's gate.
final class ChildChannelGate {
    private let lock = NSLock()
    private var open = true
    private var queuedBytes = 0
    private let queue = DispatchQueue(label: "child-channel-writer")
    let generation: UInt64
    init(generation: UInt64) { self.generation = generation }
    var isOpen: Bool { lock.lock(); defer { lock.unlock() }; return open }
    func belongs(to current: ChildChannelGate?, generation: UInt64) -> Bool {
        self === current && self.generation == generation
    }
    @discardableResult func close() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard open else { return false }
        open = false
        return true
    }

    /// The attempt must be a single nonblocking operation. Admission and that
    /// operation are atomic with close; waiting and retries never hold the lock.
    func attempt(_ body: () throws -> Int) throws -> Int {
        lock.lock(); defer { lock.unlock() }
        guard open else { throw CocoaError(.fileWriteUnknown) }
        return try body()
    }

    func enqueue(_ data: Data, attempt write: @escaping (Data, Int) throws -> Int,
                 failure: @escaping () -> Void) throws {
        lock.lock()
        guard open, data.count <= 8_388_608 - queuedBytes else {
            lock.unlock()
            throw CocoaError(.fileWriteUnknown)
        }
        queuedBytes += data.count
        lock.unlock()
        queue.async {
            defer {
                self.lock.lock(); self.queuedBytes -= data.count; self.lock.unlock()
            }
            let deadline = DispatchTime.now().uptimeNanoseconds + 1_000_000_000
            var offset = 0
            do {
                while offset < data.count {
                    guard DispatchTime.now().uptimeNanoseconds < deadline else { throw CocoaError(.fileWriteUnknown) }
                    let count = try self.attempt { try write(data, offset) }
                    guard count >= 0, count <= data.count - offset else { throw CocoaError(.fileWriteUnknown) }
                    if count == 0 { Thread.sleep(forTimeInterval: 0.01) }
                    else { offset += count }
                }
            } catch {
                if self.close() { failure() }
            }
        }
    }
}

/// Main-thread handshake reducer. Timestamps use a monotonic clock.
struct TimingHandshake {
    enum State: Equatable { case idle, pending(nonce: String, until: UInt64), supported, unknown }
    private(set) var generation: UInt64 = 0
    private(set) var state: State = .idle

    mutating func start(generation: UInt64, nonce: String, now: UInt64) {
        self.generation = generation
        state = .pending(nonce: nonce, until: now &+ 500_000_000)
    }

    mutating func invalidate() { state = .unknown }

    mutating func expire(now: UInt64) {
        if case let .pending(_, until) = state, now >= until { state = .unknown }
    }

    mutating func receive(_ message: [String: Any], generation: UInt64, now: UInt64) -> Bool {
        guard self.generation == generation, case let .pending(nonce, until) = state else { return false }
        guard now < until else { state = .unknown; return false }
        func one(_ value: Any?) -> Bool {
            guard let n = value as? NSNumber, CFGetTypeID(n) == CFNumberGetTypeID(),
                  ["c", "s", "i", "l", "q", "C", "S", "I", "L", "Q"].contains(String(cString: n.objCType)) else { return false }
            return n.stringValue == "1"
        }
        guard Set(message.keys) == ["type", "handshakeVersion", "nonce", "timingProfileVersion"],
              message["type"] as? String == "timing_hello_ack", message["nonce"] as? String == nonce,
              one(message["handshakeVersion"]), one(message["timingProfileVersion"]) else { state = .unknown; return false }
        state = .supported
        return true
    }

    func profile(generation: UInt64, native: (wait: Bool, hold: Bool)) -> [String: Any]? {
        guard generation == self.generation, state == .supported, native.wait || native.hold else { return nil }
        return ["version": 1, "wait": native.wait, "hold": native.hold]
    }
}

struct PendingAskGuard {
    let task: Int, revision: Int
    let generation: UInt64
    let target: Int32?
    func permits(task: Int, revision: Int?, generation: UInt64, target: Int32?, busy: Bool,
                 paused: Bool, sent: Bool, draft: Bool, captureValid: Bool, connected: Bool) -> Bool {
        self.task == task && self.revision == revision && self.generation == generation && self.target == target
            && busy && !paused && !sent && !draft && captureValid && connected
    }
}

/// Main-thread admission state. The fixture uses the same transitions with an
/// inert transaction; production retains the exact ChildAskTransport.Request.
final class AskLifecycle<Transaction: AnyObject> {
    struct Target: Equatable {
        let revision: Int, epoch: Int
        let pid: Int32
    }

    enum Outcome: Equatable { case unsent, partialDisclosure, fullDisclosure, acceptanceUnknown, accepted }
    enum Disclosure { case none, partial, full }
    private enum Phase: Equatable { case capturing, preparing, staged, validating, publishing, committing, accepted, retired }
    private var phase = Phase.capturing
    private(set) var target: Target?
    private(set) var generation: UInt64?
    private(set) var transaction: Transaction?
    let task: Int
    let original: String
    private let editorRevision: Int

    init(task: Int, original: String, editorRevision: Int) {
        self.task = task
        self.original = original
        self.editorRevision = editorRevision
    }

    var accepted: Bool { phase == .accepted }
    var canRetarget: Bool { phase == .capturing }

    func prepare(_ target: Target) -> Bool {
        guard phase == .capturing else { return false }
        self.target = target
        phase = .preparing
        return true
    }

    func stage(_ request: Transaction, task: Int, generation: UInt64, expected: UInt64) -> Bool {
        guard phase == .preparing, task == self.task, generation == expected else { return false }
        self.generation = generation
        transaction = request
        phase = .staged
        return true
    }

    func matches(_ request: Transaction, task: Int, generation: UInt64) -> Bool {
        phase != .retired && transaction === request && self.task == task && self.generation == generation
    }

    func ready(_ request: Transaction) -> Bool {
        guard phase == .staged, transaction === request else { return false }
        phase = .validating
        return true
    }

    func publish(_ request: Transaction, live: Target?, captureValid: Bool) -> Bool {
        guard phase == .validating, transaction === request, live == target, captureValid else { return false }
        phase = .publishing
        return true
    }

    func payloadPublished(_ request: Transaction, live: Target?) -> Bool {
        guard phase == .publishing, transaction === request, live == target else { return false }
        phase = .committing
        return true
    }

    // Compatibility for older offline lifecycle checks.
    func commit(_ request: Transaction, live: Target?, captureValid: Bool) -> Bool {
        publish(request, live: live, captureValid: captureValid) && payloadPublished(request, live: live)
    }

    func accept(_ request: Transaction, live: Target?, job: inout TaskUI) -> Bool {
        guard phase == .committing, transaction === request, live == target,
              job.id == task, !job.sent, !job.paused else { return false }
        phase = .accepted
        job.sent = true
        return true
    }

    /// Obtain publication evidence synchronously before mutating Safety or
    /// retiring this task. The transport call must not deliver inline events.
    func retire(disclosure: (Transaction) -> Disclosure = { _ in .none }, revoke: (Transaction) -> Bool) -> Outcome {
        precondition(phase != .retired)
        let published = transaction.map(revoke) ?? false
        let disclosed = transaction.map(disclosure) ?? .none
        let outcome: Outcome
        if accepted { outcome = .accepted }
        else if published { outcome = .acceptanceUnknown }
        else {
            switch disclosed {
            case .none: outcome = .unsent
            case .partial: outcome = .partialDisclosure
            case .full: outcome = .fullDisclosure
            }
        }
        phase = .retired
        transaction = nil
        return outcome
    }

    func restore(_ outcome: Outcome, editorRevision: Int, hasDraft: Bool) -> String? {
        guard outcome == .unsent, self.editorRevision == editorRevision, !hasDraft else { return nil }
        return original
    }
}

struct SubmissionDeadline {
    let milliseconds: Int64

    init?(_ value: Any?) {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFNumberGetTypeID(),
              ["c", "s", "i", "l", "q", "C", "S", "I", "L", "Q"].contains(String(cString: number.objCType)),
              let milliseconds = Int64(number.stringValue), milliseconds > 0,
              milliseconds <= 9_007_199_254_740_991 else { return nil }
        self.milliseconds = milliseconds
    }

    static func now() -> Int64 { Int64((Date().timeIntervalSince1970 * 1_000).rounded(.down)) }

    func isLive(at now: Int64) -> Bool { now < milliseconds }
}

struct SuggestionDismissal {
    private(set) var dismissed = false

    mutating func dismiss() { dismissed = true }
    mutating func edited(from old: String, to new: String) -> Bool {
        guard !old.utf8.elementsEqual(new.utf8) else { return false }
        dismissed = false
        return true
    }
    mutating func reopen() { dismissed = false }
}

/// A prefix match populates the list; only an exact command may consume the editor.
enum DraftRoute: Equatable {
    case local, help, locked, ask, stale

    static func isSlash(_ text: String) -> Bool {
        text.hasPrefix("/") && !text.dropFirst().contains(where: { $0 == "/" || $0.isWhitespace })
    }

    static func classify(_ text: String, commands: [String], dismissed: Bool = false, marked: Bool = false) -> Self {
        if dismissed && isSlash(text) { return .stale }
        if TaskUI.askLocked && text == "/새대화" { return .locked }
        if commands.contains(text) { return marked ? .stale : .local }
        if isSlash(text) { return marked ? .stale : .help }
        return TaskUI.askLocked ? .locked : .ask
    }

    static func selection(_ name: String, commands: [String], rows: [String], source: String?, draft: String,
                          editor: String, dismissed: Bool, marked: Bool, revision: Int, current: Int) -> Self {
        guard !dismissed, !marked, revision == current, let source, isSlash(source),
              source.utf8.elementsEqual(draft.utf8), draft.utf8.elementsEqual(editor.utf8),
              rows.contains(name) else { return .stale }
        let route = classify(name, commands: commands)
        return route == .local || route == .locked ? route : .stale
    }
}

enum RequestLabels {
    static let locked = "AI 요청 일시 중단"
    static let notice = "AI 요청은 일시적으로 사용할 수 없어. 입력한 내용은 그대로 남아 있어."
    static let acceptanceUnknown = "요청이 접수됐는지 확인하지 못했어. 다시 보내지 말고 대화창에서 확인해줘."
    static let disclosed = "요청 또는 화면의 일부가 에이전트에 전달됐어. 접수되지는 않았지만 다시 보내기 전에 확인해줘."

    static func prompt(drawing: Bool) -> String {
        if TaskUI.askLocked { return drawing ? "화면에 그리는 중 · Esc로 종료" : "명령을 입력해 줘 · /기록 · /설정" }
        return drawing ? "화면에 그리고 물어봐" : "무엇을 도와줄까?"
    }

    static func preference(_ title: String) -> String { TaskUI.askLocked ? title + " · 설정만 저장" : title }

    static func status(connected: Bool, game: Bool, focused: Bool) -> String {
        if TaskUI.askLocked { return locked + " · 게임 입력 사용 불가" }
        return "에이전트 \(connected ? "연결됨" : "연결 대기") · 게임 입력 \(game && !focused ? "켜짐" : "꺼짐")"
    }

    static func permissions(accessibility: Bool, capture: Bool) -> String {
        let missing = TaskUI.askLocked ? "미허용" : "필요"
        return "손쉬운 사용 \(accessibility ? "허용" : missing) · 화면 녹음 \(capture ? "허용" : missing)"
    }

    static func onboarding(accessibility: Bool, capture: Bool, app: String) -> String? {
        guard !accessibility || !capture else { return nil }
        if TaskUI.askLocked {
            guard !capture else { return nil }
            return "AI 요청은 일시 중단 중이야. 화면 녹음 권한은 입력창의 배경 대비 자동 조절에만 쓰여. 권한 없이도 기록과 그리기를 쓸 수 있어."
        }
        return "화면을 보고 조작하려면 시스템 설정 > 개인정보 보호 및 보안에서 '손쉬운 사용'과 '화면 및 시스템 오디오 녹음'에 \(app)를 켜줘. 켠 다음 앱을 다시 실행해줘."
    }
}

/// Decide before touching the editor, including for a row click queued before a task began.
enum DraftAction: Equatable {
    case keep, commitMarked, newline, submit, choose

    static func isReturn(_ code: UInt16) -> Bool { code == 36 || code == 76 }

    static func suggestion(job: TaskUI?) -> Self { job == nil ? .choose : .keep }

    static func enter(job: TaskUI?, marked: Bool, shift: Bool, picked: Bool, repeating: Bool) -> Self {
        // Keep the idle slash menu's single-Return shortcut for Korean commands.
        if job == nil, picked, !shift, !repeating { return .choose }
        if marked { return .commitMarked }
        if shift { return .newline }
        guard job == nil, !repeating else { return .keep }
        return .submit
    }
}

/// Shared only between the main thread and the native action queue. A claim
/// means dispatch may have happened, not that input landed or was delivered.
final class SubmissionDispatch {
    private let lock = NSLock()
    private var claimed = false, closed = false
    private var claimedDeadline: Int64?, effectStarted = false

    var attempted: Bool { lock.lock(); defer { lock.unlock() }; return claimed }
    var beganEffect: Bool { lock.lock(); defer { lock.unlock() }; return effectStarted }

    func claim(before deadline: SubmissionDeadline, now: () -> Int64 = SubmissionDeadline.now) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !closed, !claimed else { return false }
        guard deadline.isLive(at: now()) else { closed = true; return false }
        claimed = true
        claimedDeadline = deadline.milliseconds
        return true
    }

    /// Called after potentially slow AX checks, immediately around the effect.
    func perform(before deadline: SubmissionDeadline, now: () -> Int64 = SubmissionDeadline.now, _ effect: () -> Void) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !closed, claimedDeadline == deadline.milliseconds, !effectStarted else { return false }
        guard deadline.isLive(at: now()) else { closed = true; return false }
        effectStarted = true
        effect()
        return true
    }

    func close() {
        lock.lock(); defer { lock.unlock() }
        closed = true
    }

    func rejectUnclaimed() {
        lock.lock(); defer { lock.unlock() }
        if !claimed { closed = true }
    }
}

/// Main-thread state. Pause is one-way on macOS; stop ends this task, not the next one.
struct TaskUI {
    static let capabilities = ["game_input", "focus", "progress"]
    static let pauseNotice = "지금은 재개할 수 없어. ‘중지’를 눌러줘."
    let id: Int
    let focused: Bool
    var sent = false
    private(set) var paused = false
    private(set) var epoch = 0
    var path = "대상 확인 중"
    private(set) var stage = ""
    let submission = SubmissionDispatch()
    private var preparingSend = false
    private enum Checkpoint: String { case dispatchUnknown = "dispatch_unknown", notDispatched = "not_dispatched"
        case attempted = "attempted_unconfirmed", message = "message_observed", reply = "reply_observed" }
    private var checkpoint: Checkpoint?
    private enum Confirmation { case message, reply }
    private var confirmed: Confirmation?
    var approval: Int?
    var approvalRevision: Int?
    var preview = "", target = ""
    var expanded = false
    private(set) var lastRequest = 0

    init(id: Int, focused: Bool) {
        self.id = id
        self.focused = focused
    }

    // Defense at the macOS transport boundary, even for a stale UI callback.
    static let askLocked = true
    static let guardedResultsEnabled = false
    static func allowsOutbound(_ type: String?) -> Bool {
        guard let type else { return false }
        return type != "resume" && !(askLocked && type == "ask")
    }

    enum OutboundError: Error { case locked }
    static func requireOutbound(_ type: String?) throws {
        guard allowsOutbound(type) else { throw OutboundError.locked }
    }

    // Agent allocates a single increasing request ID for calls and approvals.
    mutating func accept(_ request: Int, task: Int) -> Bool {
        guard sent, id == task, request > lastRequest else { return false }
        lastRequest = request
        return true
    }

    mutating func present(_ message: [String: Any], id: Int) -> String {
        // Only display the agent's sanitized approval fields. Never look up
        // preview data in a previous call, a local draft, or the transcript.
        approval = id
        expanded = false
        preview = message["preview"] as? String ?? ""
        target = message["target"] as? String ?? ""
        let question = message["text"] as? String ?? ""
        let suffix = "\n---\n" + preview + "\n---"
        return !preview.isEmpty && question.hasSuffix(suffix) ? String(question.dropLast(suffix.count)) : question
    }

    var evidence: String {
        switch confirmed {
        case .message: return "메시지 표시 확인"
        case .reply: return "답변 확인"
        case nil:
            if submission.attempted { return "전송 시도 · 결과 미확인" }
            if checkpoint == .dispatchUnknown { return "전송 실행 여부 미확인" }
            return ""
        }
    }

    var outcome: String { evidence.isEmpty ? "결과 미확인" : evidence }
    var progressLabel: String { evidence.isEmpty ? stage : evidence }
    var awaitingSubmissionEvidence: Bool { (preparingSend || checkpoint != nil || submission.attempted) && confirmed == nil }
    private static let notSubmitted = "이 작업에서 메시지 전송을 실행하지 않았어."

    // A late terminal callback is not a normal completion of a paused task.
    var allowsAutomaticFinish: Bool { !paused }

    mutating func recordProgress(_ text: String) {
        guard !paused else { return }
        switch text {
        case "전송 시도":
            // The agent announces this before issuing the native call.
            preparingSend = true
            stage = "전송 준비 중"
        case "메시지 표시 확인":
            if submission.beganEffect, confirmed == nil { confirmed = .message }
        case "답변 확인":
            if submission.beganEffect { confirmed = .reply }
        default: stage = text
        }
    }

    mutating func recordCompletion(_ message: [String: Any]) {
        guard sent, !paused, message["type"] as? String == "done", message["task"] as? Int == id,
              message["submission_task"] as? Int == id, let raw = message["submission"] as? String,
              let report = Checkpoint(rawValue: raw) else { return }
        switch report {
        case .dispatchUnknown, .notDispatched:
            checkpoint = report
        case .attempted, .message, .reply:
            // An agent checkpoint cannot manufacture a native claim. It can
            // only confirm an observation for the task that actually claimed.
            guard submission.attempted else { checkpoint = .dispatchUnknown; return }
            guard submission.beganEffect else { return }
            if report == .message, confirmed == nil { confirmed = .message }
            if report == .reply { confirmed = .reply }
        }
    }

    func stopRequest(task: Int) -> Int? { sent && id == task ? id : nil }

    var stopNotice: String {
        guard sent else { return "멈췄어. 요청과 화면을 보내지 않았어." }
        if !evidence.isEmpty { return "멈췄어. · " + evidence }
        if approval != nil { return "멈췄어. · 대기 중인 승인을 취소했어." }
        if preparingSend { return "멈췄어. · " + Self.notSubmitted }
        return "멈췄어. · " + outcome
    }

    func completionNotice(answer: String) -> String {
        if approval != nil { return stopNotice }
        if confirmed == nil, submission.attempted || checkpoint == .dispatchUnknown {
            return evidence + "\n다시 보내지 말고 대화창에서 확인해줘."
        }
        if !evidence.isEmpty { return evidence + (answer.isEmpty ? "" : "\n" + answer) }
        if preparingSend || checkpoint == .notDispatched { return Self.notSubmitted }
        return answer.isEmpty ? "작업이 끝났어." : answer
    }

    mutating func clearApproval() {
        approval = nil
        approvalRevision = nil
        preview = ""
        target = ""
        expanded = false
    }

    mutating func pause() {
        submission.close()
        epoch += 1
        paused = true
        clearApproval()
    }

    static func acceptsCallback(job: TaskUI?, task: Int) -> Bool { job?.id == task && job?.sent == true }

    func permitsDecision(_ request: Int, task: Int) -> Bool { id == task && sent && !paused && approval == request }

    func permitsDelivery(task: Int, receivedEpoch: Int) -> Bool {
        task == id && sent && !paused && epoch == receivedEpoch
    }

    func permits(_ tool: String, task: Int) -> Bool {
        permitsDelivery(task: task, receivedEpoch: epoch) && approval == nil
            && (!focused || ["look", "describe", "show", "click", "type_text"].contains(tool))
    }

    func ask(_ text: String, mode: String, fields: [String: String], screen: String?, capture: [String: Any]? = nil,
             app: String = "", window: String = "", circled: [String: Any]? = nil) -> [String: Any]? {
        guard !sent, !paused, !focused || (path.hasPrefix("Focus / AX") && screen?.hasPrefix("targetPath: \(path)\n") == true) else { return nil }
        var message: [String: Any] = ["type": "ask", "task": id, "text": text, "approval": mode,
                                      "focusOnly": focused, "capabilities": Self.capabilities, "targetPath": path]
        for key in ["model", "mathbong_model"] { message[key] = fields[key] }
        if fields["model"] == "game" {
            message["platform"] = "darwin"
            message["capabilities"] = Self.capabilities + ["macos_game_only"]
        }
        message["screen"] = screen
        if screen != nil { message["capture"] = capture }
        if !focused {
            message["app"] = app
            message["window"] = window
            message["circled"] = circled
        }
        return message
    }

    // Physical key codes only. Never collect characters, including IME input.
    static func typing(code: Int, pid: Int64, command: Bool, control: Bool) -> Bool {
        guard pid == 0, !control else { return false }
        if command { return [7, 9, 6].contains(code) } // cut, paste, undo
        return ((0...51).contains(code) && code != 48) || [65, 67, 69, 75, 76, 78, 81, 93, 94, 95, 117].contains(code)
            || (82...89).contains(code) || (91...92).contains(code)
    }
}
