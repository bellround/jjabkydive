// Standalone only. --strict-ax runs the pure AX-source fixture, no native entry point.
import AppKit

enum Main { static let appName = "Offline", isMathbong = false }
enum Drawing {
    static func paint(_ strokes: [[CGPoint]], on image: CGImage, _ map: ShotMap) -> CGImage? { fatalError() }
}

@main enum BackendTests {
    static func captureBudget() {
        var budget = CaptureBudget(visits: 2, milliseconds: 1, now: 0)
        precondition(budget.visit(0) && budget.visit(1) && !budget.visit(2) && !budget.visit(1_000_000))
        precondition(budget.reasons == ["visitBudget", "timeBudget"])

        // A wide ordinary branch must not consume the early discovery pass
        // before the modal and its alert at the far end are inspected.
        let ordinary = Array(1...1000), modal = 1001, alert = 1002, focus = 1003
        var inspected: [Int] = []
        probeCapture([(focus, .focus), (0, .ordinary)], shouldContinue: { inspected.count < 32 }) { node, inherited in
            inspected.append(node)
            switch node {
            case 0: return (ordinary + [modal], inherited)
            case modal: return ([alert, focus], .modal)
            default: return ([], inherited)
            }
        }
        precondition(inspected.first == focus && inspected.contains(alert) && !inspected.contains(500))
        precondition(Set(inspected).count == inspected.count)
        let rows: [(CapturePriority, Int)] = [(.ordinary, 70), (.ordinary, 40), (.error, 10), (.modal, 11), (.focus, 12)]
        precondition(budget.included(rows, available: 34) == [4, 3, 2])
        precondition(budget.reasons.contains("byteBudget"))
        let info = CaptureInfo(cutReasons: budget.reasons.sorted()).ipc
        precondition(info["acquisitionComplete"] as? Bool == false && (info["cutReasons"] as? [String])?.count == 3)
        precondition(CaptureInfo(cutReasons: []).ipc["acquisitionComplete"] as? Bool == true)

        var versions = Versions<String>()
        let ids = versions.add(["first", "second", "third"], exposed: [0, 2], name: { $0 })
        precondition((try? versions.element(String(ids[1]))) == nil)
        precondition(versions.isInPlace(String(ids[2]), name: { $0 }))
        _ = versions.add(["first", "second", "third"], exposed: [0], eligible: [0, 1], name: { $0 })
        precondition(!versions.isInPlace(String(ids[2]), name: { $0 }))
        _ = versions.add(["first", "third"], complete: false, name: { $0 })
        precondition(!versions.isInPlace(String(ids[2]), name: { $0 }))
        var incomplete = Versions<String>()
        let partial = incomplete.add(["only-seen"], complete: false, name: { $0 })
        _ = incomplete.add(["only-seen", "next"], name: { $0 })
        precondition(!incomplete.isInPlace(String(partial[0]), name: { $0 }))
    }

    static func wholeCaptureFields() {
        func credentialsPrefix(_ limit: Int) -> String {
            let prefix = "https://fixture-user:"
            return prefix + String(repeating: "x", count: limit - prefix.utf8.count)
        }

        // In the old output the exact-boundary prefix was emitted without '@',
        // which the URL userinfo masker needs. Check each capture field limit.
        for limit in [200, 600, 3000] {
            var budget = CaptureBudget()
            let prefix = credentialsPrefix(limit), url = prefix + "@example.invalid"
            precondition(Array(url.utf8)[limit] == 64)
            precondition(budget.field(url, maxBytes: limit) == nil)
            precondition(budget.quotedField(url, maxBytes: limit, key: "value=") == nil)
            let info = CaptureInfo(cutReasons: budget.reasons.sorted()).ipc
            precondition(info["acquisitionComplete"] as? Bool == false && info["cutReasons"] as? [String] == ["fieldLimit"])
        }
        var headers = CaptureBudget()
        let overHeader = credentialsPrefix(200) + "@example.invalid"
        precondition(headers.windowHeader(app: overHeader, title: overHeader) == "app: [omitted]\nwindow: [omitted]\n")
        precondition(headers.reasons == ["fieldLimit"] && Screen.short(overHeader, 200) == "[omitted]")

        var fallback = CaptureBudget()
        precondition(fallback.fallbackName([credentialsPrefix(8192), "@example.invalid"]) == nil)
        precondition(fallback.reasons == ["fieldLimit"])
        precondition(fallback.fallbackName(["Open", "settings"], maxBytes: 13) == "Open settings")

        var intact = CaptureBudget()
        let under = "https://fixture-user:fixture-password@example.invalid"
        precondition(intact.field(under, maxBytes: 200) == under)
        precondition(intact.quotedField(under, maxBytes: 3000, key: "value=") == " value=\"\(under)\"")
        precondition(intact.windowHeader(app: "Fixture", title: under) == "app: Fixture\nwindow: \(under)\n")
        for cluster in ["\u{1100}\u{1161}\u{11A8}", "e\u{301}", "🇰🇷", "👨‍👩‍👧‍👦"] {
            guard let exact = intact.field("a" + cluster, maxBytes: 1 + cluster.utf8.count) else { preconditionFailure() }
            precondition(exact.utf8.elementsEqual(("a" + cluster).utf8))
            var omitted = CaptureBudget()
            precondition(omitted.field("aaa" + cluster, maxBytes: cluster.utf8.count + 2) == nil)
            precondition(omitted.reasons == ["fieldLimit"])
        }
        precondition(intact.field("a\r\nb\"", maxBytes: 6) == "a⏎b'")
        precondition(intact.reasons.isEmpty)
        precondition(intact.field("a\nb", maxBytes: 4) == nil) // escaping alone exceeds the budget
        let giant = "e" + String(repeating: "\u{301}", count: 4096)
        precondition(giant.count == 1 && intact.field(giant, maxBytes: 3000) == nil)
        precondition(intact.reasons == ["fieldLimit"])
    }

