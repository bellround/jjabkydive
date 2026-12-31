import Foundation

/// Main-owned retention for independently completing result attempts. No lock is
/// held while starting or cancelling: either operation may call back inline.
final class GameResultAttemptRegistry<Coordinator: AnyObject> {
    private struct Entry {
        let generation: UInt64
        let coordinator: Coordinator
        let cancel: (Coordinator) -> Void
    }
    private var entries: [UUID: Entry] = [:]

    func start(id: UUID, generation: UInt64, coordinator: Coordinator,
               cancel: @escaping (Coordinator) -> Void, start: (Coordinator) -> Void) {
        precondition(Thread.isMainThread && entries[id] == nil)
        entries[id] = Entry(generation: generation, coordinator: coordinator, cancel: cancel)
        start(coordinator)
    }

    func remove(id: UUID, coordinator: Coordinator) {
        precondition(Thread.isMainThread)
        guard entries[id]?.coordinator === coordinator else { return }
        entries.removeValue(forKey: id)
    }

    func cancelAll(generation: UInt64? = nil) {
        precondition(Thread.isMainThread)
        let ids = entries.compactMap { generation == nil || $0.value.generation == generation ? $0.key : nil }
        let detached = ids.compactMap { entries.removeValue(forKey: $0) }
        detached.forEach { $0.cancel($0.coordinator) }
    }
}

/// Immutable authority captured before an input is queued.
struct AdmittedGameTarget {
    let epoch: Int
    let pid: pid_t

    static func capture(revision: Int, permission: () -> Int?, epoch: () -> Int, target: () -> pid_t?) -> Self? {
        guard permission() == revision else { return nil }
        let observedEpoch = epoch()
        guard let pid = target(), pid > 0, epoch() == observedEpoch, permission() == revision else { return nil }
        return Self(epoch: observedEpoch, pid: pid)
    }

    func run<T>(_ body: (Int, pid_t) -> T) -> T { body(epoch, pid) }
}

/// Advisory only: this rejects known invalidations, not missed OS notifications.
struct GameFocusHandoff<Stamp> {
    let stamp: Stamp
    let current: (Stamp) -> Bool
    init?(stamp: Stamp?, current: @escaping (Stamp) -> Bool) {
        guard let stamp, current(stamp) else { return nil }
        self.stamp = stamp
        self.current = current
    }
    func isCurrent() -> Bool { current(stamp) }
}

/// One process-local attempt. Tokens are correlation only, never window identity.
struct GameSelectionState {
    enum Phase: Equatable { case ready, picking, confirming, checking, candidate, validating, confirmed, stale, finished }
    private(set) var phase: Phase = .ready
    private(set) var token: String?
    private(set) var task: Int?
    private(set) var revision: UInt64?
    private(set) var attempt: UInt64 = 0
    private(set) var invalidationStamp: UInt64 = 0

    mutating func begin(token: String, task: Int, present: (String) -> Void) -> Bool {
        guard phase == .ready, !token.isEmpty else { return false }
        self.token = token; self.task = task; phase = .picking
        present(token)
        return true
    }
    mutating func selected(token: String, task: Int) -> Bool {
        guard phase == .picking, self.token == token, self.task == task else { return false }
        phase = .confirming
        return true
    }
    mutating func bindRevision(_ revision: UInt64, token: String) -> Bool {
        guard phase == .confirming, self.token == token, self.revision == nil else { return false }
        self.revision = revision
        return true
    }
    mutating func check(token: String, revision: UInt64, attempt: UInt64, task: Int) -> Bool {
        guard (phase == .confirming || phase == .candidate), self.token == token,
              self.revision == revision, self.task == task, self.attempt < UInt64.max,
              attempt == self.attempt + 1 else { return false }
        self.attempt = attempt; phase = .checking
        return true
    }
    mutating func acquired(token: String, revision: UInt64, attempt: UInt64, task: Int, success: Bool) -> Bool {
        guard phase == .checking, self.token == token, self.revision == revision,
              self.attempt == attempt, self.task == task else { return false }
        phase = success ? .candidate : .confirming
        return true
    }
    mutating func confirm(token: String, revision: UInt64, task: Int) -> Bool {
        guard phase == .candidate, self.token == token, self.revision == revision, self.task == task else { return false }
        phase = .validating
        return true
    }
    /// Matching stamps reject observed focus changes, but notifications can be
    /// delayed or missed. Revalidate the retained window before every effect;
    /// nil means the observer is unavailable.
    mutating func validated(token: String, revision: UInt64, attempt: UInt64, task: Int, success: Bool,
                            stamp: UInt64, focusStampAtValidation: UInt64?, focusStampAtInstall: UInt64?,
                            deadline: UInt64, now: UInt64) -> Bool {
        guard phase == .validating, self.token == token, self.revision == revision,
              self.attempt == attempt, self.task == task else { return false }
        let proven = success && invalidationStamp != UInt64.max && stamp == invalidationStamp && now < deadline
            && focusStampAtValidation != nil && focusStampAtValidation == focusStampAtInstall
        phase = proven ? .confirmed : .finished
        return true
    }
    mutating func cancel(token: String, revision: UInt64) -> Bool {
        guard self.revision == revision else { return false }
        return finish(token: token)
    }
    mutating func finish(token: String) -> Bool {
        guard self.token == token, phase != .ready, phase != .finished, phase != .confirmed else { return false }
        invalidationStamp = invalidationStamp == UInt64.max ? UInt64.max : invalidationStamp + 1
        phase = .finished
        return true
    }
    mutating func invalidate() {
        invalidationStamp = invalidationStamp == UInt64.max ? UInt64.max : invalidationStamp + 1
        switch phase {
        case .picking: phase = .finished
        case .confirming, .checking, .candidate, .validating: phase = .stale
        case .confirmed: phase = .finished
        default: break
        }
    }
}

#if !GAME_SELECTION_FIXTURE
import AppKit
import Carbon.HIToolbox
import EventKit
import ServiceManagement
import ScreenCaptureKit

#if !GUARDED_LOOK_FIXTURE
@main
#endif
enum Main {
    static let isMathbong = Bundle.main.bundleIdentifier == "local.jjabkydive.mathbong"
    static let appName = isMathbong ? "Jjabkydive-Mathbong" : "Jjabkydive"
    static let assistantName = isMathbong ? "Mathbong" : "Claude"
    static let buildScript = isMathbong ? "build-mathbong.sh" : "build.sh"

    static func main() {
        if CommandLine.arguments.contains("--self-check") { selfCheck(); return }
        if CommandLine.arguments.contains("--check-command-click") {
            _ = NSApplication.shared
            guard checkCommandClick() else { print("FAILED command row hit testing"); exit(1) }
            print("ok command row hit testing")
            return
        }
        signal(SIGPIPE, SIG_IGN)
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }
}

struct HotKey {
    let name: String, code: Int, carbon: Int, flags: CGEventFlags
    static let mathbong = [
        HotKey(name: "⌃⌥⇧Space", code: kVK_Space, carbon: controlKey | optionKey | shiftKey, flags: [.maskControl, .maskAlternate, .maskShift]),
        HotKey(name: "⌃⌥Space", code: kVK_Space, carbon: controlKey | optionKey, flags: [.maskControl, .maskAlternate]),
    ]
    static let original = [
        HotKey(name: "⌥⇧Space", code: kVK_Space, carbon: optionKey | shiftKey, flags: [.maskAlternate, .maskShift]),
        HotKey(name: "⌃⇧Space", code: kVK_Space, carbon: controlKey | shiftKey, flags: [.maskControl, .maskShift]),
        HotKey(name: "⌥Space", code: kVK_Space, carbon: optionKey, flags: .maskAlternate),
        HotKey(name: "⌃Space", code: kVK_Space, carbon: controlKey, flags: .maskControl),
    ]
    static let all = Main.isMathbong ? mathbong : original
    static let drawName = Main.isMathbong ? "⌃⌥⇧D" : "⌥⇧D"
    static let drawModifiers = all[0].carbon
}

enum MathbongModels {
    static let ids = ["codex-gpt-6.3-astra", "codex-gpt-6-astra-master", "codex-gpt-6-astra-mail",
                      "bssm-codex-gpt-5.5", "bssm-codex-gpt-5.5-high", "bssm-codex-gpt-5.4-mini"]

    static func resolve(saved: String?, environment: String?) -> String {
        if let saved, ids.contains(saved) { return saved }
        var id = environment?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if id.hasPrefix("mathbong/") { id.removeFirst("mathbong/".count) }
        return id.isEmpty ? ids[0] : id
    }

