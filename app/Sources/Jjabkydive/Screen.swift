import AppKit
import ApplicationServices
import Carbon.HIToolbox
import ScreenCaptureKit

struct Failure: Error { let text: String; init(_ text: String) { self.text = text } }

/// Groundwork only. The caller must independently establish that this exact CG
/// window is the AX window in the immutable scope. PID, title and frame are not
/// such proof. Never construct this from a best-effort AX-to-CG match.
struct BoundedShotScope<Element: Equatable>: Equatable {
    let windowID: CGWindowID
    let pid: pid_t
    let window, root, focus: Element
    let task, revision, generation, targetEpoch: Int
    let frame: CGRect
}

struct BoundedShotCandidate: Equatable {
    let id: CGWindowID
    let pid: pid_t
    let frame: CGRect
}

enum BoundedShot {
    static let unavailable = Failure("Bounded screenshot identity is unavailable or changed.")

    /// Select only by independently established ID. Other fields are checks,
    /// never identity evidence. Duplicate IDs and invalid geometry fail closed.
    static func select<Element>(_ scope: BoundedShotScope<Element>, candidates: [BoundedShotCandidate],
                                current: BoundedShotScope<Element>?, safe: Bool) throws -> Int {
        let f = scope.frame
        guard safe, current == scope, scope.windowID != 0, scope.pid > 0,
              [f.minX, f.minY, f.width, f.height].allSatisfy({ $0.isFinite }),
              f.width >= 1, f.height >= 1 else { throw unavailable }
        let matches = candidates.indices.filter { candidates[$0].id == scope.windowID }
        guard matches.count == 1, let index = matches.first,
              candidates[index].pid == scope.pid, candidates[index].frame == f else { throw unavailable }
        return index
    }

    /// Whole-window only: sourceRect is ignored for desktop-independent windows.
    /// Caller must revalidate scope and safety after capture and at publication;
    /// this helper does not provide those fences or establish correspondence.
    static func filter<Element>(_ scope: BoundedShotScope<Element>, windows: [SCWindow],
                                current: BoundedShotScope<Element>?, safe: Bool) throws -> (SCContentFilter, SCStreamConfiguration) {
        let candidates = windows.map { BoundedShotCandidate(id: $0.windowID, pid: $0.owningApplication?.processID ?? 0, frame: $0.frame) }
        let index = try select(scope, candidates: candidates, current: current, safe: safe)
        let filter = SCContentFilter(desktopIndependentWindow: windows[index])
        let config = SCStreamConfiguration()
        config.includeChildWindows = false
        config.showsCursor = false
        config.colorSpaceName = CGColorSpace.sRGB
        let scale = CGFloat(filter.pointPixelScale)
        guard scale.isFinite, scale > 0 else { throw unavailable }
        let width = (scope.frame.width * scale).rounded(), height = (scope.frame.height * scale).rounded()
        guard width >= 1, height >= 1, width <= 8192, height <= 8192 else { throw unavailable }
        config.width = Int(width); config.height = Int(height)
        return (filter, config)
    }
}

/// Converts pixels of a scaled screenshot to global screen points (top-left origin).
struct ShotMap: Equatable {
    let window: CGRect  // window frame when the picture was taken
    let region: CGRect  // part of the screen in the picture
    let scale: CGFloat  // picture pixels per screen point

    init(window: CGRect, display: CGRect, backing: CGFloat, longest: CGFloat = 1280, crop: (region: CGRect, scale: CGFloat)? = nil) {
        self.window = window
        let visible = window.intersection(display)
        region = crop.map { visible.intersection($0.region) } ?? visible
        scale = min(backing, crop?.scale ?? longest / max(visible.width, visible.height, 1))
    }

    /// Part of this picture, given in its pixels. Small parts are shown a little larger.
    func crop(_ part: CGRect) throws -> (region: CGRect, scale: CGFloat) {
        let inside = part.intersection(CGRect(origin: .zero, size: pixels))
        guard !inside.isNull, inside.width >= 20, inside.height >= 20 else { throw Failure("That region is empty or too small.") }
        let area = CGRect(x: region.minX + inside.minX / scale, y: region.minY + inside.minY / scale,
                          width: inside.width / scale, height: inside.height / scale)
        return (area, max(scale, 640 / max(area.width, area.height)))
    }

    var pixels: CGSize { CGSize(width: (region.width * scale).rounded(), height: (region.height * scale).rounded()) }

    func point(x: CGFloat, y: CGFloat) -> CGPoint? {
        guard x >= 0, y >= 0, x < pixels.width, y < pixels.height else { return nil }
        return CGPoint(x: region.minX + x / scale, y: region.minY + y / scale)
    }
}

/// What Claude may still refer to. Reading adds to it; acting, changing target or the user stepping in drops it all.
/// Numbers are never reused. Elements that a reading after an action finds unchanged get their old number back.
struct Versions<Element: Hashable> {
    private var elements: [Int: Element] = [:], shots: [Int: ShotMap] = [:]
    private var known: [(id: Int, element: Element)] = []  // the last whole reading, in order
    private var ambiguous: Set<Int> = []  // ids whose name was not the only one of its kind in some reading
    private var confirmable: Set<Element> = []
    private var lastElement = 0, lastShot = 0
    private var complete = true
    static var stale: Failure { Failure("That is out of date. Call look again and use the new ids.") }

    /// Returns one id per element. `whole` is false for a part of the window; its elements keep the ids of the whole reading before it.
    /// `name` is what Claude tells elements apart by.
    mutating func add(_ now: [Element], whole: Bool = true, complete: Bool = true,
                      exposed: Set<Int>? = nil, eligible: Set<Int>? = nil, name: (Element) -> String) -> [Int] {
        let places = Dictionary(known.enumerated().map { ($1.element, $0) }, uniquingKeysWith: { first, _ in first })
        let previouslyComplete = self.complete
        // A reused list row can keep its button while the text next to it becomes another item, so the surroundings must match too:
        // 3 lines each way, and for a name that repeats ("Delete" in every row) everything up to the same name in the rows around it.
        // ponytail: rows that differ only in the values of their fields look the same; add values to Node if that ever matters
        var before = [Int?](repeating: nil, count: now.count), after = before, lastSeen: [String: Int] = [:]
        for (i, element) in now.enumerated() {
            if let last = lastSeen.updateValue(i, forKey: name(element)) { (before[i], after[last]) = (i - last, i - last) }
        }
        func unchanged(_ i: Int, _ place: Int) -> Bool {
            let back = max(3, before[i] ?? after[i] ?? 0), ahead = max(3, after[i] ?? before[i] ?? 0)
            // An acquisition cut does not establish the neighbors on its far side.
            guard (complete || i + ahead < now.count), (previouslyComplete || place + ahead < known.count) else { return false }
            return (-back...ahead).allSatisfy { d in
                let old = known.indices.contains(place + d) ? known[place + d].element : nil
                return old == (now.indices.contains(i + d) ? now[i + d] : nil)
            }
        }
        let ids = now.indices.map { i -> Int in
            if let place = places[now[i]], !whole || unchanged(i, place) { return known[place].id }
            lastElement += 1
            return lastElement
        }
        for i in now.indices where exposed?.contains(i) ?? true { elements[ids[i]] = now[i] }
        if whole {
            self.complete = complete
            known = zip(ids, now).map { ($0, $1) }
            confirmable = Set(now.indices.compactMap { (eligible?.contains($0) ?? true) ? now[$0] : nil })
            for (i, id) in ids.enumerated() where !complete || before[i] != nil || after[i] != nil { ambiguous.insert(id) }
        }
        return ids
    }

    /// Whether the last whole reading still has this element in the same place among its neighbours.
    /// One whose name is and was the only one of its kind needs no neighbours to be told apart, such as a play button beside a clock.
    func isInPlace(_ id: String, name: (Element) -> String) -> Bool {
        guard complete, let number = Int(id), let element = elements[number], confirmable.contains(element) else { return false }
        if known.contains(where: { $0.id == number }) { return true }
        return !ambiguous.contains(number) && known.contains { $0.element == element } && known.filter { name($0.element) == name(element) }.count == 1
    }

    mutating func add(_ map: ShotMap) -> Int {
        lastShot += 1
        shots[lastShot] = map
        return lastShot
    }

    /// After an action nothing is usable until the next reading confirms it.
    mutating func invalidate() {
        elements.removeAll()
        shots.removeAll()
    }

    /// Also gives every element a new number at the next reading.
    mutating func forget() {
        invalidate()
        known = []
        ambiguous = []
        confirmable = []
        complete = true
    }