    static func snapshotLease() {
        let slot = SnapshotSlot<Int>()
        let original = SnapshotIdentity(pid: 22, window: 5, root: 6, focus: 7, scope: 8, pinnedRole: "AXGroup")
        let anotherWindow = SnapshotIdentity(pid: 22, window: 11, root: 6, focus: 7, scope: 8, pinnedRole: "AXGroup")
        let anotherScope = SnapshotIdentity(pid: 22, window: 5, root: 9, focus: 7, scope: 9, pinnedRole: "AXGroup")
        let anotherFocus = SnapshotIdentity(pid: 22, window: 5, root: 6, focus: 9, scope: 8, pinnedRole: "AXGroup")
        let safety = Safety()
        safety.prepare(); safety.begin(14)
        let revision = safety.permission(14)!
        func publish(_ id: String) { slot.publish(id, task: 14, revision: revision, identity: original, generation: slot.expire()) }
        func check(_ id: String, _ current: SnapshotIdentity<Int> = original, task: Int = 14, revision: Int = revision) -> Bool {
            slot.check(id, task: task, revision: revision) { $0 == current }
        }
        publish("a")
        precondition(check("a") && check("a")) // no acquisition or one-shot consumption
        precondition(!check("a", task: 15) && !check("a", revision: revision + 1))
        publish("b")
        precondition(!check("a") && check("b"))
        for identity in [anotherWindow, anotherScope, anotherFocus] {
            publish("changed")
            precondition(!check("changed", identity) && !check("changed"))
        }
        publish("pending")
        precondition(!slot.check("pending", task: 14, revision: revision) { _ in slot.expire(); return true })
        let old = slot.expire()
        publish("newer")
        slot.publish("old", task: 14, revision: revision, identity: original, generation: old)
        precondition(!check("old") && check("newer"))
        safety.intervened()
        precondition(!check("newer", revision: safety.permission(14)!))
        precondition(!safety.looked(14, revision: revision) && safety.needsLook)
    }

    static func strictAX() throws {
        final class Fake {
            // Same process, two windows. A's focus, unnamed button with a
            // child label, and sheet are all distinct from B's handles.
            var front = 1, secure = false, generation = 4, trace: [String] = [], transitions = [1]
            var parent = [2: 1, 3: 2, 4: 2, 5: 4, 6: 1, 7: 6, 11: 10, 12: 11]
            var windowOverride: [Int: Int] = [:]
            var kids = [1: [2], 2: [3, 4], 4: [5], 6: [7], 10: [11], 11: [12]]
            var sheets = [6], moveOnSheet = false, forceFocus: Int?, leaveA = false, secureOnValue = false
            var moveOnLabel = false, secureField: Int?
            let roles = [1: "AXWindow", 2: "AXGroup", 3: "AXTextField", 4: "AXButton", 5: "AXStaticText",
                         6: "AXSheet", 7: "AXStaticText", 10: "AXWindow", 11: "AXTextField", 12: "AXStaticText"]
            func switchTo(_ window: Int) { front = window; transitions.append(window) }
            var source: StrictAXSource<Int> {
                StrictAXSource(available: { !self.secure }, focusedWindow: {
                    self.trace.append("focusWindow=\(self.front)"); return self.front
                }, focus: {
                    let focus = self.forceFocus ?? (self.front == 1 ? 3 : 11)
                    self.trace.append("focus=\(focus)"); return focus
                }, owns: { self.roles[$0] != nil }, parent: {
                    self.trace.append("parent:\($0)"); return self.parent[$0]
                }, enclosingWindow: { node in
                    self.windowOverride[node] ?? (node < 10 ? 1 : 10)
                }, subrole: { self.secureField == $0 ? "AXSecureTextField" : nil }, role: { self.roles[$0] },
                text: { node, key in
                    self.trace.append("text:\(node):\(key)@\(self.front)")
                    if self.secureOnValue, node == 3, key == "AXValue" { self.secure = true }
                    if self.moveOnLabel, node == 5, key == "AXValue" { self.parent[5] = 10 }
                    switch (node, key) {
                    case (1, "AXTitle"), (10, "AXTitle"): return "same title"
                    case (3, "AXValue"): return "A focus"
                    case (5, "AXValue"): return "A child label"
                    case (6, "AXTitle"): return "A sheet"
                    case (7, "AXValue"): return "A sheet child"
                    case (11, "AXValue"), (12, "AXValue"): return "B private"
                    default: return nil
                    }
                }, flag: { node, key in
                    self.trace.append("flag:\(node):\(key)@\(self.front)"); return nil
                }, children: { node, key, limit, recheck in
                    self.trace.append("children:\(node):\(key)@\(self.front)")
                    if self.moveOnSheet, key == "AXSheets" { self.switchTo(10) }
                    if self.moveOnSheet, !self.leaveA, node == 5, key == "AXChildren" { self.switchTo(1) }
                    try recheck()
                    let list = key == "AXSheets" ? self.sheets : self.kids[node, default: []]
                    return (Array(list.prefix(limit)), list.count <= limit)
                })
            }
            var content: [String] { trace.filter { $0.hasPrefix("text:") || $0.hasPrefix("children:") || $0.hasPrefix("flag:") } }
            func walk(_ span: StrictSpan<Int>) -> StrictAXWalk<Int> {
                StrictAXWalk(span, source: source, current: { self.generation == 4 })
            }
        }
        let window = StrictSpan(window: 1, root: 1, focusPolicy: .window)
        let subtree = StrictSpan(window: 1, root: 2, focusPolicy: .subtree(role: "AXGroup"))
        let fake = Fake(); fake.moveOnSheet = true
        let acquired = try fake.walk(window).collect { "Owner" }
        let lines = acquired.exposed.map { acquired.rows[$0].line }
        precondition(acquired.reasons.isEmpty && acquired.header == "app: Owner\nwindow: same title\n")
        precondition(acquired.rows.map(\.element) == [3, 6, 7, 4] && lines == [
            "textfield value=\"A focus\" focused", "sheet \"A sheet\"", "text \"A sheet child\"", "button \"A child label\""])
        precondition(fake.transitions == [1, 10, 1] && !fake.trace.contains("focus=11"))
        precondition(["text:3:AXValue@1", "children:1:AXSheets@1", "text:6:AXTitle@10", "children:6:AXChildren@10",
                      "children:1:AXChildren@10", "children:4:AXChildren@10", "text:5:AXValue@10"].allSatisfy { fake.content.contains($0) })
        precondition(fake.content.allSatisfy { Int($0.split(separator: ":")[1])! < 10 })
        print("Strict AX A→B→A: focus=3, AXSheets@1, sheet=6/child=7 and AXChildren=1,4/label=5 while B is current; rows=[3,6,7,4], zero B content")

        let small = Fake()
        let scoped = try small.walk(subtree).collect { preconditionFailure("subtree queried app header") }
        precondition(scoped.reasons.isEmpty && scoped.header == "targetPath: Focus / AXGroup\n")
        precondition(scoped.rows.map(\.element) == [3, 4])
        precondition(small.content.allSatisfy { (2...5).contains(Int($0.split(separator: ":")[1])!) && !$0.contains("AXSheets") })
        try small.walk(subtree).validate(scoped.witness)

        // Each failed acquisition leaves no returned stage (no text, capture
        // metadata or action IDs). An out-of-span handle may be inspected for
        // identity links, but never becomes a content target.
        for mode in 0..<9 {
            let bad = Fake()
            switch mode {
            case 0: bad.front = 10
            case 1: bad.forceFocus = 11
            case 2: bad.kids[2]?.append(12)
            case 3: bad.sheets = [12]
            case 4: bad.moveOnLabel = true
            case 5: bad.secureOnValue = true
            case 6: bad.generation += 1
            case 7: bad.moveOnSheet = true; bad.leaveA = true
            default: bad.secureField = 3
            }
            precondition((try? bad.walk(window).collect { "Owner" }) == nil, "unexpected stage \(mode)")
            precondition(bad.content.allSatisfy { Int($0.split(separator: ":")[1])! < 10 })
            if [0, 1, 6, 8].contains(mode) { precondition(bad.content.isEmpty) }
        }
        // Delivery performs identity reads only. Reparent a used label within
        // A, detach the subtree, move focus, enter secure input or expire the
        // generation after collection: no release of the staged payload.
        for mode in 0..<6 {
            let delayed = Fake(), span = mode == 1 ? subtree : window
            let staged = try delayed.walk(span).collect { "Owner" }
            delayed.trace = []
            switch mode {
            case 0: delayed.parent[5] = 6
            case 1: delayed.parent[2] = 10
            case 2: delayed.forceFocus = 4
            case 3: delayed.secure = true
            case 4: delayed.generation += 1
            default: delayed.windowOverride[5] = 10
            }
            precondition((try? delayed.walk(span).validate(staged.witness)) == nil && delayed.content.isEmpty)
        }

        // Real ID cache type: staging/abandoning does not expose the number,
        // and a later observation cannot recycle a possibly published ID.
        var active = Versions<Int>()
        let old = active.add([10], name: String.init).first!
        active.forget()
        var tentative = active
        let fresh = tentative.add(acquired.rows.map(\.element), name: String.init).map(String.init)
        active.reserveNumbers(from: tentative)
        precondition((try? active.element(String(old))) == nil && fresh.allSatisfy { (try? active.element($0)) == nil })
        precondition(Set(fresh).isDisjoint(with: active.add([11], name: String.init).map(String.init)))

        let safety = Safety(), task = 18
        safety.prepare(); safety.target = 42; safety.begin(task)
        let epoch = safety.keyboardTargetEpoch
        func reserve() -> Safety.ResumePermit? { safety.reserveResume(task: task, pid: 42, epoch: epoch, scope: 4) }
        precondition(reserve() == nil)
        precondition(safety.setPaused(true, task: task))
        let permit = reserve()!
        precondition(safety.permission(task) == nil && !safety.setPaused(false, task: task))
        precondition(reserve() == nil && !safety.beginResumePublication(permit))
        precondition(safety.beginResume(permit) && !safety.beginResume(permit))
        precondition(safety.beginResumePublication(permit) && !safety.beginResumePublication(permit))
        precondition(!safety.commitResume(permit) { _ in preconditionFailure("installed before publication") })
        safety.cancelResume(permit)
        precondition(!safety.endResumePublication(permit) && safety.permission(task) == nil && reserve() == nil)
        safety.intervened()
        let next = reserve()!
        precondition(safety.beginResume(next) && safety.beginResumePublication(next) && safety.endResumePublication(next))
        precondition(!safety.endResumePublication(next) && safety.permission(task) == nil)
        var installedRevision: Int?
        precondition(safety.commitResume(next) { installedRevision = $0; return true })
        precondition(installedRevision != nil && safety.permission(task) == installedRevision && !safety.needsLook)
        precondition(!safety.commitResume(next) { _ in preconditionFailure("duplicate install") })
        safety.block()
        precondition(reserve() == nil)
        print("Strict AX positive window/subtree; 9 acquisition and 6 delivery failures; one-shot paused read/publication/commit passed")
    }

