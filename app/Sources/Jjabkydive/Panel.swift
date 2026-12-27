import AppKit
import SwiftUI

final class PanelModel: ObservableObject {
    @Published var draft = "" { didSet { if draft != oldValue { onDraft(draft) } } }
    @Published var answer = ""
    @Published var commands = "" { didSet { rows = []; picked = nil } }  // shown in place of the answer, which stays as it is
    @Published var rows: [(name: String, text: String)] = []  // the same as a list to pick from; set after `commands`
    @Published var picked: Int?
    @Published var status = ""
    @Published var drawing = false
    @Published var asking = false  // the answer is an approval question
    @Published var finished = false  // a finished answer is read from the top
    var onSend: (String) -> Void = { _ in }
    var onDraft: (String) -> Void = { _ in }
    var onEscape: () -> Void = {}

    /// The row the arrow keys go to, around the ends.
    static func next(_ picked: Int?, by step: Int, of count: Int) -> Int {
        picked.map { ($0 + step + count) % count } ?? (step > 0 ? 0 : count - 1)
    }

    /// False when there is no list, so the arrow key moves the cursor as usual.
    func move(_ step: Int) -> Bool {
        if rows.isEmpty { onDraft(draft) }  // an answer may have taken its place
        guard !rows.isEmpty else { return false }
        picked = Self.next(picked, by: step, of: rows.count)
        return true
    }
}

/// An opaque bubble that never activates our app, so the user's app stays in front.
class SoftPanel: NSPanel {
    static let width: CGFloat = 360
    private let takesKeys: Bool
    private var link: CADisplayLink?
    private var height: CGFloat = 56, goal: CGFloat = 56, wanted: CGFloat = 56, speed: CGFloat = 0
    /// Where the right corner sits: the top one, or the bottom one when `growsUp`.
    private(set) var corner = NSPoint.zero
    private var growsUp = false
    var maxHeight: CGFloat = 480 { didSet { if maxHeight != oldValue { grow(to: wanted) } } }
    var onMove: () -> Void = {}
    /// Dragging: whether a press here starts one, then the distance from its start, then nil at the end.
    var canDrag: (NSEvent) -> Bool = { _ in true }
    var onDrag: (CGSize?) -> Void = { _ in }
    private var dragStart: NSPoint?

    init(takesKeys: Bool) {
        self.takesKeys = takesKeys
        super.init(contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 56),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        isOpaque = false  // the bubble is glass with rounded corners
        backgroundColor = .clear
        appearance = NSAppearance(named: .darkAqua)  // white text on clear glass; `light` changes it
        hasShadow = false  // it draws a thin line around the glass
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
    }

    /// Something bright is behind it: dark text without a shadow. The system's own light or dark mode does not matter.
    var light = false { didSet { if light != oldValue { appearance = NSAppearance(named: light ? .aqua : .darkAqua) } } }

    override var canBecomeKey: Bool { takesKeys }
    override var canBecomeMain: Bool { false }
    /// macOS makes glass cloudy in windows without the keyboard. Not a documented name; if it goes away, that comes back and nothing else breaks.
    @objc var hasKeyAppearance: Bool { true }

    func fill<Content: View>(_ view: Content) {
        let host = NSHostingView(rootView: view)
        host.sizingOptions = []
        contentView = host
    }

    func move(to corner: NSPoint, growsUp: Bool = false) {
        guard corner != self.corner || growsUp != self.growsUp else { return }
        self.corner = corner
        self.growsUp = growsUp
        place()
    }

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown where canDrag(event):
            // Kept from the views, whose own mouse tracking would swallow the drag.
            dragStart = NSEvent.mouseLocation
            if takesKeys { makeKey() }
        case .leftMouseDragged where dragStart != nil:
            let now = NSEvent.mouseLocation
            onDrag(CGSize(width: now.x - dragStart!.x, height: now.y - dragStart!.y))
        case .leftMouseUp where dragStart != nil:
            dragStart = nil
            onDrag(nil)
        default: super.sendEvent(event)
        }
    }

    func grow(to wanted: CGFloat) {
        self.wanted = wanted
        goal = min(wanted.rounded(), maxHeight)
        if !isVisible || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            height = goal
            place()
        } else if link == nil {
            link = contentView?.displayLink(target: self, selector: #selector(step))
            link?.add(to: .main, forMode: .common)
        }
    }

    /// A slightly loose spring, so the bubble feels soft when it grows.
    @objc private func step(_ link: CADisplayLink) {
        let dt = min(CGFloat(link.targetTimestamp - link.timestamp), 1 / 30)
        speed += ((goal - height) * 260 - speed * 20) * dt
        height += speed * dt
        if abs(goal - height) < 0.3, abs(speed) < 3 {
            height = goal
            speed = 0
            link.invalidate()
            self.link = nil
        }
        place()
    }

    private func place() {
        let h = max(height, 36)
        setFrame(NSRect(x: corner.x - Self.width, y: growsUp ? corner.y : corner.y - h, width: Self.width, height: h), display: true)
        invalidateShadow()
        onMove()
    }
}

