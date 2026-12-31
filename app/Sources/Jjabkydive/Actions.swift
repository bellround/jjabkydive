import AppKit
import ApplicationServices
import Carbon.HIToolbox

struct ComposerIdentity<Element: Equatable>: Equatable {
    let window, field: Element
    let pid: pid_t
    let task, revision, scope: Int
    let role: String
}

/// Lives on the action queue only. Swift String equality normalizes Unicode;
/// approval here is for the exact code units, including whitespace.
struct DraftBinding<Element: Equatable> {
    let token = UUID().uuidString
    let identity: ComposerIdentity<Element>
    private let body: String
    private var spent = false

    init?(before: ComposerIdentity<Element>, after: ComposerIdentity<Element>, requested: String, actual: String?) {
        guard before == after, !requested.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let actual, actual.utf8.elementsEqual(requested.utf8) else { return nil }
        identity = before
        body = requested
    }

    // A same-window AX button can belong to another composer. Only keyboard
    // submissions may take the proof, and even a rejected attempt burns it.
    static func takeForSubmission(_ pending: inout Self?, tool: String) -> Self? {
        defer { pending = nil }
        guard tool == "press_key" || tool == "press_keys" else { return nil }
        return pending
    }

    mutating func consume(_ candidate: String?, at current: ComposerIdentity<Element>, actual: String?) -> Bool {
        defer { spent = true }
        guard !spent, token == candidate, current == identity, let actual else { return false }
        return body.utf8.elementsEqual(actual.utf8)
    }
}

/// What the event tap (main thread) and the action queue both need to know.
final class Safety {
    private let lock = NSLock()
    private var paused = false, draft = false, externalDraft = false
    private var revision = 0
    private var targetEpoch = 0
    private var _task = 0, _running = false, _needsLook = false, _lastInput = Date.distantPast, _target: pid_t?, _menuOpen = false
    final class ResumePermit {
        fileprivate let task, revision, epoch, scope: Int
        fileprivate let pid: pid_t
        fileprivate init(task: Int, revision: Int, epoch: Int, scope: Int, pid: pid_t) {
            self.task = task; self.revision = revision; self.epoch = epoch; self.scope = scope; self.pid = pid
        }
    }
    private enum ResumePhase { case reserved, reading, publishing, published, spent }
    private var resume: (permit: ResumePermit, phase: ResumePhase)?

    private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }

    /// Before the first reading for a new task. Stepping in after this counts, even before `begin`.
    func prepare() { locked { _needsLook = false; paused = false; draft = false; externalDraft = false; resume = nil; revision += 1 } }
    func begin(_ task: Int) { locked { _task = task; _running = true } }
    func block() { locked { _running = false; revision += 1 } }
    func allows(_ task: Int) -> Bool { locked { _running && _task == task } }
    func permission(_ task: Int) -> Int? {
        locked { _running && _task == task && !paused && !draft && !externalDraft && !_menuOpen ? revision : nil }
    }

    @discardableResult func setPaused(_ value: Bool, task: Int) -> Bool {
        locked {
            guard _running, _task == task, value || (!draft && resume == nil) else { return false }
            if value != paused || externalDraft { revision += 1; _needsLook = true }
            if value, resume != nil { resume?.phase = .spent }
            paused = value
            if !value { externalDraft = false }
            return true
        }
    }

    @discardableResult func setDraft(_ value: Bool, task: Int) -> Bool {
        locked {
            guard _running, _task == task else { return false }
            draft = value
            if value { paused = true; _needsLook = true; revision += 1 }
            return true
        }
    }

    /// From the event tap for real typing outside the bar. Never retain the text.
    @discardableResult func typedExternally(task: Int) -> Bool {
        locked {
            guard _running, _task == task else { return false }
            externalDraft = true; paused = true; _needsLook = true; revision += 1
            return true
        }
    }
    func isPaused(_ task: Int) -> Bool { locked { _running && _task == task && paused } }
    var hasDraft: Bool { locked { draft || externalDraft || paused } }
    /// The user clicked, typed or scrolled somewhere: whatever Claude saw may be gone.
    func intervened() { locked { _needsLook = true; _lastInput = Date(); revision += 1 } }
    func inputSeen() { locked { _lastInput = Date() } }
    func looked() { locked { _needsLook = false } }
    func looked(_ task: Int, revision observed: Int) -> Bool {
        locked {
            guard _running, _task == task, revision == observed, !paused, !draft, !externalDraft, !_menuOpen else { return false }
            _needsLook = false
            return true
        }
    }
    var needsLook: Bool { locked { _needsLook } }
    var quiet: Bool { locked { Date().timeIntervalSince(_lastInput) > 0.7 } }
    /// Our own menu holds the approval setting, so no key or click of Claude may land in it.
    var menuOpen: Bool {
        get { locked { _menuOpen } }
        set { locked { if newValue, resume != nil { resume?.phase = .spent }; _menuOpen = newValue } }
    }
    /// The app Claude works in. What the user does in other apps does not matter.
    var target: pid_t? {
        get { locked { _target } }
        set { locked { if _target != newValue { revision += 1; targetEpoch += 1 }; _target = newValue } }
    }
    var keyboardTargetEpoch: Int { locked { targetEpoch } }
    /// Serialize key publication with stop, pause, draft and retarget changes.
    /// The effect must not call back into Safety or make AX requests.
    func publishKey(task: Int, revision: Int, epoch: Int, pid: pid_t, _ effect: () -> Void) -> Bool {
        locked {
            guard _running, _task == task, self.revision == revision, targetEpoch == epoch, _target == pid,
                  !paused, !draft, !externalDraft, !_menuOpen, !_needsLook else { return false }
            effect()
            return true
        }
    }
    /// For a running task. False when it was stopped meanwhile: a newer task may already have its own target.
    func retarget(_ pid: pid_t, _ task: Int) -> Bool {
        locked {
            guard _running, _task == task, !paused, !draft, !externalDraft else { return false }
            if _target != pid { targetEpoch += 1 }
            _target = pid
            return true
        }
    }

    /// Explicit resume intent, not an action permission. One read per paused
    /// revision; a failed read or send cannot implicitly grant a retry.
    func reserveResume(task: Int, pid: pid_t, epoch: Int, scope: Int) -> ResumePermit? {
        locked {
            guard _running, _task == task, paused, !draft, !_menuOpen, _target == pid, targetEpoch == epoch,
                  resume?.permit.revision != revision else { return nil }
            let permit = ResumePermit(task: task, revision: revision, epoch: epoch, scope: scope, pid: pid)
            resume = (permit, .reserved)
            return permit
        }
    }

    private func matchesResume(_ permit: ResumePermit) -> Bool { // under lock
        _running && _task == permit.task && paused && !draft && !_menuOpen && _target == permit.pid
            && revision == permit.revision && targetEpoch == permit.epoch && resume?.permit === permit
    }

    private func advance(_ permit: ResumePermit, from: ResumePhase, to: ResumePhase) -> Bool {
        locked {
            guard matchesResume(permit), resume?.phase == from else { return false }
            resume?.phase = to
            return true
        }
    }

    func beginResume(_ permit: ResumePermit) -> Bool { advance(permit, from: .reserved, to: .reading) }
    func beginResumePublication(_ permit: ResumePermit) -> Bool { advance(permit, from: .reading, to: .publishing) }
    func endResumePublication(_ permit: ResumePermit) -> Bool { advance(permit, from: .publishing, to: .published) }
    fileprivate func resumeCurrent(_ permit: ResumePermit) -> Bool {
        locked { matchesResume(permit) && resume?.phase != .spent }
    }
    fileprivate func resumePublishing(_ permit: ResumePermit) -> Bool {
        locked { matchesResume(permit) && resume?.phase == .publishing }
    }
    func cancelResume(_ permit: ResumePermit) { locked { if resume?.permit === permit { resume?.phase = .spent } } }

    /// Fence the initial resume frame before the strict read, while the exact
    /// permit remains reserved. Only a bounded nonblocking writer attempt is
    /// allowed: native -> writer lock order, with no AX, dispatch, waiting or
    /// re-entry into Safety. This neither advances the permit nor opens actions.
    @discardableResult func publishReservedResume(_ permit: ResumePermit, task: Int, scope: Int, _ write: () -> Void) -> Bool {
        locked {
            guard permit.task == task, permit.scope == scope, matchesResume(permit), resume?.phase == .reserved else { return false }
            write()
            return true
        }
    }

    /// After off-lock live validation, fence a single bounded nonblocking
    /// writer attempt against native invalidation. The caller supplies the
    /// original task and scope generation, not a newly selected scope. Only
    /// the writer lock may be acquired inside `write` (native -> writer).
    /// No AX, dispatch, waiting or re-entry into Safety is permitted there.
    /// This does not complete publication or grant action permission.
    @discardableResult func publishResume(_ permit: ResumePermit, task: Int, scope: Int, _ write: () -> Void) -> Bool {
        locked {
            guard permit.task == task, permit.scope == scope, matchesResume(permit), resume?.phase == .publishing else { return false }
            write()
            return true
        }
    }

    /// No AX or IPC while holding Safety. Install the already validated cache
    /// before exposing the new revision to normal effects.
    func commitResume(_ permit: ResumePermit, install: (Int) -> Bool) -> Bool {
        locked {
            guard matchesResume(permit), resume?.phase == .published, install(revision + 1) else { return false }
            resume = nil
            revision += 1
            paused = false
            externalDraft = false
            _needsLook = false
            return true
        }
    }
}

/// Everything Claude can do to the Mac goes through `run`, on one serial queue.
final class Actions {
    static let queue = DispatchQueue(label: "actions", qos: .userInitiated)
    static let marker: Int64 = 0x6A6A6162  // marks our own events so the tap can ignore them

    let screen = Screen()
    let safety = Safety()
    private var seenFocus: Node?  // what the approval check was told about the keyboard focus
    private var frontOnly: Set<String> = []  // apps that do not report the keyboard focus in the background, such as Teams
    private var clicked: AXUIElement?  // the last element clicked by id
    private var describedAway = false  // whether the approval check knew that newlines would be typed as keys
    private var focusChanges = 0  // tells two elements with the same name apart
    private var player: Player?
    private var gameWindow: GameWindow?
    private var requiresGamePin = false
    private var scopeTask: Int?
    private var verifiedDraft: DraftBinding<AXUIElement>?
    private let revisionLock = NSLock()
    private var currentRevision: Int?
    private var operationRevision: Int? {
        get { revisionLock.lock(); defer { revisionLock.unlock() }; return currentRevision }
        set { revisionLock.lock(); currentRevision = newValue; revisionLock.unlock() }
    }

    /// On Actions.queue after assigning screen.target and before reading ANY context.
    func beginTask(_ task: Int, focusOnly: Bool, game: Bool) throws {
        verifiedDraft = nil
        player?.stop()
        player = nil
        scopeTask = task
        gameWindow = nil
        requiresGamePin = game
        seenFocus = nil
        clicked = nil
        describedAway = false
        focusChanges = 0
        try screen.beginScope(focusOnly: focusOnly)
        if game && !focusOnly, let target = screen.target, let bundle = target.bundleIdentifier?.lowercased(),
           !Self.terminals.contains(where: { bundle.hasPrefix($0) }) { gameWindow = try? GameWindow(target) }
    }
    private var visit: (from: NSRunningApplication, task: Int)?  // where the user was before we came to the front; main thread only
    // Set by the app; called on the main thread.
    var releaseFocus: () -> Void = {}
    var passThrough: (Bool) -> Void = { _ in }
    var chatIsKey: () -> Bool = { false }
    var chatCovers: (CGPoint) -> Bool = { _ in true }  // point from the top left
    var chatHasDraft: () -> Bool = { false }
    var tapWorks: () -> Bool = { false }
    var mark: (CGRect, String) -> Void = { _, _ in }
    var keyClock = KeyTiming.Clock.live  // Actions.queue; standalone tests supply a virtual clock
    var keyScheduler = TimedKeyOwnership.Scheduler.live

