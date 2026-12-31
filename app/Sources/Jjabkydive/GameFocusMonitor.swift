import Foundation
import ApplicationServices
import Dispatch

/// Advisory invalidation only. All methods and event delivery must run on the main thread.
/// A current stamp is not evidence of focus, process identity, permission, or delivery.
/// Revalidate the exact retained candidate immediately before every input.
final class GameFocusMonitor {
    fileprivate final class Identity {}
    struct Stamp: Equatable {
        fileprivate let identity: Identity
        fileprivate let generation: UInt64
        fileprivate let issuedAt: UInt64
        static func == (lhs: Stamp, rhs: Stamp) -> Bool {
            lhs.identity === rhs.identity && lhs.generation == rhs.generation && lhs.issuedAt == rhs.issuedAt
        }
    }
    enum Event { case changed, processExited }
    protocol Registration: AnyObject { func cancel() }
    typealias Register = (_ pid: pid_t, _ event: @escaping (Event) -> Void) throws -> Registration

    private let clock: () -> UInt64
    private let identity = Identity()
    private let lifetime: UInt64
    private var generation: UInt64 = 0
    private var active = false
    private var registration: Registration?

    /// One-shot monitor: failure, exit, and stop are terminal. Lifetime is in clock units.
    init(pid: pid_t, lifetime: UInt64, clock: @escaping () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }, register: Register = AXFocusRegistration.start) {
        precondition(Thread.isMainThread)
        self.clock = clock
        self.lifetime = lifetime
        guard pid > 0, lifetime > 0 else { return }
        // Mark active before registration so even synchronous synthetic events fail closed.
        active = true
        do {
            let token = try register(pid) { [weak self] event in self?.receive(event) }
            if active { registration = token } else { token.cancel() }
        } catch {
            invalidateTerminal()
        }
    }

    func stamp() -> Stamp? {
        precondition(Thread.isMainThread)
        guard active else { return nil }
        return Stamp(identity: identity, generation: generation, issuedAt: clock())
    }

    func isCurrent(_ stamp: Stamp) -> Bool {
        precondition(Thread.isMainThread)
        let now = clock()
        return active && stamp.identity === identity && stamp.generation == generation && stamp.issuedAt <= now && now - stamp.issuedAt < lifetime
    }

    func stop() {
        precondition(Thread.isMainThread)
        invalidateTerminal()
    }

    private func receive(_ event: Event) {
        precondition(Thread.isMainThread)
        guard active else { return }
        switch event {
        case .changed:
            guard generation < UInt64.max else { invalidateTerminal(); return }
            generation += 1
        case .processExited: invalidateTerminal()
        }
    }

    private func invalidateTerminal() {
        active = false
        let old = registration
        registration = nil
        old?.cancel()
    }

    deinit {
        // Ownership and destruction, like all operations, are main-thread confined.
        precondition(Thread.isMainThread)
        registration?.cancel()
    }
}

/// AX callbacks use a registry rather than an unmanaged refcon, so queued callbacks
/// after removal never dereference freed client memory. Access is main-thread confined.
private final class AXFocusRegistration: GameFocusMonitor.Registration {
    private struct Entry {
        let observer: AXObserver
        let deliver: (GameFocusMonitor.Event) -> Void
    }
    private static var entries: [CFHashCode: Entry] = [:]
    private let observer: AXObserver
    private let element: AXUIElement
    private let process: DispatchSourceProcess
    private var cancelled = false

    private init(observer: AXObserver, element: AXUIElement, process: DispatchSourceProcess) {
        self.observer = observer
        self.element = element
        self.process = process
    }

    private static func callback(_ observer: AXObserver, _ element: AXUIElement, _ notification: CFString, _ refcon: UnsafeMutableRawPointer?) {
        precondition(Thread.isMainThread)
        let key = CFHash(observer)
        guard let entry = entries[key], CFEqual(entry.observer, observer) else { return }
        entry.deliver(.changed)
    }

    static func start(pid: pid_t, event: @escaping (GameFocusMonitor.Event) -> Void) throws -> GameFocusMonitor.Registration {
        precondition(Thread.isMainThread)
        enum Failure: Error { case observer(AXError), notification(AXError), collision }
        var created: AXObserver?
        let result = AXObserverCreate(pid, { observer, element, notification, refcon in
            AXFocusRegistration.callback(observer, element, notification, refcon)
        }, &created)
        guard result == .success, let observer = created else { throw Failure.observer(result) }
        let element = AXUIElementCreateApplication(pid)
        let key = CFHash(observer)
        guard entries[key] == nil else { throw Failure.collision }
        let added = AXObserverAddNotification(observer, element, kAXFocusedWindowChangedNotification as CFString, nil)
        guard added == .success else { throw Failure.notification(added) }
        let process = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        let token = AXFocusRegistration(observer: observer, element: element, process: process)
        entries[key] = Entry(observer: observer, deliver: event)
        process.setEventHandler { event(.processExited) }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        process.resume()
        return token
    }

    func cancel() {
        precondition(Thread.isMainThread)
        guard !cancelled else { return }
        cancelled = true
        Self.entries.removeValue(forKey: CFHash(observer))
        process.cancel()
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        // Removal can fail after target death; local state is already terminal.
        _ = AXObserverRemoveNotification(observer, element, kAXFocusedWindowChangedNotification as CFString)
    }
}
