import AppKit
import CoreMedia
import Darwin
@preconcurrency import ScreenCaptureKit
import VideoToolbox

/// One picture of the game: 4 bytes a pixel, blue first.
struct Frame { let base: UnsafePointer<UInt8>, stride: Int, width: Int, height: Int }

/// Plays a real-time game by rules Claude wrote: finds things by colour in every frame and says which keys to press.
/// The counterpart of windows/reflex.py. Conditions come as nested lists from agent.py; only the operations below exist.
struct Reflex {
    struct Thing { let name: String, color: [Int], other: Bool, tolerance: Int, area: [Double]?, around: String? }
    enum Act { case press(String), hold(String), click([Double]), clickThing(String) }
    struct Rule { let when: Any, act: Act, seconds: Double, every: Double }
    enum Does: Equatable { case down(String), up(String), click(Double, Double) }
    typealias Seen = [String: Double]

    let things: [Thing], rules: [Rule], until: Any?
    private(set) var seen: [String: Seen] = [:]
    private var old: [String: (Seen, Double)] = [:]
    private var down: [String: Double] = [:]  // when to let go; infinity while a hold rule wants it
    private var fired: [Int], last: [Double]

    init(things: [Thing], rules: [Rule], until: Any?) {
        (self.things, self.rules, self.until) = (things, rules, until)
        fired = rules.map { _ in 0 }
        last = rules.map { _ in -9 }
    }

    static func value(_ e: Any, _ seen: [String: Seen], _ t: Double) -> Double {
        guard let list = e as? [Any], let op = list.first as? String else { return (e as? NSNumber)?.doubleValue ?? .nan }
        func at(_ i: Int) -> Double { list.indices.contains(i) ? value(list[i], seen, t) : .nan }
        func yes(_ b: Bool) -> Double { b ? 1 : 0 }
        switch op {
        case "t": return t
        case "get": return seen[list[1] as? String ?? ""]?[list[2] as? String ?? ""] ?? .nan  // what is not there makes every comparison false
        case "and": return yes(list.dropFirst().allSatisfy { isTrue(value($0, seen, t)) })
        case "or": return yes(list.dropFirst().contains { isTrue(value($0, seen, t)) })
        case "not": return yes(!isTrue(at(1)))
        case "abs": return abs(at(1))
        case "+": return at(1) + at(2)
        case "-": return at(1) - at(2)
        case "*": return at(1) * at(2)
        case "/": let b = at(2); return b == 0 ? .nan : at(1) / b
        case "<": return yes(at(1) < at(2))
        case ">": return yes(at(1) > at(2))
        case "<=": return yes(at(1) <= at(2))
        case ">=": return yes(at(1) >= at(2))
        case "==": return yes(at(1) == at(2))
        case "!=": return yes(at(1) != at(2))
        case "min": return min(at(1), at(2))
        case "max": return max(at(1), at(2))
        default: return .nan
        }
    }

    static func isTrue(_ number: Double) -> Bool { !number.isNaN && number != 0 }

    private func find(_ thing: Thing, _ frame: Frame) -> Seen {
        var area = thing.area ?? [0, 0, Double(frame.width), Double(frame.height)]
        if let around = thing.around {
            guard let anchor = seen[around], let x = anchor["x"], let y = anchor["y"] else { return ["n": 0] }
            area[0] += x
            area[1] += y
        }
        func inside(_ v: Double, _ limit: Int) -> Int { Int(min(max(v.rounded(), 0), Double(limit))) }
        let x0 = inside(area[0], frame.width), x1 = inside(area[0] + area[2], frame.width)
        let y0 = inside(area[1], frame.height), y1 = inside(area[1] + area[3], frame.height)
        guard x1 > x0, y1 > y0 else { return ["n": 0] }
        let (r, g, b) = (thing.color[0], thing.color[1], thing.color[2])
        var n = 0, left = Int.max, right = -1, top = -1, bottom = -1
        for y in y0..<y1 {
            var p = frame.base + y * frame.stride + x0 * 4
            for x in x0..<x1 {
                let far = max(abs(Int(p[0]) - b), abs(Int(p[1]) - g), abs(Int(p[2]) - r)) > thing.tolerance
                if far == thing.other {
                    n += 1
                    if x < left { left = x }
                    if x > right { right = x }
                    if top < 0 { top = y }
                    bottom = y
                }
                p += 4
            }
        }
        guard n > 0 else { return ["n": 0] }
        let (l, r2, t, b2) = (Double(left), Double(right + 1), Double(top), Double(bottom + 1))
        return ["n": Double(n), "left": l, "right": r2, "top": t, "bottom": b2, "x": (l + r2) / 2, "y": (t + b2) / 2, "w": r2 - l, "h": b2 - t]
    }

