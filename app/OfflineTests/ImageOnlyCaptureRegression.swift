// swiftc Sources/Jjabkydive/CaptureAuthority.swift OfflineTests/ImageOnlyCaptureRegression.swift -o .build/image-only-fixture
import AppKit

struct Failure: Error { let text: String; init(_ text: String) { self.text = text } }

actor Gate {
    var continuation: CheckedContinuation<Void, Never>?
    var ready = false
    func wait() async { ready = true; await withCheckedContinuation { continuation = $0 } }
    func release() { continuation?.resume(); continuation = nil }
}
actor State {
    var task = 1, identity = 1
    var focusOnly = false
    func valid() -> Bool { task == 1 && identity == 1 && !focusOnly }
    func changeIdentity() { identity = 2 }
    func replaceTask() { task = 2 }
    func restrictFocus() { focusOnly = true }
}

@main enum ImageOnlyCaptureRegression {
    static func main() async throws {
        let frame = CGRect(x: 1, y: 2, width: 100, height: 80)
        let selection = CaptureSelection(windowStyle: true, windowIDs: [4], displayCount: 0, applicationCount: 0,
                                         owner: 42, frame: frame, contentRect: frame, scale: 2)
        let dimensions = try ImageOnlyCapture<Int>.dimensions(selection)
        precondition(dimensions.width == 200 && dimensions.height == 160)
        let positive = try await ImageOnlyCapture<Int>.acquire(validate: { true }, capture: { 17 }, validateImage: { $0 == 17 })
        precondition(positive.image == 17)
        // The result contains only `image`, not a ShotMap or coordinate API.
        precondition(Mirror(reflecting: positive).children.map { $0.label ?? "" } == ["image"])
        for mode in 0..<4 {
            let state = State(), gate = Gate()
            let task = Task {
                try await ImageOnlyCapture<Int>.acquire(validate: { await state.valid() }, capture: {
                    await gate.wait(); return 17
                }, validateImage: { $0 == 17 })
            }
            while !(await gate.ready) { await Task.yield() }
            switch mode {
            case 0: await state.changeIdentity()
            case 1: await state.replaceTask()
            case 2: await state.restrictFocus()
            default: task.cancel()
            }
            await gate.release()
            do { _ = try await task.value; preconditionFailure("stale capture returned") } catch { }
        }
        print("Image-only capture fixture passed")
    }
}
