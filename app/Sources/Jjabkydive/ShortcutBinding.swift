/// Main-thread transaction. The adapters own OS registration and preference storage.
struct ShortcutBinding<Handle> {
    struct Registration {
        let name: String
        let id: UInt32
        let handle: Handle
    }

    private(set) var active: Registration?
    // If rollback could not remove the candidate, never route its events. Retry
    // cleanup before making another replacement, not in the background.
    private var inactive: Registration?
    private var nextID: UInt32 = 3 // ID 2 is reserved for drawing.

    func accepts(_ id: UInt32) -> Bool { active?.id == id }

    mutating func activate(_ name: String, register: (String, UInt32) -> Handle?,
                           unregister: (Handle) -> Bool, save: ((String) -> Void)? = nil) -> Bool {
        if active?.name == name { return true }
        if let inactive {
            guard unregister(inactive.handle) else { return false }
            self.inactive = nil
        }
        guard nextID < UInt32.max else { return false }
        let id = nextID
        nextID += 1 // A queued event must not be mistaken for a later binding.
        guard let handle = register(name, id) else { return false }
        let candidate = Registration(name: name, id: id, handle: handle)
        if let active, !unregister(active.handle) {
            if !unregister(handle) { inactive = candidate }
            return false
        }
        active = candidate
        save?(name)
        return true
    }
}