    mutating func step(_ frame: Frame, _ t: Double) -> (does: [Does], over: Bool) {
        for thing in things {
            var now = find(thing, frame)
            let there = now["x"] != nil
            if let (then, when) = old[thing.name], there, let x = then["x"], let y = then["y"], t > when {
                now["vx"] = (now["x"]! - x) / (t - when)
                now["vy"] = (now["y"]! - y) / (t - when)
            }
            // Over a moment, or single pixels would look like speed.
            if let (then, when) = old[thing.name], t - when <= 0.08, there, then["x"] != nil {} else { old[thing.name] = (now, t) }
            seen[thing.name] = now
        }
        if let until, Self.isTrue(Self.value(until, seen, t)) { return (release(), true) }
        var does: [Does] = [], held: Set<String> = []
        for (i, rule) in rules.enumerated() where Self.isTrue(Self.value(rule.when, seen, t)) {
            if case .hold(let key) = rule.act {
                held.insert(key)
                if t - last[i] > 0.1 { fired[i] += 1 }
                last[i] = t
                continue
            }
            guard t - last[i] >= rule.every else { continue }
            switch rule.act {
            case .click(let place): does.append(.click(place[0], place[1]))
            case .clickThing(let name):
                guard let x = seen[name]?["x"], let y = seen[name]?["y"] else { continue }
                does.append(.click(x, y))
            case .press(let key):
                if down[key] == nil {
                    does.append(.down(key))
                    down[key] = t + rule.seconds
                }
            case .hold: break
            }
            fired[i] += 1
            last[i] = t
        }
        for (key, end) in down where !held.contains(key) && (end == .infinity || t >= end) {
            down[key] = nil
            does.append(.up(key))
        }
        for key in held {
            if down[key] == nil { does.append(.down(key)) }
            down[key] = .infinity
        }
        return (does, false)
    }

    mutating func release() -> [Does] {
        defer { down = [:] }
        return down.keys.map { .up($0) }
    }

    func report(_ t: Double) -> String {
        things.map { thing in
            let s = seen[thing.name] ?? [:]
            guard s["x"] != nil else { return "\(thing.name): not there" }
            return "\(thing.name): " + ["n", "left", "right", "top", "bottom", "vx", "vy"].compactMap { k in s[k].map { "\(k)=\(Int($0.rounded()))" } }.joined(separator: " ")
        }.joined(separator: "\n") + "\n" + fired.enumerated().map { i, count in
            "rule \(i + 1): \(count) times" + (count > 0 ? String(format: ", last %.1f s ago", t - last[i]) : "")
        }.joined(separator: "\n")
    }
}

/// Keeps the newest usable picture and the last evidence that it is still current.
private final class GameView: NSObject, SCStreamOutput, SCStreamDelegate {
    typealias Freshness = GameFrameFreshness<CVPixelBuffer>

