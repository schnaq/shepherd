import Foundation
import GitHubKit
import ShepherdCore
import ShepherdPersistence

/// The slice of ``GitHubKit/GitHubClient`` the sync engine uses.
///
/// Declaring it here — rather than depending on the concrete actor — is what lets the engine's
/// tests run against a scripted double with no network and no fixtures of their own.
public protocol PullRequestFetching: Sendable {
    /// Runs the inbox sweep.
    func searchOpenPullRequests(queries: [InboxQuery]) async throws -> [PullRequestSummary]
    /// Fetches one pull request in full.
    func pullRequestDetail(repo: RepoRef, number: Int) async throws -> PullRequestDetail
    /// Reads the current head commit of a pull request.
    func headRefOid(repo: RepoRef, number: Int) async throws -> String
    /// Polls the notifications endpoint.
    func notifications(
        since: Date?,
        lastModified: String?,
        participating: Bool
    ) async throws -> NotificationsPage
    /// Submits or parks a review.
    func submitReview(
        _ draft: ReviewDraft,
        repo: RepoRef,
        number: Int
    ) async throws -> SubmittedReview
    /// Replies to a review comment.
    func replyToComment(repo: RepoRef, number: Int, commentID: Int, body: String) async throws
    /// Posts one inline comment on its own, outside a review.
    func addReviewComment(
        _ comment: DraftComment,
        commitOid: String,
        repo: RepoRef,
        number: Int
    ) async throws
    /// Resolves a review thread.
    func resolveThread(id: String) async throws
    /// Unresolves a review thread.
    func unresolveThread(id: String) async throws
    /// Replaces the text of one of the viewer's own posts (ADR 0043).
    func editConversationText(
        _ target: ConversationTarget,
        body: String,
        repo: RepoRef,
        number: Int
    ) async throws
    /// Deletes one of the viewer's own comments (ADR 0043).
    func deleteConversationComment(_ target: ConversationTarget, repo: RepoRef) async throws
    /// Adds the viewer's reaction to a post, or takes it back (ADR 0043).
    func setReaction(subjectID: String, content: ReactionContent, adding: Bool) async throws
    /// Whether the viewer's reaction is on a post right now (ADR 0043).
    ///
    /// Asked only when a removal was refused, and only to tell apart the two things GitHub
    /// refuses one with the same `FORBIDDEN` for: a reaction that is not there, and a real
    /// permission refusal. The first is what the retry of a removal whose answer was lost finds,
    /// and failing it would tell the user a reaction they took back is still there.
    func viewerHasReacted(subjectID: String, content: ReactionContent) async throws -> Bool
    /// Ticks or unticks a file's *Viewed* checkbox for the viewer (ADR 0028, 2026-11-19
    /// amendment).
    func setFileViewed(pullRequestID: String, path: String, viewed: Bool) async throws
    /// Merges a pull request.
    func mergePullRequest(
        repo: RepoRef,
        number: Int,
        method: MergeMethod,
        expectedHeadOid: String?,
        commitTitle: String?
    ) async throws -> String?
    /// Whether a pull request has already been merged.
    ///
    /// Asked only when a merge was refused, and only to tell the two things GitHub answers a
    /// merge with `405` apart: a pull request that cannot be merged, and one that is merged
    /// already. The second is what a merge row re-sent after a crash finds, and reporting it as
    /// a failure would tell the user a merge that landed did not.
    func isPullRequestMerged(repo: RepoRef, number: Int) async throws -> Bool
    /// Takes a pull request out of draft state.
    func markReadyForReview(pullRequestID: String) async throws
    /// Brings a pull request's head branch up to date with its base, pinned to a head (ADR 0041).
    ///
    /// Here rather than on a port of its own, unlike ``BranchDeleting``: that port is optional
    /// because a merge whose tidying-up cannot run is still a merge, so an engine without it
    /// loses nothing that was asked for. An update-branch row *is* the write, like a merge or
    /// ``markReadyForReview(pullRequestID:)`` beside it, and an optional port would need a
    /// "cannot send this" branch for a row the engine was always meant to send. The cost is one
    /// more method on the one test double.
    func updatePullRequestBranch(
        repo: RepoRef,
        number: Int,
        expectedHeadOid: String?
    ) async throws
    /// Asks GitHub to merge a stacked pull request in the background (ADR 0042).
    ///
    /// On this port rather than an optional one for ``updatePullRequestBranch(repo:number:expectedHeadOid:)``'s
    /// reason: for a stacked pull request this *is* the merge, not a tidying-up after it.
    func mergePullRequestAsync(
        repo: RepoRef,
        number: Int,
        method: MergeMethod,
        expectedHeadOid: String?
    ) async throws -> AsyncMergeResult
    /// How far an asynchronous merge has got (ADR 0042).
    func asyncMergeStatus(repo: RepoRef, number: Int, uuid: String) async throws -> AsyncMergeResult
    /// Whether GitHub reports the pull request as part of a stack right now (ADR 0042).
    ///
    /// Asked only after a synchronous merge was refused for a pull request the stored summary
    /// shows in no stack: a stack made since the last sweep is refused by that endpoint, and one
    /// read tells such a refusal apart from a real one.
    func pullRequestIsStacked(repo: RepoRef, number: Int) async throws -> Bool
}

