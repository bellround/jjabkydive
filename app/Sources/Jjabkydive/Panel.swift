import Foundation

enum GameWindowEntry {
    enum Action: Equatable { case unavailable, busy, invoke }
    static let menuTitle = "게임 창 선택"

    static func action(askLocked: Bool, busy: Bool, confirmationOpen: Bool, ready: Bool) -> Action {
        if busy || confirmationOpen { return .busy }
        return !askLocked && ready ? .invoke : .unavailable
    }

    static func notice(askLocked: Bool) -> String {
        let selection = "게임 창 선택은 아직 사용할 수 없어."
        return askLocked ? selection + "\nAI 요청도 지금은 중단 중이야." : selection
    }
}

/// A selection token is opaque; labels are display-only and never identity evidence.
struct GameWindowConfirmation: Equatable {
    enum Phase: Equatable { case waiting, checking, ready, stale, completed }
    let token: String
    let revision: UInt64
    let captureName: String?
    private(set) var targetName: String?
    let captureAvailable: Bool
    private(set) var targetAvailable: Bool
    let pickerOneShot: Bool
    private(set) var phase: Phase = .waiting
    private(set) var attempt: UInt64 = 0

    init(token: String, revision: UInt64, captureAvailable: Bool, captureName: String?,
         targetAvailable: Bool, targetName: String?, pickerOneShot: Bool = true) {
        self.token = token
        self.revision = revision
        self.captureAvailable = captureAvailable
        self.captureName = captureAvailable ? Self.label(captureName) : nil
        // The picker itself may be foreground: do not reuse a pre-return target.
        self.targetAvailable = false
        self.targetName = nil
        self.pickerOneShot = pickerOneShot
    }

    private static func label(_ name: String?) -> String? {
        guard let name else { return nil }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    var canContinue: Bool { phase == .ready && !token.isEmpty && captureAvailable && targetAvailable }
    var canCheck: Bool { (phase == .waiting || phase == .ready) && !token.isEmpty && captureAvailable && attempt < UInt64.max }
    var captureLabel: String { captureAvailable ? (captureName ?? "이름 없음") : "선택한 창 없음" }
    var targetLabel: String { targetAvailable ? (targetName ?? "이름 없음") : "현재 입력 대상 없음" }
    var status: String {
        if phase == .stale { return "선택이 바뀌었어. 이 확인을 취소해 줘." }
        if !captureAvailable || token.isEmpty { return "선택한 캡처 창을 확인할 수 없어. 취소해 줘." }
        if phase == .checking { return "현재 앞에 있는 입력 대상을 확인 중이야." }
        if phase == .waiting { return "게임 창을 직접 맨 앞으로 가져온 뒤 ‘앞 창 확인’을 눌러 줘." }
        return "선택한 캡처 창과 앞에 있는 입력 대상이 같은 게임 창인지 직접 확인해 줘. 이름이 같아도 같은 창이라는 뜻은 아니야."
    }

    var pickerWarning: String? {
        pickerOneShot ? "창 선택은 앱 실행 중 한 번만 가능해. 취소해도 다시 선택할 수 없어." : nil
    }

    mutating func invalidate() { if phase != .completed { phase = .stale; targetAvailable = false; targetName = nil } }

    mutating func check(token: String, revision: UInt64) -> UInt64? {
        guard self.token == token, self.revision == revision, canCheck else { return nil }
        attempt += 1
        phase = .checking
        targetAvailable = false
        targetName = nil
        return attempt
    }

    mutating func receiveForeground(token: String, revision: UInt64, attempt: UInt64,
                                    available: Bool, name: String?) -> Bool {
        guard self.token == token, self.revision == revision, self.attempt == attempt, phase == .checking else { return false }
        targetAvailable = available
        targetName = available ? Self.label(name) : nil
        phase = available ? .ready : .waiting
        return true
    }

    mutating func confirm(token: String, revision: UInt64) -> Bool {
        guard self.token == token, self.revision == revision, canContinue else { return false }
        phase = .completed
        return true
    }

    mutating func cancel(token: String, revision: UInt64) -> Bool {
        guard self.token == token, self.revision == revision, phase != .completed else { return false }
        phase = .completed
        return true
    }
}

enum PanelPauseNotice {
    static func text(askLocked: Bool) -> String {
        if askLocked { return "재개할 수 없어. 중지해 줘.\n새 요청도 지금은 사용할 수 없어." }
        return "재개할 수 없어. 중지한 뒤\n새 요청을 직접 시작해 줘."
    }
}

#if !PANEL_STATE_REGRESSION
import AppKit
import SwiftUI

final class PanelModel: ObservableObject {
    @Published var draft = "" {
        didSet {
            guard dismissal.edited(from: oldValue, to: draft) else { return }
            onDraft(draft)
        }
    }
    private var dismissal = SuggestionDismissal()
    private var dismissedSuggestions: Bool { dismissal.dismissed }
    private var suggestionSource: String?
    private(set) var listRevision = 0
    @Published var answer = ""
    @Published var commands = "" { didSet {
        listRevision &+= 1
        suggestionSource = nil
        rows = []; picked = nil; heading = nil
    } }
    @Published private(set) var rows: [(name: String, text: String)] = [] { didSet { onListChange() } }
    private(set) var heading: String?
    @Published var picked: Int?
    @Published var status = ""
    @Published var drawing = false
    @Published var focusOnly = false
    @Published var job: TaskUI?
    @Published var marked = false
    var hasDraft: Bool { marked || !draft.isEmpty || input?.hasMarkedText() == true || input?.string.isEmpty == false }
    var asking: Bool { job?.approval != nil }
    var onPause: (Int) -> Void = { _ in }
    var onStop: (Int) -> Void = { _ in }
    var onDecision: (Int, Int, Bool) -> Void = { _, _, _ in }
    @Published var finished = false  // a finished answer is read from the top
    var onSend: (String) -> Void = { _ in }
    var onAskLocked: () -> Void = {}
    var onDraft: (String) -> Void = { _ in }
    var onEscape: () -> Void = {}
    var onListChange: () -> Void = {}
    var onDismiss: () -> Void = {}
    weak var input: InputView?
    @Published private(set) var gameWindowConfirmation: GameWindowConfirmation? { didSet { onListChange() } }
    private var gameWindowRevision: UInt64 = 0
    var onGameWindowContinue: (String, UInt64) -> Void = { _, _ in }
    var onGameWindowCancel: (String, UInt64) -> Void = { _, _ in }
    var onGameWindowCheckForeground: (String, UInt64, UInt64) -> Void = { _, _, _ in }