    // ponytail: IDEs count as terminals everywhere, since their editor and built-in terminal can't be told apart reliably
    private static let terminals = ["com.googlecode.iterm2", "com.apple.terminal", "com.mitchellh.ghostty", "dev.warp", "net.kovidgoyal.kitty",
                                    "org.alacritty", "com.github.wez.wezterm", "com.microsoft.vscode", "com.jetbrains", "com.google.android.studio",
                                    "com.todesktop", "com.exafunction.windsurf", "dev.zed", "com.vscodium", "com.apple.dt.xcode"]

    func run(_ tool: String, _ args: [String: Any], task: Int, expectedRevision: Int? = nil,
             submission: SubmissionDispatch? = nil, now: @escaping () -> Int64 = SubmissionDeadline.now,
             admittedTargetEpoch: Int? = nil, admittedTargetPID: pid_t? = nil) -> [String: Any] {
        let effect = tool == "game_input" ? GameInputEffect() : nil
        if tool == "game_input", (admittedTargetEpoch == nil || admittedTargetPID == nil) {
            return ["ok": false, "text": "Missing admitted game target authority. Do not retry.", "gameInputEffect": GameInputEffect.Status.noPostAttempted.rawValue]
        }
        var result = runWithGameEffect(tool, args, task: task, expectedRevision: expectedRevision, submission: submission, now: now, effect: effect,
                                       admittedTargetEpoch: admittedTargetEpoch, admittedTargetPID: admittedTargetPID)
        if let effect { result["gameInputEffect"] = effect.status.rawValue }
        return result
    }

    private func runWithGameEffect(_ tool: String, _ args: [String: Any], task: Int, expectedRevision: Int?,
                                  submission: SubmissionDispatch?, now: @escaping () -> Int64,
                                  effect: GameInputEffect?, admittedTargetEpoch: Int?, admittedTargetPID: pid_t?) -> [String: Any] {
        if args["_draftToken"] != nil || args["_submitBeforeMs"] != nil {
            let denied: [String: Any] = ["ok": false, "text": "Submission not dispatched. Do not retry.", "submissionDispatch": "not_dispatched"]
            guard let submission, let token = args["_draftToken"] as? String, !token.isEmpty,
                  let deadline = SubmissionDeadline(args["_submitBeforeMs"]),
                  let revision = safety.permission(task), expectedRevision == nil || expectedRevision == revision,
                  scopeTask == nil || scopeTask == task else {
                submission?.rejectUnclaimed()
                return denied
            }
            guard let plan = KeyPlan.bound(tool, args) else {
                verifiedDraft = nil
                submission.rejectUnclaimed()
                return denied
            }
            guard submission.claim(before: deadline, now: now) else { return denied }
            var result = runChecked(tool, args, task: task, expectedRevision: revision, effect: effect, admittedTargetEpoch: admittedTargetEpoch, admittedTargetPID: admittedTargetPID) { binding in
                try self.submitDraft(plan, args, task, &binding, deadline: deadline, submission: submission, now: now)
            }
            result["submissionDispatch"] = "claimed"
            return result
        }
        return runChecked(tool, args, task: task, expectedRevision: expectedRevision, effect: effect, admittedTargetEpoch: admittedTargetEpoch, admittedTargetPID: admittedTargetPID, submit: nil)
    }

    private func runChecked(_ tool: String, _ args: [String: Any], task: Int, expectedRevision: Int?,
                            effect: GameInputEffect?, admittedTargetEpoch: Int?, admittedTargetPID: pid_t?,
                            submit: ((inout DraftBinding<AXUIElement>) throws -> [String: Any])?) -> [String: Any] {
        do {
            if submit == nil, tool == "look", args["_checkSnapshot"] != nil {
                guard args.count == 1, let id = args["_checkSnapshot"] as? String,
                      let revision = safety.permission(task), expectedRevision == nil || expectedRevision == revision else { throw Versions<Node>.stale }
                try check(task)
                guard validateSnapshot(id, task: task, revision: revision) else { throw Versions<Node>.stale }
                return ["ok": true]
            }
            if !["look", "describe", "resolve_app"].contains(tool) || args["_draftToken"] != nil || args["_bindDraft"] != nil {
                screen.snapshots.expire()
            }
            let submission = args["_draftToken"] != nil
            let binding = submission ? DraftBinding.takeForSubmission(&verifiedDraft, tool: tool) : nil
            if submission && binding == nil { throw Self.draftFailure }
            guard scopeTask == nil || scopeTask == task else { throw Failure("Wrong task.") }
            if !["look", "describe", "show", "scroll", "screenshot", "colors", "resolve_app"].contains(tool) {
                verifiedDraft = nil
            }
            guard let revision = safety.permission(task), expectedRevision == nil || expectedRevision == revision else {
                throw Failure("Task stopped or paused. Wait for the user.")
            }
            operationRevision = revision
            defer { operationRevision = nil }
            try check(task)
            if submission {
                guard args["_bindDraft"] == nil, var binding, let submit else { throw Self.draftFailure }
                return try submit(&binding)
            }
            if let bind = args["_bindDraft"] {
                guard tool == "type_text", CFGetTypeID(bind as CFTypeRef) == CFBooleanGetTypeID(), bind as? Bool == true else { throw Self.draftFailure }
                return try bindDraft(args, task, revision)
            }
            if tool == "describe", args["tool"] as? String == "press_keys" {
                let plan = try KeyPlan("press_keys", args)
                if plan.steps.isEmpty { return ["ok": true, "info": Self.waitDescription()] }
            }
            if screen.focusOnly { return try scoped(tool, args, task) }
            let keyPlan = try ["press_key", "press_keys"].contains(tool) ? KeyPlan(tool, args) : nil
            if let keyPlan, keyPlan.steps.isEmpty { return try waitOnly(keyPlan, task, revision) }
            if tool == "game_input" {
                guard scopeTask == task, let gameWindow else { throw Failure("Game mode requires the original foreground game window.") }
                guard let epoch = admittedTargetEpoch, let pid = admittedTargetPID, pid == gameWindow.pid,
                      safety.publishKey(task: task, revision: revision, epoch: epoch, pid: pid, {}) else {
                    throw Failure("Admitted game target authority is no longer valid. Do not retry.")
                }
                let input = try GameInput(args)
                player?.stop(); player = nil
                guard DispatchQueue.main.sync(execute: tapWorks) else { throw Failure("Esc-to-stop is unavailable.") }
                defer { screen.invalidate() }
                try gameInput(input, window: gameWindow, task: task, effect: effect, epoch: epoch, pid: pid)
                return ["ok": true, "text": "Done."]
            }
            switch tool {
            case "look":
                // In the middle of several steps: a user who stepped in must not go unnoticed.
                if args["keep"] as? Bool == true, safety.needsLook { throw Failure("The user stepped in. Call look first.") }
                return try observationResult(observe(task: task, revision: revision))
            case "screenshot":
                // General scope does not establish an exact AX-to-CG identity.
                throw BoundedShot.unavailable
            case "show":
                try show(args, task)
                return ["ok": true, "text": "The circle is on the screen. It goes away when the user clicks or scrolls."]
            case "colors":
                guard !safety.needsLook else { throw Failure("The user stepped in. Call look first.") }
                return try screen.colors(args["version"] as? Int, args["points"] as? [[Double]] ?? [], picture: args["picture"] as? Bool == true).merging(["ok": true]) { $1 }
            case "describe":
                return ["ok": true, "info": try describe(args)]
            case "resolve_app":
                return ["ok": true, "info": ["app": try Self.find(args["app"] as? String ?? "").info]]
            default:
                return try act(tool, args, task: task, keyPlan: keyPlan).merging(["ok": true]) { $1 }
            }
        } catch let failure as Failure {
            return ["ok": false, "text": failure.text]
        } catch {
            return ["ok": false, "text": error.localizedDescription]
        }
    }

    /// Also used at IPC delivery. No side effects on the observation/action gate.
    func validateSnapshot(_ id: String, task: Int, revision: Int) -> Bool {
        guard safety.permission(task) == revision, !safety.needsLook else { return false }
        return screen.snapshots.check(id, task: task, revision: revision) { identity, strict in
            safety.target == identity.pid && (strict?() ?? Screen.matches(identity))
                && safety.target == identity.pid && safety.permission(task) == revision && !safety.needsLook
        }
    }

    func observe(task: Int, revision: Int) throws -> ScreenRead {
        try observe(task: task, revision: revision, initialEpoch: nil)
    }

    /// Use this in place of observe for the original task observation only.
    /// A read with no exact focused-window identity produces no resume anchor.
    func observeInitial(task: Int, revision: Int) throws -> ScreenRead {
        guard scopeTask == task else { throw Versions<Node>.stale }
        return try observe(task: task, revision: revision, initialEpoch: safety.keyboardTargetEpoch)
    }

    private func observe(task: Int, revision: Int, initialEpoch: Int?) throws -> ScreenRead {
        guard safety.permission(task) == revision else { throw Versions<Node>.stale }
        if safety.needsLook { screen.forget() }
        let reading = try screen.read(task: task, revision: revision, initialEpoch: initialEpoch)
        guard initialEpoch.map({ $0 == safety.keyboardTargetEpoch }) ?? true, safety.looked(task, revision: revision) else {
            screen.forget()
            throw Versions<Node>.stale
        }
        return reading
    }

    struct ResumeRead {
        fileprivate let permit: Safety.ResumePermit
        fileprivate let staged: Screen.StagedResume
    }

    func reserveResume(_ anchor: OriginalAXScope) -> Safety.ResumePermit? {
        safety.reserveResume(task: anchor.task, pid: anchor.pid, epoch: anchor.targetEpoch, scope: anchor.generation)
    }

    /// Actions.queue. No general look (including snapshot checks), effects, or
    /// result delivery can be authorized by a resume read permit.
    func readResume(_ anchor: OriginalAXScope, permit: Safety.ResumePermit) throws -> ResumeRead {
        guard scopeTask == anchor.task, permit.task == anchor.task, permit.pid == anchor.pid,
              permit.epoch == anchor.targetEpoch, permit.scope == anchor.generation,
              safety.beginResume(permit) else { throw StrictAXWalk<AXUIElement>.lost }
        verifiedDraft = nil
        seenFocus = nil
        clicked = nil
        do {
            let staged = try screen.readResume(anchor) { [safety] in safety.resumeCurrent(permit) }
            return ResumeRead(permit: permit, staged: staged)
        } catch {
            safety.cancelResume(permit)
            throw StrictAXWalk<AXUIElement>.lost
        }
    }

    /// One attempt to hand the payload to the guarded publisher. For deferred
    /// transport, enqueue under a revocable ticket; enqueue is NOT publication.
    /// `current` checks App task/connection state on the calling thread.
    func beginResumePublication(_ reading: ResumeRead, current: @escaping () -> Bool,
                                submit: ([String: Any]) -> Bool) -> Bool {
        let permit = reading.permit
        guard safety.beginResumePublication(permit) else { return false }
        guard validateResumePublication(reading, current: current),
              safety.resumePublishing(permit), current(), submit(Screen.resumePayload(reading.staged)) else {
            safety.cancelResume(permit)
            return false
        }
        return true
    }

    /// Recheck at the actual publication boundary as well if submit deferred
    /// the write. No locks may be held across AX (which can also consult main).
    func validateResumePublication(_ reading: ResumeRead, current: @escaping () -> Bool) -> Bool {
        let permit = reading.permit
        guard safety.resumePublishing(permit) else { return false }
        let valid = { [safety] in safety.resumePublishing(permit) && current() }
        guard screen.validateResume(reading.staged, current: valid), valid() else {
            safety.cancelResume(permit)
            return false
        }
        return true
    }

    /// Fast supplemental check for a transport write fence, AFTER live AX
    /// validation. This cannot detect native focus changes by itself.
    func resumePublicationCurrent(_ reading: ResumeRead) -> Bool {
        safety.resumePublishing(reading.permit) && screen.resumeStageCurrent(reading.staged)
    }