/// Whether a pull request, by node id, is part of a GitHub stack (ADR 0042).
///
/// The seam between the drain and wherever stack membership is stored. The drain asks it for
/// every merge row, just before sending, and merges a stacked pull request through
/// ``PullRequestFetching/mergePullRequestAsync(repo:number:method:expectedHeadOid:)``.
///
/// A closure rather than a requirement on ``SyncStoring``, and on purpose: membership is stored
/// with the sweep's summaries (`PullRequestSummary.stack`, migration v10), which is a separate
/// piece of work from the drain's, and this keeps the two apart — the engine needs to know one
/// bit, not the storage's shape. The app wires it to the stored summary (a stored `stack` means
/// stacked); an engine built without one treats every pull request as unstacked, which is
/// exactly how merging worked before stacks. It throws so that a lookup that fails is a retry,
/// never a guess about which endpoint to use.
public typealias StackMembershipLookup = @Sendable (_ prID: String) async throws -> Bool

/// `GitHubClient` already has exactly this shape; the conformance is the contract check.
extension GitHubClient: PullRequestFetching {}

/// The slice of ``ShepherdPersistence/DatabaseManager`` the sync engine uses.
public protocol SyncStoring: Sendable {
    /// Stores the result of one sweep.
    func savePullRequestSummaries(
        _ summaries: [PullRequestSummary],
        pruneMissing: Bool
    ) async throws
    /// Reads the cached inbox — the "before" side of delta detection.
    func fetchInbox(filter: InboxFilter) async throws -> [PullRequestSummary]
    /// Reads the ids of every cached pull request — the "after the prune" side.
    func pullRequestIDs() async throws -> Set<String>
    /// Reads the ids of the cached pull requests whose stored files are not their head commit's.
    func pullRequestIDsWithOutdatedDetail() async throws -> Set<String>
    /// Stores a detail fetch.
    func savePullRequestDetail(_ detail: PullRequestDetail) async throws
    /// Reads a review draft.
    func fetchDraft(prID: String) async throws -> ReviewDraft?
    /// Takes a submitted review out of its draft, keeping what was written since it was queued.
    func deleteSentDraft(_ sent: ReviewDraft) async throws
    /// Makes waiting rows due at once, chosen by their stored error code.
    func makeOutboxItemsDue(where isDue: @escaping @Sendable (String) -> Bool) async throws
    /// Claims the outbox rows that are due, moving them out of `pending` in the same
    /// transaction so two overlapping drains cannot send the same mutation twice.
    func claimReadyOutboxItems(now: Date, limit: Int) async throws -> [OutboxItem]
    /// Hands back rows that were claimed but never attempted.
    func releaseOutboxItems(ids: [UUID]) async throws
    /// Hands every claimed row back to the queue with its attempt count kept — the rows a
    /// cancelled drain could not settle (ADR 0044).
    func resetInFlightOutboxItems() async throws
    /// Removes a sent outbox row.
    func markOutboxItemSucceeded(id: UUID) async throws
    /// Records a failed attempt and schedules a retry.
    ///
    /// `error` is the English sentence for logs; `errorCode` is the typed error's
    /// ``GitHubKit/GitHubError/storageCode``, when it was one, so the app can render it in the
    /// user's language (ADR 0022, 2026-09-22 amendment).
    func markOutboxItemFailed(
        id: UUID,
        error: String,
        errorCode: String?,
        now: Date,
        retriable: Bool
    ) async throws
    /// Parks an outbox row that conflicts with the server state.
    func markOutboxItemConflicted(id: UUID, reason: String) async throws
    /// Reads every outbox row of one pull request, oldest first — what an edit or a delete of a
    /// post is checked against before it is sent (ADR 0043, C).
    func outboxItems(prID: String) async throws -> [OutboxItem]
    /// Removes an outbox row only while it is waiting; a claimed, failed or parked one stays.
    func cancelPendingOutboxItem(id: UUID) async throws
    /// The reviewer's *Viewed* decision for one file while it applies, or `nil` when there is
    /// none — what a viewed row sends, read when it is sent (ADR 0028, 2026-11-19 amendment).
    func viewedDecision(prID: String, path: String) async throws -> Bool?
    /// Reads a scalar sync-state value.
    func syncState(forKey key: String) async throws -> String?
    /// Writes a scalar sync-state value.
    func setSyncState(_ value: String?, forKey key: String) async throws
}

