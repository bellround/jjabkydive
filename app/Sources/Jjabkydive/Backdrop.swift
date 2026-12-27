import AppKit
import ScreenCaptureKit

/// How bright the screen behind a panel is. Clear glass does not tell, and white text on white needs a shadow.
enum Backdrop {
    /// 0 is black, 1 is white; nil when it cannot be seen. Our own windows are left out.
    static func brightness(behind frame: NSRect) async -> Double? {
        guard CGPreflightScreenCaptureAccess(), let main = NSScreen.screens.first?.frame,
              let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) else { return nil }
        let area = CGRect(x: frame.minX, y: main.maxY - frame.maxY, width: frame.width, height: frame.height)
        guard let display = content.displays.first(where: { $0.frame.contains(CGPoint(x: area.midX, y: area.midY)) }) else { return nil }
        let own = content.applications.filter { $0.processID == getpid() }
        let config = SCStreamConfiguration()
        config.sourceRect = area.intersection(display.frame).offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
        // The same shape as the area: in any other the rest is filled with black, which would count as dark.
        (config.width, config.height) = (max(1, Int(config.sourceRect.width)), max(1, Int(config.sourceRect.height)))
        config.showsCursor = false
        guard let image = try? await SCScreenshotManager.captureImage(
            contentFilter: SCContentFilter(display: display, excludingApplications: own, exceptingWindows: []), configuration: config) else { return nil }
        return average(image)
    }

    static func average(_ image: CGImage) -> Double? {
        let side = 32
        var gray = [UInt8](repeating: 0, count: side * side)
        guard let context = CGContext(data: &gray, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        return Double(gray.reduce(0) { $0 + Int($1) }) / Double(gray.count) / 255
    }

    /// Two limits, so that the text does not flip back and forth in between.
    static func isLight(_ brightness: Double, before: Bool) -> Bool { brightness > (before ? 0.55 : 0.7) }
}