/// The command bar, plus the answer box that appears next to it for a moment. They move together.
final class Panels {
    let model = PanelModel()
    let bar = SoftPanel(takesKeys: true), box = SoftPanel(takesKeys: false)
    let history = HistoryPanel()
    private var hideTimer: Timer?
    private var looking = false
    private var dragFrom: NSPoint?
    var isDragged: Bool { dragFrom != nil }

    init() {
        bar.fill(CommandView(model: model) { [bar] in bar.grow(to: $0) })
        box.fill(AnswerView(model: model, maxHeight: { [box] in box.maxHeight }) { [box] in box.grow(to: $0) })
        bar.onMove = { [weak self] in self?.placeBox() }
        // With text in the field, a drag on it selects text; its margin still moves the bar.
        bar.canDrag = { [model, bar] event in
            model.draft.isEmpty || !(bar.contentView?.hitTest(event.locationInWindow) is NSTextView)
        }
        for panel in [bar, box] { panel.onDrag = { [weak self] in self?.drag($0) } }
        settle()
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.activeSpaceDidChangeNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { self?.matchBackdrop() }  // after the windows have moved
            }
        }
        // The page behind the bar changes too. Nobody at the computer and nothing to read: no need to look.
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
            if let self, self.box.isVisible || idle < 5 { self.matchBackdrop() }
        }
        RunLoop.main.add(timer, forMode: .common)
        matchBackdrop()
    }

    private func matchBackdrop() {
        guard !looking else { return }
        looking = true
        Task { @MainActor [weak self, bar, box] in
            for panel in [bar, box] where panel.isVisible {
                if let brightness = await Backdrop.brightness(behind: panel.frame) { panel.light = Backdrop.isLight(brightness, before: panel.light) }
            }
            self?.looking = false
        }
    }

    private func drag(_ distance: CGSize?) {
        guard let distance else {
            if dragFrom != nil { UserDefaults.standard.set(NSStringFromPoint(bar.corner), forKey: "corner") }
            dragFrom = nil
            matchBackdrop()
            return
        }
        if dragFrom == nil {
            guard hypot(distance.width, distance.height) > 3 else { return }  // a click, not a drag
            dragFrom = bar.corner
        }
        let to = NSPoint(x: dragFrom!.x + distance.width, y: dragFrom!.y + distance.height)
        bar.move(to: Self.keepInside(to, height: bar.frame.height, screen: Self.pointerScreen().visibleFrame))
    }

    static func keepInside(_ corner: NSPoint, height: CGFloat, screen: NSRect) -> NSPoint {
        NSPoint(x: min(max(corner.x, screen.minX + SoftPanel.width), screen.maxX),
                y: min(max(corner.y, screen.minY + height), screen.maxY))
    }

    private static func pointerScreen() -> NSScreen {
        NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main ?? NSScreen.screens[0]
    }

    /// Where the user left it, or the top right of the screen the pointer is on.
    private func settle() {
        if let saved = UserDefaults.standard.string(forKey: "corner").map(NSPointFromString),
           let screen = NSScreen.screens.first(where: { $0.frame.insetBy(dx: -1, dy: -1).contains(saved) }) {
            bar.move(to: Self.keepInside(saved, height: bar.frame.height, screen: screen.visibleFrame))
        } else {
            let screen = Self.pointerScreen().visibleFrame
            bar.move(to: NSPoint(x: screen.maxX - 14, y: screen.maxY - 10))
        }
    }

    func resetPlace() {
        UserDefaults.standard.removeObject(forKey: "corner")
        openBar()
    }

    /// Below the bar, or above it when the bar is low on the screen.
    private func placeBox() {
        let frame = bar.frame
        let screen = (NSScreen.screens.first { $0.frame.contains(NSPoint(x: frame.midX, y: frame.midY)) } ?? Self.pointerScreen()).visibleFrame
        let below = frame.minY - 20 - screen.minY, above = screen.maxY - frame.maxY - 20
        let up = below < 240 && above > below
        box.maxHeight = min(screen.height * 0.5, up ? above : below)
        box.move(to: NSPoint(x: bar.corner.x, y: up ? frame.maxY + 10 : frame.minY - 10), growsUp: up)
    }

    func openBar() {
        settle()
        bar.makeKeyAndOrderFront(nil)
        matchBackdrop()
    }

    /// Hands the keyboard back to the app in front. A window only gives up key status when it leaves the screen.
    func releaseKey() {
        guard bar.isKeyWindow else { return }
        bar.orderOut(nil)
        bar.orderFrontRegardless()
    }

    func contains(_ point: NSPoint) -> Bool {
        [bar, box].contains { $0.isVisible && $0.frame.contains(point) } || history.isOnTop(at: point)
    }

    var passThrough = false {
        didSet { [bar, box, history].forEach { $0.ignoresMouseEvents = passThrough } }
    }

    /// Stays until `linger` or `hideBox`.
    func showBox() {
        hideTimer?.invalidate()
        hideTimer = nil
        box.alphaValue = 1
        if !box.isVisible {
            box.light = bar.light  // most likely the same, until it has been looked at
            box.orderFrontRegardless()
            matchBackdrop()
        }
    }

    static func readingTime(_ text: String) -> TimeInterval { min(max(5, 3 + Double(text.count) / 9), 40) }

    /// Shows the box long enough to read, then lets it fade. Waits while the pointer rests on it.
    func linger(_ seconds: TimeInterval? = nil) {
        showBox()
        hideTimer = .scheduledTimer(withTimeInterval: seconds ?? Self.readingTime(model.answer), repeats: false) { [weak self] _ in
            guard let self else { return }
            self.box.frame.contains(NSEvent.mouseLocation) ? self.linger(2) : self.hideBox()
        }
    }

    func hideBox() {
        hideTimer?.invalidate()
        hideTimer = nil
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.25; box.animator().alphaValue = 0 }, completionHandler: { [box] in
            if box.alphaValue == 0 { box.orderOut(nil) }  // not when it was shown again meanwhile
        })
    }
}

