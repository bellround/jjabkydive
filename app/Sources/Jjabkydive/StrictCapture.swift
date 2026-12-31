import AppKit
import ApplicationServices
import Carbon.HIToolbox

struct StrictSpan<Element: Hashable> {
    enum FocusPolicy { case window, subtree(role: String) }
    let window, root: Element
    let focusPolicy: FocusPolicy
}

/// No selector for a traversal root. Focused-window and focus queries return
/// identity only; all other content operations must go through the walker.
struct StrictAXSource<Element: Hashable> {
    let available: () -> Bool
    let focusedWindow: () -> Element?
    let focus: () throws -> Element?
    let owns: (Element) -> Bool
    let parent: (Element) -> Element?
    let enclosingWindow: (Element) throws -> Element?
    let subrole: (Element) throws -> String?
    let role: (Element) throws -> String?
    let text: (Element, String) throws -> String?
    let flag: (Element, String) throws -> Bool?
    let children: (Element, String, Int, () throws -> Void) throws -> (elements: [Element], complete: Bool)
}

struct StrictRow<Element> {
    let element: Element
    let role, label, line: String
    let addressable: Bool
    let priority: CapturePriority
}

/// A fresh proof follows only identity links until it reaches the frozen
/// boundary. A same-PID handle, AXWindow alone or an AXChildren/AXSheets list
/// is never authority to read a node. Remember exact parent edges as witnesses
/// so reparenting also invalidates content already staged by this attempt.
final class StrictAXWalk<Element: Hashable> {
    static var lost: Failure { Failure("Original scope unavailable or task interrupted. No observation shared. Do not replay.") }

    struct Witness {
        let focus: Element?
        let parents: [Element: Element]
        let used: Set<Element>
    }

    let span: StrictSpan<Element>
    private let ax: StrictAXSource<Element>
    private let current: () -> Bool
    private var budget: CaptureBudget
    private var parents: [Element: Element] = [:], used: Set<Element> = []
    private var focus: Element?

    init(_ span: StrictSpan<Element>, source: StrictAXSource<Element>, current: @escaping () -> Bool,
         budget: CaptureBudget = CaptureBudget()) {
        self.span = span
        self.ax = source
        self.current = current
        self.budget = budget
    }

    private var isSubtree: Bool { span.root != span.window }

    private func check() throws {
        guard budget.timeLeft(), current(), ax.available() else { throw Self.lost }
    }

    private func chain(_ element: Element, to boundary: Element) throws -> [Element] {
        var node = element, seen: Set<Element> = [], chain: [Element] = []
        while chain.count < 80 {
            try check()
            guard seen.insert(node).inserted, ax.owns(node) else { throw Self.lost }
            chain.append(node)
            if node == boundary { return chain }
            guard node != span.window, let parent = ax.parent(node),
                  parents[node].map({ $0 == parent }) ?? true else { throw Self.lost }
            parents[node] = parent
            node = parent
        }
        throw Self.lost
    }

    private func prove(_ element: Element, from expectedParent: Element? = nil, remember: Bool = true) throws {
        if isSubtree { _ = try chain(span.root, to: span.window) }
        let members = try chain(element, to: span.root)
        if let expectedParent, members.dropFirst().first != expectedParent { throw Self.lost }
        // Only inspect security semantics after proving membership. Ancestors
        // above a subtree root are identity links only, never content targets.
        for member in members.reversed() {
            try check()
            guard try ax.subrole(member) != kAXSecureTextFieldSubrole else { throw Self.lost }
            if member != span.window {
                guard let role = try ax.role(member), role != kAXWindowRole,
                      try ax.enclosingWindow(member).map({ $0 == span.window }) ?? true else { throw Self.lost }
            }
        }
        // Role/subrole queries may themselves be slow. Re-prove the links
        // immediately before the caller proceeds to any content operation.
        if isSubtree { _ = try chain(span.root, to: span.window) }
        _ = try chain(element, to: span.root)
        if remember { used.insert(element) }
    }

    private func read<T>(_ element: Element, _ body: () throws -> T) throws -> T {
        try prove(element)
        try check()
        let result = try body()
        try prove(element)
        try check()
        return result
    }

    private func live() throws -> Element? {
        try check()
        guard ax.focusedWindow() == span.window, ax.owns(span.window) else { throw Self.lost }
        let found = try ax.focus()
        switch span.focusPolicy {
        case .window:
            guard !isSubtree, try read(span.root, { try ax.role(span.root) }) == kAXWindowRole else { throw Self.lost }
        case .subtree(let role):
            // No role/title (or frame) lookup on the enclosing window here.
            guard isSubtree, found != nil,
                  try read(span.root, { try ax.role(span.root) }) == role,
                  try ax.enclosingWindow(span.root) == span.window else { throw Self.lost }
        }
        if let found { try prove(found) }
        try check()
        guard ax.focusedWindow() == span.window, try ax.focus() == found else { throw Self.lost }
        try check()
        return found
    }