    static func transcriptIdentity() throws {
        // Fixture handles stand in for AX equality, not for labels or display IDs.
        struct Row: Hashable { let element: Int; let label: String }
        typealias AX = TranscriptAXNode<Int>
        let composer = Row(element: 9, label: "draft"), edited = Row(element: 9, label: "changed draft")
        let initial = [composer, Row(element: 10, label: "older"), Row(element: 11, label: "tail")]
        let appended = [edited] + initial.dropFirst() + [Row(element: 12, label: "new")]
        var versions = Versions<Row>(), tokens = TranscriptTokens<Int>(nodeLimit: 7)

        func tree(_ rows: [Row], window: Int = 100, log: Int = 200, role: String = "AXGroup",
                  subrole: String = "AXApplicationLog") -> [Int: AX] {
            var nodes: [Int: AX] = [
                window: AX(parent: nil, window: nil, children: [log, composer.element], complete: true, role: "AXWindow", subrole: ""),
                log: AX(parent: window, window: window, children: rows.dropFirst().map(\.element), complete: true, role: role, subrole: subrole),
                composer.element: AX(parent: window, window: window, children: [], complete: true, role: "AXTextArea", subrole: ""),
            ]
            for row in rows.dropFirst() {
                nodes[row.element] = AX(parent: log, window: window, children: [], complete: true, role: "AXStaticText", subrole: "")
            }
            return nodes
        }

        func read(_ rows: [Row], task: Int = 1, window: Int = 100, log: Int = 200) -> (ids: [Int], identity: TranscriptIdentity) {
            tokens.observe(task: task, window: window, root: window)
            let ids = versions.add(rows, name: \.label)
            let mapped = zip(ids, rows).map { (id: Optional($0.0), element: $0.1.element) }
            let proof = TranscriptScope.prove(window: window, nodes: tree(rows, window: window, log: log))
            return (ids, tokens.identity(window: window, root: window, transcript: proof, rows: mapped)!)
        }

        let before = read(initial)
        versions.invalidate() // ordinary post-action invalidation
        let composerOnly = read([edited] + initial.dropFirst())
        precondition(composerOnly.ids[2] != before.ids[2])
        precondition(composerOnly.identity.scope == before.identity.scope)
        precondition(composerOnly.identity.scopeRows.compactMap { composerOnly.identity.rows[$0] }
                     == before.identity.scopeRows.compactMap { before.identity.rows[$0] })
        let after = read(appended)
        precondition(composerOnly.ids[2] != after.ids[2]) // real Versions renumbers the older tail on append
        precondition(after.identity.rows[String(before.ids[2])] == nil)
        precondition(before.identity.window == after.identity.window)
        precondition(before.identity.scope == after.identity.scope)
        precondition(before.identity.scopeRows == before.ids.dropFirst().map(String.init))
        precondition(after.identity.scopeRows == after.ids.dropFirst().map(String.init))
        for i in initial.indices {
            precondition(before.identity.rows[String(before.ids[i])] == after.identity.rows[String(after.ids[i])])
        }
        precondition(Set(Array(after.identity.rows.values) + [after.identity.window, after.identity.scope]).count == appended.count + 2)
        let wire = CaptureInfo(cutReasons: [], transcriptIdentity: after.identity).ipc
        let payload = wire["transcriptIdentity"] as? [String: Any]
        precondition(payload?["window"] as? String == after.identity.window)
        precondition(payload?["rows"] as? [String: String] == after.identity.rows)
        precondition(payload?["scope"] as? String == after.identity.scope)
        precondition(payload?["scopeRows"] as? [String] == after.identity.scopeRows)
        precondition(payload?["hiddenRows"] as? [String] == after.identity.hiddenRows)
        _ = try JSONSerialization.data(withJSONObject: wire)
        precondition(CaptureInfo(cutReasons: ["byteBudget"], transcriptIdentity: after.identity).ipc["transcriptIdentity"] == nil)
        precondition(CaptureInfo(cutReasons: []).ipc["transcriptIdentity"] == nil)

        let replacedRows = [composer, initial[1], Row(element: 13, label: initial[2].label), appended[3]]
        let replaced = read(replacedRows)
        precondition(replaced.identity.window == before.identity.window)
        precondition(replaced.identity.rows[String(replaced.ids[2])] != before.identity.rows[String(before.ids[2])])
        precondition(replaced.identity.rows[String(replaced.ids[1])] == before.identity.rows[String(before.ids[1])])
        // Both logs show the same title but only the native handle binds the scope.
        var titleTokens = TranscriptTokens<Int>(nodeLimit: 7)
        titleTokens.observe(task: 1, window: 100, root: 100)
        func titledLog(_ log: Int) -> TranscriptIdentity {
            let display = [Row(element: log, label: "Conversation")] + replacedRows
            let ids = versions.add(display, name: \.label)
            let proof = TranscriptScope.prove(window: 100, nodes: tree(replacedRows, log: log))
            let result = titleTokens.identity(window: 100, root: 100, transcript: proof,
                                              rows: zip(ids, display).map { ($0.0, $0.1.element) })!
            precondition(result.scopeRows == ids.dropFirst(2).map(String.init)) // neither the log itself nor the composer
            return result
        }
        let namedLog = titledLog(200)
        let replacedLog = titledLog(201)
        precondition(namedLog.window == replacedLog.window && namedLog.scope != replacedLog.scope)

        let native = tree(initial, role: "AXLog", subrole: "")
        precondition(TranscriptScope.prove(window: 100, nodes: native) != nil)
        precondition(TranscriptScope.prove(window: 100, nodes: tree(initial, subrole: "")) == nil)
        var secondLog = native
        secondLog[100] = AX(parent: nil, window: nil, children: [200, 9, 201], complete: true, role: "AXWindow", subrole: "")
        secondLog[201] = AX(parent: 100, window: 100, children: [], complete: true, role: "AXLog", subrole: "")
        precondition(TranscriptScope.prove(window: 100, nodes: secondLog) == nil)
        var detached = native
        detached[99] = AX(parent: nil, window: nil, children: [], complete: true, role: "AXButton", subrole: "")
        precondition(TranscriptScope.prove(window: 100, nodes: detached) == nil)
        for (parent, owner, complete): (Int?, Int?, Bool) in [(nil, 100, true), (9, 100, true), (200, 99, true), (200, 100, false)] {
            var bad = native
            bad[10] = AX(parent: parent, window: owner, children: [], complete: complete, role: "AXStaticText", subrole: "")
            precondition(TranscriptScope.prove(window: 100, nodes: bad) == nil)
        }

        // Unknown identity, either kind of duplicate, and overflow all decline
        // the whole map; none evicts or changes a previously known row token.
        let proof = TranscriptScope.prove(window: 100, nodes: tree(initial + [Row(element: 14, label: "overflow")]))
        precondition(proof != nil)
        for bad: [(id: Int?, element: Int)] in [[], [(nil, 10)], [(1, 10), (1, 11)], [(1, 10), (2, 10)], [(1, 99)], [(1, 14)]] {
            precondition(tokens.identity(window: 100, root: 100, transcript: proof, rows: bad) == nil)
        }
        precondition(tokens.identity(window: 999, root: 100, transcript: proof, rows: [(1, 10)]) == nil)
        precondition(tokens.identity(window: 100, root: 100, transcript: nil, rows: [(1, 10)]) == nil)
        let again = read(initial)
        precondition(again.identity.rows[String(again.ids[2])] == before.identity.rows[String(before.ids[2])])

        func checkReset(_ new: TranscriptIdentity, _ previous: TranscriptIdentity) {
            precondition(new.window != previous.window)
            precondition(new.scope != previous.scope)
            precondition(Set(new.hiddenRows).union(new.rows.values).isDisjoint(with: Set(previous.hiddenRows).union(previous.rows.values)))
        }
        let newWindow = read(initial, window: 101).identity
        checkReset(newWindow, again.identity)
        tokens.observe(task: nil, window: 101, root: 102)
        let newRoot = read(initial, window: 101).identity
        checkReset(newRoot, newWindow)
        let newTask = read(initial, task: 2, window: 101).identity
        checkReset(newTask, newRoot)
        tokens.observe(task: nil, window: 103, root: 103) // a non-lease read still sees a scope change
        let back = read(initial, task: 2, window: 101).identity
        checkReset(back, newTask)
        tokens.reset() // explicit target/scope change
        checkReset(read(initial, task: 2, window: 101).identity, back)
    }

