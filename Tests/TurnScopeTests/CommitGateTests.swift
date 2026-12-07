import XCTest
@testable import TurnScope

final class CommitGateTests: XCTestCase {
    func testCloseAfterCommitFailsAndGateStaysCommitted() throws {
        let gate = CommitGate(onCommit: {})
        try gate.commit()
        XCTAssertFalse(gate.close())
        XCTAssertEqual(gate.current, .committed)
    }

    func testCommitAfterCloseThrowsCancellationError() {
        let gate = CommitGate(onCommit: {})
        XCTAssertTrue(gate.close())
        XCTAssertThrowsError(try gate.commit()) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(gate.current, .closed)
    }

    func testRepeatedCommitCallsOnCommitExactlyOnce() throws {
        let commits = Counter()
        let gate = CommitGate(onCommit: { commits.increment() })
        try gate.commit()
        try gate.commit()
        XCTAssertEqual(commits.count, 1)
    }

    func testSecondCloseReportsAlreadyClosed() {
        let gate = CommitGate(onCommit: {})
        XCTAssertTrue(gate.close())
        XCTAssertFalse(gate.close())
    }

    /// Races `commit()` against `close()` from two concurrent tasks, many times. In every round exactly
    /// one side must win: either commit succeeded and close reported false, or close won and commit threw.
    func testConcurrentCommitAndCloseHaveExactlyOneWinner() async {
        for _ in 0..<500 {
            let gate = CommitGate(onCommit: {})
            async let committed: Bool = Task.detached { (try? gate.commit()) != nil }.value
            async let closed: Bool = Task.detached { gate.close() }.value
            let (didCommit, didClose) = await (committed, closed)
            XCTAssertNotEqual(didCommit, didClose, "exactly one of commit/close must win")
            XCTAssertEqual(gate.current, didCommit ? .committed : .closed)
        }
    }
}
