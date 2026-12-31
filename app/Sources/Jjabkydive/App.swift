import AppKit
import Carbon.HIToolbox
import EventKit
import ServiceManagement

@main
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
    static let builtIn = ["codex-gpt-6.3-astra", "codex-gpt-6-astra-master", "codex-gpt-6-astra-mail"]
    static let ids = builtIn + (["opencode.jsonc", "opencode.json"].lazy.map {
        configured(try? Data(contentsOf: FileManager.default.homeDirectoryForCurrentUser.appending(path: ".config/opencode/" + $0)))
    }.first { !$0.isEmpty } ?? [])

    /// Only the names of further models are taken from the opencode settings, so that none of them has to be in the source.
    static func configured(_ settings: Data?) -> [String] {
        guard let settings, let root = try? JSONSerialization.jsonObject(with: settings, options: .json5Allowed) as? [String: Any],
              let provider = (root["provider"] as? [String: Any])?["mathbong"] as? [String: Any],
              let models = provider["models"] as? [String: Any] else { return [] }
        return models.keys.filter { !builtIn.contains($0) && !$0.contains(where: \.isWhitespace) && !$0.contains("/") }.sorted()
    }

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
    private var pendingRequest: String?
    private var approval: Int? { view.job?.approval }
    private var usage = ""
    private var menuWanted = false  // opened when the task is over, so nothing Claude still does can land in it
    private var answering = false  // the box holds Claude's text and it is still growing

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
        bridge.onMessage = { [weak self] in self?.receive($0) }
        bridge.onExit = { [weak self] in
            guard let self, self.busy, self.view.job?.sent == true else { return }
            guard self.view.job?.allowsAutomaticFinish == true else { return }
            let job = self.view.job
            self.finish()
            self.show("\(Main.assistantName) 연결이 끊겼어.\n" + (job?.outcome ?? "결과 미확인"))
        }
        actions.releaseFocus = { [panels] in panels.releaseKey() }
        actions.passThrough = { [panels] in panels.passThrough = $0 }
        actions.chatIsKey = { [panels] in panels.bar.isKeyWindow }
        actions.chatCovers = { [panels] in panels.contains(CGPoint(x: $0.x, y: (NSScreen.screens.first?.frame.maxY ?? 0) - $0.y)) }
        actions.chatHasDraft = { [panels] in panels.model.hasDraft }
        actions.mark = { [weak self] in
            guard let self, self.busy, self.approval == nil, self.view.job?.paused == false else { return }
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

    func applicationWillTerminate(_ note: Notification) {
        clickMonitors.forEach { NSEvent.removeMonitor($0) }
        actions.safety.block()
        // Not longer than this: an action in the queue may itself be waiting for the main thread.
        let returned = DispatchSemaphore(value: 0)
        Actions.queue.async { [actions] in actions.returnClipboard(); returned.signal() }
        _ = returned.wait(timeout: .now() + 0.6)
        bridge.quit()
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
        guard !busy, view.job == nil, !view.hasDraft else { return }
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
        view.remember(HistoryText.sanitized(text))  // redact the recall copy only
        actions.safety.block()  // the old task must not act any more, whatever Python does
        task += 1
        menuWanted = false
        let front = NSWorkspace.shared.frontmostApplication
        busy = true
        let current = task, mode = mode, fields = modelFields
        let initial = TaskUI(id: current, focused: focused)
        pendingRequest = text
        view.job = initial
        if !panels.bar.isVisible { panels.bar.orderFrontRegardless() }
        actions.safety.prepare()
        actions.safety.target = front?.processIdentifier
        actions.safety.begin(current)
        work(focused ? "포커스 영역 확인 중" : "현재 창 확인 중")
        guard !view.hasDraft, let revision = actions.safety.permission(current) else { stop(current); return }
        Actions.queue.async { [self] in
            guard actions.safety.permission(current) == revision else { return captureFailed(current) }
            actions.screen.target = front
            var state = initial
            let frame: CGRect?, message: [String: Any]?
            let drawingWindow: AXUIElement?, drawingFocus: AXUIElement?
            do {
                let game = fields["model"] == "game"
                try actions.beginTask(current, focusOnly: focused, game: game && strokes.isEmpty)
                guard actions.safety.permission(current) == revision else { return captureFailed(current) }
                if focused {
                    drawingWindow = nil; drawingFocus = nil
                    guard !Self.isPrivate(front?.bundleIdentifier ?? "") else { return captureFailed(current) }
                    let seen = try actions.observe(task: current, revision: revision)
                    guard let path = actions.screen.targetPath, let pinned = actions.screen.targetFrame else { return captureFailed(current) }
                    frame = pinned
                    state.path = path
                    message = state.ask(text, mode: mode, fields: fields, screen: seen.text, capture: seen.capture?.ipc)
                } else {
                    let drawnOn = Drawing.areas(strokes).map(Self.window(under:))
                    let target = drawnOn.first.flatMap { $0 }.flatMap { NSRunningApplication(processIdentifier: $0.pid) } ?? front
                    if !strokes.isEmpty {
                        guard let target, DispatchQueue.main.sync(execute: { [self] in
                            guard current == self.task, self.busy, !self.view.hasDraft, self.actions.safety.permission(current) == revision,
                                  self.actions.safety.retarget(target.processIdentifier, current) else { return false }
                            return target == front || target.activate()
                        }) else { return captureFailed(current) }
                        actions.screen.target = target
                        try actions.beginTask(current, focusOnly: false, game: game)
                    }
                    let area = strokes.isEmpty ? nil : circled(strokes, on: drawnOn, task: current, revision: revision)
                    let window = try? actions.screen.window()
                    drawingWindow = strokes.isEmpty ? nil : window
                    drawingFocus = strokes.isEmpty ? nil : target.flatMap { AXUIElement.app($0.processIdentifier).child(kAXFocusedUIElementAttribute) }
                    frame = window?.frame
                    let title = window?.label ?? "", app = target?.localizedName ?? ""
                    state.path = [app, title].filter { !$0.isEmpty }.joined(separator: " › ")
                    if state.path.isEmpty { state.path = "창 미확인" }
                    let seen = area == nil && !Self.isPrivate(target?.bundleIdentifier ?? "") ? try? actions.observe(task: current, revision: revision) : nil
                    message = state.ask(text, mode: mode, fields: fields, screen: seen?.text, capture: seen?.capture?.ipc,
                                        app: app, window: title, circled: area)
                }
            } catch { return captureFailed(current) }
            guard let message else { return captureFailed(current) }
            let path = state.path
            DispatchQueue.main.async { [self] in
                guard current == task, busy else { return }
                guard !view.hasDraft, actions.safety.permission(current) == revision else { return captureFailed(current) }
                let expectedTarget = actions.safety.target
                do {
                    try bridge.prepareAsk { [weak self] generation, _ in
                        guard let self, current == self.task, self.busy else { return }
                        let capture = message["capture"] as? [String: Any]
                        let captureID = capture?["id"] as? String
                        let screenValid = message["screen"] == nil || (captureID.map {
                            self.actions.validateSnapshot($0, task: current, revision: revision)
                        } ?? false)
                        let drawingValid: Bool
                        if message["circled"] != nil, let pid = expectedTarget, let drawingWindow {
                            let app = AXUIElement.app(pid)
                            drawingValid = self.actions.safety.target == pid && Self.focusedWindow(pid) == drawingWindow
                                && app.child(kAXFocusedUIElementAttribute) == drawingFocus
                                && NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
                        } else { drawingValid = message["circled"] == nil }
                        let captureValid = screenValid && drawingValid
                        let check = PendingAskGuard(task: current, revision: revision, generation: generation, target: expectedTarget)
                        guard check.permits(task: self.task, revision: self.actions.safety.permission(current),
                                            generation: generation, target: self.actions.safety.target,
                                            busy: self.busy, paused: self.view.job?.paused != false,
                                            sent: self.view.job?.sent != false, draft: self.view.hasDraft,
                                            captureValid: captureValid, connected: self.bridge.isCurrent(generation)) else {
                            self.captureFailed(current)
                            return
                        }
                        // Snapshot validation can take time. Recheck all mutable
                        // task state after it and immediately before the write.
                        guard self.actions.safety.permission(current) == revision, self.actions.safety.target == expectedTarget,
                              self.view.job?.paused == false, self.view.job?.sent == false, !self.view.hasDraft,
                              self.bridge.isCurrent(generation),
                              captureID.map({ self.actions.validateSnapshot($0, task: current, revision: revision) }) ?? (message["screen"] == nil),
                              self.actions.safety.permission(current) == revision, self.actions.safety.target == expectedTarget,
                              self.task == current, self.busy, self.view.job?.paused == false, self.view.job?.sent == false,
                              !self.view.hasDraft, self.bridge.isCurrent(generation) else { self.captureFailed(current); return }
                        do {
                            try self.bridge.sendPrepared(message, generation: generation)
                            self.view.job?.path = focused ? path.replacingOccurrences(of: "Focus / ", with: "포커스 › ") : path
                            if let frame { self.marks.highlight(frame) }
                            self.view.job?.sent = true
                            self.pendingRequest = nil
                            self.work("생각 중")
                        } catch { self.captureFailed(current) }
                    }
                } catch { captureFailed(current) }
            }
        }
    }

    private func captureFailed(_ current: Int) {
        DispatchQueue.main.async { [self] in
            guard current == task, busy, view.job?.sent == false, view.job?.paused == false else { return }
            let request = pendingRequest
            finish()
            show("대상을 확인하지 못해 요청과 화면을 보내지 않았어. 읽을 영역에 포커스를 두고 다시 요청해줘."
                 + (request.map { "\n보내지 않은 요청:\n" + $0 } ?? ""))
        }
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
        do { try actions.screen.select(windowAt: window.frame) } catch {
            return ["text": (error as? Failure)?.text ?? error.localizedDescription]
        }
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
        guard TaskUI.allowsOutbound(message["type"] as? String) else { return }
        do { try bridge.send(message) } catch {
            if let stopNotice { show(stopNotice + "\n에이전트에 중지를 알리지 못했어."); return }
            guard view.job?.allowsAutomaticFinish != false else { return }
            let job = view.job
            finish()
            show("\(Main.assistantName) 연결 실패. 앱을 다시 실행해줘. (\(error.localizedDescription))\n" + (job?.outcome ?? "결과 미확인"))
        }
    }

    private func draftChanged(_ text: String) {
        if busy {
            let editing = view.hasDraft
            actions.safety.setDraft(editing, task: task)
            if editing { pause(task, typing: true) }
            else if view.job?.paused == true { work("일시 정지") }
        } else { suggest(text) }
    }

    private func pause(_ current: Int, typing: Bool = false) {
        guard current == task, busy, let job = view.job else { return }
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
        let unsent = !job.sent ? pendingRequest : nil
        finish()
        task += 1  // retire the task before showing or notifying Stop
        marks.clear()
        show(job.stopNotice + (unsent.map { "\n보내지 않은 요청:\n" + $0 } ?? ""))
        if let id = job.stopRequest(task: current) { post(["type": "stop", "task": id], stopNotice: job.stopNotice) }
    }

    private func finish() {
        view.job?.submission.close()
        actions.safety.block()
        busy = false
        actions.returnToUser(task)
        menuWanted = false
        view.job = nil
        pendingRequest = nil
        answering = false
        view.status = ""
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
                  view.job?.accept(id, task: task) == true else { return }
            let args = message["args"] as? [String: Any] ?? [:], current = task
            let submitting = args["_draftToken"] != nil || args["_submitBeforeMs"] != nil
            var denial: [String: Any] = ["type": "result", "id": id, "task": current, "ok": false,
                                         "text": "Task unavailable. Never retry interrupted input."]
            if submitting { denial["submissionDispatch"] = "not_dispatched" }
            guard let job = view.job, job.permits(tool, task: current), !view.hasDraft,
                  !submitting || (["press_key", "press_keys"].contains(tool) && (args["_draftToken"] as? String)?.isEmpty == false
                    && SubmissionDeadline(args["_submitBeforeMs"])?.isLive(at: SubmissionDeadline.now()) == true),
                  let revision = actions.safety.permission(current) else {
                if submitting { view.job?.submission.rejectUnclaimed() }
                post(denial); return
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
                var result = actions.run(tool, args, task: current, expectedRevision: revision)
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
            finish()
            show((message["message"] as? String ?? "알 수 없는 오류") + "\n" + job.outcome)
        case "done":
            guard var job = view.job, job.allowsAutomaticFinish else { return }
            job.recordCompletion(message)
            let current = task, opensMenu = menuWanted && approval == nil
            finish()
            // Not from here: an open menu holds up this call, and with it every message, until it closes.
            if opensMenu { DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [self] in
                if task == current && !busy && !view.hasDraft { openMenu() }
            } }
            view.finished = true
            show(job.completionNotice(answer: view.answer))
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
                if !panels.bar.isKeyWindow {
                    safety.typedExternally(task: task)
                }
                pause(task, typing: true)
            }
            if !atTarget || panels.bar.isKeyWindow || isShortcut { safety.inputSeen() } else { safety.intervened() }
        case .leftMouseDown, .rightMouseDown, .otherMouseDown, .leftMouseDragged, .scrollWheel:
            // Event locations count from the top of the main screen, windows from its bottom.
            let top = NSScreen.screens.first?.frame.maxY ?? 0
            let point = CGPoint(x: event.location.x, y: top - event.location.y)
            let onChat = panels.isDragged || panels.contains(point)
            !onChat && Self.touches(safety.target, at: point, isFront: atTarget) ? safety.intervened() : safety.inputSeen()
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

    func menuWillOpen(_ menu: NSMenu) { actions.safety.menuOpen = true }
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
    @objc private func pickHotKey(_ item: NSMenuItem) {
        guard let name = item.representedObject as? String, HotKey.all.contains(where: { $0.name == name }) else { return }
        _ = activateHotKey(name, persist: true)
    }
    @objc private func toggleLogin() { setLogin(!opensAtLogin) }
    @objc private func quit() { NSApp.terminate(nil) }
    @objc private func newChat() {
        guard view.job?.paused != true else { return }
        guard !TaskUI.askLocked else { showAskLock(); return }
        finish()
        stopDrawing()
        task += 1
        view.answer = ""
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
    let settings = Data(#"{"provider": {"mathbong": {"models": {"b": {}, "a": {}, "x/y": {}, "codex-gpt-6.3-astra": {},},}}} // note"#.utf8)
    expect(MathbongModels.configured(settings) == ["a", "b"] && MathbongModels.configured(nil).isEmpty
           && MathbongModels.configured(Data("{".utf8)).isEmpty, "further Mathbong models come from the opencode settings")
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
