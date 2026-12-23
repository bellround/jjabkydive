import AppKit
import SwiftUI

struct Line: Identifiable {
    enum Kind { case user, claude, notice }
    let id = UUID()
    let kind: Kind
    var text: String
}

final class ChatModel: ObservableObject {
    @Published var lines: [Line] = []
    @Published var status = ""
    @Published var draft = ""
    var onSend: (String) -> Void = { _ in }
    var onEscape: () -> Void = {}
    var onHeight: (CGFloat) -> Void = { _ in }
}

/// Floats at the top right without ever activating our app, so the user's app stays in front.
final class ChatPanel: NSPanel {
    static let width: CGFloat = 360
    let model = ChatModel()
    private var link: CADisplayLink?
    private var height: CGFloat = 56, goal: CGFloat = 56, speed: CGFloat = 0
    private var area = NSRect.zero

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 56),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        isOpaque = false  // only for the rounded corners; the bubble itself is opaque
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        contentView = NSHostingView(rootView: ChatView(model: model))
        (contentView as? NSHostingView<ChatView>)?.sizingOptions = []
        model.onHeight = { [weak self] in self?.grow(to: $0) }
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    func open() {
        area = (NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main ?? NSScreen.screens[0]).visibleFrame
        place()
        makeKeyAndOrderFront(nil)
        focusInput()
    }

    func focusInput() {
        func find(_ view: NSView?) -> NSTextView? {
            guard let view else { return nil }
            return view as? InputView ?? view.subviews.lazy.compactMap(find).first
        }
        makeFirstResponder(find(contentView))
    }

    /// Hands the keyboard back to the app in front. A window only gives up key status when it leaves the screen.
    func releaseKey() {
        guard isKeyWindow else { return }
        orderOut(nil)
        orderFrontRegardless()
    }

    var maxHeight: CGFloat { (area.height > 0 ? area.height : 800) * 0.6 }

    private func grow(to wanted: CGFloat) {
        goal = min(wanted.rounded(), maxHeight)
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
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
        let h = max(height, 40)
        setFrame(NSRect(x: area.maxX - Self.width - 14, y: area.maxY - h - 10, width: Self.width, height: h), display: true)
        invalidateShadow()
    }
}

struct ChatView: View {
    @ObservedObject var model: ChatModel
    @State private var linesHeight: CGFloat = 0
    @State private var inputHeight: CGFloat = 20
    @Environment(\.colorScheme) private var scheme

    private var paper: Color { scheme == .dark ? Color(red: 0.16, green: 0.15, blue: 0.15) : Color(red: 1, green: 0.98, blue: 0.96) }
    private var mine: Color { scheme == .dark ? Color(red: 0.42, green: 0.27, blue: 0.21) : Color(red: 1, green: 0.86, blue: 0.78) }
    private var hasTalk: Bool { !model.lines.isEmpty || !model.status.isEmpty }

    var body: some View {
        VStack(spacing: 0) {
            input
            if hasTalk { talk }
            Spacer(minLength: 0)
        }
        .frame(width: ChatPanel.width)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(paper)
        .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
        .ignoresSafeArea()
        .onChange(of: [linesHeight, inputHeight, hasTalk ? 1 : 0], initial: true) {
            model.onHeight(inputHeight + 36 + (hasTalk ? linesHeight + 14 : 0))
        }
    }

    private var input: some View {
        ZStack(alignment: .topLeading) {
            if model.draft.isEmpty {
                Text("무엇을 도와줄까?").foregroundStyle(.secondary).font(.system(size: 15)).allowsHitTesting(false)
            }
            ChatInput(model: model, height: $inputHeight).frame(height: inputHeight)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 18)
    }

    private var talk: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(model.lines) { line in row(line) }
                    if !model.status.isEmpty {
                        Text(model.status + "…").font(.system(size: 13)).foregroundStyle(.secondary)
                    }
                    Color.clear.frame(height: 1).id("end")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { linesHeight = $0 }
            }
            .scrollIndicators(.never)
            .padding(.bottom, 14)
            .onChange(of: linesHeight) { proxy.scrollTo("end", anchor: .bottom) }
        }
    }

    @ViewBuilder private func row(_ line: Line) -> some View {
        let text = Text(line.text).font(.system(size: 14)).lineSpacing(3).textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
        switch line.kind {
        case .user:
            text.padding(.horizontal, 13).padding(.vertical, 8)
                .background(mine, in: RoundedRectangle(cornerRadius: 17, style: .continuous))
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.leading, 40)
        case .claude: text.padding(.horizontal, 4)
        case .notice: text.foregroundStyle(.secondary).padding(.horizontal, 4)
        }
    }
}

/// Enter sends, Shift-Enter breaks the line, and Enter during Korean composition only finishes the syllable.
struct ChatInput: NSViewRepresentable {
    @ObservedObject var model: ChatModel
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
        let parent: ChatInput
        init(_ parent: ChatInput) { self.parent = parent }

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
    weak var model: ChatModel?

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