private struct Paper: ViewModifier {
    let radius: CGFloat
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        let light = scheme == .light
        content
            .frame(width: SoftPanel.width)
            .frame(maxHeight: .infinity, alignment: .top)
            .shadow(color: .black.opacity(light ? 0 : 0.7), radius: 2)  // keeps the white text readable where it is not dark behind it
            .background((light ? Color.white : .black).opacity(0.12))  // also makes clicks land here; they fall through fully clear places
            .background {  // a little larger than the bubble, so the bright line on its edge is cut off
                Color.clear.glassEffect(.clear, in: .rect(cornerRadius: radius + 2)).padding(-2)
            }
            .clipShape(.rect(cornerRadius: radius))
            .ignoresSafeArea()
    }
}

struct CommandView: View {
    @ObservedObject var model: PanelModel
    let onHeight: (CGFloat) -> Void
    @State private var inputHeight: CGFloat = 20

    var body: some View {
        ZStack(alignment: .topLeading) {
            if model.draft.isEmpty {
                Text(model.drawing ? "화면에 그리고 물어봐" : "무엇을 도와줄까?").foregroundStyle(.secondary).font(.system(size: 15)).allowsHitTesting(false)
            }
            CommandInput(model: model, height: $inputHeight).frame(height: inputHeight)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 18)
        .modifier(Paper(radius: 26))
        .onChange(of: inputHeight, initial: true) { onHeight(inputHeight + 36) }
    }
}

struct AnswerView: View {
    @ObservedObject var model: PanelModel
    let maxHeight: () -> CGFloat
    let onHeight: (CGFloat) -> Void
    @State private var overflows = false

