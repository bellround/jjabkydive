// Standalone: swiftc Sources/Jjabkydive/CaptureAuthority.swift OfflineTests/CaptureAuthorityRegression.swift -o .build/capture-authority-fixture
import AppKit

struct Failure: Error { let text: String; init(_ text: String) { self.text = text } }

@main enum CaptureAuthorityRegression {
    static func main() {
        func selection(_ windowStyle: Bool = true, _ ids: [CGWindowID] = [7], _ displays: Int = 0,
                       _ apps: Int = 0, _ frame: CGRect = CGRect(x: 10, y: 20, width: 100, height: 80),
                       _ scale: CGFloat = 2) -> CaptureSelection {
            CaptureSelection(windowStyle: windowStyle, windowIDs: ids, displayCount: displays, applicationCount: apps,
                             owner: 42, frame: frame, contentRect: frame, scale: scale)
        }
        precondition(selection().verifiable)
        precondition(!selection(false).verifiable && !selection(true, []).verifiable)
        precondition(!selection(true, [7, 8]).verifiable && !selection(true, [0]).verifiable)
        precondition(!selection(true, [7], 1).verifiable && !selection(true, [7], 0, 1).verifiable)
        precondition(!selection(true, [7], 0, 0, .zero).verifiable)
        precondition(!selection(true, [7], 0, 0, CGRect(x: 0, y: 0, width: 10, height: 10), .infinity).verifiable)
        print("Capture selection metadata fixture passed")
    }
}