    /// Entry, before the first content read. This does not select the root.
    private func begin() throws { focus = try live() }

    /// End or publication validation; never performs label, child, sheet or
    /// other observation reads. Check all consumed candidates, not just focus.
    func validate(_ witness: Witness) throws {
        parents = witness.parents
        guard try live() == witness.focus else { throw Self.lost }
        for element in witness.used { try prove(element, remember: false) }
        guard try live() == witness.focus else { throw Self.lost }
    }

    func collect(appName: () -> String) throws -> (header: String, rows: [StrictRow<Element>], exposed: [Int],
                                                   reasons: [String], witness: Witness) {
        try begin()
        var rows: [StrictRow<Element>] = [], seen: Set<Element> = []
        func field(_ element: Element, _ name: String) throws -> String? {
            try read(element) { try ax.text(element, name) }
        }
        func children(_ element: Element, _ attr: String = kAXChildrenAttribute, limit: Int) throws -> [Element] {
            let allowed = min(limit, budget.remainingEdges)
            let list = try read(element) {
                try ax.children(element, attr, allowed) { try prove(element); try check() }
            }
            guard list.elements.count <= allowed else { throw Self.lost }
            budget.remainingEdges -= list.elements.count
            if !list.complete { budget.reasons.insert("childBudget") }
            // Checked when used, not trusted because an attribute listed them.
            return list.elements
        }
        func inner(_ element: Element, _ kids: [Element], depth: Int) throws -> String? {
            guard !kids.isEmpty else { return "" }
            guard depth > 0 else { budget.reasons.insert("labelDepth"); return nil }
            guard kids.count <= 12 else { budget.reasons.insert("labelChildren"); return nil }
            var parts: [String] = []
            for child in kids {
                try prove(child, from: element)
                let role = try read(child) { try ax.role(child) }
                let text: String?
                switch role {
                case kAXStaticTextRole: text = try field(child, kAXValueAttribute)
                case kAXImageRole: text = try field(child, kAXDescriptionAttribute)
                case let role? where Screen.editable.contains(role):
                    budget.reasons.insert("labelUnavailable"); return nil
                default:
                    let descendants = try children(child, limit: 13)
                    guard descendants.count <= 12, !budget.reasons.contains("childBudget") else {
                        budget.reasons.insert("labelChildren"); return nil
                    }
                    text = try inner(child, descendants, depth: depth - 1)
                }
                guard let text else { budget.reasons.insert("labelUnavailable"); return nil }
                parts.append(text)
            }
            return budget.fallbackName(parts)
        }
        func walk(_ node: Element, from parent: Element? = nil, depth: Int = 0,
                  modal: Bool = false, insideNamed: Bool = false) throws {
            try prove(node, from: parent)
            guard seen.insert(node).inserted else { return }
            guard depth < 80 else { budget.reasons.insert("depthLimit"); return }
            guard budget.visit() else { return }
            guard let role = try read(node, { try ax.role(node) }), node == span.window || role != kAXWindowRole else { throw Self.lost }
            let isText = role == kAXStaticTextRole, editable = Screen.editable.contains(role)
            let subrole = try read(node) { try ax.subrole(node) }
            let isModal = try modal || ["AXSheet", "AXDialog"].contains(role)
                || ["AXApplicationDialog", "AXDialog", "AXSystemDialog"].contains(subrole ?? "")
                || read(node) { try ax.flag(node, kAXModalAttribute) } == true
            let isError = try ["AXAlert", "AXStatus", "AXError", "AXAlertDialog"].contains(role)
                || ["AXAlert", "AXError", "AXApplicationAlert", "AXAlertDialog"].contains(subrole ?? "")
                || field(node, "AXLiveRegionStatus")?.lowercased() == "assertive"
            let priority: CapturePriority = node == focus ? .focus : isError ? .error : isModal ? .modal : .ordinary
            let kids = try editable ? [] : children(node, limit: budget.visitLimit)
            var named = insideNamed
            if (Screen.named.contains(role) || editable || Screen.other.contains(role) || priority != .ordinary),
               Screen.showsNestedRow(isText: isText, insideNamed: insideNamed, priority: priority) {
                var label: String? = try field(node, isText ? kAXValueAttribute : kAXTitleAttribute) ?? ""
                if !isSubtree, label?.isEmpty ?? true {
                    for key in [kAXDescriptionAttribute, "AXPlaceholderValue", kAXHelpAttribute] {
                        if let text = try field(node, key), !text.isEmpty { label = text; break }
                    }
                    if label?.isEmpty ?? true, Screen.named.contains(role), !budget.reasons.contains("childBudget") {
                        label = try inner(node, kids, depth: 4)
                    }
                }
                let display = label.flatMap { budget.field($0, maxBytes: isText ? 600 : 200) }
                let displayRole = isText ? "text" : budget.field(String(role.dropFirst(2)).lowercased(), maxBytes: 96)
                var line = displayRole ?? "element"
                if let display, !display.isEmpty { line += " \"\(display)\"" }
                if editable, let text = try field(node, kAXValueAttribute), !text.isEmpty,
                   let value = budget.quotedField(text, maxBytes: 3000, key: "value=") { line += value }
                if node == focus { line += " focused" }
                if try read(node, { try ax.flag(node, kAXEnabledAttribute) }) == false { line += " disabled" }
                rows.append(StrictRow(element: node, role: role, label: display == nil ? "" : label ?? "", line: line,
                                      addressable: display != nil && displayRole != nil, priority: priority))
                named = named || !["AXCell", "AXRow"].contains(role)
            }
            for child in kids {
                if budget.visits >= budget.visitLimit { budget.reasons.insert("visitBudget"); break }
                try walk(child, from: node, depth: depth + 1, modal: isModal, insideNamed: named)
            }
        }
        // Focus and sheets are early seeds, but must pass precisely the same
        // live ancestry guard as ordinary children and fallback label reads.
        if let focus, focus != span.root { try walk(focus) }
        if !isSubtree {
            for sheet in try children(span.root, "AXSheets", limit: 32) { try walk(sheet, modal: true) }
        }
        try walk(span.root)
        let header: String
        switch span.focusPolicy {
        case .window:
            let title = try field(span.root, kAXTitleAttribute) ?? field(span.root, kAXDescriptionAttribute) ?? ""
            header = budget.windowHeader(app: appName(), title: title)
        case .subtree(let role): header = "targetPath: Focus / \(role)\n"
        }
        let exposed = budget.included(rows.map { ($0.priority, $0.line.utf8.count + 22) }, available: 24_000 - header.utf8.count - 512)
        let witness = Witness(focus: focus, parents: parents, used: used)
        try validate(witness)
        return (header, rows, exposed, budget.reasons.sorted(), witness)
    }
}

