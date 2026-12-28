import Foundation
import GitHubKit
import ShepherdCore
import ShepherdPersistence
import XCTest
@testable import ShepherdSync

final class OutboxDrainTests: XCTestCase {
    private let repo = SyncFixtures.repo
    private let now = Date(timeIntervalSince1970: 1_788_162_000)
    /// GitHub's answer to a removal of a reaction the viewer does not have, as the client throws
    /// it — verified live on 2026-10-16, and word for word what a real permission refusal says.
    private let refusedRemoval = GitHubError.graphQL(
        messages: ["n2o does not have the correct permissions to execute `RemoveReaction`"]
    )

    private func makeEngine(
        github: MockGitHub,
        store: any SyncStoring,
        issueWrites: (any IssueWriting)? = nil,
        branchDeletion: (any BranchDeleting)? = nil,
        stacked: Set<String> = [],
        sleeper: RecordingSleeper = RecordingSleeper()
    ) -> SyncEngine {
        SyncEngine(
            github: github,
            store: store,
            issueWrites: issueWrites,
            branchDeletion: branchDeletion,
            isStacked: { stacked.contains($0) },
            configuration: SyncConfiguration(),
            sleeper: sleeper,
            now: { Date(timeIntervalSince1970: 1_788_162_000) }
        )
    }

    private func drainCollectingEvents(
        _ engine: SyncEngine
    ) async -> [SyncEvent] {
        let collector = EventCollector()
        let stream = engine.events
        let task = Task {
            for await event in stream {
                await collector.append(event)
            }
        }
        await engine.drainOutbox()
        await engine.shutdown()
        _ = await task.value
        return await collector.events
    }

    private func draft(headOid: String) -> ReviewDraft {
        ReviewDraft(
            prID: "PR_1",
            verdict: .approve,
            summaryBody: "Ship it.",
            comments: [
                DraftComment(path: "Sources/A.swift", line: 3, side: .right, body: "Nice.")
            ],
            basedOnHeadOid: headOid,
            updatedAt: now
        )
    }

    private func enqueue(
        _ action: OutboxAction,
        in store: DatabaseManager,
        number: Int = 1,
        id: UUID = UUID(),
        // Distinct, for a test that asserts on the order of two rows: the drain claims in
        // `createdAt` order, and two rows queued at the same instant would be ordered by a
        // tie-break the test should not depend on.
        queuedAfter offset: TimeInterval = 0
    ) async throws -> UUID {
        try await store.enqueue(
            OutboxItem(
                id: id,
                prID: "PR_1",
                repo: repo,
                number: number,
                action: action,
                createdAt: now.addingTimeInterval(offset),
                attemptCount: 0,
                nextAttemptAt: Date(timeIntervalSince1970: 0),
                lastError: nil,
                state: .pending
            )
        )
        return id
    }

    // MARK: - Happy paths

    func testResolveThreadIsSentAndTheRowIsRemoved() async throws {
        let github = MockGitHub()
        let store = try DatabaseManager.inMemory()
        _ = try await enqueue(.resolveThread(threadID: "PRRT_1"), in: store)
        let engine = makeEngine(github: github, store: store)

        await engine.drainOutbox()

        let resolved = await github.resolvedThreads
        XCTAssertEqual(resolved, ["PRRT_1"])
        let remaining = try await store.allOutboxItems()
        XCTAssertTrue(remaining.isEmpty)
    }

    // MARK: - Viewed checkbox (ADR 0028, 2026-11-19 amendment)

    /// Stores `PR_1` with `Sources/A.swift` and the reviewer's decision about it, as the app does
    /// before it queues the row.
    private func decide(_ viewed: Bool, in store: DatabaseManager) async throws {
        try await store.savePullRequestDetail(
            PullRequestDetail(
                summary: SyncFixtures.summary(id: "PR_1", number: 1),
                files: [ChangedFile(path: "Sources/A.swift", status: .modified)]
            )
        )
        try await store.setFileViewed(
            prID: "PR_1", path: "Sources/A.swift", headRefOid: "head-1", blobSha: nil, isViewed: viewed
        )
    }