    static func fields(_ id: String, game: Bool) -> [String: String] {
        ["model": game ? "game" : "sonnet", "mathbong_model": id]
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let panels = Panels(), marks = Marks(), drawing = Drawing(), bridge = Bridge(), actions = Actions()
    private var item: NSStatusItem!
    private var tap: CFMachPort?
    private var clickMonitors: [Any] = []
    private static let hotKeySignature: OSType = 0x6A6A6162
    private var shortcut = ShortcutBinding<EventHotKeyRef>()
    private var shortcutHandlerReady = false
    private var drawKeyRef: EventHotKeyRef?
    private var task = 0, busy = false
    private let resultAuthorities = ResultAuthorityLifecycle()
    private let gameResultAttempts = GameResultAttemptRegistry<GameResultCoordinator>()
    // Future result routing must supply a fresh attempt ID and remove that
    // exact coordinator from its completion, including inline completions.
    private func startGameResultAttempt(_ coordinator: GameResultCoordinator, id: UUID,
                                        generation: UInt64, timeout: UInt64) {
        gameResultAttempts.start(id: id, generation: generation, coordinator: coordinator,
                                 cancel: { $0.cancel() }) { _ = $0.start(timeout: timeout) }
    }
    private func removeGameResultAttempt(_ coordinator: GameResultCoordinator, id: UUID) {
        gameResultAttempts.remove(id: id, coordinator: coordinator)
    }
    private lazy var looks = LookAttemptCoordinator { [weak self] binding, exposure in
        guard let self else { return }
        // A stale attempt may close its own channel, never its successor task.
        guard self.busy, self.task == binding.task, let job = self.view.job,
              ObjectIdentifier(job.submission) == binding.job, self.ask?.generation == binding.generation else { return }
        let result = self.finish(stopIfCommitted: true, initialExposure: exposure)
        self.show(result.terminal.render("화면 확인을 중단했어."))
    }
    private typealias Ask = AskLifecycle<ChildAskTransport.Request>
    private var ask: Ask?
    private var originalAskScope: OriginalAXScope?
    private var editorRevision = 0
    private var editorText = ""
    private var clearedEditorText: String?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var terminating = false
    private var approval: Int? { view.job?.approval }
    private var usage = ""
    private var menuWanted = false  // opened when the task is over, so nothing Claude still does can land in it
    private var answering = false  // the box holds Claude's text and it is still growing

    /// Reserved for a future user-invoked picker flow; the incomplete capture path remains gated below.
    var onGameWindowSelectionRequested: (() -> Void)?
    private static let gameWindowSelectionReady = false
    private var gameSelection = GameSelectionState()
    private var gamePicker: WindowPicker?
    private var selectedGameFilter: SCContentFilter?
    private var gameConfirmationRevision: UInt64?
    private typealias LiveCandidate = GameInputCandidate<LiveGameCandidateProbe>
    private var gameCandidate: LiveCandidate?
    private var gameFocusMonitor: GameFocusMonitor?
    private var gameFocusHandoff: GameFocusHandoff<GameFocusMonitor.Stamp>?
    private var gameFocusTimer: Timer?
    // Selection evidence only, never an authorization or task binding.
    private var confirmedGamePair: (filter: SCContentFilter, candidate: LiveCandidate, stamp: UInt64)?

    private static let modes = [("never", "묻지 않기"), ("once", "위험한 작업만 한 번"), ("risky", "위험한 동작마다"), ("every", "모든 동작마다")]
    private static let models = Main.isMathbong ? MathbongModels.ids.map { ($0, $0) }
        : [("sonnet", "Sonnet"), ("opus", "Opus"), ("haiku", "Haiku"), ("game", "게임")]
    private var mode: String { UserDefaults.standard.string(forKey: "mode") ?? "never" }
    // UserDefaults.standard is scoped to the running app's bundle identifier.
    private static let modelKey = Main.isMathbong ? "mathbong_model" : "model"
    private var model: String {
        let saved = UserDefaults.standard.string(forKey: Self.modelKey)
        guard Main.isMathbong else { return saved ?? "sonnet" }
        return MathbongModels.resolve(saved: saved, environment: ProcessInfo.processInfo.environment["MATHBONG_MODEL"])
    }
    private var game: Bool { Main.isMathbong && UserDefaults.standard.bool(forKey: "mathbong_game") }
    private var modelFields: [String: String] {
        Main.isMathbong ? MathbongModels.fields(model, game: game) : ["model": model]
    }
    private var savedHotKey: String? { UserDefaults.standard.string(forKey: "hotkey") }
    private var registeredHotKey: HotKey? { HotKey.all.first { $0.name == shortcut.active?.name } }
    private var view: PanelModel { panels.model }

    func applicationDidFinishLaunching(_ note: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let symbol = Main.isMathbong ? "m.circle.fill" : "bubble.left.fill"
        item.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: Main.appName)
        if Main.isMathbong { item.button?.toolTip = Main.appName }
        item.menu = NSMenu()
        item.menu?.delegate = self

        view.onSend = { [weak self] in self?.send($0) }
        view.onAskLocked = { [weak self] in self?.showAskLock() }
        onGameWindowSelectionRequested = { [weak self] in self?.beginGameWindowSelection() }
        view.onGameWindowContinue = { [weak self] token, revision in self?.confirmGameWindowSelection(token, revision: revision) }
        view.onGameWindowCancel = { [weak self] token, revision in self?.cancelGameWindowSelection(token, revision: revision) }
        view.onGameWindowCheckForeground = { [weak self] token, revision, attempt in
            self?.checkGameWindowForeground(token, revision: revision, attempt: attempt)
        }
        view.onDraft = { [weak self] in self?.draftChanged($0) }
        view.onPause = { [weak self] in self?.pause($0) }
        view.onStop = { [weak self] in self?.stop($0) }
        view.onDecision = { [weak self] in self?.decide($0, $1, $2) }
        view.onEscape = { [weak self] in self?.handleEscape() }
        view.onDismiss = { [weak self] in
            guard let self, !self.busy else { return } // uncover the live answer/status while working
            self.panels.hideBox(immediately: true)
        }
        panels.bar.onLoseKey = { [weak self] in
            guard let self, !self.view.rows.isEmpty else { return }
            // A non-key panel may be tracking a row press until mouse-up.
            if NSEvent.pressedMouseButtons & 1 != 0, self.panels.box.frame.contains(NSEvent.mouseLocation) { return }
            _ = self.view.dismissSuggestions()
        }
        let record = HistoryModel()
        record.reload()
        record.entries.compactMap(\.recall).forEach { view.remember($0) }
        watchOutsideClicks()
        watchAskWorkspace()
        bridge.onMessage = { [weak self] in self?.receive($0) }
        bridge.onRetireGeneration = { [weak self] generation in
            self?.resultAuthorities.retire(generation: generation)
            self?.gameResultAttempts.cancelAll(generation: generation)
        }
        bridge.onExit = { [weak self] in
            guard let self, self.busy, self.view.job?.sent == true else { return }
            guard self.view.job?.allowsAutomaticFinish == true else { return }
            let result = self.finish()
            self.show(result.terminal.render("\(Main.assistantName) 연결이 끊겼어.\n" + result.terminal.evidence))
        }
        actions.releaseFocus = { [panels] in panels.releaseKey() }
        actions.passThrough = { [panels] in panels.passThrough = $0 }
        actions.chatIsKey = { [panels] in panels.bar.isKeyWindow }
        actions.chatCovers = { [panels] in panels.contains(CGPoint(x: $0.x, y: (NSScreen.screens.first?.frame.maxY ?? 0) - $0.y)) }
        actions.chatHasDraft = { [panels] in panels.model.hasDraft }
        actions.mark = { [weak self] in
            guard let self, self.busy, self.view.job?.sent == true, self.approval == nil,
                  self.view.job?.paused == false, self.actions.safety.permission(self.task) != nil else { return }
            self.marks.add($0, label: $1)
        }
        actions.tapWorks = { [weak self] in self?.startTap() ?? false }

        var pressed = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        shortcutHandlerReady = InstallEventHandler(GetApplicationEventTarget(), { _, event, me in
            var id = EventHotKeyID()
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                                    MemoryLayout<EventHotKeyID>.size, nil, &id) == noErr,
                  id.signature == AppDelegate.hotKeySignature, let me else { return OSStatus(eventNotHandledErr) }
            let app = Unmanaged<AppDelegate>.fromOpaque(me).takeUnretainedValue()
            if id.id == 2, app.drawKeyRef != nil { app.toggleDrawing() }
            else if app.shortcut.accepts(id.id) { app.toggle() }
            else { return OSStatus(eventNotHandledErr) }
            return noErr
        }, 1, &pressed, Unmanaged.passUnretained(self).toOpaque(), nil) == noErr
        _ = activateHotKey(savedHotKey ?? HotKey.all[0].name, persist: false)
        if shortcutHandlerReady {
            let drawID = EventHotKeyID(signature: Self.hotKeySignature, id: 2)
            if RegisterEventHotKey(UInt32(kVK_ANSI_D), UInt32(HotKey.drawModifiers), drawID, GetApplicationEventTarget(), 0, &drawKeyRef) != noErr {
                drawKeyRef = nil
            }
        }
        panels.bar.orderFrontRegardless()  // without taking the keyboard from what the user is doing
        if drawKeyRef == nil { show("그리기 단축키 \(HotKey.drawName)를 쓸 수 없어. 메뉴바에서 '화면에 그리기'를 눌러줘.") }
        askPermissions()
        if !TaskUI.askLocked {
            _ = startTap()
            var warm = modelFields
            warm["type"] = "warm"
            try? bridge.send(warm)
        }
        // On by default, but only once: turning it off, here or in System Settings, has to stick.
        if !UserDefaults.standard.bool(forKey: "loginAsked") { setLogin(true) }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !terminating else { return .terminateLater }
        terminating = true
        invalidateGameWindowSelection()
        resultAuthorities.invalidateCurrent()
        gameResultAttempts.cancelAll()
        revokeLookTickets()
        _ = retireAsk()
        originalAskScope = nil
        view.job?.submission.close()
        actions.safety.block()
        busy = false
        bridge.quit()
        // Let already-queued clipboard cleanup complete, without blocking
        // AppKit while the worker itself might need the main thread.
        var replied = false
        func reply() {
            guard !replied else { return }
            replied = true
            sender.reply(toApplicationShouldTerminate: true)
        }
        Actions.queue.async { [actions] in
            actions.returnClipboard()
            DispatchQueue.main.async { reply() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { reply() }
        return .terminateLater
    }

    func applicationWillTerminate(_ note: Notification) {
        workspaceObservers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        clickMonitors.forEach { NSEvent.removeMonitor($0) }
    }

    private func askPermissions() {
        let trusted = TaskUI.askLocked ? AXIsProcessTrusted() : AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
        let capture = CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess()
        if let notice = RequestLabels.onboarding(accessibility: trusted, capture: capture, app: Main.appName) { show(notice) }
    }

    private var opensAtLogin: Bool { SMAppService.mainApp.status == .enabled }

    private func setLogin(_ on: Bool) {
        do {
            on ? try SMAppService.mainApp.register() : try SMAppService.mainApp.unregister()
            UserDefaults.standard.set(true, forKey: "loginAsked")
            if on, !opensAtLogin { show("시스템 설정 > 일반 > 로그인 항목 및 확장 프로그램에서 \(Main.appName)를 허용해줘.") }
        } catch { show("자동 실행 설정을 바꾸지 못했어. (\(error.localizedDescription))") }
    }

    // MARK: Chat

    /// The box only ever holds the latest text. It stays while Claude works or waits for an answer.
    private func show(_ text: String) {
        answering = false
        view.commands = ""  // above all, a question must never stay behind the list
        view.answer = text
        busy ? panels.showBox() : panels.linger()
    }

    private func work(_ status: String) {
        answering = false
        view.status = status
        panels.showBox()
    }

    // MARK: Commands. Handled here, so they cost nothing.

    struct Command { let name, what: String; var model: String?; let run: (AppDelegate) -> Void }

    private static var modelCommands: [Command] {
        guard Main.isMathbong else {
            return [use("/소넷", "sonnet"), use("/오퍼스", "opus"), use("/하이쿠", "haiku"), use("/게임", "game")]
        }
        return MathbongModels.ids.map { use("/" + $0, $0) } + [
            Command(name: "/게임", what: TaskUI.askLocked ? "게임 모드 설정 저장" : "게임 모드 켜기/끄기", model: "game") {
                $0.toggleGame()
                $0.note(TaskUI.askLocked ? "게임 모드 설정만 저장했어. (\($0.game ? "켬" : "끔"))" : ($0.game ? "게임 모드를 켰어." : "게임 모드를 껐어."), 3)
            }
        ]
    }

    static let commands: [Command] = [
        // Not at once: an open menu holds up the key press until it closes.
        Command(name: "/설정", what: "설정 메뉴 (승인, 단축키, 자동 실행)") { $0.perform(#selector(openMenu), with: nil, afterDelay: 0, inModes: [.common]) },
        Command(name: "/기록", what: "작업 기록 보기") { $0.openHistory() },
        Command(name: "/다시", what: "마지막 답변 다시 보기") { $0.showAgain() },
        Command(name: "/새대화", what: "새 대화 시작") { $0.newChat() },
        Command(name: "/그리기", what: "화면에 그리기") { $0.toggleDrawing() },
        Command(name: "/위치", what: "입력창을 처음 자리로") { $0.resetPlace() },
    ].filter { !TaskUI.askLocked || $0.name != "/새대화" } + modelCommands + [
        Command(name: "/종료", what: "\(Main.appName) 끄기") { $0.quit() },
    ]

    private static func use(_ name: String, _ model: String) -> Command {
        let title = models.first { $0.0 == model }!.1
        let label = TaskUI.askLocked ? "모델 설정 저장" : (Main.isMathbong ? "모델 쓰기" : "\(title) 모델 쓰기")
        return Command(name: name, what: label, model: model) {
            UserDefaults.standard.set(model, forKey: modelKey)
            $0.note(TaskUI.askLocked ? "\(title) 모델 설정만 저장했어." : "이제 \(title) 모델을 써.", 3)
        }
    }

    /// The commands that begin like this, or nil for text that is meant for Claude, such as a path.
    static func matching(_ text: String) -> [Command]? {
        guard DraftRoute.isSlash(text) else { return nil }
        return commands.filter { $0.name.hasPrefix(text) }
    }

    /// All of them when none matches: a Korean letter that is still being typed matches nothing.
    private func list(_ found: [Command]) -> [(name: String, text: String)] {
        let selected = model
        return (found.isEmpty ? Self.commands : found).map {
            let checked = $0.model == selected || ($0.model == "game" && game)
            return ($0.name, "\($0.name)  \($0.what)\(checked ? " ✓" : "")")
        }
    }

    private func suggest(_ draft: String) {
        guard !busy, view.job == nil else { return }
        if approval == nil, let found = Self.matching(draft) {
            let exact = found.contains { $0.name == draft }
            view.showSuggestions(list(found), pickFirst: TaskUI.askLocked ? exact : !found.isEmpty,
                                 heading: TaskUI.askLocked && found.isEmpty ? (draft == "/새대화" ? RequestLabels.locked : "일치하는 명령이 없어.") : nil)
            panels.showBox()
        } else if !view.commands.isEmpty {
            view.commands = ""
            if !busy, panels.box.isVisible { panels.linger(0.05) }  // a moment, for what may be shown next
        }
    }

    /// In place of the answer for a moment, but never of a question.
    private func note(_ text: String, _ seconds: TimeInterval) {
        guard approval == nil else { return }
        view.commands = text
        guard busy else { return panels.linger(seconds) }
        panels.showBox()
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [view] in if view.commands == text { view.commands = "" } }
    }

    /// False when the text is for Claude. An answer to a question is, unless it is exactly a command.
    private func runCommand(_ text: String) -> Bool {
        guard let found = Self.matching(text) else { return false }
        if let command = found.first(where: { $0.name == text }) {
            command.run(self)
        } else if approval == nil {
            // Even the help shown after an incomplete command is an interactive list.
            view.showSuggestions(list(found), pickFirst: false, heading: found.isEmpty ? "\(text) 명령은 없어." : nil)
            panels.showBox()
        } else { return false }
        return true
    }

    private func showAskLock() {
        guard !busy, view.job == nil else { return }
        view.commands = RequestLabels.notice
        panels.linger(6, refreshBackdrop: false)
    }

    private func send(_ text: String) {
        let cleared = clearedEditorText
        clearedEditorText = nil
        guard !terminating, !busy, view.job == nil, !view.hasDraft else { return }
        switch DraftRoute.classify(text, commands: Self.commands.map(\.name)) {
        case .locked: showAskLock(); return
        case .local, .help: _ = runCommand(text); return
        case .stale: return
        case .ask: break
        }
        guard !TaskUI.askLocked else { showAskLock(); return }
        view.answer = ""
        view.finished = false
        marks.clear()
        let focused = view.focusOnly
        let strokes = focused ? [] : drawing.strokes
        stopDrawing()
        resultAuthorities.invalidateCurrent()
        gameResultAttempts.cancelAll()
        _ = retireAsk()
        actions.safety.block()  // the old task must not act any more, whatever Python does
        invalidateGameWindowSelection()
        task += 1
        menuWanted = false
        let front = NSWorkspace.shared.frontmostApplication
        busy = true
        let current = task, mode = mode, fields = modelFields
        let initial = TaskUI(id: current, focused: focused)
        let original = cleared.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).utf8.elementsEqual(text.utf8) ? $0 : nil } ?? text
        let pending = Ask(task: current, original: original, editorRevision: editorRevision)
        ask = pending
        view.job = initial
        if !panels.bar.isVisible { panels.bar.orderFrontRegardless() }
        actions.safety.prepare()
        actions.safety.target = front?.processIdentifier
        actions.safety.begin(current)
        work(focused ? "포커스 영역 확인 중" : "현재 창 확인 중")
        guard !view.hasDraft, let initialTarget = liveAskTarget(current) else { captureFailed(pending); return }
        Actions.queue.async { [self] in
            let revision = initialTarget.revision
            let drawnOn = Drawing.areas(strokes).map(Self.window(under:))
            let target = drawnOn.first.flatMap { $0 }.flatMap { NSRunningApplication(processIdentifier: $0.pid) } ?? front
            guard liveAskTarget(current) == initialTarget, let target, !target.isTerminated else { return captureFailed(pending) }
            let pid = target.processIdentifier
            let binding: Ask.Target
            if !strokes.isEmpty, target != front {
                guard let retargeted = DispatchQueue.main.sync(execute: { () -> Ask.Target? in
                    guard self.isCurrentAsk(pending), pending.canRetarget, !self.view.hasDraft,
                          self.liveAskTarget(current) == initialTarget else { return nil }
                    // This intentional retarget is before any staging. Never
                    // migrate an existing transaction to a different target.
                    guard self.actions.safety.retarget(pid, current), let binding = self.liveAskTarget(current),
                          binding.pid == pid, binding.revision == revision, target.activate() else { return nil }
                    return binding
                }) else { return captureFailed(pending) }
                binding = retargeted
            } else { binding = initialTarget }
            guard liveAskTarget(pending.task) == binding else { return captureFailed(pending) }
            actions.screen.target = target
            var state = initial
            let frame: CGRect?, message: [String: Any]?
            let capturedWindow: AXUIElement?, capturedFocus: AXUIElement?
            var originalScope: OriginalAXScope?
            do {
                let game = fields["model"] == "game"
                try actions.beginTask(current, focusOnly: focused, game: game)
                guard liveAskTarget(current) == binding else { return captureFailed(pending) }
                capturedWindow = Self.focusedWindow(pid)
                capturedFocus = AXUIElement.app(pid).child(kAXFocusedUIElementAttribute)
                if focused {
                    guard capturedWindow != nil, capturedFocus != nil else { return captureFailed(pending) }
                    let seen = try actions.observeInitial(task: current, revision: revision)
                    originalScope = seen.originalScope
                    guard let path = actions.screen.targetPath, let pinned = actions.screen.targetFrame else { return captureFailed(pending) }
                    frame = pinned
                    state.path = path
                    message = state.ask(text, mode: mode, fields: fields, screen: seen.text, capture: seen.capture?.ipc)
                } else {
                    if let drawn = drawnOn.first ?? nil {
                        // Do not raise a window from the worker: a slow AX
                        // selection could outlive Stop and affect the next task.
                        guard drawn.pid == pid, let bounds = capturedWindow?.frame,
                              abs(bounds.minX - drawn.frame.minX) < 2, abs(bounds.minY - drawn.frame.minY) < 2,
                              abs(bounds.width - drawn.frame.width) < 2, abs(bounds.height - drawn.frame.height) < 2 else { return captureFailed(pending) }
                    }
                    let area = strokes.isEmpty ? nil : circled(strokes, on: drawnOn, task: current, revision: revision)
                    frame = capturedWindow?.frame
                    let title = capturedWindow?.label ?? "", app = target.localizedName ?? ""
                    state.path = [app, title].filter { !$0.isEmpty }.joined(separator: " › ")
                    if state.path.isEmpty { state.path = "창 미확인" }
                    let seen = area == nil && !Self.isPrivate(target.bundleIdentifier ?? "") ? try? actions.observeInitial(task: current, revision: revision) : nil
                    originalScope = seen?.originalScope
                    message = state.ask(text, mode: mode, fields: fields, screen: seen?.text, capture: seen?.capture?.ipc,
                                        app: app, window: title, circled: area)
                }
            } catch { return captureFailed(pending) }
            guard let message, liveAskTarget(current) == binding else { return captureFailed(pending) }
            let capture = AskCapture(message: message, path: state.path, frame: frame, window: capturedWindow, focus: capturedFocus, scope: originalScope)
            DispatchQueue.main.async { [self] in
                prepareAsk(pending, target: binding, capture: capture)
            }
        }
    }

