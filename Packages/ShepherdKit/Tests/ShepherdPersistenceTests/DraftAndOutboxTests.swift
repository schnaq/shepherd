import Foundation
import GRDB
import ShepherdCore
import XCTest
@testable import ShepherdPersistence

final class DraftStoreTests: XCTestCase {
    func testDraftSurvivesAReopenOfTheDatabase() async throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("shepherd-draft-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("db.sqlite")

        let draft = PersistenceFixtures.draft()
        do {
            let database = try DatabaseManager(url: url)
            try await database.saveDraft(draft)
        }

        // A fresh manager over the same file is what an app relaunch looks like.
        let reopened = try DatabaseManager(url: url)
        let loaded = try await reopened.fetchDraft(prID: draft.prID)
        XCTAssertEqual(loaded, draft)
    }

    func testDraftRoundTripKeepsCommentOrderAndRanges() async throws {
        let database = try DatabaseManager.inMemory()
        let draft = PersistenceFixtures.draft()
        try await database.saveDraft(draft)

        let loaded = try await database.fetchDraft(prID: draft.prID)
        XCTAssertEqual(loaded?.verdict, .requestChanges)
        XCTAssertEqual(loaded?.summaryBody, "Please fix the token handling.")
        XCTAssertEqual(loaded?.basedOnHeadOid, "abc123")
        XCTAssertEqual(loaded?.comments.map(\.path), draft.comments.map(\.path))
        XCTAssertEqual(loaded?.comments[1].startLine, 15)
        XCTAssertEqual(loaded?.comments[1].side, .left)
        XCTAssertEqual(loaded?.comments[0].localID, draft.comments[0].localID)
    }

    func testSavingADraftReplacesItsComments() async throws {
        let database = try DatabaseManager.inMemory()
        var draft = PersistenceFixtures.draft()
        try await database.saveDraft(draft)

        draft.comments = [draft.comments[0]]
        try await database.saveDraft(draft)

        let loaded = try await database.fetchDraft(prID: draft.prID)
        XCTAssertEqual(loaded?.comments.count, 1)
    }

    func testDiscardingAReviewRemovesItsComments() async throws {
        let database = try DatabaseManager.inMemory()
        let draft = PersistenceFixtures.draft()
        try await database.saveDraft(draft)
        _ = try await database.discardReview(prID: draft.prID)

        let loaded = try await database.fetchDraft(prID: draft.prID)
        XCTAssertNil(loaded)

        let orphanCount = try await database.writer.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM draft_comments") ?? 0
        }
        XCTAssertEqual(orphanCount, 0)
    }

    func testUpsertingACommentCreatesTheDraftWhenNeeded() async throws {
        let database = try DatabaseManager.inMemory()
        let comment = DraftComment(
            path: "Sources/App/View.swift",
            line: 7,
            side: .right,
            body: "Typo."
        )
        try await database.upsertDraftComment(comment, prID: "PR_9", headRefOid: "head9")

        let loaded = try await database.fetchDraft(prID: "PR_9")
        XCTAssertEqual(loaded?.basedOnHeadOid, "head9")
        XCTAssertEqual(loaded?.comments.count, 1)
        XCTAssertEqual(loaded?.comments.first?.body, "Typo.")
        XCTAssertNil(loaded?.verdict)
    }

    func testDeletingASingleComment() async throws {
        let database = try DatabaseManager.inMemory()
        let draft = PersistenceFixtures.draft()
        try await database.saveDraft(draft)

        try await database.deleteDraftComment(localID: draft.comments[0].localID)
        let loaded = try await database.fetchDraft(prID: draft.prID)
        XCTAssertEqual(loaded?.comments.count, 1)
        XCTAssertEqual(loaded?.comments.first?.localID, draft.comments[1].localID)
    }


    func testASentDraftKeepsACommentEditedSinceAndGoesWhenNothingIsLeft() async throws {
        let database = try DatabaseManager.inMemory()
        let sent = PersistenceFixtures.draft()
        var edited = sent
        edited.comments[1].body = "Rewritten since."
        try await database.saveDraft(edited)

        try await database.deleteSentDraft(sent)
        let left = try await database.fetchDraft(prID: sent.prID)
        XCTAssertEqual(left?.comments.map(\.body), ["Rewritten since."])

        try await database.saveDraft(sent)
        try await database.deleteSentDraft(sent)
        let gone = try await database.fetchDraft(prID: sent.prID)
        XCTAssertNil(gone)
    }

    func testSavingASummaryNeverCreatesAnEmptyDraftAndKeepsTheComments() async throws {
        let database = try DatabaseManager.inMemory()
        try await database.saveDraftSummary(" \n", prID: "PR_9", headRefOid: "head9")
        let none = try await database.fetchDraft(prID: "PR_9")
        XCTAssertNil(none)

        try await database.saveDraftSummary("Half a thought", prID: "PR_9", headRefOid: "head9")
        let created = try await database.fetchDraft(prID: "PR_9")
        XCTAssertEqual(created?.summaryBody, "Half a thought")
        XCTAssertEqual(created?.basedOnHeadOid, "head9")

        try await database.saveDraftSummary("", prID: "PR_9", headRefOid: "head9")
        let cleared = try await database.fetchDraft(prID: "PR_9")
        XCTAssertNil(cleared, "an emptied draft goes")

        let draft = PersistenceFixtures.draft()
        try await database.saveDraft(draft)
        try await database.saveDraftSummary("New", prID: draft.prID, headRefOid: "other")
        let updated = try await database.fetchDraft(prID: draft.prID)
        XCTAssertEqual(updated?.summaryBody, "New")
        XCTAssertEqual(updated?.comments, draft.comments)
        XCTAssertEqual(updated?.basedOnHeadOid, draft.basedOnHeadOid)
    }

    func testTheFirstCommentAnchorsASummaryOnlyDraftToItsOwnHead() async throws {
        let database = try DatabaseManager.inMemory()
        try await database.saveDraftSummary("Half a thought", prID: "PR_9", headRefOid: "old")
        let comment = DraftComment(path: "A.swift", line: 7, side: .right, body: "Typo.")
        try await database.upsertDraftComment(comment, prID: "PR_9", headRefOid: "new")
        let anchored = try await database.fetchDraft(prID: "PR_9")
        XCTAssertEqual(anchored?.basedOnHeadOid, "new")

        // Editing it on a later head must not move it there.
        try await database.upsertDraftComment(comment, prID: "PR_9", headRefOid: "newer")
        let edited = try await database.fetchDraft(prID: "PR_9")
        XCTAssertEqual(edited?.basedOnHeadOid, "new")
        XCTAssertEqual(edited?.comments.count, 1)
    }

    func testPullRequestsWithDraftsAreListed() async throws {
        let database = try DatabaseManager.inMemory()
        try await database.saveDraft(PersistenceFixtures.draft(prID: "PR_1"))
        try await database.saveDraft(PersistenceFixtures.draft(prID: "PR_2"))

        let ids = try await database.pullRequestIDsWithDrafts()
        XCTAssertEqual(Set(ids), ["PR_1", "PR_2"])
    }
}

