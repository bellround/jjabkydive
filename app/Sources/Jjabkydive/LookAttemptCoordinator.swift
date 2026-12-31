import Foundation

/// Main-queue owned. A token is installed before capture or publication starts.
final class LookAttemptCoordinator {
    struct Binding: Equatable {
        let task: Int
        let job: ObjectIdentifier
        let generation: UInt64
        let epoch: Int
    }
    enum Exposure: Equatable { case zero, partial, full, unknown }
    struct Settlement {
        let binding: Binding
        let exposure: Exposure
    }
    struct Token: Hashable { fileprivate let id = UUID() }
    private struct Entry {
        let binding: Binding
        var revoke: (() -> Exposure)?
    }
    private var entries: [Token: Entry] = [:]
    private let retire: (Binding, Exposure) -> Void
    init(retire: @escaping (Binding, Exposure) -> Void) { self.retire = retire }

    func begin(_ binding: Binding, schedule: (@escaping () -> Void) -> Void) -> Token {
        let token = Token()
        entries[token] = Entry(binding: binding, revoke: nil)
        schedule { [weak self] in self?.fail(token) }
        return token
    }
    func active(_ token: Token) -> Bool { entries[token] != nil }
    func attach(_ token: Token, revoke: @escaping () -> Exposure) {
        guard var entry = entries[token] else { _ = revoke(); return }
        entry.revoke = revoke
        entries[token] = entry
    }
    func complete(_ token: Token, published: Bool) {
        if published { entries.removeValue(forKey: token) }
        else { fail(token) }
    }
    func fail(_ token: Token) {
        guard let entry = entries.removeValue(forKey: token) else { return }
        retire(entry.binding, entry.revoke?() ?? .zero)
    }
    /// Detach everything before revocation: a synchronous writer callback must
    /// not invoke retirement or claim a later task's transition.
    func detachAndRevoke() -> [Settlement] {
        let pending = Array(entries.values)
        entries.removeAll()
        return pending.map { Settlement(binding: $0.binding, exposure: $0.revoke?() ?? .zero) }
    }

    static func currentExposure(_ settlements: [Settlement], task: Int, job: ObjectIdentifier?, generation: UInt64?) -> Exposure? {
        let matching = settlements.filter { $0.binding.task == task && $0.binding.job == job && $0.binding.generation == generation }
        guard let first = matching.first?.exposure else { return nil }
        return matching.allSatisfy { $0.exposure == first } ? first : .unknown
    }

    static func merge(_ first: Exposure?, _ second: Exposure?) -> Exposure? {
        guard let first else { return second }
        guard let second else { return first }
        return first == second ? first : .unknown
    }

    struct Terminal {
        let exposure: Exposure?
        let evidence: String
        func render(_ reason: String) -> String {
            guard let exposure else { return reason }
            return reason + "\n" + LookAttemptCoordinator.notice(exposure, evidence: evidence)
        }
    }

    static func notice(_ exposure: Exposure, evidence: String) -> String {
        let disclosure: String
        switch exposure {
        case .zero: disclosure = "이 화면 결과는 자식 프로세스에 쓰이지 않았어."
        case .partial: disclosure = "화면 결과의 일부 바이트가 자식 프로세스에 노출됐을 수 있어."
        case .full: disclosure = "화면 결과를 모두 썼지만 자식 프로세스가 받았는지는 확인되지 않았어."
        case .unknown: disclosure = "화면 결과의 전달 범위를 확인할 수 없어."
        }
        return "화면 결과 전달이 중단됐어. 다시 시도하지 않았어.\n" + disclosure + "\n" + evidence
    }
}