    private struct AskCapture {
        let message: [String: Any]
        let path: String
        let frame: CGRect?
        let window: AXUIElement?, focus: AXUIElement?
        let scope: OriginalAXScope?
    }

    private func isCurrentAsk(_ pending: Ask) -> Bool {
        ask === pending && busy && task == pending.task && view.job?.id == pending.task
    }

    /// Cheap Safety reads only; usable on the action queue or on main.
    private func liveAskTarget(_ task: Int) -> Ask.Target? {
        let epoch = actions.safety.keyboardTargetEpoch
        guard let revision = actions.safety.permission(task), let pid = actions.safety.target,
              actions.safety.keyboardTargetEpoch == epoch, actions.safety.permission(task) == revision else { return nil }
        return Ask.Target(revision: revision, epoch: epoch, pid: pid)
    }

    private func eligibleAskTarget(_ pending: Ask) -> Ask.Target? {
        guard isCurrentAsk(pending), view.job?.paused == false, view.job?.sent == false, !view.hasDraft,
              let live = liveAskTarget(pending.task), Actions.frontmost() == live.pid else { return nil }
        return live
    }

    private func prepareAsk(_ pending: Ask, target: Ask.Target, capture: AskCapture) {
        guard isCurrentAsk(pending) else { return }
        guard eligibleAskTarget(pending) == target, pending.prepare(target) else { return failAsk(pending) }
        do {
            try bridge.prepareAsk { [weak self, weak pending] generation, _ in
                guard let self, let pending, self.isCurrentAsk(pending) else { return }
                guard self.eligibleAskTarget(pending) == target, self.bridge.isCurrent(generation) else { return self.failAsk(pending) }
                do {
                    let request = try self.bridge.submitPreparedAsk(task: pending.task, generation: generation) { [weak self, weak pending] request, event in
                        // Always defer: even an inline transport callback must not
                        // outrun installation of the exact request on the task.
                        DispatchQueue.main.async { [weak self, weak pending] in
                            guard let self, let pending else { return }
                            self.askEvent(event, request: request, pending: pending, capture: capture)
                        }
                    }
                    guard pending.stage(request, task: request.task, generation: request.generation, expected: generation) else {
                        request.revoke(stopIfCommitted: true)
                        return self.failAsk(pending)
                    }
                } catch { self.failAsk(pending) }
            }
        } catch { failAsk(pending) }
    }

    private func askEvent(_ event: ChildAskTransport.Event, request: ChildAskTransport.Request, pending: Ask, capture: AskCapture) {
        guard isCurrentAsk(pending), pending.matches(request, task: request.task, generation: request.generation) else { return }
        switch event {
        case .ready:
            guard let target = pending.target, eligibleAskTarget(pending) == target,
                  bridge.isCurrent(request.generation), pending.ready(request) else { return failAsk(pending) }
            let current = pending.task
            Actions.queue.async { [self] in
                let valid = validateAskCapture(capture, task: current, target: target)
                DispatchQueue.main.async { [self] in
                    guard isCurrentAsk(pending), pending.matches(request, task: request.task, generation: request.generation) else { return }
                    guard bridge.isCurrent(request.generation),
                          pending.publish(request, live: eligibleAskTarget(pending), captureValid: valid) else { return failAsk(pending) }
                    do {
                        _ = try request.publishPayload(capture.message, validation: askValidation(capture, task: current, target: target),
                                                       until: DispatchTime.now().uptimeNanoseconds + 2_000_000_000)
                    } catch { failAsk(pending) }
                }
            }
        case .payloadPublished:
            guard let target = pending.target, bridge.isCurrent(request.generation),
                  pending.payloadPublished(request, live: eligibleAskTarget(pending)) else { return failAsk(pending) }
            do {
                try request.requestCommit(validation: askValidation(capture, task: pending.task, target: target),
                                          until: DispatchTime.now().uptimeNanoseconds + 2_000_000_000)
            } catch { failAsk(pending) }
        case .accepted:
            guard var job = view.job, pending.accept(request, live: eligibleAskTarget(pending), job: &job) else { return failAsk(pending) }
            resultAuthorities.accept(task: pending.task, uiEpoch: job.epoch, generation: request.generation)
            if !bridge.isCurrent(request.generation) { resultAuthorities.retire(generation: request.generation) }
            // A complete ACK can arrive just before EOF; Bridge still delivers
            // it from the exact generation even if its writer is already closed.
            job.path = job.focused ? capture.path.replacingOccurrences(of: "Focus / ", with: "포커스 › ") : capture.path
            originalAskScope = capture.scope
            view.job = job
            view.remember(HistoryText.sanitized(capture.message["text"] as? String ?? pending.original))
            if let frame = capture.frame { marks.highlight(frame) }
            work("생각 중")
        case .failed:
            failAsk(pending)  // The synchronous revoke result, not a write callback, classifies replay risk.
        }
    }

    private func askValidation(_ capture: AskCapture, task: Int, target: Ask.Target) -> ChildFrameWriter.Validation {
        let safety = actions.safety
        return ChildFrameWriter.Validation(queue: Actions.queue, live: { [weak self] in
            self?.validateAskCapture(capture, task: task, target: target) == true
        }, withPublicationFence: { write in
            _ = safety.publishKey(task: task, revision: target.revision, epoch: target.epoch, pid: target.pid, write)
        })
    }

    /// All live AX checks for admission run on the same owner as capture.
    private func validateAskCapture(_ capture: AskCapture, task: Int, target: Ask.Target) -> Bool {
        guard liveAskTarget(task) == target, Actions.frontmost() == target.pid else { return false }
        if capture.message["screen"] != nil {
            guard let id = (capture.message["capture"] as? [String: Any])?["id"] as? String,
                  actions.validateSnapshot(id, task: task, revision: target.revision) else { return false }
        }
        return askIdentityIsLive(capture, task: task, target: target) && Actions.frontmost() == target.pid
    }