final class OutboxStoreTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_788_162_000)

    private func item(
        id: UUID = UUID(),
        action: OutboxAction = .resolveThread(threadID: "PRRT_1"),
        nextAttemptAt: Date = Date(timeIntervalSince1970: 0)
    ) -> OutboxItem {
        OutboxItem(
            id: id,
            prID: "PR_1",
            repo: PersistenceFixtures.repo,
            number: 128,
            action: action,
            createdAt: Date(timeIntervalSince1970: 1_788_161_000),
            attemptCount: 0,
            nextAttemptAt: nextAttemptAt,
            lastError: nil,
            state: .pending
        )
    }

    func testEnqueueAndDequeueRoundTripEveryActionKind() async throws {
        let database = try DatabaseManager.inMemory()
        let actions: [OutboxAction] = [
            .submitReview(PersistenceFixtures.draft()),
            .replyToComment(commentDatabaseID: 987_654_321, body: "Thanks!"),
            .resolveThread(threadID: "PRRT_1"),
            .unresolveThread(threadID: "PRRT_2"),
            .merge(method: "squash", expectedHeadOid: "abc123"),
            .markReadyForReview,
            .updateBranch(expectedHeadOid: "def456"),
        ]
        for (index, action) in actions.enumerated() {
            var queued = item(action: action)
            // Distinct creation times so the "oldest first" ordering is deterministic.
            queued.createdAt = Date(timeIntervalSince1970: 1_788_161_000 + Double(index))
            try await database.enqueue(queued)
        }

        let ready = try await database.claimReadyOutboxItems(now: now, limit: 50)
        XCTAssertEqual(ready.count, actions.count)
        XCTAssertEqual(ready.map(\.action), actions, "actions must round-trip exactly")
        XCTAssertTrue(ready.allSatisfy { $0.repo == PersistenceFixtures.repo })
        XCTAssertTrue(ready.allSatisfy { $0.number == 128 })
    }

    func testItemsWaitingOutTheirBackoffAreNotDequeued() async throws {
        let database = try DatabaseManager.inMemory()
        let due = item(nextAttemptAt: now.addingTimeInterval(-1))
        let notDue = item(nextAttemptAt: now.addingTimeInterval(60))
        try await database.enqueue(due)
        try await database.enqueue(notDue)

        let ready = try await database.claimReadyOutboxItems(now: now, limit: 50)
        XCTAssertEqual(ready.map(\.id), [due.id])
    }

    func testSucceedingRemovesTheRow() async throws {
        let database = try DatabaseManager.inMemory()
        let queued = item()
        try await database.enqueue(queued)
        try await database.markOutboxItemSucceeded(id: queued.id)

        let remaining = try await database.allOutboxItems()
        XCTAssertTrue(remaining.isEmpty)
        let pending = try await database.pendingOutboxCount()
        XCTAssertEqual(pending, 0)
    }

    func testFailingSchedulesAnExponentialRetry() async throws {
        let database = try DatabaseManager.inMemory()
        let queued = item()
        try await database.enqueue(queued)

        try await database.markOutboxItemFailed(id: queued.id, error: "offline", now: now)
        var stored = try await database.allOutboxItems()
        XCTAssertEqual(stored.first?.attemptCount, 1)
        XCTAssertEqual(stored.first?.lastError, "offline")
        XCTAssertEqual(stored.first?.state, .pending)
        XCTAssertEqual(
            stored.first?.nextAttemptAt.timeIntervalSince1970 ?? 0,
            now.addingTimeInterval(5).timeIntervalSince1970,
            accuracy: 0.001
        )

        try await database.markOutboxItemFailed(id: queued.id, error: "offline", now: now)
        stored = try await database.allOutboxItems()
        XCTAssertEqual(stored.first?.attemptCount, 2)
        XCTAssertEqual(
            stored.first?.nextAttemptAt.timeIntervalSince1970 ?? 0,
            now.addingTimeInterval(10).timeIntervalSince1970,
            accuracy: 0.001
        )
    }

    func testNonRetryableFailuresStopBeingDequeued() async throws {
        let database = try DatabaseManager.inMemory()
        let queued = item()
        try await database.enqueue(queued)
        try await database.markOutboxItemFailed(
            id: queued.id,
            error: "422 Validation Failed",
            now: now,
            retriable: false
        )

        let stored = try await database.allOutboxItems()
        XCTAssertEqual(stored.first?.state, .failed)

        let ready = try await database.claimReadyOutboxItems(
            now: now.addingTimeInterval(86_400),
            limit: 50
        )
        XCTAssertTrue(ready.isEmpty)
    }

    func testConflictedItemsAreParkedNotRetried() async throws {
        let database = try DatabaseManager.inMemory()
        let queued = item(action: .submitReview(PersistenceFixtures.draft()))
        try await database.enqueue(queued)
        try await database.markOutboxItemConflicted(id: queued.id, reason: "head moved")

        let stored = try await database.allOutboxItems()
        XCTAssertEqual(stored.first?.state, .conflicted)
        XCTAssertEqual(stored.first?.lastError, "head moved")

        let ready = try await database.claimReadyOutboxItems(
            now: now.addingTimeInterval(86_400),
            limit: 50
        )
        XCTAssertTrue(ready.isEmpty, "a conflict needs a human, not a retry")
    }

    func testConflictedRowsAreCountedSeparatelyFromPendingOnes() async throws {
        // The two counts answer different questions: pending drains by itself, conflicted needs
        // the user — which is why the UI shows the second one permanently (ADR 0006, ADR 0015).
        let database = try DatabaseManager.inMemory()
        let parked = item(action: .submitReview(PersistenceFixtures.draft()))
        var waiting = item()
        waiting.createdAt = now.addingTimeInterval(1)
        try await database.enqueue(parked)
        try await database.enqueue(waiting)
        let beforeConflict = try await database.conflictedOutboxCount()
        XCTAssertEqual(beforeConflict, 0)

        try await database.markOutboxItemConflicted(id: parked.id, reason: "head moved")

        let conflicted = try await database.conflictedOutboxCount()
        let pending = try await database.pendingOutboxCount()
        XCTAssertEqual(conflicted, 1)
        XCTAssertEqual(pending, 1, "a parked row is not waiting to be sent any more")

        try await database.deleteOutboxItem(id: parked.id)
        let afterDiscard = try await database.conflictedOutboxCount()
        XCTAssertEqual(afterDiscard, 0)
    }

    func testRowsGivenUpOnAreCountedSeparatelyFromBothOfTheOthers() async throws {
        // The third standing count: a row that failed non-retriably is neither waiting nor
        // parked, so before this one existed nothing counted it at all.
        let database = try DatabaseManager.inMemory()
        let doomed = item(action: .addIssueComment(body: "on it", basedOnUpdatedAt: now))
        var waiting = item()
        waiting.createdAt = now.addingTimeInterval(1)
        try await database.enqueue(doomed)
        try await database.enqueue(waiting)
        let before = try await database.failedOutboxCount()
        XCTAssertEqual(before, 0)

        try await database.markOutboxItemFailed(
            id: doomed.id,
            error: "no writer is wired up",
            now: now,
            retriable: false
        )

        let failed = try await database.failedOutboxCount()
        let pending = try await database.pendingOutboxCount()
        let conflicted = try await database.conflictedOutboxCount()
        XCTAssertEqual(failed, 1)
        XCTAssertEqual(pending, 1, "the other row is untouched")
        XCTAssertEqual(conflicted, 0, "given up on is not the same as parked")

        // A retriable failure goes back to `pending` and is therefore not counted here.
        try await database.markOutboxItemFailed(
            id: waiting.id,
            error: "the tunnel",
            now: now,
            retriable: true
        )
        let afterRetriable = try await database.failedOutboxCount()
        XCTAssertEqual(afterRetriable, 1)
    }

    func testRetryingARowTheDrainGaveUpOnPutsItBackInTheQueueWithItsBackoffReset() async throws {
        // Retry is the *user* saying "the thing that made this impossible is fixed now" — a token
        // that was missing, a permission that was denied. So the row starts again from zero rather
        // than resuming the schedule it had already run out of.
        let database = try DatabaseManager.inMemory()
        let doomed = item(action: .addIssueComment(body: "on it", basedOnUpdatedAt: now))
        try await database.enqueue(doomed)
        _ = try await database.claimReadyOutboxItems(now: now, limit: 10)
        try await database.markOutboxItemFailed(
            id: doomed.id,
            error: "422 Unprocessable Entity",
            now: now,
            retriable: false
        )
        let failedBefore = try await database.failedOutboxCount()
        XCTAssertEqual(failedBefore, 1)

        try await database.retryOutboxItem(id: doomed.id)

        let stored = try await database.allOutboxItems()
        let restored = try XCTUnwrap(stored.first { $0.id == doomed.id })
        XCTAssertEqual(restored.state, .pending)
        XCTAssertEqual(restored.attemptCount, 0, "the backoff starts again rather than resuming")
        XCTAssertNil(restored.lastError, "the row is no longer describing a failure")
        let failedAfter = try await database.failedOutboxCount()
        let pendingAfter = try await database.pendingOutboxCount()
        XCTAssertEqual(failedAfter, 0)
        XCTAssertEqual(pendingAfter, 1)

        // And it is due *now*, not after the delay the failed attempt had scheduled.
        let ready = try await database.claimReadyOutboxItems(now: now, limit: 10)
        XCTAssertEqual(ready.map(\.id), [doomed.id])
    }

    func testDiscardingARowTheDrainGaveUpOnDeletesIt() async throws {
        let database = try DatabaseManager.inMemory()
        let doomed = item()
        try await database.enqueue(doomed)
        try await database.markOutboxItemFailed(
            id: doomed.id,
            error: "no writer is wired up",
            now: now,
            retriable: false
        )

        try await database.deleteOutboxItem(id: doomed.id)

        let stored = try await database.allOutboxItems()
        let failed = try await database.failedOutboxCount()
        XCTAssertTrue(stored.isEmpty)
        XCTAssertEqual(failed, 0)
    }

    func testFailedOutboxItemsListsOnlyTheRowsTheDrainGaveUpOnAndCarriesTheReason() async throws {
        // Settings → Sync names each row, so the list has to be the failed ones and nothing else:
        // a parked row is dealt with somewhere else entirely, and a waiting one needs no user.
        let database = try DatabaseManager.inMemory()
        let doomed = item(action: .closeIssue(reason: .completed, basedOnUpdatedAt: now))
        var parked = item()
        parked.createdAt = now.addingTimeInterval(1)
        var waiting = item()
        waiting.createdAt = now.addingTimeInterval(2)
        try await database.enqueue(doomed)
        try await database.enqueue(parked)
        try await database.enqueue(waiting)
        try await database.markOutboxItemFailed(
            id: doomed.id,
            error: "403 Forbidden",
            now: now,
            retriable: false
        )
        try await database.markOutboxItemConflicted(id: parked.id, reason: "head moved")

        let failed = try await database.failedOutboxItems()
        XCTAssertEqual(failed.map(\.id), [doomed.id])
        XCTAssertEqual(failed.first?.lastError, "403 Forbidden")
        XCTAssertEqual(failed.first?.action.kind, "closeIssue")
    }

    func testRetryingARowAttemptedMoreThanOnceKeepsTheReplayCheck() async throws {
        // A row the replay check gave up on is one whose earlier attempt may have landed. Zeroed,
        // the next claim would make it a first attempt and send it without asking GitHub.
        let database = try DatabaseManager.inMemory()
        let doubtful = item(action: .addIssueComment(body: "on it", basedOnUpdatedAt: now))
        try await database.enqueue(doubtful)
        _ = try await database.claimReadyOutboxItems(now: now, limit: 10)
        try await database.markOutboxItemFailed(id: doubtful.id, error: "timeout", now: now, retriable: true)
        _ = try await database.claimReadyOutboxItems(now: now.addingTimeInterval(86_400), limit: 10)
        try await database.markOutboxItemFailed(id: doubtful.id, error: "undecided", now: now, retriable: false)

        try await database.retryOutboxItem(id: doubtful.id)

        let restored = try await database.outboxItem(id: doubtful.id)
        XCTAssertEqual(restored?.state, .pending)
        XCTAssertEqual(restored?.attemptCount, 1, "the next claim makes it 2, so the replay check runs")
    }

    func testRetryLeavesARowThatIsNotFailedWhereItIs() async throws {
        // The guard that makes Retry safe to press from a screen: a row a drain is currently
        // sending must not be pulled back into the queue underneath it and sent twice. A parked
        // row is left alone too — the conflicted path is unchanged by this button.
        let database = try DatabaseManager.inMemory()
        let parked = item()
        var inFlight = item()
        inFlight.createdAt = now.addingTimeInterval(1)
        try await database.enqueue(parked)
        try await database.enqueue(inFlight)
        try await database.markOutboxItemConflicted(id: parked.id, reason: "head moved")
        _ = try await database.claimReadyOutboxItems(now: now, limit: 10)

        try await database.retryOutboxItem(id: parked.id)
        try await database.retryOutboxItem(id: inFlight.id)

        let stored = try await database.allOutboxItems()
        let stillParked = try XCTUnwrap(stored.first { $0.id == parked.id })
        let stillSending = try XCTUnwrap(stored.first { $0.id == inFlight.id })
        XCTAssertEqual(stillParked.state, .conflicted)
        XCTAssertEqual(stillParked.lastError, "head moved")
        XCTAssertEqual(stillSending.state, .sending)
        XCTAssertEqual(stillSending.attemptCount, 1, "the claim's attempt is not thrown away")
    }

    func testDiscardingAConflictDeletesIt() async throws {
        let database = try DatabaseManager.inMemory()
        let queued = item()
        try await database.enqueue(queued)
        try await database.deleteOutboxItem(id: queued.id)

        let stored = try await database.allOutboxItems()
        XCTAssertTrue(stored.isEmpty)
    }

    // MARK: - Cancelling a row that has not left yet (ADR 0043, B)

    func testCancellingARowThatIsStillPendingDeletesIt() async throws {
        let database = try DatabaseManager.inMemory()
        let queued = item(action: .react(subjectID: "IC_1", content: .heart, adding: true))
        try await database.enqueue(queued)

        try await database.cancelPendingOutboxItem(id: queued.id)

        let stored = try await database.outboxItem(id: queued.id)
        XCTAssertNil(stored, "nothing is left to be sent")
    }

    func testCancellingARowTheDrainHasClaimedLeavesItInFlight() async throws {
        // The guard the primitive exists for: a read of the row followed by a plain delete could
        // remove a row the drain claimed in between, and a claimed row may already be at GitHub.
        // The store cancels a row only while it is pending; the policy built on that — cancel the
        // row a click undoes, queue the click's own all the same — is the app's
        // (`PullRequestActions.writeReaction`).
        let database = try DatabaseManager.inMemory()
        let queued = item(action: .react(subjectID: "IC_1", content: .heart, adding: true))
        try await database.enqueue(queued)
        let claimed = try await database.claimReadyOutboxItems(now: now, limit: 10)
        XCTAssertEqual(claimed.first?.state, .sending)

        try await database.cancelPendingOutboxItem(id: queued.id)

        let stored = try await database.outboxItem(id: queued.id)
        XCTAssertEqual(stored?.state, .sending, "the row is still the drain's")
        XCTAssertEqual(stored?.attemptCount, 1, "and its attempt is not thrown away")
    }

    func testCancellingARowWaitingOutABackoffStillWorks() async throws {
        // A retryable failure puts the row back to pending with a later due time, which is where a
        // click that undoes it usually finds it. Left there, its retry would be sent after the
        // click's own row and land last.
        let database = try DatabaseManager.inMemory()
        let queued = item(action: .react(subjectID: "IC_1", content: .heart, adding: true))
        try await database.enqueue(queued)
        _ = try await database.claimReadyOutboxItems(now: now, limit: 10)
        try await database.markOutboxItemFailed(id: queued.id, error: "offline", now: now)
        let waiting = try await database.outboxItem(id: queued.id)
        XCTAssertEqual(waiting?.state, .pending)
        XCTAssertGreaterThan(waiting?.nextAttemptAt ?? .distantPast, now)

        try await database.cancelPendingOutboxItem(id: queued.id)

        let stored = try await database.outboxItem(id: queued.id)
        XCTAssertNil(stored)
    }

    func testCancellingARowTheDrainGaveUpOnLeavesItForSettings() async throws {
        // A failed row already has an owner — Retry and Discard in Settings → Sync — and a click
        // on a post is neither.
        let database = try DatabaseManager.inMemory()
        let doomed = item(action: .react(subjectID: "IC_1", content: .heart, adding: true))
        try await database.enqueue(doomed)
        try await database.markOutboxItemFailed(
            id: doomed.id,
            error: "403 Forbidden",
            now: now,
            retriable: false
        )

        try await database.cancelPendingOutboxItem(id: doomed.id)

        let stored = try await database.outboxItem(id: doomed.id)
        XCTAssertEqual(stored?.state, .failed)
        XCTAssertEqual(stored?.lastError, "403 Forbidden")
    }

    func testCancellingAParkedRowLeavesItForTheConflictAlert() async throws {
        let database = try DatabaseManager.inMemory()
        let parked = item(action: .react(subjectID: "IC_1", content: .heart, adding: true))
        try await database.enqueue(parked)
        try await database.markOutboxItemConflicted(id: parked.id, reason: "head moved")

        try await database.cancelPendingOutboxItem(id: parked.id)

        let stored = try await database.outboxItem(id: parked.id)
        XCTAssertEqual(stored?.state, .conflicted)
    }

    func testCancellingOneRowLeavesTheOthersQueued() async throws {
        let database = try DatabaseManager.inMemory()
        let first = item(action: .react(subjectID: "IC_1", content: .heart, adding: true))
        var second = item(action: .react(subjectID: "IC_2", content: .heart, adding: true))
        second.createdAt = first.createdAt.addingTimeInterval(1)
        try await database.enqueue(first)
        try await database.enqueue(second)

        try await database.cancelPendingOutboxItem(id: first.id)

        let remaining = try await database.allOutboxItems()
        XCTAssertEqual(remaining.map(\.id), [second.id])
    }

    func testAnEnqueueReplacesOnlyTheWaitingRowsItsPredicateNames() async throws {
        // One transaction: the cancel and the insert cannot interleave with a second press's.
        let database = try DatabaseManager.inMemory()
        let isA: @Sendable (OutboxAction) -> Bool = {
            if case .setFileViewed("a.swift", _) = $0 { true } else { false }
        }
        let claimed = item(action: .setFileViewed(path: "a.swift", viewed: true))
        try await database.enqueue(claimed)
        _ = try await database.claimReadyOutboxItems(now: now, limit: 10)
        let waiting = item(action: .setFileViewed(path: "a.swift", viewed: false))
        var other = item(action: .setFileViewed(path: "b.swift", viewed: true))
        other.createdAt = waiting.createdAt.addingTimeInterval(1)
        try await database.enqueue(waiting)
        try await database.enqueue(other)

        var newest = item(action: .setFileViewed(path: "a.swift", viewed: true))
        newest.createdAt = waiting.createdAt.addingTimeInterval(2)
        try await database.enqueue(newest, replacingPending: isA)

        let remaining = try await database.allOutboxItems()
        XCTAssertEqual(
            Set(remaining.map(\.id)),
            [claimed.id, other.id, newest.id],
            "the claimed row is the drain's, the other file's row is not this press's"
        )
    }

    func testReplacingATriedRowKeepsItsPlaceAndThatItWasTried() async throws {
        let database = try DatabaseManager.inMemory()
        var tried = item()
        tried.attemptCount = 3
        try await database.enqueue(tried)
        var newest = item()
        newest.createdAt = tried.createdAt.addingTimeInterval(900)
        try await database.enqueue(newest, replacingPending: { _ in true })

        let rows = try await database.allOutboxItems()
        XCTAssertEqual(rows.map(\.id), [newest.id])
        XCTAssertEqual(rows.first?.attemptCount, 1, "the next claim makes it two, so GitHub is asked first")
        XCTAssertEqual(rows.first?.createdAt, tried.createdAt)
    }

    func testDequeueRespectsTheLimitAndOrdersOldestFirst() async throws {
        let database = try DatabaseManager.inMemory()
        for index in 0..<5 {
            var queued = item()
            queued.createdAt = Date(timeIntervalSince1970: 1_788_160_000 + Double(index))
            try await database.enqueue(queued)
        }
        let ready = try await database.claimReadyOutboxItems(now: now, limit: 3)
        XCTAssertEqual(ready.count, 3)
        XCTAssertEqual(ready.map(\.createdAt), ready.map(\.createdAt).sorted())
    }

    // MARK: - Claiming

    func testClaimingMovesRowsOutOfPendingSoASecondClaimSeesNothing() async throws {
        let database = try DatabaseManager.inMemory()
        let queued = item()
        try await database.enqueue(queued)

        let first = try await database.claimReadyOutboxItems(now: now, limit: 50)
        let second = try await database.claimReadyOutboxItems(now: now, limit: 50)

        XCTAssertEqual(first.map(\.id), [queued.id])
        XCTAssertTrue(second.isEmpty, "a claimed row must never be handed out twice")
        XCTAssertEqual(first.first?.state, .sending)
        XCTAssertEqual(first.first?.attemptCount, 1, "the claim counts the attempt")

        let stored = try await database.allOutboxItems()
        XCTAssertEqual(stored.first?.state, .sending)
    }

    func testConcurrentClaimsSplitTheQueueWithoutOverlap() async throws {
        let database = try DatabaseManager.inMemory()
        var expected: Set<UUID> = []
        for index in 0..<10 {
            var queued = item()
            queued.createdAt = Date(timeIntervalSince1970: 1_788_160_000 + Double(index))
            expected.insert(queued.id)
            try await database.enqueue(queued)
        }

        let claimTime = now
        let claimed = try await withThrowingTaskGroup(of: [OutboxItem].self) { group in
            for _ in 0..<4 {
                group.addTask { try await database.claimReadyOutboxItems(now: claimTime, limit: 10) }
            }
            var all: [OutboxItem] = []
            for try await batch in group { all.append(contentsOf: batch) }
            return all
        }

        XCTAssertEqual(claimed.count, 10, "every row is claimed exactly once")
        XCTAssertEqual(Set(claimed.map(\.id)), expected)
    }

    func testInFlightRowsAreResetWhenTheDatabaseIsReopened() async throws {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("shepherd-outbox-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: path) }

        let queued = item()
        do {
            let database = try DatabaseManager(url: path)
            try await database.enqueue(queued)
            let claimed = try await database.claimReadyOutboxItems(now: now, limit: 50)
            XCTAssertEqual(claimed.first?.state, .sending)
        }

        // A crash between the claim and the response looks exactly like this.
        let reopened = try DatabaseManager(url: path)
        let stored = try await reopened.allOutboxItems()
        XCTAssertEqual(stored.first?.state, .pending, "a stranded row is retried, not lost")
        let ready = try await reopened.claimReadyOutboxItems(now: now, limit: 50)
        XCTAssertEqual(ready.map(\.id), [queued.id])
    }

    func testReleasingHandsAClaimedRowBack() async throws {
        let database = try DatabaseManager.inMemory()
        let queued = item()
        try await database.enqueue(queued)
        _ = try await database.claimReadyOutboxItems(now: now, limit: 50)

        try await database.releaseOutboxItems(ids: [queued.id])

        let stored = try await database.allOutboxItems()
        XCTAssertEqual(stored.first?.state, .pending)
        XCTAssertEqual(stored.first?.attemptCount, 0, "an unattempted claim does not count")
    }

    func testFailingAClaimedRowDoesNotDoubleCountTheAttempt() async throws {
        let database = try DatabaseManager.inMemory()
        let queued = item()
        try await database.enqueue(queued)
        _ = try await database.claimReadyOutboxItems(now: now, limit: 50)

        try await database.markOutboxItemFailed(id: queued.id, error: "offline", now: now)

        let stored = try await database.allOutboxItems()
        XCTAssertEqual(stored.first?.attemptCount, 1)
        XCTAssertEqual(stored.first?.state, .pending)
        XCTAssertEqual(
            stored.first?.nextAttemptAt.timeIntervalSince1970 ?? 0,
            now.addingTimeInterval(5).timeIntervalSince1970,
            accuracy: 0.001
        )
    }

    func testInFlightRowsStillCountAsPendingForTheBadge() async throws {
        let database = try DatabaseManager.inMemory()
        try await database.enqueue(item())
        _ = try await database.claimReadyOutboxItems(now: now, limit: 50)

        let pending = try await database.pendingOutboxCount()
        XCTAssertEqual(pending, 1, "a mutation in flight has not landed yet")
    }
}