/// `DatabaseManager` already has exactly this shape; the conformance is the contract check.
extension DatabaseManager: SyncStoring {}

/// The slice of ``ShepherdPersistence/DatabaseManager`` that keeps the interdiff's baseline.
///
/// A port of its own rather than two more requirements on ``SyncStoring``, for two reasons: the
/// drain's snapshot hook is the *only* thing in the engine that writes it, so a test can hand
/// the engine a counting double while the store stays the real database; and an engine built
/// without one — which is every existing test — behaves exactly as it did before (ADR 0028).
public protocol ReviewSnapshotWriting: Sendable {
    /// Whether a baseline for one reviewed head is already stored.
    func hasReviewSnapshot(prID: String, reviewedHeadOid: String) async throws -> Bool
    /// Stores the pull request's current diff as the head that was reviewed.
    func captureReviewSnapshot(
        prID: String,
        reviewedHeadOid: String,
        reviewedAt: Date
    ) async throws -> Bool
}

/// `DatabaseManager` already has exactly this shape; the conformance is the contract check.
extension DatabaseManager: ReviewSnapshotWriting {}

/// The slice of ``ShepherdPersistence/DatabaseManager`` that keeps the track record (ADR 0027).
///
/// A port of its own for ``ReviewSnapshotWriting``'s two reasons: the sweep's capture is the
/// *only* thing in the engine that writes it, so a test can hand the engine a counting double
/// while the store stays the real database; and an engine built without one — which is every
/// existing test — behaves exactly as it did before.
public protocol OutcomeRecording: Sendable {
    /// Whether one pull request already has a stored outcome.
    func hasPullRequestOutcome(prID: String) async throws -> Bool
    /// Writes outcomes, replacing any row for the same pull request.
    func savePullRequestOutcomes(_ closed: [ClosedPullRequest]) async throws -> Int
    /// The stored merged pull requests a revert could be pointing at.
    func mergedClosedPullRequests(repo: RepoRef, since: Date) async throws -> [ClosedPullRequest]
    /// Records that some stored pull requests were reverted.
    func applyRevertLinks(_ links: [String: String]) async throws -> Int
}

/// `DatabaseManager` already has exactly this shape; the conformance is the contract check.
extension DatabaseManager: OutcomeRecording {}