    /// The caller must invalidate synchronously when the selection or foreground changes,
    /// and revalidate both at confirmation; this view cannot establish window identity.
    func showGameWindowConfirmation(token: String, captureAvailable: Bool, captureName: String?,
                                    targetAvailable: Bool, targetName: String?, pickerOneShot: Bool = true) -> UInt64? {
        guard gameWindowRevision < UInt64.max, gameWindowConfirmation == nil else { return nil }
        gameWindowRevision += 1
        gameWindowConfirmation = GameWindowConfirmation(token: token, revision: gameWindowRevision,
                                                         captureAvailable: captureAvailable, captureName: captureName,
                                                         targetAvailable: targetAvailable, targetName: targetName, pickerOneShot: pickerOneShot)
        return gameWindowRevision
    }

    func invalidateGameWindowConfirmation(token: String, revision: UInt64) {
        guard gameWindowConfirmation?.token == token, gameWindowConfirmation?.revision == revision else { return }
        gameWindowConfirmation?.invalidate()
    }

    func checkGameWindowForeground(token: String, revision: UInt64) {
        guard var current = gameWindowConfirmation, let attempt = current.check(token: token, revision: revision) else { return }
        gameWindowConfirmation = current
        onGameWindowCheckForeground(token, revision, attempt)
    }

    func updateGameWindowForeground(token: String, revision: UInt64, attempt: UInt64, available: Bool, name: String?) {
        guard var current = gameWindowConfirmation,
              current.receiveForeground(token: token, revision: revision, attempt: attempt, available: available, name: name) else { return }
        gameWindowConfirmation = current
    }

    func finishGameWindowConfirmation(token: String, revision: UInt64, confirmed: Bool) {
        guard var current = gameWindowConfirmation else { return }
        let accepted = confirmed ? current.confirm(token: token, revision: revision) : current.cancel(token: token, revision: revision)
        guard accepted else { return }
        gameWindowConfirmation = current
        if confirmed { onGameWindowContinue(token, revision) } else { onGameWindowCancel(token, revision) }
        if gameWindowConfirmation?.revision == revision { gameWindowConfirmation = nil }
    }

