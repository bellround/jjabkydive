import Foundation

@main
struct ResumeTransactionRegression {
    static func main() {
        let scope = ResumeTransaction.Scope(task: "task", generation: 2, epoch: 3)
        let stale = ResumeTransaction.Scope(task: "task", generation: 1, epoch: 3)
        func callback(_ tx: ResumeTransaction, _ id: UInt64, tagged: Bool = false,
                      empty: Bool = false, scope: ResumeTransaction.Scope? = nil) -> ResumeTransaction.Callback {
            .init(id: id, scope: scope ?? tx.scope, resumeID: tagged ? tx.nonce : nil, isEmptyLook: empty)
        }
        func reading() -> ResumeTransaction {
            var tx = ResumeTransaction(scope: scope, capacity: 2)
            precondition(tx.resumePublished(scope: scope) == .proceed)
            let look = callback(tx, 10, tagged: true, empty: true)
            precondition(tx.receive(look) == .beginRead(look))
            return tx
        }
        var tx = ResumeTransaction(scope: scope, capacity: 2)
        let other = ResumeTransaction(scope: scope, capacity: 2)
        precondition(tx.nonce != other.nonce)
        let look = callback(tx, 10, tagged: true, empty: true)
        precondition(tx.receive(look, publicationProven: true) == .beginRead(look))
        precondition(tx.phase == .reading)
        precondition(tx.resultPublished(scope: scope) == .proceed)
        let first = callback(tx, 11)
        let second = callback(tx, 12)
        precondition(tx.receive(first) == .buffered)
        precondition(tx.beginCommit(scope: scope) == .proceed)
        precondition(tx.receive(second) == .buffered)
        precondition(tx.resumePublished(scope: scope) == .proceed)
        precondition(tx.commitSucceeded(scope: scope) == .completed([first, second]))
        precondition(tx.phase == .complete && tx.commitSucceeded(scope: scope) == .ignored)

        var early = ResumeTransaction(scope: scope, capacity: 1)
        precondition(early.receive(callback(early, 1, tagged: true, empty: true)) == .retired(.ambiguous))
        var mismatch = ResumeTransaction(scope: scope, capacity: 1)
        precondition(mismatch.resumePublished(scope: scope) == .proceed)
        precondition(mismatch.receive(callback(mismatch, 1, tagged: true)) == .retired(.mismatch))
        var wrongNonce = ResumeTransaction(scope: scope, capacity: 1)
        precondition(wrongNonce.resumePublished(scope: scope) == .proceed)
        precondition(wrongNonce.receive(callback(other, 1, tagged: true, empty: true)) == .retired(.mismatch))
        var wrongScope = reading()
        precondition(wrongScope.resultPublished(scope: stale) == .retired(.invalidated))
        var wrongCallbackScope = reading()
        precondition(wrongCallbackScope.receive(callback(wrongCallbackScope, 11, scope: stale)) == .retired(.mismatch))
        var duringRead = reading()
        precondition(duringRead.receive(callback(duringRead, 11)) == .retired(.ambiguous))
        var duplicate = reading()
        precondition(duplicate.resultPublished(scope: scope) == .proceed)
        precondition(duplicate.receive(callback(duplicate, 10)) == .retired(.duplicate))
        var old = reading()
        precondition(old.resultPublished(scope: scope) == .proceed)
        precondition(old.receive(callback(old, 9)) == .retired(.outOfOrder))
        var taggedAgain = reading()
        precondition(taggedAgain.resultPublished(scope: scope) == .proceed)
        precondition(taggedAgain.receive(callback(taggedAgain, 11, tagged: true, empty: true)) == .retired(.duplicate))
        var overflow = reading()
        precondition(overflow.resultPublished(scope: scope) == .proceed)
        precondition(overflow.receive(callback(overflow, 11)) == .buffered)
        precondition(overflow.receive(callback(overflow, 12)) == .buffered)
        precondition(overflow.receive(callback(overflow, 13)) == .retired(.overflow))
        precondition(overflow.commitSucceeded(scope: scope) == .ignored)
        for reason in 0..<4 {
            var cancelled = reading()
            precondition(cancelled.resultPublished(scope: scope) == .proceed)
            precondition(cancelled.receive(callback(cancelled, 11)) == .buffered)
            switch reason {
            case 0: precondition(cancelled.invalidate() == .retired(.invalidated))
            case 1: precondition(cancelled.timeout() == .retired(.timeout))
            case 2: precondition(cancelled.fail() == .retired(.failure))
            default: precondition(cancelled.publicationAmbiguous() == .retired(.ambiguous))
            }
            precondition(cancelled.beginCommit(scope: scope) == .ignored)
            precondition(cancelled.commitSucceeded(scope: scope) == .ignored)
        }
        var duplicateNotice = ResumeTransaction(scope: scope, capacity: 1)
        precondition(duplicateNotice.resumePublished(scope: scope) == .proceed)
        precondition(duplicateNotice.resumePublished(scope: scope) == .retired(.duplicate))
        var illegal = ResumeTransaction(scope: scope, capacity: 1)
        precondition(illegal.beginCommit(scope: scope) == .retired(.ambiguous))
        print("ResumeTransactionRegression passed")
    }
}