/// The slice of ``GitHubKit/GitHubClient`` the track record reads through (ADR 0027).
///
/// Separate from ``PullRequestFetching`` rather than two more requirements on it, and
/// deliberately so: the inbox port is what the engine's loops need to *run*, and every double in
/// every test implements all of it. Two reads that only one optional feature makes belong behind
/// a protocol only that feature's tests have to satisfy.
public protocol ClosedPullRequestReading: Sendable {
    /// Reads the final state of one pull request by number.
    func closedPullRequest(repo: RepoRef, number: Int) async throws -> ClosedPullRequest?
    /// Reads one page of a repository's closed pull requests.
    func searchClosedPullRequests(
        repo: RepoRef,
        since: Date,
        cursor: String?,
        pageSize: Int
    ) async throws -> ClosedPullRequestPage
}

/// `GitHubClient` already has exactly this shape; the conformance is the contract check.
extension GitHubClient: ClosedPullRequestReading {}

/// The two ports the track record needs, handed to the engine as one value.
///
/// One initialiser parameter instead of two, because neither half is any use without the other:
/// an engine that could read a closed pull request but not store it would spend a request per
/// disappearance and throw the answer away.
public struct OutcomeCapture: Sendable {
    /// Where a closed pull request is read from.
    public let reader: any ClosedPullRequestReading
    /// Where the outcome is written.
    public let store: any OutcomeRecording

    /// Creates the pair.
    /// - Parameters:
    ///   - reader: The GitHub side.
    ///   - store: The database side.
    public init(reader: any ClosedPullRequestReading, store: any OutcomeRecording) {
        self.reader = reader
        self.store = store
    }
}

/// The slice of ``GitHubKit/GitHubClient`` the issues sweep reads through (ADR 0032).
///
/// A port of its own rather than one more requirement on ``PullRequestFetching``, for
/// ``ClosedPullRequestReading``'s reason: the inbox port is what the engine's loops need in order
/// to *run*, and every double in every test implements all of it. One read that only the issues
/// section makes belongs behind a protocol only that section's tests have to satisfy.
public protocol IssueFetching: Sendable {
    /// Runs the issues sweep.
    func searchOpenIssues(queries: [IssueQuery]) async throws -> [IssueRowSummary]
    /// Reads one issue as an inbox row, by repository and number.
    ///
    /// The outcome read of the issues sweep (ADR 0032's 2026-09-03 amendment), and the reason it
    /// is a second requirement on *this* port rather than a port of its own: it is the same
    /// document the sweep pages, mapped by the same mapper into the same row, and the same
    /// `GitHubClient` answers both. ``ClosedPullRequestReading``'s split exists because the track
    /// record reads a *different* shape (`ClosedPullRequest`) than the sweep; there is no such
    /// difference here, and a fourth issue port would be one more thing every sweep double has to
    /// satisfy for nothing.
    ///
    /// It is asked exactly once per issue that left the search — see
    /// ``SyncEngine/runIssueSweep()`` — and the answer decides whether the row is updated in
    /// place or pruned.
    /// - Parameters:
    ///   - repo: The repository.
    ///   - number: The issue number.
    /// - Returns: The row, or `nil` when the repository has no issue with that number.
    func issueRow(repo: RepoRef, number: Int) async throws -> IssueRowSummary?
}

/// `GitHubClient` already has exactly this shape; the conformance is the contract check.
extension GitHubClient: IssueFetching {}

/// The slice of ``GitHubKit/GitHubClient`` the outbox drain executes issue writes through
/// (ADR 0032's Sprint 4a amendment).
///
/// A third port rather than more requirements on ``IssueFetching``, and the split is the one
/// ``ClosedPullRequestReading`` makes: ``IssueFetching`` is what the *sweep* needs, and every
/// double in every sweep test implements all of it. The drain is a different moment with a
/// different failure mode, and a test that queues an issue write needs no sweep at all — so the
/// writes and the precondition they are gated on live behind a protocol only those tests have to
/// satisfy.
///
/// ``issueState(repo:number:)`` is first in the list because it is first in the drain: no method
/// below it is called until it has answered.
public protocol IssueWriting: Sendable {
    /// Reads the issue's current `updatedAt` — the precondition every write below is gated on.
    func issueState(repo: RepoRef, number: Int) async throws -> IssueState
    /// Posts a comment on the issue.
    func addIssueComment(repo: RepoRef, number: Int, body: String) async throws
    /// Adds labels without touching the ones already there.
    func addIssueLabels(repo: RepoRef, number: Int, labels: [String]) async throws
    /// Adds assignees without removing the ones already there.
    func addIssueAssignees(repo: RepoRef, number: Int, logins: [String]) async throws
    /// Opens or closes the issue, sending `state` and `state_reason` and nothing else.
    func setIssueState(
        repo: RepoRef,
        number: Int,
        state: String,
        stateReason: String?
    ) async throws
}

