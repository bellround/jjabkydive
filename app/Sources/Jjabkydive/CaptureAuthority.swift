import AppKit
import ScreenCaptureKit
import Carbon.HIToolbox

/// Public filter metadata, separated so selection validation can run offline.
struct CaptureSelection: Equatable {
    let windowStyle: Bool
    let windowIDs: [CGWindowID]
    let displayCount, applicationCount: Int
    let owner: pid_t
    let frame, contentRect: CGRect
    let scale: CGFloat

    var verifiable: Bool {
        let values = [frame.minX, frame.minY, frame.width, frame.height,
                      contentRect.minX, contentRect.minY, contentRect.width, contentRect.height, scale]
        return windowStyle && windowIDs.count == 1 && windowIDs[0] != 0 && displayCount == 0
            && applicationCount == 0 && owner > 0 && values.allSatisfy(\.isFinite)
            && frame.width > 0 && frame.height > 0 && contentRect.width > 0 && contentRect.height > 0 && scale > 0
    }
}

/// Actions.queue only. Selection proves what the user approved, not AX identity.
/// Capture and stream publication still need their own live authorization fences.
final class CaptureAuthority {
    struct Lease: Equatable {
        let task, scope: Int
        let nonce: UUID
        let selection: CaptureSelection
    }
    private var installed: (lease: Lease, filter: SCContentFilter)?
    private let lock = NSLock()
    private var generation = 0

    func invalidate() { lock.lock(); defer { lock.unlock() }; generation += 1; installed = nil }

    static func metadata(_ filter: SCContentFilter) -> CaptureSelection {
        let windows = filter.includedWindows
        return CaptureSelection(windowStyle: filter.style == .window,
                                windowIDs: windows.map(\.windowID), displayCount: filter.includedDisplays.count,
                                applicationCount: filter.includedApplications.count,
                                owner: windows.count == 1 ? windows[0].owningApplication?.processID ?? 0 : 0,
                                frame: windows.count == 1 ? windows[0].frame : .null,
                                contentRect: filter.contentRect, scale: CGFloat(filter.pointPixelScale))
    }

    /// The caller must pass the filter directly from a user-approved picker,
    /// tied to the current task. A failed replacement revokes the old lease.
    func install(pickerFilter filter: SCContentFilter, task: Int, scope: Int, target: pid_t, focusOnly: Bool) throws -> Lease {
        lock.lock(); generation += 1; let stamp = generation; installed = nil; lock.unlock()
        let selection = Self.metadata(filter)
        guard !focusOnly, selection.verifiable, selection.owner == target else {
            throw Failure("The approved selection is not a verifiable single target window.")
        }
        let lease = Lease(task: task, scope: scope, nonce: UUID(), selection: selection)
        lock.lock()
        guard generation == stamp else { lock.unlock(); throw Failure("The approved selection is stale.") }
        installed = (lease, filter); lock.unlock()
        return lease
    }

    /// Shared authority check for both capture and stream preparation. This is
    /// not a publication fence and does not validate secure input or AX focus.
    func validated(_ lease: Lease, task: Int, scope: Int, target: pid_t, focusOnly: Bool) throws -> SCContentFilter {
        lock.lock(); let installed = self.installed; lock.unlock()
        guard !focusOnly, let installed, installed.lease == lease, task == lease.task, scope == lease.scope,
              target == lease.selection.owner, Self.metadata(installed.filter) == lease.selection else {
            throw Failure("The approved window selection is missing, stale, or unverifiable.")
        }
        lock.lock(); let stillInstalled = self.installed?.lease == lease; lock.unlock()
        guard stillInstalled else { throw Failure("The approved window selection is stale.") }
        return installed.filter
    }

    /// Image-only. `current` must perform live task, scope, owner, focus and
    /// authorization checks on an appropriate executor; it must not infer AX
    /// correspondence from metadata. Callers must revalidate at publication.
    func image(lease: Lease, task: Int, scope: Int, target: pid_t, focusOnly: Bool,
               current: @escaping () async -> Bool,
               provider: @escaping (SCContentFilter, SCStreamConfiguration) async throws -> CGImage = {
                   try await SCScreenshotManager.captureImage(contentFilter: $0, configuration: $1)
               }) async throws -> ImageOnlyCapture<CGImage> {
        let selection = lease.selection
        let config = SCStreamConfiguration()
        let dimensions = try ImageOnlyCapture<CGImage>.dimensions(selection)
        config.width = dimensions.width; config.height = dimensions.height
        config.includeChildWindows = false
        config.showsCursor = false
        config.colorSpaceName = CGColorSpace.sRGB
        return try await ImageOnlyCapture<CGImage>.acquire(validate: {
            guard !Task.isCancelled, !IsSecureEventInputEnabled(), await current(),
                  !Task.isCancelled, !IsSecureEventInputEnabled() else { return false }
            return (try? self.validated(lease, task: task, scope: scope, target: target, focusOnly: focusOnly)) != nil
        }, capture: {
            let filter = try self.validated(lease, task: task, scope: scope, target: target, focusOnly: focusOnly)
            return try await provider(filter, config)
        }, validateImage: { $0.width == dimensions.width && $0.height == dimensions.height })
    }
}

/// Deliberately contains no mapping, version, crop, or coordinates.
struct ImageOnlyCapture<Image> {
    let image: Image

    static func dimensions(_ selection: CaptureSelection) throws -> (width: Int, height: Int) {
        let width = (selection.contentRect.width * selection.scale).rounded()
        let height = (selection.contentRect.height * selection.scale).rounded()
        guard selection.verifiable, width.isFinite, height.isFinite,
              width >= 1, height >= 1, width <= 8192, height <= 8192,
              width * height <= 33_554_432 else { throw Failure("Window capture dimensions are unsupported.") }
        return (Int(width), Int(height))
    }

    static func acquire(validate: () async -> Bool, capture: () async throws -> Image,
                        validateImage: (Image) -> Bool) async throws -> Self {
        guard !Task.isCancelled, await validate(), !Task.isCancelled else { throw Failure("Window capture authorization was lost.") }
        let image = try await capture()
        guard !Task.isCancelled, validateImage(image), await validate(), !Task.isCancelled else {
            throw Failure("Window capture authorization was lost or the image was invalid.")
        }
        return Self(image: image)
    }
}
