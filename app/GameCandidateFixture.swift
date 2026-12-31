import AppKit

@main enum GameCandidateFixture {
    enum Lost: Error { case candidate }
    final class State {
        var focused = 1
        var frame = CGRect(x: 1, y: 2, width: 100, height: 100)
        var secure = false
        var alive = true
        var foreground = true
        var acquisitions = 0
    }
    struct Pin { let identity: Int; let frame: CGRect }
    struct Probe: GameCandidateProbe {
        let state: State
        func acquire(pickerOwnerPID: pid_t?) throws -> (Pin, String, String) {
            guard pickerOwnerPID == nil || pickerOwnerPID == 42 else { throw Lost.candidate }
            state.acquisitions += 1
            return (Pin(identity: state.focused, frame: state.frame), "App", "Window")
        }
        func validate(_ window: Pin) throws {
            guard state.alive, state.foreground, !state.secure,
                  state.focused == window.identity, state.frame == window.frame else { throw Lost.candidate }
        }
    }
    static func main() throws {
        let state = State(), probe = Probe(state: state)
        let candidate = try GameInputCandidate.acquire(using: probe, pickerOwnerPID: 42)
        precondition(candidate.appLabel == "App" && candidate.windowLabel == "Window")
        let initial = try candidate.validatedWindow()
        precondition(initial.identity == 1)
        func rejected(_ change: () -> Void, reset: () -> Void) {
            change()
            do { _ = try candidate.validatedWindow(); preconditionFailure("accepted changed candidate") }
            catch { }
            reset()
            precondition(state.acquisitions == 1)
        }
        rejected({ state.focused = 2 }, reset: { state.focused = 1 }) // same owner PID
        rejected({ state.secure = true }, reset: { state.secure = false })
        rejected({ state.alive = false }, reset: { state.alive = true })
        rejected({ state.frame.origin.x += 1 }, reset: { state.frame.origin.x -= 1 })
        rejected({ state.foreground = false }, reset: { state.foreground = true })
        do { _ = try GameInputCandidate.acquire(using: probe, pickerOwnerPID: 43); preconditionFailure("accepted wrong owner") }
        catch { }
        let final = try candidate.validatedWindow()
        precondition(final.identity == 1 && state.acquisitions == 1)
        print("game candidate fixture passed")
    }
}
