import AppKit
import ApplicationServices
import ScreenCaptureKit

struct Failure: Error { let text: String; init(_ text: String) { self.text = text } }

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
    private var lastElement = 0, lastShot = 0
    static var stale: Failure { Failure("That is out of date. Call look again and use the new ids.") }

    /// Returns one id per element. `whole` is false for a part of the window; its elements keep the ids of the whole reading before it.
    /// `name` is what Claude tells elements apart by.
    mutating func add(_ now: [Element], whole: Bool = true, name: (Element) -> String) -> [Int] {
        let places = Dictionary(known.enumerated().map { ($1.element, $0) }, uniquingKeysWith: { first, _ in first })
        // A reused list row can keep its button while the text next to it becomes another item, so the surroundings must match too:
        // 3 lines each way, and for a name that repeats ("Delete" in every row) everything up to the same name in the rows around it.
        // ponytail: rows that differ only in the values of their fields look the same; add values to Node if that ever matters
        var before = [Int?](repeating: nil, count: now.count), after = before, lastSeen: [String: Int] = [:]
        for (i, element) in now.enumerated() {
            if let last = lastSeen.updateValue(i, forKey: name(element)) { (before[i], after[last]) = (i - last, i - last) }
        }
        func unchanged(_ i: Int, _ place: Int) -> Bool {
            let back = max(3, before[i] ?? after[i] ?? 0), ahead = max(3, after[i] ?? before[i] ?? 0)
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
        for (id, element) in zip(ids, now) { elements[id] = element }
        if whole {
            known = zip(ids, now).map { ($0, $1) }
            for (i, id) in ids.enumerated() where before[i] != nil || after[i] != nil { ambiguous.insert(id) }
        }
        return ids
    }

    /// Whether the last whole reading still has this element in the same place among its neighbours.
    /// One whose name is and was the only one of its kind needs no neighbours to be told apart, such as a play button beside a clock.
    func isInPlace(_ id: String, name: (Element) -> String) -> Bool {
        guard let number = Int(id), let element = elements[number] else { return false }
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

struct Node: Hashable { let element: AXUIElement, role: String, label: String }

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
        return Screen.named.contains(role) ? innerText(depth: 4) : ""
    }

    private func innerText(depth: Int) -> String {
        guard depth > 0, let children: [AXUIElement] = get(kAXChildrenAttribute) else { return "" }
        return children.prefix(12).map { child in
            switch child.role {
            case kAXStaticTextRole: return (child.get(kAXValueAttribute) as String?) ?? ""
            case kAXImageRole: return (child.get(kAXDescriptionAttribute) as String?) ?? ""
            default: return child.innerText(depth: depth - 1)
            }
        }.filter { !$0.isEmpty }.joined(separator: " ")
    }
}

