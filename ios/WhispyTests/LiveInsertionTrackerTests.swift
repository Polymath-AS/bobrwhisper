import XCTest
@testable import Whispy

final class LiveInsertionTrackerTests: XCTestCase {
    func testIncrementalAppendAndUnstableRevision() {
        var tracker = LiveInsertionTracker()
        var field = "Hi "

        // 1. Initial partial
        let s1 = SharedLiveSnapshot(sessionID: 1, revision: 1, stableText: "", unstableText: "ther")
        XCTAssertEqual(
            tracker.apply(snapshot: s1, documentContextBeforeInput: field),
            .edit(deleteBackwardCount: 0, insertText: "ther")
        )
        field = applyEdit(field, delete: 0, insert: "ther")
        XCTAssertEqual(field, "Hi ther")

        // 2. Unstable revises "ther" -> "there friend"
        let s2 = SharedLiveSnapshot(sessionID: 1, revision: 2, stableText: "there ", unstableText: "friend")
        XCTAssertEqual(
            tracker.apply(snapshot: s2, documentContextBeforeInput: field),
            .edit(deleteBackwardCount: 0, insertText: "e friend")
        )
        field = applyEdit(field, delete: 0, insert: "e friend")
        XCTAssertEqual(field, "Hi there friend")

        // 3. Mid-utterance word correction: "there friend" -> "there folks!"
        let s3 = SharedLiveSnapshot(sessionID: 1, revision: 3, stableText: "there folks!", unstableText: "", phase: .final)
        XCTAssertEqual(
            tracker.apply(snapshot: s3, documentContextBeforeInput: field),
            .edit(deleteBackwardCount: 5, insertText: "olks!")
        )
        field = applyEdit(field, delete: 5, insert: "olks!")
        XCTAssertEqual(field, "Hi there folks!")
        XCTAssertEqual(tracker.activeSessionID, 0)
    }

    func testIgnoresDuplicateAndOutOfOrderRevisions() {
        var tracker = LiveInsertionTracker()
        let s2 = SharedLiveSnapshot(sessionID: 5, revision: 2, stableText: "hello")
        XCTAssertEqual(
            tracker.apply(snapshot: s2, documentContextBeforeInput: ""),
            .edit(deleteBackwardCount: 0, insertText: "hello")
        )

        let s2Dup = SharedLiveSnapshot(sessionID: 5, revision: 2, stableText: "hello")
        XCTAssertEqual(tracker.apply(snapshot: s2Dup, documentContextBeforeInput: "hello"), .none)

        let s1Stale = SharedLiveSnapshot(sessionID: 5, revision: 1, stableText: "he")
        XCTAssertEqual(tracker.apply(snapshot: s1Stale, documentContextBeforeInput: "hello"), .none)
    }

    func testDetachesSafelyWhenCursorMovesOrUserEditsManually() {
        var tracker = LiveInsertionTracker()
        let s1 = SharedLiveSnapshot(sessionID: 7, revision: 1, stableText: "draft ", unstableText: "one")
        XCTAssertEqual(
            tracker.apply(snapshot: s1, documentContextBeforeInput: "Prefix: "),
            .edit(deleteBackwardCount: 0, insertText: "draft one")
        )

        // User moved cursor elsewhere, so documentContextBeforeInput no longer ends with "draft one"
        let s2 = SharedLiveSnapshot(sessionID: 7, revision: 2, stableText: "draft two", unstableText: "", phase: .final)
        XCTAssertEqual(
            tracker.apply(snapshot: s2, documentContextBeforeInput: "Prefix: dra"),
            .detached(availableText: "draft two")
        )
        XCTAssertEqual(tracker.pendingInsertText, "draft two")

        tracker.markManualInsertCompleted()
        XCTAssertNil(tracker.pendingInsertText)
        XCTAssertFalse(tracker.isDetached)
    }

    func testDetachesWhenFieldIsClearedOrSecure() {
        var tracker = LiveInsertionTracker()
        let s1 = SharedLiveSnapshot(sessionID: 8, revision: 1, stableText: "hello")
        _ = tracker.apply(snapshot: s1, documentContextBeforeInput: nil)

        let s2 = SharedLiveSnapshot(sessionID: 8, revision: 2, stableText: "hello world")
        XCTAssertEqual(
            tracker.apply(snapshot: s2, documentContextBeforeInput: nil),
            .detached(availableText: "hello world")
        )
    }

    func testUnicodeEmojiGraphemeClusterDiffing() {
        var tracker = LiveInsertionTracker()
        var field = ""

        let s1 = SharedLiveSnapshot(sessionID: 11, revision: 1, stableText: "ship ", unstableText: "🚀 now")
        XCTAssertEqual(
            tracker.apply(snapshot: s1, documentContextBeforeInput: field),
            .edit(deleteBackwardCount: 0, insertText: "ship 🚀 now")
        )
        field = applyEdit(field, delete: 0, insert: "ship 🚀 now")

        let s2 = SharedLiveSnapshot(sessionID: 11, revision: 2, stableText: "ship 🚀 today", phase: .final)
        XCTAssertEqual(
            tracker.apply(snapshot: s2, documentContextBeforeInput: field),
            .edit(deleteBackwardCount: 3, insertText: "today")
        )
        field = applyEdit(field, delete: 3, insert: "today")
        XCTAssertEqual(field, "ship 🚀 today")
    }

    func testNewSessionResetsPreviousSessionState() {
        var tracker = LiveInsertionTracker()
        let s1 = SharedLiveSnapshot(sessionID: 1, revision: 1, stableText: "first")
        _ = tracker.apply(snapshot: s1, documentContextBeforeInput: "")

        let s2 = SharedLiveSnapshot(sessionID: 2, revision: 1, stableText: "second", phase: .final)
        XCTAssertEqual(
            tracker.apply(snapshot: s2, documentContextBeforeInput: "first "),
            .edit(deleteBackwardCount: 0, insertText: "second")
        )
    }

    private func applyEdit(_ text: String, delete: Int, insert: String) -> String {
        String(text.dropLast(delete)) + insert
    }
}