final class ConditionalCacheStoreTests: XCTestCase {
    func testETagsRoundTripThroughSQLite() async throws {
        let database = try DatabaseManager.inMemory()
        let cache = DatabaseConditionalCache(database: database)
        let entry = ConditionalCacheEntry(
            etag: "W/\"abc123\"",
            lastModified: "Mon, 31 Aug 2026 07:41:12 GMT",
            payload: Data("[]".utf8),
            storedAt: Date(timeIntervalSince1970: 1_788_162_000)
        )
        await cache.store(entry, for: "https://api.github.com/notifications")

        let loaded = await cache.entry(for: "https://api.github.com/notifications")
        XCTAssertEqual(loaded, entry)
    }

    func testStoringTwiceReplacesTheEntry() async throws {
        let database = try DatabaseManager.inMemory()
        let cache = DatabaseConditionalCache(database: database)
        await cache.store(ConditionalCacheEntry(etag: "one"), for: "key")
        await cache.store(ConditionalCacheEntry(etag: "two"), for: "key")

        let loaded = await cache.entry(for: "key")
        XCTAssertEqual(loaded?.etag, "two")

        let rowCount = try await database.writer.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM etags") ?? 0
        }
        XCTAssertEqual(rowCount, 1)
    }

    func testRemovalAndClear() async throws {
        let database = try DatabaseManager.inMemory()
        let cache = DatabaseConditionalCache(database: database)
        await cache.store(ConditionalCacheEntry(etag: "one"), for: "a")
        await cache.store(ConditionalCacheEntry(etag: "two"), for: "b")

        await cache.remove(for: "a")
        let removed = await cache.entry(for: "a")
        XCTAssertNil(removed)

        await cache.removeAll()
        let cleared = await cache.entry(for: "b")
        XCTAssertNil(cleared)
    }

    func testMissingKeysReturnNil() async throws {
        let database = try DatabaseManager.inMemory()
        let cache = DatabaseConditionalCache(database: database)
        let loaded = await cache.entry(for: "never-stored")
        XCTAssertNil(loaded)
    }

    func testTrimmingDropsStaleEntries() async throws {
        let database = try DatabaseManager.inMemory()
        let cache = DatabaseConditionalCache(database: database)
        let now = Date(timeIntervalSince1970: 1_788_162_000)
        await cache.store(
            ConditionalCacheEntry(etag: "old", storedAt: now.addingTimeInterval(-8 * 86_400)),
            for: "stale"
        )
        await cache.store(ConditionalCacheEntry(etag: "new", storedAt: now), for: "fresh")

        try await database.writer.write { db in
            try DatabaseManager.trimConditionalCache(
                db,
                olderThan: now.addingTimeInterval(-7 * 86_400),
                maximumRows: 100
            )
        }

        let staleEntry = await cache.entry(for: "stale")
        let freshEntry = await cache.entry(for: "fresh")
        XCTAssertNil(staleEntry)
        XCTAssertNotNil(freshEntry)
    }

    func testTrimmingEnforcesARowCapOldestFirst() async throws {
        let database = try DatabaseManager.inMemory()
        let cache = DatabaseConditionalCache(database: database)
        let now = Date(timeIntervalSince1970: 1_788_162_000)
        for index in 0..<5 {
            await cache.store(
                ConditionalCacheEntry(
                    etag: "e\(index)",
                    storedAt: now.addingTimeInterval(Double(index))
                ),
                for: "key-\(index)"
            )
        }

        try await database.writer.write { db in
            try DatabaseManager.trimConditionalCache(
                db,
                olderThan: now.addingTimeInterval(-86_400),
                maximumRows: 2
            )
        }

        let remaining = try await database.writer.read { db in
            try String.fetchAll(db, sql: "SELECT key FROM etags ORDER BY key")
        }
        XCTAssertEqual(remaining, ["key-3", "key-4"], "the newest entries survive the cap")
    }
}