/// Reads the target app. Use only from `Actions.queue`.
final class Screen {
    static let named: Set<String> = ["AXButton", "AXLink", "AXMenuItem", "AXMenuButton", "AXCheckBox", "AXRadioButton",
                                     "AXPopUpButton", "AXCell", "AXRow", "AXTab", "AXMenuBarItem", "AXDisclosureTriangle"]
    static let editable: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]
    private static let other: Set<String> = ["AXSlider", "AXIncrementor", "AXHeading", "AXImage", "AXStaticText", "AXSwitch"]
    private static let chromium = ["com.google.Chrome", "com.microsoft.edgemac", "com.brave.Browser", "company.thebrowser",
                                   "org.chromium", "com.vivaldi", "com.operasoftware", "com.naver.Whale", "aside"]

    var target: NSRunningApplication?
    private(set) var versions = Versions<Node>()
    private(set) var lastText = ""  // the last whole reading; ids of unchanged elements stay, so equal text means an equal screen
    private var lastCrop: (region: CGRect, scale: CGFloat)?  // what `then: screenshot` shows again
    private var view: ShotMap?  // where a game is played
    private var pictures: [Int: CGImage] = [:]  // what Claude saw, by screenshot version
    private var awake: Set<pid_t> = [], web: Set<pid_t> = []  // apps whose content is a web page

    func invalidate() {
        versions.invalidate()
        pictures.removeAll()
    }

    /// For when something else than our own action may have changed the screen.
    func forget() {
        versions.forget()
        pictures.removeAll()
    }

    func requireTarget() throws -> NSRunningApplication {
        guard AXIsProcessTrusted() else {
            throw Failure("Accessibility permission is missing. Tell the user: 시스템 설정 > 개인정보 보호 및 보안 > 손쉬운 사용에서 \(Main.appName)를 켜줘.")
        }
        guard let target, !target.isTerminated else { throw Failure("The target app is not running.") }
        return target
    }

    func window() throws -> AXUIElement {
        let app = AXUIElement.app(try requireTarget().processIdentifier)
        if let window = app.child(kAXFocusedWindowAttribute) ?? app.child(kAXMainWindowAttribute) { return window }
        if let window = (app.get(kAXWindowsAttribute) as [AXUIElement]?)?.first { return window }
        throw Failure("The target app has no open window.")
    }

    /// Makes the window with this frame the one everything else here works on.
    func select(windowAt frame: CGRect) throws {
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

    /// With `marks`, lists only what the user drew around.
    func look(within marks: [CGRect]? = nil) throws -> String {
        let target = try requireTarget()
        var tries = wake(target) ? 6 : 1  // the page can come later than the window around it
        while tries > 1, !hasPage(try window()) {
            tries -= 1
            Thread.sleep(forTimeInterval: 0.5)
        }
        let window = try self.window()
        let bounds = window.frame ?? .infinite
        var nodes: [Node] = [], lines: [String] = [], size = 0, visited = 0, cut = false, seen: Set<AXUIElement> = []
        var deadline = Date().addingTimeInterval(4), most = (nodes: 5000, size: 24_000)
        let attributes = [kAXRoleAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXChildrenAttribute,
                          kAXFocusedAttribute, kAXEnabledAttribute] as CFArray

        func visit(_ element: AXUIElement, _ depth: Int, _ insideNamed: Bool, _ cell: String = "") {
            // ponytail: fixed budget; very long pages are cut and Claude is told to scroll
            if visited > most.nodes || size > most.size || Date() > deadline { cut = true; return }
            guard depth < 80 else { return }
            visited += 1
            let isNew = seen.insert(element).inserted
            var raw: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(element, attributes, [], &raw) == .success,
                  let values = raw as? [AnyObject], values.count == 6 else { return }
            let role = values[0] as? String ?? ""
            let frame = AXUIElement.rect(values[1], values[2])
            if let frame, frame.width > 1, frame.height > 1, !frame.intersects(bounds) { return }

            var named = insideNamed, cell = cell
            let children = values[3] as? [AXUIElement] ?? []
            let isText = role == kAXStaticTextRole
            let wanted = marks.map { Self.marked(frame, by: $0) } ?? true
            // Tables would come three times: as row, as cells and as the text in them.
            let isCells = role == "AXRow" && children.prefix(3).contains { $0.role == "AXCell" }
            if isNew, !isCells, wanted, Self.named.contains(role) || Self.editable.contains(role) || Self.other.contains(role), !(insideNamed && isText) {
                let label = element.label
                var line = isText ? "text" : role.dropFirst(2).lowercased()
                if !label.isEmpty { line += " \"\(Self.short(label, isText ? 600 : 160))\"" }
                if Self.editable.contains(role) {
                    if element.isSecure { line += " (password, hidden)" }
                    else if let text: String = element.get(kAXValueAttribute), !text.isEmpty { line += " value=\"\(Self.short(text, 3000))\"" }
                } else if let state: NSNumber = element.get(kAXValueAttribute), ["AXCheckBox", "AXRadioButton", "AXSwitch", "AXSlider"].contains(role) {
                    line += " value=\(state)"
                }
                if values[4] as? Bool == true { line += " focused" }
                if values[5] as? Bool == false { line += " disabled" }
                let silent = label.allSatisfy(\.isWhitespace) && ["AXImage", "AXStaticText", "AXHeading", "AXCell", "AXRow"].contains(role)
                if !silent, !(isText && Self.isRepeated(label, in: cell)) {
                    nodes.append(Node(element: element, role: role, label: label))
                    lines.append(line)
                    size += line.count + 8
                    if !["AXCell", "AXRow"].contains(role) { named = true }
                    if role == "AXCell" { cell = Self.short(label, 160) }
                }
            }
            if Self.editable.contains(role) { return }
            for child in children { visit(child, depth + 1, named, cell) }
        }
        visit(window, 0, false)
        // Dialogs of web pages come last, after a long list that may have used up the budget. The part being worked in always gets read.
        if cut, let part = workingPart(target, bounds) {
            most = (visited + 2000, size + 8000)
            deadline = Date().addingTimeInterval(1.5)
            visit(part, 0, false)
        }
        // Open menus are not inside the window.
        for menu in (AXUIElement.app(target.processIdentifier).get(kAXChildrenAttribute) as [AXUIElement]? ?? []) where menu.role == kAXMenuRole {
            visit(menu, 0, false)
        }

        let ids = versions.add(nodes, whole: marks == nil, name: Self.name)
        var text = "app: \(target.localizedName ?? "?")\nwindow: \(Self.short(window.label, 200))\n"
        text += zip(ids, lines).map { "\($0) \($1)" }.joined(separator: "\n")
        if cut { text += "\n(cut: more on screen than fits; scroll or take a screenshot)" }
        if marks == nil, web.contains(target.processIdentifier), !hasPage(window) {
            text += "\n(The content is hidden behind other windows, so it cannot be read. Ask the user to keep the window visible, for example beside theirs or on another monitor.)"
        }
        if nodes.count < 5, marks == nil { text += "\n(This app exposes little text. A screenshot may help.)" }
        if marks == nil { lastText = text }
        return text
    }

    /// The dialog or section around the keyboard focus.
    private func workingPart(_ target: NSRunningApplication, _ bounds: CGRect) -> AXUIElement? {
        var next = AXUIElement.app(target.processIdentifier).child(kAXFocusedUIElementAttribute), part: AXUIElement?
        for _ in 0..<60 {
            guard let element = next, element.role != kAXWindowRole else { break }
            if ["AXApplicationDialog", "AXDialog"].contains(element.get(kAXSubroleAttribute) ?? "") { return element }
            if let frame = element.frame, frame.width * frame.height < bounds.width * bounds.height / 2 { part = element }
            next = element.child(kAXParentAttribute)
        }
        return part
    }

    static func isRepeated(_ text: String, in cell: String) -> Bool { !cell.isEmpty && cell.contains(short(text, 600)) }

    private static func name(_ node: Node) -> String { "\(node.role) \(node.label)" }

    /// Reads again right before a click: the row a button belongs to may have become another one since.
    func confirm(_ id: String) throws {
        _ = try look()
        guard versions.isInPlace(id, name: Self.name) else { throw Versions<Node>.stale }
    }

    var targetIsWeb: Bool { target.map { web.contains($0.processIdentifier) } ?? false }

    private func hasPage(_ window: AXUIElement) -> Bool {
        var level = [window]
        for _ in 0..<25 where !level.isEmpty {
            if level.contains(where: { $0.role == "AXWebArea" }) { return true }
            level = level.prefix(60).flatMap { ($0.get(kAXChildrenAttribute) as [AXUIElement]?) ?? [] }
        }
        return false
    }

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
        try capturing(crop) { ($0, try await SCScreenshotManager.captureImage(contentFilter: $1, configuration: $2)) }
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
        let target = try requireTarget()
        guard CGPreflightScreenCaptureAccess() else {
            throw Failure("Screen Recording permission is missing. Tell the user: 시스템 설정 > 개인정보 보호 및 보안 > 화면 및 시스템 오디오 녹음에서 \(Main.appName)를 켜고 앱을 다시 실행해줘.")
        }
        guard let frame = try window().frame else { throw Failure("Could not find the window position.") }
        let done = DispatchSemaphore(value: 0)
        var result: Result<T, Error> = .failure(Failure("The screenshot took too long."))
        Task.detached {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                func area(_ display: SCDisplay) -> CGFloat { let r = display.frame.intersection(frame); return r.isNull ? 0 : r.width * r.height }
                guard let display = content.displays.max(by: { area($0) < area($1) }), area(display) > 0,
                      let app = content.applications.first(where: { $0.processID == target.processIdentifier })
                else { throw Failure("The window is not visible on any screen.") }
                // Only the target app is in the picture, so the chat window and other apps never are.
                let filter = SCContentFilter(display: display, including: [app], exceptingWindows: [])
                let map = ShotMap(window: frame, display: display.frame, backing: CGFloat(filter.pointPixelScale), crop: crop)
                guard map.region.width >= 1, map.region.height >= 1 else { throw Failure("That part of the window is not visible any more.") }
                let config = SCStreamConfiguration()
                config.sourceRect = map.region.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
                config.width = Int(map.pixels.width)
                config.height = Int(map.pixels.height)
                config.showsCursor = false
                config.colorSpaceName = CGColorSpace.sRGB  // so a colour is the same number in every picture
                result = .success(try await use(map, filter, config))
            } catch { result = .failure(error) }
            done.signal()
        }
        guard done.wait(timeout: .now() + 8) == .success else { throw Failure("The screenshot took too long.") }
        return try result.get()
    }

    /// The element that receives typing, as the whole system sees it.
    func focused() -> AXUIElement? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 2)
        return system.child(kAXFocusedUIElementAttribute)
    }

    static func short(_ text: String, _ limit: Int) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: "⏎").replacingOccurrences(of: "\"", with: "'")
        return flat.count > limit ? flat.prefix(limit) + "…" : flat
    }
}
