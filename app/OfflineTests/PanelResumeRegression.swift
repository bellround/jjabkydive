@main
enum PanelResumeRegression {
    static func main() {
        let locked = PanelPauseNotice.text(askLocked: true)
        let available = PanelPauseNotice.text(askLocked: false)
        precondition(locked == "재개할 수 없어. 중지해 줘.\n새 요청도 지금은 사용할 수 없어.")
        precondition(available == "재개할 수 없어. 중지한 뒤\n새 요청을 직접 시작해 줘.")
        precondition([locked, available].allSatisfy { $0.contains("중지") && !$0.contains("자동") })
        print("Panel pause notice regressions passed")
    }
}