    /// An IPC result may leave this process before the resume commits. Never
    /// recycle its staged numbers, even if its cache is later discarded.
    mutating func reserveNumbers(from staged: Self) {
        lastElement = max(lastElement, staged.lastElement)
    }

    func element(_ id: String) throws -> Element {
        guard let number = Int(id) else { throw Failure("Element ids are numbers such as 127.") }
        guard let element = elements[number] else { throw Self.stale }
        return element
    }

    func shot(_ version: Int) throws -> ShotMap {
        guard let map = shots[version] else { throw Self.stale }
        return map
    }
}

// MARK: - Accessibility

struct Node: Hashable {
    let element: AXUIElement, role: String, label: String
    private let labelKnown: Bool

    init(element: AXUIElement, role: String, label: String, labelKnown: Bool = true) {
        self.element = element
        self.role = role
        self.label = label
        self.labelKnown = labelKnown
    }
}

struct TranscriptIdentity {
    let window: String
    let rows: [String: String]
    let scope: String
    let scopeRows: [String]
    let hiddenRows: [String]
    var ipc: [String: Any] { ["window": window, "rows": rows, "scope": scope, "scopeRows": scopeRows, "hiddenRows": hiddenRows] }
}

struct TranscriptAXNode<Element> {
    let parent, window: Element?
    let children: [Element]
    let complete: Bool
    let role, subrole: String

    // AXApplicationLog is the AXWebConstants subrole for the ARIA log role.
    static func isLog(role: String, subrole: String) -> Bool { role == "AXLog" || subrole == "AXApplicationLog" }
}

struct TranscriptScope<Element: Hashable> {
    let window, container: Element
    let reachable, descendants: Set<Element>

    private init(window: Element, container: Element, reachable: Set<Element>, descendants: Set<Element>) {
        self.window = window
        self.container = container
        self.reachable = reachable
        self.descendants = descendants
    }

    /// Require a complete, unambiguous tree rooted at the actual AX window.
    /// AXChildren places a node in the walk; its own AXParent must agree.
    static func prove(window: Element, nodes: [Element: TranscriptAXNode<Element>]) -> Self? {
        guard nodes[window]?.role == kAXWindowRole else { return nil }
        var candidate: Element?
        for (element, node) in nodes where TranscriptAXNode<Element>.isLog(role: node.role, subrole: node.subrole) {
            guard candidate == nil, element != window else { return nil }
            candidate = element
        }
        guard let container = candidate else { return nil }
        var pending: [(element: Element, parent: Element?, inLog: Bool)] = [(window, nil, false)]
        var seen: Set<Element> = [], descendants: Set<Element> = []
        while let (element, parent, inLog) = pending.popLast() {
            guard seen.insert(element).inserted, let node = nodes[element], node.complete,
                  parent == nil || (node.parent == parent && node.role != kAXWindowRole),
                  node.window.map({ $0 == window }) ?? true else { return nil }
            if inLog { descendants.insert(element) }
            for child in node.children { pending.append((child, element, inLog || element == container)) }
        }
        guard seen.contains(container), seen.count == nodes.count else { return nil }
        return Self(window: window, container: container, reachable: seen, descendants: descendants)
    }
}

/// On Actions.queue. AX equality (not the display row's text or action ID)
/// identifies the element. Retain at most `nodeLimit` AX node tokens per scope;
/// if full, omit metadata rather than evicting and reassigning old identities.
struct TranscriptTokens<Element: Hashable> {
    private let nodeLimit: Int
    private var task: Int?
    private var scope: (window: Element, root: Element, token: String)?
    private var log: (element: Element, token: String)?
    private var tokens: [Element: String] = [:]

    init(nodeLimit: Int = 5000) { self.nodeLimit = nodeLimit }

    mutating func reset() { self = Self(nodeLimit: nodeLimit) }

    mutating func observe(task: Int?, window: Element?, root: Element) {
        if let task, self.task != task {
            reset()
            self.task = task
        }
        guard let window, window != scope?.window || root != scope?.root else { return }
        tokens.removeAll()
        log = nil
        scope = (window, root, "w-" + UUID().uuidString)
    }

    mutating func identity(window: Element, root: Element, transcript: TranscriptScope<Element>?,
                           rows: [(id: Int?, element: Element)]) -> TranscriptIdentity? {
        guard let scope, scope.window == window, scope.root == root, root == window,
              let transcript, transcript.window == window, !rows.isEmpty,
              rows.count <= transcript.reachable.count, transcript.reachable.count <= nodeLimit else { return nil }
        var displayed: [Element: Int] = [:], ids: Set<Int> = []
        var scopeRows: [String] = []
        for row in rows {
            guard let id = row.id, ids.insert(id).inserted, transcript.reachable.contains(row.element),
                  displayed.updateValue(id, forKey: row.element) == nil else { return nil }
            if transcript.descendants.contains(row.element) { scopeRows.append(String(id)) }
        }
        let missing = transcript.reachable.filter { tokens[$0] == nil }
        guard missing.count <= nodeLimit - tokens.count else { return nil }
        let logToken = log.flatMap { $0.element == transcript.container ? $0.token : nil } ?? "s-" + UUID().uuidString
        log = (transcript.container, logToken)
        var mapped: [String: String] = [:]
        var hidden: [String] = []
        for element in transcript.reachable {
            let token = tokens[element] ?? "r-" + UUID().uuidString
            tokens[element] = token
            if let id = displayed[element] { mapped[String(id)] = token }
            else { hidden.append(token) }
        }
        return TranscriptIdentity(window: scope.token, rows: mapped, scope: logToken, scopeRows: scopeRows, hiddenRows: hidden.sorted())
    }
}

struct CaptureInfo {
    let id = UUID().uuidString
    let cutReasons: [String]
    let transcriptIdentity: TranscriptIdentity?

    init(cutReasons: [String], transcriptIdentity: TranscriptIdentity? = nil) {
        self.cutReasons = cutReasons
        self.transcriptIdentity = cutReasons.isEmpty ? transcriptIdentity : nil
    }

    var ipc: [String: Any] {
        var result: [String: Any] = ["id": id, "acquisitionComplete": cutReasons.isEmpty, "cutReasons": cutReasons]
        result["transcriptIdentity"] = transcriptIdentity?.ipc
        return result
    }
}

struct ScreenRead {
    let text: String
    let capture: CaptureInfo?
    let originalScope: OriginalAXScope?

    init(text: String, capture: CaptureInfo?, originalScope: OriginalAXScope? = nil) {
        self.text = text
        self.capture = capture
        self.originalScope = originalScope
    }
}

/// Separate from an expiring pagination lease. Only the initial read can
/// mint this; a later look cannot replace the app instance, window or root.
struct OriginalAXScope {
    let owner: NSRunningApplication
    let task, generation, targetEpoch: Int
    let span: StrictSpan<AXUIElement>

    fileprivate init(owner: NSRunningApplication, task: Int, generation: Int, targetEpoch: Int, span: StrictSpan<AXUIElement>) {
        self.owner = owner
        self.task = task
        self.generation = generation
        self.targetEpoch = targetEpoch
        self.span = span
    }
}

struct SnapshotIdentity<Element: Equatable>: Equatable {
    let pid: pid_t
    let window, root: Element
    let focus: Element?
    let scope: Int
    let pinnedRole: String?
}

/// Frozen identities can also be checked at IPC delivery on the main thread.
/// Never hold this lock across an AX request.
final class SnapshotSlot<Element: Equatable> {
    private struct Lease {
        let id: String
        let task, revision: Int
        let identity: SnapshotIdentity<Element>
        let validate: (() -> Bool)?
    }
    private let lock = NSLock()
    private var generation = 0
    private var latest: Lease?

    @discardableResult func expire() -> Int {
        lock.lock(); defer { lock.unlock() }
        generation += 1
        latest = nil
        return generation
    }

    func isCurrent(_ generation: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return self.generation == generation
    }