    private let lock = NSLock()
    // SCStreamFrameInfo.displayTime is mach absolute time (SDK SCStream.h), not wall time
    // or callback time. An old sample delivered from a backed-up queue cannot renew the lease.
    private static let startupGrace = CMClockConvertHostTimeToSystemUnits(CMTime(value: 2, timescale: 1))
    private static let lifetime = CMClockConvertHostTimeToSystemUnits(CMTime(value: 1, timescale: 2))
    private lazy var freshness = Freshness(startedAt: mach_absolute_time(), startupGrace: Self.startupGrace, lifetime: Self.lifetime)

    private func withFreshness<T>(_ body: (inout Freshness) -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body(&freshness)
    }

    func state(for decision: Freshness.Snapshot? = nil) -> Freshness.State {
        withFreshness { $0.state(at: mach_absolute_time(), decision: decision) }
    }

    private func receive(_ delivery: Freshness.Delivery, displayedAt: UInt64? = nil) {
        withFreshness { $0.receive(delivery, displayedAt: displayedAt, at: mach_absolute_time()) }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen else { return }
        let info = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first
        guard let raw = info?[.status] as? Int, let status = SCFrameStatus(rawValue: raw) else {
            return receive(.unavailable(.invalid))
        }
        let displayTime = info?[.displayTime] as? UInt64
        switch status {
        case .stopped: receive(.unavailable(.stopped))
        case .blank: receive(.unavailable(.blank))
        case .suspended: receive(.unavailable(.suspended))
        case .idle:
            // An idle sample need not carry an image, but it must be a valid, timed delivery.
            receive(sample.isValid ? .idle : .unavailable(.invalid), displayedAt: displayTime)
        case .started, .complete:
            guard sample.isValid, CMSampleBufferDataIsReady(sample), let buffer = sample.imageBuffer,
                  CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
                  CVPixelBufferGetWidth(buffer) > 0, CVPixelBufferGetHeight(buffer) > 0,
                  CVPixelBufferGetBytesPerRow(buffer) / 4 >= CVPixelBufferGetWidth(buffer) else {
                return receive(.unavailable(.invalid))
            }
            receive(.picture(buffer), displayedAt: displayTime)
        @unknown default: receive(.unavailable(.invalid))
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) { receive(.unavailable(.stopped)) }
}

/// Runs the rules until they are replaced, `until` comes true, something is wrong, or nobody has watched for a minute.
final class Player: @unchecked Sendable {  // everything shared is behind the lock
    private struct Halted: Error {}
    private let lock = NSLock(), done = DispatchSemaphore(value: 0)
    private var reflex: Reflex
    private var halted = false, _ended = "", frames: [CGImage] = [], count = 0
    private let began = Date()
    private var moved = Date(), watched = Date()
    private let view = GameView()
    private let inputEnded: () -> String?
    private let finishInput: (String) -> Void

    init(_ reflex: Reflex, inputEnded: @escaping () -> String?, finishInput: @escaping (String) -> Void) {
        self.reflex = reflex
        self.inputEnded = inputEnded
        self.finishInput = finishInput
    }

    private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }
    var ended: String {
        if let reason = inputEnded(), !reason.isEmpty { return "The rules stopped: " + reason }
        return locked { _ended }
    }