    /// Only a full one-shot result write counts. Failure/ambiguity never opens
    /// the effect gate. Drop the staged read on any failed publication.
    func completeResumePublication(_ reading: ResumeRead, published: Bool) -> Bool {
        if published, screen.resumeStageCurrent(reading.staged) { return safety.endResumePublication(reading.permit) }
        safety.cancelResume(reading.permit)
        return false
    }

    /// Actions.queue after successful publication only. `current` must be
    /// queue-safe. On failure keep the task fenced; never replay the result.
    func commitResume(_ reading: ResumeRead, current: @escaping () -> Bool) -> Bool {
        let permit = reading.permit
        let valid = { [safety] in safety.resumeCurrent(permit) && current() }
        guard screen.validateResume(reading.staged, current: valid), valid(),
              safety.commitResume(permit, install: { screen.installResume(reading.staged, revision: $0) }) else {
            safety.cancelResume(permit)
            return false
        }
        return true
    }

    private func observationResult(_ reading: ScreenRead) -> [String: Any] {
        var result: [String: Any] = ["ok": true, "screen": reading.text]
        result["capture"] = reading.capture?.ipc
        return result
    }

    private static let draftFailure = Failure("Draft verification failed or submission is uncertain. Do not retry.")

    private func composer(_ task: Int) throws -> ComposerIdentity<AXUIElement> {
        guard let revision = operationRevision, !safety.needsLook, !IsSecureEventInputEnabled(),
              let target = screen.target, !target.isTerminated, safety.target == target.processIdentifier else { throw Self.draftFailure }
        let pid = target.processIdentifier, app = AXUIElement.app(pid)
        guard let window = app.child(kAXFocusedWindowAttribute), window.pid == pid,
              let field = app.child(kAXFocusedUIElementAttribute), field.pid == pid,
              field.child(kAXWindowAttribute) == window, !field.isSecure,
              field.get(kAXEnabledAttribute) == true else { throw Self.draftFailure }
        let role = field.role
        guard ["AXTextArea", "AXTextField"].contains(role) else { throw Self.draftFailure }
        if screen.focusOnly { guard try screen.requirePin() == field else { throw Screen.restricted } }
        guard screen.focused() == field, app.child(kAXFocusedWindowAttribute) == window else { throw Self.draftFailure }
        try requireFront()
        try check(task)
        return ComposerIdentity(window: window, field: field, pid: pid, task: task, revision: revision,
                                scope: screen.scopeGeneration, role: role)
    }

    private func draftReady(_ task: Int) throws {
        guard player == nil, !safety.needsLook, !IsSecureEventInputEnabled(),
              DispatchQueue.main.sync(execute: tapWorks) else { throw Self.draftFailure }
        try requireFront()
        try check(task)
    }

    private func bindDraft(_ args: [String: Any], _ task: Int, _ revision: Int) throws -> [String: Any] {
        guard let text = args["text"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              args["element"] == nil, args["x"] == nil, args["y"] == nil, args["then"] as? String != "screenshot" else { throw Self.draftFailure }
        try draftReady(task)
        let before = try composer(task)
        if !screen.focusOnly { try requireFocus(secureAllowed: false) }
        guard let existing: String = before.field.get(kAXValueAttribute), existing.isEmpty,
              try composer(task) == before else { throw Self.draftFailure }
        try check(task)
        defer { screen.invalidate() }
        // One targeted insertion only. A timeout or a delayed value is never
        // followed by a fallback paste, character sequence or a second write.
        guard AXUIElementSetAttributeValue(before.field, kAXSelectedTextAttribute as CFString, text as CFString) == .success else {
            throw Self.draftFailure
        }
        for attempt in 0..<8 {
            if attempt > 0 { Thread.sleep(forTimeInterval: 0.025) }
            let after = try composer(task)
            guard after == before, let value: String = after.field.get(kAXValueAttribute) else { throw Self.draftFailure }
            if value.isEmpty { continue }
            guard try composer(task) == before,
                  let binding = DraftBinding(before: before, after: after, requested: text, actual: after.field.get(kAXValueAttribute)),
                  screen.focused() == before.field, safety.permission(task) == revision else { throw Self.draftFailure }
            verifiedDraft = binding
            return ["ok": true, "text": "Done.", "draftToken": binding.token]
        }
        throw Self.draftFailure
    }

    private func submitDraft(_ plan: KeyPlan, _ args: [String: Any], _ task: Int,
                             _ binding: inout DraftBinding<AXUIElement>, deadline: SubmissionDeadline,
                             submission: SubmissionDispatch, now: @escaping () -> Int64) throws -> [String: Any] {
        guard let token = args["_draftToken"] as? String, token == binding.token,
              args["x"] == nil, args["y"] == nil, args["then"] as? String != "screenshot" else { throw Self.draftFailure }
        try draftReady(task)
        let expected = binding.identity
        guard try composer(task) == expected else { throw Self.draftFailure }
        guard !screen.focusOnly, args["element"] == nil,
              let step = plan.steps.first,
              let down = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(step.code), keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(step.code), keyDown: false) else { throw Self.draftFailure }
        for event in [down, up] {
            event.flags = step.flags
            event.setIntegerValueField(.eventSourceUserData, value: Self.marker)
        }
        // The queue has already detached the token, even on failure. Bracket
        // the value read with focus checks after preparing the key events.
        let current = try composer(task)
        guard current == expected else { throw Self.draftFailure }
        let value: String? = current.field.get(kAXValueAttribute)
        guard binding.consume(token, at: current, actual: value), screen.focused() == expected.field,
              AXUIElement.app(expected.pid).child(kAXFocusedWindowAttribute) == expected.window,
              Self.frontmost() == expected.pid, !IsSecureEventInputEnabled(), !safety.needsLook,
              safety.permission(task) == expected.revision else { throw Self.draftFailure }
        defer { screen.invalidate() }
        guard !CGEventSource.keyState(.combinedSessionState, key: CGKeyCode(kVK_Return)),
              CGEventSource.flagsState(.combinedSessionState).isDisjoint(with: [.maskCommand, .maskControl, .maskAlternate, .maskShift]),
              safety.permission(task) == expected.revision, !safety.needsLook,
              submission.perform(before: deadline, now: now, {
                  down.postToPid(expected.pid)
                  up.postToPid(expected.pid)
              }) else { throw Self.draftFailure }
        return ["ok": true, "text": "Submission attempted. Check the result."]
    }

    /// Scoped actions use direct AX operations only. No fallback to global keyboard,
    /// pointer, clipboard, menus, navigation or background window activation.
    private func scoped(_ tool: String, _ args: [String: Any], _ task: Int) throws -> [String: Any] {
        guard let path = screen.targetPath else { throw Screen.restricted }
        if tool == "look" {
            if args["keep"] as? Bool == true && safety.needsLook { throw Versions<Node>.stale }
            guard let revision = operationRevision else { throw Versions<Node>.stale }
            var result = try observationResult(observe(task: task, revision: revision))
            try check(task)
            result["targetPath"] = path
            return result
        }
        let root = try screen.requirePin()
        let action = tool == "describe" ? args["tool"] as? String : tool
        guard ["click", "type_text", "show"].contains(action ?? ""), args["x"] == nil, args["y"] == nil,
              args["then"] as? String != "screenshot", !safety.needsLook else { throw Screen.restricted }
        var info: [String: Any] = ["app": ["name": path, "bundle": ""], "terminal": true, "targetPath": path, "away": false]
        let element: AXUIElement
        if action == "type_text" {
            guard args["element"] == nil, Screen.editable.contains(root.role), screen.focused() == root else { throw Screen.restricted }
            element = root
            info["focus"] = 1
            info["on_clicked"] = clicked == root
        } else {
            guard let id = args["element"] as? String else { throw Screen.restricted }
            let node = try screen.versions.element(id)
            try screen.requirePin(node.element)
            guard node.element.role == node.role else { throw Screen.restricted }
            element = node.element
            info["element"] = ["role": node.role, "label": node.label]
            if tool != "describe" { try screen.confirm(id) }
        }
        if tool == "describe" { return ["ok": true, "info": info, "targetPath": path] }
        guard DispatchQueue.main.sync(execute: tapWorks), safety.quiet, !IsSecureEventInputEnabled() else { throw Screen.restricted }
        try requireFront()
        try screen.requirePin(element)
        try check(task)
        guard !safety.needsLook else { throw Screen.restricted }
        switch action {
        case "show":
            guard let frame = element.frame, screen.targetFrame?.contains(frame) == true else { throw Screen.restricted }
            DispatchQueue.main.sync { mark(frame, args["label"] as? String ?? "") }
        case "click":
            guard try Self.clickButton(args) == .left, args["double"] as? Bool != true else { throw Screen.restricted }
            defer { screen.invalidate() }
            let result = AXUIElementPerformAction(element, kAXPressAction as CFString)
            guard result == .success || result == .cannotComplete else { throw Screen.restricted }
            clicked = element
        case "type_text":
            guard let text = args["text"] as? String, screen.focused() == root else { throw Screen.restricted }
            try check(task)
            defer { screen.invalidate() }
            guard AXUIElementSetAttributeValue(root, kAXSelectedTextAttribute as CFString, text as CFString) == .success else { throw Screen.restricted }
        default: throw Screen.restricted
        }
        var result: [String: Any] = ["ok": true, "text": "Done.", "targetPath": path]
        if args["then"] as? String != "nothing", safety.permission(task) == operationRevision, !safety.needsLook {
            result["screen"] = try? screen.look()
        }
        return result
    }

    /// What was read before the user stepped in must not become usable again.
    private func forgetAfterIntervention() {
        if safety.needsLook { screen.forget() }
        safety.looked()
    }

    /// Points at something without touching the app.
    private func show(_ args: [String: Any], _ task: Int) throws {
        try waitForSystemDialog(task)
        let frame: CGRect
        if let id = args["element"] as? String {
            let node = try screen.versions.element(id)
            guard node.element.role == node.role, node.element.label == node.label, let now = node.element.frame else { throw Versions<Node>.stale }
            frame = now
        } else {
            guard let version = args["version"] as? Int, let x = args["x"] as? Double, let y = args["y"] as? Double else {
                throw Failure("Give an element id, or version, x and y.")
            }
            frame = CGRect(origin: try screen.point(version: version, x: x, y: y), size: .zero)
        }
        // Menus reach outside the window, so any visible screen is fine.
        var displays = [CGDirectDisplayID](repeating: 0, count: 16), count: UInt32 = 0
        CGGetDisplaysWithPoint(CGPoint(x: frame.midX, y: frame.midY), 16, &displays, &count)
        guard count > 0 else { throw Failure("That is not visible right now. It has to be scrolled into view first.") }
        if isAway { try requireUncovered(CGPoint(x: frame.midX, y: frame.midY)) }
        try check(task)
        DispatchQueue.main.sync { mark(frame, args["label"] as? String ?? "") }
    }

    // MARK: Describing, so the approval question uses real names

    private static func waitDescription() -> [String: Any] {
        ["app": ["name": "Wait", "bundle": ""], "terminal": false, "away": false]
    }

    private func describe(_ args: [String: Any]) throws -> [String: Any] {
        let tool = args["tool"] as? String
        if tool == "open_app" { return ["app": try Self.find(args["app"] as? String ?? "").info] }
        let target = try screen.requireTarget()
        let bundle = target.bundleIdentifier ?? ""
        var info: [String: Any] = ["app": ["name": target.localizedName ?? bundle, "bundle": bundle],
                                   "terminal": Self.terminals.contains { bundle.lowercased().hasPrefix($0) }]
        if let title = try? screen.window().label { info["window"] = Screen.short(title, 200) }
        if tool == "click", let id = args["element"] as? String {
            let node = try screen.versions.element(id)
            info["element"] = ["role": node.role, "label": node.label]
        } else if ["press_key", "press_keys", "type_text"].contains(tool ?? "") {
            let focus = focusNode(target)
            if focus?.element != seenFocus?.element { focusChanges += 1 }
            seenFocus = focus
            info["focus"] = focusChanges
            info["on_clicked"] = isOnClicked(focus?.element)
            describedAway = isAway
            info["away"] = describedAway
            if let seenFocus { info["element"] = ["role": seenFocus.role, "label": seenFocus.label] }
        }
        return info
    }