    private func askIdentityIsLive(_ capture: AskCapture, task: Int, target: Ask.Target) -> Bool {
        guard liveAskTarget(task) == target,
              let appTarget = actions.screen.target, appTarget.processIdentifier == target.pid,
              !appTarget.isTerminated, appTarget.isActive,
              !IsSecureEventInputEnabled() else { return false }
        let app = AXUIElement.app(target.pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        defer { AXUIElementSetMessagingTimeout(app, 2) }
        guard app.child(kAXFocusedWindowAttribute) == capture.window,
              app.child(kAXFocusedUIElementAttribute) == capture.focus else { return false }
        if capture.message["screen"] != nil {
            guard let id = (capture.message["capture"] as? [String: Any])?["id"] as? String,
                  actions.screen.snapshots.check(id, task: task, revision: target.revision, current: { identity, strict in
                      guard identity.pid == target.pid, identity.scope == actions.screen.scopeGeneration,
                            identity.window == capture.window, identity.focus == capture.focus,
                            let window = capture.window, strict?() ?? Screen.matches(identity) else { return false }
                      if let role = identity.pinnedRole {
                          guard identity.root.child(kAXWindowAttribute) == window, identity.root.role == role,
                                !identity.root.isSecure, let frame = identity.root.frame, !frame.isEmpty,
                                let bounds = window.frame, bounds.contains(frame), frame != bounds,
                                var focus = capture.focus else { return false }
                          let deadline = DispatchTime.now().uptimeNanoseconds + 800_000_000
                          for _ in 0..<80 {
                              guard DispatchTime.now().uptimeNanoseconds < deadline, focus.pid == target.pid, !focus.isSecure else { return false }
                              if focus == identity.root { return true }
                              guard focus != window, let parent = focus.child(kAXParentAttribute) else { return false }
                              focus = parent
                          }
                          return false
                      }
                      return identity.root == window
                  }) else { return false }
        }
        return app.child(kAXFocusedWindowAttribute) == capture.window && app.child(kAXFocusedUIElementAttribute) == capture.focus
            && appTarget.isActive && liveAskTarget(task) == target
    }

    private func captureFailed(_ pending: Ask) {
        DispatchQueue.main.async { [weak self] in self?.failAsk(pending) }
    }

    private func failAsk(_ pending: Ask) {
        guard isCurrentAsk(pending), !pending.accepted else { return }
        let result = finish()
        show(result.terminal.render(askOutcomeNotice(result.askOutcome)))
    }

    private func askOutcomeNotice(_ outcome: Ask.Outcome?) -> String {
        switch outcome {
        case .acceptanceUnknown: return RequestLabels.acceptanceUnknown
        case .partialDisclosure, .fullDisclosure: return RequestLabels.disclosed
        default: return "대상을 확인하지 못해 요청과 화면을 보내지 않았어. 읽을 영역에 포커스를 두고 다시 요청해줘."
        }
    }

    private func invalidatePendingAsk() {
        if let pending = ask, !pending.accepted { failAsk(pending) }
    }

    /// Apps full of passwords. Their window goes to Claude only when the request really needs it, never by itself.
    static func isPrivate(_ bundle: String) -> Bool {
        let id = bundle.lowercased()
        return ["password", "keychain", "bitwarden", "lastpass", "dashlane", "keepass", "enpass", "authenticator", "authy"].contains { id.contains($0) }
    }

    /// What the user drew around: the elements there, and a picture with the drawing on it.
    private func circled(_ all: [[CGPoint]], on windows: [Window?], task: Int, revision: Int) -> [String: Any] {
        guard let window = windows[0] else { return ["text": "The user drew where there is no app window."] }
        guard actions.safety.permission(task) == revision else { return [:] }
        let strokes = zip(all, windows).filter { $1 == window }.map(\.0)
        var text = "", image: String?
        guard actions.safety.permission(task) == revision else { return [:] }
        do {
            _ = try actions.screen.look()  // what a click on something circled is compared with
            text = try actions.screen.look(within: Drawing.areas(strokes))
        } catch { text = (error as? Failure)?.text ?? error.localizedDescription }
        guard actions.safety.permission(task) == revision else { return [:] }
        do {
            let shot = try actions.screen.screenshot(strokes: strokes)
            text += "\n" + shot.text
            image = shot.jpeg
        } catch { text += "\nNo picture: " + ((error as? Failure)?.text ?? error.localizedDescription) }
        if strokes.count < all.count { text += "\n\(all.count - strokes.count) more strokes were on other windows and are not shown. Tell the user." }
        var result: [String: Any] = ["text": text]
        result["image"] = image
        return result
    }

    private struct Window: Equatable { let pid: pid_t, frame: CGRect }

    /// The window on top at the middle of the drawing.
    private static func window(under area: CGRect) -> Window? {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        for window in windows where window[kCGWindowLayer as String] as? Int == 0 {
            guard let pid = window[kCGWindowOwnerPID as String] as? pid_t, pid != getpid(),
                  let bounds = window[kCGWindowBounds as String] as? NSDictionary, let frame = CGRect(dictionaryRepresentation: bounds),
                  frame.contains(CGPoint(x: area.midX, y: area.midY)) else { continue }
            return Window(pid: pid, frame: frame)
        }
        return nil
    }

    // MARK: Drawing by the user

    @objc private func toggleDrawing() {
        if drawing.isActive { stopDrawing(); return }
        guard view.job?.paused != true else { return }
        guard approval == nil else { NSSound.beep(); return }  // answer the question first
        if busy { escape() }  // Claude must not click into the drawing
        marks.clear()
        panels.hideBox()
        drawing.begin()
        view.drawing = true
        panels.openBar()  // typing and Esc work right away
    }

    private func stopDrawing() {
        drawing.end()
        view.drawing = false
    }

    private func post(_ message: [String: Any], stopNotice: String? = nil) {
        // Result publication is not yet integrated with revocable, scoped
        // tickets. Never put a potentially sensitive result on the legacy path.
        guard message["type"] as? String != "result" else { return }
        guard TaskUI.allowsOutbound(message["type"] as? String) else { return }
        do { try bridge.send(message) } catch {
            if let stopNotice { show(stopNotice + "\n에이전트에 중지를 알리지 못했어."); return }
            guard view.job?.allowsAutomaticFinish != false else { return }
            let result = finish()
            show(result.terminal.render("\(Main.assistantName) 연결 실패. 앱을 다시 실행해줘. (\(error.localizedDescription))\n" + result.terminal.evidence))
        }
    }

    private func draftChanged(_ text: String) {
        // InputView clears synchronously before onSend, with a draft callback
        // carrying the empty buffer. Keep the pre-trim bytes for recovery.
        if !editorText.utf8.elementsEqual(text.utf8) {
            clearedEditorText = text.isEmpty ? editorText : nil
            editorText = text
            editorRevision += 1
        } else if view.hasDraft, ask?.accepted == false { editorRevision += 1 } // marked input can start without changing bytes
        if busy {
            let editing = view.hasDraft
            if editing { resultAuthorities.invalidateCurrent(); gameResultAttempts.cancelAll() }
            if editing, interruptLook() { return }
            if editing, let pending = ask, !pending.accepted { pause(task, typing: true); return }
            if editing { ask?.transaction?.revoke() }
            actions.safety.setDraft(editing, task: task)
            if editing { pause(task, typing: true) }
            else if view.job?.paused == true { work("일시 정지") }
        } else { suggest(text) }
    }

    private func pause(_ current: Int, typing: Bool = false) {
        guard current == task, busy, let job = view.job else { return }
        resultAuthorities.invalidateCurrent()
        gameResultAttempts.cancelAll()
        if interruptLook() { return }
        if let pending = ask, !pending.accepted {
            let result = finish()
            show(result.terminal.render(askOutcomeNotice(result.askOutcome)))
            return
        }
        ask?.transaction?.revoke() // accepted: preserve the paused task, not Stop
        job.submission.close()
        guard actions.safety.setPaused(true, task: current) else { return }
        if job.approval != nil { view.answer = "" }
        view.job?.pause()
        if !panels.bar.isVisible { panels.bar.orderFrontRegardless() }
        work(typing ? "작성 중이라 기다리는 중" : "일시 정지")
        if !job.paused && job.sent { post(["type": "pause", "task": current]) }
    }

    private static func focusedWindow(_ pid: pid_t?) -> AXUIElement? {
        guard let pid, pid != getpid(), let window = AXUIElement.app(pid).child(kAXFocusedWindowAttribute), window.pid == pid else { return nil }
        return window
    }

    private func decide(_ current: Int, _ id: Int, _ yes: Bool) {
        guard current == task, busy, view.job?.permitsDecision(id, task: current) == true, !view.hasDraft else { return }
        guard let revision = actions.safety.permission(current), view.job?.approvalRevision == revision else {
            pause(current)
            work("화면이 바뀌어 승인을 취소했어")
            return
        }
        view.job?.clearApproval()
        view.answer = ""
        work(yes ? "승인했어" : "거절했어")
        post(["type": "reply", "id": id, "task": task, "text": yes ? "네" : "", "rejected": !yes])
    }

    private func stop(_ current: Int) {
        guard current == task, busy, let job = view.job else { return }
        let managed = ask != nil
        let baseNotice = job.stopNotice
        let result = finish(stopIfCommitted: true) { [weak self] publication in
            guard let self, self.task == current, !self.busy, case .failed = publication else { return }
            let shown = self.view.answer
            guard shown == baseNotice || shown == "멈췄어. " + RequestLabels.acceptanceUnknown else { return }
            self.show(shown + "\n에이전트에 중지를 알리지 못했어.")
        }
        marks.clear()
        let outcome = result.askOutcome
        let notice = outcome == .acceptanceUnknown || outcome == .partialDisclosure || outcome == .fullDisclosure
            ? "멈췄어. " + askOutcomeNotice(outcome) : baseNotice
        show(result.terminal.render(notice))
        if !managed, let id = job.stopRequest(task: current) { post(["type": "stop", "task": id], stopNotice: job.stopNotice) }
    }

    private func retireAsk(stopIfCommitted: Bool = true,
                           stopCompletion: @escaping (ChildFrameWriter.Publication) -> Void = { _ in }) -> (Ask, Ask.Outcome)? {
        guard let pending = ask else { return nil }
        let stop = stopIfCommitted || !pending.accepted
        let outcome = pending.retire(disclosure: { request in
            switch request.disclosure {
            case .none: return .none
            case .partial: return .partial
            case .full: return .full
            }
        }) { $0.revoke(stopIfCommitted: stop, stopCompletion: stopCompletion) == .committed }
        ask = nil
        return (pending, outcome)
    }

    private struct FinishResult {
        let askOutcome: Ask.Outcome?
        let terminal: LookAttemptCoordinator.Terminal
    }

    @discardableResult private func finish(stopIfCommitted: Bool = false, initialExposure: LookAttemptCoordinator.Exposure? = nil,
                                           stopCompletion: @escaping (ChildFrameWriter.Publication) -> Void = { _ in }) -> FinishResult {
        resultAuthorities.invalidateCurrent()
        gameResultAttempts.cancelAll()
        let generation = ask?.generation
        let evidence = view.job?.outcome ?? "결과 미확인"
        let exposure = LookAttemptCoordinator.merge(initialExposure, detachLookTickets())
        let retired = retireAsk(stopIfCommitted: stopIfCommitted, stopCompletion: stopCompletion)
        originalAskScope = nil
        view.job?.submission.close()
        actions.safety.block()
        busy = false
        actions.returnToUser(task)
        menuWanted = false
        view.job = nil
        answering = false
        view.status = ""
        if let (pending, outcome) = retired, outcome == .unsent {
            // Let an in-flight editor event finish first. An edit even back to
            // empty, IME composition, or a successor task suppresses recovery.
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.busy, self.task == pending.task, self.view.job == nil,
                      let text = pending.restore(outcome, editorRevision: self.editorRevision, hasDraft: self.view.hasDraft) else { return }
                if let input = self.view.input {
                    input.string = text
                    input.didChangeText()
                    input.setSelectedRange(NSRange(location: text.utf16.count, length: 0))
                } else { self.view.draft = text }
            }
        }
        if exposure != nil, let generation {
            bridge.retireResultGeneration(generation)
        }
        return FinishResult(askOutcome: retired?.1, terminal: .init(exposure: exposure, evidence: evidence))
    }

    private func handleEscape() {
        if !view.dismissSuggestions() { escape() }
    }

    private func escape() {
        if drawing.isActive {
            stopDrawing()
        } else if busy {
            // Escape stops work. The approval panel's Reject button is separate.
            stop(task)
        } else if marks.isShowing || panels.box.isVisible {
            marks.clear()
            panels.hideBox()
        } else {
            panels.bar.orderOut(nil)
        }
    }

    private func toggle() {
        actions.safety.inputSeen()
        if panels.bar.isVisible && panels.bar.isKeyWindow {
            _ = view.dismissSuggestions()
            if busy { panels.releaseKey() } else { panels.bar.orderOut(nil) }
        } else { openBar() }
    }

    private func revokeLookTickets() {
        _ = looks.detachAndRevoke()
    }

    private func detachLookTickets() -> LookAttemptCoordinator.Exposure? {
        let pending = looks.detachAndRevoke()
        return LookAttemptCoordinator.currentExposure(pending, task: task,
            job: view.job.map { ObjectIdentifier($0.submission) }, generation: ask?.generation)
    }

    /// A current pending look cannot be paused safely: finish it explicitly.
    /// Stale-only entries never change the requested current transition.
    private func interruptLook() -> Bool {
        let generation = ask?.generation
        guard let exposure = detachLookTickets(), generation != nil else { return false }
        let result = finish(stopIfCommitted: true, initialExposure: exposure)
        show(result.terminal.render("멈췄어."))
        return true
    }

    private func publishLook(_ response: [String: Any], scope: GuardedLookScope, window: AXUIElement,
                             screenScope: Int, snapshot: String, attempt: LookAttemptCoordinator.Token) {
        guard looks.active(attempt) else { return }
        guard busy, task == scope.task, ask?.generation == scope.generation,
              bridge.isCurrent(scope.generation), liveAskTarget(scope.task) == scope.target,
              view.job?.permitsDelivery(task: scope.task, receivedEpoch: scope.jobEpoch) == true else { looks.fail(attempt); return }
        let safety = actions.safety
        let validation = ChildFrameWriter.Validation(queue: Actions.queue, live: { [weak self] in
            guard let self, self.liveAskTarget(scope.task) == scope.target,
                  self.actions.screen.scopeGeneration == screenScope,
                  self.actions.screen.target?.processIdentifier == scope.target.pid,
                  Actions.frontmost() == scope.target.pid, !IsSecureEventInputEnabled(),
                  Self.focusedWindow(scope.target.pid) == window,
                   self.actions.validateSnapshot(snapshot, task: scope.task, revision: scope.target.revision),
                  Self.focusedWindow(scope.target.pid) == window,
                  self.liveAskTarget(scope.task) == scope.target else { return false }
            return true
        }, withPublicationFence: { write in
            _ = safety.publishKey(task: scope.task, revision: scope.target.revision, epoch: scope.target.epoch,
                                  pid: scope.target.pid, write)
        })
        do {
            let ticket = try bridge.publishGuardedResult(response, generation: scope.generation, validation: validation,
                                                          until: DispatchTime.now().uptimeNanoseconds + 1_000_000_000) { [weak self] publication in
                DispatchQueue.main.async {
                    if case .published = publication { self?.looks.complete(attempt, published: true) }
                    else { self?.looks.complete(attempt, published: false) }
                }
            }
            looks.attach(attempt) {
                let publication = ticket.revoke()
                let bytes = ticket.bytesWritten
                if case .published = publication { return .full }
                return bytes > 0 ? .partial : .zero
            }
        } catch { looks.fail(attempt) } // Never replay an uncertain result.
    }

    private struct GuardedLookScope {
        let task: Int, jobEpoch: Int
        let target: Ask.Target
        let generation: UInt64
    }