    @discardableResult
    func publish(_ id: String, task: Int, revision: Int, identity: SnapshotIdentity<Element>, generation: Int,
                 validate: (() -> Bool)? = nil) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard self.generation == generation else { return false }
        latest = Lease(id: id, task: task, revision: revision, identity: identity, validate: validate)
        return true
    }

    func check(_ id: String, task: Int, revision: Int, current: (SnapshotIdentity<Element>) -> Bool) -> Bool {
        check(id, task: task, revision: revision) { identity, _ in current(identity) }
    }

    func check(_ id: String, task: Int, revision: Int,
               current: (SnapshotIdentity<Element>, (() -> Bool)?) -> Bool) -> Bool {
        lock.lock()
        let candidate = latest, stamp = generation
        lock.unlock()
        guard let candidate, candidate.id == id, candidate.task == task, candidate.revision == revision else { return false }
        let matched = current(candidate.identity, candidate.validate)
        lock.lock(); defer { lock.unlock() }
        guard generation == stamp, latest?.id == id else { return false }
        if !matched { latest = nil }
        return matched
    }
}

enum CapturePriority: Int { case focus, modal, error, ordinary }

struct CaptureBudget {
    var reasons: Set<String> = []
    var visits = 0
    var remainingEdges = 16_000
    let visitLimit: Int
    let deadline: UInt64

    init(visits: Int = 5000, milliseconds: UInt64 = 3500, now: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        visitLimit = visits
        deadline = now + milliseconds * 1_000_000
    }

    mutating func timeLeft(_ now: UInt64 = DispatchTime.now().uptimeNanoseconds) -> Bool {
        guard now < deadline else { reasons.insert("timeBudget"); return false }
        return true
    }

    mutating func visit(_ now: UInt64 = DispatchTime.now().uptimeNanoseconds) -> Bool {
        guard timeLeft(now) else { return false }
        guard visits < visitLimit else { reasons.insert("visitBudget"); return false }
        visits += 1
        return true
    }

    /// Never hand the masker a prefix that may be missing its closing delimiter.
    mutating func field(_ string: String, maxBytes: Int) -> String? {
        // Reject giant graphemes before Swift has to segment them. The escaping
        // below never shrinks the UTF-8 representation.
        guard string.utf8.prefix(maxBytes + 1).count <= maxBytes else {
            reasons.insert("fieldLimit")
            return nil
        }
        var text = "", size = 0
        for char in string {
            let next: String
            switch char {
            case "\n", "\r", "\r\n": next = "⏎"
            case "\"": next = "'"
            default: next = String(char)
            }
            let bytes = next.utf8.count
            guard bytes <= maxBytes - size else {
                reasons.insert("fieldLimit")
                return nil
            }
            text += next
            size += bytes
        }
        return text
    }

    mutating func windowHeader(app: String, title: String) -> String {
        let appName = field(app, maxBytes: 200) ?? "[omitted]"
        let windowTitle = field(title, maxBytes: 200) ?? "[omitted]"
        return "app: \(appName)\nwindow: \(windowTitle)\n"
    }

    mutating func quotedField(_ value: String, maxBytes: Int, key: String = "") -> String? {
        field(value, maxBytes: maxBytes).map { " \(key)\"\($0)\"" }
    }

    /// Child text is a single fallback name. Never publish just the siblings
    /// that fit: a later child could contain the rest of a sensitive value.
    mutating func fallbackName(_ parts: [String], maxBytes: Int = 8192) -> String? {
        var remaining = maxBytes, kept: [String] = []
        for part in parts where !part.isEmpty {
            let separator = kept.isEmpty ? 0 : 1
            let size = part.utf8.prefix(max(1, remaining - separator + 1)).count + separator
            guard size <= remaining else { reasons.insert("fieldLimit"); return nil }
            kept.append(part)
            remaining -= size
        }
        return kept.joined(separator: " ")
    }

    /// Keep whole rows/fields. ID cost is reserved before committing the visible IDs.
    mutating func included(_ rows: [(priority: CapturePriority, bytes: Int)], available: Int) -> [Int] {
        var left = available, selected: [Int] = []
        for priority in [CapturePriority.focus, .modal, .error, .ordinary] {
            for (i, row) in rows.enumerated() where row.priority == priority {
                guard row.bytes <= left else { reasons.insert("byteBudget"); continue }
                selected.append(i)
                left -= row.bytes
            }
        }
        return selected
    }
}

/// Small breadth-first probe of both ends of wide branches before the full walk.
/// The probe's ceiling never substitutes for the full walk's omission accounting.
func probeCapture<Element: Hashable>(_ seeds: [(Element, CapturePriority)],
                                    shouldContinue: () -> Bool,
                                    inspect: (Element, CapturePriority) -> ([Element], CapturePriority)?) {
    var queue = seeds, cursor = 0, seen: Set<Element> = []
    while cursor < queue.count, cursor < 240, shouldContinue() {
        let (element, inherited) = queue[cursor]; cursor += 1
        guard seen.insert(element).inserted, let (children, kind) = inspect(element, inherited) else { continue }
        let room = max(0, 480 - queue.count)
        let front = min(16, room, children.count), back = min(8, room - front, children.count - front)
        for child in children.suffix(back) + children.prefix(front) { queue.append((child, kind)) }
    }
}

extension AXUIElement {
    static func app(_ pid: pid_t) -> AXUIElement {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 2)
        return app
    }

    func get<T>(_ name: String) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(self, name as CFString, &value) == .success else { return nil }
        return value as? T
    }

    func child(_ name: String) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(self, name as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    var pid: pid_t? {
        var pid: pid_t = 0
        return AXUIElementGetPid(self, &pid) == .success ? pid : nil
    }

    var role: String { self.get(kAXRoleAttribute) ?? "" }
    var isSecure: Bool { self.get(kAXSubroleAttribute) == kAXSecureTextFieldSubrole }

    var frame: CGRect? {
        var values: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(
            self, [kAXPositionAttribute, kAXSizeAttribute] as CFArray, [], &values) == .success,
            let list = values as? [AnyObject], list.count == 2 else { return nil }
        return Self.rect(list[0], list[1])
    }

    static func rect(_ position: AnyObject, _ size: AnyObject) -> CGRect? {
        guard CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero, extent = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &origin),
              AXValueGetValue(size as! AXValue, .cgSize, &extent) else { return nil }
        return CGRect(origin: origin, size: extent)
    }

    /// The name a person would use. Falls back to the text inside, as web buttons often have no title.
    var label: String {
        let role = self.role
        if role == kAXStaticTextRole, let text: String = get(kAXValueAttribute), !text.isEmpty { return text }
        for name in [kAXTitleAttribute, kAXDescriptionAttribute, "AXPlaceholderValue", kAXHelpAttribute] {
            if let text: String = get(name), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return text }
        }
        var budget = CaptureBudget()
        return Screen.named.contains(role) ? innerText(depth: 4, budget: &budget) ?? "" : ""
    }

    private func innerText(depth: Int, budget: inout CaptureBudget) -> String? {
        guard budget.visit() else { return nil }
        var count: CFIndex = 0
        switch AXUIElementGetAttributeValueCount(self, kAXChildrenAttribute as CFString, &count) {
        case .noValue, .attributeUnsupported: return ""
        case .success: break
        default: return nil
        }
        guard count > 0 else { return "" }
        guard depth > 0, count <= 12 else { return nil }
        var raw: CFArray?
        guard AXUIElementCopyAttributeValues(self, kAXChildrenAttribute as CFString, 0, count, &raw) == .success,
              let children = raw as? [AXUIElement], children.count == count else { return nil }
        var parts: [String] = []
        for child in children {
            guard budget.timeLeft(), !child.isSecure else { return nil }
            let text: String?
            switch child.role {
            case kAXStaticTextRole: text = child.get(kAXValueAttribute)
            case kAXImageRole: text = child.get(kAXDescriptionAttribute)
            default: text = child.innerText(depth: depth - 1, budget: &budget)
            }
            guard let text, text.utf8.prefix(8193).count <= 8192 else { return nil }
            parts.append(text)
        }
        return budget.fallbackName(parts)
    }
}

