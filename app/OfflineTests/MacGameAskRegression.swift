import Foundation

@main enum MacGameAskRegression {
    static func main() {
        let job = TaskUI(id: 42, focused: false)
        let game = job.ask("fake game", mode: "once", fields: ["model": "game", "mathbong_model": "fake"], screen: nil)!
        precondition(game["model"] as? String == "game")
        precondition(game["mathbong_model"] as? String == "fake")
        precondition(game["platform"] as? String == "darwin")
        precondition(game["capabilities"] as? [String] == TaskUI.capabilities + ["macos_game_only"])
        for fields in [["model": "sonnet"], [:]] {
            let ordinary = job.ask("fake nongame", mode: "once", fields: fields, screen: nil)!
            precondition(ordinary["platform"] == nil)
            precondition(ordinary["capabilities"] as? [String] == TaskUI.capabilities)
        }
        print("MacGameAskRegression passed")
    }
}