final class ObservationTests: XCTestCase {
    func testObserveInboxEmitsTheCurrentValue() async throws {
        let database = try DatabaseManager.inMemory()
        try await database.savePullRequestSummaries([PersistenceFixtures.summary()])

        var iterator = database.observeInbox().makeAsyncIterator()
        let first = await iterator.next()
        XCTAssertEqual(first?.count, 1)
        XCTAssertEqual(first?.first?.id, "PR_1")
    }

    func testObserveDraftEmitsNilWhenThereIsNoDraft() async throws {
        let database = try DatabaseManager.inMemory()
        var iterator = database.observeDraft(prID: "PR_missing").makeAsyncIterator()
        let first = await iterator.next()
        XCTAssertNil(first ?? nil)
    }

    func testObserveDraftEmitsTheStoredDraft() async throws {
        let database = try DatabaseManager.inMemory()
        try await database.saveDraft(PersistenceFixtures.draft())

        var iterator = database.observeDraft(prID: "PR_1").makeAsyncIterator()
        let first = await iterator.next()
        XCTAssertEqual(first??.prID, "PR_1")
        XCTAssertEqual(first??.comments.count, 2)
    }

    func testObservePullRequestDetailSeesADetailWriteLandAfterTheFirstValue() async throws {
        // The whole point of the review screen's detail observation: the sweep stores a fresh
        // detail (`SyncEngine` calls `savePullRequestDetail`) and an already-open screen has to
        // hear about it, which before this it never did.
        let database = try DatabaseManager.inMemory()
        try await database.savePullRequestSummaries([PersistenceFixtures.summary()])

        var iterator = database.observePullRequestDetail(prID: "PR_1").makeAsyncIterator()
        let first = await iterator.next()
        XCTAssertEqual(first??.id, "PR_1")
        XCTAssertEqual(first??.files.count, 0, "no detail has been fetched for this row yet")

        try await database.savePullRequestDetail(PersistenceFixtures.detail())
        let second = await iterator.next()
        XCTAssertEqual(second??.files.count, 2)
        XCTAssertEqual(second??.threads.count, 2)
    }