    /// The focus is the element clicked last, inside it, or around it (text inside a field).
    private func isOnClicked(_ focus: AXUIElement?) -> Bool {
        guard let focus, let clicked else { return false }
        func isInside(_ inner: AXUIElement, _ outer: AXUIElement, _ levels: Int) -> Bool {
            var element: AXUIElement? = inner
            for _ in 0..<levels {
                guard let now = element else { return false }
                if now == outer { return true }
                element = now.child(kAXParentAttribute)
            }
            return false
        }
        return isInside(focus, clicked, 8) || (Screen.editable.contains(focus.role) && isInside(clicked, focus, 8))
    }

    private func focusNode(_ target: NSRunningApplication) -> Node? {
        AXUIElement.app(target.processIdentifier).child(kAXFocusedUIElementAttribute)
            .map { Node(element: $0, role: $0.role, label: $0.label) }
    }

    // MARK: Acting

    private func act(_ tool: String, _ args: [String: Any], task: Int, keyPlan: KeyPlan?) throws -> [String: Any] {
        if let keyPlan, keyPlan.timed { return try timedKeys(keyPlan, args, task) }
        // 1. Stopped, paused, or looking at an old screen?
        guard DispatchQueue.main.sync(execute: tapWorks) else {
            throw Failure("Esc-to-stop is not available, so acting is off. Tell the user to turn on Accessibility for \(Main.appName).")
        }
        // Working behind the user's back, there is nothing to wait for: neither the pointer nor the keyboard is needed.
        // Turning to another app behind it does not touch what the user is typing in, and starts with a new reading anyway.
        let turnsAway = tool == "open_app" && args["front"] as? Bool != true
        while !turnsAway, !isAway, !safety.quiet {
            try check(task)
            Thread.sleep(forTimeInterval: 0.1)
        }
        try waitForSystemDialog(task)
        guard turnsAway || !safety.needsLook else { throw Failure("The user stepped in, so the screen may have changed. Call look first.") }

        if tool != "play" {  // two would fight over the keys
            player?.stop()
            player = nil
        }
        let away = isAway
        if !away, !turnsAway {
            // 2. The chat window must not catch what is meant for the app.
            try freeKeyboard(task)

            // 3. Right app in front?
            let alive = screen.target.map { !$0.isTerminated } ?? false
            if alive || tool != "open_app" { try requireFront() }
        }

        // 4 and 5. Per tool.
        var note = "Done."
        switch tool {
        case "play": return try play(args, away, task)
        case "click":
            do { try click(args, away, task) } catch let failure as Failure {
                // Without asking Claude again, which takes seconds. With approvals on, coming to the front is asked first instead.
                guard failure.text == Self.needsFront.text, args["visit"] as? Bool == true, args["element"] != nil,
                      let bundle = screen.target?.bundleIdentifier else { throw failure }
                note = try open(bundle, front: true, task) + " It is in front for a short visit, and this is done."
                try freeKeyboard(task)
                guard !safety.needsLook else { throw Failure("The user stepped in. Call look first.") }
                try requireFront()
                try click(args, false, task)
            }
        case "type_text":
            returnClipboard()  // may wait, so before the checks
            try requireFocus(secureAllowed: false, away)
            let text = args["text"] as? String ?? ""
            try away ? typeAway(text, task) : paste(text, task)
        case "press_key", "press_keys":
            guard let keyPlan else { throw Failure("Invalid key plan.") }
            try pressKeys(keyPlan, away, task)
        case "scroll": try scroll(args, away, task)
        case "open_app":
            note = try open(args["app"] as? String ?? "", front: !turnsAway, task)
            if turnsAway { forgetAfterIntervention() }
            if args["stay"] as? Bool == true { DispatchQueue.main.sync { visit = nil } }  // the user wants to see it
        default: throw Failure("Unknown tool \(tool).")
        }
        screen.invalidate()
        let then = args["then"] as? String ?? "text"
        // "quick" and "nothing" come from inside `steps`: the next action follows at once and makes its own checks.
        Thread.sleep(forTimeInterval: ["text": 0.35, "screenshot": 0.12][then] ?? 0.03)
        try check(task)
        // If the user stepped in meanwhile, keep it that way: Claude must look by itself.
        if safety.needsLook { return ["text": note + " The user stepped in; call look before the next action."] }
        switch then {
        case "nothing": return ["text": note]
        case "screenshot":
            guard let shot = try? screen.screenshotAgain() else { return ["text": note + " The picture could not be taken; call screenshot."] }
            return ["text": note + "\n" + shot.text, "image": shot.jpeg]
        default:
            guard let seen = then == "quick" ? settled() : try? screen.look() else { return ["text": note + " The screen could not be read; call look."] }
            return ["text": note, "screen": seen]
        }
    }

    /// The screen as soon as it has changed and stopped changing, or after as long as a fixed wait would take.
    /// Never sooner while nothing changed: a list that is about to move would leave ids pointing at the wrong row.
    private func settled() -> String? {
        // A pressed button gets the focus long before its effect shows, so that is not a change.
        func plain(_ text: String?) -> String? { text?.replacingOccurrences(of: " focused", with: "") }
        let before = plain(screen.lastText), deadline = Date().addingTimeInterval(0.32)
        var now = try? screen.look()
        while Date() < deadline {
            Thread.sleep(forTimeInterval: 0.06)
            let next = try? screen.look()
            if next == now, plain(now) != before { break }
            now = next
        }
        return now
    }

    private func waitOnly(_ plan: KeyPlan, _ task: Int, _ revision: Int) throws -> [String: Any] {
        let epoch = safety.keyboardTargetEpoch
        var timing = KeyTiming(plan, clock: keyClock)
        try timing.wait(plan.leading) { try checkKeyTiming(task, revision, epoch) }
        return ["ok": true, "text": "Done."]  // no focus, input, or observation side effects
    }

    private func checkKeyTiming(_ task: Int, _ revision: Int, _ epoch: Int) throws {
        try check(task)
        guard safety.permission(task) == revision, safety.keyboardTargetEpoch == epoch, !safety.needsLook else {
            throw Versions<Node>.stale
        }
    }