    static func transcriptHiddenRows() {
        typealias AX = TranscriptAXNode<Int>
        let window = 100, log = 200, button = 300, priorMessage = 400, hello = 401, newMessage = 402, spacer = 500, extra = 501
        var tokens = TranscriptTokens<Int>(nodeLimit: 7), versions = Versions<Int>()
        tokens.observe(task: 1, window: window, root: window)

        func tree(reparented: Bool, extraChild: Bool = false) -> [Int: AX] {
            func node(_ role: String, parent: Int? = nil, children: [Int] = []) -> AX {
                AX(parent: parent, window: parent == nil ? nil : window, children: children, complete: true, role: role, subrole: "")
            }
            var nodes = [
                window: node("AXWindow", children: [log, button]),
                log: node("AXLog", parent: window, children: [priorMessage, spacer] + (reparented ? [hello, newMessage] : []) + (extraChild ? [extra] : [])),
                button: node("AXButton", parent: window, children: reparented ? [] : [hello]),
                priorMessage: node("AXStaticText", parent: log),
                hello: node("AXStaticText", parent: reparented ? log : button), // same AX node: “You: hello”
                spacer: node("AXGroup", parent: log),
            ]
            if reparented { nodes[newMessage] = node("AXStaticText", parent: log) }
            if extraChild { nodes[extra] = node("AXGroup", parent: log) }
            return nodes
        }

        func read(_ nodes: [Int: AX]) -> (ids: [Int: String], identity: TranscriptIdentity?) {
            // The capture visits descendants even when its named-row rule suppresses
            // a static text line. Exercise that same rule over both AX trees.
            var displayed: [Int] = []
            func walk(_ element: Int, insideNamed: Bool) {
                let node = nodes[element]!, isText = node.role == "AXStaticText"
                let shows = (isText || node.role == "AXButton")
                    && Screen.showsNestedRow(isText: isText, insideNamed: insideNamed, priority: .ordinary)
                if shows { displayed.append(element) }
                for child in node.children { walk(child, insideNamed: insideNamed || shows) }
            }
            walk(window, insideNamed: false)
            let ids = versions.add(displayed, name: { $0 == hello ? "You: hello" : String($0) })
            let proof = TranscriptScope.prove(window: window, nodes: nodes)
            let identity = tokens.identity(window: window, root: window, transcript: proof, rows: zip(ids, displayed).map { ($0.0, $0.1) })
            return (Dictionary(uniqueKeysWithValues: zip(displayed, ids.map(String.init))), identity)
        }

        let baseline = read(tree(reparented: false)), before = baseline.identity!
        precondition(baseline.ids[hello] == nil && before.scopeRows == [baseline.ids[priorMessage]!])
        precondition(before.hiddenRows.count == 4) // window, log, spacer, and suppressed text under the button
        let inventory = Set(before.hiddenRows).union(before.rows.values)
        precondition(inventory.count == 6 && !inventory.contains(before.window) && !inventory.contains(before.scope))

        versions.invalidate()
        let following = read(tree(reparented: true)), after = following.identity!
        let helloToken = after.rows[following.ids[hello]!]!, newToken = after.rows[following.ids[newMessage]!]!
        precondition(before.window == after.window && before.scope == after.scope)
        precondition(after.scopeRows == [priorMessage, hello, newMessage].map { following.ids[$0]! })
        precondition(before.hiddenRows.contains(helloToken) && !after.hiddenRows.contains(helloToken))
        precondition(!inventory.contains(newToken))
        precondition(Set(after.hiddenRows).isDisjoint(with: after.rows.values))
        precondition(Set(after.hiddenRows).union(after.rows.values) == inventory.union([newToken]))

        // A hidden addition can overflow even with no change in displayed rows:
        // both a full current tree and cumulative identities consume the bound.
        precondition(read(tree(reparented: true, extraChild: true)).identity == nil)
        precondition(read(tree(reparented: false, extraChild: true)).identity == nil)
        var ambiguous = tree(reparented: false)
        ambiguous[spacer] = AX(parent: log, window: window, children: [], complete: true, role: "AXLog", subrole: "")
        precondition(read(ambiguous).identity == nil)
        let back = read(tree(reparented: false)).identity!
        precondition(back.hiddenRows == before.hiddenRows && back.scope == before.scope)
    }

