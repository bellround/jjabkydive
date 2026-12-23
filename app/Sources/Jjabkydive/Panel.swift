import AppKit
import SwiftUI

final class PanelModel: ObservableObject {
    @Published var draft = ""
    @Published var answer = ""
    @Published var status = ""
    @Published var asking = false  // the answer is an approval question
    @Published var finished = false  // a finished answer is read from the top
    var onSend: (String) -> Void = { _ in }
    var onEscape: () -> Void = {}
}

/// An opaque bubble hanging from the top right that never activates our app, so the user's app stays in front.
class SoftPanel: NSPanel {
    static let width: CGFloat = 360
    private let takesKeys: Bool
    private var link: CADisplayLink?
    private var height: CGFloat = 56, goal: CGFloat = 56, speed: CGFloat = 0
    /// Where the top right corner sits.
    var corner = NSPoint.zero { didSet { if corner != oldValue { place() } } }
    var maxHeight: CGFloat = 480
    var onMove: () -> Void = {}

    init(takesKeys: Bool) {
        self.takesKeys = takesKeys
        super.init(contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 56),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        isOpaque = false  // only for the rounded corners; the bubble itself is opaque
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
    }

    override var canBecomeKey: Bool { takesKeys }
    override var canBecomeMain: Bool { false }

    func fill<Content: View>(_ view: Content) {
        let host = NSHostingView(rootView: view)
        host.sizingOptions = []
        contentView = host
    }

    func grow(to wanted: CGFloat) {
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
        setFrame(NSRect(x: corner.x - Self.width, y: corner.y - h, width: Self.width, height: h), display: true)
        invalidateShadow()
        onMove()
    }
}

/// The command bar, plus the answer box that appears below it for a moment.
final class Panels {
    let model = PanelModel()
    let bar = SoftPanel(takesKeys: true), box = SoftPanel(takesKeys: false)
    private var hideTimer: Timer?

    init() {
        bar.fill(CommandView(model: model) { [bar] in bar.grow(to: $0) })
        box.fill(AnswerView(model: model, maxHeight: { [box] in box.maxHeight }) { [box] in box.grow(to: $0) })
        bar.onMove = { [weak self] in
            guard let self else { return }
            self.box.corner = NSPoint(x: self.bar.corner.x, y: self.bar.frame.minY - 10)
        }
        settle()
    }

    /// Moves to the screen the pointer is on.
    private func settle() {
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main ?? NSScreen.screens[0]
        box.maxHeight = screen.visibleFrame.height * 0.5
        bar.corner = NSPoint(x: screen.visibleFrame.maxX - 14, y: screen.visibleFrame.maxY - 10)
    }

    func openBar() {
        settle()
        bar.makeKeyAndOrderFront(nil)
    }

    /// Hands the keyboard back to the app in front. A window only gives up key status when it leaves the screen.
    func releaseKey() {
        guard bar.isKeyWindow else { return }
        bar.orderOut(nil)
        bar.orderFrontRegardless()
    }

    func contains(_ point: NSPoint) -> Bool {
        [bar, box].contains { $0.isVisible && $0.frame.contains(point) }
    }

    var passThrough = false {
        didSet { [bar, box].forEach { $0.ignoresMouseEvents = passThrough } }
    }

    /// Stays until `linger` or `hideBox`.
    func showBox() {
        hideTimer?.invalidate()
        hideTimer = nil
        box.alphaValue = 1
        if !box.isVisible { box.orderFrontRegardless() }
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
        content
            .frame(width: SoftPanel.width)
            .frame(maxHeight: .infinity, alignment: .top)
            .background(scheme == .dark ? Color(red: 0.16, green: 0.15, blue: 0.15) : Color(red: 1, green: 0.98, blue: 0.96))
            .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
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
                Text("무엇을 도와줄까?").foregroundStyle(.secondary).font(.system(size: 15)).allowsHitTesting(false)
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

    private var fromTop: Bool { model.finished || model.asking }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if !model.answer.isEmpty {
                        Text(model.answer).font(.system(size: 14)).lineSpacing(3).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !model.status.isEmpty {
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
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if model.asking && overflows {
                    Text("질문이 길어. 끝까지 스크롤해서 확인한 뒤 답해줘.").font(.system(size: 13, weight: .semibold))
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).padding(.vertical, 10)
                        .background(Color(nsColor: .windowBackgroundColor))
                }
            }
        }
        .modifier(Paper(radius: 12))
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
        view.drawsBackground = false
        view.isRichText = false
        view.allowsUndo = true
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.isVerticallyResizable = true
        view.autoresizingMask = [.width]
        view.setAccessibilityLabel("Claude에게 할 말")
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
        if isReturn && hasMarkedText() {
            unmarkText()
            inputContext?.discardMarkedText()
            didChangeText()
        } else if isReturn && !event.modifierFlags.contains(.shift) {
            let text = string.trimmingCharacters(in: .whitespacesAndNewlines)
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