    func testAViewedTickIsSentForThePullRequestAndTheRowIsRemoved() async throws {
        let github = MockGitHub()
        let store = try DatabaseManager.inMemory()
        try await decide(true, in: store)
        _ = try await enqueue(.setFileViewed(path: "Sources/A.swift", viewed: true), in: store)
        let engine = makeEngine(github: github, store: store)

        let sent = sentMutations(in: await drainCollectingEvents(engine))

        let calls = await github.fileViewedCalls
        XCTAssertEqual(calls, ["PR_1 Sources/A.swift true"], "addressed by the row's own node id")
        XCTAssertEqual(sent.map(\.kind), [.fileViewedChanged])
        let remaining = try await store.allOutboxItems()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testAViewedRowSendsTheDecisionStoredNowNotTheOneItWasQueuedWith() async throws {
        // A tick that waited out a backoff behind a later untick: sent as queued, it would leave
        // GitHub ticked and the reviewer's untick undone there.
        let github = MockGitHub()
        let store = try DatabaseManager.inMemory()
        try await decide(false, in: store)
        _ = try await enqueue(.setFileViewed(path: "Sources/A.swift", viewed: true), in: store)
        let engine = makeEngine(github: github, store: store)

        await engine.drainOutbox()

        let calls = await github.fileViewedCalls
        XCTAssertEqual(calls, ["PR_1 Sources/A.swift false"])
    }

    func testAViewedRowWithNoDecisionLeftIsDroppedUnsent() async throws {
        // A push changed the file since, or it left the pull request: nothing to copy.
        let github = MockGitHub()
        let store = try DatabaseManager.inMemory()
        _ = try await enqueue(.setFileViewed(path: "Sources/A.swift", viewed: true), in: store)
        let engine = makeEngine(github: github, store: store)

        let emitted = await drainCollectingEvents(engine)

        XCTAssertTrue(emitted.isEmpty, "\(emitted)")
        let calls = await github.fileViewedCalls
        XCTAssertTrue(calls.isEmpty)
        let remaining = try await store.allOutboxItems()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testARefusedViewedTickIsDroppedWithoutAWord() async throws {
        // A token that may read but not write: the decision is in the local store already, so
        // the row goes and nothing reaches the user — no failed row, no alert.
        let github = MockGitHub()
        await github.setFileViewedError(.graphQL(messages: ["Resource not accessible by integration"]))
        let store = try DatabaseManager.inMemory()
        try await decide(true, in: store)
        _ = try await enqueue(.setFileViewed(path: "Sources/A.swift", viewed: true), in: store)
        let engine = makeEngine(github: github, store: store)

        let emitted = await drainCollectingEvents(engine)

        XCTAssertTrue(emitted.isEmpty, "\(emitted)")
        let remaining = try await store.allOutboxItems()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testAViewedTickThatDidNotReachGitHubIsRetriedQuietly() async throws {
        // A background row: no `syncFailed`, so no error badge for a copy of a checkbox.
        let github = MockGitHub()
        await github.setFileViewedError(.transport(message: "offline"))
        let store = try DatabaseManager.inMemory()
        try await decide(false, in: store)
        let id = try await enqueue(.setFileViewed(path: "Sources/A.swift", viewed: false), in: store)
        let engine = makeEngine(github: github, store: store)

        let emitted = await drainCollectingEvents(engine)

        XCTAssertTrue(emitted.isEmpty, "\(emitted)")
        let row = try await store.outboxItem(id: id)
        XCTAssertEqual(row?.state, .pending, "retried after a backoff")
    }

    func testAViewedRowRoundTripsThroughTheOutbox() throws {
        let action = OutboxAction.setFileViewed(path: "a b/ü.swift", viewed: false)
        let decoded = try JSONDecoder().decode(OutboxAction.self, from: JSONEncoder().encode(action))
        XCTAssertEqual(decoded, action)
    }

    func testAReactionIsSentThroughThePortAndAnnouncedForThePullRequest() async throws {
        let github = MockGitHub()
        let store = try DatabaseManager.inMemory()
        let id = try await enqueue(
            .react(subjectID: "IC_kwDOComment1", content: .rocket, adding: true),
            in: store
        )
        // No issue writer, on purpose: a reaction is a GraphQL write on the same port as a
        // thread's resolution, so an engine built without the issue port has to be able to
        // send it.
        let engine = makeEngine(github: github, store: store)

        let sent = sentMutations(in: await drainCollectingEvents(engine))

        let calls = await github.reactions
        XCTAssertEqual(
            calls,
            [MockGitHub.ReactionCall(subjectID: "IC_kwDOComment1", content: .rocket, adding: true)],
            "the subject is the one the row names, which is not the pull request's id"
        )
        XCTAssertEqual(sent.map(\.kind), [.reactionChanged])
        // Announced for the pull request: that is what the app re-reads the detail by.
        XCTAssertEqual(sent.map(\.prID), ["PR_1"])
        XCTAssertEqual(sent.map(\.repo), [repo])
        XCTAssertEqual(sent.map(\.number), [1])
        let row = try await store.outboxItem(id: id)
        XCTAssertNil(row, "a sent row leaves the queue")
    }

    func testAnAddAndARemovalOfTheSameReactionAreBothSentInTheOrderTheyWereQueued() async throws {
        // The drain sends due rows in `createdAt` order and never merges them, so an add queued
        // before a removal reaches GitHub first and both are sent. The store cancels a row only
        // while it is pending, and the policy built on that — cancel the row a click undoes, queue
        // the click's own all the same — is the app's (`PullRequestActions.writeReaction`), not
        // this drain's.
        let github = MockGitHub()
        let store = try DatabaseManager.inMemory()
        _ = try await enqueue(
            .react(subjectID: "IC_kwDOComment1", content: .heart, adding: true),
            in: store
        )
        _ = try await enqueue(
            .react(subjectID: "IC_kwDOComment1", content: .heart, adding: false),
            in: store,
            queuedAfter: 1
        )
        let engine = makeEngine(github: github, store: store)

        await engine.drainOutbox()

        let calls = await github.reactions
        XCTAssertEqual(
            calls,
            [
                MockGitHub.ReactionCall(subjectID: "IC_kwDOComment1", content: .heart, adding: true),
                MockGitHub.ReactionCall(subjectID: "IC_kwDOComment1", content: .heart, adding: false),
            ]
        )
        let remaining = try await store.allOutboxItems()
        XCTAssertTrue(remaining.isEmpty)
        let probes = await github.reactionProbes
        XCTAssertTrue(probes.isEmpty, "a removal GitHub took needs no read")
    }

    func testARefusedRemovalOfAReactionThatIsGoneIsSent() async throws {
        // What the retry of a removal whose answer was lost meets: GitHub's FORBIDDEN for a
        // reaction that is not there. One read of the post says it is gone, which is the state
        // the row asked for, and a failed row would say otherwise.
        let github = MockGitHub()
        await github.setReactionError(refusedRemoval)
        await github.scriptReactionProbe(stillReacted: false)
        let store = try DatabaseManager.inMemory()
        let id = try await enqueue(
            .react(subjectID: "IC_kwDOComment1", content: .heart, adding: false),
            in: store
        )
        let engine = makeEngine(github: github, store: store)

        let emitted = await drainCollectingEvents(engine)

        XCTAssertEqual(sentMutations(in: emitted).map(\.kind), [.reactionChanged])
        XCTAssertFalse(
            emitted.contains { event in
                if case .syncFailed = event { return true }
                return false
            },
            "nothing went wrong"
        )
        let row = try await store.outboxItem(id: id)
        XCTAssertNil(row, "a sent row leaves the queue")
        let probes = await github.reactionProbes
        XCTAssertEqual(probes, ["IC_kwDOComment1 HEART"], "the row's post and emoji, asked once")
    }

    func testARefusedRemovalOfAReactionStillThereFailsWithGitHubsRefusal() async throws {
        // The same FORBIDDEN with the reaction still on the post: a real refusal.
        let github = MockGitHub()
        await github.setReactionError(refusedRemoval)
        await github.scriptReactionProbe(stillReacted: true)
        let store = try DatabaseManager.inMemory()
        let id = try await enqueue(
            .react(subjectID: "IC_kwDOComment1", content: .heart, adding: false),
            in: store
        )
        let engine = makeEngine(github: github, store: store)

        let emitted = await drainCollectingEvents(engine)

        XCTAssertTrue(sentMutations(in: emitted).isEmpty, "nothing was removed")
        let row = try await store.outboxItem(id: id)
        XCTAssertEqual(row?.state, .failed)
        XCTAssertEqual(row?.lastErrorCode.flatMap(GitHubError.init(storageCode:)), refusedRemoval)
        let probes = await github.reactionProbes
        XCTAssertEqual(probes.count, 1, "the refusal is checked, once")
    }

    func testARefusedRemovalWhoseReadFailsKeepsGitHubsRefusal() async throws {
        // A read that could not be made says nothing about the reaction, so the refusal stands as
        // GitHub gave it — its words, and not retried — rather than as the read's own failure.
        let github = MockGitHub()
        await github.setReactionError(refusedRemoval)
        await github.scriptReactionProbe(stillReacted: false, error: .transport(message: "offline"))
        let store = try DatabaseManager.inMemory()
        let id = try await enqueue(
            .react(subjectID: "IC_kwDOComment1", content: .heart, adding: false),
            in: store
        )
        let engine = makeEngine(github: github, store: store)

        let emitted = await drainCollectingEvents(engine)

        XCTAssertTrue(sentMutations(in: emitted).isEmpty)
        let row = try await store.outboxItem(id: id)
        XCTAssertEqual(row?.state, .failed, "failed as the refusal is, not backed off as the read")
        XCTAssertEqual(row?.lastErrorCode.flatMap(GitHubError.init(storageCode:)), refusedRemoval)
    }

    func testARefusedAddFailsWithoutReadingThePost() async throws {
        // GitHub answers an add of a reaction already there with success, so a refused add is a
        // refusal and nothing is read — not even with the reaction scripted as there.
        let github = MockGitHub()
        let refusal = GitHubError.graphQL(messages: ["Resource not accessible by integration"])
        await github.setReactionError(refusal)
        await github.scriptReactionProbe(stillReacted: true)
        let store = try DatabaseManager.inMemory()
        let id = try await enqueue(
            .react(subjectID: "IC_kwDOComment1", content: .heart, adding: true),
            in: store
        )
        let engine = makeEngine(github: github, store: store)

        let emitted = await drainCollectingEvents(engine)

        XCTAssertTrue(sentMutations(in: emitted).isEmpty)
        let row = try await store.outboxItem(id: id)
        XCTAssertEqual(row?.state, .failed)
        XCTAssertEqual(row?.lastErrorCode.flatMap(GitHubError.init(storageCode:)), refusal)
        let probes = await github.reactionProbes
        XCTAssertTrue(probes.isEmpty)
    }

    func testARemovalThatDidNotReachGitHubIsRetriedWithoutReadingThePost() async throws {
        // Only a refusal is read about. A dropped connection is retried like every write's, even
        // with the reaction scripted as gone.
        let github = MockGitHub()
        await github.setReactionError(.transport(message: "offline"))
        await github.scriptReactionProbe(stillReacted: false)
        let store = try DatabaseManager.inMemory()
        let id = try await enqueue(
            .react(subjectID: "IC_kwDOComment1", content: .heart, adding: false),
            in: store
        )
        let engine = makeEngine(github: github, store: store)

        await engine.drainOutbox()

        let row = try await store.outboxItem(id: id)
        XCTAssertEqual(row?.state, .pending, "retried after a backoff")
        let probes = await github.reactionProbes
        XCTAssertTrue(probes.isEmpty)
    }

    func testAnEditIsSentForThePullRequestAndAnnouncedAsEdited() async throws {
        let github = MockGitHub()
        let store = try DatabaseManager.inMemory()
        let id = try await enqueue(.editComment(.review(databaseID: 13), body: "New"), in: store)
        let engine = makeEngine(github: github, store: store)

        let sent = sentMutations(in: await drainCollectingEvents(engine))

        let edits = await github.edits
        XCTAssertEqual(edits.map(\.target), [.review(databaseID: 13)])
        XCTAssertEqual(edits.map(\.body), ["New"])
        XCTAssertEqual(edits.map(\.number), [1])
        XCTAssertEqual(sent.map(\.kind), [.commentEdited])
        XCTAssertEqual(sent.map(\.prID), ["PR_1"])
        let row = try await store.outboxItem(id: id)
        XCTAssertNil(row, "a sent row leaves the queue")
    }

    func testADeleteIsSentAndAnnouncedAsDeleted() async throws {
        let github = MockGitHub()
        let store = try DatabaseManager.inMemory()
        _ = try await enqueue(.deleteComment(.issueComment(databaseID: 11)), in: store)
        let engine = makeEngine(github: github, store: store)

        let sent = sentMutations(in: await drainCollectingEvents(engine))

        let deletions = await github.deletions
        XCTAssertEqual(deletions, [.issueComment(databaseID: 11)])
        XCTAssertEqual(sent.map(\.kind), [.commentDeleted])
    }

    func testADeleteOfACommentThatIsAlreadyGoneIsSent() async throws {
        // What the retry of a delete whose answer was lost meets: the comment is gone, which is
        // what the row asked for.
        let github = MockGitHub()
        await github.setDeleteError(.notFound(resource: "schnaq/review comment"))
        let store = try DatabaseManager.inMemory()
        let id = try await enqueue(.deleteComment(.reviewComment(databaseID: 12)), in: store)
        let engine = makeEngine(github: github, store: store)

        let emitted = await drainCollectingEvents(engine)

        XCTAssertEqual(sentMutations(in: emitted).map(\.kind), [.commentDeleted])
        let row = try await store.outboxItem(id: id)
        XCTAssertNil(row)
    }

    func testADeleteThatIsRefusedStaysFailed() async throws {
        // A target with no delete is thrown as a validation error, which must never be read as
        // the `notFound` that means done.
        let refusal = GitHubError.validationFailed(message: "This post cannot be deleted.")
        let github = MockGitHub()
        await github.setDeleteError(refusal)
        let store = try DatabaseManager.inMemory()
        let id = try await enqueue(.deleteComment(.review(databaseID: 13)), in: store)
        let engine = makeEngine(github: github, store: store)

        let emitted = await drainCollectingEvents(engine)

        XCTAssertTrue(sentMutations(in: emitted).isEmpty)
        let row = try await store.outboxItem(id: id)
        XCTAssertEqual(row?.state, .failed)
    }

    func testAnEditOfAPostThatIsGoneFailsRatherThanPretendingToBeSent() async throws {
        let notFound = GitHubError.notFound(resource: "schnaq/review#1 edit")
        let github = MockGitHub()
        await github.setEditError(notFound)
        let store = try DatabaseManager.inMemory()
        let id = try await enqueue(.editComment(.issueComment(databaseID: 11), body: "New"), in: store)
        let engine = makeEngine(github: github, store: store)

        let emitted = await drainCollectingEvents(engine)

        XCTAssertTrue(sentMutations(in: emitted).isEmpty)
        let row = try await store.outboxItem(id: id)
        XCTAssertEqual(row?.state, .failed)
        XCTAssertEqual(row?.lastErrorCode.flatMap(GitHubError.init(storageCode:)), notFound)
    }

    // MARK: - The last word on a post (ADR 0043, C)

    func testAnOlderEditBehindANewerOneIsNotSent() async throws {
        let github = MockGitHub()
        let store = try DatabaseManager.inMemory()
        let target = ConversationTarget.issueComment(databaseID: 11)
        let older = try await enqueue(.editComment(target, body: "First try."), in: store)
        let newer = try await enqueue(.editComment(target, body: "Second try."), in: store, queuedAfter: 1)
        let engine = makeEngine(github: github, store: store)

        await engine.drainOutbox()

        let edits = await github.edits
        XCTAssertEqual(edits.map(\.body), ["Second try."])
        let olderRow = try await store.outboxItem(id: older)
        let newerRow = try await store.outboxItem(id: newer)
        XCTAssertNil(olderRow, "superseded, which is what the reviewer asked for")
        XCTAssertNil(newerRow)
    }

    func testAnOlderEditBehindADeleteIsNotSent() async throws {
        let github = MockGitHub()
        let store = try DatabaseManager.inMemory()
        let target = ConversationTarget.reviewComment(databaseID: 12)
        _ = try await enqueue(.editComment(target, body: "Never mind."), in: store)
        _ = try await enqueue(.deleteComment(target), in: store, queuedAfter: 1)
        let engine = makeEngine(github: github, store: store)

        await engine.drainOutbox()

        let edits = await github.edits
        let deletions = await github.deletions
        XCTAssertTrue(edits.isEmpty)
        XCTAssertEqual(deletions, [target])
    }

    /// The edit was in flight when the newer one was queued, so the app could not take it out; it
    /// failed and waits out a backoff while the newer one is sent and leaves the outbox. Its retry
    /// would put the replaced text back.
    func testAnEditInBackoffIsTakenOutByTheNewerOneSentBeforeIt() async throws {
        let github = MockGitHub()
        let store = try DatabaseManager.inMemory()
        let target = ConversationTarget.issueComment(databaseID: 11)
        let older = try await enqueue(.editComment(target, body: "First try."), in: store)
        _ = try await store.claimReadyOutboxItems(now: now)
        try await store.markOutboxItemFailed(id: older, error: "502 Bad Gateway", now: now, retriable: true)
        _ = try await enqueue(.editComment(target, body: "Second try."), in: store, queuedAfter: 1)
        let engine = makeEngine(github: github, store: store)

        await engine.drainOutbox()

        let edits = await github.edits
        XCTAssertEqual(edits.map(\.body), ["Second try."])
        let olderRow = try await store.outboxItem(id: older)
        XCTAssertNil(olderRow, "a retry would land after the newer edit")
    }

    /// A refused delete brings the comment back, which can then be edited; a Retry of the delete
    /// from Settings → Sync must still delete it rather than claim it did.
    func testADeleteWithANewerEditBehindItIsStillSent() async throws {
        let github = MockGitHub()
        let store = try DatabaseManager.inMemory()
        let target = ConversationTarget.issueComment(databaseID: 11)
        _ = try await enqueue(.deleteComment(target), in: store)
        _ = try await enqueue(.editComment(target, body: "Kept after all."), in: store, queuedAfter: 1)
        let engine = makeEngine(github: github, store: store)

        await engine.drainOutbox()

        let deletions = await github.deletions
        XCTAssertEqual(deletions, [target])
    }

    func testAnEditOfAnotherPostIsNoReasonToHoldOneBack() async throws {
        let github = MockGitHub()
        let store = try DatabaseManager.inMemory()
        _ = try await enqueue(.editComment(.issueComment(databaseID: 11), body: "One."), in: store)
        _ = try await enqueue(.editComment(.issueComment(databaseID: 12), body: "Two."), in: store, queuedAfter: 1)
        _ = try await enqueue(.deleteComment(.reviewComment(databaseID: 11)), in: store, queuedAfter: 2)
        let engine = makeEngine(github: github, store: store)

        await engine.drainOutbox()

        let edits = await github.edits
        XCTAssertEqual(edits.map(\.body), ["One.", "Two."])
    }

    func testASingleInlineCommentIsSentWithItsCommit() async throws {
        let github = MockGitHub()
        let store = try DatabaseManager.inMemory()
        let comment = DraftComment(path: "a.swift", line: 4, body: "Nit")
        _ = try await enqueue(.addReviewComment(comment, commitOid: "head-1"), in: store)
        let engine = makeEngine(github: github, store: store)

        await engine.drainOutbox()

        let sent = await github.reviewComments
        XCTAssertEqual(sent.map(\.comment), [comment])
        XCTAssertEqual(sent.map(\.commitOid), ["head-1"])
        let remaining = try await store.allOutboxItems()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testReplyMergeAndReadyForReviewAreDispatched() async throws {
        let github = MockGitHub()
        let store = try DatabaseManager.inMemory()
        _ = try await enqueue(
            .replyToComment(commentDatabaseID: 42, body: "Thanks!"),
            in: store
        )
        _ = try await enqueue(.merge(method: "squash", expectedHeadOid: "head-1"), in: store)
        _ = try await enqueue(.markReadyForReview, in: store)
        _ = try await enqueue(.unresolveThread(threadID: "PRRT_9"), in: store)
        let engine = makeEngine(github: github, store: store)

        await engine.drainOutbox()

        let replies = await github.replies
        XCTAssertEqual(replies.count, 1)
        XCTAssertEqual(replies.first?.commentID, 42)

        let merges = await github.merges
        XCTAssertEqual(merges.first?.method, .squash)
        XCTAssertEqual(merges.first?.sha, "head-1")

        let ready = await github.readyForReview
        XCTAssertEqual(ready, ["PR_1"])

        let unresolved = await github.unresolvedThreads
        XCTAssertEqual(unresolved, ["PRRT_9"])

        let remaining = try await store.allOutboxItems()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testSubmittingAReviewRevalidatesTheHeadAndClearsTheDraft() async throws {
        let github = MockGitHub()
        await github.setHeadOid("head-1", repo: repo, number: 1)
        let store = try DatabaseManager.inMemory()
        let pending = draft(headOid: "head-1")
        try await store.saveDraft(pending)
        _ = try await enqueue(.submitReview(pending), in: store)
        let engine = makeEngine(github: github, store: store)

        await engine.drainOutbox()

        let submitted = await github.submittedDrafts
        XCTAssertEqual(submitted.count, 1)
        XCTAssertEqual(submitted.first?.verdict, .approve)

        let storedDraft = try await store.fetchDraft(prID: "PR_1")
        XCTAssertNil(storedDraft, "a submitted draft is cleared")

        let remaining = try await store.allOutboxItems()
        XCTAssertTrue(remaining.isEmpty)

        let headChecks = await github.headOidRequests
        XCTAssertEqual(headChecks, ["schnaq/review#1"])
    }

    func testAReviewSentAnywaySkipsTheHeadCheckAndGoesOutOnTheReviewedCommit() async throws {
        let github = MockGitHub()
        await github.setHeadOid("head-2", repo: repo, number: 1)
        let store = try DatabaseManager.inMemory()
        let pending = draft(headOid: "head-1")
        try await store.saveDraft(pending)
        let id = try await enqueue(.submitReview(pending), in: store)
        let engine = makeEngine(github: github, store: store)
        await engine.drainOutbox()
        let parked = try await store.outboxItem(id: id)
        XCTAssertEqual(parked?.state, .conflicted, "the ordinary check parks it first")

        try await store.sendConflictedReviewAnyway(id: id)
        await engine.drainOutbox()

        let submitted = await github.submittedDrafts
        XCTAssertEqual(submitted.map(\.basedOnHeadOid), ["head-1"], "sent as commit_id")
        let headChecks = await github.headOidRequests
        XCTAssertEqual(headChecks.count, 1, "only the first drain asked for the head")
        let remaining = try await store.allOutboxItems()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testAParkedBranchUpdateSaysWhichWriteItWas() async throws {
        let github = MockGitHub()
        await github.setUpdateBranchError(.staleHead(expected: "head-1", actual: "head-2"))
        let store = try DatabaseManager.inMemory()
        _ = try await enqueue(.updateBranch(expectedHeadOid: "head-1"), in: store)
        let engine = makeEngine(github: github, store: store)

        let emitted = await drainCollectingEvents(engine)

        let writes = emitted.compactMap { event -> DraftConflict.Write? in
            if case .draftConflict(let conflict) = event { return conflict.write }
            return nil
        }
        XCTAssertEqual(writes, [.updateBranch])
    }

    // MARK: - Deleting the merged head branch (ADR 0005's 2026-09-05 amendment)

    func testAMergeThatAsksForItDeletesTheHeadBranchAfterTheMerge() async throws {
        let github = MockGitHub()
        await github.setBranchContext(
            HeadBranchContext(
                headRefName: "agent/token-store",
                headRepositoryFullName: repo.fullName,
                defaultBranchName: "main"
            ),
            repo: repo,
            number: 1
        )
        let store = try DatabaseManager.inMemory()
        _ = try await enqueue(
            .merge(method: "squash", expectedHeadOid: "head-1", deletesHeadBranch: true),
            in: store
        )
        let engine = makeEngine(github: github, store: store, branchDeletion: github)

        await engine.drainOutbox()

        // The order is the assertion: a branch is only a leftover once the merge has landed.
        let log = await github.writeLog
        XCTAssertEqual(log, ["merge #1", "delete agent/token-store"])
        let remaining = try await store.allOutboxItems()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testABranchDeletionThatFailsStillLeavesTheMergeSucceeded() async throws {
        // The whole reason the deletion is swallowed: the merge already happened on GitHub, and
        // a row that reported failure would be retried into a merge GitHub refuses.
        let github = MockGitHub()
        await github.setDeleteBranchError(.server(status: 500, message: "boom"))
        let store = try DatabaseManager.inMemory()
        _ = try await enqueue(
            .merge(method: "squash", expectedHeadOid: "head-1", deletesHeadBranch: true),
            in: store
        )
        let engine = makeEngine(github: github, store: store, branchDeletion: github)

        await engine.drainOutbox()

        let remaining = try await store.allOutboxItems()
        XCTAssertTrue(remaining.isEmpty, "the merge row left the queue")
        let merges = await github.merges
        XCTAssertEqual(merges.count, 1, "and the merge was not sent a second time")

        // A second drain has nothing left to send, which is the same statement from the other
        // side: nothing was queued for a retry.
        await engine.drainOutbox()
        let mergesAfterSecondDrain = await github.merges
        XCTAssertEqual(mergesAfterSecondDrain.count, 1)
    }

    func testAProbeThatFailsDeletesNothingAndStillSucceeds() async throws {
        let github = MockGitHub()
        await github.setBranchContextError(.server(status: 502, message: "bad gateway"))
        let store = try DatabaseManager.inMemory()
        _ = try await enqueue(
            .merge(method: "squash", expectedHeadOid: "head-1", deletesHeadBranch: true),
            in: store
        )
        let engine = makeEngine(github: github, store: store, branchDeletion: github)

        await engine.drainOutbox()

        let deleted = await github.deletedBranches
        XCTAssertTrue(deleted.isEmpty, "a guard that could not be evaluated is a refusal")
        let remaining = try await store.allOutboxItems()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testAMergeThatDoesNotAskForItNeverEvenProbes() async throws {
        let github = MockGitHub()
        let store = try DatabaseManager.inMemory()
        _ = try await enqueue(.merge(method: "squash", expectedHeadOid: "head-1"), in: store)
        let engine = makeEngine(github: github, store: store, branchDeletion: github)

        await engine.drainOutbox()

        let probes = await github.branchContextRequests
        XCTAssertTrue(probes.isEmpty, "the request is only made when the row asked for a deletion")
        let deleted = await github.deletedBranches
        XCTAssertTrue(deleted.isEmpty)
    }

    func testAForksHeadBranchIsNeverDeleted() async throws {
        let github = MockGitHub()
        await github.setBranchContext(
            HeadBranchContext(
                headRefName: "patch-1",
                headRepositoryFullName: "someone-else/review",
                defaultBranchName: "main"
            ),
            repo: repo,
            number: 1
        )
        let store = try DatabaseManager.inMemory()
        _ = try await enqueue(
            .merge(method: "merge", expectedHeadOid: "head-1", deletesHeadBranch: true),
            in: store
        )
        let engine = makeEngine(github: github, store: store, branchDeletion: github)

        await engine.drainOutbox()

        let deleted = await github.deletedBranches
        XCTAssertTrue(deleted.isEmpty, "the branch of a cross-repository pull request is not ours")
        let log = await github.writeLog
        XCTAssertEqual(log, ["merge #1"])
        let remaining = try await store.allOutboxItems()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testTheRepositorysDefaultBranchIsNeverDeleted() async throws {
        // A pull request from `main` into a release branch is an ordinary thing to open.
        let github = MockGitHub()
        await github.setBranchContext(
            HeadBranchContext(
                headRefName: "main",
                headRepositoryFullName: repo.fullName,
                defaultBranchName: "main"
            ),
            repo: repo,
            number: 1
        )
        let store = try DatabaseManager.inMemory()
        _ = try await enqueue(
            .merge(method: "merge", expectedHeadOid: "head-1", deletesHeadBranch: true),
            in: store
        )
        let engine = makeEngine(github: github, store: store, branchDeletion: github)

        await engine.drainOutbox()

        let deleted = await github.deletedBranches
        XCTAssertTrue(deleted.isEmpty)
        let remaining = try await store.allOutboxItems()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testAnEngineWithoutTheBranchPortMergesAndDeletesNothing() async throws {
        let github = MockGitHub()
        let store = try DatabaseManager.inMemory()
        _ = try await enqueue(
            .merge(method: "squash", expectedHeadOid: "head-1", deletesHeadBranch: true),
            in: store
        )
        let engine = makeEngine(github: github, store: store)

        await engine.drainOutbox()

        let log = await github.writeLog
        XCTAssertEqual(log, ["merge #1"])
        let remaining = try await store.allOutboxItems()
        XCTAssertTrue(remaining.isEmpty, "the merge is a merge either way")
    }

    // MARK: - A merge that has already landed (ADR 0006)

    func testAMergeGitHubHasAlreadyLandedIsSentRatherThanFailed() async throws {
        // The crash window this closes: the merge reached GitHub, the app died before the row
        // was marked succeeded, and the next launch sent the row again. GitHub answers a merge
        // on an already-merged pull request with the same `405` it answers one that cannot be
        // merged at all with — so without the read, a merge that landed is parked as failed.
        let github = MockGitHub()
        await github.setMergeError(.notMergeable(message: "Pull Request is not mergeable"))
        await github.setIsMerged(true, number: 1)
        await github.setBranchContext(
            HeadBranchContext(
                headRefName: "agent/token-store",
                headRepositoryFullName: repo.fullName,
                defaultBranchName: "main"
            ),
            repo: repo,
            number: 1
        )
        let store = try DatabaseManager.inMemory()
        _ = try await enqueue(
            .merge(method: "squash", expectedHeadOid: "head-1", deletesHeadBranch: true),
            in: store
        )
        let engine = makeEngine(github: github, store: store, branchDeletion: github)

        let emitted = await drainCollectingEvents(engine)

        XCTAssertEqual(sentMutations(in: emitted).map(\.kind), [.merged(method: "squash")])
        XCTAssertFalse(
            emitted.contains { event in
                if case .syncFailed = event { return true }
                return false
            },
            "a merge that landed is not a failure, whichever attempt it landed on"
        )
        let remaining = try await store.allOutboxItems()
        XCTAssertTrue(remaining.isEmpty, "the row is gone, exactly as after a merge GitHub took")
        let deleted = await github.deletedBranches
        XCTAssertEqual(
            deleted.map(\.name),
            ["agent/token-store"],
            "and the follow-up runs, because the merge did happen"
        )
        let probes = await github.mergedProbes
        XCTAssertEqual(probes, ["\(repo.fullName)#1"], "asked once, and only on the refusal")
    }

    func testAMergeGitHubRefusesAndHasNotMergedIsStillAFailure() async throws {
        let github = MockGitHub()
        await github.setMergeError(.notMergeable(message: "Pull Request is not mergeable"))
        let store = try DatabaseManager.inMemory()
        _ = try await enqueue(.merge(method: "squash", expectedHeadOid: "head-1"), in: store)
        let engine = makeEngine(github: github, store: store)

        let emitted = await drainCollectingEvents(engine)

        let stored = try await store.allOutboxItems()
        XCTAssertEqual(stored.first?.state, .failed)
        XCTAssertEqual(stored.first?.lastError?.contains("cannot be merged"), true)
        XCTAssertTrue(
            sentMutations(in: emitted).isEmpty,
            "nothing reached GitHub, so nothing may claim it did"
        )
        let probes = await github.mergedProbes
        XCTAssertEqual(probes.count, 1, "the refusal is checked, once")
    }

    func testTheRowIsMarkedSucceededBeforeTheHeadBranchIsDeleted() async throws {
        // Everything between the merge and the mark is a window in which a crash costs the
        // *merge*: the row is reset to pending on the next launch and re-sent. The deletion is
        // two more round-trips, so it sits outside that window rather than inside it.
        let github = MockGitHub()
        await github.setBranchContext(
            HeadBranchContext(
                headRefName: "agent/token-store",
                headRepositoryFullName: repo.fullName,
                defaultBranchName: "main"
            ),
            repo: repo,
            number: 1
        )
        let database = try DatabaseManager.inMemory()
        _ = try await enqueue(
            .merge(method: "squash", expectedHeadOid: "head-1", deletesHeadBranch: true),
            in: database
        )
        let engine = makeEngine(
            github: github,
            store: MarkRecordingStore(wrapping: database, loggingInto: github),
            branchDeletion: github
        )

        await engine.drainOutbox()

        let log = await github.writeLog
        XCTAssertEqual(log, ["merge #1", "mark succeeded", "delete agent/token-store"])
        let remaining = try await database.allOutboxItems()
        XCTAssertTrue(remaining.isEmpty)
    }

    // MARK: - Announcing what actually reached GitHub (ADR 0012)

    func testEverySentMutationMapsToAKind() {
        XCTAssertEqual(
            SyncEngine.sentKind(for: .submitReview(draft(headOid: "head-1"))),
            .reviewSubmitted(verdict: .approve, inlineCommentCount: 1)
        )
        XCTAssertEqual(
            SyncEngine.sentKind(
                for: .submitReview(ReviewDraft(prID: "PR_1", basedOnHeadOid: ""))
            ),
            .reviewSubmitted(verdict: nil, inlineCommentCount: 0),
            "a draft parked as pending still reports what it carried"
        )
        XCTAssertEqual(
            SyncEngine.sentKind(for: .replyToComment(commentDatabaseID: 1, body: "hi")),
            .replyPosted
        )
        XCTAssertEqual(SyncEngine.sentKind(for: .resolveThread(threadID: "T")), .threadResolved)
        XCTAssertEqual(
            SyncEngine.sentKind(for: .unresolveThread(threadID: "T")),
            .threadUnresolved
        )
        XCTAssertEqual(
            SyncEngine.sentKind(for: .merge(method: "rebase", expectedHeadOid: nil)),
            .merged(method: "rebase")
        )
        XCTAssertEqual(SyncEngine.sentKind(for: .markReadyForReview), .markedReadyForReview)
        XCTAssertEqual(
            SyncEngine.sentKind(for: .updateBranch(expectedHeadOid: "head-1")),
            .branchUpdated
        )
        XCTAssertEqual(
            SyncEngine.sentKind(for: .react(subjectID: "IC_1", content: .eyes, adding: true)),
            .reactionChanged
        )
        XCTAssertEqual(
            SyncEngine.sentKind(for: .react(subjectID: "IC_1", content: .eyes, adding: false)),
            .reactionChanged,
            "taking a reaction back is the same kind of change as adding one"
        )
        XCTAssertEqual(
            SyncEngine.sentKind(for: .editComment(.description, body: "x")),
            .commentEdited
        )
        XCTAssertEqual(
            SyncEngine.sentKind(for: .deleteComment(.issueComment(databaseID: 1))),
            .commentDeleted
        )
        // A stacked merge is announced by how far GitHub got (ADR 0042); `failed` is no send.
        XCTAssertEqual(
            SyncEngine.sentKind(forStackedMerge: .merged, method: "squash"),
            .merged(method: "squash")
        )
        XCTAssertEqual(
            SyncEngine.sentKind(forStackedMerge: .enqueued, method: "squash"),
            .mergeEnqueued
        )
        XCTAssertEqual(
            SyncEngine.sentKind(forStackedMerge: .pending, method: "squash"),
            .mergeStarted
        )
        XCTAssertNil(SyncEngine.sentKind(forStackedMerge: .failed, method: "squash"))
    }

    // MARK: - Stacked merges (ADR 0042)

    private func stackedMergeRow(deletesHeadBranch: Bool = false) -> OutboxAction {
        .merge(method: "squash", expectedHeadOid: "head-1", deletesHeadBranch: deletesHeadBranch)
    }

    func testAPullRequestInNoStackIsMergedSynchronouslyExactlyAsBefore() async throws {
        let github = MockGitHub()
        let store = try DatabaseManager.inMemory()
        _ = try await enqueue(stackedMergeRow(), in: store)
        let engine = makeEngine(github: github, store: store, stacked: ["PR_OTHER"])

        let sent = sentMutations(in: await drainCollectingEvents(engine))

        let merges = await github.merges
        XCTAssertEqual(merges.map(\.number), [1])
        let asyncMerges = await github.asyncMerges
        XCTAssertTrue(asyncMerges.isEmpty)
        XCTAssertEqual(sent.map(\.kind), [.merged(method: "squash")])
    }

    func testAStackedMergeGoesThroughTheAsynchronousApiPinnedToTheHead() async throws {
        let github = MockGitHub()
        await github.scriptAsyncMerge(answer: AsyncMergeResult(status: .merged))
        let store = try DatabaseManager.inMemory()
        _ = try await enqueue(stackedMergeRow(), in: store)
        let sleeper = RecordingSleeper()
        let engine = makeEngine(github: github, store: store, stacked: ["PR_1"], sleeper: sleeper)

        let sent = sentMutations(in: await drainCollectingEvents(engine))

        let merges = await github.merges
        XCTAssertTrue(merges.isEmpty, "a stack cannot be merged with the synchronous endpoint")
        let asyncMerges = await github.asyncMerges
        XCTAssertEqual(asyncMerges.map(\.number), [1])
        XCTAssertEqual(asyncMerges.map(\.method), [.squash])
        XCTAssertEqual(asyncMerges.map(\.sha), ["head-1"])
        let polls = await github.asyncMergePolls
        XCTAssertTrue(polls.isEmpty, "an answer that is already final is not polled")
        let waits = await sleeper.recorded
        XCTAssertTrue(waits.isEmpty)
        XCTAssertEqual(sent.map(\.kind), [.merged(method: "squash")])
        let remaining = try await store.allOutboxItems()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testAPendingStackedMergeIsPolledUntilItLands() async throws {
        let github = MockGitHub()
        await github.scriptAsyncMerge(
            answer: AsyncMergeResult(status: .pending, uuid: "u-1"),
            statuses: [
                // A short answer without the uuid: the polling goes on with the `PUT`'s.
                AsyncMergeResult(status: .pending, message: "Merging"),
                AsyncMergeResult(status: .merged, uuid: "u-1"),
            ]
        )
        let store = try DatabaseManager.inMemory()
        _ = try await enqueue(stackedMergeRow(), in: store)
        let sleeper = RecordingSleeper()
        let engine = makeEngine(github: github, store: store, stacked: ["PR_1"], sleeper: sleeper)

        let sent = sentMutations(in: await drainCollectingEvents(engine))

        let polls = await github.asyncMergePolls
        XCTAssertEqual(polls, ["u-1", "u-1"])
        let waits = await sleeper.recorded.map(\.inSeconds)
        XCTAssertEqual(waits, [3, 3])
        XCTAssertEqual(sent.map(\.kind), [.merged(method: "squash")])
    }

    func testAStackedMergeThatJoinsTheMergeQueueIsSentAsEnqueued() async throws {
        let github = MockGitHub()
        await github.scriptAsyncMerge(
            answer: AsyncMergeResult(status: .pending, uuid: "u-1"),
            statuses: [AsyncMergeResult(status: .enqueued, uuid: "u-1")]
        )
        let store = try DatabaseManager.inMemory()
        _ = try await enqueue(stackedMergeRow(), in: store)
        let engine = makeEngine(github: github, store: store, stacked: ["PR_1"])

        let sent = sentMutations(in: await drainCollectingEvents(engine))

        XCTAssertEqual(sent.map(\.kind), [.mergeEnqueued])
        let remaining = try await store.allOutboxItems()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testAStackedMergeStillRunningAfterThePollingWindowIsSentAsStarted() async throws {
        let github = MockGitHub()
        await github.scriptAsyncMerge(answer: AsyncMergeResult(status: .pending, uuid: "u-1"))
        let store = try DatabaseManager.inMemory()
        _ = try await enqueue(stackedMergeRow(), in: store)
        let sleeper = RecordingSleeper()
        let engine = makeEngine(github: github, store: store, stacked: ["PR_1"], sleeper: sleeper)

        let sent = sentMutations(in: await drainCollectingEvents(engine))

        let polls = await github.asyncMergePolls
        XCTAssertEqual(polls.count, 3)
        let waits = await sleeper.recorded.map(\.inSeconds)
        XCTAssertEqual(waits, [3, 3, 3], "about ten seconds, then the sweep takes over")
        XCTAssertEqual(sent.map(\.kind), [.mergeStarted])
        let remaining = try await store.allOutboxItems()
        XCTAssertTrue(remaining.isEmpty, "the row is sent; the outcome is read off the sweep")
    }

    func testAPendingAnswerWithoutAUuidIsSentAsStartedWithoutPolling() async throws {
        let github = MockGitHub()
        await github.scriptAsyncMerge(answer: AsyncMergeResult(status: .pending, message: "Queued"))
        let store = try DatabaseManager.inMemory()
        _ = try await enqueue(stackedMergeRow(), in: store)
        let engine = makeEngine(github: github, store: store, stacked: ["PR_1"])

        let sent = sentMutations(in: await drainCollectingEvents(engine))

        let polls = await github.asyncMergePolls
        XCTAssertTrue(polls.isEmpty)
        XCTAssertEqual(sent.map(\.kind), [.mergeStarted])
    }

    func testAPollThatFailsAfterGitHubAcceptedTheMergeNeverFailsTheRow() async throws {
        // The merge is running on GitHub; failing the row would put a retry of a write that
        // cannot be taken back in front of the user.
        let github = MockGitHub()
        await github.scriptAsyncMerge(
            answer: AsyncMergeResult(status: .pending, uuid: "u-1"),
            statusError: .transport(message: "offline")
        )
        let store = try DatabaseManager.inMemory()
        _ = try await enqueue(stackedMergeRow(), in: store)
        let engine = makeEngine(github: github, store: store, stacked: ["PR_1"])

        let emitted = await drainCollectingEvents(engine)

        XCTAssertEqual(sentMutations(in: emitted).map(\.kind), [.mergeStarted])
        let remaining = try await store.allOutboxItems()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testAMergeAlreadyUnderWayIsSentAsStartedRatherThanFailed() async throws {
        // GitHub's `409` on this endpoint: a merge request for the pull request exists already,
        // which is what a row re-sent after a crash finds.
        let github = MockGitHub()
        await github.scriptAsyncMerge(
            answer: AsyncMergeResult(status: .merged),
            error: .conflict(message: "A merge request is already enqueued for this pull request")
        )
        let store = try DatabaseManager.inMemory()
        _ = try await enqueue(stackedMergeRow(), in: store)
        let engine = makeEngine(github: github, store: store, stacked: ["PR_1"])

        let sent = sentMutations(in: await drainCollectingEvents(engine))

        XCTAssertEqual(sent.map(\.kind), [.mergeStarted])
        let remaining = try await store.allOutboxItems()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testAnyOtherConflictOnTheAsynchronousMergeIsParkedRatherThanReadAsStarted() async throws {
        // Only GitHub's "already enqueued" sentence is known to be harmless. Anything else a `409`
        // says is parked for the user, like a moved head, and never announced as a merge.
        let github = MockGitHub()
        await github.scriptAsyncMerge(
            answer: AsyncMergeResult(status: .merged),
            error: .conflict(message: "Base branch was modified")
        )
        let store = try DatabaseManager.inMemory()
        _ = try await enqueue(stackedMergeRow(), in: store)
        let engine = makeEngine(github: github, store: store, stacked: ["PR_1"])

        let emitted = await drainCollectingEvents(engine)

        XCTAssertTrue(sentMutations(in: emitted).isEmpty)
        let stored = try await store.allOutboxItems()
        XCTAssertEqual(stored.first?.state, .conflicted)
    }

    func testARefusedMergeOfAPullRequestStackedSinceTheLastSweepIsRetriedAsynchronously() async throws {
        // The stored summary has no stack yet, so the synchronous endpoint is tried and refuses.
        let github = MockGitHub()
        await github.setMergeError(.notMergeable(message: "Pull request is part of a stack"))
        await github.setStackedOnGitHub(true, number: 1)
        await github.scriptAsyncMerge(answer: AsyncMergeResult(status: .merged))
        let store = try DatabaseManager.inMemory()
        _ = try await enqueue(stackedMergeRow(deletesHeadBranch: true), in: store)
        let engine = makeEngine(github: github, store: store, branchDeletion: github)

        let sent = sentMutations(in: await drainCollectingEvents(engine))

        let probes = await github.stackProbes
        XCTAssertEqual(probes, [1], "asked once")
        let asyncMerges = await github.asyncMerges
        XCTAssertEqual(asyncMerges.map(\.sha), ["head-1"])
        XCTAssertEqual(sent.map(\.kind), [.merged(method: "squash")])
        let deleted = await github.deletedBranches
        XCTAssertTrue(deleted.isEmpty, "a stack's branches are GitHub's")
        let remaining = try await store.allOutboxItems()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testAValidationRefusalOfAPullRequestStackedSinceTheLastSweepIsRetriedAsynchronously() async throws {
        let github = MockGitHub()
        await github.setMergeError(.validationFailed(message: "Use the merge-async endpoint"))
        await github.setStackedOnGitHub(true, number: 1)
        await github.scriptAsyncMerge(answer: AsyncMergeResult(status: .enqueued))
        let store = try DatabaseManager.inMemory()
        _ = try await enqueue(stackedMergeRow(), in: store)
        let engine = makeEngine(github: github, store: store)

        let sent = sentMutations(in: await drainCollectingEvents(engine))

        let probes = await github.stackProbes
        XCTAssertEqual(probes, [1])
        XCTAssertEqual(sent.map(\.kind), [.mergeEnqueued])
    }

    func testARefusedMergeOfAnUnstackedPullRequestStillFailsAfterOneStackRead() async throws {
        let github = MockGitHub()
        await github.setMergeError(.notMergeable(message: "Required status check is failing"))
        let store = try DatabaseManager.inMemory()
        let id = try await enqueue(stackedMergeRow(), in: store)
        let engine = makeEngine(github: github, store: store)

        let emitted = await drainCollectingEvents(engine)

        XCTAssertTrue(sentMutations(in: emitted).isEmpty)
        let probes = await github.stackProbes
        XCTAssertEqual(probes, [1])
        let asyncMerges = await github.asyncMerges
        XCTAssertTrue(asyncMerges.isEmpty)
        let row = try await store.outboxItem(id: id)
        XCTAssertEqual(row?.state, .failed)
    }

    func testARefusedMergeThatHadAlreadyLandedIsNotAskedAboutAStack() async throws {
        let github = MockGitHub()
        await github.setMergeError(.notMergeable(message: "Pull Request is not mergeable"))
        await github.setIsMerged(true, number: 1)
        let store = try DatabaseManager.inMemory()
        _ = try await enqueue(stackedMergeRow(), in: store)
        let engine = makeEngine(github: github, store: store)

        let sent = sentMutations(in: await drainCollectingEvents(engine))

        XCTAssertEqual(sent.map(\.kind), [.merged(method: "squash")])
        let probes = await github.stackProbes
        XCTAssertTrue(probes.isEmpty)
    }

    func testAFailedStackedMergeIsParkedAsFailedWithGitHubsMessage() async throws {
        let github = MockGitHub()
        await github.scriptAsyncMerge(
            answer: AsyncMergeResult(status: .pending, uuid: "u-1"),
            statuses: [
                AsyncMergeResult(status: .failed, uuid: "u-1", message: "Stack has merge conflicts"),
            ]
        )
        let store = try DatabaseManager.inMemory()
        let id = try await enqueue(stackedMergeRow(), in: store)
        let engine = makeEngine(github: github, store: store, stacked: ["PR_1"])

        let emitted = await drainCollectingEvents(engine)

        XCTAssertTrue(sentMutations(in: emitted).isEmpty)
        let row = try await store.outboxItem(id: id)
        XCTAssertEqual(row?.state, .failed, "not retried: GitHub has given its verdict")
        XCTAssertEqual(row?.lastError?.contains("Stack has merge conflicts"), true)
        XCTAssertEqual(
            row?.lastErrorCode.flatMap(GitHubError.init(storageCode:)),
            .notMergeable(message: "Stack has merge conflicts")
        )
        let probes = await github.mergedProbes
        XCTAssertTrue(probes.isEmpty, "GitHub said this merge failed; there is nothing to ask")
    }

    func testAStackedMergeWhoseHeadMovedIsParkedLikeAnyMerge() async throws {
        let github = MockGitHub()
        await github.scriptAsyncMerge(
            answer: AsyncMergeResult(status: .merged),
            error: .staleHead(expected: "head-1", actual: nil)
        )
        let store = try DatabaseManager.inMemory()
        _ = try await enqueue(stackedMergeRow(), in: store)
        let engine = makeEngine(github: github, store: store, stacked: ["PR_1"])

        let emitted = await drainCollectingEvents(engine)

        let conflicts = emitted.compactMap { event -> DraftConflict? in
            if case .draftConflict(let conflict) = event { return conflict }
            return nil
        }
        XCTAssertEqual(conflicts.map(\.expectedHeadOid), ["head-1"])
        XCTAssertTrue(sentMutations(in: emitted).isEmpty)
        let stored = try await store.allOutboxItems()
        XCTAssertEqual(stored.first?.state, .conflicted)
    }

    func testAFailedStatusThatNamesAMovedHeadIsParkedRatherThanFailed() async throws {
        // GitHub cancels an asynchronous merge when the pull request is pushed to in between.
        let github = MockGitHub()
        await github.scriptAsyncMerge(
            answer: AsyncMergeResult(
                status: .failed,
                uuid: "u-1",
                message: "Expected head sha didn't match current head ref."
            )
        )
        let store = try DatabaseManager.inMemory()
        _ = try await enqueue(stackedMergeRow(), in: store)
        let engine = makeEngine(github: github, store: store, stacked: ["PR_1"])

        _ = await drainCollectingEvents(engine)

        let stored = try await store.allOutboxItems()
        XCTAssertEqual(stored.first?.state, .conflicted)
    }

    func testAStackThatIsNotReadyButAlreadyMergedIsSentRatherThanFailed() async throws {
        // A closed pull request is "not ready" (`400`) to the asynchronous endpoint — and a
        // merged one is closed. The same one read the synchronous merge makes tells them apart.
        let github = MockGitHub()
        await github.scriptAsyncMerge(
            answer: AsyncMergeResult(status: .merged),
            error: .notMergeable(message: "Pull request is closed")
        )
        await github.setIsMerged(true, number: 1)
        let store = try DatabaseManager.inMemory()
        _ = try await enqueue(stackedMergeRow(), in: store)
        let engine = makeEngine(github: github, store: store, stacked: ["PR_1"])

        let sent = sentMutations(in: await drainCollectingEvents(engine))

        XCTAssertEqual(sent.map(\.kind), [.merged(method: "squash")])
        let probes = await github.mergedProbes
        XCTAssertEqual(probes, ["\(repo.fullName)#1"])
    }

    func testAStackedMergeNeverDeletesTheHeadBranchBecauseGitHubManagesTheStacksBranches() async throws {
        let github = MockGitHub()
        await github.scriptAsyncMerge(answer: AsyncMergeResult(status: .merged))
        let store = try DatabaseManager.inMemory()
        _ = try await enqueue(stackedMergeRow(deletesHeadBranch: true), in: store)
        let engine = makeEngine(
            github: github,
            store: store,
            branchDeletion: github,
            stacked: ["PR_1"]
        )

        let sent = sentMutations(in: await drainCollectingEvents(engine))

        XCTAssertEqual(sent.map(\.kind), [.merged(method: "squash")])
        let probed = await github.branchContextRequests
        XCTAssertTrue(probed.isEmpty)
        let deleted = await github.deletedBranches
        XCTAssertTrue(deleted.isEmpty)
    }

    func testAStackLookupThatFailsIsARetryAndSendsNothing() async throws {
        let github = MockGitHub()
        let store = try DatabaseManager.inMemory()
        let id = try await enqueue(stackedMergeRow(), in: store)
        struct LookupFailed: Error {}
        let engine = SyncEngine(
            github: github,
            store: store,
            isStacked: { _ in throw LookupFailed() },
            sleeper: RecordingSleeper(),
            now: { Date(timeIntervalSince1970: 1_788_162_000) }
        )

        await engine.drainOutbox()

        let merges = await github.merges
        XCTAssertTrue(merges.isEmpty, "not knowing whether it is a stack is no reason to guess")
        let asyncMerges = await github.asyncMerges
        XCTAssertTrue(asyncMerges.isEmpty)
        let row = try await store.outboxItem(id: id)
        XCTAssertEqual(row?.state, .pending, "retried after a backoff")
    }

    func testASubmittedReviewIsAnnouncedWithItsVerdictAndCommentCount() async throws {
        let github = MockGitHub()
        await github.setHeadOid("head-1", repo: repo, number: 1)
        let store = try DatabaseManager.inMemory()
        let pending = draft(headOid: "head-1")
        try await store.saveDraft(pending)
        _ = try await enqueue(.submitReview(pending), in: store)
        let engine = makeEngine(github: github, store: store)

        let sent = sentMutations(in: await drainCollectingEvents(engine))

        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(sent.first?.prID, "PR_1")
        XCTAssertEqual(sent.first?.repo, repo)
        XCTAssertEqual(sent.first?.number, 1)
        XCTAssertEqual(
            sent.first?.kind,
            .reviewSubmitted(verdict: .approve, inlineCommentCount: 1)
        )
        XCTAssertEqual(sent.first?.sentAt, now)
    }

    func testAMergeIsAnnouncedWithTheMethodItUsed() async throws {
        let github = MockGitHub()
        let store = try DatabaseManager.inMemory()
        _ = try await enqueue(.merge(method: "squash", expectedHeadOid: "head-1"), in: store)
        let engine = makeEngine(github: github, store: store)

        let sent = sentMutations(in: await drainCollectingEvents(engine))

        XCTAssertEqual(sent.map(\.kind), [.merged(method: "squash")])
    }

    func testNothingIsAnnouncedWhenTheMutationDidNotReachGitHub() async throws {
        // A moved head: the row is parked, so the review never happened and nothing may claim
        // it did. This is the whole reason the announcement lives in the drain and not at the
        // point the user pressed the key.
        let conflicting = MockGitHub()
        await conflicting.setHeadOid("head-2", repo: repo, number: 1)
        let conflictStore = try DatabaseManager.inMemory()
        let pending = draft(headOid: "head-1")
        try await conflictStore.saveDraft(pending)
        _ = try await enqueue(.submitReview(pending), in: conflictStore)
        let conflictEngine = makeEngine(github: conflicting, store: conflictStore)

        let afterConflict = sentMutations(in: await drainCollectingEvents(conflictEngine))
        XCTAssertTrue(afterConflict.isEmpty)

        // A retryable server error: the row is still queued, so still nothing happened.
        let failing = MockGitHub()
        await failing.setHeadOid("head-1", repo: repo, number: 1)
        await failing.setSubmitError(.server(status: 502, message: "bad gateway"))
        let failStore = try DatabaseManager.inMemory()
        _ = try await enqueue(.submitReview(draft(headOid: "head-1")), in: failStore)
        let failEngine = makeEngine(github: failing, store: failStore)

        let afterFailure = sentMutations(in: await drainCollectingEvents(failEngine))
        XCTAssertTrue(afterFailure.isEmpty)
    }

    private func sentMutations(in events: [SyncEvent]) -> [SentMutation] {
        events.compactMap { event in
            if case .mutationSent(let mutation) = event { return mutation }
            return nil
        }
    }

    // MARK: - Conflict path

    func testAMovedHeadBlocksTheSubmitAndSurfacesAConflict() async throws {
        let github = MockGitHub()
        await github.setHeadOid("head-2", repo: repo, number: 1)
        let store = try DatabaseManager.inMemory()
        let pending = draft(headOid: "head-1")
        try await store.saveDraft(pending)
        _ = try await enqueue(.submitReview(pending), in: store)
        let engine = makeEngine(github: github, store: store)

        let emitted = await drainCollectingEvents(engine)

        let submitted = await github.submittedDrafts
        XCTAssertTrue(submitted.isEmpty, "nothing may be submitted against a moved head")

        let conflicts = emitted.compactMap { event -> DraftConflict? in
            if case .draftConflict(let conflict) = event { return conflict }
            return nil
        }
        XCTAssertEqual(conflicts.count, 1)
        XCTAssertEqual(conflicts.first?.expectedHeadOid, "head-1")
        XCTAssertEqual(conflicts.first?.actualHeadOid, "head-2")
        XCTAssertEqual(conflicts.first?.prID, "PR_1")

        let stored = try await store.allOutboxItems()
        XCTAssertEqual(stored.first?.state, .conflicted, "the row is parked, not retried")

        let draftAfter = try await store.fetchDraft(prID: "PR_1")
        XCTAssertNotNil(draftAfter, "the draft is kept so the user can re-apply it")
    }

    func testAStaleHeadOnMergeIsAlsoAConflict() async throws {
        let github = MockGitHub()
        await github.setMergeError(.staleHead(expected: "head-1", actual: "head-2"))
        let store = try DatabaseManager.inMemory()
        _ = try await enqueue(.merge(method: "merge", expectedHeadOid: "head-1"), in: store)
        let engine = makeEngine(github: github, store: store)

        let emitted = await drainCollectingEvents(engine)

        XCTAssertTrue(
            emitted.contains { event in
                if case .draftConflict = event { return true }
                return false
            }
        )
        let stored = try await store.allOutboxItems()
        XCTAssertEqual(stored.first?.state, .conflicted)
    }

    // MARK: - Update branch (ADR 0041)

    func testAnUpdateBranchIsSentPinnedAndAnnounced() async throws {
        let github = MockGitHub()
        let store = try DatabaseManager.inMemory()
        _ = try await enqueue(.updateBranch(expectedHeadOid: "head-1"), in: store, number: 7)
        let engine = makeEngine(github: github, store: store)

        let sent = sentMutations(in: await drainCollectingEvents(engine))

        let updates = await github.branchUpdates
        XCTAssertEqual(updates.map(\.number), [7])
        XCTAssertEqual(updates.map(\.sha), ["head-1"])
        XCTAssertEqual(sent.map(\.kind), [.branchUpdated])
        XCTAssertEqual(sent.first?.number, 7)
        let remaining = try await store.allOutboxItems()
        XCTAssertTrue(remaining.isEmpty)
        let probes = await github.headOidRequests
        XCTAssertTrue(probes.isEmpty, "the pin travels with the request, so nothing is probed")
    }

    func testAnUpdateAgainstAMovedHeadIsParkedAsAConflictAndNotAnnounced() async throws {
        // The series pinned a head the user saw; a push since then must not be built on. It is
        // parked exactly like the merge's stale head, so the series' "head moved" skip can read
        // one kind of row for both.
        let github = MockGitHub()
        await github.setUpdateBranchError(.staleHead(expected: "head-1", actual: nil))
        let store = try DatabaseManager.inMemory()
        _ = try await enqueue(.updateBranch(expectedHeadOid: "head-1"), in: store)
        let engine = makeEngine(github: github, store: store)

        let emitted = await drainCollectingEvents(engine)

        let conflicts = emitted.compactMap { event -> DraftConflict? in
            if case .draftConflict(let conflict) = event { return conflict }
            return nil
        }
        XCTAssertEqual(conflicts.map(\.expectedHeadOid), ["head-1"])
        XCTAssertTrue(sentMutations(in: emitted).isEmpty)
        let stored = try await store.allOutboxItems()
        XCTAssertEqual(stored.first?.state, .conflicted)
        XCTAssertEqual(
            stored.first?.lastError,
            "The pull request moved on before the branch could be updated"
        )
    }

    func testAnUpdateGitHubRefusesIsParkedAsFailed() async throws {
        let github = MockGitHub()
        await github.setUpdateBranchError(
            .validationFailed(message: "merge conflict between base and head")
        )
        let store = try DatabaseManager.inMemory()
        _ = try await enqueue(.updateBranch(expectedHeadOid: "head-1"), in: store)
        let engine = makeEngine(github: github, store: store)

        let emitted = await drainCollectingEvents(engine)

        XCTAssertTrue(sentMutations(in: emitted).isEmpty)
        let stored = try await store.allOutboxItems()
        XCTAssertEqual(stored.first?.state, .failed)
        XCTAssertEqual(stored.first?.lastError?.contains("merge conflict"), true)
    }

    // MARK: - Failure and backoff

    func testARetryableFailureSchedulesABackoff() async throws {
        let github = MockGitHub()
        await github.setHeadOid("head-1", repo: repo, number: 1)
        await github.setSubmitError(.server(status: 502, message: "bad gateway"))
        let store = try DatabaseManager.inMemory()
        let pending = draft(headOid: "head-1")
        _ = try await enqueue(.submitReview(pending), in: store)
        let engine = makeEngine(github: github, store: store)

        let emitted = await drainCollectingEvents(engine)

        let stored = try await store.allOutboxItems()
        XCTAssertEqual(stored.count, 1)
        XCTAssertEqual(stored.first?.state, .pending)
        XCTAssertEqual(stored.first?.attemptCount, 1)
        XCTAssertEqual(
            stored.first?.nextAttemptAt.timeIntervalSince1970 ?? 0,
            now.addingTimeInterval(5).timeIntervalSince1970,
            accuracy: 0.001
        )
        XCTAssertTrue(
            emitted.contains { event in
                if case .syncFailed(let failure) = event { return failure.stage == .outbox }
                return false
            }
        )
    }

    func testANonRetryableFailureIsParked() async throws {
        let github = MockGitHub()
        await github.setHeadOid("head-1", repo: repo, number: 1)
        await github.setSubmitError(.validationFailed(message: "line not in diff"))
        let store = try DatabaseManager.inMemory()
        _ = try await enqueue(.submitReview(draft(headOid: "head-1")), in: store)
        let engine = makeEngine(github: github, store: store)

        await engine.drainOutbox()

        let stored = try await store.allOutboxItems()
        XCTAssertEqual(stored.first?.state, .failed)
        XCTAssertEqual(stored.first?.lastError?.contains("line not in diff"), true)
    }

    func testItemsWaitingOnBackoffAreSkipped() async throws {
        let github = MockGitHub()
        let store = try DatabaseManager.inMemory()
        try await store.enqueue(
            OutboxItem(
                prID: "PR_1",
                repo: repo,
                number: 1,
                action: .resolveThread(threadID: "PRRT_1"),
                createdAt: now,
                attemptCount: 1,
                nextAttemptAt: now.addingTimeInterval(300),
                lastError: "offline",
                state: .pending
            )
        )
        let engine = makeEngine(github: github, store: store)

        await engine.drainOutbox()

        let resolved = await github.resolvedThreads
        XCTAssertTrue(resolved.isEmpty)
        let stored = try await store.allOutboxItems()
        XCTAssertEqual(stored.count, 1)
    }

    // MARK: - Concurrent drains

    /// Waits until `count` scripted calls are parked on the mock's gate.
    private func waitForGate(_ github: MockGitHub, count: Int) async throws {
        for _ in 0..<10_000 {
            if await github.gateWaiterCount >= count { return }
            await Task.yield()
        }
        XCTFail("the scripted call never reached the gate")
    }

    func testASecondDrainDuringAnInFlightSubmitDoesNotResubmit() async throws {
        let github = MockGitHub()
        await github.setHeadOid("head-1", repo: repo, number: 1)
        let store = try DatabaseManager.inMemory()
        let pending = draft(headOid: "head-1")
        try await store.saveDraft(pending)
        _ = try await enqueue(.submitReview(pending), in: store)
        let engine = makeEngine(github: github, store: store)

        // Drain #1 parks inside `submitReview`, exactly where the network would.
        await github.closeGate()
        let first = Task { await engine.drainOutbox() }
        try await waitForGate(github, count: 1)

        // This is the real scenario: the user hits `r a` on a second pull request, which
        // enqueues and drains again while the first submission is still in flight.
        await engine.drainOutbox()

        await github.openGate()
        await first.value

        let submitted = await github.submittedDrafts
        XCTAssertEqual(submitted.count, 1, "the same review must never be POSTed twice")
        let remaining = try await store.allOutboxItems()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testWorkEnqueuedDuringADrainIsPickedUpByTheSameDrain() async throws {
        let github = MockGitHub()
        await github.setHeadOid("head-1", repo: repo, number: 1)
        let store = try DatabaseManager.inMemory()
        let pending = draft(headOid: "head-1")
        try await store.saveDraft(pending)
        _ = try await enqueue(.submitReview(pending), in: store)
        let engine = makeEngine(github: github, store: store)

        await github.closeGate()
        let first = Task { await engine.drainOutbox() }
        try await waitForGate(github, count: 1)

        // A second mutation lands while the first drain is suspended. The coalesced re-drain
        // has to pick it up, or it would sit in the queue until the next sweep.
        _ = try await enqueue(.resolveThread(threadID: "PRRT_LATE"), in: store)
        await engine.drainOutbox()

        await github.openGate()
        await first.value

        let resolved = await github.resolvedThreads
        XCTAssertEqual(resolved, ["PRRT_LATE"])
        let remaining = try await store.allOutboxItems()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testFourConcurrentDrainsSendEachMutationOnce() async throws {
        let github = MockGitHub()
        let store = try DatabaseManager.inMemory()
        for index in 0..<6 {
            _ = try await enqueue(.resolveThread(threadID: "PRRT_\(index)"), in: store)
        }
        let engine = makeEngine(github: github, store: store)

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<4 {
                group.addTask { await engine.drainOutbox() }
            }
        }

        let resolved = await github.resolvedThreads
        XCTAssertEqual(resolved.count, 6)
        XCTAssertEqual(Set(resolved).count, 6, "no thread is resolved twice")
        let remaining = try await store.allOutboxItems()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testADraftWithoutABaseCommitSkipsTheStalenessProbe() async throws {
        let github = MockGitHub()
        let store = try DatabaseManager.inMemory()
        let pending = ReviewDraft(prID: "PR_1", verdict: .comment, basedOnHeadOid: "")
        _ = try await enqueue(.submitReview(pending), in: store)
        let engine = makeEngine(github: github, store: store)

        await engine.drainOutbox()

        let headChecks = await github.headOidRequests
        XCTAssertTrue(headChecks.isEmpty)
        let submitted = await github.submittedDrafts
        XCTAssertEqual(submitted.count, 1)
    }

    // MARK: - Issue writes and their staleness precondition (ADR 0032's Sprint 4a amendment)

    /// Queues one issue action against an issue last updated at ``now``.
    ///
    /// The row's `prID`, `repo` and `number` are the *issue's*: `OutboxItem` reuses its three
    /// target fields for whichever kind of node the action names.
    private func enqueueIssue(
        _ action: OutboxAction,
        in store: DatabaseManager,
        queuedAfter offset: TimeInterval = 0
    ) async throws {
        try await store.enqueue(
            OutboxItem(
                prID: "I_1",
                repo: repo,
                number: 128,
                action: action,
                // Distinct, because the drain claims in `createdAt` order and a test that
                // asserts on the order of two state changes must not depend on a tie-break.
                createdAt: now.addingTimeInterval(offset),
                nextAttemptAt: Date(timeIntervalSince1970: 0)
            )
        )
    }

    // MARK: - Commenting on and closing a pull request

    func testAPullRequestCommentIsSentWithoutProbingAnything() async throws {
        let github = MockGitHub()
        let writer = MockIssueWriter()
        let store = try DatabaseManager.inMemory()
        let id = try await enqueue(.addPullRequestComment(body: "Two thoughts, both small."), in: store, number: 182)
        let engine = makeEngine(github: github, store: store, issueWrites: writer)

        await engine.drainOutbox()

        let comments = await writer.comments
        XCTAssertEqual(
            comments,
            [MockIssueWriter.Comment(repo: repo, number: 182, body: "Two thoughts, both small.")]
        )
        let probes = await writer.probes
        XCTAssertTrue(
            probes.isEmpty,
            "a comment is pinned to nothing, so there is nothing to probe, saw \(probes)"
        )
        let row = try await store.outboxItem(id: id)
        XCTAssertNil(row, "a sent row leaves the queue")
    }

    func testCloseWithACommentClosesFirstSoARetryCannotPostItTwice() async throws {
        let github = MockGitHub()
        let writer = MockIssueWriter()
        let store = try DatabaseManager.inMemory()
        _ = try await enqueue(.closePullRequest(comment: "Superseded by #191."), in: store, number: 182)
        let engine = makeEngine(github: github, store: store, issueWrites: writer)

        await engine.drainOutbox()

        let order = await writer.writeLog
        XCTAssertEqual(
            order,
            ["state:closed", "comment"],
            "closing first is what makes a retry after a half-failure safe: the close is a no-op "
                + "the second time, the comment would not be"
        )
        let changes = await writer.stateChanges
        XCTAssertEqual(
            changes,
            [
                MockIssueWriter.StateChange(
                    repo: repo,
                    number: 182,
                    state: "closed",
                    // A pull request is closed or merged; `state_reason` is an issue's word.
                    stateReason: nil
                )
            ]
        )
        let comments = await writer.comments
        XCTAssertEqual(
            comments,
            [MockIssueWriter.Comment(repo: repo, number: 182, body: "Superseded by #191.")]
        )
    }

    func testACommentRefusedAfterTheCloseLandedDoesNotReportTheCloseAsFailed() async throws {
        // The lie this guards against: the pull request *is* closed on GitHub, and the user is
        // told "Could not close octocat/review#182" and left with a close to retry.
        let github = MockGitHub()
        let writer = MockIssueWriter()
        await writer.setCommentError(.validationFailed(message: "Body is too long"))
        let store = try DatabaseManager.inMemory()
        let id = try await enqueue(
            .closePullRequest(comment: "Superseded by #191."),
            in: store,
            number: 182
        )
        let engine = makeEngine(github: github, store: store, issueWrites: writer)

        let events = await drainCollectingEvents(engine)

        let row = try await store.outboxItem(id: id)
        XCTAssertNil(row, "the close happened, so the row is done")
        XCTAssertTrue(
            events.contains { event in
                if case .mutationSent(let sent) = event {
                    return sent.kind == .pullRequestClosed(withComment: true)
                }
                return false
            },
            "the close reached GitHub and has to be announced as such"
        )
        // And the half that did not happen is said out loud rather than buried.
        let complaint = events.compactMap { event -> String? in
            if case .syncFailed(let failure) = event, failure.stage == .outbox {
                return failure.message
            }
            return nil
        }
        XCTAssertEqual(complaint.count, 1)
        XCTAssertTrue(complaint.first?.contains("was closed, but the comment") == true, "\(complaint)")
    }

    func testACommentThatFailedForARetryableReasonKeepsTheRowQueued() async throws {
        // The other direction: a tunnel is not a refusal. The row stays, and the retry closes a
        // closed pull request — a no-op — and posts the comment that never went out.
        let github = MockGitHub()
        let writer = MockIssueWriter()
        await writer.setCommentError(.transport(message: "offline"))
        let store = try DatabaseManager.inMemory()
        let id = try await enqueue(
            .closePullRequest(comment: "Superseded by #191."),
            in: store,
            number: 182
        )
        let engine = makeEngine(github: github, store: store, issueWrites: writer)

        await engine.drainOutbox()

        let row = try await store.outboxItem(id: id)
        XCTAssertEqual(row?.state, .pending, "a transport failure is tried again")
        XCTAssertEqual(row?.attemptCount, 1)
    }

    func testAWordlessCloseSaysNothing() async throws {
        let github = MockGitHub()
        let writer = MockIssueWriter()
        let store = try DatabaseManager.inMemory()
        _ = try await enqueue(.closePullRequest(comment: nil), in: store, number: 182)
        let engine = makeEngine(github: github, store: store, issueWrites: writer)

        await engine.drainOutbox()

        let comments = await writer.comments
        XCTAssertTrue(comments.isEmpty, "nothing was written, so nothing is posted")
        let changes = await writer.stateChanges
        XCTAssertEqual(changes.map(\.state), ["closed"])
    }

    func testAnEngineWithoutTheWriterRefusesToCloseRatherThanRetryForever() async throws {
        let github = MockGitHub()
        let store = try DatabaseManager.inMemory()
        let id = try await enqueue(.closePullRequest(comment: "Superseded."), in: store, number: 182)
        // No `issueWrites`, which is how every caller that predates this builds an engine.
        let engine = makeEngine(github: github, store: store)

        await engine.drainOutbox()

        let row = try await store.outboxItem(id: id)
        XCTAssertEqual(
            row?.state,
            .failed,
            "a port that does not exist will not appear on a retry, so the row is given up on"
        )
    }

    func testAMatchingTimestampLetsEveryIssueWriteThrough() async throws {
        let github = MockGitHub()
        let writer = MockIssueWriter()
        await writer.setState(updatedAt: now)
        let store = try DatabaseManager.inMemory()
        try await enqueueIssue(
            .addIssueComment(body: "Picking this up.", basedOnUpdatedAt: now),
            in: store,
            queuedAfter: 1
        )
        try await enqueueIssue(
            .addIssueLabel(name: "needs-triage", basedOnUpdatedAt: now),
            in: store,
            queuedAfter: 2
        )
        try await enqueueIssue(
            .addIssueAssignee(login: "octocat", basedOnUpdatedAt: now),
            in: store,
            queuedAfter: 3
        )
        try await enqueueIssue(
            .closeIssue(reason: .notPlanned, basedOnUpdatedAt: now),
            in: store,
            queuedAfter: 4
        )
        try await enqueueIssue(.reopenIssue(basedOnUpdatedAt: now), in: store, queuedAfter: 5)
        let engine = makeEngine(github: github, store: store, issueWrites: writer)

        await engine.drainOutbox()

        let comments = await writer.comments
        XCTAssertEqual(
            comments,
            [MockIssueWriter.Comment(repo: repo, number: 128, body: "Picking this up.")]
        )
        let labels = await writer.labels
        XCTAssertEqual(labels, [["needs-triage"]])
        let assignees = await writer.assignees
        XCTAssertEqual(assignees, [["octocat"]])
        let changes = await writer.stateChanges
        XCTAssertEqual(
            changes,
            [
                MockIssueWriter.StateChange(
                    repo: repo,
                    number: 128,
                    state: "closed",
                    stateReason: "not_planned"
                ),
                MockIssueWriter.StateChange(
                    repo: repo,
                    number: 128,
                    state: "open",
                    stateReason: nil
                ),
            ]
        )
        // Every one of the five was probed first, and the row is gone once it landed.
        let probes = await writer.probes
        XCTAssertEqual(probes, Array(repeating: "schnaq/review#128", count: 5))
        let remaining = try await store.allOutboxItems()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testAChangedUpdatedAtParksTheRowAndSendsNothing() async throws {
        let github = MockGitHub()
        let writer = MockIssueWriter()
        // Somebody relabelled the issue between the click and the drain.
        await writer.setState(updatedAt: now.addingTimeInterval(90))
        let store = try DatabaseManager.inMemory()
        try await enqueueIssue(.closeIssue(reason: .completed, basedOnUpdatedAt: now), in: store)
        let engine = makeEngine(github: github, store: store, issueWrites: writer)

        let emitted = await drainCollectingEvents(engine)

        let sent = await writer.sentAnything
        XCTAssertFalse(sent, "nothing may be sent against an issue that moved on")
        let stored = try await store.allOutboxItems()
        XCTAssertEqual(stored.count, 1)
        XCTAssertEqual(stored.first?.state, .conflicted, "the row is parked, not retried")
        XCTAssertEqual(
            stored.first?.lastError?.contains("moved on before the write could run"),
            true
        )
        // No `draftConflict`: there is no review draft to re-apply, so the alert that offers one
        // would be a promise this row cannot keep. The standing conflicted count is the surface.
        XCTAssertFalse(
            emitted.contains { event in
                if case .draftConflict = event { return true }
                return false
            }
        )
        XCTAssertTrue(sentMutations(in: emitted).isEmpty)
    }

    func testAProbeThatCouldNotBeMadeIsABackoffAndNotAConflict() async throws {
        let github = MockGitHub()
        let writer = MockIssueWriter()
        await writer.setState(updatedAt: now)
        await writer.setProbeError(.transport(message: "offline"))
        let store = try DatabaseManager.inMemory()
        try await enqueueIssue(
            .addIssueComment(body: "On it.", basedOnUpdatedAt: now),
            in: store
        )
        let engine = makeEngine(github: github, store: store, issueWrites: writer)

        await engine.drainOutbox()

        let sent = await writer.sentAnything
        XCTAssertFalse(sent)
        let stored = try await store.allOutboxItems()
        // Still queued and backed off — a tunnel says nothing about the issue, so parking on it
        // would leave the user a pile of rows to clear by hand.
        XCTAssertEqual(stored.first?.state, .pending)
        XCTAssertEqual(stored.first?.attemptCount, 1)
        XCTAssertEqual(
            stored.first?.nextAttemptAt.timeIntervalSince1970 ?? 0,
            now.addingTimeInterval(5).timeIntervalSince1970,
            accuracy: 0.001
        )
    }

    func testAnEngineWithNoIssueWriterRefusesTheRowRatherThanSendingItBlind() async throws {
        let github = MockGitHub()
        let store = try DatabaseManager.inMemory()
        try await enqueueIssue(.reopenIssue(basedOnUpdatedAt: now), in: store)
        let engine = makeEngine(github: github, store: store)

        await engine.drainOutbox()

        let stored = try await store.allOutboxItems()
        XCTAssertEqual(stored.first?.state, .failed, "not retryable: the port cannot appear later")
    }

    func testAClosedIssueIsAnnouncedWithGitHubsOwnReasonWord() async throws {
        let github = MockGitHub()
        let writer = MockIssueWriter()
        await writer.setState(updatedAt: now)
        let store = try DatabaseManager.inMemory()
        try await enqueueIssue(.closeIssue(reason: .notPlanned, basedOnUpdatedAt: now), in: store)
        let engine = makeEngine(github: github, store: store, issueWrites: writer)

        let sent = sentMutations(in: await drainCollectingEvents(engine))

        XCTAssertEqual(sent.map(\.kind), [.issueClosed(reason: "not_planned")])
        XCTAssertEqual(sent.first?.prID, "I_1")
        XCTAssertEqual(sent.first?.number, 128)
    }

    func testEveryIssueActionMapsToASentKind() {
        let queuedAt = Date(timeIntervalSince1970: 1_788_162_000)
        XCTAssertEqual(
            SyncEngine.sentKind(for: .addIssueComment(body: "x", basedOnUpdatedAt: queuedAt)),
            .issueCommentAdded
        )
        XCTAssertEqual(
            SyncEngine.sentKind(for: .addIssueLabel(name: "bug", basedOnUpdatedAt: queuedAt)),
            .issueLabelAdded(name: "bug")
        )
        XCTAssertEqual(
            SyncEngine.sentKind(for: .addIssueAssignee(login: "octocat", basedOnUpdatedAt: queuedAt)),
            .issueAssigneeAdded(login: "octocat")
        )
        XCTAssertEqual(
            SyncEngine.sentKind(for: .closeIssue(reason: .completed, basedOnUpdatedAt: queuedAt)),
            .issueClosed(reason: "completed")
        )
        XCTAssertEqual(
            SyncEngine.sentKind(for: .reopenIssue(basedOnUpdatedAt: queuedAt)),
            .issueReopened
        )
    }

    // MARK: - Reading the outcome back off the queue

    /// The mechanism the write-path toasts are worded from: after a drain, the row a caller
    /// enqueued says what became of it, without the drain returning anything.
    func testASentRowReadsBackAsSent() async throws {
        let github = MockGitHub()
        let store = try DatabaseManager.inMemory()
        let id = try await enqueue(.resolveThread(threadID: "PRRT_1"), in: store)
        let engine = makeEngine(github: github, store: store)

        await engine.drainOutbox()

        let row = try await store.outboxItem(id: id)
        XCTAssertNil(row, "a sent row is deleted, which is the only way one leaves the queue")
        XCTAssertEqual(OutboxWriteOutcome(row: row), .sent)
    }

    func testAParkedRowReadsBackAsParkedWithItsReason() async throws {
        let github = MockGitHub()
        await github.setHeadOid("head-2", repo: repo, number: 1)
        let store = try DatabaseManager.inMemory()
        let pending = draft(headOid: "head-1")
        try await store.saveDraft(pending)
        let id = try await enqueue(.submitReview(pending), in: store)
        let engine = makeEngine(github: github, store: store)

        await engine.drainOutbox()

        let row = try await store.outboxItem(id: id)
        XCTAssertEqual(row?.state, .conflicted)
        guard case .parked(let reason) = OutboxWriteOutcome(row: row) else {
            return XCTFail("a review the head moved under is parked, not sent")
        }
        XCTAssertEqual(reason?.contains("head-2"), true)
    }

    func testARefusedRowReadsBackAsFailedWithWhatGitHubSaid() async throws {
        let github = MockGitHub()
        await github.setHeadOid("head-1", repo: repo, number: 1)
        await github.setSubmitError(.validationFailed(message: "line not in diff"))
        let store = try DatabaseManager.inMemory()
        let id = try await enqueue(.submitReview(draft(headOid: "head-1")), in: store)
        let engine = makeEngine(github: github, store: store)

        await engine.drainOutbox()

        let row = try await store.outboxItem(id: id)
        XCTAssertEqual(row?.state, .failed)
        guard case .failed(let reason) = OutboxWriteOutcome(row: row) else {
            return XCTFail("a 4xx is given up on rather than parked")
        }
        XCTAssertEqual(reason?.contains("line not in diff"), true)
        // And beside the English, the typed error the app renders in German (ADR 0022).
        XCTAssertEqual(
            row?.lastErrorCode.flatMap(GitHubError.init(storageCode:)),
            .validationFailed(message: "line not in diff")
        )
    }

    func testAnOutboxFailureEventCarriesTheTypedErrorBesideItsEnglishSentence() async throws {
        let github = MockGitHub()
        await github.setHeadOid("head-1", repo: repo, number: 1)
        await github.setSubmitError(.server(status: 502, message: "bad gateway"))
        let store = try DatabaseManager.inMemory()
        _ = try await enqueue(.submitReview(draft(headOid: "head-1")), in: store)
        let engine = makeEngine(github: github, store: store)

        let emitted = await drainCollectingEvents(engine)

        let failure = try XCTUnwrap(
            emitted.lazy.compactMap { event -> SyncFailure? in
                if case .syncFailed(let failure) = event { return failure }
                return nil
            }.first
        )
        XCTAssertEqual(failure.stage, .outbox)
        XCTAssertEqual(failure.message, "GitHub returned 502: bad gateway")
        XCTAssertEqual(failure.error, .server(status: 502, message: "bad gateway"))
        XCTAssertEqual(failure.context, SyncFailure.Context.none)
    }

    func testARetryableFailureReadsBackAsStillQueued() async throws {
        // The outcome that is not news: the row is on disk, the engine will try again, and the
        // toast may still promise what the outbox promises (ADR 0006).
        let github = MockGitHub()
        await github.setHeadOid("head-1", repo: repo, number: 1)
        await github.setSubmitError(.server(status: 502, message: "bad gateway"))
        let store = try DatabaseManager.inMemory()
        let id = try await enqueue(.submitReview(draft(headOid: "head-1")), in: store)
        let engine = makeEngine(github: github, store: store)

        await engine.drainOutbox()

        let row = try await store.outboxItem(id: id)
        XCTAssertEqual(row?.state, .pending)
        XCTAssertEqual(OutboxWriteOutcome(row: row), .queued)
    }

    // MARK: - Backoff after a lost connection

    func testOnlyTransportFailuresAreMadeDueAtOnce() async throws {
        let github = MockGitHub()
        let store = try DatabaseManager.inMemory()
        for (thread, error) in [
            ("offline", GitHubError.transport(message: "gone")),
            ("limited", .rateLimited(retryAfter: nil, resetAt: nil)),
        ] {
            let id = try await enqueue(.resolveThread(threadID: thread), in: store)
            for _ in 0..<3 {
                try await store.markOutboxItemFailed(
                    id: id, error: "x", errorCode: error.storageCode, now: now
                )
            }
        }
        let engine = makeEngine(github: github, store: store)

        await engine.drainOutbox()
        let early = await github.resolvedThreads
        XCTAssertEqual(early, [])

        await engine.makeTransportFailuresDue()
        let attempts = try await store.allOutboxItems().map(\.attemptCount).sorted()
        XCTAssertEqual(attempts, [1, 3], "tries without a connection use up no limit")
        await engine.drainOutbox()
        let resolved = await github.resolvedThreads
        XCTAssertEqual(resolved, ["offline"])
    }

    // MARK: - A draft written on while its review waits

    func testSendingAReviewKeepsTheCommentsAddedSinceItWasQueued() async throws {
        let github = MockGitHub()
        let store = try DatabaseManager.inMemory()
        var review = draft(headOid: "head-1")
        review.comments = [DraftComment(path: "A.swift", line: 1, side: .right, body: "Queued")]
        try await store.saveDraft(review)
        _ = try await enqueue(.submitReview(review), in: store)
        let later = DraftComment(path: "A.swift", line: 2, side: .right, body: "Later")
        try await store.upsertDraftComment(later, prID: "PR_1", headRefOid: "head-1")

        await github.setHeadOid("head-1", repo: repo, number: 1)
        await makeEngine(github: github, store: store).drainOutbox()

        let sent = await github.submittedDrafts
        XCTAssertEqual(sent.first?.comments.map(\.body), ["Queued"])
        let left = try await store.fetchDraft(prID: "PR_1")
        XCTAssertEqual(left?.comments.map(\.body), ["Later"])
        XCTAssertNil(left?.verdict)
        XCTAssertEqual(left?.summaryBody, "", "the summary went out with the review")
    }

    func testALostConnectionEndsTheDrainWithoutCountingAnAttemptForTheRest() async throws {
        let github = MockGitHub()
        await github.setHeadOid("head-1", repo: repo, number: 1)
        await github.setSubmitError(.transport(message: "gone"))
        let store = try DatabaseManager.inMemory()
        let first = try await enqueue(.submitReview(draft(headOid: "head-1")), in: store)
        let second = try await enqueue(
            .submitReview(draft(headOid: "head-1")), in: store, queuedAfter: 1
        )
        let third = try await enqueue(.resolveThread(threadID: "PRRT_1"), in: store, queuedAfter: 2)

        await makeEngine(github: github, store: store).drainOutbox()

        for id in [first, second] {
            let failed = try await store.outboxItem(id: id)
            XCTAssertEqual(failed?.attemptCount, 1, "one timeout is that write's, two are the connection's")
        }
        let untouched = try await store.outboxItem(id: third)
        XCTAssertEqual(untouched?.state, .pending)
        XCTAssertEqual(untouched?.attemptCount, 0)
    }

    func testAViewedTickWaitsForTheFilesOfTheNewHead() async throws {
        let github = MockGitHub()
        let store = try DatabaseManager.inMemory()
        var detail = PullRequestDetail(
            summary: SyncFixtures.summary(id: "PR_1", number: 1, headRefOid: "head-1"),
            files: [ChangedFile(path: "Sources/A.swift", status: .modified, blobSha: "blob")]
        )
        try await store.savePullRequestDetail(detail)
        try await store.setFileViewed(
            prID: "PR_1", path: "Sources/A.swift", headRefOid: "head-1", blobSha: "blob", isViewed: true
        )
        detail.summary.headRefOid = "head-2"
        try await store.savePullRequestSummaries([detail.summary])
        let id = try await enqueue(.setFileViewed(path: "Sources/A.swift", viewed: true), in: store)

        await makeEngine(github: github, store: store).drainOutbox()
        let waiting = try await store.outboxItem(id: id)
        XCTAssertEqual(waiting?.state, .pending, "kept until the files say whether the push changed it")
    }
}