    private var fromTop: Bool { model.finished || model.asking || !model.commands.isEmpty }
    private var text: String { model.commands.isEmpty ? model.answer : model.commands }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if !model.rows.isEmpty {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(model.rows.indices, id: \.self) { row in
                                Text(model.rows[row].text).font(.system(size: 14))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 8).padding(.vertical, 4)
                                    .background(.primary.opacity(row == model.picked ? 0.2 : 0), in: .rect(cornerRadius: 7))
                                    .accessibilityAddTraits(row == model.picked ? .isSelected : [])
                                    .id(row)
                            }
                        }
                        .padding(.horizontal, -8)
                    } else if !text.isEmpty {
                        Text(text).font(.system(size: 14)).lineSpacing(3)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !model.status.isEmpty && model.commands.isEmpty {
                        Text(model.status + "…").font(.system(size: 13)).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
                .id("all")
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                    onHeight($0)
                    overflows = $0 > maxHeight()
                    proxy.scrollTo("all", anchor: fromTop ? .top : .bottom)  // follow the text while it is written
                }
            }
            .scrollIndicators(overflows ? .visible : .never)
            .onChange(of: fromTop) { if fromTop { proxy.scrollTo("all", anchor: .top) } }
            .onChange(of: model.picked) { if let row = model.picked { proxy.scrollTo(row) } }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if model.asking && overflows {
                    Text("질문이 길어. 끝까지 스크롤해서 확인한 뒤 답해줘.").font(.system(size: 13, weight: .semibold))
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).padding(.vertical, 10)
                        .background(Color(nsColor: .windowBackgroundColor))
                }
            }
        }
        .modifier(Paper(radius: 12))
        .contextMenu {
            Button("복사") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(model.answer, forType: .string)
            }
        }
    }
}

/// Enter sends, Shift-Enter breaks the line, and Enter during Korean composition only finishes the syllable.
struct CommandInput: NSViewRepresentable {
    @ObservedObject var model: PanelModel
    @Binding var height: CGFloat

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let view = InputView()
        view.delegate = context.coordinator
        view.model = model
        view.font = .systemFont(ofSize: 15)
        view.textColor = .labelColor
        view.drawsBackground = false
        view.isRichText = false
        view.allowsUndo = true
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.isVerticallyResizable = true
        view.autoresizingMask = [.width]
        view.setAccessibilityLabel("\(Main.assistantName)에게 할 말")
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.documentView = view
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? InputView, view.string != model.draft, !view.hasMarkedText() else { return }
        view.string = model.draft
        context.coordinator.measure(view)
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        let parent: CommandInput
        init(_ parent: CommandInput) { self.parent = parent }

        func textDidChange(_ note: Notification) {
            guard let view = note.object as? InputView else { return }
            parent.model.draft = view.string
            measure(view)
        }

        func measure(_ view: NSTextView) {
            guard let container = view.textContainer, let layout = view.layoutManager else { return }
            layout.ensureLayout(for: container)
            let wanted = min(max(20, ceil(layout.usedRect(for: container).height)), 120)
            DispatchQueue.main.async { if self.parent.height != wanted { self.parent.height = wanted } }
        }
    }
}

final class InputView: NSTextView {
    weak var model: PanelModel?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.makeFirstResponder(self)
    }

    override func keyDown(with event: NSEvent) {
        let isReturn = event.keyCode == 36 || event.keyCode == 76
        let isArrow = event.keyCode == 125 || event.keyCode == 126
        if isArrow, event.modifierFlags.isDisjoint(with: [.shift, .command, .option, .control]), model?.move(event.keyCode == 125 ? 1 : -1) == true { return }
        // The last Korean letter of a command is still open here, and a picked row needs no second Enter.
        let command = model.flatMap { model in model.picked.map { model.rows[$0].name } }
        if isReturn && hasMarkedText() {
            unmarkText()
            inputContext?.discardMarkedText()
            didChangeText()
            if command == nil { return }
        }
        if isReturn && !event.modifierFlags.contains(.shift) {
            let text = command ?? string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return }
            string = ""
            didChangeText()
            model?.onSend(text)
        } else if event.keyCode == 53 && !hasMarkedText() {
            model?.onEscape()
        } else {
            super.keyDown(with: event)
        }
    }

    /// There is no menu bar for our app, so the usual editing shortcuts are handled here.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.modifierFlags.intersection([.command, .control, .option]) == .command else { return super.performKeyEquivalent(with: event) }
        switch event.keyCode {
        case 0: selectAll(nil)
        case 6: event.modifierFlags.contains(.shift) ? undoManager?.redo() : undoManager?.undo()
        case 7: cut(nil)
        case 8: copy(nil)
        case 9: pasteAsPlainText(nil)
        default: return super.performKeyEquivalent(with: event)
        }
        return true
    }
}