    func start(_ filter: SCContentFilter, _ config: SCStreamConfiguration, first: [String], wrap: @escaping (() throws -> Void) throws -> Void,
               act: @escaping (Reflex.Does, () -> Bool) throws -> Void, guarded: @escaping () throws -> Void,
               permitted: @escaping () -> Bool, inFront: @escaping () -> Bool) async throws {
        try Task.checkCancellation()
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        let stream = SCStream(filter: filter, configuration: config, delegate: view)
        try stream.addStreamOutput(view, type: .screen, sampleHandlerQueue: DispatchQueue(label: "game", qos: .userInteractive))
        try await stream.startCapture()
        if Task.isCancelled {
            try? await stream.stopCapture()
            throw CancellationError()
        }
        let watchdog = GameWatchdog(active: { [inputEnded] in inputEnded() == nil }, localLoss: { [view] in
            guard permitted() else { return "Game input permission expired." }
            if case .lost(let reason) = view.state() { return Self.captureLoss(reason) }
            return nil
        }, frontLoss: { inFront() ? nil : GameWindow.lost.text }, stop: finishInput)
        Thread { [self] in
            do {
                defer { finishInput(""); watchdog.cancel() }
                // Neither the caller's wrapper nor the first key sequence runs without a picture.
                try awaitPicture()
                try wrap {
                    // Release before the wrapper's keyboard-layout restoration,
                    // which can wait on Main. Never synthesize ups from rule state.
                    defer { finishInput("") }
                    for key in first {
                        let decision = try livePicture()
                        try Self.withFrame(decision.picture) { _ in }  // prove the startup picture is readable, too
                        try withGameEffectChecks({ _ = try livePicture(for: decision) }, guarded: guarded) {
                            try act(.down(key), { self.liveForPost(decision) })
                            Thread.sleep(forTimeInterval: 0.04)
                            try act(.up(key), { true })
                        }
                        Thread.sleep(forTimeInterval: 0.04)
                    }
                    try loop(act, guarded)
                }
            } catch is Halted {
                // Explicit stop or replacement, rather than a capture or rule error.
            } catch {
                locked { _ended = "The rules stopped: " + ((error as? Failure)?.text ?? error.localizedDescription) }
            }
            stream.stopCapture { _ in }
            done.signal()
        }.start()
    }

    private func captureState(for decision: GameView.Freshness.Snapshot? = nil) throws -> GameView.Freshness.State {
        let state = view.state(for: decision)
        guard !locked({ halted }) else { throw Halted() }
        if let reason = inputEnded() {
            if reason.isEmpty { throw Halted() }
            throw Failure(reason)
        }
        if case .lost(let reason) = state { throw Failure(Self.captureLoss(reason)) }
        return state
    }

    /// Inside the short effect fence. Uses the capture lease, never a frame
    /// read or a Player lock; the caller separately fences input permission.
    private func liveForPost(_ decision: GameView.Freshness.Snapshot) -> Bool {
        if case .live = view.state(for: decision) { return true }
        return false
    }

    private static func captureLoss(_ reason: GameView.Freshness.Loss) -> String {
        switch reason {
        case .noInitialFrame: return "Capture did not deliver a usable first picture."
        case .stalled: return "Capture stopped delivering fresh pictures."
        case .invalid: return "Capture reported an invalid picture."
        case .blank: return "Capture went blank."
        case .suspended: return "Capture was suspended."
        case .stopped: return "The capture stream stopped."
        case .oldDecision: return "The picture used to choose an action expired before it could be sent."
        }
    }

    private func awaitPicture() throws {
        while true {
            if case .live(let snapshot) = try captureState() {
                try Self.withFrame(snapshot.picture) { _ in }
                _ = try livePicture(for: snapshot)
                return
            }
            Thread.sleep(forTimeInterval: 0.016)
        }
    }

    private func livePicture(for decision: GameView.Freshness.Snapshot? = nil) throws -> GameView.Freshness.Snapshot {
        guard case .live(let snapshot) = try captureState(for: decision) else {
            throw Failure("Capture has no usable picture.")
        }
        return snapshot
    }