    func showSuggestions(_ items: [(name: String, text: String)], pickFirst: Bool, heading: String? = nil) {
        guard job == nil, !dismissedSuggestions else { return }
        commands = items.map(\.text).joined(separator: "\n")
        suggestionSource = draft
        self.heading = heading
        rows = items
        picked = pickFirst ? rows.indices.first : nil
    }

    /// Check before changing the native buffer, marked range or selection.
    func permitsSend(_ text: String) -> Bool {
        switch DraftRoute.classify(text, commands: AppDelegate.commands.map(\.name), dismissed: dismissedSuggestions,
                                   marked: marked || input?.hasMarkedText() == true) {
        case .local, .ask: return true
        case .locked: onAskLocked()
        case .help: onDraft(draft)
        case .stale: break
        }
        return false
    }

    /// Both Enter and a row click consume the list before editing or running a command.
    func choose(_ name: String, revision: Int? = nil) {
        guard DraftAction.suggestion(job: job) == .choose else { return }
        let route = DraftRoute.selection(name, commands: AppDelegate.commands.map(\.name), rows: rows.map(\.name),
                                         source: suggestionSource, draft: draft, editor: input?.string ?? draft,
                                         dismissed: dismissedSuggestions, marked: marked || input?.hasMarkedText() == true,
                                         revision: revision ?? listRevision, current: listRevision)
        if route == .locked { onAskLocked(); return }
        guard route == .local, dismissSuggestions() else { return }
        input?.clearDraft()
        if !draft.isEmpty { draft = "" }
        onSend(name)
    }

    /// A note shares the commands area but isn't a suggestion list.
    func dismissSuggestions() -> Bool {
        guard !rows.isEmpty else { return false }
        dismissal.dismiss()
        commands = ""  // also clears rows and the pending Enter selection
        onDismiss()
        return true
    }

    /// Only the user's Open Input command, not focus restoration or a redraw.
    func reopenSuggestions() {
        guard dismissedSuggestions, job == nil, !marked, input?.hasMarkedText() != true,
              (input?.string ?? draft).utf8.elementsEqual(draft.utf8) else { return }
        dismissal.reopen()
        onDraft(draft)
    }

    /// The row the arrow keys go to, around the ends.
    static func next(_ picked: Int?, by step: Int, of count: Int) -> Int {
        picked.map { ($0 + step + count) % count } ?? (step > 0 ? 0 : count - 1)
    }

    private var sent: [String] = [], recalled: Int?

    func remember(_ text: String) {
        if sent.last != text { sent.append(text) }
        recalled = nil
    }

    /// The message sent before (-1) or after (1) the one in the field. Nil when the arrow key should
    /// move the cursor: the field holds something the user wrote or changed.
    func recall(_ step: Int, from text: String) -> String? {
        guard job == nil else { return nil }
        if let at = recalled, sent[at] == text {
            recalled = at + step < sent.count ? max(0, at + step) : nil
        } else if text.isEmpty, step < 0, !sent.isEmpty {
            recalled = sent.count - 1
        } else { return nil }
        return recalled.map { sent[$0] } ?? ""
    }

