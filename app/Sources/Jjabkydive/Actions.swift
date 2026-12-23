import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// What the event tap (main thread) and the action queue both need to know.
final class Safety {
    private let lock = NSLock()
    private var _task = 0, _running = false, _needsLook = false, _lastInput = Date.distantPast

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
}

/// Everything Claude can do to the Mac goes through `run`, on one serial queue.
final class Actions {
    static let queue = DispatchQueue(label: "actions", qos: .userInitiated)
    static let marker: Int64 = 0x6A6A6162  // marks our own events so the tap can ignore them

    let screen = Screen()
    let safety = Safety()
    private var seenFocus: Node?  // what the approval check was told about the keyboard focus
    private var clicked: AXUIElement?  // the last element clicked by id
    private var focusChanges = 0  // tells two elements with the same name apart
    // Set by the app; called on the main thread.
    var releaseFocus: () -> Void = {}
    var passThrough: (Bool) -> Void = { _ in }
    var chatIsKey: () -> Bool = { false }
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
        guard Self.frontmost() == (try screen.requireTarget().processIdentifier) else {
            throw Failure("The user is in another app now, so the circle would be in the wrong place.")
        }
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
            throw Failure("Esc-to-stop is not available, so acting is off. Tell the user to turn on Accessibility for Jjabkydive.")
        }
        while !safety.quiet || DispatchQueue.main.sync(execute: chatHasDraft) {
            try check(task)
            Thread.sleep(forTimeInterval: 0.1)
        }
        try waitForSystemDialog(task)
        guard !safety.needsLook else { throw Failure("The user stepped in, so the screen may have changed. Call look first.") }

        // 2. The chat window must not catch what is meant for the app.
        DispatchQueue.main.sync(execute: releaseFocus)
        Thread.sleep(forTimeInterval: 0.05)

        // 3. Right app in front?
        let alive = screen.target.map { !$0.isTerminated } ?? false
        if alive || tool != "open_app" { try requireFront() }

        // 4 and 5. Per tool.
        var note = "Done."
        switch tool {
        case "click": try click(args, task)
        case "type_text":
            try requireFocus(secureAllowed: false)
            try paste(args["text"] as? String ?? "", task)
        case "press_key": try pressKeys([args["key"] as? String ?? ""], task)
        case "press_keys": try pressKeys(args["keys"] as? [String] ?? [], task)
        case "scroll": try scroll(args, task)
        case "open_app": note = try open(args["app"] as? String ?? "", task)
        default: throw Failure("Unknown tool \(tool).")
        }
        screen.invalidate()
        let then = args["then"] as? String ?? "text"
        Thread.sleep(forTimeInterval: then == "text" ? 0.35 : 0.12)
        try check(task)
        // If the user stepped in meanwhile, keep it that way: Claude must look by itself.
        if safety.needsLook { return ["text": note + " The user stepped in; call look before the next action."] }
        switch then {
        case "nothing": return ["text": note]
        case "screenshot":
            guard let shot = try? screen.screenshotAgain() else { return ["text": note + " The picture could not be taken; call screenshot."] }
            return ["text": note + "\n" + shot.text, "image": shot.jpeg]
        default:
            guard let seen = try? screen.look() else { return ["text": note + " The screen could not be read; call look."] }
            return ["text": note, "screen": seen]
        }
    }

    /// Many keys in one go. Every one is checked, since earlier ones may have moved the focus or the user may step in.
    private func pressKeys(_ combos: [String], _ task: Int) throws {
        guard !combos.isEmpty else { throw Failure("No keys given.") }
        let codes = try combos.map(Self.keyCode)
        try typingLatin(codes) { try press(codes, task) }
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
    private func press(_ codes: [(Int, CGEventFlags)], _ task: Int) throws {
        for (index, (code, flags)) in codes.enumerated() {
            if index > 0 { Thread.sleep(forTimeInterval: 0.04) }
            let harmless = [kVK_Tab, kVK_Return, kVK_Escape].contains(code)
            do {
                guard !safety.needsLook else { throw Failure("The user stepped in. Call look first.") }
                try requireFront()
                // The first key goes where the approval check looked; later ones may follow the focus inside the app.
                try index == 0 ? requireFocus(secureAllowed: harmless) : requireOwnFocus(secureAllowed: harmless)
            } catch let failure as Failure { throw Failure("Stopped after \(index) keys. " + failure.text) }
            try key(code, flags, task)
        }
    }

    private func check(_ task: Int) throws {
        guard safety.allows(task) else { throw Failure("The user stopped this task.") }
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
            throw Failure("The user is in another app now. Do not act. Tell the user to come back to \(target.localizedName ?? "the app") and say continue.")
        }
        guard !DispatchQueue.main.sync(execute: chatIsKey) else { throw Failure("The chat window still has the keyboard. Try again.") }
    }

    /// Asked from the window server: NSWorkspace's own value only updates with the main run loop.
    static func frontmost() -> pid_t? {
        DispatchQueue.main.sync { NSWorkspace.shared.frontmostApplication?.processIdentifier }
    }

    private func requireFocus(secureAllowed: Bool) throws {
        let target = try screen.requireTarget()
        let now = focusNode(target)
        guard now?.element == seenFocus?.element, now?.role == seenFocus?.role, now?.label == seenFocus?.label else {
            throw Failure("The keyboard focus moved just now. Nothing was typed. Call look and try again.")
        }
        try requireOwnFocus(secureAllowed: secureAllowed)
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

    private func click(_ args: [String: Any], _ task: Int) throws {
        let double = args["double"] as? Bool ?? false
        clicked = nil
        if let id = args["element"] as? String {
            let node = try screen.versions.element(id)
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
            guard let frame = node.element.frame, frame.width > 0, frame.height > 0 else { throw Versions<Node>.stale }
            try mouseClick(CGPoint(x: frame.midX, y: frame.midY), double, task)
        } else {
            guard let version = args["version"] as? Int, let x = args["x"] as? Double, let y = args["y"] as? Double else {
                throw Failure("Give an element id, or version, x and y.")
            }
            try mouseClick(try screen.point(version: version, x: x, y: y), double, task)
        }
    }

    /// Runs `body` with the pointer's place restored and the chat window letting the mouse through.
    private func withMouse(at point: CGPoint, _ body: () throws -> Void) throws {
        try requireUncovered(point)
        let before = CGEvent(source: nil)?.location
        DispatchQueue.main.sync { passThrough(true) }
        defer {
            Thread.sleep(forTimeInterval: 0.1)
            DispatchQueue.main.sync { passThrough(false) }
            if let before { CGWarpMouseCursorPosition(before) }
        }
        Thread.sleep(forTimeInterval: 0.06)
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

    /// Pasting avoids the Korean input method and never presses Enter.
    private func paste(_ text: String, _ task: Int) throws {
        let board = NSPasteboard.general
        let saved = (board.pasteboardItems ?? []).map { item in
            let copy = NSPasteboardItem()
            for type in item.types { if let data = item.data(forType: type) { copy.setData(data, forType: type) } }
            return copy
        }
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        // Asks clipboard managers not to keep this.
        item.setData(Data(), forType: .init("org.nspasteboard.TransientType"))
        board.clearContents()
        board.writeObjects([item])
        let mine = board.changeCount
        defer {
            Thread.sleep(forTimeInterval: 0.4)  // slow apps read the clipboard late
            if board.changeCount == mine {
                board.clearContents()
                if !saved.isEmpty { board.writeObjects(saved) }
            }
        }
        try key(kVK_ANSI_V, .maskCommand, task)
    }

    private func key(_ code: Int, _ flags: CGEventFlags, _ task: Int) throws {
        let down = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: true)
        let up = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: false)
        down?.flags = flags
        up?.flags = flags
        try post(down, task)
        send(up)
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

    /// The only way the target changes.
    private func open(_ wanted: String, _ task: Int) throws -> String {
        let app = try Self.find(wanted)
        try check(task)
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.openApplication(at: app.url, configuration: config)
        for _ in 0..<80 {
            Thread.sleep(forTimeInterval: 0.1)
            try check(task)
            let front = DispatchQueue.main.sync { NSWorkspace.shared.frontmostApplication }
            if let front, front.bundleIdentifier == app.bundle {
                screen.target = front
                Thread.sleep(forTimeInterval: 0.5)
                return "\(app.name) is now the target."
            }
        }
        throw Failure("\(app.name) did not come to the front. The target did not change.")
    }
}
