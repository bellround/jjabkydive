@main
enum GameWindowConfirmationRegression {
    static func main() {
        func make(_ capture: Bool = true, token: String = "selection", revision: UInt64 = 1,
                  captureName: String? = "게임", oneShot: Bool = true) -> GameWindowConfirmation {
            GameWindowConfirmation(token: token, revision: revision, captureAvailable: capture, captureName: captureName,
                                   targetAvailable: true, targetName: "stale picker target", pickerOneShot: oneShot)
        }
        var normal = make()
        precondition(normal.captureLabel == "게임" && normal.targetLabel == "현재 입력 대상 없음")
        precondition(normal.phase == .waiting && normal.canCheck && !normal.canContinue)
        precondition(normal.status.contains("맨 앞으로") && normal.pickerWarning?.contains("한 번만") == true)
        precondition(!normal.confirm(token: "selection", revision: 1))
        precondition(normal.check(token: "old", revision: 1) == nil && normal.check(token: "selection", revision: 0) == nil)
        let first = normal.check(token: "selection", revision: 1)!
        precondition(normal.phase == .checking && !normal.canCheck && !normal.canContinue)
        precondition(!normal.receiveForeground(token: "selection", revision: 1, attempt: first + 1, available: true, name: "게임"))
        precondition(normal.receiveForeground(token: "selection", revision: 1, attempt: first, available: false, name: "ignored"))
        precondition(normal.phase == .waiting && normal.canCheck && normal.targetLabel == "현재 입력 대상 없음")
        let second = normal.check(token: "selection", revision: 1)!
        precondition(!normal.receiveForeground(token: "selection", revision: 1, attempt: first, available: true, name: "old"))
        precondition(normal.receiveForeground(token: "selection", revision: 1, attempt: second, available: true, name: "게임"))
        precondition(normal.targetLabel == "게임" && normal.canContinue && normal.status.contains("이름이 같아도"))
        let third = normal.check(token: "selection", revision: 1)!
        precondition(!normal.canContinue && normal.targetLabel == "현재 입력 대상 없음")
        precondition(normal.receiveForeground(token: "selection", revision: 1, attempt: third, available: true, name: "게임"))
        precondition(normal.confirm(token: "selection", revision: 1))
        precondition(!normal.confirm(token: "selection", revision: 1) && !normal.cancel(token: "selection", revision: 1))

        var missing = make(false)
        precondition(!missing.canCheck && !missing.canContinue && missing.status.contains("취소"))
        precondition(missing.cancel(token: "selection", revision: 1) && !missing.cancel(token: "selection", revision: 1))
        var unknown = make(captureName: " ", oneShot: false)
        precondition(unknown.captureLabel == "이름 없음" && unknown.pickerWarning == nil)
        let attempt = unknown.check(token: "selection", revision: 1)!
        precondition(unknown.receiveForeground(token: "selection", revision: 1, attempt: attempt, available: true, name: nil))
        precondition(unknown.targetLabel == "이름 없음" && unknown.canContinue)
        precondition(!make(token: "").canCheck)
        var stale = make()
        let old = stale.check(token: "selection", revision: 1)!
        stale.invalidate()
        precondition(stale.phase == .stale && !stale.canContinue && stale.status.contains("취소"))
        precondition(!stale.receiveForeground(token: "selection", revision: 1, attempt: old, available: true, name: "game"))
        precondition(stale.cancel(token: "selection", revision: 1))
        var replaced = make(revision: 2)
        precondition(!replaced.cancel(token: "selection", revision: 1) && replaced.phase == .waiting)
        print("Game window confirmation state regressions passed")
    }
}