extension OriginalAXScope {
    var pid: pid_t { owner.processIdentifier }

    func withSource<T>(_ body: (StrictAXSource<AXUIElement>) throws -> T) rethrows -> T {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        defer { AXUIElementSetMessagingTimeout(app, 2) }
        func attribute<Value>(_ element: AXUIElement, _ name: String, as type: Value.Type) throws -> Value? {
            var raw: CFTypeRef?
            switch AXUIElementCopyAttributeValue(element, name as CFString, &raw) {
            case .noValue, .attributeUnsupported: return nil
            case .success:
                if let value = raw as? Value { return value }
                fallthrough
            default: throw StrictAXWalk<AXUIElement>.lost
            }
        }
        return try body(StrictAXSource(
            available: { !owner.isTerminated && !IsSecureEventInputEnabled() },
            focusedWindow: { app.child(kAXFocusedWindowAttribute) },
            focus: {
                var raw: CFTypeRef?
                switch AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &raw) {
                case .noValue: return nil
                case .success:
                    if let raw, CFGetTypeID(raw) == AXUIElementGetTypeID() { return (raw as! AXUIElement) }
                    fallthrough
                default: throw StrictAXWalk<AXUIElement>.lost
                }
            },
            owns: { $0.pid == pid }, parent: { $0.child(kAXParentAttribute) },
            enclosingWindow: {
                let raw = try attribute($0, kAXWindowAttribute, as: CFTypeRef.self)
                guard let raw else { return nil }
                guard CFGetTypeID(raw) == AXUIElementGetTypeID() else { throw StrictAXWalk<AXUIElement>.lost }
                return (raw as! AXUIElement)
            },
            subrole: { try attribute($0, kAXSubroleAttribute, as: String.self) },
            role: { try attribute($0, kAXRoleAttribute, as: String.self) },
            text: { try attribute($0, $1, as: String.self) }, flag: { try attribute($0, $1, as: Bool.self) },
            children: { element, attr, limit, recheck in
                var count: CFIndex = 0
                switch AXUIElementGetAttributeValueCount(element, attr as CFString, &count) {
                case .noValue, .attributeUnsupported: return ([], true)
                case .success: break
                default: throw StrictAXWalk<AXUIElement>.lost
                }
                let size = min(limit, count)
                guard size > 0 else { return ([], count == 0) }
                try recheck()
                var raw: CFArray?
                guard AXUIElementCopyAttributeValues(element, attr as CFString, 0, size, &raw) == .success,
                      let elements = raw as? [AXUIElement], elements.count == size else { throw StrictAXWalk<AXUIElement>.lost }
                return (elements, size == count)
            }))
    }
}