    func testObservePullRequestDetailEmitsNilForAPullRequestThatIsNotCached() async throws {
        // What a prune looks like from the review screen: the row is gone and the detail rows
        // cascaded with it.
        let database = try DatabaseManager.inMemory()
        var iterator = database.observePullRequestDetail(prID: "PR_missing").makeAsyncIterator()
        let first = await iterator.next()
        XCTAssertNil(first ?? nil)
    }

    func testObservePendingOutboxCount() async throws {
        let database = try DatabaseManager.inMemory()
        try await database.enqueue(
            OutboxItem(
                prID: "PR_1",
                repo: PersistenceFixtures.repo,
                number: 128,
                action: .resolveThread(threadID: "PRRT_1")
            )
        )
        var iterator = database.observePendingOutboxCount().makeAsyncIterator()
        let first = await iterator.next()
        XCTAssertEqual(first, 1)
    }

    func testObserveFailedOutboxCount() async throws {
        let database = try DatabaseManager.inMemory()
        let doomed = OutboxItem(
            prID: "PR_1",
            repo: PersistenceFixtures.repo,
            number: 128,
            action: .resolveThread(threadID: "PRRT_1")
        )
        try await database.enqueue(doomed)
        try await database.markOutboxItemFailed(
            id: doomed.id,
            error: "422 Unprocessable Entity",
            now: Date(timeIntervalSince1970: 1_788_162_000),
            retriable: false
        )

        var iterator = database.observeFailedOutboxCount().makeAsyncIterator()
        let first = await iterator.next()
        XCTAssertEqual(first, 1)
        // The three counts are disjoint: a row given up on is neither waiting nor parked.
        var pending = database.observePendingOutboxCount().makeAsyncIterator()
        let stillPending = await pending.next()
        var conflicted = database.observeConflictedOutboxCount().makeAsyncIterator()
        let stillConflicted = await conflicted.next()
        XCTAssertEqual(stillPending, 0)
        XCTAssertEqual(stillConflicted, 0)
    }