    /// False when there is no list, so the arrow key moves the cursor as usual.
    func move(_ step: Int) -> Bool {
        guard job == nil else { return false }
        if rows.isEmpty && !dismissedSuggestions { onDraft(draft) }  // an answer may have taken its place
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
    var onLoseKey: () -> Void = {}
    var willLoseKey: () -> Void = {}
    var onGainKey: () -> Void = {}
    override func becomeKey() {
        super.becomeKey()
        onGainKey()
    }
    override func resignKey() {
        willLoseKey()
        super.resignKey()
        onLoseKey()
    }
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
        // Never turn a task's synthetic press into a row action or panel drag.
        if [.leftMouseDown, .leftMouseUp, .keyDown].contains(event.type), event.cgEvent?.getIntegerValueField(.eventSourceUserData) == Actions.marker { return }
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
        box.installAnswer(model) { [box] in box.grow(to: $0) }
        model.onListChange = { [weak self] in
            guard let self else { return }
            self.updateMouseHandling()
            if self.model.gameWindowConfirmation != nil { self.showBox() }
        }
        bar.onMove = { [weak self] in self?.placeBox() }
        bar.willLoseKey = { [model] in model.input?.savePosition() }
        bar.onGainKey = { [model] in model.input?.restorePosition() }
        // With text in the field, a drag on it selects text; its margin still moves the bar.
        bar.canDrag = { [model, bar] event in
            guard event.locationInWindow.y > 42 else { return false }
            return !model.hasDraft || !(bar.contentView?.hitTest(event.locationInWindow) is NSTextView)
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
        guard !looking, !model.focusOnly else { return }
        looking = true
        Task { @MainActor [weak self, bar, box] in
            for panel in [bar, box] where panel.isVisible {
                if self?.model.focusOnly != false { break }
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
        guard bar.isKeyWindow, !model.hasDraft else { return }
        bar.orderOut(nil)
        bar.orderFrontRegardless()
    }

    func contains(_ point: NSPoint) -> Bool {
        [bar, box].contains { $0.isVisible && $0.frame.contains(point) } || history.isOnTop(at: point)
    }

    var passThrough = false {
        didSet { updateMouseHandling() }
    }

    private func updateMouseHandling() {
        let ignoreChat = passThrough && model.rows.isEmpty && model.gameWindowConfirmation == nil
        bar.ignoresMouseEvents = ignoreChat
        history.ignoresMouseEvents = passThrough
        box.ignoresMouseEvents = ignoreChat
    }

    /// Stays until `linger` or `hideBox`.
    func showBox(refreshBackdrop: Bool = true) {
        hideTimer?.invalidate()
        hideTimer = nil
        box.alphaValue = 1
        if !box.isVisible {
            box.light = bar.light  // most likely the same, until it has been looked at
            box.orderFrontRegardless()
            if refreshBackdrop { matchBackdrop() }
        }
    }

    static func readingTime(_ text: String) -> TimeInterval { min(max(5, 3 + Double(text.count) / 9), 40) }

    /// Shows the box long enough to read, then lets it fade. Waits while the pointer rests on it.
    func linger(_ seconds: TimeInterval? = nil, refreshBackdrop: Bool = true) {
        showBox(refreshBackdrop: refreshBackdrop)
        guard model.gameWindowConfirmation == nil else { return }
        hideTimer = .scheduledTimer(withTimeInterval: seconds ?? Self.readingTime(model.answer), repeats: false) { [weak self] _ in
            guard let self else { return }
            self.box.frame.contains(NSEvent.mouseLocation) ? self.linger(2) : self.hideBox()
        }
    }

    func hideBox(immediately: Bool = false) {
        if model.gameWindowConfirmation != nil { return }
        if !model.rows.isEmpty { model.commands = "" }
        hideTimer?.invalidate()
        hideTimer = nil
        if immediately {
            box.orderOut(nil)
            return
        }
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
            // Also makes clicks land here; they fall through fully clear places. More on a bright page: its lines and
            // scroll bars looked like parts of the bubble.
            .background(light ? Color.white.opacity(0.75) : .black.opacity(0.12))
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

    private var progress: String {
        guard let job = model.job else { return "" }
        if job.paused { return PanelPauseNotice.text(askLocked: TaskUI.askLocked) }
        return job.progressLabel
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .topLeading) {
                if model.draft.isEmpty && !model.marked {
                    Text(RequestLabels.prompt(drawing: model.drawing)).foregroundStyle(.secondary).font(.system(size: 15)).allowsHitTesting(false)
                }
                CommandInput(model: model, height: $inputHeight).frame(height: inputHeight)
            }
            if !progress.isEmpty {
                Label(progress, systemImage: model.job?.paused == true ? "pause.circle.fill" : "circle.dotted")
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .lineLimit(model.job?.paused == true ? 2 : 1)
                    .frame(height: model.job?.paused == true ? 32 : 16, alignment: .leading).help(progress)
            }
            HStack(spacing: 8) {
                if let job = model.job {
                    Text(job.path).lineLimit(1).truncationMode(.middle).help(job.path).layoutPriority(-1)
                    Spacer(minLength: 0)
                    if !job.paused {
                        Button("일시 정지") { model.onPause(job.id) }
                    }
                    Button("중지", role: .destructive) { model.onStop(job.id) }
                        .accessibilityLabel("작업 중지")
                        .help("현재 작업을 중지해.")
                } else {
                    Toggle(TaskUI.askLocked ? "포커스 영역만 읽기" : "이 영역만 읽기", isOn: $model.focusOnly).toggleStyle(.checkbox)
                        .disabled(TaskUI.askLocked)
                        .help(TaskUI.askLocked ? "AI 요청이 중단되어 읽기 범위를 선택할 수 없어." : "다음 요청부터 포커스한 요소 안의 텍스트만 읽어. 그림과 사진은 보내지 않아.")
                    Spacer()
                    Text(TaskUI.askLocked ? RequestLabels.locked : (model.focusOnly ? "포커스 영역 · 사진 제외" : "현재 창")).foregroundStyle(.secondary)
                }
            }
            .font(.system(size: 12, weight: .medium)).controlSize(.small).frame(height: 24)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 18)
        .modifier(Paper(radius: 26))
        .onChange(of: inputHeight + (progress.isEmpty ? 68 : model.job?.paused == true ? 108 : 92), initial: true) { _, height in onHeight(height) }
    }
}

extension SoftPanel {
    func installAnswer(_ model: PanelModel, onHeight: @escaping (CGFloat) -> Void) {
        canDrag = { [model] _ in model.rows.isEmpty && !model.asking && model.gameWindowConfirmation == nil }
        acceptsMouseMovedEvents = true
        fill(AnswerView(model: model, maxHeight: { [weak self] in self?.maxHeight ?? 480 }, onHeight: onHeight))
    }
}

/// A native, non-focusable hit target above the SwiftUI label. AppKit tracks
/// release inside the button and passes wheel events to the enclosing scroll view.
private final class RowButton: NSButton {
    weak var model: PanelModel?
    var command = ""
    var revision = 0
    private var pressedRevision: Int?
    override func mouseDown(with event: NSEvent) {
        pressedRevision = revision
        defer { pressedRevision = nil }
        super.mouseDown(with: event)
    }
    override var acceptsFirstResponder: Bool { false }
    override var needsPanelToBecomeKey: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func scrollWheel(with event: NSEvent) { nextResponder?.scrollWheel(with: event) }
    @objc func choose() { model?.choose(command, revision: pressedRevision ?? revision) }
}

/// --check-command-click: lay out the real answer panel without ordering it
/// onscreen, posting events, moving the pointer, or running any app commands.
func checkCommandClick() -> Bool {
    let panel = SoftPanel(takesKeys: false), model = PanelModel()
    model.draft = "/"
    model.showSuggestions([("/설정", "settings"), ("/기록", "history")], pickFirst: true)
    var sent = [String]()
    model.onSend = { sent.append($0) }
    panel.setContentSize(NSSize(width: SoftPanel.width, height: 120))
    panel.installAnswer(model) { _ in }
    guard let host = panel.contentView else { return false }
    host.layoutSubtreeIfNeeded()
    panel.displayIfNeeded()
    // Probe the blank trailing edge, not just the label, of the unselected row.
    for y in 1..<Int(host.bounds.height) {
        let point = NSPoint(x: host.bounds.maxX - 24, y: CGFloat(y))
        guard let button = host.hitTest(point) as? RowButton, button.command == "/기록" else { continue }
        guard let down = NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [], timestamp: 0,
                                           windowNumber: panel.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1),
              !panel.canBecomeKey, !panel.ignoresMouseEvents, !panel.canDrag(down), button.acceptsFirstMouse(for: down),
              host.hitTest(NSPoint(x: 24, y: point.y)) === button else { return false }
        button.performClick(nil)
        return sent == ["/기록"] && model.rows.isEmpty && model.draft.isEmpty && panel.canDrag(down)
    }
    return false
}

private struct RowTarget: NSViewRepresentable {
    let model: PanelModel
    let name: String
    let label: String