    private static func withFrame<T>(_ buffer: CVPixelBuffer, _ body: (Frame) throws -> T) throws -> T {
        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else {
            throw Failure("The picture could not be read.")
        }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { throw Failure("The picture could not be read.") }
        return try body(Frame(base: base.assumingMemoryBound(to: UInt8.self), stride: CVPixelBufferGetBytesPerRow(buffer),
                              width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer)))
    }

    private func loop(_ act: (Reflex.Does, () -> Bool) throws -> Void, _ guarded: () throws -> Void) throws {
        var before: [UInt8] = [], kept = Date.distantPast
        while true {
            _ = try livePicture()
            try guarded()
            let decision = try livePicture()
            let now = Date()
            let (does, over, sample) = try Self.withFrame(decision.picture) { frame in
                let (does, over) = locked { reflex.step(frame, now.timeIntervalSince(began)) }
                return (does, over, Self.sample(frame))
            }
            for one in does {
                if case .up = one { try act(one, { true }) }  // release must not depend on capture or on a guard
                else {
                    try withGameEffectChecks({ _ = try livePicture(for: decision) }, guarded: guarded) {
                        try act(one, { self.liveForPost(decision) })
                    }
                }
            }
            let changed = sample != before
            before = sample
            locked {
                count += 1
                if changed { moved = now }
            }
            if now.timeIntervalSince(kept) > 0.2, now.timeIntervalSince(moved) < 0.3 {  // the film ends where the round ended
                kept = now
                var image: CGImage?
                VTCreateCGImageFromCVPixelBuffer(decision.picture, options: nil, imageOut: &image)
                if let image { locked { frames = frames.suffix(5) + [image] } }
            }
            if over { return locked { _ended = "`until` came true, so the rules stopped." } }
            if now.timeIntervalSince(locked { watched }) > 60 { return locked { _ended = "Nobody watched for a minute, so the rules stopped." } }
            Thread.sleep(forTimeInterval: max(0.001, 0.016 - Date().timeIntervalSince(now)))
        }
    }

    /// Every third pixel each way, enough to see whether anything moves.
    private static func sample(_ frame: Frame) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(frame.width * frame.height / 9 + 1)
        for y in stride(from: 0, to: frame.height, by: 3) {
            for x in stride(from: 0, to: frame.width, by: 3) { out.append(frame.base[y * frame.stride + x * 4 + 1] & 0xF0) }
        }
        return out
    }

    func stop() {
        finishInput("")
        locked { halted = true }
        _ = done.wait(timeout: .now() + 3)
    }

    func watch(_ seconds: Double, _ check: () throws -> Void) throws -> (text: String, image: String?) {
        let start = Date()
        while Date().timeIntervalSince(start) < seconds, ended.isEmpty {
            try check()
            if case .lost = view.state() { break }
            Thread.sleep(forTimeInterval: 0.03)
            if locked({ count > 0 && min(Date().timeIntervalSince(moved), Date().timeIntervalSince(start)) > 1.5 }) { break }
        }
        let now = Date()
        let capture = view.state()
        let status = ended
        return locked {
            watched = now
            let still = now.timeIntervalSince(moved), all = now.timeIntervalSince(began)
            let head: String
            if !status.isEmpty { head = status }
            else if case .lost(let reason) = capture { head = Self.captureLoss(reason) }
            else if count == 0 { head = "Waiting for the rules to process the first picture." }
            else if still > 1.2 { head = String(format: "Nothing has moved for %.1f s: the round is probably over. The rules are still on.", still) }
            else { head = "Still playing by your rules." }
            let text = head + String(format: " %.1f s, %.0f frames a second.\n", all, Double(count) / max(0.1, all)) + reflex.report(all)
            return (text + "\nThe picture is a film of the last moments, oldest first, half size.", Self.film(frames))
        }
    }

    /// The last moments in one picture, three to a row.
    static func film(_ frames: [CGImage]) -> String? {
        guard let first = frames.first else { return nil }
        let w = max(1, first.width / 2), h = max(1, first.height / 2), rows = (frames.count + 2) / 3, columns = min(3, frames.count)
        guard let context = CGContext(data: nil, width: columns * (w + 4), height: rows * (h + 4), bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.setFillColor(CGColor(red: 1, green: 0, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: context.width, height: context.height))
        for (i, frame) in frames.enumerated() {
            context.draw(frame, in: CGRect(x: i % 3 * (w + 4), y: context.height - (i / 3 + 1) * (h + 4) + 4, width: w, height: h))
        }
        return context.makeImage().flatMap { NSBitmapImageRep(cgImage: $0).representation(using: .jpeg, properties: [.compressionFactor: 0.75]) }?.base64EncodedString()
    }
}