    func testObserveOutboxItemsEmitsTheRowsAndFollowsAWriteToThem() async throws {
        // The rows rather than a count, because the surface behind this observation says something
        // about one pull request: the three standing counts are account-wide.
        let database = try DatabaseManager.inMemory()
        var iterator = database.observeOutboxItems().makeAsyncIterator()
        let empty = await iterator.next()
        XCTAssertEqual(empty?.count, 0)

        let queued = OutboxItem(
            prID: "PR_1",
            repo: PersistenceFixtures.repo,
            number: 128,
            action: .resolveThread(threadID: "PRRT_1")
        )
        try await database.enqueue(queued)
        let afterEnqueue = await iterator.next()
        let stored = try XCTUnwrap(afterEnqueue?.first)
        XCTAssertEqual(afterEnqueue?.count, 1)
        XCTAssertEqual(stored.id, queued.id)
        XCTAssertEqual(stored.prID, "PR_1")
        XCTAssertEqual(stored.state, OutboxState.pending)

        try await database.markOutboxItemConflicted(id: queued.id, reason: "head moved")
        let afterParking = await iterator.next()
        let parked = try XCTUnwrap(afterParking?.first)
        XCTAssertEqual(parked.state, OutboxState.conflicted)
        XCTAssertEqual(
            parked.lastError,
            "head moved",
            "a parked row keeps the reason, which is what the panel's tooltip is about"
        )
    }

    func testObserveConflictedOutboxCount() async throws {
        let database = try DatabaseManager.inMemory()
        let parked = OutboxItem(
            prID: "PR_1",
            repo: PersistenceFixtures.repo,
            number: 128,
            action: .resolveThread(threadID: "PRRT_1")
        )
        try await database.enqueue(parked)
        try await database.markOutboxItemConflicted(id: parked.id, reason: "head moved")

        var iterator = database.observeConflictedOutboxCount().makeAsyncIterator()
        let first = await iterator.next()
        XCTAssertEqual(first, 1)
        // Pending and conflicted are disjoint: a parked row is no longer waiting to be sent.
        var pending = database.observePendingOutboxCount().makeAsyncIterator()
        let stillPending = await pending.next()
        XCTAssertEqual(stillPending, 0)
    }
}
