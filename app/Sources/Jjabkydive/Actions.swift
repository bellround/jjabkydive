import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// What the event tap (main thread) and the action queue both need to know.
final class Safety {
    private let lock = NSLock()
    private var _task = 0, _running = false, _needsLook = false, _lastInput = Date.distantPast, _target: pid_t?, _menuOpen = false

    private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }

    /// Before the first reading for a new task. Stepping in after this counts, even before `begin`.
    func prepare() { locked { _needsLook = false } }
    func begin(_ task: Int) { locked { _task = task; _running = true } }
    func block() { locked { _running = false } }
    func allows(_ task: Int) -> Bool { locked { _running && _task == task } }
    /// The user clicked, typed or scrolled somewhere: whatever Claude saw may be gone.
    func intervened() { locked { _needsLook = true; _lastInput = Date() } }
    func inputSeen() { locked { _lastInput = Date() } }
    func looked() { locked { _needsLook = false } }
    var needsLook: Bool { locked { _needsLook } }
    var quiet: Bool { locked { Date().timeIntervalSince(_lastInput) > 0.7 } }
    /// Our own menu holds the approval setting, so no key or click of Claude may land in it.
    var menuOpen: Bool { get { locked { _menuOpen } } set { locked { _menuOpen = newValue } } }
    /// The app Claude works in. What the user does in other apps does not matter.
    var target: pid_t? { get { locked { _target } } set { locked { _target = newValue } } }
    /// For a running task. False when it was stopped meanwhile: a newer task may already have its own target.
    func retarget(_ pid: pid_t, _ task: Int) -> Bool {
        locked {
            guard _running, _task == task else { return false }
            _target = pid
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
    private var visit: (from: NSRunningApplication, task: Int)?  // where the user was before we came to the front; main thread only
    // Set by the app; called on the main thread.
    var releaseFocus: () -> Void = {}
    var passThrough: (Bool) -> Void = { _ in }
    var chatIsKey: () -> Bool = { false }
    var chatCovers: (CGPoint) -> Bool = { _ in true }  // point from the top left
    var chatHasDraft: () -> Bool = { false }
    var tapWorks: () -> Bool = { false }
    var mark: (CGRect, String) -> Void = { _, _ in }

    // ponytail: IDEs count as terminals everywhere, since their editor and built-in terminal can't be told apart reliably
    private static let terminals = ["com.googlecode.iterm2", "com.apple.terminal", "com.mitchellh.ghostty", "dev.warp", "net.kovidgoyal.kitty",
                                    "org.alacritty", "com.github.wez.wezterm", "com.microsoft.vscode", "com.jetbrains", "com.google.android.studio",
                                    "com.todesktop", "com.exafunction.windsurf", "dev.zed", "com.vscodium", "com.apple.dt.xcode"]

    func run(_ tool: String, _ args: [String: Any], task: Int) -> [String: Any] {
        do {
            guard safety.allows(task) else { throw Failure("The user stopped this task.") }
            switch tool {
            case "look":
                // In the middle of several steps: a user who stepped in must not go unnoticed.
                if args["keep"] as? Bool == true, safety.needsLook { throw Failure("The user stepped in. Call look first.") }
                forgetAfterIntervention()
                return ["ok": true, "screen": try screen.look()]
            case "screenshot":
                forgetAfterIntervention()
                var part: (Int, CGRect)?
                if let version = args["version"] as? Int, let x = args["x"] as? Double, let y = args["y"] as? Double,
                   let width = args["width"] as? Double, let height = args["height"] as? Double {
                    part = (version, CGRect(x: x, y: y, width: width, height: height))
                }
                let shot = try screen.screenshot(part: part)
                return ["ok": true, "text": shot.text, "image": shot.jpeg]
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
                return try act(tool, args, task: task).merging(["ok": true]) { $1 }
            }
        } catch let failure as Failure {
            return ["ok": false, "text": failure.text]
        } catch {
            return ["ok": false, "text": error.localizedDescription]
        }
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

    private func describe(_ args: [String: Any]) throws -> [String: Any] {
        let tool = args["tool"] as? String
        if tool == "open_app" { return ["app": try Self.find(args["app"] as? String ?? "").info] }
        let target = try screen.requireTarget()
        let bundle = target.bundleIdentifier ?? ""
        var info: [String: Any] = ["app": ["name": target.localizedName ?? bundle, "bundle": bundle],
                                   "terminal": Self.terminals.contains { bundle.lowercased().hasPrefix($0) }]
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

    private func act(_ tool: String, _ args: [String: Any], task: Int) throws -> [String: Any] {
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
            freeKeyboard()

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
                freeKeyboard()
                guard !safety.needsLook else { throw Failure("The user stepped in. Call look first.") }
                try requireFront()
                try click(args, false, task)
            }
        case "type_text":
            returnClipboard()  // may wait, so before the checks
            try requireFocus(secureAllowed: false, away)
            let text = args["text"] as? String ?? ""
            try away ? typeAway(text, task) : paste(text, task)
        case "press_key": try pressKeys([args["key"] as? String ?? ""], away, task)
        case "press_keys":
            let times = { (name: String) in (args[name] as? [Int] ?? []).map { Double($0) / 1000 } }
            try pressKeys(args["keys"] as? [String] ?? [], away, task, holds: times("holds"), waits: times("waits"))
        case "scroll": try away ? scrollAway(args, task) : scroll(args, task)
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

    /// Many keys in one go. Every one is checked, since earlier ones may have moved the focus or the user may step in.
    /// `holds` and `waits` are seconds per key: how long it stays down, and how long nothing happens after it.
    private func pressKeys(_ combos: [String], _ away: Bool, _ task: Int, holds: [Double] = [], waits: [Double] = []) throws {
        guard !combos.isEmpty else { throw Failure("No keys given.") }
        if away {
            guard holds.isEmpty else { throw Self.needsFront }
            return try pressAway(combos, task)
        }
        let codes = try combos.map(Self.keyCode)
        try typingLatin(codes) { try press(codes, task, holds, waits) }
    }

    /// With Korean input on, the key "a" would type "ㅁ". Switches to a Latin layout for plain letters, then back.
    private func typingLatin(_ codes: [(Int, CGEventFlags)], _ body: () throws -> Void) throws {
        let special = [kVK_Tab, kVK_Return, kVK_Escape, kVK_Space, kVK_Delete, kVK_ForwardDelete, kVK_UpArrow, kVK_DownArrow,
                       kVK_LeftArrow, kVK_RightArrow, kVK_Home, kVK_End, kVK_PageUp, kVK_PageDown]
        guard codes.contains(where: { !special.contains($0.0) && $0.1.isDisjoint(with: [.maskCommand, .maskControl]) }) else { return try body() }
        let before: TISInputSource? = DispatchQueue.main.sync {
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
    private func press(_ codes: [(Int, CGEventFlags)], _ task: Int, _ holds: [Double], _ waits: [Double]) throws {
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
            try key(code, flags, task, hold: holds.indices.contains(index) ? holds[index] : 0)
            if waits.indices.contains(index) { try pause(waits[index], task) }
        }
    }

    /// Ends early when the user stops the task, steps in or goes to another app.
    private func pause(_ seconds: Double, _ task: Int) throws {
        let end = Date(timeIntervalSinceNow: seconds)
        while end.timeIntervalSinceNow > 0 {
            try check(task)
            guard !safety.needsLook else { throw Failure("The user stepped in. Call look first.") }
            try requireFront()
            Thread.sleep(forTimeInterval: min(0.03, max(0, end.timeIntervalSinceNow)))
        }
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
            let points = things.compactMap { ($0["at"] ?? $0["not_at"]) as? [Double] }
            player = try screen.filming(args["version"] as? Int ?? 0, points) { [self] map, colors, filter, config in
                var colors = colors[...]
                let made = try things.map { thing -> Reflex.Thing in
                    let color: [Int]
                    if let hex = (thing["color"] as? String).flatMap({ Int($0.dropFirst(), radix: 16) }) { color = [hex >> 16, hex >> 8 & 255, hex & 255] }
                    else if let one = colors.popFirst() { color = one } else { throw Failure("A thing has no colour.") }
                    return Reflex.Thing(name: thing["name"] as? String ?? "", color: color, other: thing["not_at"] != nil,
                                        tolerance: Int(thing["tolerance"] as? Double ?? 40), area: thing["area"] as? [Double], around: thing["around"] as? String)
                }
                let new = Player(Reflex(things: made, rules: rules, until: args["until"]))
                var checked = Date.distantPast  // only used on the player's thread
                let guarded = { [self] in
                    if Date().timeIntervalSince(checked) > 0.3 {  // asking the app takes a moment
                        guard try screen.window().frame == map.window else { throw Failure("The window has moved. Take a new screenshot.") }
                        checked = Date()
                    }
                    try check(task)
                    guard !safety.needsLook else { throw Failure("The user stepped in. Call look first.") }
                    try requireFront()
                    guard !IsSecureEventInputEnabled() else { throw Failure("A password is being entered.") }
                }
                try await new.start(filter, config, first: first, wrap: { [self] in try typingLatin(Array(codes.values), $0) }, act: { [self] in
                    switch $0 {
                    case .down(let key):
                        // Before every key: the one before, a click or the page itself may have moved the focus.
                        // Many games do not report a focus; then the system's own sign that a password is being entered decides, as for other keys.
                        try requireOwnFocus(secureAllowed: false)
                        try guarded()
                        try post(CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(codes[key]!.0), keyDown: true), task)
                    case .up(let key): send(CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(codes[key]!.0), keyDown: false))
                    case .click(let x, let y):
                        checked = .distantPast
                        try guarded()
                        if let point = map.point(x: x, y: y) { try mouseClick(point, false, task) }
                    }
                }, guarded: guarded)
                return new
            }
        }
        guard let player else { throw Failure("Nothing is being played. Send rules.") }
        let (text, image) = try player.watch(args["seconds"] as? Double ?? 10) { try check(task) }
        if !player.ended.isEmpty { self.player = nil }
        var answer: [String: Any] = ["text": text]
        answer["image"] = image
        return answer
    }

    private func freeKeyboard() {
        guard DispatchQueue.main.sync(execute: chatIsKey) else { return }
        DispatchQueue.main.sync(execute: releaseFocus)
        Thread.sleep(forTimeInterval: 0.05)
    }

    func check(_ task: Int) throws {
        guard safety.allows(task) else { throw Failure("The user stopped this task.") }
        guard !safety.menuOpen else { throw Failure("The user has the menu of \(Main.isMathbong ? Main.appName : "jjabkydive") open. Stop here and tell them what is left.") }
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
        DispatchQueue.main.sync { NSWorkspace.shared.frontmostApplication?.processIdentifier }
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
                    try select(CFRange(location: combo == "cmd+down" ? length : 0, length: combo == "cmd+a" ? length : 0), in: focus.element)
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
    private func select(_ range: CFRange, in field: AXUIElement) throws {
        var wanted = range
        guard let value = AXValueCreate(.cfRange, &wanted) else { throw Self.needsFront }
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
    private func scrollAway(_ args: [String: Any], _ task: Int) throws {
        guard let direction = args["direction"] as? String, ["up", "down"].contains(direction) else { throw Self.needsFront }
        let pages = max(1, min(5, Int((args["amount"] as? Double ?? 10) / 20)))
        for _ in 0..<pages {
            try requireFocusAway(secureAllowed: true)
            try postAway(direction == "up" ? kVK_PageUp : kVK_PageDown, [], nil, task)
            Thread.sleep(forTimeInterval: 0.15)
        }
    }

    // MARK: Clicking, scrolling and typing in front

    private func click(_ args: [String: Any], _ away: Bool, _ task: Int) throws {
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
            if !double, !Screen.editable.contains(node.role), (names as? [String])?.contains(kAXPressAction) == true {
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
                if !node.element.isSecure { try? select(CFRange(location: end, length: 0), in: node.element) }
                return
            }
            guard let frame = node.element.frame, frame.width > 0, frame.height > 0 else { throw Versions<Node>.stale }
            try mouseClick(CGPoint(x: frame.midX, y: frame.midY), double, task)
        } else {
            guard let version = args["version"] as? Int, let x = args["x"] as? Double, let y = args["y"] as? Double else {
                throw Failure("Give an element id, or version, x and y.")
            }
            guard !away else { throw Self.needsFront }
            try mouseClick(try screen.point(version: version, x: x, y: y), double, task)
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

    private func mouseClick(_ point: CGPoint, _ double: Bool, _ task: Int) throws {
        try withMouse(at: point) {
            try post(CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left), task)
            for count in 1...(double ? 2 : 1) {
                let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left)
                let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left)
                down?.setIntegerValueField(.mouseEventClickState, value: Int64(count))
                up?.setIntegerValueField(.mouseEventClickState, value: Int64(count))
                try post(down, task)
                Thread.sleep(forTimeInterval: 0.03)
                send(up)  // never leave the button held down, even when stopped
            }
        }
    }

    private func scroll(_ args: [String: Any], _ task: Int) throws {
        let amount = Int32(max(1, min(100, args["amount"] as? Double ?? 10)))
        var area = try screen.window().frame
        if let id = args["element"] as? String { area = try screen.versions.element(id).element.frame }
        guard let area else { throw Versions<Node>.stale }
        let (dy, dx): (Int32, Int32) = switch args["direction"] as? String {
        case "up": (amount, 0)
        case "left": (0, amount)
        case "right": (0, -amount)
        default: (-amount, 0)
        }
        let point = CGPoint(x: area.midX, y: area.midY)
        try withMouse(at: point) {
            try post(CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left), task)
            let wheel = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0)
            wheel?.location = point
            try post(wheel, task)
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

    private func key(_ code: Int, _ flags: CGEventFlags, _ task: Int, hold: Double = 0) throws {
        let down = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: true)
        let up = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: false)
        down?.flags = flags
        up?.flags = flags
        try post(down, task)
        defer { send(up) }  // whatever happens, no key stays down
        try pause(hold, task)
    }

    private func post(_ event: CGEvent?, _ task: Int) throws {
        try check(task)
        send(event)
    }

    private func send(_ event: CGEvent?) {
        event?.setIntegerValueField(.eventSourceUserData, value: Self.marker)
        event?.post(tap: .cghidEventTap)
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
        guard let visit, visit.task == task, case let app = visit.from, !app.isTerminated, !safety.needsLook, let url = app.bundleURL,  // needsLook: the user is working there now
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
        NSWorkspace.shared.openApplication(at: app.url, configuration: config)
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