    private func receive(_ message: [String: Any]) {
        guard let type = message["type"] as? String, let receivedTask = message["task"] as? Int,
              receivedTask == task, busy, TaskUI.acceptsCallback(job: view.job, task: receivedTask) else { return }
        let text = message["text"] as? String ?? ""
        // Nothing may replace or extend a question the user is about to answer.
        if approval != nil || view.job?.paused == true, type == "delta" || type == "status" { return }
        switch type {
        case "delta":
            guard view.job?.awaitingSubmissionEvidence != true else { return }
            view.status = ""
            if answering { view.answer += text } else if !text.allSatisfy(\.isNewline) {
                show(text)
                answering = true
            }
        case "status": work(text)
        case "progress": view.job?.recordProgress(text)
        case "usage": usage = text
        case "approve":
            guard let id = message["id"] as? Int, view.job?.accept(id, task: task) == true else { return }
            guard view.job?.permits("look", task: task) == true,
                  let revision = actions.safety.permission(task), !view.hasDraft else {
                post(["type": "reply", "task": task, "id": id, "rejected": true]); return
            }
            let question = view.job?.present(message, id: id) ?? text
            view.job?.approvalRevision = revision
            marks.clear()  // Claude's labels must not cover or decorate the question
            view.status = ""
            show(question)
            if !panels.bar.isVisible { panels.bar.orderFrontRegardless() }
        case "call":
            guard let id = message["id"] as? Int, let tool = message["tool"] as? String,
                  let args = message["args"] as? [String: Any],
                  view.job?.accept(id, task: task) == true else { return }
            let current = task
            // Until guarded result integration is complete, do not execute a
            // call whose result cannot safely be delivered to its child.
            guard TaskUI.guardedResultsEnabled else { return }
            let submitting = args["_draftToken"] != nil || args["_submitBeforeMs"] != nil
            var denial: [String: Any] = ["type": "result", "id": id, "task": current, "ok": false,
                                         "text": "Task unavailable. Never retry interrupted input."]
            if submitting { denial["submissionDispatch"] = "not_dispatched" }
            guard let job = view.job, job.permits(tool, task: current), !view.hasDraft,
                  !submitting || (["press_key", "press_keys"].contains(tool) && (args["_draftToken"] as? String)?.isEmpty == false
                    && SubmissionDeadline(args["_submitBeforeMs"])?.isLive(at: SubmissionDeadline.now()) == true),
                  let revision = actions.safety.permission(current) else {
                if tool == "look", args["_checkSnapshot"] == nil, !submitting {
                    let generation = ask?.generation
                    let result = finish(stopIfCommitted: true, initialExposure: .zero)
                    if let generation { bridge.retireResultGeneration(generation) }
                    show(result.terminal.render("화면 확인을 중단했어."))
                    return
                }
                if submitting { view.job?.submission.rejectUnclaimed() }
                post(denial); return
            }
            let gameTarget: AdmittedGameTarget?
            if tool == "game_input" {
                let safety = actions.safety
                guard let admitted = AdmittedGameTarget.capture(revision: revision, permission: { safety.permission(current) },
                                                                epoch: { safety.keyboardTargetEpoch }, target: { safety.target }) else {
                    post(denial); return
                }
                gameTarget = admitted
            } else {
                gameTarget = nil
            }
            if tool == "look", args["_checkSnapshot"] == nil, !submitting {
                guard let target = liveAskTarget(current), target.revision == revision,
                      let generation = ask?.generation, ask?.accepted == true, bridge.isCurrent(generation) else {
                    let generation = ask?.generation
                    let result = finish(stopIfCommitted: true, initialExposure: .zero)
                    if let generation { bridge.retireResultGeneration(generation) }
                    show(result.terminal.render("화면 확인을 중단했어."))
                    return
                }
                let scope = GuardedLookScope(task: current, jobEpoch: job.epoch, target: target, generation: generation)
                let attempt = looks.begin(.init(task: current, job: ObjectIdentifier(job.submission), generation: generation, epoch: job.epoch)) { timeout in
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: timeout)
                }
                Actions.queue.async { [self] in
                    guard liveAskTarget(current) == target, Actions.frontmost() == target.pid,
                          let window = Self.focusedWindow(target.pid), actions.screen.target?.processIdentifier == target.pid else {
                        DispatchQueue.main.async { self.looks.fail(attempt) }; return
                    }
                    let screenScope = actions.screen.scopeGeneration
                    var result = actions.run(tool, args, task: current, expectedRevision: revision)
                    guard result["ok"] as? Bool == true, liveAskTarget(current) == target,
                          actions.screen.scopeGeneration == screenScope, Self.focusedWindow(target.pid) == window,
                          result["screen"] is String,
                          let snapshot = (result["capture"] as? [String: Any])?["id"] as? String, !snapshot.isEmpty else {
                        DispatchQueue.main.async { self.looks.fail(attempt) }; return
                    }
                    result.merge(["type": "result", "id": id, "task": current]) { $1 }
                    let response = result
                    DispatchQueue.main.async { [weak self] in
                        self?.publishLook(response, scope: scope, window: window, screenScope: screenScope, snapshot: snapshot, attempt: attempt)
                    }
                }
                return
            }
            // Screenshot has no independent capture witness yet.
            if tool == "screenshot" {
                let generation = ask?.generation
                let result = finish(stopIfCommitted: true)
                if let generation { bridge.retireResultGeneration(generation) }
                show(result.terminal.render("스크린샷 결과 전달을 중단했어.\n" + result.terminal.evidence))
                return
            }
            if tool == "own" {
                actions.screen.snapshots.expire()
                post(own(args["do"] as? String ?? "", confirmed: args["confirmed"] as? Bool ?? false).merging(["type": "result", "id": id, "task": current]) { $1 })
                return
            }
            if tool == "events" {
                actions.screen.snapshots.expire()
                addEvents(args["events"] as? [[String: Any]] ?? [], revision: revision) { [self] ok, text in
                    if current == task, busy { post(["type": "result", "id": id, "task": current, "ok": ok, "text": text]) }
                }
                return
            }
            Actions.queue.async { [self] in
                let safety = actions.safety
                guard safety.allows(current) else { return }
                if submitting {
                    var result = actions.run(tool, args, task: current, expectedRevision: revision, submission: job.submission)
                    result.merge(["type": "result", "id": id, "task": current]) { $1 }
                    let response = result
                    DispatchQueue.main.async { [self] in
                        guard current == task, busy, TaskUI.acceptsCallback(job: view.job, task: current) else { return }
                        // No observations on this path. If interrupted, retain
                        // only dispatch evidence, not the earlier result.
                        if view.job?.permitsDelivery(task: current, receivedEpoch: job.epoch) == true,
                           safety.permission(current) == revision {
                            post(response)
                        } else if let dispatch = response["submissionDispatch"] as? String {
                            post(["type": "result", "id": id, "task": current, "ok": false,
                                  "text": "Submission interrupted. Do not retry.", "submissionDispatch": dispatch])
                        }
                    }
                    return
                }
                let rejected: [String: Any] = ["type": "result", "task": current, "id": id, "ok": false,
                                               "text": "Original window unavailable or task interrupted. No observation shared. Do not replay."]
                guard safety.permission(current) == revision else {
                    DispatchQueue.main.async { [self] in if current == task, busy { post(rejected) } }
                    return
                }
                let checking = tool == "look" && args["_checkSnapshot"] != nil
                let before = checking ? nil : Self.focusedWindow(safety.target)
                guard safety.permission(current) == revision else {
                    DispatchQueue.main.async { [self] in if current == task, busy { post(rejected) } }
                    return
                }
                var result: [String: Any]
                if tool == "game_input", let gameTarget {
                    result = gameTarget.run { epoch, pid in
                        actions.run(tool, args, task: current, expectedRevision: revision,
                                    admittedTargetEpoch: epoch, admittedTargetPID: pid)
                    }
                } else if tool == "game_input" {
                    result = ["ok": false, "text": "Missing admitted game target authority. Do not retry."]
                } else {
                    result = actions.run(tool, args, task: current, expectedRevision: revision)
                }
                guard safety.permission(current) == revision else {
                    DispatchQueue.main.async { [self] in if current == task, busy { post(rejected) } }
                    return
                }
                let success = result["ok"] as? Bool == true
                let after = checking ? nil : Self.focusedWindow(safety.target)
                let stable = safety.permission(current) == revision
                let observation = result["screen"] != nil || result["image"] != nil
                let deliveryWindow = tool == "open_app" ? after : before
                let changed = observation && deliveryWindow != after
                var breadcrumb: String?
                if success, stable, !changed, (observation || tool == "open_app"), !actions.screen.focusOnly {
                    breadcrumb = [actions.screen.target?.localizedName, deliveryWindow?.label].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " › ")
                }
                result.merge(["type": "result", "id": id, "task": current]) { $1 }
                let response = result, newPath = breadcrumb
                let snapshotID = (result["capture"] as? [String: Any])?["id"] as? String
                    ?? (checking && success ? args["_checkSnapshot"] as? String : nil)
                DispatchQueue.main.async { [self] in
                    guard current == task, busy else { return }
                    guard stable, !changed, view.job?.permitsDelivery(task: current, receivedEpoch: job.epoch) == true,
                          safety.permission(current) == revision,
                          !observation || deliveryWindow == Self.focusedWindow(safety.target),
                          snapshotID.map({ actions.validateSnapshot($0, task: current, revision: revision) }) ?? true,
                          safety.permission(current) == revision else {
                        post(rejected)
                        return
                    }
                    if let newPath, !newPath.isEmpty { view.job?.path = newPath }
                    post(response)
                }
            }
        case "error":
            guard let job = view.job, job.allowsAutomaticFinish else { return }
            let result = finish()
            show(result.terminal.render((message["message"] as? String ?? "알 수 없는 오류") + "\n" + job.outcome))
        case "done":
            guard var job = view.job, job.allowsAutomaticFinish else { return }
            job.recordCompletion(message)
            view.job = job
            let current = task, opensMenu = menuWanted && approval == nil
            let result = finish()
            // Not from here: an open menu holds up this call, and with it every message, until it closes.
            if opensMenu { DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [self] in
                if task == current && !busy && !view.hasDraft { openMenu() }
            } }
            view.finished = true
            show(result.terminal.render(job.completionNotice(answer: view.answer)))
            NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                                 userInfo: [.announcement: view.answer, .priority: NSAccessibilityPriorityLevel.high.rawValue])
        default: break
        }
    }

    /// What the user asked for about this app itself. The mode may have changed since the task began, so it is checked here again.
    private func own(_ what: String, confirmed: Bool) -> [String: Any] {
        if what.contains(":"), mode != "never", !confirmed {
            return ["ok": false, "text": "The user turned approvals on meanwhile. Ask them to say it again."]
        }
        let parts = what.split(separator: ":", maxSplits: 1).map(String.init), value = parts.count > 1 ? parts[1] : ""
        var ok = true
        switch parts.first {
        case "history": openHistory()
        case "menu":
            menuWanted = true
            return ["ok": true, "text": "The menu opens as soon as you have answered."]
        case "place": resetPlace()
        case "model" where Self.models.contains { $0.0 == value }: UserDefaults.standard.set(value, forKey: Self.modelKey)
        case "model" where Main.isMathbong && value == "game": UserDefaults.standard.set(true, forKey: "mathbong_game")
        case "approval" where Self.modes.contains { $0.0 == value }: UserDefaults.standard.set(value, forKey: "mode")
        case "hotkey" where HotKey.all.contains { $0.name == value }:
            ok = activateHotKey(value, persist: true)
        case "login" where ["on", "off"].contains(value):
            setLogin(value == "on")
            ok = opensAtLogin == (value == "on")
        default: ok = false
        }
        let keyStatus = shortcut.active?.name ?? "none registered"
        let now = "Now: model \(model)\(game ? " (game)" : ""), approval \(mode), shortcut \(keyStatus), open at login \(opensAtLogin ? "on" : "off")."
        return ["ok": ok, "text": (ok ? "Done. " : "That did not work. ") + now]
    }

    private static let clock: DateFormatter = {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd'T'HH:mm"
        return format
    }()

    /// Straight into the calendar, all or nothing. Needs only the permission to add, so existing events cannot be read.
    private func addEvents(_ list: [[String: Any]], revision: Int, _ done: @escaping (Bool, String) -> Void) {
        let store = EKEventStore(), current = task
        store.requestWriteOnlyAccessToEvents { granted, _ in
            DispatchQueue.main.async { [self] in
                guard current == task, busy else { return }
                guard actions.safety.permission(current) == revision, !view.hasDraft else { return done(false, "Interrupted. Do not retry.") }
                guard granted, let calendar = store.defaultCalendarForNewEvents else {
                    return done(false, "No permission for the calendar. Tell the user: 시스템 설정 > 개인정보 보호 및 보안 > 캘린더에서 \(Main.appName)를 켜줘.")
                }
                do {
                    for item in list {
                        guard let start = Self.clock.date(from: item["start"] as? String ?? ""),
                              let end = Self.clock.date(from: item["end"] as? String ?? "") else { return done(false, "A time could not be read. Nothing was added.") }
                        let event = EKEvent(eventStore: store)
                        event.title = item["title"] as? String
                        event.location = item["location"] as? String
                        (event.startDate, event.endDate, event.isAllDay, event.calendar) = (start, end, item["all_day"] as? Bool ?? false, calendar)
                        try store.save(event, span: .thisEvent, commit: false)
                    }
                    guard actions.safety.permission(current) == revision else { return done(false, "Interrupted. Do not retry.") }
                    actions.screen.snapshots.expire()
                    try store.commit()
                    done(true, "Added \(list.count) events to the calendar \"\(calendar.title)\". No need to check.")
                } catch { done(false, "The calendar refused: \(error.localizedDescription) Nothing was added.") }
            }
        }
    }

    /// Below the bar, where the user is looking; the icon in the menu bar may be hidden.
    @objc private func openMenu() {
        let bar = panels.bar.frame
        item.menu?.popUp(positioning: nil, at: NSPoint(x: bar.minX + 20, y: bar.minY - 6), in: nil)
    }

    // MARK: Watching the user's own input

    private func watchAskWorkspace() {
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.didDeactivateApplicationNotification,
                     NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.didTerminateApplicationNotification,
                     NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.willSleepNotification] {
            workspaceObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                guard let self else { return }
                // Before a candidate exists, the user must be able to bring the
                // intended game forward. Once checking starts, any switch revokes it.
                let foregroundEvent = note.name == NSWorkspace.didActivateApplicationNotification || note.name == NSWorkspace.didDeactivateApplicationNotification
                if !foregroundEvent || (self.gameSelection.phase != .picking && self.gameSelection.phase != .confirming) {
                    self.invalidateGameWindowSelection()
                }
                guard let pending = self.ask, !pending.accepted else { return }
                let expected = pending.target?.pid ?? self.actions.safety.target
                let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
                switch note.name {
                case NSWorkspace.didActivateApplicationNotification:
                    if (pid ?? Actions.frontmost()) == expected { return } // includes the pre-capture drawing retarget
                case NSWorkspace.didDeactivateApplicationNotification, NSWorkspace.didTerminateApplicationNotification:
                    // The intentional drawing retarget happened before staging;
                    // its old app's delayed deactivation is not a new switch.
                    if let pid, pid != expected { return }
                default: break
                }
                self.failAsk(pending)
            })
        }
    }

    /// Observe the actual receiving window, even when idle or without a session tap.
    private func watchOutsideClicks() {
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        let local = NSEvent.addLocalMonitorForEvents(matching: clicks) { [weak self] event in
            if let self, event.window !== self.panels.box,
               event.cgEvent?.getIntegerValueField(.eventSourceUserData) != Actions.marker {
                _ = self.view.dismissSuggestions()
            }
            return event
        }
        let global = NSEvent.addGlobalMonitorForEvents(matching: clicks) { [weak self] event in
            guard event.cgEvent?.getIntegerValueField(.eventSourceUserData) != Actions.marker else { return }
            _ = self?.view.dismissSuggestions()
        }
        clickMonitors = [local, global].compactMap { $0 }
    }

    private func startTap() -> Bool {
        if let tap { return CGEvent.tapIsEnabled(tap: tap) }
        let types: [CGEventType] = [.keyDown, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown, .mouseMoved, .leftMouseDragged, .scrollWheel]
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask, callback: { _, type, event, me in
            Unmanaged<AppDelegate>.fromOpaque(me!).takeUnretainedValue().watch(type, event) ? Unmanaged.passUnretained(event) : nil
        }, userInfo: Unmanaged.passUnretained(self).toOpaque())
        guard let tap else { return false }
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        return true
    }

    /// Returns false to swallow the event.
    private func watch(_ type: CGEventType, _ event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return true
        }
        guard busy, event.getIntegerValueField(.eventSourceUserData) != Actions.marker else { return true }
        let safety = actions.safety
        // Only what happens in Claude's app matters. In any other app the user just goes on working.
        let atTarget = NSWorkspace.shared.frontmostApplication?.processIdentifier == safety.target
        switch type {
        case .keyDown:
            let code = Int(event.getIntegerValueField(.keyboardEventKeycode))
            if code == kVK_Escape, panels.bar.isKeyWindow, view.input?.hasMarkedText() == true { return true }
            if code == kVK_Escape, atTarget || panels.bar.isKeyWindow {
                if event.getIntegerValueField(.keyboardEventAutorepeat) == 0 { handleEscape() }
                return false
            }
            let pressed = event.flags.intersection([.maskControl, .maskShift, .maskAlternate, .maskCommand])
            // A blocked Return is not new typing. Don't interrupt a pending capture
            // or invalidate an approval before the editor can commit its IME range.
            if panels.bar.isKeyWindow, code == kVK_Return || code == kVK_ANSI_KeypadEnter,
               !pressed.contains(.maskShift) { return true }
            let isShortcut = registeredHotKey.map { code == $0.code && pressed == $0.flags } ?? false
            if !isShortcut,
               TaskUI.typing(code: code, pid: event.getIntegerValueField(.eventSourceUnixProcessID),
                              command: pressed.contains(.maskCommand), control: pressed.contains(.maskControl)) {
                if ask?.accepted == false {
                    pause(task, typing: true) // revoke before external typing can change Safety
                    return true
                }
                if !panels.bar.isKeyWindow {
                    resultAuthorities.invalidateCurrent()
                    ask?.transaction?.revoke()
                    safety.typedExternally(task: task)
                }
                pause(task, typing: true)
            }
            if !atTarget || panels.bar.isKeyWindow || isShortcut { safety.inputSeen() }
            else { invalidatePendingAsk(); safety.intervened() }
        case .leftMouseDown, .rightMouseDown, .otherMouseDown, .leftMouseDragged, .scrollWheel:
            // Event locations count from the top of the main screen, windows from its bottom.
            let top = NSScreen.screens.first?.frame.maxY ?? 0
            let point = CGPoint(x: event.location.x, y: top - event.location.y)
            let onChat = panels.isDragged || panels.contains(point)
            if !onChat && Self.touches(safety.target, at: point, isFront: atTarget) { invalidatePendingAsk(); safety.intervened() }
            else { safety.inputSeen() }
        default: safety.inputSeen()  // moving the pointer pauses, but does not change the screen
        }
        return true
    }

    /// Whether a click there reaches the target app: one of its windows, or a menu while it is in front.
    private static func touches(_ target: pid_t?, at point: NSPoint, isFront: Bool) -> Bool {
        let number = NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0)
        guard let window = (CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(max(0, number))) as? [[String: Any]])?.first else { return isFront }
        return window[kCGWindowOwnerPID as String] as? pid_t == target || (isFront && window[kCGWindowLayer as String] as? Int != 0)
    }

    // MARK: Menu

    private func activateHotKey(_ name: String, persist: Bool) -> Bool {
        let ready = shortcutHandlerReady
        let success = shortcut.activate(name, register: { candidate, id in
            guard ready, let key = HotKey.all.first(where: { $0.name == candidate }) else { return nil }
            var ref: EventHotKeyRef?
            let eventID = EventHotKeyID(signature: Self.hotKeySignature, id: id)
            guard RegisterEventHotKey(UInt32(key.code), UInt32(key.carbon), eventID, GetApplicationEventTarget(),
                                      UInt32(kEventHotKeyExclusive), &ref) == noErr else { return nil }
            return ref
        }, unregister: { UnregisterEventHotKey($0) == noErr }, save: persist ? { UserDefaults.standard.set($0, forKey: "hotkey") } : nil)
        if !success {
            let fallback = shortcut.active.map { "기존 단축키 \($0.name)를 계속 쓸 수 있어." }
                ?? "메뉴바에서 입력창을 열거나 다른 단축키를 골라줘."
            show("단축키 \(name)를 등록하지 못했어. \(fallback)")
        }
        return success
    }

    func menuWillOpen(_ menu: NSMenu) { invalidatePendingAsk(); actions.safety.menuOpen = true }
    func menuDidClose(_ menu: NSMenu) { actions.safety.menuOpen = false }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func add(_ title: String, to menu: NSMenu, _ action: Selector, _ value: String? = nil, on: Bool = false) {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = value
            item.state = on ? .on : .off
        }
        func submenu(_ title: String) -> NSMenu {
            let sub = NSMenu()
            menu.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = sub
            return sub
        }
        if Main.isMathbong { menu.addItem(withTitle: Main.appName, action: nil, keyEquivalent: "") }
        menu.addItem(withTitle: bridge.buildStatus, action: nil, keyEquivalent: "")
        menu.addItem(withTitle: BundleFileSnapshot.scopeNotice, action: nil, keyEquivalent: "")
        if !TaskUI.askLocked {
            menu.addItem(withTitle: bridge.timingStatus, action: nil, keyEquivalent: "")
            let features = ["focus": "영역 읽기", "progress": "진행 표시", "game_input": "게임 입력"]
            menu.addItem(withTitle: "네이티브 지원 항목 · " + TaskUI.capabilities.compactMap { features[$0] }.joined(separator: " · "), action: nil, keyEquivalent: "")
            menu.addItem(withTitle: "입력 감지 · " + (tap.map { CGEvent.tapIsEnabled(tap: $0) } == true ? "사용 중" : "사용 불가"), action: nil, keyEquivalent: "")
        }
        let status = RequestLabels.status(connected: bridge.connected, game: modelFields["model"] == "game", focused: view.focusOnly)
        menu.addItem(withTitle: status, action: nil, keyEquivalent: "")
        menu.addItem(withTitle: RequestLabels.permissions(accessibility: AXIsProcessTrusted(), capture: CGPreflightScreenCaptureAccess()), action: nil, keyEquivalent: "")
        menu.addItem(.separator())
        let keyHint = Main.isMathbong ? shortcut.active.map { " (\($0.name))" } ?? "" : ""
        add("입력창 열기" + keyHint, to: menu, #selector(openBar))
        add("마지막 답변 다시 보기", to: menu, #selector(showAgain))
        add("작업 기록 보기", to: menu, #selector(openHistory))
        add("화면에 그리기" + (drawKeyRef == nil ? "" : " (\(HotKey.drawName))"), to: menu, #selector(toggleDrawing))
        let gameWindow = menu.addItem(withTitle: GameWindowEntry.menuTitle, action: #selector(selectGameWindow), keyEquivalent: "")
        gameWindow.target = self
        gameWindow.toolTip = "게임 창 선택은 아직 사용할 수 없어."
        add("위치 처음으로", to: menu, #selector(resetPlace))
        if !TaskUI.askLocked { add("새 대화", to: menu, #selector(newChat)) }
        if !usage.isEmpty { menu.addItem(withTitle: usage, action: nil, keyEquivalent: "") }
        menu.addItem(.separator())
        let modes = submenu(RequestLabels.preference("승인")), models = submenu(RequestLabels.preference("모델")), keys = submenu("단축키")
        for (id, title) in Self.modes { add(title, to: modes, #selector(pickMode), id, on: id == mode) }
        let selected = model
        for (id, title) in Self.models { add(title, to: models, #selector(pickModel), id, on: id == selected) }
        if Main.isMathbong { add(RequestLabels.preference("게임 모드"), to: menu, #selector(toggleGame), on: game) }
        let activeName = shortcut.active?.name
        let unavailableSavedName = activeName == nil ? savedHotKey : nil
        if activeName == nil { keys.addItem(withTitle: "등록된 단축키 없음", action: nil, keyEquivalent: "") }
        if let unavailableSavedName, !HotKey.all.contains(where: { $0.name == unavailableSavedName }) {
            keys.addItem(withTitle: "저장된 단축키 \(unavailableSavedName) · 사용 불가", action: nil, keyEquivalent: "")
        }
        for key in HotKey.all {
            let title = key.name == unavailableSavedName ? key.name + " · 저장됨, 사용 불가" : key.name
            add(title, to: keys, #selector(pickHotKey), key.name, on: key.name == activeName)
        }
        menu.addItem(.separator())
        add("로그인할 때 자동 실행", to: menu, #selector(toggleLogin), on: opensAtLogin)
        add("종료", to: menu, #selector(quit))
    }

    @objc private func openBar() {
        panels.openBar()
        view.reopenSuggestions()
    }
    @objc private func openHistory() { panels.history.open() }
    @objc private func resetPlace() { panels.resetPlace() }
    @objc private func showAgain() {
        guard !busy, !view.answer.isEmpty else { return }
        view.commands = ""
        panels.linger()
    }
    @objc private func pickMode(_ item: NSMenuItem) { UserDefaults.standard.set(item.representedObject, forKey: "mode") }
    @objc private func pickModel(_ item: NSMenuItem) { UserDefaults.standard.set(item.representedObject, forKey: Self.modelKey) }
    @objc private func toggleGame() { UserDefaults.standard.set(!game, forKey: "mathbong_game") }

    private func beginGameWindowSelection() {
        guard !terminating, !busy, view.job == nil, view.gameWindowConfirmation == nil else { return }
        let token = UUID().uuidString, currentTask = task
        guard gameSelection.begin(token: token, task: currentTask, present: { _ in }) else { return }
        MainActor.assumeIsolated {
            let picker = WindowPicker()
            self.gamePicker = picker
            picker.present { [weak self] result in
                guard let self else { return }
                guard self.gameSelection.phase == .picking, self.gameSelection.token == token,
                      self.task == currentTask, !self.terminating, !self.busy, self.view.job == nil else { return }
                self.gamePicker = nil
                guard case .success(let filter) = result,
                      filter.style == .window, filter.includedWindows.count == 1,
                      self.gameSelection.selected(token: token, task: currentTask) else {
                    _ = self.gameSelection.finish(token: token)
                    return
                }
                self.selectedGameFilter = filter
                let window = filter.includedWindows[0]
                let revision = self.view.showGameWindowConfirmation(token: token, captureAvailable: true,
                    captureName: window.title, targetAvailable: false, targetName: nil)
                guard let revision else { self.endGameWindowSelection(token); return }
                guard self.gameSelection.bindRevision(revision, token: token) else {
                    self.view.invalidateGameWindowConfirmation(token: token, revision: revision)
                    self.endGameWindowSelection(token)
                    return
                }
                self.gameConfirmationRevision = revision
                self.panels.showBox(refreshBackdrop: false)
            }
        }
    }

    private func endGameWindowSelection(_ token: String) {
        guard gameSelection.finish(token: token) else { return }
        stopGameFocusMonitor()
        selectedGameFilter = nil
        gameCandidate = nil
        confirmedGamePair = nil
        gameConfirmationRevision = nil
        gamePicker = nil
    }

    private func cancelGameWindowSelection(_ token: String, revision: UInt64) {
        guard gameSelection.cancel(token: token, revision: revision) else { return }
        stopGameFocusMonitor()
        selectedGameFilter = nil
        gameCandidate = nil
        confirmedGamePair = nil
        gameConfirmationRevision = nil
    }

    private func checkGameWindowForeground(_ token: String, revision: UInt64, attempt: UInt64) {
        let currentTask = task
        guard !terminating, !busy, view.job == nil, let filter = selectedGameFilter,
              filter.includedWindows.count == 1,
              gameSelection.check(token: token, revision: revision, attempt: attempt, task: currentTask) else { return }
        gameCandidate = nil
        let ownerPID = filter.includedWindows[0].owningApplication?.processID
        stopGameFocusMonitor()
        guard let ownerPID, ownerPID > 0 else {
            _ = gameSelection.acquired(token: token, revision: revision, attempt: attempt, task: currentTask, success: false)
            view.updateGameWindowForeground(token: token, revision: revision, attempt: attempt, available: false, name: nil)
            return
        }
        let monitor = GameFocusMonitor(pid: ownerPID, lifetime: 30_000_000_000)
        guard let handoff = GameFocusHandoff(stamp: monitor.stamp(), current: { [weak monitor] stamp in
            monitor?.isCurrent(stamp) == true
        }) else {
            monitor.stop()
            _ = gameSelection.acquired(token: token, revision: revision, attempt: attempt, task: currentTask, success: false)
            view.updateGameWindowForeground(token: token, revision: revision, attempt: attempt, available: false, name: nil)
            return
        }
        gameFocusMonitor = monitor
        gameFocusHandoff = handoff
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self, weak monitor] _ in
            guard let self, let monitor, self.gameFocusMonitor === monitor else { return }
            if self.gameFocusHandoff?.isCurrent() != true { self.invalidateGameWindowSelection() }
        }
        gameFocusTimer = timer
        RunLoop.main.add(timer, forMode: .common)
        Actions.queue.async { [weak self] in
            // Owner PID is only a necessary mismatch check, never window identity.
            let candidate = try? LiveCandidate.acquire(using: LiveGameCandidateProbe(), pickerOwnerPID: ownerPID)
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.terminating, !self.busy, self.view.job == nil,
                      self.gameFocusMonitor === monitor else { return }
                guard self.gameFocusHandoff?.isCurrent() == true else { self.invalidateGameWindowSelection(); return }
                guard
                      self.gameSelection.acquired(token: token, revision: revision, attempt: attempt,
                                                  task: self.task, success: candidate != nil) else { return }
                if candidate == nil { self.stopGameFocusMonitor() }
                self.gameCandidate = candidate
                let name = candidate.map { [$0.appLabel, $0.windowLabel].joined(separator: " › ") }
                self.view.updateGameWindowForeground(token: token, revision: revision, attempt: attempt,
                                                     available: candidate != nil, name: name)
            }
        }
    }

    private func confirmGameWindowSelection(_ token: String, revision: UInt64) {
        let currentTask = task
        guard gameSelection.token == token, gameSelection.revision == revision,
              gameSelection.phase == .candidate else { return }
        guard gameFocusHandoff?.isCurrent() == true else { invalidateGameWindowSelection(); return }
        guard !terminating, !busy, view.job == nil, let filter = selectedGameFilter,
              let candidate = gameCandidate, let monitor = gameFocusMonitor,
              gameSelection.confirm(token: token, revision: revision, task: currentTask) else { return }
        let attempt = gameSelection.attempt, stamp = gameSelection.invalidationStamp
        let now = DispatchTime.now().uptimeNanoseconds
        let deadline = now.addingReportingOverflow(1_000_000_000)
        guard !deadline.overflow else { invalidateGameWindowSelection(); return }
        Actions.queue.async { [weak self] in
            let valid = (try? candidate.validatedWindow()) != nil
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.terminating, !self.busy, self.view.job == nil,
                      self.gameFocusMonitor === monitor else { return }
                let focusCurrent = self.gameFocusHandoff?.isCurrent() == true
                guard
                      self.gameSelection.validated(token: token, revision: revision, attempt: attempt,
                          task: self.task, success: valid, stamp: stamp,
                          focusStampAtValidation: 1, focusStampAtInstall: focusCurrent ? 1 : nil,
                          deadline: deadline.partialValue, now: DispatchTime.now().uptimeNanoseconds) else { return }
                self.selectedGameFilter = nil
                self.gameCandidate = nil
                self.gameConfirmationRevision = nil
                if self.gameSelection.phase == .confirmed { self.confirmedGamePair = (filter, candidate, stamp) }
                else { self.confirmedGamePair = nil; self.stopGameFocusMonitor() }
            }
        }
    }

    private func invalidateGameWindowSelection() {
        let token = gameSelection.token
        gameSelection.invalidate()
        stopGameFocusMonitor()
        selectedGameFilter = nil
        gameCandidate = nil
        confirmedGamePair = nil
        if let token, let revision = gameConfirmationRevision {
            view.invalidateGameWindowConfirmation(token: token, revision: revision)
        }
        let picker = gamePicker
        gamePicker = nil
        MainActor.assumeIsolated { picker?.cancel() }
    }
    private func stopGameFocusMonitor() {
        gameFocusTimer?.invalidate()
        gameFocusTimer = nil
        gameFocusHandoff = nil
        gameFocusMonitor?.stop()
        gameFocusMonitor = nil
    }
    @objc private func selectGameWindow() {
        guard !terminating else { return }
        if view.gameWindowConfirmation != nil { panels.showBox(refreshBackdrop: false); return }
        switch GameWindowEntry.action(askLocked: TaskUI.askLocked, busy: busy || view.job != nil,
                                      confirmationOpen: false,
                                      ready: Self.gameWindowSelectionReady) {
        case .busy:
            // Never replace an active task's status, approval, or confirmation.
            NSSound.beep()
        case .unavailable:
            view.commands = GameWindowEntry.notice(askLocked: TaskUI.askLocked)
            panels.linger(7, refreshBackdrop: false)
        case .invoke:
            onGameWindowSelectionRequested?()
        }
    }
    @objc private func pickHotKey(_ item: NSMenuItem) {
        guard let name = item.representedObject as? String, HotKey.all.contains(where: { $0.name == name }) else { return }
        _ = activateHotKey(name, persist: true)
    }
    @objc private func toggleLogin() { setLogin(!opensAtLogin) }
    @objc private func quit() { NSApp.terminate(nil) }
    @objc private func newChat() {
        guard !terminating else { return }
        guard view.job?.paused != true else { return }
        guard !TaskUI.askLocked else { showAskLock(); return }
        let result = finish(stopIfCommitted: true)
        stopDrawing()
        invalidateGameWindowSelection()
        task += 1
        if result.terminal.exposure == nil { view.answer = "" }
        else { show(result.terminal.render("새 대화를 시작했어.")) }
        panels.hideBox()
        post(["type": "new_chat", "task": task])
        panels.openBar()
    }
}
/// Run with --self-check. Covers the pure logic; the rest needs a real screen.
func selfCheck() {
    func expect(_ ok: Bool, _ what: String) {
        print(ok ? "ok" : "FAILED", what)
        if !ok { exit(1) }
    }
    func fails(_ body: () throws -> Void) -> Bool { do { try body(); return false } catch { return true } }
    // Construct native events only; never post them or move the pointer here.
    do {
        let point = CGPoint(x: 123, y: 456)
        let button = try Actions.clickButton(["button": "right"])
        let (down, up) = try Actions.clickEvents(at: point, button: button, count: 1)
        expect(down.type == .rightMouseDown && up.type == .rightMouseUp && [down, up].allSatisfy {
            $0.location == point && $0.getIntegerValueField(.mouseEventButtonNumber) == 1 && $0.getIntegerValueField(.mouseEventClickState) == 1
        }, "right click builds a matched native pair")
        expect((try? Actions.clickButton([:])) == .left && fails { _ = try Actions.clickButton(["button": "right", "double": true]) }
               && fails { _ = try Actions.clickButton(["button": "middle"]) }, "default left and rejected click combinations")
        for (direction, y, x) in [("up", 1, 0), ("down", -10, 0), ("left", 0, 100), ("right", 0, -37)] {
            var args: [String: Any] = ["direction": direction]
            if direction != "down" { args["amount"] = abs(y + x) }
            let wheel = try Actions.Scroll(args).wheel(at: point)
            expect(wheel.type == .scrollWheel && wheel.location == point && wheel.getIntegerValueField(.scrollWheelEventIsContinuous) == 0
                   && wheel.getIntegerValueField(.scrollWheelEventDeltaAxis1) == Int64(y)
                   && wheel.getIntegerValueField(.scrollWheelEventDeltaAxis2) == Int64(x), "native line wheel \(direction) at the requested point")
        }
        expect([0, 101].allSatisfy { amount in fails { _ = try Actions.Scroll(["direction": "up", "amount": amount]) } }, "wheel line limits")
    } catch { expect(false, "native event creation: \(error)") }
    expect(Screen.isRepeated("회의 시간", in: "박지훈 회의 시간 변경") && !Screen.isRepeated("삭제", in: "박지훈") && !Screen.isRepeated("박지훈", in: ""),
           "text already in its table cell is listed once")
    expect(AppDelegate.isPrivate("com.1password.1password") && AppDelegate.isPrivate("com.apple.Passwords") && !AppDelegate.isPrivate("com.google.Chrome"),
           "password apps are not sent along with a question")
    let page = CGContext(data: nil, width: 64, height: 20, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                         bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    let black = Backdrop.average(page.makeImage()!) ?? 1
    page.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
    page.fill(CGRect(x: 0, y: 0, width: 64, height: 20))
    expect(black < 0.05 && Backdrop.average(page.makeImage()!) ?? 0 > 0.95, "a white page counts as bright, a black one does not")
    expect(Backdrop.isLight(0.95, before: false) && !Backdrop.isLight(0.6, before: false) && Backdrop.isLight(0.6, before: true)
           && !Backdrop.isLight(0.2, before: true), "dark text on a light background only")
    expect(PanelModel.next(0, by: 1, of: 3) == 1 && PanelModel.next(2, by: 1, of: 3) == 0 && PanelModel.next(0, by: -1, of: 3) == 2
           && PanelModel.next(nil, by: 1, of: 3) == 0 && PanelModel.next(nil, by: -1, of: 3) == 2, "the arrow keys go through the commands")
    let names = { AppDelegate.matching($0)?.map(\.name) }
    let past = PanelModel()
    expect(past.recall(-1, from: "") == nil, "nothing sent yet")
    ["one", "two", "two"].forEach(past.remember)
    expect(past.recall(1, from: "") == nil && past.recall(-1, from: "") == "two" && past.recall(-1, from: "two") == "one"
           && past.recall(-1, from: "one") == "one" && past.recall(1, from: "one") == "two" && past.recall(1, from: "two") == "",
           "the arrow keys go through the sent messages")
    expect(past.recall(-1, from: "") == "two" && past.recall(-1, from: "two!") == nil && past.recall(-1, from: "mine") == nil,
           "a text the user wrote or changed stays")
    let field = InputView()
    field.model = past
    let press = { (code: UInt16) in
        field.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.function, .numericPad], timestamp: 0, windowNumber: 0,
                                             context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code)!)
        return field.string
    }
    expect([126, 126, 125, 125].map(press) == ["two", "one", "two", ""], "the arrow keys fill the field")
    let suggestions = PanelModel()
    suggestions.answer = "answer"
    suggestions.status = "working"
    suggestions.onDraft = { [weak suggestions] draft in
        guard let rows = names(draft) else { return }
        suggestions?.showSuggestions(rows.map { ($0, $0) }, pickFirst: false)
    }
    suggestions.draft = "/"
    expect(suggestions.move(1) && suggestions.picked == 0 && suggestions.dismissSuggestions(), "dismiss a selected slash list")
    expect(suggestions.commands.isEmpty && suggestions.rows.isEmpty && suggestions.picked == nil && suggestions.draft == "/"
           && suggestions.answer == "answer" && suggestions.status == "working", "dismissal preserves input and ongoing work")
    suggestions.draft = "/"
    expect(!suggestions.move(1) && !suggestions.dismissSuggestions(), "unchanged draft stays closed and releases Escape")
    suggestions.draft = "/설"
    expect(suggestions.rows.first?.name == "/설정", "editing restores suggestions")
    suggestions.commands = "note"
    expect(!suggestions.dismissSuggestions() && suggestions.commands == "note", "a note is not a suggestion list")
    var sentCommands = [String]()
    suggestions.onSend = { sentCommands.append($0) }
    suggestions.showSuggestions([("/설정", "settings"), ("/기록", "history")], pickFirst: false, heading: "unknown command")
    suggestions.choose("/종료")
    suggestions.choose("/기록")
    suggestions.choose("/기록")
    expect(sentCommands == ["/기록"] && suggestions.rows.isEmpty && suggestions.heading == nil && suggestions.draft.isEmpty,
           "help rows consume exactly one valid selection and clear the draft")
    expect(HotKey.mathbong.allSatisfy { key in
        !HotKey.original.contains { $0.code == key.code && $0.carbon == key.carbon }
    } && HotKey.mathbong[0].carbon == (controlKey | optionKey | shiftKey), "Mathbong shortcuts do not overlap the original app")
    let modelIDs = MathbongModels.ids
    expect(MathbongModels.resolve(saved: nil, environment: " ") == "codex-gpt-6.3-astra"
           && MathbongModels.resolve(saved: nil, environment: " mathbong/custom ") == "custom"
           && MathbongModels.resolve(saved: modelIDs[1], environment: "custom") == modelIDs[1], "selection overrides environment and default")
    expect(modelIDs.allSatisfy { id in
        MathbongModels.fields(id, game: true) == ["model": "game", "mathbong_model": id]
            && MathbongModels.fields(id, game: false) == ["model": "sonnet", "mathbong_model": id]
    }, "game mode preserves the Mathbong model")
    let choices = AppDelegate.commands.compactMap(\.model)
    expect(choices == (Main.isMathbong ? modelIDs + ["game"] : ["sonnet", "opus", "haiku", "game"]), "bundle-specific slash choices")
    expect(names("/")?.count == AppDelegate.commands.count && names("/설") == ["/설정"] && names("/없음") == []
           && names("/Users/me") == nil && names("/설정 열어") == nil && names("안녕") == nil, "commands are told from text for Claude")
    let actions = Actions()
    actions.safety.begin(1)
    actions.safety.menuOpen = true
    expect((try? actions.check(1)) == nil, "nothing is done while the own menu is open")
    actions.safety.menuOpen = false
    expect((try? actions.check(1)) != nil, "and it goes on after that")
    let main = CGRect(x: 0, y: 0, width: 1512, height: 982)
    let retina = ShotMap(window: CGRect(x: 100, y: 50, width: 400, height: 300), display: main, backing: 2)
    expect(retina.scale == 2 && retina.point(x: 200, y: 100) == CGPoint(x: 200, y: 100), "retina: small window keeps full detail")
    let big = ShotMap(window: main, display: main, backing: 2)
    let corner = big.point(x: 1279, y: big.pixels.height - 1)!
    expect(big.pixels.width == 1280 && abs(corner.x - 1512) < 2 && abs(corner.y - 982) < 2, "large window is scaled down and mapped back")
    let left = ShotMap(window: CGRect(x: -1800, y: -200, width: 1000, height: 800), display: CGRect(x: -1920, y: -300, width: 1920, height: 1080), backing: 1)
    expect(left.point(x: 0, y: 0) == CGPoint(x: -1800, y: -200), "second display with negative coordinates")
    let split = ShotMap(window: CGRect(x: -100, y: 0, width: 500, height: 500), display: main, backing: 1)
    expect(split.point(x: 0, y: 0) == CGPoint(x: 0, y: 0), "window across two displays maps from the visible part")
    expect(retina.point(x: 801, y: 0) == nil, "point outside the picture")
    let part = try! big.crop(CGRect(x: 640, y: 100, width: 200, height: 400))
    let zoomed = ShotMap(window: main, display: main, backing: 2, crop: part)
    let there = big.point(x: 640, y: 100)!, same = zoomed.point(x: 0, y: 0)!
    expect(abs(there.x - same.x) < 0.01 && abs(there.y - same.y) < 0.01 && zoomed.pixels.height == 640
        && ShotMap(window: main, display: main, backing: 2, crop: (zoomed.region, zoomed.scale)) == zoomed && fails { _ = try big.crop(.zero) },
        "part of a screenshot maps to the same place")

    let mark = Drawing.areas([[CGPoint(x: 100, y: 100), CGPoint(x: 200, y: 160)], [CGPoint(x: 5, y: 5)]])
    expect(mark == [CGRect(x: 100, y: 100, width: 100, height: 60), CGRect(x: -7, y: -7, width: 24, height: 24)], "drawn areas")
    expect(Screen.marked(CGRect(x: 120, y: 110, width: 50, height: 20), by: mark) && Screen.marked(CGRect(x: 50, y: 90, width: 300, height: 100), by: mark)
        && !Screen.marked(CGRect(x: 0, y: 0, width: 1500, height: 900), by: mark) && !Screen.marked(CGRect(x: 300, y: 300, width: 50, height: 20), by: mark),
        "finds what was circled, not the whole window")

    var versions = Versions<String>()
    let ids = versions.add(["a", "b", "c", "d", "e", "f", "g", "h", "i", "j"]) { $0 }
    let shot = versions.add(retina)
    expect((try? versions.element("\(ids[6])")) == "g", "look ids survive a screenshot")
    versions.invalidate()
    expect(fails { _ = try versions.element("\(ids[6])") } && fails { _ = try versions.shot(shot) }, "acting drops old ids and coordinates")
    let after = versions.add(["X", "b", "c", "d", "e", "f", "g", "h", "i", "j"]) { $0 }
    expect(Array(after[4...]) == Array(ids[4...]) && Set(after[..<4]).isDisjoint(with: ids) && (try? versions.element("\(ids[6])")) == "g"
        && fails { _ = try versions.element("\(ids[1])") }, "unchanged elements keep their id, those next to a change do not")
    // Two rows with the same button at the end of each; only the far end of the second row becomes another item.
    var rows = Versions<String>()
    let kind = { (e: String) in String(e.prefix(while: { $0 != "#" })) }
    let first = rows.add(["mail1", "a", "b", "c", "d", "delete#1", "mail2", "e", "f", "g", "h", "delete#2"], name: kind)
    let second = rows.add(["mail1", "a", "b", "c", "d", "delete#1", "mail3", "e", "f", "g", "h", "delete#2"], name: kind)
    expect(first[11] != second[11] && first[1] == second[1], "a repeated button gets a new id when its row becomes another item")
    let word = { (e: String) in String(e.prefix(1)) }
    var list = Versions<String>()
    let old = list.add(["d1", "a", "b", "c", "d2", "e", "f", "g", "u"], name: word)
    _ = list.add(["d1", "a", "b", "c", "d2", "x", "f", "g", "u"], name: word)
    expect(list.isInPlace("\(old[0])", name: word) && !list.isInPlace("\(old[4])", name: word) && list.isInPlace("\(old[8])", name: word)
        && !list.isInPlace("\(old[5])", name: word), "before a click, a repeated button must still be in the same row")
    let circled = list.add(["d2"], whole: false, name: word)
    _ = list.add(["d2", "y", "g", "u"], name: word)
    expect(!list.isInPlace("\(circled[0])", name: word), "being the only one left does not make a button the same one, circled or not")
    expect(Actions.count("가나", in: "가나 다 가나") == 2 && Actions.count("가나", in: "가") == 0, "copies of a pasted text")
    versions.forget()
    expect(Set(versions.add(["g", "h"]) { $0 }).isDisjoint(with: ids + after) && fails { _ = try versions.element("\(ids[6])") }, "after the user stepped in no old id returns")

    func picture(_ button: CGRect?, _ color: NSColor = .black) -> CGImage {
        let context = CGContext(data: nil, width: 400, height: 300, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(.white)
        context.fill(CGRect(x: 0, y: 0, width: 400, height: 300))
        context.setFillColor(color.cgColor)
        if let button { context.fill(button) }
        return context.makeImage()!
    }
    // Drawing counts from the bottom, screenshots from the top: y 240...260 is 40...60 from the top.
    let empty = picture(nil), button = picture(CGRect(x: 90, y: 240, width: 40, height: 20)), caret = picture(CGRect(x: 100, y: 240, width: 1, height: 18))
    expect(!Screen.samePatch(empty, button, x: 100, y: 50) && Screen.samePatch(empty, button, x: 300, y: 250), "a new button at the point is noticed")
    let icon = picture(CGRect(x: 97, y: 247, width: 6, height: 6))
    expect(!Screen.samePatch(empty, icon, x: 100, y: 50), "a tiny icon at the point is noticed")
    let spot = CGRect(x: 90, y: 240, width: 20, height: 20)
    let red = picture(spot, NSColor(red: 0.8, green: 0.2, blue: 0.2, alpha: 1)), green = picture(spot, NSColor(red: 0.2, green: 0.5, blue: 0.2, alpha: 1))
    expect(!Screen.samePatch(red, green, x: 100, y: 50), "a colour change is noticed")
    expect(Screen.samePatch(empty, caret, x: 100, y: 50), "a blinking cursor is not a change")

    let record = Entry.parse(Data("{\"time\": 1.5, \"kind\": \"did\", \"text\": \"a\"}\n{\"time\": 2, \"ki".utf8))
    expect(record == [Entry(time: 1.5, kind: .did, text: "a")], "a half-written line of the record is skipped")

    let safety = Safety()
    safety.prepare()
    safety.intervened()
    safety.begin(3)
    expect(safety.needsLook, "stepping in while a task starts is not forgotten")
    safety.looked()
    expect(safety.allows(3) && !safety.allows(2), "only the current task may act")
    safety.intervened()
    expect(safety.needsLook && !safety.quiet, "stepping in pauses and asks for a new look")
    safety.target = 10
    expect(safety.retarget(11, 3) && !safety.retarget(12, 2) && safety.target == 11, "an old task cannot change the target")
    safety.block()
    expect(!safety.allows(3) && !safety.retarget(12, 3) && safety.target == 11, "stop blocks at once")
    expect((try? Actions.keyCode("cmd+Shift+a"))?.0 == kVK_ANSI_A && fails { _ = try Actions.keyCode("hyper+a") } && fails { _ = try Actions.keyCode("enter+") }, "key names")

    // A white game, 100 x 50, with a black block. The player jumps while the block is near.
    func game(_ block: CGRect?) -> [UInt8] {
        (0..<50).flatMap { y in (0..<100).flatMap { x in [UInt8](repeating: block?.contains(CGPoint(x: x, y: y)) == true ? 0 : 255, count: 4) } }
    }
    let near: [Any] = ["<", ["get", "rock", "left"], 40.0], close: [Any] = ["and", ["<", ["get", "rock", "vx"], 0], ["<", ["abs", ["-", ["get", "rock", "x"], 25.0]], 1]]
    let rock = Reflex.Thing(name: "rock", color: [255, 255, 255], other: true, tolerance: 40, area: [10, 0, 90, 50], around: nil)
    let above = Reflex.Thing(name: "above", color: [0, 0, 0], other: false, tolerance: 40, area: [-5, -10, 10, 5], around: "rock")
    var reflex = Reflex(things: [rock, above], rules: [.init(when: near, act: .press("space"), seconds: 0.05, every: 0.15), .init(when: near, act: .hold("left"), seconds: 0, every: 0)], until: close)
    func step(_ block: CGRect?, _ t: Double) -> ([Reflex.Does], Bool) {
        game(block).withUnsafeBufferPointer { reflex.step(Frame(base: $0.baseAddress!, stride: 400, width: 100, height: 50), t) }
    }
    expect(step(nil, 0).0.isEmpty && step(CGRect(x: 60, y: 20, width: 10, height: 10), 0.1).0.isEmpty, "a game thing that is missing or far does nothing")
    expect(reflex.seen["rock"]?["n"] == 100 && reflex.seen["rock"]?["right"] == 70 && reflex.seen["above"]?["n"] == 0, "a game thing is found by colour")
    let begun = step(CGRect(x: 30, y: 20, width: 10, height: 10), 0.2).0
    expect(begun.contains(.down("space")) && begun.contains(.down("left")), "a rule presses its key")
    expect(step(CGRect(x: 28, y: 20, width: 10, height: 10), 0.26).0 == [.up("space")], "a tap ends, a held key stays down")
    let last = step(CGRect(x: 20, y: 20, width: 10, height: 10), 0.4)
    expect(last.1 && last.0 == [.up("left")] && reflex.release().isEmpty, "at the end no key stays down")
}
#endif