/// `GitHubClient` already has exactly this shape; the conformance is the contract check.
extension GitHubClient: IssueWriting {}

/// The slice of ``ShepherdPersistence/DatabaseManager`` the issues sweep writes through
/// (ADR 0032).
public protocol IssueSyncStoring: Sendable {
    /// Stores the result of one issues sweep.
    func saveIssueSummaries(_ summaries: [IssueRowSummary], pruneMissing: Bool) async throws
    /// Reads the cached issues — the "before" side of delta detection.
    func fetchIssues(filter: IssueFilter) async throws -> [IssueRowSummary]
    /// Reads the ids of every cached issue — the "after the prune" side.
    func issueIDs() async throws -> Set<String>
}

/// `DatabaseManager` already has exactly this shape; the conformance is the contract check.
extension DatabaseManager: IssueSyncStoring {}

/// The two ports the issues sweep needs, handed to the engine as one value.
///
/// One initialiser parameter instead of two, for ``OutcomeCapture``'s reason: neither half is any
/// use without the other, and an engine that could search issues but not store them would spend
/// three search calls a cycle and throw the answers away. It is also what makes the second sweep
/// *optional* — an engine built without it behaves exactly as it did before: no extra request, no
/// extra query, no new table touched.
public struct IssueCapture: Sendable {
    /// Where the issues are read from.
    public let fetcher: any IssueFetching
    /// Where the rows are written.
    public let store: any IssueSyncStoring
    /// The facet queries the issues sweep runs.
    ///
    /// Carried here rather than in ``SyncConfiguration``, because it is meaningless without the
    /// pair: a configuration field for a sweep the engine may not be running is a setting that
    /// can be wrong without anything reading it.
    public let queries: [IssueQuery]

    /// Creates the pair.
    /// - Parameters:
    ///   - fetcher: The GitHub side.
    ///   - store: The database side.
    ///   - queries: The facet queries. Defaults to ``GitHubKit/IssueQuery/defaultSweep``.
    public init(
        fetcher: any IssueFetching,
        store: any IssueSyncStoring,
        queries: [IssueQuery] = IssueQuery.defaultSweep
    ) {
        self.fetcher = fetcher
        self.store = store
        self.queries = queries
    }
}

/// The slice of ``GitHubKit/GitHubClient`` the drain deletes a merged head branch through
/// (ADR 0005's 2026-09-05 amendment).
///
/// A port of its own rather than two more requirements on ``PullRequestFetching``, for
/// ``IssueWriting``'s reason: the inbox port is what the engine's loops need in order to *run*,
/// and every double in every sweep test implements all of it. These two calls are made by one
/// branch of one outbox action, only when the user ticked a box, and a test that queues a merge
/// needs no sweep at all.
///
/// ``headBranchContext(repo:number:)`` is first in the list because it is first in the drain: the
/// deletion below it is not attempted until it has answered, and an engine built without this
/// port deletes nothing.
public protocol BranchDeleting: Sendable {
    /// Reads the head branch, its repository and the base repository's default branch.
    func headBranchContext(repo: RepoRef, number: Int) async throws -> HeadBranchContext
    /// Deletes a branch by name.
    func deleteBranch(repo: RepoRef, name: String) async throws
}

/// `GitHubClient` already has exactly this shape; the conformance is the contract check.
extension GitHubClient: BranchDeleting {}
