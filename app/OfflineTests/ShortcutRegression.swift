@main
enum ShortcutRegression {
    final class Fake {
        var saved: String?
        var live: [UInt32: String] = [:]
        var occupied: Set<String> = []
        var failRemoval: Set<String> = []
        var calls: [String] = []

        init(saved: String?) { self.saved = saved }

        func register(_ name: String, _ id: UInt32) -> UInt32? {
            calls.append("register \(name)")
            guard !occupied.contains(name), !live.values.contains(name) else { return nil }
            live[id] = name
            return id
        }

        func unregister(_ id: UInt32) -> Bool {
            guard let name = live[id] else { return false }
            calls.append("unregister \(name)")
            guard !failRemoval.contains(name) else { return false }
            live.removeValue(forKey: id)
            return true
        }

        func save(_ name: String) {
            calls.append("save \(name)")
            saved = name
        }

        func apply(_ name: String, to state: inout ShortcutBinding<UInt32>, persist: Bool = true) -> Bool {
            state.activate(name, register: register, unregister: unregister, save: persist ? save : nil)
        }
    }

    static func replacement() {
        let fake = Fake(saved: "A")
        var state = ShortcutBinding<UInt32>()
        precondition(fake.apply("A", to: &state, persist: false))
        let old = state.active!.id
        precondition(fake.calls == ["register A"] && state.accepts(old))
        fake.calls = []
        fake.occupied.insert("B")
        precondition(!fake.apply("B", to: &state))
        precondition(fake.calls == ["register B"] && fake.saved == "A" && fake.live == [old: "A"])
        precondition(state.accepts(old))
        fake.calls = []
        fake.occupied.remove("B")
        precondition(fake.apply("B", to: &state))
        let new = state.active!.id
        precondition(fake.calls == ["register B", "unregister A", "save B"] && fake.saved == "B")
        precondition(fake.live == [new: "B"] && !state.accepts(old) && state.accepts(new))
        fake.calls = []
        precondition(fake.apply("B", to: &state) && fake.calls.isEmpty)
    }

    static func startup() {
        let fake = Fake(saved: "B")
        fake.occupied = ["B"]
        var state = ShortcutBinding<UInt32>()
        precondition(!fake.apply("B", to: &state, persist: false))
        precondition(state.active == nil && fake.saved == "B" && fake.live.isEmpty)
        precondition(fake.calls == ["register B"] && !state.accepts(3) && !state.accepts(2))
        precondition(fake.apply("A", to: &state) && state.active?.name == "A" && fake.saved == "A")
    }

    static func rollback() {
        for cleanupFails in [false, true] {
            let fake = Fake(saved: "A")
            var state = ShortcutBinding<UInt32>()
            precondition(fake.apply("A", to: &state, persist: false))
            let old = state.active!.id
            fake.calls = []
            fake.failRemoval = cleanupFails ? ["A", "B"] : ["A"]
            precondition(!fake.apply("B", to: &state))
            let rejected = old + 1
            precondition(fake.calls == ["register B", "unregister A", "unregister B"])
            precondition(fake.saved == "A" && fake.live[old] == "A" && state.accepts(old) && !state.accepts(rejected))
            precondition(fake.live[rejected] == (cleanupFails ? "B" : nil))
            if cleanupFails {
                fake.calls = []
                precondition(!fake.apply("C", to: &state) && fake.calls == ["unregister B"])
            }
            fake.calls = []
            fake.failRemoval = []
            precondition(fake.apply("C", to: &state))
            precondition(fake.calls == (cleanupFails ? ["unregister B"] : []) + ["register C", "unregister A", "save C"])
            precondition(fake.saved == "C" && fake.live == [state.active!.id: "C"] && !state.accepts(rejected))
        }
    }

    static func main() {
        replacement()
        startup()
        rollback()
        print("Shortcut offline regressions passed")
    }
}
