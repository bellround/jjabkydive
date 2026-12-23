import AppKit

/// Lets the user draw on the screen. Points count from the top left of the main screen, like accessibility does.
final class Drawing {
    private(set) var strokes: [[CGPoint]] = []
    private var windows: [NSPanel] = []
    var isActive: Bool { !windows.isEmpty }

    func begin() {
        end()
        for screen in NSScreen.screens {
            let window = NSPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            window.level = .init(NSWindow.Level.floating.rawValue - 1)  // over other apps, under our own bar and box
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            window.isOpaque = false
            window.backgroundColor = .black.withAlphaComponent(0.08)  // shows that drawing is on
            window.hasShadow = false
            window.ignoresMouseEvents = false
            window.hidesOnDeactivate = false
            window.isReleasedWhenClosed = false
            let view = DrawingView()
            view.drawing = self
            window.contentView = view
            window.setFrame(screen.frame, display: true)
            window.orderFrontRegardless()
            windows.append(window)
        }
    }

    func end() {
        windows.forEach { $0.orderOut(nil) }
        windows.removeAll()
        strokes.removeAll()
    }

    func start(at point: CGPoint) { strokes.append([point]); redraw() }
    func extend(to point: CGPoint) {
        guard !strokes.isEmpty else { return }
        strokes[strokes.count - 1].append(point)
        redraw()
    }
    private func redraw() { windows.forEach { $0.contentView?.needsDisplay = true } }

    /// The area each stroke marks. A mere dot still marks what is around it.
    static func areas(_ strokes: [[CGPoint]]) -> [CGRect] {
        strokes.compactMap { points in
            guard let first = points.first else { return nil }
            let box = points.reduce(CGRect(origin: first, size: .zero)) { $0.union(CGRect(origin: $1, size: .zero)) }
            return box.insetBy(dx: min(0, (box.width - 24) / 2), dy: min(0, (box.height - 24) / 2))
        }
    }

    static func path(_ points: [CGPoint]) -> CGPath {
        let path = CGMutablePath()
        guard let first = points.first else { return path }
        path.move(to: first)
        points.count == 1 ? path.addLine(to: first) : path.addLines(between: points)
        return path
    }

    static func paint(_ strokes: [[CGPoint]], in context: CGContext, width: CGFloat) {
        context.setLineCap(.round)
        context.setLineJoin(.round)
        for (color, extra) in [(NSColor.white, CGFloat(4)), (NSColor(red: 0.1, green: 0.4, blue: 1, alpha: 1), 0)] {
            context.setStrokeColor(color.cgColor)
            context.setLineWidth(width + extra)
            for stroke in strokes { context.addPath(path(stroke)); context.strokePath() }
        }
    }

    /// The screenshot with the strokes on it, the way the user saw it.
    static func paint(_ strokes: [[CGPoint]], on image: CGImage, _ map: ShotMap) -> CGImage? {
        guard let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let height = CGFloat(image.height)
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        paint(strokes.map { $0.map { CGPoint(x: ($0.x - map.region.minX) * map.scale, y: height - ($0.y - map.region.minY) * map.scale) } },
              in: context, width: 4)
        return context.makeImage()
    }
}

private final class DrawingView: NSView {
    weak var drawing: Drawing?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }
    override func mouseDown(with event: NSEvent) { drawing?.start(at: point()) }
    override func mouseDragged(with event: NSEvent) { drawing?.extend(to: point()) }

    private var top: CGFloat { NSScreen.screens.first?.frame.maxY ?? 0 }
    private func point() -> CGPoint {
        let mouse = NSEvent.mouseLocation
        return CGPoint(x: mouse.x, y: top - mouse.y)
    }

    override func draw(_ dirty: NSRect) {
        guard let drawing, let context = NSGraphicsContext.current?.cgContext, let origin = window?.frame.origin else { return }
        let top = top
        Drawing.paint(drawing.strokes.map { $0.map { CGPoint(x: $0.x - origin.x, y: top - $0.y - origin.y) } }, in: context, width: 5)
    }
}