    static func keyTiming() throws {
        let malformed: [[String: Any]] = [
            [:], ["keys": []], ["keys": [], "leadingWaitMs": 0], ["keys": ["a"], "leadingWaitMs": -1],
            ["keys": ["a"], "leadingWaitMs": true], ["keys": ["a"], "leadingWaitMs": "1"],
            ["keys": ["a"], "leadingWaitMs": 1.5], ["keys": ["a"], "leadingWaitMs": NSNull()],
            ["keys": ["a"], "holds": []], ["keys": ["a"], "waits": [true]], ["keys": ["a"], "waits": [1, 2]],
            ["keys": ["a"], "holds": [3_001]], ["keys": ["a"], "waits": [10_001]],
            ["keys": ["a"], "leadingWaitMs": 1, "holds": [3_000], "waits": [7_000]],
            ["keys": ["a", "b"], "waits": [5_001, 5_000]], ["keys": Array(repeating: "a", count: 61)],
            ["keys": ["a", "wait@300"]], ["keys": ["cmd+shift+a"]], ["keys": ["shift+shift+a"]], ["keys": ["esc"]],
        ]
        for args in malformed { precondition((try? KeyPlan("press_keys", args)) == nil) }
        let limit = try KeyPlan("press_keys", ["keys": Array(repeating: "a", count: 60), "leadingWaitMs": 10_000])
        precondition(limit.steps.count == 60 && limit.explicit == 10_000)
        let wire = try JSONSerialization.jsonObject(with: Data("{\"keys\":[],\"leadingWaitMs\":1.0}".utf8)) as! [String: Any]
        precondition((try? KeyPlan("press_keys", wire)) == nil)

        // The real standalone path must not ask for accessibility, focus, tap
        // readiness, or a target. The fake sleeper advances without real time.
        let actions = Actions(), task = 70
        try actions.beginTask(task, focusOnly: false, game: false)
        actions.safety.prepare(); actions.safety.begin(task)
        actions.tapWorks = { preconditionFailure("wait-only reached input setup") }
        actions.chatIsKey = { preconditionFailure("wait-only queried focus") }
        actions.releaseFocus = { preconditionFailure("wait-only tried to release focus") }
        var now: UInt64 = 0
        actions.keyClock = .init(now: { now }, sleep: { now += $0 })
        let standalone: [String: Any] = ["keys": [String](), "leadingWaitMs": 95]
        let description = actions.run("describe", standalone.merging(["tool": "press_keys"]) { _, new in new }, task: task)
        let info = description["info"] as? [String: Any]
        precondition(description["ok"] as? Bool == true && (info?["app"] as? [String: String])?["name"] == "Wait")
        precondition(info?["focus"] == nil && info?["window"] == nil && actions.screen.target == nil)
        let result = actions.run("press_keys", standalone, task: task)
        precondition(result["ok"] as? Bool == true && result["screen"] == nil && now == 95_000_000)
        for args in malformed { precondition(actions.run("press_keys", args, task: task)["ok"] as? Bool == false) }
        let bound: [String: Any] = ["_draftToken": "fixture", "_submitBeforeMs": 2_000, "key": "enter"]
        precondition(KeyPlan.bound("press_key", bound) != nil)
        for timing: [String: Any] in [["leadingWaitMs": 1], ["holds": [1]], ["waits": [1]], ["waits": [true]]] {
            for tool in ["press_key", "press_keys"] {
                var args = bound.merging(timing) { _, new in new }
                if tool == "press_keys" { args["key"] = nil; args["keys"] = ["enter"] }
                let dispatch = SubmissionDispatch()
                let denied = actions.run(tool, args, task: task, submission: dispatch, now: { 1_999 })
                precondition(denied["submissionDispatch"] as? String == "not_dispatched" && !dispatch.attempted && !dispatch.beganEffect)
            }
        }
        actions.keyClock = .init(now: { now }, sleep: { now += $0; actions.safety.block() })
        let cancelled = actions.run("press_keys", standalone, task: task)
        precondition(cancelled["ok"] as? Bool == false && now == 125_000_000)

        let plan = try KeyPlan("press_keys", ["keys": ["a", "b"], "leadingWaitMs": 75, "holds": [45, 0], "waits": [90, 65]])
        enum Change { case none, focus, window, retarget, draft, stopped, intervention, sleepOverrun, checkOverrun, stalled }
        func run(_ change: Change, at ms: UInt64) -> (log: [String], now: UInt64, ok: Bool) {
            let guardState = Safety()
            guardState.prepare(); guardState.begin(task); guardState.target = 11
            let revision = guardState.permission(task), target = guardState.keyboardTargetEpoch
            var window = 1, focus = 1, now: UInt64 = 0, log: [String] = []
            let scheduler = TimedKeyOwnership.Scheduler { _, _, _ in { } }
            let ownership = TimedKeyOwnership(scheduler: scheduler, valid: {
                guardState.permission(task) == revision && guardState.keyboardTargetEpoch == target && !guardState.needsLook
            }, admit: { effect in
                guardState.publishKey(task: task, revision: revision!, epoch: target, pid: 11, effect)
            })
            var timing = KeyTiming(plan, clock: .init(now: { now }, sleep: { duration in
                if change == .stalled { return }
                now += duration
                guard now / 1_000_000 >= ms else { return }
                switch change {
                case .focus: focus = 2
                case .window: window = 2
                case .retarget: _ = guardState.retarget(12, task); _ = guardState.retarget(11, task)
                case .draft: _ = guardState.setDraft(true, task: task)
                case .stopped: guardState.block()
                case .intervention: guardState.intervened()
                case .sleepOverrun: now += 100_000_000_000
                default: break
                }
            }))
            func check() throws {
                if change == .checkOverrun, now / 1_000_000 >= ms { now += 100_000_000_000 }
                guard guardState.permission(task) == revision, guardState.keyboardTargetEpoch == target,
                      !guardState.needsLook, focus == 1, window == 1 else { throw Failure("Changed") }
            }
            do {
                try timing.wait(plan.leading, check: check)
                try timing.keys(plan, ownership: ownership, check: check, prepare: { step, _ in
                    ({ log.append("down \(step.combo)@\(now / 1_000_000)") }, { log.append("up \(step.combo)@\(now / 1_000_000)") })
                })
                return (log, now / 1_000_000, true)
            } catch { return (log, now / 1_000_000, false) }
        }
        let normal = run(.none, at: 0)
        precondition(normal.ok && normal.now == 315 && normal.log == ["down a@75", "up a@120", "down b@250", "up b@250"])
        for change in [Change.focus, .window, .retarget, .draft, .stopped, .intervention] {
            let leading = run(change, at: 50), hold = run(change, at: 95), between = run(change, at: 145), trailing = run(change, at: 280)
            precondition(!leading.ok && leading.log.isEmpty)
            precondition(!hold.ok && hold.log == ["down a@75", "up a@105"])
            precondition(!between.ok && between.log == Array(normal.log.prefix(2)))
            precondition(!trailing.ok && trailing.log == normal.log)
        }
        for change in [Change.sleepOverrun, .checkOverrun, .stalled] {
            let failed = run(change, at: 50)
            precondition(!failed.ok && failed.log.isEmpty)
        }
        let overrunWhileHeld = run(.sleepOverrun, at: 95)
        precondition(!overrunWhileHeld.ok && overrunWhileHeld.log == ["down a@75", "up a@100105"])
    }

