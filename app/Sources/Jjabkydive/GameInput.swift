import AppKit
import Carbon.HIToolbox

#if !GAME_CANDIDATE_OFFLINE
struct GameInput {
    static let codes = ["shift": kVK_Shift, "w": kVK_ANSI_W, "a": kVK_ANSI_A, "s": kVK_ANSI_S, "d": kVK_ANSI_D, "space": kVK_Space]
    let dx, dy, milliseconds: Int
    let keys: [String]
    let button: CGMouseButton?

    init(_ args: [String: Any]) throws {
        let invalid = Failure("Invalid game input.")
        func integer(_ name: String, _ fallback: Int, _ range: ClosedRange<Int>) throws -> Int {
            guard let raw = args[name] else { return fallback }
            guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  !["d", "f"].contains(String(cString: number.objCType)), let n = raw as? Int, range.contains(n) else { throw invalid }
            return n
        }
        dx = try integer("dx", 0, GameMotionPlan.deltaRange)
        dy = try integer("dy", 0, GameMotionPlan.deltaRange)
        milliseconds = try integer("duration_ms", 100, GameMotionPlan.durationRange)
        guard args.keys.allSatisfy({ ["dx", "dy", "keys", "button", "duration_ms"].contains($0) }),
              let names = (args["keys"] ?? [String]()) as? [String], names.count <= Self.codes.count,
              Set(names).count == names.count, names.allSatisfy({ Self.codes[$0] != nil }) else { throw invalid }
        keys = names.filter { $0 == "shift" } + names.filter { $0 != "shift" }
        if let value = args["button"] {
            guard let name = value as? String, ["left", "right"].contains(name) else { throw invalid }
            button = name == "left" ? .left : .right
        } else { button = nil }
        guard button != nil || !keys.isEmpty || dx != 0 || dy != 0 else { throw invalid }
    }

    func events(from origin: CGPoint) throws -> (pairs: [(CGEvent, CGEvent)], motion: CGEvent?) {
        (try holdPairs(from: origin), try relativeMotion(from: origin, dx: dx, dy: dy))
    }

    func motionPlan() -> GameMotionPlan { GameMotionPlan(dx: dx, dy: dy, milliseconds: milliseconds) }

    private var flags: CGEventFlags { keys.contains("shift") ? .maskShift : [] }

    func holdPairs(from origin: CGPoint) throws -> [(CGEvent, CGEvent)] {
        let failure = Failure("Game events unavailable.")
        var pairs: [(CGEvent, CGEvent)] = []
        let flags = self.flags
        for name in keys {
            guard let code = Self.codes[name],
                  let down = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: true),
                  let up = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: false) else { throw failure }
            down.flags = flags
            up.flags = name == "shift" ? [] : flags
            if name == "shift" { down.type = .flagsChanged; up.type = .flagsChanged }
            pairs.append((down, up))
        }
        if let button {
            guard let down = CGEvent(mouseEventSource: nil, mouseType: button == .left ? .leftMouseDown : .rightMouseDown,
                                     mouseCursorPosition: origin, mouseButton: button),
                  let up = CGEvent(mouseEventSource: nil, mouseType: button == .left ? .leftMouseUp : .rightMouseUp,
                                   mouseCursorPosition: origin, mouseButton: button) else { throw failure }
            down.flags = flags; up.flags = flags
            pairs.append((down, up))
        }
        return pairs
    }

    /// Construct only; the caller owns the validated origin, deadline and posting.
    func relativeMotion(from origin: CGPoint, dx: Int, dy: Int) throws -> CGEvent? {
        guard dx != 0 || dy != 0 else { return nil }
        let type: CGEventType = button == nil ? .mouseMoved : button == .left ? .leftMouseDragged : .rightMouseDragged
        let end = CGPoint(x: origin.x + CGFloat(dx), y: origin.y + CGFloat(dy))
        guard let move = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: end, mouseButton: button ?? .left) else { throw Failure("Game events unavailable.") }
        move.flags = flags
        move.setIntegerValueField(.mouseEventDeltaX, value: Int64(dx))
        move.setIntegerValueField(.mouseEventDeltaY, value: Int64(dy))
        return move
    }
}
#endif

/// A candidate owns the exact pin obtained before confirmation. Labels are for
/// display only; neither labels nor the picker's PID establish window identity.
protocol GameCandidateProbe {
    associatedtype Window
    func acquire(pickerOwnerPID: pid_t?) throws -> (Window, String, String)
    func validate(_ window: Window) throws
}

final class GameInputCandidate<Probe: GameCandidateProbe> {
    let appLabel: String
    let windowLabel: String
    private let probe: Probe
    private let window: Probe.Window

    private init(probe: Probe, window: Probe.Window, appLabel: String, windowLabel: String) {
        self.probe = probe; self.window = window
        self.appLabel = appLabel; self.windowLabel = windowLabel
    }