/// Reads the target app. Use only from `Actions.queue`.
final class Screen {
    static let named: Set<String> = ["AXButton", "AXLink", "AXMenuItem", "AXMenuButton", "AXCheckBox", "AXRadioButton",
                                     "AXPopUpButton", "AXCell", "AXRow", "AXTab", "AXMenuBarItem", "AXDisclosureTriangle"]
    static let editable: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]
    static let other: Set<String> = ["AXSlider", "AXIncrementor", "AXHeading", "AXImage", "AXStaticText", "AXSwitch"]
    private static let chromium = ["com.google.Chrome", "com.microsoft.edgemac", "com.brave.Browser", "company.thebrowser",
                                   "org.chromium", "com.vivaldi", "com.operasoftware", "com.naver.Whale", "aside"]

    let snapshots = SnapshotSlot<AXUIElement>()
    let captureAuthority = CaptureAuthority()
    var target: NSRunningApplication? {
        didSet {
            captureAuthority.invalidate()
            scopeGeneration += 1
            snapshots.expire()
            if target != oldValue { transcriptTokens.reset() }
        }
    }
    private(set) var scopeGeneration = 0
    private var initialObservationUsed = false
    private(set) var focusOnly = false
    private var pin: (pid: pid_t, window: AXUIElement, root: AXUIElement, role: String)?
    private(set) var targetPath: String?
    private(set) var targetFrame: CGRect?
    static let restricted = Failure("Only the original focused control is available. Start a new task to change scope.")

    /// Called once, before any initial observation. A failed pin stays restricted.
    func beginScope(focusOnly: Bool) throws {
        captureAuthority.invalidate()
        forget()
        transcriptTokens.reset()
        scopeGeneration += 1
        initialObservationUsed = false
        self.focusOnly = focusOnly
        pin = nil
        targetPath = nil
        targetFrame = nil
        lastText = ""
        lastCrop = nil
        view = nil
        guard focusOnly else { return }
        guard let target, !target.isTerminated, Actions.frontmost() == target.processIdentifier else { throw Self.restricted }
        let pid = try requireTarget().processIdentifier, app = AXUIElement.app(pid)
        guard let window = app.child(kAXFocusedWindowAttribute), window.pid == pid,
              let root = app.child(kAXFocusedUIElementAttribute), root.pid == pid,
              root != window, root.child(kAXWindowAttribute) == window, !root.isSecure else { throw Self.restricted }
        let role = root.role
        guard Self.named.contains(role) || Self.editable.contains(role) || Self.other.contains(role)
                || ["AXGroup", "AXList", "AXTable", "AXOutline", "AXScrollArea"].contains(role) else { throw Self.restricted }
        pin = (pid, window, root, role)
        do { _ = try requirePin() } catch { pin = nil; throw error }
        targetPath = "Focus / \(role)"
    }

    @discardableResult
    func requirePin(_ element: AXUIElement? = nil) throws -> AXUIElement {
        guard let pin, try requireTarget().processIdentifier == pin.pid, Actions.frontmost() == pin.pid else { throw Self.restricted }
        let app = AXUIElement.app(pin.pid)
        guard app.child(kAXFocusedWindowAttribute) == pin.window,
              pin.root.child(kAXWindowAttribute) == pin.window, pin.root.role == pin.role, !pin.root.isSecure,
              let frame = pin.root.frame, !frame.isEmpty, let bounds = pin.window.frame, bounds.contains(frame), frame != bounds,
              let focus = app.child(kAXFocusedUIElementAttribute), containsPinned(focus),
              element.map({ containsPinned($0) }) ?? true else { throw Self.restricted }
        targetFrame = frame
        return pin.root
    }

    private func containsPinned(_ element: AXUIElement, shouldContinue: () -> Bool = { true }) -> Bool {
        guard let pin else { return false }
        var next: AXUIElement? = element
        for _ in 0..<80 {
            guard shouldContinue(), let current = next, current.pid == pin.pid, !current.isSecure else { return false }
            if current == pin.root { return true }
            guard current != pin.window else { return false }
            next = current.child(kAXParentAttribute)
        }
        return false
    }
    private(set) var versions = Versions<Node>()
    private var transcriptTokens = TranscriptTokens<AXUIElement>()
    private var versionRoot: AXUIElement?
    private(set) var lastText = ""  // the last whole reading; ids of unchanged elements stay, so equal text means an equal screen
    private var lastCrop: (region: CGRect, scale: CGFloat)?  // what `then: screenshot` shows again
    private var view: ShotMap?  // where a game is played
    private var pictures: [Int: CGImage] = [:]  // what Claude saw, by screenshot version
    private var awake: Set<pid_t> = [], web: Set<pid_t> = []  // apps whose content is a web page

    func invalidate() {
        snapshots.expire()
        versions.invalidate()
        pictures.removeAll()
    }

    /// For when something else than our own action may have changed the screen.
    @discardableResult func forget() -> Int {
        let generation = snapshots.expire()
        versions.forget()
        versionRoot = nil
        pictures.removeAll()
        return generation
    }

    func requireTarget() throws -> NSRunningApplication {
        guard AXIsProcessTrusted() else {
            throw Failure("Accessibility permission is missing. Tell the user: 시스템 설정 > 개인정보 보호 및 보안 > 손쉬운 사용에서 \(Main.appName)를 켜줘.")
        }
        guard let target, !target.isTerminated else { throw Failure("The target app is not running.") }
        return target
    }

    func window() throws -> AXUIElement {
        guard !focusOnly else { throw Self.restricted }
        let app = AXUIElement.app(try requireTarget().processIdentifier)
        if let window = app.child(kAXFocusedWindowAttribute) ?? app.child(kAXMainWindowAttribute) { return window }
        if let window = (app.get(kAXWindowsAttribute) as [AXUIElement]?)?.first { return window }
        throw Failure("The target app has no open window.")
    }

    /// Makes the window with this frame the one everything else here works on.
    func select(windowAt frame: CGRect) throws {
        snapshots.expire()
        guard !focusOnly else { throw Self.restricted }
        let target = try requireTarget()
        func near(_ other: CGRect?) -> Bool {
            guard let other else { return false }
            return abs(other.minX - frame.minX) < 2 && abs(other.minY - frame.minY) < 2
                && abs(other.width - frame.width) < 2 && abs(other.height - frame.height) < 2
        }
        for attempt in 0..<15 {
            let isFront = DispatchQueue.main.sync { NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processIdentifier }
            if isFront, near(try? window().frame) { return }
            if attempt == 0 {
                let windows: [AXUIElement] = AXUIElement.app(target.processIdentifier).get(kAXWindowsAttribute) ?? []
                guard let match = windows.first(where: { near($0.frame) }) else { break }
                AXUIElementSetAttributeValue(match, kAXMainAttribute as CFString, kCFBooleanTrue)
                AXUIElementPerformAction(match, kAXRaiseAction as CFString)
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        throw Failure("The window the user drew on could not be brought to the front. Ask them to click it and draw again.")
    }

    /// Chromium and Electron build their accessibility tree only when asked.
    private func wake(_ target: NSRunningApplication) -> Bool {
        guard awake.insert(target.processIdentifier).inserted else { return false }
        let app = AXUIElement.app(target.processIdentifier)
        let isElectron = AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue) == .success
        let id = (target.bundleIdentifier ?? "").lowercased()
        let isChromium = Self.chromium.contains { id.contains($0.lowercased()) }
        if isChromium { AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue) }
        guard isElectron || isChromium else { return false }
        web.insert(target.processIdentifier)
        Thread.sleep(forTimeInterval: 1)
        return true
    }

    /// Validation is read-only: no main-window fallback, no new traversal, no pin mutation.
    static func matches(_ identity: SnapshotIdentity<AXUIElement>) -> Bool {
        guard AXIsProcessTrusted(), !IsSecureEventInputEnabled(),
              let target = NSRunningApplication(processIdentifier: identity.pid), !target.isTerminated else { return false }
        let app = AXUIElement.app(identity.pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        defer { AXUIElementSetMessagingTimeout(app, 2) }
        let deadline = DispatchTime.now().uptimeNanoseconds + 800_000_000
        guard app.child(kAXFocusedWindowAttribute) == identity.window,
              let currentFocus = snapshotFocus(app), currentFocus == identity.focus else { return false }
        if let role = identity.pinnedRole {
            guard Actions.frontmost() == identity.pid, identity.root.child(kAXWindowAttribute) == identity.window,
                  identity.root.role == role, !identity.root.isSecure,
                  let frame = identity.root.frame, !frame.isEmpty, let bounds = identity.window.frame,
                  frame != bounds, bounds.contains(frame), var focus = identity.focus else { return false }
            for _ in 0..<80 {
                guard DispatchTime.now().uptimeNanoseconds < deadline, focus.pid == identity.pid, !focus.isSecure else { return false }
                if focus == identity.root { return app.child(kAXFocusedWindowAttribute) == identity.window && snapshotFocus(app) == .some(identity.focus) }
                guard focus != identity.window, let parent = focus.child(kAXParentAttribute) else { return false }
                focus = parent
            }
            return false
        }
        return identity.root == identity.window && app.child(kAXFocusedWindowAttribute) == identity.window
            && snapshotFocus(app) == .some(identity.focus)
    }

    // nil outer means AX could not tell us; .some(nil) is an explicit absence.
    private static func snapshotFocus(_ app: AXUIElement) -> AXUIElement?? {
        var value: CFTypeRef?
        switch AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &value) {
        case .noValue, .attributeUnsupported: return .some(nil)
        case .success:
            guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
            return .some((value as! AXUIElement))
        default: return nil
        }
    }

    func look(within marks: [CGRect]? = nil) throws -> String { try read(within: marks).text }

    /// Walk the very same AX root recorded in the lease, never a separately selected window.
    func read(within marks: [CGRect]? = nil, task: Int? = nil, revision: Int? = nil, initialEpoch: Int? = nil) throws -> ScreenRead {
        let originalEpoch = initialObservationUsed ? nil : initialEpoch
        initialObservationUsed = true
        let generation = snapshots.expire()
        let target = try requireTarget(), pid = target.processIdentifier
        guard !focusOnly || marks == nil else { throw Self.restricted }
        if !focusOnly { _ = wake(target) }
        let app = AXUIElement.app(pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        defer { AXUIElementSetMessagingTimeout(app, 2) }
        let focusedWindow = app.child(kAXFocusedWindowAttribute)
        // A pin failure must not retain identity across an observed window switch.
        if focusOnly, let focusedWindow, focusedWindow != pin?.window { transcriptTokens.reset() }
        let root = try focusOnly ? requirePin() : (focusedWindow ?? window())
        AXUIElementSetMessagingTimeout(app, 0.2)  // pin/window lookup may restore the ordinary AX timeout
        guard root.pid == pid else { throw Self.restricted }
        transcriptTokens.observe(task: task, window: focusOnly ? pin?.window : root, root: root)
        let capturedFocus = Self.snapshotFocus(app)
        let focus = capturedFocus ?? nil
        let identity = focusedWindow.flatMap { window -> SnapshotIdentity<AXUIElement>? in
            guard task != nil, revision != nil, capturedFocus != nil, !IsSecureEventInputEnabled(),
                  window.pid == pid, focus.map({ $0.pid == pid }) ?? true,
                  focusOnly ? window == pin?.window : window == root else { return nil }
            return SnapshotIdentity(pid: pid, window: window, root: root, focus: focus, scope: scopeGeneration, pinnedRole: pin?.role)
        }
        let bounds = root.frame ?? .infinite
        var budget = CaptureBudget(), foundPage = false
        if capturedFocus == nil { budget.reasons.insert("axRead") }
        struct Entry {
            let role, subrole: String
            let frame: CGRect?
            let children: [AXUIElement]
            let childrenComplete: Bool
            let semanticsKnown, childrenSkipped: Bool
            let focused, disabled, modal: Bool
            let priority: CapturePriority
        }
        struct Row {
            let node: Node
            let line: String
            let addressable: Bool
            var priority: CapturePriority
        }
        var entries: [AXUIElement: Entry] = [:], attempted: Set<AXUIElement> = []
        var rows: [AXUIElement: Row] = [:], order: [AXUIElement] = [], priorityOrder: [AXUIElement] = []
        var reached: Set<AXUIElement> = []

        func field<T>(_ element: AXUIElement, _ name: String) -> T? {
            guard budget.timeLeft() else { return nil }
            var value: CFTypeRef?
            switch AXUIElementCopyAttributeValue(element, name as CFString, &value) {
            case .success:
                guard let result = value as? T else { budget.reasons.insert("axRead"); return nil }
                return result
            case .noValue, .attributeUnsupported: return nil
            default: budget.reasons.insert("axRead"); return nil
            }
        }

        func children(_ element: AXUIElement, attribute: String = kAXChildrenAttribute, maxCount: Int = 5000) -> (list: [AXUIElement], complete: Bool) {
            guard budget.timeLeft() else { return ([], false) }
            var count: CFIndex = 0
            switch AXUIElementGetAttributeValueCount(element, attribute as CFString, &count) {
            case .noValue, .attributeUnsupported: return ([], true)
            case .success: break
            default: budget.reasons.insert("axRead"); return ([], false)
            }
            guard count > 0 else { return ([], true) }
            guard budget.timeLeft() else { return ([], false) }
            let limit = min(count, maxCount, budget.visitLimit, budget.remainingEdges)
            budget.remainingEdges -= limit
            if limit < count { budget.reasons.insert("childBudget") }
            func slice(_ start: Int, _ length: Int) -> [AXUIElement] {
                guard length > 0, budget.timeLeft() else { return [] }
                var raw: CFArray?
                guard AXUIElementCopyAttributeValues(element, attribute as CFString, start, length, &raw) == .success,
                      let elements = raw as? [AXUIElement] else { budget.reasons.insert("axRead"); return [] }
                if elements.count != length { budget.reasons.insert("axRead") }
                return elements
            }
            let tail = limit < count ? min(8, limit / 2) : 0
            let list = slice(0, limit - tail) + slice(count - tail, tail)
            return (list, list.count == count)
        }

        func inspect(_ element: AXUIElement) -> Entry? {
            if let cached = entries[element] { return cached }
            guard attempted.insert(element).inserted, budget.visit() else { return nil }
            guard element.pid == pid, !focusOnly || containsPinned(element, shouldContinue: { budget.timeLeft() }) else {
                budget.reasons.insert("scopeExclusion"); return nil
            }
            let attrs = [kAXRoleAttribute, kAXSubroleAttribute, kAXPositionAttribute, kAXSizeAttribute,
                         kAXFocusedAttribute, kAXEnabledAttribute, kAXModalAttribute, "AXLiveRegionStatus"] as CFArray
            var raw: CFArray?
            guard budget.timeLeft(), AXUIElementCopyMultipleAttributeValues(element, attrs, [], &raw) == .success,
                  let v = raw as? [AnyObject], v.count == 8, let role = v[0] as? String else {
                budget.reasons.insert("axRead"); return nil
            }
            let subrole = v[1] as? String ?? "", frame = AXUIElement.rect(v[2], v[3])
            if element != root, role == kAXWindowRole { budget.reasons.insert("scopeExclusion"); return nil }
            var unknownSubrole = false
            var semanticsKnown = v[1] is String
            for (i, value) in v.enumerated() where CFGetTypeID(value) == AXValueGetTypeID() {
                var error = AXError.success
                guard AXValueGetValue(value as! AXValue, .axError, &error) else { continue }
                if i == 1, error == .noValue || error == .attributeUnsupported { semanticsKnown = true }
                if error != .noValue && error != .attributeUnsupported && error != .success {
                    budget.reasons.insert("axRead")
                    if i == 1 { unknownSubrole = true }
                }
            }
            if let frame, frame.width > 1, frame.height > 1, !frame.intersects(bounds) { return nil }
            let modal = v[6] as? Bool == true || ["AXSheet", "AXDialog"].contains(role) || ["AXApplicationDialog", "AXDialog", "AXSystemDialog"].contains(subrole)
            let error = ["AXAlert", "AXStatus", "AXError", "AXAlertDialog"].contains(role)
                || ["AXAlert", "AXError", "AXApplicationAlert", "AXAlertDialog"].contains(subrole)
                || (v[7] as? String)?.lowercased() == "assertive"
            let focused = element == focus || v[4] as? Bool == true
            let protected = subrole == kAXSecureTextFieldSubrole || unknownSubrole
            let childrenSkipped = Self.editable.contains(role) || protected
            let descendants = childrenSkipped ? (list: [], complete: true) : children(element)
            let entry = Entry(role: role, subrole: protected ? kAXSecureTextFieldSubrole : subrole, frame: frame,
                              children: descendants.list, childrenComplete: descendants.complete,
                              semanticsKnown: semanticsKnown, childrenSkipped: childrenSkipped,
                              focused: focused, disabled: v[5] as? Bool == false, modal: modal,
                              priority: focused ? .focus : error ? .error : modal ? .modal : .ordinary)
            entries[element] = entry
            foundPage = foundPage || role == "AXWebArea"
            return entry
        }

        func inner(_ parent: Entry, depth: Int) -> String? {
            guard parent.childrenComplete else { return nil }
            guard !parent.children.isEmpty else { return "" }
            guard depth > 0 else { budget.reasons.insert("labelDepth"); return nil }
            guard parent.children.count <= 12 else { budget.reasons.insert("labelChildren"); return nil }
            var parts: [String] = []
            for child in parent.children {
                guard let entry = inspect(child), entry.subrole != kAXSecureTextFieldSubrole else {
                    budget.reasons.insert("labelUnavailable"); return nil
                }
                let text: String?
                switch entry.role {
                case kAXStaticTextRole: text = field(child, kAXValueAttribute)
                case kAXImageRole: text = field(child, kAXDescriptionAttribute)
                default: text = inner(entry, depth: depth - 1)
                }
                guard let text else { budget.reasons.insert("labelUnavailable"); return nil }
                guard text.utf8.prefix(8193).count <= 8192 else { budget.reasons.insert("fieldLimit"); return nil }
                parts.append(text)
            }
            return budget.fallbackName(parts)
        }

        func label(_ element: AXUIElement, _ e: Entry) -> String? {
            if e.subrole == kAXSecureTextFieldSubrole { return field(element, kAXTitleAttribute) ?? "" }
            let isText = e.role == kAXStaticTextRole
            if focusOnly { return field(element, isText ? kAXValueAttribute : kAXTitleAttribute) ?? "" }
            if isText, let value: String = field(element, kAXValueAttribute), !value.isEmpty { return value }
            for attr in [kAXTitleAttribute, kAXDescriptionAttribute, "AXPlaceholderValue", kAXHelpAttribute] {
                if let text: String = field(element, attr), text.contains(where: { !$0.isWhitespace }) { return text }
            }
            return Self.named.contains(e.role) ? inner(e, depth: 4) : ""
        }

        func row(_ element: AXUIElement, _ e: Entry, _ priority: CapturePriority) -> Row? {
            if var existing = rows[element] {
                if priority.rawValue < existing.priority.rawValue { existing.priority = priority; rows[element] = existing }
                return existing
            }
            let role = e.role, isText = role == kAXStaticTextRole
            guard marks.map({ Self.marked(e.frame, by: $0) }) ?? true,
                  Self.named.contains(role) || Self.editable.contains(role) || Self.other.contains(role)
                    || e.priority != .ordinary else { return nil }
            if role == "AXRow", e.children.prefix(3).contains(where: { inspect($0)?.role == "AXCell" }) { return nil }
            let title = label(element, e)
            let display = title.flatMap { budget.field($0, maxBytes: isText ? 600 : 200) }
            if priority == .ordinary, display?.allSatisfy(\.isWhitespace) == true,
               ["AXImage", "AXStaticText", "AXHeading", "AXCell", "AXRow"].contains(role) { return nil }
            let displayRole = isText ? "text" : budget.field(String(role.dropFirst(2)).lowercased(), maxBytes: 96)
            var line = displayRole ?? "element"
            if let display, !display.isEmpty { line += " \"\(display)\"" }
            if Self.editable.contains(role) {
                if e.subrole == kAXSecureTextFieldSubrole { line += " (password, hidden)" }
                else if let text: String = field(element, kAXValueAttribute), !text.isEmpty,
                        let value = budget.quotedField(text, maxBytes: 3000, key: "value=") {
                    line += value
                }
            } else if ["AXCheckBox", "AXRadioButton", "AXSwitch", "AXSlider"].contains(role), let state: NSNumber = field(element, kAXValueAttribute) {
                line += " value=\(state)"
            }
            if e.focused { line += " focused" }
            if e.disabled { line += " disabled" }
            // Retain the exact label for neighbor comparison where bounded;
            // do not expose an ID for a name that wasn't shown in full.
            let exact = title.flatMap { $0.utf8.prefix(8193).count <= 8192 ? $0 : nil }
            let result = Row(node: Node(element: element, role: role, label: exact ?? "", labelKnown: exact != nil),
                             line: line, addressable: display != nil && displayRole != nil, priority: priority)
            rows[element] = result
            return result
        }

        func priority(_ element: AXUIElement, _ e: Entry, inherited: CapturePriority = .ordinary) -> CapturePriority {
            let kind = e.priority == .focus || e.priority == .error ? e.priority : (e.modal ? .modal : inherited)
            if kind != .ordinary, rows[element] == nil, row(element, e, kind) != nil { priorityOrder.append(element) }
            else if kind != .ordinary, rows[element] != nil { _ = row(element, e, kind) }
            return kind
        }

        // Direct focus first, after proving ancestry to the actual capture root.
        var seeds: [(AXUIElement, CapturePriority)] = [(root, .ordinary)]
        if let focus, focus != root {
            var chain: [AXUIElement] = [], next: AXUIElement? = focus
            while let element = next, element != root, chain.count < 80, budget.visit(), element.pid == pid {
                let subrole: String? = field(element, kAXSubroleAttribute)
                guard subrole != kAXSecureTextFieldSubrole else { break }
                chain.append(element)
                next = field(element, kAXParentAttribute)
            }
            if next == root {
                if let e = inspect(focus), row(focus, e, .focus) != nil { priorityOrder.append(focus) }
                for element in chain.dropFirst() {
                    if let e = inspect(element), e.modal || e.priority == .error { seeds.insert((element, .ordinary), at: 0) }
                }
            }
        }
        if !focusOnly {
            // Native sheets and open menus can be exposed separately from AXChildren.
            for sheet in children(root, attribute: "AXSheets", maxCount: 32).list where sheet.pid == pid && field(sheet, kAXWindowAttribute) as AXUIElement? == root {
                seeds.insert((sheet, .modal), at: 0)
            }
        }

        // Reserve an early, breadth-first discovery pass for modal/error content;
        // the ordinary walk still considers every reachable node within its budget.
        let probeUntil = DispatchTime.now().uptimeNanoseconds + 700_000_000
        probeCapture(seeds, shouldContinue: { DispatchTime.now().uptimeNanoseconds < probeUntil }) { element, inherited in
            guard let e = inspect(element) else { return nil }
            let kind = priority(element, e, inherited: inherited)
            return (e.children, kind == .focus ? inherited : kind)
        }
        if !focusOnly {
            for element in children(app, maxCount: 80).list {
                guard budget.visit() else { break }
                if field(element, kAXRoleAttribute) as String? == kAXMenuRole { seeds.append((element, .modal)) }
            }
        }

        func walk(_ element: AXUIElement, _ depth: Int, _ insideNamed: Bool, _ inherited: CapturePriority, _ cell: String = "") {
            guard !reached.contains(element), budget.timeLeft() else { return }
            guard depth < 80 else { budget.reasons.insert("depthLimit"); return }
            reached.insert(element)
            guard let e = inspect(element) else { return }
            let kind = priority(element, e, inherited: inherited), isText = e.role == kAXStaticTextRole
            var named = insideNamed, cell = cell
            if Self.showsNestedRow(isText: isText, insideNamed: insideNamed, priority: kind), let r = row(element, e, kind),
               !(isText && kind == .ordinary && Self.isRepeated(r.node.label, in: cell)) {
                order.append(element)
                named = named || !["AXCell", "AXRow"].contains(e.role)
                if e.role == "AXCell" { cell = r.addressable ? r.node.label : "" }
            }
            for child in e.children {
                if !budget.timeLeft() { break }
                if budget.visits >= budget.visitLimit, entries[child] == nil { budget.reasons.insert("visitBudget"); break }
                walk(child, depth + 1, named, kind == .focus ? inherited : kind, cell)
            }
        }
        // Keep topology in window order; separately discovered priorities are
        // serialized even when the ordinary walk cannot reach them.
        walk(root, 0, false, .ordinary)
        for (element, kind) in seeds where !reached.contains(element) { walk(element, 0, false, kind) }
        let ordered = Set(order)
        order.append(contentsOf: priorityOrder.filter { !ordered.contains($0) })
        let collected = order.compactMap { rows[$0] }
        let header: String
        if focusOnly { header = "targetPath: \(targetPath ?? "Focus")\n" }
        else {
            let title: String = field(root, kAXTitleAttribute) ?? field(root, kAXDescriptionAttribute) ?? ""
            header = budget.windowHeader(app: target.localizedName ?? "?", title: title)
        }
        if !focusOnly, marks == nil, web.contains(pid), !foundPage { budget.reasons.insert("webContentUnavailable") }
        let exposed = budget.included(collected.map { ($0.priority, $0.line.utf8.count + 22) }, available: 24_000 - header.utf8.count - 512)
        let topologyComplete = budget.reasons.isDisjoint(with: ["axRead", "timeBudget", "visitBudget", "childBudget", "depthLimit", "scopeExclusion", "webContentUnavailable"])

        // These read-only checks can withhold metadata without changing the
        // screen text, action eligibility, or the existing acquisition report.
        func proveTranscript(in window: AXUIElement) -> TranscriptScope<AXUIElement>? {
            guard root == window, entries.values.filter({ TranscriptAXNode<AXUIElement>.isLog(role: $0.role, subrole: $0.subrole) }).count == 1 else { return nil }
            func link(_ element: AXUIElement, _ attribute: String) -> AXUIElement?? {
                guard DispatchTime.now().uptimeNanoseconds < budget.deadline else { return nil }
                var raw: CFTypeRef?
                switch AXUIElementCopyAttributeValue(element, attribute as CFString, &raw) {
                case .noValue, .attributeUnsupported: return .some(nil)
                case .success:
                    guard let raw, CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
                    return .some((raw as! AXUIElement))
                default: return nil
                }
            }
            var nodes: [AXUIElement: TranscriptAXNode<AXUIElement>] = [:]
            var pending = [window]
            while let element = pending.popLast() {
                guard nodes[element] == nil, let e = entries[element], e.semanticsKnown, e.childrenComplete else { return nil }
                if e.childrenSkipped {
                    // Never traverse protected/editable contents. If there are
                    // hidden children, this is not a complete topology proof.
                    guard DispatchTime.now().uptimeNanoseconds < budget.deadline else { return nil }
                    var count: CFIndex = 0
                    switch AXUIElementGetAttributeValueCount(element, kAXChildrenAttribute as CFString, &count) {
                    case .noValue, .attributeUnsupported: break
                    case .success where count == 0: break
                    default: return nil
                    }
                }
                let parent = element == window ? .some(nil) : link(element, kAXParentAttribute)
                guard let parent, let owner = link(element, kAXWindowAttribute) else { return nil }
                nodes[element] = TranscriptAXNode(parent: parent, window: owner, children: e.children,
                                                  complete: true, role: e.role, subrole: e.subrole)
                pending.append(contentsOf: e.children)
            }
            guard nodes.count == entries.count, DispatchTime.now().uptimeNanoseconds < budget.deadline else { return nil }
            return TranscriptScope.prove(window: window, nodes: nodes)
        }
        let transcript = identity.flatMap { snapshot -> TranscriptScope<AXUIElement>? in
            guard marks == nil, budget.reasons.isEmpty, exposed.count == collected.count else { return nil }
            return proveTranscript(in: snapshot.window)
        }
        if focusOnly { try requirePin() }
        if let identity, !Self.matches(identity) { throw Versions<Node>.stale }
        if let versionRoot, versionRoot != root {
            versions.forget()
            pictures.removeAll()
        }
        versionRoot = root
        let eligible = Set(collected.indices.filter { collected[$0].addressable })
        let addressable = eligible.intersection(exposed)
        let ids = versions.add(collected.map(\.node), whole: marks == nil, complete: topologyComplete,
                               exposed: addressable, eligible: eligible, name: Self.name)
        var text = header + exposed.map { (addressable.contains($0) ? "\(ids[$0]) " : "") + collected[$0].line }.joined(separator: "\n")
        if !budget.reasons.isEmpty { text += "\n(cut: \(budget.reasons.sorted().joined(separator: ", ")))" }
        if budget.reasons.contains("webContentUnavailable") { text += "\n(Web content was not available in this reading.)" }
        if marks == nil, collected.count < 5, !focusOnly { text += "\n(This app exposes little text. A screenshot may help.)" }
        if marks == nil { lastText = text }
        let reasons = budget.reasons.sorted()
        // Pair displayed action IDs with AX elements and inventory suppressed nodes.
        // Incomplete, marked, or non-lease reads never export transcript identity.
        let transcriptIdentity = identity.flatMap { snapshot -> TranscriptIdentity? in
            guard marks == nil, reasons.isEmpty, exposed.count == collected.count else { return nil }
            return transcriptTokens.identity(window: snapshot.window, root: snapshot.root, transcript: transcript, rows: exposed.map {
                (id: addressable.contains($0) ? ids[$0] : nil, element: collected[$0].node.element)
            })
        }
        let info = CaptureInfo(cutReasons: reasons, transcriptIdentity: transcriptIdentity)
        if let identity, let task, let revision, marks == nil {
            snapshots.publish(info.id, task: task, revision: revision, identity: identity, generation: generation)
        }
        let original = identity.flatMap { snapshot -> OriginalAXScope? in
            guard let originalEpoch, marks == nil, let task, snapshots.isCurrent(generation) else { return nil }
            return OriginalAXScope(owner: target, task: task, generation: snapshot.scope, targetEpoch: originalEpoch,
                                   span: StrictSpan(window: snapshot.window, root: root,
                                                    focusPolicy: snapshot.pinnedRole.map { .subtree(role: $0) } ?? .window))
        }
        return ScreenRead(text: text, capture: identity == nil || marks != nil ? nil : info, originalScope: original)
    }

    struct StagedResume {
        fileprivate let text: String
        fileprivate let info: CaptureInfo
        fileprivate let versions: Versions<Node>
        fileprivate let anchor: OriginalAXScope
        fileprivate let witness: StrictAXWalk<AXUIElement>.Witness
        fileprivate let generation: Int
    }

    /// Queue only. This never calls the regular read path and never installs
    /// any of the staged text/IDs, even on a successful acquisition.
    func readResume(_ anchor: OriginalAXScope, current: @escaping () -> Bool) throws -> StagedResume {
        guard current(), target === anchor.owner, scopeGeneration == anchor.generation else { throw StrictAXWalk<AXUIElement>.lost }
        let generation = forget()  // old IDs/shots cannot survive a resumed observation
        lastText = ""
        lastCrop = nil
        transcriptTokens.reset()
        let isCurrent = { [snapshots] in current() && snapshots.isCurrent(generation) }
        guard isCurrent(), AXIsProcessTrusted(), !anchor.owner.isTerminated,
              Actions.frontmost() == anchor.pid else { throw StrictAXWalk<AXUIElement>.lost }
        let read = try anchor.withSource {
            try StrictAXWalk(anchor.span, source: $0, current: isCurrent).collect { anchor.owner.localizedName ?? "?" }
        }
        guard isCurrent() else { throw StrictAXWalk<AXUIElement>.lost }
        var staged = versions
        let eligible = Set(read.rows.indices.filter { read.rows[$0].addressable })
        let shown = eligible.intersection(read.exposed)
        let ids = staged.add(read.rows.map { Node(element: $0.element, role: $0.role, label: $0.label, labelKnown: $0.addressable) },
                             complete: read.reasons.isEmpty, exposed: shown, eligible: eligible, name: Self.name)
        var text = read.header + read.exposed.map { (shown.contains($0) ? "\(ids[$0]) " : "") + read.rows[$0].line }.joined(separator: "\n")
        if !read.reasons.isEmpty { text += "\n(cut: \(read.reasons.joined(separator: ", ")))" }
        let reading = StagedResume(text: text, info: CaptureInfo(cutReasons: read.reasons), versions: staged,
                                   anchor: anchor, witness: read.witness, generation: generation)
        guard validateResume(reading, current: current) else { throw StrictAXWalk<AXUIElement>.lost }
        versions.reserveNumbers(from: staged)
        return reading
    }

    /// Main or action queue: only immutable evidence and the synchronized slot
    /// are consulted. No content is exported by validation.
    func validateResume(_ staged: StagedResume, current: @escaping () -> Bool) -> Bool {
        let valid = { [snapshots] in current() && snapshots.isCurrent(staged.generation) }
        return Self.matchesResume(staged.anchor, staged.witness, current: valid)
    }

    func resumeStageCurrent(_ staged: StagedResume) -> Bool { snapshots.isCurrent(staged.generation) }

    private static func matchesResume(_ anchor: OriginalAXScope, _ witness: StrictAXWalk<AXUIElement>.Witness,
                                      current: @escaping () -> Bool) -> Bool {
        guard current(), AXIsProcessTrusted(), !anchor.owner.isTerminated, Actions.frontmost() == anchor.pid else { return false }
        let matched: Void? = anchor.withSource {
            try? StrictAXWalk(anchor.span, source: $0, current: current).validate(witness)
        }
        return matched != nil && Actions.frontmost() == anchor.pid && !IsSecureEventInputEnabled() && current()
    }

    static func resumePayload(_ reading: StagedResume) -> [String: Any] {
        var payload: [String: Any] = ["ok": true, "screen": reading.text, "capture": reading.info.ipc]
        if case .subtree(let role) = reading.anchor.span.focusPolicy { payload["targetPath"] = "Focus / \(role)" }
        return payload
    }

    /// Queue only, after publication. Nothing staged may become actionable
    /// until the caller successfully commits the Safety resume transition.
    func installResume(_ reading: StagedResume, revision: Int) -> Bool {
        let anchor = reading.anchor, witness = reading.witness, generation = reading.generation, slot = snapshots
        guard target === anchor.owner, scopeGeneration == anchor.generation, slot.isCurrent(generation) else { return false }
        let role: String?
        switch anchor.span.focusPolicy { case .window: role = nil; case .subtree(let pinned): role = pinned }
        let identity = SnapshotIdentity(pid: anchor.pid, window: anchor.span.window, root: anchor.span.root,
                                        focus: witness.focus, scope: anchor.generation, pinnedRole: role)
        let installed = slot.publish(reading.info.id, task: anchor.task, revision: revision, identity: identity, generation: generation) { [weak slot] in
            Self.matchesResume(anchor, witness) { slot?.isCurrent(generation) == true }
        }
        guard installed else { return false }
        versions = reading.versions
        versionRoot = anchor.span.root
        lastText = reading.text
        transcriptTokens.reset()
        return true
    }

    static func isRepeated(_ text: String, in cell: String) -> Bool { !text.isEmpty && !cell.isEmpty && cell.contains(text) }

    static func showsNestedRow(isText: Bool, insideNamed: Bool, priority: CapturePriority) -> Bool {
        !insideNamed || !isText || priority != .ordinary
    }

    private static func name(_ node: Node) -> String { "\(node.role) \(node.label)" }

    /// Reads again right before a click: the row a button belongs to may have become another one since.
    func confirm(_ id: String) throws {
        _ = try look()
        guard versions.isInPlace(id, name: Self.name) else { throw Versions<Node>.stale }
    }

    var targetIsWeb: Bool { target.map { web.contains($0.processIdentifier) } ?? false }

    static func marked(_ frame: CGRect?, by marks: [CGRect]) -> Bool {
        guard let frame, frame.width > 0, frame.height > 0 else { return false }
        let size = frame.width * frame.height
        return marks.contains { mark in
            let shared = frame.intersection(mark)
            guard !shared.isNull else { return false }
            let overlap = shared.width * shared.height, area = mark.width * mark.height
            return overlap > size * 0.4 || (overlap > area * 0.5 && size < area * 10)  // inside it, or a bigger text it lies on
        }
    }

    /// `part` is a region of an earlier screenshot in its pixels; without it, the whole window.
    func screenshot(strokes: [[CGPoint]] = [], part: (version: Int, area: CGRect)? = nil) throws -> (text: String, jpeg: String) {
        lastCrop = try part.map { try versions.shot($0.version).crop($0.area) }
        return try shoot(strokes)
    }

    /// The same view as the last screenshot.
    func screenshotAgain() throws -> (text: String, jpeg: String) { try shoot([]) }

    private func shoot(_ strokes: [[CGPoint]]) throws -> (text: String, jpeg: String) {
        let (map, image) = try capture(lastCrop)
        let shown = strokes.isEmpty ? image : Drawing.paint(strokes, on: image, map) ?? image
        guard let jpeg = NSBitmapImageRep(cgImage: shown).representation(using: .jpeg, properties: [.compressionFactor: 0.7]) else {
            throw Failure("Could not encode the screenshot.")
        }
        let version = versions.add(map)
        pictures[version] = image
        return ("screenshot version: \(version), \(image.width)x\(image.height) pixels", jpeg.base64EncodedString())
    }

    /// A coordinate means "what was drawn there". Refuses when something else is there now.
    func point(version: Int, x: Double, y: Double) throws -> CGPoint {
        let map = try versions.shot(version)
        guard let point = map.point(x: x, y: y) else { throw Failure("That point is outside the screenshot.") }
        let (nowMap, now) = try capture((map.region, map.scale))
        guard nowMap == map, let before = pictures[version], Self.samePatch(before, now, x: x, y: y) else {
            throw Failure("The picture around that point has changed. Take a new screenshot.")
        }
        return point
    }

    /// Right at the point nothing may differ, in any colour channel, except a text cursor (up to 2 columns wide).
    /// Further out, small changes such as a clock or a badge are fine.
    static func samePatch(_ a: CGImage, _ b: CGImage, x: Double, y: Double) -> Bool {
        guard a.width == b.width, a.height == b.height,
              let near = changes(a, b, x, y, radius: 12), let far = changes(a, b, x, y, radius: 40) else { return false }
        // ponytail: fixed thresholds; loosen if animated apps refuse too often
        return Set(near.map(\.column)).count <= 2 && far.count < 80 * 80 / 50
    }

    private static func changes(_ a: CGImage, _ b: CGImage, _ x: Double, _ y: Double, radius: Double) -> [(column: Int, row: Int)]? {
        let area = CGRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2).integral
            .intersection(CGRect(x: 0, y: 0, width: a.width, height: a.height))
        guard !area.isEmpty else { return nil }
        let width = Int(area.width), height = Int(area.height)
        func pixels(_ image: CGImage) -> [UInt8]? {
            var data = [UInt8](repeating: 0, count: width * height * 4)
            let drawn = data.withUnsafeMutableBytes { bytes -> Bool in
                guard let part = image.cropping(to: area),
                      let context = CGContext(data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
                context.draw(part, in: CGRect(x: 0, y: 0, width: width, height: height))
                return true
            }
            return drawn ? data : nil
        }
        guard let first = pixels(a), let second = pixels(b) else { return nil }
        return (0..<width * height).compactMap { i in
            (0..<3).contains { abs(Int(first[i * 4 + $0]) - Int(second[i * 4 + $0])) > 16 } ? (i % width, i / width) : nil
        }
    }

    private func capture(_ crop: (region: CGRect, scale: CGFloat)?) throws -> (ShotMap, CGImage) {
        snapshots.expire()
        return try capturing(crop) { ($0, try await SCScreenshotManager.captureImage(contentFilter: $1, configuration: $2)) }
    }

    /// The colours at points of a screenshot, as they are now, red first. Without a version: of the same view as before.
    func colors(_ version: Int?, _ points: [[Double]], picture: Bool) throws -> [String: Any] {
        if let version { view = try versions.shot(version) }
        guard let view else { throw Versions<Node>.stale }
        let (map, image) = try capture((view.region, view.scale))
        guard map == view else { throw Failure("The window has moved. Take a new screenshot.") }
        let w = image.width, h = image.height
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        CGContext(data: &bytes, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        var out: [String: Any] = ["colors": try points.map { point -> [Int] in
            guard point.count == 2, point[0] >= 0, point[1] >= 0, Int(point[0]) < w, Int(point[1]) < h else { throw Failure("A point is outside the screenshot.") }
            let i = (Int(point[1]) * w + Int(point[0])) * 4
            return bytes[i..<i + 3].map(Int.init)
        }]
        if picture { out["image"] = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.7])?.base64EncodedString() }
        return out
    }

    /// The colours of a point in a screenshot, red first, and what is needed to film the same view.
    func filming<T>(_ version: Int, _ points: [[Double]], _ use: @escaping (ShotMap, [[Int]], SCContentFilter, SCStreamConfiguration) async throws -> T) throws -> T {
        let map = try versions.shot(version)
        guard let picture = pictures[version] else { throw Versions<Node>.stale }
        let colors = try points.map { point -> [Int] in
            guard point.count == 2, map.point(x: point[0], y: point[1]) != nil,
                  let pixel = picture.cropping(to: CGRect(x: Int(point[0]), y: Int(point[1]), width: 1, height: 1)) else { throw Failure("A point is outside the screenshot.") }
            var bytes = [UInt8](repeating: 0, count: 4)
            CGContext(data: &bytes, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return bytes.prefix(3).map(Int.init)
        }
        return try capturing((map.region, map.scale)) { now, filter, config in
            guard now == map else { throw Failure("The window has moved. Take a new screenshot.") }
            return try await use(map, colors, filter, config)
        }
    }

    private func capturing<T>(_ crop: (region: CGRect, scale: CGFloat)?,
                              _ use: @escaping (ShotMap, SCContentFilter, SCStreamConfiguration) async throws -> T) throws -> T {
        // General AX scope has no independently proven CGWindowID. Do not
        // use an application/display filter or infer correspondence by frame.
        throw BoundedShot.unavailable
    }

    /// The element that receives typing, as the whole system sees it.
    func focused() -> AXUIElement? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 2)
        return system.child(kAXFocusedUIElementAttribute)
    }

    static func short(_ text: String, _ limit: Int) -> String {
        var budget = CaptureBudget()
        return budget.field(text, maxBytes: limit) ?? "[omitted]"
    }
}