    private func timedKeys(_ plan: KeyPlan, _ args: [String: Any], _ task: Int) throws -> [String: Any] {
        guard let revision = operationRevision else { throw Versions<Node>.stale }
        let epoch = safety.keyboardTargetEpoch
        var timing = KeyTiming(plan, clock: keyClock)
        guard !isAway else { throw Self.needsFront }
        try requireFront()
        let target = try screen.requireTarget(), pid = target.processIdentifier, scope = screen.scopeGeneration
        let app = AXUIElement.app(pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        defer { AXUIElementSetMessagingTimeout(app, 2) }
        func frontSafe() -> Bool {
            safety.target == pid && safety.quiet && !IsSecureEventInputEnabled()
        }
        func nativeFocus() throws -> (window: AXUIElement, focus: AXUIElement) {
            guard !target.isTerminated, screen.target == target, screen.scopeGeneration == scope, frontSafe(),
                  let window = app.child(kAXFocusedWindowAttribute), window.pid == pid,
                  let focus = app.child(kAXFocusedUIElementAttribute), focus.child(kAXWindowAttribute) == window,
                  try Self.keyboardSubrole(focus) != kAXSecureTextFieldSubrole else { throw Versions<Node>.stale }
            return (window, focus)
        }
        let original = try nativeFocus()
        func checkOriginal() throws {
            try checkKeyTiming(task, revision, epoch)
            guard DispatchQueue.main.sync(execute: tapWorks) else { throw Failure("Esc-to-stop is unavailable.") }
            try requireFront()
            let current = try nativeFocus()
            guard current.window == original.window, current.focus == original.focus else { throw Versions<Node>.stale }
            try requireFront()
            try checkKeyTiming(task, revision, epoch)
        }
        try timing.checked {
            try checkOriginal()
            // Do not bypass the first-key approval/focus policy.
            try requireFocus(secureAllowed: false)
        }
        if plan.leading > 0 { try timing.wait(plan.leading, check: checkOriginal) }
        try timing.checked(checkOriginal)
        player?.stop(); player = nil
        let ownership = TimedKeyOwnership(scheduler: keyScheduler) { [safety] in
            safety.permission(task) == revision && safety.keyboardTargetEpoch == epoch && !safety.needsLook && safety.target == pid
        } admit: { [safety] effect in
            safety.publishKey(task: task, revision: revision, epoch: epoch, pid: pid, effect)
        }
        var posted = 0
        do {
            defer { if posted > 0 { screen.invalidate() } }
            try typingLatin(plan.steps.map { ($0.code, $0.flags) }, task) {
                try timing.keys(plan, ownership: ownership, check: checkOriginal, prepare: { step, _ in
                    if step.flags.contains(.maskCommand), [kVK_ANSI_V, kVK_ANSI_C, kVK_ANSI_X].contains(step.code) { returnClipboard() }
                    guard let down = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(step.code), keyDown: true),
                          let up = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(step.code), keyDown: false) else { throw Failure("Key unavailable.") }
                    down.flags = step.flags
                    up.flags = step.flags
                    down.setIntegerValueField(.eventSourceUserData, value: Self.marker)
                    up.setIntegerValueField(.eventSourceUserData, value: Self.marker)
                    screen.snapshots.expire()
                    return ({ down.post(tap: .cghidEventTap); posted += 1 }, { up.post(tap: .cghidEventTap) })
                }, beforeDown: { step in
                    guard TimedKeyState.available(hidKey: CGEventSource.keyState(.hidSystemState, key: CGKeyCode(step.code)),
                                                  combinedKey: CGEventSource.keyState(.combinedSessionState, key: CGKeyCode(step.code)),
                                                  hidFlags: CGEventSource.flagsState(.hidSystemState),
                                                  combinedFlags: CGEventSource.flagsState(.combinedSessionState)),
                          frontSafe() else { throw Failure("Key unavailable or held.") }
                    try checkKeyTiming(task, revision, epoch)
                })
            }
        } catch let failure as Failure {
            throw Failure("Stopped after \(posted) keys. " + failure.text)
        }
        // Retain the normal result options, but only if the original target still matches.
        let moved = ["text": "Posted \(posted) keys; the target changed or could not be rechecked. Call look before the next action."]
        guard (try? timing.checked(checkOriginal)) != nil else { return moved }
        switch args["then"] as? String {
        case "nothing": return ["text": "Done."]
        case "screenshot":
            guard let shot = try? screen.screenshotAgain() else { return ["text": "Done. The picture could not be taken; call screenshot."] }
            guard (try? timing.checked(checkOriginal)) != nil else { return moved }
            return ["text": "Done.\n" + shot.text, "image": shot.jpeg]
        default:
            let seen = try? screen.look()
            guard (try? timing.checked(checkOriginal)) != nil else { return moved }
            guard let seen else { return ["text": "Done. The screen could not be read; call look."] }
            return ["text": "Done.", "screen": seen]
        }
    }

    private static func keyboardSubrole(_ element: AXUIElement) throws -> String {
        var value: CFTypeRef?
        switch AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &value) {
        case .noValue, .attributeUnsupported: return ""
        case .success:
            if let subrole = value as? String { return subrole }
            fallthrough
        default: throw Versions<Node>.stale
        }
    }

    /// Untimed sequences retain the existing safe foreground and background routes.
    private func pressKeys(_ plan: KeyPlan, _ away: Bool, _ task: Int) throws {
        if away { return try pressAway(plan.steps.map(\.combo), task) }
        let codes = plan.steps.map { ($0.code, $0.flags) }
        try typingLatin(codes, task) { try press(codes, task) }
    }

    /// With Korean input on, the key "a" would type "ㅁ". Switches to a Latin layout for plain letters, then back.
    private func typingLatin(_ codes: [(Int, CGEventFlags)], _ task: Int, _ body: () throws -> Void) throws {
        let special = [kVK_Tab, kVK_Return, kVK_Escape, kVK_Space, kVK_Delete, kVK_ForwardDelete, kVK_UpArrow, kVK_DownArrow,
                       kVK_LeftArrow, kVK_RightArrow, kVK_Home, kVK_End, kVK_PageUp, kVK_PageDown]
        guard codes.contains(where: { !special.contains($0.0) && $0.1.isDisjoint(with: [.maskCommand, .maskControl]) }) else { return try body() }
        let before: TISInputSource? = try DispatchQueue.main.sync {
            try check(task)
            guard let now = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
                  let latin = TISGetInputSourceProperty(now, kTISPropertyInputSourceIsASCIICapable),
                  !CFBooleanGetValue(Unmanaged<CFBoolean>.fromOpaque(latin).takeUnretainedValue()),
                  let plain = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
                  TISSelectInputSource(plain) == noErr else { return nil }
            return now
        }
        guard let before else { return try body() }
        Thread.sleep(forTimeInterval: 0.15)  // the switch reaches the app in front a little later
        defer {
            Thread.sleep(forTimeInterval: 0.15)
            _ = DispatchQueue.main.sync { TISSelectInputSource(before) }
        }
        try body()
    }

    /// The checks come right before each key, after any waiting is over.
    private func press(_ codes: [(Int, CGEventFlags)], _ task: Int) throws {
        for (index, (code, flags)) in codes.enumerated() {
            if index > 0 { Thread.sleep(forTimeInterval: 0.04) }
            let harmless = [kVK_Tab, kVK_Return, kVK_Escape].contains(code)
            // These use the clipboard, which must be the user's again. Waiting for that comes before the checks.
            if flags.contains(.maskCommand), [kVK_ANSI_V, kVK_ANSI_C, kVK_ANSI_X].contains(code) { returnClipboard() }
            do {
                guard !safety.needsLook else { throw Failure("The user stepped in. Call look first.") }
                try requireFront()
                // The first key goes where the approval check looked; later ones may follow the focus inside the app.
                try index == 0 ? requireFocus(secureAllowed: harmless) : requireOwnFocus(secureAllowed: harmless)
            } catch let failure as Failure { throw Failure("Stopped after \(index) keys. " + failure.text) }
            try key(code, flags, task)
        }
    }

    private enum GameControl: Hashable { case key(CGKeyCode), button }

    private func gamePermission(_ task: Int, _ revision: Int, _ epoch: Int, _ pid: pid_t) -> () -> Bool {
        { [safety] in
            safety.permission(task) == revision && safety.keyboardTargetEpoch == epoch && safety.target == pid && !safety.needsLook
                && !IsSecureEventInputEnabled()
        }
    }

    private func gamePosts<Control>(_ task: Int, _ revision: Int, _ epoch: Int, _ pid: pid_t, effect: GameInputEffect? = nil) -> GamePosts<Control, CGEvent> {
        GamePosts(send: { [slot = screen.snapshots] event in
            slot.expire()
            event.setIntegerValueField(.eventSourceUserData, value: Self.marker)
            if let effect { effect.attempt { event.post(tap: .cghidEventTap) } }
            else { event.post(tap: .cghidEventTap) }
        }, admit: { [safety] effect in
            safety.publishKey(task: task, revision: revision, epoch: epoch, pid: pid, effect)
        })
    }

    private func gameInput(_ input: GameInput, window: GameWindow, task: Int, effect: GameInputEffect?, epoch: Int, pid: pid_t) throws {
        guard let revision = operationRevision, pid == window.pid, screen.target?.processIdentifier == pid,
              let origin = CGEvent(source: nil)?.location else { throw GameWindow.lost }
        let pairs = try input.holdPairs(from: origin), plan = input.motionPlan()
        let tracksPointer = input.button != nil || !plan.ticks.isEmpty
        // All posted deltas have the same sign per axis. Even if slots are
        // skipped, their accumulated endpoints must stay in this envelope.
        let end = CGPoint(x: origin.x + CGFloat(input.dx), y: origin.y + CGFloat(input.dy))
        let points = tracksPointer ? [origin, end, CGPoint(x: origin.x, y: end.y), CGPoint(x: end.x, y: origin.y)] : []
        let permitted = gamePermission(task, revision, epoch, pid)
        let safe = { [safety] in permitted() && safety.quiet }
        func validate(_ targets: [CGPoint]) throws {
            guard safe() else { throw GameWindow.lost }
            try requireFront()
            try check(task)
            guard DispatchQueue.main.sync(execute: tapWorks) else { throw GameWindow.lost }
            try window.validate(targets)
            guard safe() else { throw GameWindow.lost }
        }
        try validate(points)
        func preheld() -> Bool {
            for state: CGEventSourceStateID in [.hidSystemState, .combinedSessionState] {
                if !CGEventSource.flagsState(state).isDisjoint(with: [.maskCommand, .maskAlternate, .maskControl, .maskShift])
                    || GameInput.codes.values.contains(where: { CGEventSource.keyState(state, key: CGKeyCode($0)) })
                    || [CGMouseButton.left, .right, .center].contains(where: { CGEventSource.buttonState(state, button: $0) }) { return true }
            }
            return false
        }
        guard !preheld() else { throw Failure("Release held controls before game input.") }
        guard safe(), window.stillFront(points) else { throw GameWindow.lost }
        let hold: GamePosts<GameControl, CGEvent> = gamePosts(task, revision, epoch, pid, effect: effect)
        defer { hold.finish() }
        let clock = { DispatchTime.now().uptimeNanoseconds }
        var run = GameMotionRun(plan, start: clock(), now: clock)
        let deadline = run.deadline
        let watchdog = GameWatchdog(active: { hold.end == nil }, localLoss: { safe() ? nil : GameWindow.lost.text },
                                    frontLoss: { window.stillFront(points) ? nil : GameWindow.lost.text }, stop: hold.finish)
        defer { watchdog.cancel() }
        DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: DispatchTime(uptimeNanoseconds: deadline)) { [weak hold] in hold?.finish() }
        do {
            for (down, up) in pairs {
                if run.expired { break }
                let control: GameControl = (down.type == .leftMouseDown || down.type == .rightMouseDown)
                    ? .button : .key(CGKeyCode(down.getIntegerValueField(.keyboardEventKeycode)))
                try hold.postValidated(owning: (control, up), validate: { try validate(points) },
                                       ready: { !IsSecureEventInputEnabled() }, make: { clock() < deadline ? down : nil })
            }
            var pointer = origin, first = true
            var nextProbe = clock() + 30_000_000
            while !run.expired, hold.end == nil {
                if let tick = run.preview(), let event = try input.relativeMotion(from: pointer, dx: tick.dx, dy: tick.dy) {
                    let destination = event.location
                    // The initial guard already validated the start and the
                    // envelope. Preserve an immediate first slot for short holds.
                    if !first || tick.offsetNanoseconds != 0 { try validate([pointer, destination]) }
                    if try run.post(tick, event: event, on: hold, ready: { !IsSecureEventInputEnabled() }, update: { control, up in
                        if control == .button { up.location = destination }
                    }) { pointer = destination }
                    nextProbe = clock() + 30_000_000
                } else if clock() >= nextProbe {
                    try validate(tracksPointer ? [pointer] : [])
                    nextProbe = clock() + 30_000_000
                }
                first = false
                if !run.expired { Thread.sleep(forTimeInterval: 0.001) }
            }
        } catch is GamePosts<GameControl, CGEvent>.Closed {
            // A watchdog firing at the normal deadline is not a lost window.
            guard run.expired, hold.end == "" else { throw GameWindow.lost }
        } catch {
            hold.finish(GameWindow.lost.text)
            throw error
        }
        hold.finish()
        guard safe(), hold.end == "", hold.postedCount > 0 else { throw GameWindow.lost }
    }

    /// Reflex-only cursor handling. The ordinary click helper keeps its legacy
    /// restore semantics. The generation is the exact player's GamePosts;
    /// stopping/replacing that player revokes restore even if a guard stalls.
    private func gameMouseMovementStamp() -> UInt32 {
        CGEventSource.counterForEventType(.hidSystemState, eventType: .mouseMoved)
            &+ CGEventSource.counterForEventType(.hidSystemState, eventType: .leftMouseDragged)
            &+ CGEventSource.counterForEventType(.hidSystemState, eventType: .rightMouseDragged)
            &+ CGEventSource.counterForEventType(.hidSystemState, eventType: .otherMouseDragged)
    }

    private func withGameMouse(at point: CGPoint, owner: GamePosts<GameControl, CGEvent>,
                               _ body: (CGPoint, UInt32) throws -> Void) throws {
        try requireUncovered(point)
        let covered = DispatchQueue.main.sync { chatCovers(point) }
        if covered {
            DispatchQueue.main.sync { passThrough(true) }
            Thread.sleep(forTimeInterval: 0.06)
        }
        defer {
            if covered { DispatchQueue.main.sync { passThrough(false) } }
        }
        try requireFront()
        guard !safety.needsLook, owner.end == nil else { throw GameWindow.lost }
        // HID counters do not include our session-injected move. If any real
        // motion occurs during the click (even out and back), forgo the warp.
        let stamp = gameMouseMovementStamp()
        guard let before = CGEvent(source: nil)?.location, gameMouseMovementStamp() == stamp else { throw GameWindow.lost }
        try body(before, stamp)
    }

    /// Starts new rules, or goes on with the ones it has, and tells after a while how it went.
    private func play(_ args: [String: Any], _ away: Bool, _ task: Int) throws -> [String: Any] {
        guard !away else { throw Self.needsFront }
        if let list = args["rules"] as? [[String: Any]] {
            let things = args["things"] as? [[String: Any]] ?? [], first = args["start"] as? [String] ?? []
            let rules = try list.map { rule -> Reflex.Rule in
                let act: Reflex.Act
                if let key = rule["press"] as? String { act = .press(key) } else if let key = rule["hold"] as? String { act = .hold(key) }
                else if let name = rule["click"] as? String { act = .clickThing(name) }
                else if let place = rule["click"] as? [Double], place.count == 2 { act = .click(place) } else { throw Failure("A rule does nothing.") }
                return Reflex.Rule(when: rule["when"] ?? 0, act: act, seconds: (rule["ms"] as? Double ?? 50) / 1000, every: (rule["every"] as? Double ?? 150) / 1000)
            }
            let keys = first + rules.compactMap { if case .press(let k) = $0.act { k } else if case .hold(let k) = $0.act { k } else { nil } }
            let codes = Dictionary(try keys.map { ($0, try Self.keyCode($0)) }) { $1 }
            player?.stop()
            player = nil
            guard let revision = operationRevision else { throw GameWindow.lost }
            let target = try screen.requireTarget()
            // Game tasks retain their original pin. The legacy rules tool can
            // still start outside game mode, pinned once to its starting window.
            if requiresGamePin, gameWindow == nil { throw GameWindow.lost }
            let window = try gameWindow ?? GameWindow(target)
            guard target.processIdentifier == window.pid else { throw GameWindow.lost }
            let epoch = safety.keyboardTargetEpoch
            let permitted = gamePermission(task, revision, epoch, window.pid)
            let owned: GamePosts<GameControl, CGEvent> = gamePosts(task, revision, epoch, window.pid)
            var installed = false
            defer { if !installed { owned.finish(GameWindow.lost.text) } }
            let points = things.compactMap { ($0["at"] ?? $0["not_at"]) as? [Double] }
            player = try screen.filming(args["version"] as? Int ?? 0, points) { [self] map, colors, filter, config in
                guard permitted(), map.window == window.frame else { throw GameWindow.lost }
                try window.validate([])
                var colors = colors[...]
                let made = try things.map { thing -> Reflex.Thing in
                    let color: [Int]
                    if let hex = (thing["color"] as? String).flatMap({ Int($0.dropFirst(), radix: 16) }) { color = [hex >> 16, hex >> 8 & 255, hex & 255] }
                    else if let one = colors.popFirst() { color = one } else { throw Failure("A thing has no colour.") }
                    return Reflex.Thing(name: thing["name"] as? String ?? "", color: color, other: thing["not_at"] != nil,
                                        tolerance: Int(thing["tolerance"] as? Double ?? 40), area: thing["area"] as? [Double], around: thing["around"] as? String)
                }
                let new = Player(Reflex(things: made, rules: rules, until: args["until"]), inputEnded: { owned.end }, finishInput: owned.finish)
                var checked: UInt64 = 0  // only used on the player's thread
                let guarded = { [self] in
                    guard permitted(), owned.end == nil else { throw GameWindow.lost }
                    try check(task)
                    try requireFront()
                    let now = DispatchTime.now().uptimeNanoseconds
                    if now - checked > 300_000_000 {  // AX is slower than the foreground poll
                        try window.validate([])
                        checked = DispatchTime.now().uptimeNanoseconds
                    }
                    guard permitted(), owned.end == nil else { throw GameWindow.lost }
                }
                try await new.start(filter, config, first: first, wrap: { [self] body in
                    try guarded()
                    try typingLatin(Array(codes.values), task, body)
                }, act: { [self] action, frameLive in
                    func ready() -> Bool { frameLive() && !IsSecureEventInputEnabled() }
                    switch action {
                    case .down(let key):
                        // Before every key: the one before, a click or the page itself may have moved the focus.
                        // Many games do not report a focus; then the system's own sign that a password is being entered decides, as for other keys.
                        try requireOwnFocus(secureAllowed: false)
                        try guarded()
                        let code = CGKeyCode(codes[key]!.0)
                        guard !CGEventSource.keyState(.hidSystemState, key: code),
                              let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true),
                              let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false) else { throw GameWindow.lost }
                        try window.validate([])
                        try owned.post(owning: (.key(code), up), ready: ready, make: { down })
                    case .up(let key):
                        owned.release(.key(CGKeyCode(codes[key]!.0)))
                    case .click(let x, let y):
                        if let point = map.point(x: x, y: y) {
                            try withGameMouse(at: point, owner: owned) { before, stamp in
                                var completed = false
                                defer { if !completed { owned.finish(GameWindow.lost.text) } }
                                try guarded()
                                try window.validate([point])
                                guard !CGEventSource.buttonState(.hidSystemState, button: .left),
                                      let move = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved,
                                                         mouseCursorPosition: point, mouseButton: .left) else { throw GameWindow.lost }
                                let (down, up) = try Self.clickEvents(at: point, button: .left, count: 1)
                                guard CGEvent(source: nil)?.location == before, gameMouseMovementStamp() == stamp else { throw GameWindow.lost }
                                try owned.post(ready: ready, make: { move })
                                guard window.stillFront([point]) else { throw GameWindow.lost }
                                guard CGEvent(source: nil)?.location == point, gameMouseMovementStamp() == stamp else { throw GameWindow.lost }
                                try owned.post(owning: (.button, up), ready: ready, make: { down })
                                Thread.sleep(forTimeInterval: 0.03)
                                owned.release(.button)
                                let restore = GameCursorRestore(original: before, owned: point, stamp: stamp)
                                restore.restore(on: owned, foreground: { window.stillFront([point]) },
                                                position: { CGEvent(source: nil)?.location },
                                                movement: gameMouseMovementStamp, warp: { CGWarpMouseCursorPosition($0) })
                                completed = true
                            }
                        }
                    }
                }, guarded: guarded, permitted: permitted, inFront: { window.stillFront([]) })
                return new
            }
            installed = true
        }
        guard let player else { throw Failure("Nothing is being played. Send rules.") }
        let (text, image) = try player.watch(args["seconds"] as? Double ?? 10) { try check(task) }
        if !player.ended.isEmpty { self.player = nil }
        var answer: [String: Any] = ["text": text]
        answer["image"] = image
        return answer
    }

    private func freeKeyboard(_ task: Int) throws {
        guard try DispatchQueue.main.sync(execute: { () throws -> Bool in
            try check(task)
            guard chatIsKey() else { return false }
            releaseFocus()
            return true
        }) else { return }
        Thread.sleep(forTimeInterval: 0.05)
    }

    func check(_ task: Int) throws {
        guard safety.allows(task) else { throw Failure("The user stopped this task.") }
        guard !safety.menuOpen else { throw Failure("The user has the menu of \(Main.isMathbong ? Main.appName : "jjabkydive") open. Stop here and tell them what is left.") }
        guard !(Thread.isMainThread ? chatHasDraft() : DispatchQueue.main.sync(execute: chatHasDraft)),
              let revision = safety.permission(task), operationRevision == nil || revision == operationRevision else {
            throw Failure("Paused. Wait for the user to resume, then look again.")
        }
    }

    /// macOS sometimes asks again whether we may record the screen. That is not the user leaving the app.
    private func waitForSystemDialog(_ task: Int) throws {
        for _ in 0..<600 {
            try check(task)
            let front = DispatchQueue.main.sync { NSWorkspace.shared.frontmostApplication?.bundleIdentifier }
            guard front == "com.apple.UserNotificationCenter" else { return }
            Thread.sleep(forTimeInterval: 0.1)
        }
        throw Failure("macOS is showing a dialog. Ask the user to answer it and say continue.")
    }

    private func requireFront() throws {
        let target = try screen.requireTarget()
        guard Self.frontmost() == target.processIdentifier else {
            throw Failure("The user went to another app just now. Call look and go on; it works in the background from here.")
        }
        guard !DispatchQueue.main.sync(execute: chatIsKey) else { throw Failure("The chat window still has the keyboard. Try again.") }
    }

    /// Asked from the window server: NSWorkspace's own value only updates with the main run loop.
    static func frontmost() -> pid_t? {
        if Thread.isMainThread { return NSWorkspace.shared.frontmostApplication?.processIdentifier }
        return DispatchQueue.main.sync { NSWorkspace.shared.frontmostApplication?.processIdentifier }
    }

    private func requireFocus(secureAllowed: Bool, _ away: Bool = false) throws {
        let target = try screen.requireTarget()
        let now = focusNode(target)
        guard now?.element == seenFocus?.element, now?.role == seenFocus?.role, now?.label == seenFocus?.label else {
            throw Failure("The keyboard focus moved just now. Nothing was typed. Call look and try again.")
        }
        try away ? requireFocusAway(secureAllowed: secureAllowed) : requireOwnFocus(secureAllowed: secureAllowed)
    }

    /// The keyboard goes to the target app, and not into a password field.
    private func requireOwnFocus(secureAllowed: Bool) throws {
        let target = try screen.requireTarget()
        if let focus = screen.focused(), let pid = focus.pid {
            // Safari's page content lives in another process, but its window belongs to Safari.
            guard pid == target.processIdentifier || focus.child(kAXWindowAttribute)?.pid == target.processIdentifier else {
                throw Failure("The keyboard focus is in another app. Click the field first.")
            }
            if focus.isSecure && !secureAllowed { throw Failure("This is a password field. The user has to type it.") }
        } else {
            try requireFront()  // the app does not report focus
            if IsSecureEventInputEnabled() && !secureAllowed { throw Failure("A password is being entered. The user has to type it.") }
        }
    }

    // MARK: Working while the user is in another app
    // Everything here goes to the target process alone. The pointer, the user's keyboard focus and the clipboard stay untouched.

    /// The user is in another app than the one Claude works in.
    private var isAway: Bool {
        guard let target = screen.target, !target.isTerminated else { return false }
        // While the user writes in the bar, the keyboard is theirs although the app is still in front.
        return Self.frontmost() != target.processIdentifier || DispatchQueue.main.sync(execute: chatHasDraft)
    }

    private static let needsFront = Failure("This only works with the app in front, and the user is in another app. "
        + "Call open_app with front=true for a short visit, then look and go on; the user gets their app back when you are done.")

    private func requireFocusAway(secureAllowed: Bool) throws {
        guard !safety.needsLook else { throw Failure("The user stepped in. Call look first.") }
        guard isAway else { throw Failure("The user came to this app just now. Call look and go on.") }
        if let focus = focusNode(try screen.requireTarget())?.element {
            if focus.isSecure && !secureAllowed { throw Failure("This is a password field. The user has to type it.") }
        } else if !secureAllowed { throw Failure("Nothing in the app has the keyboard focus. Click a field first.") }
    }

    private func postAway(_ code: Int, _ flags: CGEventFlags, _ character: String?, _ task: Int) throws {
        try check(task)
        let pid = try screen.requireTarget().processIdentifier
        for isDown in [true, false] {
            guard let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: isDown) else { continue }
            event.flags = flags
            // Given as a character, so the user's input language does not matter.
            if let units = character.map({ Array($0.utf16) }) { event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units) }
            event.setIntegerValueField(.eventSourceUserData, value: Self.marker)
            event.postToPid(pid)
            Thread.sleep(forTimeInterval: 0.004)  // 0.001 also worked in Chrome; this leaves room for slower apps
        }
    }

    /// One character at a time: web pages ignore longer strings in one key event.
    private func typeAway(_ text: String, _ task: Int) throws {
        guard let field = focusNode(try screen.requireTarget()), Screen.editable.contains(field.role) else {
            throw Failure("The keyboard focus is not in a text field. Click the field first.")
        }
        let isLine = field.role != "AXTextArea"
        if !isLine, text.contains(where: \.isNewline) {
            let bundle = (try screen.requireTarget().bundleIdentifier ?? "").lowercased()
            // A pasted line break stays text; here it may have to be a key, which runs commands in a terminal.
            guard !Self.terminals.contains(where: { bundle.hasPrefix($0) }) else {
                throw Failure("Line breaks cannot be typed into a terminal or code editor while the user is in another app. Type one line without them.")
            }
            guard describedAway else { throw Failure("The user went to another app just now. Nothing was typed. Try again.") }
        }
        // Native fields take it all at once.
        if !screen.targetIsWeb, !isLine || !text.contains(where: \.isNewline) {
            try requireFocusAway(secureAllowed: false)
            if try insertAway(text, in: field.element, task) { return }
        }
        for (index, character) in text.enumerated() {
            do {
                try requireFocusAway(secureAllowed: false)
                guard focusNode(try screen.requireTarget())?.element == field.element else { throw Failure("The cursor left the field. Call look.") }
            } catch let failure as Failure { throw Failure("Stopped after \(index) of \(text.count) characters. " + failure.text) }
            if character.isNewline, !isLine {
                // Enter alone would send a message in many apps. Without any key is best, where the app supports it.
                if try !insertAway("\n", in: field.element, task) { try postAway(kVK_Return, .maskShift, nil, task) }
            } else {
                try postAway(kVK_ANSI_A, [], character.isNewline ? " " : String(character), task)
            }
        }
    }

    /// Native fields take text directly; web pages report success but ignore it.
    private func insertAway(_ text: String, in field: AXUIElement, _ task: Int) throws -> Bool {
        try check(task)
        guard !screen.targetIsWeb else { return false }
        let before: String? = field.get(kAXValueAttribute)
        try check(task)
        guard before != nil, AXUIElementSetAttributeValue(field, kAXSelectedTextAttribute as CFString, text as CFString) == .success else { return false }
        for _ in 0..<4 {
            if (field.get(kAXValueAttribute) as String?) != before { return true }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return false
    }

    /// Shortcuts that do the same whatever has the keyboard focus.
    private static let focusFree: Set<String> = ["cmd+t", "cmd+n", "cmd+l", "cmd+f"]

    private func pressAway(_ combos: [String], _ task: Int) throws {
        for (index, combo) in combos.enumerated() {
            let (code, flags) = try Self.keyCode(combo), harmless = [kVK_Tab, kVK_Return, kVK_Escape].contains(code)
            func guarded() throws {
                if Self.focusFree.contains(combo), seenFocus == nil, focusNode(try screen.requireTarget()) == nil {
                    guard !safety.needsLook else { throw Failure("The user stepped in. Call look first.") }
                    guard isAway else { throw Failure("The user came to this app just now. Call look and go on.") }
                    guard !IsSecureEventInputEnabled() else { throw Failure("A password is being entered. Try again later.") }
                } else { try index == 0 ? requireFocus(secureAllowed: harmless, true) : requireFocusAway(secureAllowed: harmless) }
                try check(task)
            }
            do {
                if index > 0 { Thread.sleep(forTimeInterval: 0.03) }
                try guarded()
                if flags.isDisjoint(with: [.maskCommand, .maskControl, .maskAlternate]) {
                    let letter = combo.split(separator: "+").last.map(String.init) ?? ""
                    let character = letter.count == 1 ? (flags.contains(.maskShift) ? letter.uppercased() : letter) : nil
                    try postAway(code, flags, character, task)
                    continue
                }
                // Keys with cmd only reach the app in front. In a text field some can be done directly, the others from the menu.
                let target = try screen.requireTarget(), focus = focusNode(target)
                if let focus, Screen.editable.contains(focus.role), ["cmd+a", "cmd+up", "cmd+down"].contains(combo) {
                    let length = (focus.element.get(kAXValueAttribute) as String?)?.utf16.count ?? 0
                    try select(CFRange(location: combo == "cmd+down" ? length : 0, length: combo == "cmd+a" ? length : 0), in: focus.element, task: task)
                } else {
                    // The slow part first, so that nothing can change between the last check and the press.
                    if [kVK_ANSI_V, kVK_ANSI_C, kVK_ANSI_X].contains(code) { returnClipboard() }
                    guard let item = Self.menuItem(combo, in: AXUIElement.app(target.processIdentifier)) else { throw Self.needsFront }
                    guard focusNode(target)?.element == focus?.element else { throw Failure("The keyboard focus moved just now. Call look and try again.") }
                    try guarded()
                    let result = AXUIElementPerformAction(item, kAXPressAction as CFString)
                    guard result == .success || result == .cannotComplete else { throw Self.needsFront }
                }
            } catch let failure as Failure { throw Failure("Stopped after \(index) keys. " + failure.text) }
        }
    }

    /// The menu item with this shortcut, if it can be used now.
    static func menuItem(_ combo: String, in app: AXUIElement) -> AXUIElement? {
        guard let (_, flags) = try? keyCode(combo), let key = combo.split(separator: "+").last, key.count == 1, let bar = app.child(kAXMenuBarAttribute) else { return nil }
        // As in Carbon: 0 is cmd alone, 8 means without cmd.
        let wanted = (flags.contains(.maskShift) ? 1 : 0) + (flags.contains(.maskAlternate) ? 2 : 0) + (flags.contains(.maskControl) ? 4 : 0) + (flags.contains(.maskCommand) ? 0 : 8)
        for title in ((bar.get(kAXChildrenAttribute) as [AXUIElement]?) ?? []).dropFirst() {  // not the Apple menu: sleep, log out
            for menu in (title.get(kAXChildrenAttribute) as [AXUIElement]?) ?? [] {
                for item in (menu.get(kAXChildrenAttribute) as [AXUIElement]?) ?? [] {
                    guard let letter: String = item.get(kAXMenuItemCmdCharAttribute), letter.lowercased() == key,
                          item.get(kAXMenuItemCmdModifiersAttribute) as Int? == wanted else { continue }
                    return item.get(kAXEnabledAttribute) as Bool? == false ? nil : item
                }
            }
        }
        return nil
    }

    /// Checked afterwards: typing over a selection that did not happen would add text instead of replacing it.
    private func select(_ range: CFRange, in field: AXUIElement, task: Int) throws {
        var wanted = range
        guard let value = AXValueCreate(.cfRange, &wanted) else { throw Self.needsFront }
        try check(task)
        AXUIElementSetAttributeValue(field, kAXSelectedTextRangeAttribute as CFString, value)
        for _ in 0..<10 {
            var now = CFRange()
            var raw: CFTypeRef?
            if AXUIElementCopyAttributeValue(field, kAXSelectedTextRangeAttribute as CFString, &raw) == .success, let raw,
               CFGetTypeID(raw) == AXValueGetTypeID(), AXValueGetValue(raw as! AXValue, .cfRange, &now),
               now.location == range.location, now.length == range.length { return }
            Thread.sleep(forTimeInterval: 0.05)
        }
        throw Self.needsFront
    }

    /// ponytail: whole pages only; the wheel needs the pointer
    private func scrollAway(_ direction: String, _ amount: Int, _ task: Int) throws {
        guard ["up", "down"].contains(direction) else { throw Self.needsFront }
        let pages = max(1, amount / 20)
        for _ in 0..<pages {
            try requireFocusAway(secureAllowed: true)
            try postAway(direction == "up" ? kVK_PageUp : kVK_PageDown, [], nil, task)
            Thread.sleep(forTimeInterval: 0.15)
        }
    }

    // MARK: Clicking, scrolling and typing in front

    static func clickButton(_ args: [String: Any]) throws -> CGMouseButton {
        switch (args["button"] ?? "left") as? String {
        case "left": return .left
        case "right":
            guard args["double"] as? Bool != true else { throw Failure("Right clicks cannot be double clicks.") }
            return .right
        default: throw Failure("Use left or right for button.")
        }
    }

    private func screenshotPoint(_ args: [String: Any], _ away: Bool) throws -> CGPoint {
        guard args["element"] == nil, let version = args["version"] as? Int,
              let x = args["x"] as? Double, let y = args["y"] as? Double else {
            throw Failure("Give an element id, or version, x and y.")
        }
        guard !away else { throw Self.needsFront }
        return try screen.point(version: version, x: x, y: y)
    }

    private func click(_ args: [String: Any], _ away: Bool, _ task: Int) throws {
        let button = try Self.clickButton(args)
        guard button == .left || !away else { throw Self.needsFront }
        let double = args["double"] as? Bool ?? false
        clicked = nil
        if let id = args["element"] as? String {
            let node = try screen.versions.element(id)
            if !Screen.editable.contains(node.role) {
                try screen.confirm(id)
                // Reading can take a while; the user may have stepped in or changed apps.
                guard !safety.needsLook else { throw Failure("The user stepped in. Call look first.") }
                guard isAway == away else { throw Failure("The user changed apps just now. Call look and go on.") }
                if !away { try requireFront() }
            }
            guard node.element.role == node.role, node.element.label == node.label else { throw Versions<Node>.stale }
            clicked = node.element
            var names: CFArray?
            AXUIElementCopyActionNames(node.element, &names)
            if button == .left, !double, !Screen.editable.contains(node.role), (names as? [String])?.contains(kAXPressAction) == true {
                try check(task)
                let result = AXUIElementPerformAction(node.element, kAXPressAction as CFString)
                // A menu that stays open makes the call time out although it worked.
                if result == .success || result == .cannotComplete { return }
            }
            if away {
                guard !double, Screen.editable.contains(node.role) else { throw Self.needsFront }
                let bundle = try screen.requireTarget().bundleIdentifier ?? ""
                guard !frontOnly.contains(bundle) else { throw Self.needsFront }
                try check(task)
                AXUIElementSetAttributeValue(node.element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                for _ in 0..<10 where !isOnClicked(focusNode(try screen.requireTarget())?.element) { Thread.sleep(forTimeInterval: 0.05) }
                guard isOnClicked(focusNode(try screen.requireTarget())?.element) else {
                    if focusNode(try screen.requireTarget()) == nil { frontOnly.insert(bundle) }  // it never tells, so do not wait for it again
                    throw Self.needsFront
                }
                let end = (node.element.get(kAXValueAttribute) as String?)?.utf16.count ?? 0
                if !node.element.isSecure { try? select(CFRange(location: end, length: 0), in: node.element, task: task) }
                return
            }
            guard let frame = node.element.frame, frame.width > 0, frame.height > 0 else { throw Versions<Node>.stale }
            try mouseClick(CGPoint(x: frame.midX, y: frame.midY), double, task, button: button)
        } else {
            try mouseClick(screenshotPoint(args, away), double, task, button: button)
        }
    }

    /// Runs `body` with the pointer's place restored and the chat window letting the mouse through.
    private func withMouse(at point: CGPoint, _ body: () throws -> Void) throws {
        try requireUncovered(point)
        let before = CGEvent(source: nil)?.location
        let covered = DispatchQueue.main.sync { chatCovers(point) }  // only then the windows have to change, which takes a moment
        if covered {
            DispatchQueue.main.sync { passThrough(true) }
            Thread.sleep(forTimeInterval: 0.06)
        }
        defer {
            Thread.sleep(forTimeInterval: covered ? 0.1 : 0.02)
            if covered { DispatchQueue.main.sync { passThrough(false) } }
            if let before { CGWarpMouseCursorPosition(before) }
        }
        try requireFront()
        guard !safety.needsLook else { throw Failure("The user stepped in. Call look first.") }
        try body()
    }

    private func requireUncovered(_ point: CGPoint) throws {
        let target = try screen.requireTarget().processIdentifier
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        for window in windows {
            guard let pid = window[kCGWindowOwnerPID as String] as? pid_t, pid != getpid(),
                  let bounds = window[kCGWindowBounds as String] as? NSDictionary, let frame = CGRect(dictionaryRepresentation: bounds),
                  frame.contains(point) else { continue }
            if pid == target { return }
            if window[kCGWindowLayer as String] as? Int == 0 { break }  // overlays of other tools sit on higher layers
        }
        throw Failure("Another window covers that spot, or it is outside the app.")
    }

    static func clickEvents(at point: CGPoint, button: CGMouseButton, count: Int) throws -> (CGEvent, CGEvent) {
        guard let down = CGEvent(mouseEventSource: nil, mouseType: button == .right ? .rightMouseDown : .leftMouseDown,
                                 mouseCursorPosition: point, mouseButton: button),
              let up = CGEvent(mouseEventSource: nil, mouseType: button == .right ? .rightMouseUp : .leftMouseUp,
                               mouseCursorPosition: point, mouseButton: button) else { throw Failure("Could not create mouse events.") }
        for event in [down, up] {
            event.setIntegerValueField(.mouseEventClickState, value: Int64(count))
        }
        return (down, up)
    }

    private func mouseClick(_ point: CGPoint, _ double: Bool, _ task: Int, button: CGMouseButton = .left) throws {
        try withMouse(at: point) {
            guard !CGEventSource.buttonState(.hidSystemState, button: button) else { throw Failure("The mouse button is held.") }
            try post(CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left), task)
            for count in 1...(double ? 2 : 1) {
                let (down, up) = try Self.clickEvents(at: point, button: button, count: count)
                try post(down, task)
                Thread.sleep(forTimeInterval: 0.03)
                send(up)  // never leave the button held down, even when stopped
            }
        }
    }

    struct Scroll {
        let direction: String
        let amount: Int

        init(_ args: [String: Any]) throws {
            guard let direction = args["direction"] as? String, ["up", "down", "left", "right"].contains(direction),
                  let amount = (args["amount"] ?? 10) as? Int, (1...100).contains(amount) else {
                throw Failure("Give a direction (up, down, left or right) and optionally 1 to 100 lines.")
            }
            self.direction = direction
            self.amount = amount
        }

        func wheel(at point: CGPoint) throws -> CGEvent {
            let vertical = direction == "up" || direction == "down"
            let delta = Int32(direction == "up" || direction == "left" ? amount : -amount)
            guard let wheel = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2,
                                      wheel1: vertical ? delta : 0, wheel2: vertical ? 0 : delta, wheel3: 0) else {
                throw Failure("Could not create a wheel event.")
            }
            wheel.flags = []
            wheel.location = point
            return wheel
        }
    }

    private func scroll(_ args: [String: Any], _ away: Bool, _ task: Int) throws {
        let request = try Scroll(args)
        let point: CGPoint
        if args["x"] != nil || args["y"] != nil {
            point = try screenshotPoint(args, away)
        } else {
            guard args["element"] == nil || args["element"] is String else { throw Failure("Give an element id.") }
            if away { return try scrollAway(request.direction, request.amount, task) }
            let area: CGRect?
            if let id = args["element"] as? String { area = try screen.versions.element(id).element.frame }
            else { area = try screen.window().frame }
            guard let area, !area.isEmpty else { throw Versions<Node>.stale }
            point = CGPoint(x: area.midX, y: area.midY)
        }
        try withMouse(at: point) {
            guard let move = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left) else {
                throw Failure("Could not move the pointer.")
            }
            try post(move, task)
            // Let the window server route the move before it chooses the wheel recipient.
            Thread.sleep(forTimeInterval: 0.03)
            try requireFront()
            try requireUncovered(point)
            guard !safety.needsLook else { throw Failure("The user stepped in. Call look first.") }
            try post(request.wheel(at: point), task)
        }
    }

    /// The user's clipboard while it holds Claude's text.
    private var borrowed: (items: [NSPasteboardItem], count: Int, until: Date)?

    /// Waits until the last paste has surely been read, then puts the user's clipboard back, unless they copied something meanwhile.
    func returnClipboard() {
        guard let mine = borrowed else { return }
        borrowed = nil
        Thread.sleep(until: mine.until)
        let board = NSPasteboard.general
        guard board.changeCount == mine.count else { return }
        board.clearContents()
        if !mine.items.isEmpty { board.writeObjects(mine.items) }
    }

    /// Pasting avoids the Korean input method and never presses Enter.
    private func paste(_ text: String, _ task: Int) throws {
        let board = NSPasteboard.general
        let saved = (board.pasteboardItems ?? []).map { item in
            let copy = NSPasteboardItem()
            for type in item.types { if let data = item.data(forType: type) { copy.setData(data, forType: type) } }
            return copy
        }
        let field = focusNode(try screen.requireTarget())?.element
        let before: String? = field?.get(kAXValueAttribute)
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        // Asks clipboard managers not to keep this.
        item.setData(Data(), forType: .init("org.nspasteboard.TransientType"))
        try check(task)
        board.clearContents()
        board.writeObjects([item])
        borrowed = (saved, board.changeCount, Date().addingTimeInterval(0.4))  // slow apps read the clipboard late
        defer { Self.queue.asyncAfter(deadline: .now() + 0.4) { [weak self] in self?.returnClipboard() } }
        try key(kVK_ANSI_V, .maskCommand, task)

        // One more copy of the whole text in the field proves that the clipboard has been read. Anything less might be
        // something else changing there, and giving the clipboard back too early would paste what the user had copied.
        let bundle = (screen.target?.bundleIdentifier ?? "").lowercased()
        guard let field, let before, !text.isEmpty, !Self.terminals.contains(where: { bundle.hasPrefix($0) }) else { return }
        let copies = Self.count(text, in: before)
        for _ in 0..<15 {
            Thread.sleep(forTimeInterval: 0.01)
            guard let now: String = field.get(kAXValueAttribute) else { return }
            if Self.count(text, in: now) > copies {
                borrowed?.until = .distantPast
                returnClipboard()
                return
            }
        }
    }

    static func count(_ text: String, in value: String) -> Int { value.components(separatedBy: text).count - 1 }

    private func key(_ code: Int, _ flags: CGEventFlags, _ task: Int) throws {
        guard !CGEventSource.keyState(.hidSystemState, key: CGKeyCode(code)),
              let down = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: false) else { throw Failure("Key unavailable or held.") }
        down.flags = flags
        up.flags = flags
        try post(down, task)
        send(up)
    }

    private func post(_ event: CGEvent?, _ task: Int) throws {
        try check(task)
        guard !safety.needsLook else { throw Versions<Node>.stale }
        send(event)
    }

    private func send(_ event: CGEvent?) {
        guard let event else { return }
        screen.snapshots.expire()
        event.setIntegerValueField(.eventSourceUserData, value: Self.marker)
        event.post(tap: .cghidEventTap)
    }

    private static let keys: [String: Int] = [
        "enter": kVK_Return, "return": kVK_Return, "tab": kVK_Tab, "escape": kVK_Escape, "esc": kVK_Escape, "space": kVK_Space,
        "delete": kVK_Delete, "backspace": kVK_Delete, "forward_delete": kVK_ForwardDelete,
        "up": kVK_UpArrow, "down": kVK_DownArrow, "left": kVK_LeftArrow, "right": kVK_RightArrow,
        "home": kVK_Home, "end": kVK_End, "page_up": kVK_PageUp, "page_down": kVK_PageDown,
        "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D, "e": kVK_ANSI_E, "f": kVK_ANSI_F, "g": kVK_ANSI_G,
        "h": kVK_ANSI_H, "i": kVK_ANSI_I, "j": kVK_ANSI_J, "k": kVK_ANSI_K, "l": kVK_ANSI_L, "m": kVK_ANSI_M, "n": kVK_ANSI_N,
        "o": kVK_ANSI_O, "p": kVK_ANSI_P, "q": kVK_ANSI_Q, "r": kVK_ANSI_R, "s": kVK_ANSI_S, "t": kVK_ANSI_T, "u": kVK_ANSI_U,
        "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X, "y": kVK_ANSI_Y, "z": kVK_ANSI_Z,
        "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3, "4": kVK_ANSI_4, "5": kVK_ANSI_5, "6": kVK_ANSI_6,
        "7": kVK_ANSI_7, "8": kVK_ANSI_8, "9": kVK_ANSI_9,
        "/": kVK_ANSI_Slash, ",": kVK_ANSI_Comma, ".": kVK_ANSI_Period, "-": kVK_ANSI_Minus, "=": kVK_ANSI_Equal,
        "[": kVK_ANSI_LeftBracket, "]": kVK_ANSI_RightBracket,
    ]

    static func keyCode(_ combo: String) throws -> (Int, CGEventFlags) {
        let parts = combo.lowercased().split(separator: "+", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        guard let last = parts.last, let code = keys[last] else { throw Failure("Unknown key \(combo).") }
        var flags: CGEventFlags = []
        for part in parts.dropLast() {
            switch part {
            case "cmd": flags.insert(.maskCommand)
            case "ctrl": flags.insert(.maskControl)
            case "alt": flags.insert(.maskAlternate)
            case "shift": flags.insert(.maskShift)
            default: throw Failure("Unknown modifier \(part). Use cmd, ctrl, alt, shift.")
            }
        }
        return (code, flags)
    }

    // MARK: Apps

    struct Found {
        let url: URL, name: String, bundle: String
        var info: [String: Any] { ["name": name, "bundle": bundle] }
    }

    static func find(_ wanted: String) throws -> Found {
        func found(_ url: URL) -> Found? {
            guard let bundle = Bundle(url: url)?.bundleIdentifier, bundle != Bundle.main.bundleIdentifier else { return nil }
            let shown = FileManager.default.displayName(atPath: url.path)
            return Found(url: url, name: shown.hasSuffix(".app") ? String(shown.dropLast(4)) : shown, bundle: bundle)
        }
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: wanted), let app = found(url) { return app }
        let running = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        if let url = running.first(where: { $0.localizedName?.caseInsensitiveCompare(wanted) == .orderedSame })?.bundleURL,
           let app = found(url) { return app }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        for folder in ["/Applications", "/System/Applications", "/System/Applications/Utilities", "/Applications/Utilities", home + "/Applications"] {
            for file in (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [] where file.hasSuffix(".app") {
                let path = folder + "/" + file
                let names = [String(file.dropLast(4)), FileManager.default.displayName(atPath: path)]
                if names.contains(where: { $0.caseInsensitiveCompare(wanted) == .orderedSame }), let app = found(URL(fileURLWithPath: path)) { return app }
            }
        }
        throw Failure("No app named \(wanted).")
    }

    private func setTarget(_ app: NSRunningApplication, _ task: Int) throws {
        guard safety.retarget(app.processIdentifier, task) else { throw Failure("The user stopped this task.") }
        screen.target = app
    }

    /// Coming to the front while the user is in another app: only for what the background cannot do, and never while they type or click.
    private func prepareVisit(_ bundle: String, _ task: Int) throws {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first(where: \.isFinishedLaunching) else {
            throw Failure("It is not running yet. Open it without front first.")
        }
        for _ in 0..<300 {
            try check(task)
            // All in one go on the main thread, where the user's input is seen, and right before the app comes forward.
            let ready = DispatchQueue.main.sync { () -> Bool in
                guard safety.quiet, !chatHasDraft(), !IsSecureEventInputEnabled(), !safety.menuOpen,
                      let from = NSWorkspace.shared.frontmostApplication,
                      safety.retarget(app.processIdentifier, task) else { return false }  // from now on, what the user does there counts as stepping in
                if visit?.task != task { visit = (from, task) }
                return true
            }
            if ready { return }
            Thread.sleep(forTimeInterval: 0.1)
        }
        throw Failure("The user is typing all the time, or a password is being entered. Tell them what is left.")
    }

    private static func hasWindowHere(_ pid: pid_t) -> Bool {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return windows.contains { $0[kCGWindowLayer as String] as? Int == 0 && $0[kCGWindowOwnerPID as String] as? pid_t == pid }
    }

    /// On the main thread, when the task is over. Not if the user has gone somewhere else by themselves.
    func returnToUser(_ task: Int) {
        defer { visit = nil }
        guard !safety.hasDraft, !chatHasDraft(), let visit, visit.task == task, case let app = visit.from, !app.isTerminated, !safety.needsLook, let url = app.bundleURL,  // needsLook: the user is working there now
              NSWorkspace.shared.frontmostApplication?.processIdentifier == safety.target else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }

    /// The only way the target changes.
    private func open(_ wanted: String, front: Bool, _ task: Int) throws -> String {
        let app = try Self.find(wanted)
        try check(task)
        // A visit watches the new app before it is the target. However this ends, both have to be the same app again.
        defer { if let now = screen.target { _ = safety.retarget(now.processIdentifier, task) } }
        if front, isAway { try prepareVisit(app.bundle, task) }
        // Opening an app that is already there could pull its window, or the user, to another desktop.
        if !front, let running = NSRunningApplication.runningApplications(withBundleIdentifier: app.bundle).first(where: { $0.isFinishedLaunching }) {
            let element = AXUIElement.app(running.processIdentifier)
            if element.child(kAXFocusedWindowAttribute) ?? element.child(kAXMainWindowAttribute) != nil {
                try setTarget(running, task)
                return "\(app.name) is now the target."
            }
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = front
        try DispatchQueue.main.sync {
            try check(task)
            NSWorkspace.shared.openApplication(at: app.url, configuration: config)
        }
        for _ in 0..<80 {
            Thread.sleep(forTimeInterval: 0.1)
            try check(task)
            let found = DispatchQueue.main.sync {
                front ? NSWorkspace.shared.frontmostApplication
                    : NSRunningApplication.runningApplications(withBundleIdentifier: app.bundle).first { $0.isFinishedLaunching }
            }
            if let found, found.bundleIdentifier == app.bundle {
                try setTarget(found, task)
                // Its window may be on another desktop, and macOS slides there first.
                for _ in 0..<20 where front && !Self.hasWindowHere(found.processIdentifier) { Thread.sleep(forTimeInterval: 0.1) }
                Thread.sleep(forTimeInterval: 0.5)
                try check(task)
                return "\(app.name) is now the target."
            }
        }
        throw Failure("\(app.name) did not open. The target did not change.")
    }
}