    static func acquire(using probe: Probe, pickerOwnerPID: pid_t? = nil) throws -> GameInputCandidate {
        let (window, appLabel, windowLabel) = try probe.acquire(pickerOwnerPID: pickerOwnerPID)
        try probe.validate(window)
        return GameInputCandidate(probe: probe, window: window, appLabel: appLabel, windowLabel: windowLabel)
    }

    /// Call after confirmation. Failure never replaces or reacquires the pin.
    func validatedWindow() throws -> Probe.Window {
        try probe.validate(window)
        return window
    }
}

/// Both operations must run on Actions.queue, not the main queue. The caller
/// must arrange confirmation and retain the candidate across it.
#if !GAME_CANDIDATE_OFFLINE
struct LiveGameCandidateProbe: GameCandidateProbe {
    func acquire(pickerOwnerPID: pid_t?) throws -> (GameWindow, String, String) {
        dispatchPrecondition(condition: .onQueue(Actions.queue))
        guard let pid = Actions.frontmost(), pickerOwnerPID == nil || pickerOwnerPID == pid,
              let target = NSRunningApplication(processIdentifier: pid) else { throw GameWindow.lost }
        let window = try GameWindow(target)
        var title: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(window.window, kAXTitleAttribute as CFString, &title)
        return (window, target.localizedName ?? "Application", status == .success ? (title as? String ?? "Window") : "Window")
    }

    func validate(_ window: GameWindow) throws {
        dispatchPrecondition(condition: .onQueue(Actions.queue))
        guard Actions.frontmost() == window.pid,
              window.app.child(kAXFocusedUIElementAttribute) != nil else { throw GameWindow.lost }
        try window.validate([])
    }
}

/// Pin the focused AX window and the matching frontmost CG window number.
/// PID and geometry matching cannot prove that these represent the same window.
struct GameWindow {
    static let lost = Failure("The original game window must be in front, unobstructed and not accepting text.")
    private let target: NSRunningApplication
    let pid: pid_t, app: AXUIElement, window: AXUIElement, frame: CGRect, number: CGWindowID

    init(_ target: NSRunningApplication) throws {
        self.target = target
        pid = target.processIdentifier
        app = AXUIElement.app(pid)
        guard !target.isTerminated, Actions.frontmost() == pid, let focused = app.child(kAXFocusedWindowAttribute),
              focused.pid == pid, let bounds = focused.frame, !bounds.isEmpty else { throw Self.lost }
        window = focused; frame = bounds
        number = try Self.frontWindow(pid, bounds, [])
        AXUIElementSetMessagingTimeout(app, 0.025)
        AXUIElementSetMessagingTimeout(window, 0.025)
    }

    private static func frontWindow(_ pid: pid_t, _ frame: CGRect, _ points: [CGPoint]) throws -> CGWindowID {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        for row in windows {
            guard let raw = row[kCGWindowBounds as String] as? NSDictionary, let bounds = CGRect(dictionaryRepresentation: raw) else { throw lost }
            guard row[kCGWindowLayer as String] as? Int == 0 else {
                if points.contains(where: bounds.contains) { throw lost }
                continue
            }
            guard bounds == frame, row[kCGWindowOwnerPID as String] as? pid_t == pid,
                  let id = row[kCGWindowNumber as String] as? CGWindowID else { throw lost }
            return id
        }
        throw lost
    }

    func stillFront(_ points: [CGPoint]) -> Bool {
        !target.isTerminated && target.isActive && (try? Self.frontWindow(pid, frame, points)) == number
    }

    func validate(_ points: [CGPoint]) throws {
        guard !IsSecureEventInputEnabled(), points.allSatisfy(frame.contains),
              app.child(kAXFocusedWindowAttribute) == window, window.frame == frame,
              stillFront(points) else { throw Self.lost }
        if let focus = app.child(kAXFocusedUIElementAttribute) {
            AXUIElementSetMessagingTimeout(focus, 0.025)
            guard !focus.isSecure, !focus.role.isEmpty, !Screen.editable.contains(focus.role),
                  focus == window || focus.child(kAXWindowAttribute) == window else { throw Self.lost }
        }
    }
}

/// Independent of AX and the main queue: a stalled foreground check must not
/// extend a hold. Only events actually posted acquire a matching release.
final class GameHold: @unchecked Sendable {
    private let lock = NSLock()
    private var releases: [CGEvent] = []
    private var finished = false
    private var lost = false
    var interrupted: Bool { lock.lock(); defer { lock.unlock() }; return lost }
    private let send: (CGEvent) -> Void
    init(send: @escaping (CGEvent) -> Void) { self.send = send }

    func post(_ event: CGEvent, up: CGEvent? = nil) throws {
        lock.lock(); defer { lock.unlock() }
        guard !finished else { throw GameWindow.lost }
        send(event)
        if let up { releases.append(up) }
        if event.type == .leftMouseDragged || event.type == .rightMouseDragged { releases.last?.location = event.location }
    }

    func finish(interrupted: Bool = false) {
        lock.lock(); defer { lock.unlock() }
        guard !finished else { return }
        lost = interrupted
        finished = true
        while let event = releases.popLast() { send(event) }
    }
}
#endif
