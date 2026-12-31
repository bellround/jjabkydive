import AppKit
import Carbon.HIToolbox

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
        dx = try integer("dx", 0, -1000...1000)
        dy = try integer("dy", 0, -1000...1000)
        milliseconds = try integer("duration_ms", 100, 1...2000)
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
        let failure = Failure("Game events unavailable.")
        var pairs: [(CGEvent, CGEvent)] = []
        let flags: CGEventFlags = keys.contains("shift") ? .maskShift : []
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
        if dx == 0 && dy == 0 { return (pairs, nil) }
        let type: CGEventType = button == nil ? .mouseMoved : button == .left ? .leftMouseDragged : .rightMouseDragged
        let end = CGPoint(x: origin.x + CGFloat(dx), y: origin.y + CGFloat(dy))
        guard let move = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: end, mouseButton: button ?? .left) else { throw failure }
        move.flags = flags
        move.setIntegerValueField(.mouseEventDeltaX, value: Int64(dx))
        move.setIntegerValueField(.mouseEventDeltaY, value: Int64(dy))
        return (pairs, move)
    }
}

/// Pin both AX identity and the on-screen window number. A matching process or
/// a replacement window with identical geometry is not enough.
struct GameWindow {
    static let lost = Failure("The original game window must be in front, unobstructed and not accepting text.")
    let pid: pid_t, app: AXUIElement, window: AXUIElement, frame: CGRect, number: CGWindowID

    init(_ target: NSRunningApplication) throws {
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
        (try? Self.frontWindow(pid, frame, points)) == number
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