    static func keyWatchdog() throws {
        precondition(TimedKeyState.available(hidKey: false, combinedKey: false, hidFlags: [], combinedFlags: []))
        precondition(!TimedKeyState.available(hidKey: true, combinedKey: false, hidFlags: [], combinedFlags: []))
        precondition(!TimedKeyState.available(hidKey: false, combinedKey: true, hidFlags: [], combinedFlags: []))
        for flag: CGEventFlags in [.maskCommand, .maskControl, .maskAlternate, .maskShift] {
            precondition(!TimedKeyState.available(hidKey: false, combinedKey: false, hidFlags: flag, combinedFlags: []))
            precondition(!TimedKeyState.available(hidKey: false, combinedKey: false, hidFlags: [], combinedFlags: flag))
        }
        final class Log: @unchecked Sendable {
            private let lock = NSLock()
            private var events: [String] = []
            func add(_ value: String) { lock.lock(); events.append(value); lock.unlock() }
            var snapshot: [String] { lock.lock(); defer { lock.unlock() }; return events }
        }
        final class Timer: @unchecked Sendable {
            private let lock = NSLock()
            private var poll: (() -> Void)?, expire: (() -> Void)?
            private(set) var maxHold = 0
            func arm(_ hold: Int, _ poll: @escaping () -> Void, _ expire: @escaping () -> Void) -> () -> Void {
                lock.lock(); maxHold = hold; self.poll = poll; self.expire = expire; lock.unlock()
                return { }
            }
            func fire(_ deadline: Bool) {
                lock.lock(); let action = deadline ? expire : poll; lock.unlock()
                action?()
            }
        }
        let plan = try KeyPlan("press_keys", ["keys": ["shift+cmd+a", "b"], "holds": [300, 0]])
        for stop in [false, true] {
            let safety = Safety(), task = 71
            safety.prepare(); safety.begin(task); safety.target = 9
            let revision = safety.permission(task)!, epoch = safety.keyboardTargetEpoch
            let timer = Timer(), log = Log(), blocked = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0), finished = DispatchSemaphore(value: 0)
            let ownership = TimedKeyOwnership(scheduler: .init(arm: timer.arm), valid: {
                safety.permission(task) == revision && safety.keyboardTargetEpoch == epoch && !safety.needsLook
            }, admit: { safety.publishKey(task: task, revision: revision, epoch: epoch, pid: 9, $0) })
            DispatchQueue.global().async {
                var time: UInt64 = 0
                var timing = KeyTiming(plan, clock: .init(now: { time }, sleep: { time += $0 }))
                do {
                    try timing.keys(plan, ownership: ownership, check: {
                        if log.snapshot.contains("down shift+cmd+a") {
                            blocked.signal(); _ = resume.wait(timeout: .now() + 5)
                        }
                    }, prepare: { step, _ in
                        ({ log.add("down \(step.combo)") }, { log.add("up \(step.combo)") })
                    })
                    log.add("unexpected success")
                } catch { log.add("stopped") }
                finished.signal()
            }
            precondition(blocked.wait(timeout: .now() + 5) == .success)
            precondition(log.snapshot == ["down shift+cmd+a"] && timer.maxHold == 400)
            if stop { safety.block() }
            timer.fire(!stop) // deadline or independent stop poll, while AX guard is blocked
            precondition(log.snapshot == ["down shift+cmd+a", "up shift+cmd+a"])
            timer.fire(true); timer.fire(false); ownership.cancel()
            precondition(log.snapshot == ["down shift+cmd+a", "up shift+cmd+a"])
            resume.signal()
            precondition(finished.wait(timeout: .now() + 5) == .success)
            precondition(log.snapshot == ["down shift+cmd+a", "up shift+cmd+a", "stopped"])
        }