    func makeNSView(context: Context) -> RowButton {
        let button = RowButton(frame: .zero)
        button.isBordered = false
        button.title = ""
        button.target = button
        button.action = #selector(RowButton.choose)
        button.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return button
    }

    func updateNSView(_ button: RowButton, context: Context) {
        button.model = model
        button.command = name
        button.revision = model.listRevision
        button.setAccessibilityLabel(label)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: RowButton, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }
}

struct AnswerView: View {
    @ObservedObject var model: PanelModel
    let maxHeight: () -> CGFloat
    let onHeight: (CGFloat) -> Void
    @State private var overflows = false
    @State private var hovered: String?

    private var fromTop: Bool { model.finished || model.asking || !model.commands.isEmpty || model.gameWindowConfirmation != nil }
    private var text: String { model.commands.isEmpty ? model.answer : model.commands }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if let confirmation = model.gameWindowConfirmation {
                        GameWindowConfirmationCard(confirmation: confirmation, check: {
                            model.checkGameWindowForeground(token: confirmation.token, revision: confirmation.revision)
                        }) { confirmed in
                            model.finishGameWindowConfirmation(token: confirmation.token, revision: confirmation.revision, confirmed: confirmed)
                        }
                    }
                    if let job = model.job {
                        if let id = job.approval {
                            if !job.target.isEmpty { Text("대상 · " + job.target).font(.headline).fixedSize(horizontal: false, vertical: true) }
                            if !job.preview.isEmpty {
                                Button(job.expanded ? "전체 미리보기 접기" : "전체 미리보기 펼치기") {
                                    guard model.job?.id == job.id, model.job?.approval == id else { return }
                                    model.job?.expanded.toggle()
                                }
                                Text(verbatim: job.preview).font(.body).lineLimit(job.expanded ? nil : 3)
                                    .fixedSize(horizontal: false, vertical: true).padding(10)
                                    .background(.primary.opacity(0.09), in: .rect(cornerRadius: 8))
                            }
                        }
                    }
                    if !model.rows.isEmpty {
                        if let heading = model.heading { Text(heading).font(.system(size: 14)) }
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(model.rows.enumerated()), id: \.element.name) { row, item in
                                let selected = row == model.picked
                                let over = hovered == item.name
                                Text(item.text).font(.system(size: 14))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 8).padding(.vertical, 4)
                                    .background(.primary.opacity(selected ? 0.2 : over ? 0.1 : 0), in: .rect(cornerRadius: 7))
                                    .accessibilityHidden(true)
                                    .overlay { RowTarget(model: model, name: item.name, label: item.text) }
                                    .contentShape(Rectangle())
                                    .onHover { inside in
                                        if inside { hovered = item.name } else if hovered == item.name { hovered = nil }
                                    }
                                    .onDisappear { if hovered == item.name { hovered = nil } }
                                    .accessibilityAddTraits(row == model.picked ? .isSelected : [])
                                    .id(item.name)
                            }
                        }
                        .padding(.horizontal, -8)
                    } else if !text.isEmpty {
                        Text(text).font(.system(size: 14)).lineSpacing(3)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let job = model.job, let id = job.approval {
                        HStack {
                            Button("거절") { model.onDecision(job.id, id, false) }
                            Button("승인") { model.onDecision(job.id, id, true) }.buttonStyle(.borderedProminent)
                        }
                    }
                    if let job = model.job, job.paused, !job.evidence.isEmpty {
                        Text(job.evidence).font(.system(size: 13)).foregroundStyle(.secondary)
                    }
                    if !model.status.isEmpty && model.commands.isEmpty && (model.job?.paused != true || text.isEmpty) {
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
            .onChange(of: model.picked) {
                if let row = model.picked, model.rows.indices.contains(row) { proxy.scrollTo(model.rows[row].name) }
            }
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

private struct GameWindowConfirmationCard: View {
    let confirmation: GameWindowConfirmation
    let check: () -> Void
    let finish: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("게임 창 확인").font(.system(size: 14, weight: .semibold)).accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 6) {
                target("선택한 캡처 창", confirmation.captureLabel)
                target("현재 앞에 있는 입력 대상", confirmation.targetLabel)
            }
            Text(confirmation.status).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
            if let warning = confirmation.pickerWarning {
                Text(warning).font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button("취소") { finish(false) }.help("창 확인을 취소해.")
                if confirmation.phase == .waiting || confirmation.phase == .checking || confirmation.phase == .ready {
                    Button(confirmation.phase == .checking ? "확인 중" : "앞 창 확인") { check() }
                        .disabled(!confirmation.canCheck)
                        .help("게임 창을 직접 맨 앞으로 가져온 뒤 눌러 줘.")
                }
                Button("같은 게임 창이야 · 계속") { finish(true) }
                    .buttonStyle(.borderedProminent)
                    .disabled(!confirmation.canContinue)
                    .help(confirmation.canContinue ? "같은 게임 창인지 확인한 뒤 계속해." : "창과 입력 대상을 다시 확인해 줘.")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.primary.opacity(0.09), in: .rect(cornerRadius: 12))
        .accessibilityElement(children: .contain)
    }

    private func target(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
            Text(verbatim: value).font(.system(size: 13)).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Enter sends, Shift-Enter breaks the line, and Enter during Korean composition only finishes the syllable.
struct CommandInput: NSViewRepresentable {
    @ObservedObject var model: PanelModel
    @Binding var height: CGFloat

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let view = InputView()
        model.input = view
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
        // The native editor owns the buffer. A progress redraw must never write
        // an older snapshot into an active input context.
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        let parent: CommandInput
        init(_ parent: CommandInput) { self.parent = parent }

        func textDidChange(_ note: Notification) {
            guard let view = note.object as? InputView else { return }
            parent.model.marked = view.hasMarkedText()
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
    private struct Position {
        let buffer: String
        let ranges: [NSValue]
        let origin: NSPoint
        let marked: NSRange
    }
    private var position: Position?

    func savePosition() {
        position = Position(buffer: string, ranges: selectedRanges,
                            origin: enclosingScrollView?.contentView.bounds.origin ?? .zero, marked: markedRange())
    }

    func restorePosition() {
        defer { position = nil }
        guard let saved = position, saved.buffer.utf8.elementsEqual(string.utf8) else { return }
        let mark = saved.marked
        if !hasMarkedText(), mark.location != NSNotFound, mark.length > 0,
           NSMaxRange(mark) <= string.utf16.count, let selection = saved.ranges.first?.rangeValue,
           selection.location >= mark.location, NSMaxRange(selection) <= NSMaxRange(mark) {
            // AppKit may have committed the displayed syllable on key loss. Mark
            // the identical UTF-16 span in place, never append or replace a draft.
            setMarkedText((string as NSString).substring(with: mark),
                          selectedRange: NSRange(location: selection.location - mark.location, length: selection.length),
                          replacementRange: mark)
        }
        if !hasMarkedText(), selectedRanges != saved.ranges { selectedRanges = saved.ranges }
        enclosingScrollView?.contentView.scroll(to: saved.origin)
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        model?.marked = true
        model?.onDraft(self.string)
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        model?.marked = hasMarkedText()
        model?.draft = self.string
    }

    override func unmarkText() {
        super.unmarkText()
        model?.marked = hasMarkedText()
        model?.onDraft(string)
    }

    func clearDraft() {
        guard model?.job == nil else { return }
        if hasMarkedText() {
            unmarkText()
            inputContext?.discardMarkedText()
        }
        string = ""
        didChangeText()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.makeFirstResponder(self)
    }

    override func keyDown(with event: NSEvent) {
        let isReturn = DraftAction.isReturn(event.keyCode)
        let isArrow = event.keyCode == 125 || event.keyCode == 126
        if isArrow, event.modifierFlags.isDisjoint(with: [.shift, .command, .option, .control]), model?.move(event.keyCode == 125 ? 1 : -1) == true { return }
        if isArrow, event.modifierFlags.isDisjoint(with: [.shift, .command, .option, .control]), !hasMarkedText(),
           let text = model?.recall(event.keyCode == 125 ? 1 : -1, from: string) {
            string = text
            didChangeText()
            setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
            scrollRangeToVisible(selectedRange())
            return
        }
        if isReturn, let model {
            switch DraftAction.enter(job: model.job, marked: hasMarkedText(), shift: event.modifierFlags.contains(.shift),
                                     picked: model.picked != nil, repeating: event.isARepeat) {
            case .keep: return
            case .commitMarked:
                if TaskUI.askLocked, model.job == nil, !event.modifierFlags.contains(.shift) {
                    _ = model.permitsSend(string.trimmingCharacters(in: .whitespacesAndNewlines))
                    return
                }
                unmarkText()
                inputContext?.discardMarkedText()
                didChangeText()
            case .newline: super.keyDown(with: event)
            case .choose:
                guard let row = model.picked, model.rows.indices.contains(row) else { return }
                model.choose(model.rows[row].name)
            case .submit:
                let text = string.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty, !model.marked, model.permitsSend(text) else { return }
                clearDraft()
                model.onSend(text)
            }
        } else if event.keyCode == 53 && (!hasMarkedText() || model?.rows.isEmpty == false) {
            guard !event.isARepeat else { return }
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
#endif
