import AppKit
import SwiftUI

/// Circles drawn over the screen to show where something is. They never catch the mouse.
final class Marks {
    private var windows: [NSWindow] = []
    private var timer: Timer?
    private var monitor: Any?
    var isShowing: Bool { !windows.isEmpty }

    func highlight(_ frame: CGRect) {
        guard !frame.isEmpty, !frame.isInfinite, let main = NSScreen.screens.first else { return }
        let rect = NSRect(x: frame.minX, y: main.frame.maxY - frame.maxY, width: frame.width, height: frame.height)
        let panel = NSPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .floating
        panel.collectionBehavior = [.fullScreenAuxiliary, .canJoinAllSpaces]
        panel.ignoresMouseEvents = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.contentView = NSHostingView(rootView: RoundedRectangle(cornerRadius: 9).strokeBorder(Color(red: 1, green: 0.42, blue: 0.2), lineWidth: 3))
        panel.setFrame(rect, display: true)
        panel.orderFrontRegardless()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.85) { panel.orderOut(nil) }
    }

    /// `frame` counts from the top left of the main screen, like accessibility and screenshots do.
    func add(_ frame: CGRect, label: String) {
        guard windows.count < 4, let main = NSScreen.screens.first else { return }
        let area = NSRect(x: frame.minX, y: main.frame.maxY - frame.maxY, width: frame.width, height: frame.height)
        let screen = NSScreen.screens.first { $0.frame.contains(NSPoint(x: area.midX, y: area.midY)) } ?? main
        let window = NSPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.level = .screenSaver  // above open menus
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.hidesOnDeactivate = false
        window.isReleasedWhenClosed = false
        let ring = Self.ring(around: CGRect(x: area.minX - screen.frame.minX, y: screen.frame.maxY - area.maxY, width: area.width, height: area.height))
        window.contentView = NSHostingView(rootView: MarkView(ring: ring, label: label, size: screen.frame.size))
        window.setFrame(screen.frame, display: true)
        window.orderFrontRegardless()
        windows.append(window)

        timer?.invalidate()
        timer = .scheduledTimer(withTimeInterval: 30, repeats: false) { [weak self] _ in self?.clear() }
        // After a click or scroll the thing is found, or no longer there.
        if monitor == nil {
            monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .scrollWheel]) { [weak self] _ in self?.clear() }
        }
    }

    func clear() {
        timer?.invalidate()
        timer = nil
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        windows.forEach { $0.orderOut(nil) }
        windows.removeAll()
    }

    /// A little larger than the element, and never too small to notice.
    static func ring(around frame: CGRect) -> CGRect {
        let width = max(frame.width + 20, 52), height = max(frame.height + 16, 52)
        return CGRect(x: frame.midX - width / 2, y: frame.midY - height / 2, width: width, height: height)
    }
}

struct MarkView: View {
    let ring: CGRect, label: String, size: CGSize
    @State private var big = false
    @Environment(\.accessibilityReduceMotion) private var still

    private let color = Color(red: 1, green: 0.42, blue: 0.2)

    var body: some View {
        let labelBelow = ring.maxY + 44 < size.height
        ZStack {
            Capsule(style: .circular).stroke(.white, style: StrokeStyle(lineWidth: 8, lineJoin: .round))
                .overlay(Capsule(style: .circular).stroke(color, style: StrokeStyle(lineWidth: 4, lineJoin: .round)))
                .shadow(color: .black.opacity(0.35), radius: 4)
                .frame(width: ring.width, height: ring.height)
                .scaleEffect(big ? 1.08 : 1)
                .position(x: ring.midX, y: ring.midY)
            if !label.isEmpty {
                Text(label).font(.system(size: 14, weight: .semibold)).foregroundStyle(.black).lineLimit(1)
                    .padding(.horizontal, 11).padding(.vertical, 6)
                    .background(.white, in: Capsule())
                    .overlay(Capsule(style: .circular).stroke(color, style: StrokeStyle(lineWidth: 2, lineJoin: .round)))
                    // Near a screen edge the label leans to that edge, so it stays next to its circle.
                    .frame(width: 280, alignment: ring.midX < 145 ? .leading : ring.midX > size.width - 145 ? .trailing : .center)
                    .position(x: min(max(ring.midX, 145), size.width - 145), y: labelBelow ? ring.maxY + 26 : ring.minY - 26)
            }
        }
        .frame(width: size.width, height: size.height)
        .ignoresSafeArea()
        .onAppear {
            guard !still else { return }
            withAnimation(.easeInOut(duration: 0.6).repeatForever(autoreverses: true)) { big = true }
        }
    }
}