        // Stop before publication, including the interval after the preceding
        // guard but before the safety-serialized admission, posts no down/up.
        let safety = Safety(), task = 72, timer = Timer(), log = Log()
        safety.prepare(); safety.begin(task); safety.target = 8
        let revision = safety.permission(task)!, epoch = safety.keyboardTargetEpoch
        let ownership = TimedKeyOwnership(scheduler: .init(arm: timer.arm), valid: {
            safety.permission(task) == revision && safety.keyboardTargetEpoch == epoch && !safety.needsLook
        }, admit: { effect in
            safety.block()
            return safety.publishKey(task: task, revision: revision, epoch: epoch, pid: 8, effect)
        })
        precondition((try? ownership.post(hold: 300, down: { log.add("down") }, up: { log.add("up") })) == nil)
        timer.fire(true); ownership.cancel()
        precondition(log.snapshot.isEmpty)

        // A concurrent cancel waits until publication completes and releases
        // exactly that owned key; it cannot allow a subsequent down.
        let entered = DispatchSemaphore(value: 0), unblock = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0), cancelled = DispatchSemaphore(value: 0), raceLog = Log(), raceTimer = Timer()
        let race = TimedKeyOwnership(scheduler: .init(arm: raceTimer.arm), valid: { true }, admit: { effect in effect(); return true })
        DispatchQueue.global().async {
            try? race.post(hold: 300, down: { raceLog.add("down"); entered.signal(); _ = unblock.wait(timeout: .now() + 5) }, up: { raceLog.add("up") })
            done.signal()
        }
        precondition(entered.wait(timeout: .now() + 5) == .success)
        DispatchQueue.global().async { race.cancel(); cancelled.signal() }
        unblock.signal()
        precondition(done.wait(timeout: .now() + 5) == .success && cancelled.wait(timeout: .now() + 5) == .success)
        raceTimer.fire(true); race.release()
        precondition(raceLog.snapshot == ["down", "up"])
        precondition((try? race.post(hold: 0, down: { raceLog.add("down2") }, up: { raceLog.add("up2") })) == nil)
        precondition(raceLog.snapshot == ["down", "up"])
    }

    static func main() throws {
        if CommandLine.arguments.dropFirst().elementsEqual(["--strict-ax"]) {
            captureBudget()
            wholeCaptureFields()
            snapshotLease()
            try strictAX()
            print("Scoped budget, whole-field and snapshot regressions passed")
            return
        }
        captureBudget()
        wholeCaptureFields()
        snapshotLease()
        try transcriptIdentity()
        transcriptHiddenRows()
        try keyTiming()
        try keyWatchdog()
        func composer(_ window: Int = 1, _ field: Int = 2, revision: Int = 3, scope: Int = 4) -> ComposerIdentity<Int> {
            ComposerIdentity(window: window, field: field, pid: 42, task: 7, revision: revision, scope: scope, role: "AXTextArea")
        }
        let original = composer(), body = "draft é"
        func verified() -> DraftBinding<Int> {
            DraftBinding(before: original, after: original, requested: body, actual: body)!
        }
        for changed in [composer(5), composer(1, 6), composer(revision: 8), composer(scope: 9)] {
            precondition(DraftBinding(before: original, after: changed, requested: body, actual: body) == nil)
            var binding = verified()
            precondition(!binding.consume(binding.token, at: changed, actual: body))
            precondition(!binding.consume(binding.token, at: original, actual: body))
        }
        for value: String? in [nil, "", "changed", body + " ", "draft e\u{301}"] {
            precondition(DraftBinding(before: original, after: original, requested: body, actual: value) == nil)
            var binding = verified()
            precondition(!binding.consume(binding.token, at: original, actual: value))
        }
        var binding = verified(), wrong = verified()
        precondition(!binding.token.isEmpty && binding.token != wrong.token)
        precondition(!wrong.consume(binding.token, at: original, actual: body))
        precondition(binding.consume(binding.token, at: original, actual: body))
        precondition(!binding.consume(binding.token, at: original, actual: body))

        // A stays focused with the exact approved text, but Send belongs to B.
        let other = composer(original.window, 6)
        let sendB = (owner: other, role: "AXButton", label: "Send", enabled: true)
        precondition(sendB.owner.pid == original.pid && sendB.owner.window == original.window)
        precondition(sendB.owner.field != original.field)
        var pending: DraftBinding<Int>? = verified()
        let token = pending!.token
        precondition(DraftBinding.takeForSubmission(&pending, tool: "click") == nil)
        precondition(pending == nil)
        for tool in ["press_key", "press_keys"] {
            var replay = DraftBinding.takeForSubmission(&pending, tool: tool)
            precondition(replay?.consume(token, at: original, actual: body) == nil)
            pending = verified()
            var fresh = DraftBinding.takeForSubmission(&pending, tool: tool)!
            precondition(pending == nil && fresh.consume(fresh.token, at: original, actual: body))
        }
        let actions = Actions(), safety = actions.safety
        safety.prepare(); safety.begin(11)
        let revision = safety.permission(11)
        precondition(revision != nil && !safety.setPaused(true, task: 12))
        precondition(safety.setDraft(true, task: 11) && !safety.setPaused(false, task: 11))
        precondition(safety.permission(11) == nil && !safety.retarget(1, 11))
        precondition(safety.setDraft(false, task: 11) && safety.setPaused(false, task: 11))
        precondition(safety.permission(11) != revision && safety.needsLook)
        precondition(safety.typedExternally(task: 11) && safety.isPaused(11))
        safety.block(); safety.prepare(); safety.begin(12)
        precondition(!safety.hasDraft && !safety.setDraft(true, task: 11))
        try actions.beginTask(12, focusOnly: false, game: false)
        safety.intervened()
        let validation = actions.run("look", ["_checkSnapshot": "missing"], task: 12)
        precondition(validation["ok"] as? Bool == false && validation["screen"] == nil && validation["capture"] == nil && safety.needsLook)
        precondition(safety.looked(12, revision: safety.permission(12)!))
        for candidate: Any in [token, NSNull()] {
            let result = actions.run("click", ["_draftToken": candidate, "element": "send-B"], task: 12)
            precondition(result["ok"] as? Bool == false && result["submissionDispatch"] as? String == "not_dispatched")
        }
        for tool in ["press_key", "press_keys", "click"] {
            let result = actions.run(tool, ["_draftToken": binding.token], task: 12)
            precondition(result["ok"] as? Bool == false && result["submissionDispatch"] as? String == "not_dispatched" && result["draftToken"] == nil)
        }
        let args: [String: Any] = ["_draftToken": token, "_submitBeforeMs": 2_000, "key": "enter"]
        let expired = SubmissionDispatch()
        precondition(actions.run("press_key", args, task: 12, submission: expired, now: { 2_000 })["submissionDispatch"] as? String == "not_dispatched")
        precondition(!expired.attempted)
        let stopped = SubmissionDispatch()
        stopped.close()
        precondition(actions.run("press_key", args, task: 12, submission: stopped, now: { 1_999 })["submissionDispatch"] as? String == "not_dispatched")
        let claimed = SubmissionDispatch()
        // No binding: cannot reach any key event creation or dispatch.
        let unbound = actions.run("press_key", args, task: 12, submission: claimed, now: { 1_999 })
        precondition(unbound["ok"] as? Bool == false && unbound["submissionDispatch"] as? String == "claimed" && claimed.attempted)
        precondition(actions.run("press_key", args, task: 12, submission: claimed, now: { 1_999 })["submissionDispatch"] as? String == "not_dispatched")
        precondition(actions.run("game_input", ["dx": 1], task: 12)["ok"] as? Bool == false)
        let prior = safety.permission(12)
        precondition(safety.setPaused(true, task: 12) && safety.setPaused(false, task: 12))
        precondition(actions.run("look", [:], task: 12, expectedRevision: prior)["ok"] as? Bool == false)
        precondition((try? actions.beginTask(12, focusOnly: true, game: true)) == nil)
        precondition(actions.screen.focusOnly && actions.screen.targetPath == nil && actions.screen.targetFrame == nil)
        for name in ["look", "screenshot", "colors", "describe", "resolve_app", "open_app", "game_input", "press_key", "play"] {
            let answer = actions.run(name, [:], task: 12)
            precondition(answer["ok"] as? Bool == false && answer.count == 2 && answer["text"] as? String == Screen.restricted.text)
        }

        for bad: [String: Any] in [[:], ["keys": ["escape"]], ["button": "middle"], ["keys": ["w", "w"]],
                                  ["dx": 1001], ["dy": -1001], ["dx": true], ["dx": 1.0], ["dx": 1, "duration_ms": 0],
                                  ["dy": 1, "duration_ms": 2001], ["dx": 1, "game": true]] {
            precondition((try? GameInput(bad)) == nil)
        }
        let input = try GameInput(["dx": -30, "dy": 20, "keys": ["w", "shift"], "button": "right", "duration_ms": 2000])
        let (pairs, motion) = try input.events(from: CGPoint(x: 100, y: 100))
        precondition(motion?.type == .rightMouseDragged && motion?.location == CGPoint(x: 70, y: 120))
        precondition(motion?.getIntegerValueField(.mouseEventDeltaX) == -30 && motion?.getIntegerValueField(.mouseEventDeltaY) == 20)
        precondition(pairs.count == 3 && pairs[0].0.flags.contains(.maskShift))
        for n in 0...pairs.count {
            var log: [CGEventType] = []
            let hold = GameHold { log.append($0.type) }
            for (down, up) in pairs.prefix(n) { try hold.post(down, up: up) }
            hold.finish(); hold.finish()
            precondition(log == pairs.prefix(n).map { $0.0.type } + pairs.prefix(n).reversed().map { $0.1.type })
            precondition((try? hold.post(motion!)) == nil)
        }
        print("Offline backend checks passed")
    }
}
