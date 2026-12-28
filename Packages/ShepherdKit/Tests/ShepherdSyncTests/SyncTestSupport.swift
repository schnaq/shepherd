import Foundation
import GitHubKit
import ShepherdCore
import ShepherdPersistence
@testable import ShepherdSync

/// A scripted stand-in for ``GitHubKit/GitHubClient``.
///
/// Records what the engine asked for so the delta logic can be asserted on directly: the
/// point of the sweep is that it *does not* fetch details for pull requests that did not
/// change.
actor MockGitHub: PullRequestFetching, BranchDeleting {
    /// One reaction the drain asked GitHub to add or take back (ADR 0043).
    struct ReactionCall: Equatable {
        var subjectID: String
        var content: ReactionContent
        var adding: Bool
    }

    /// One entry per sweep, consumed in order. The last entry repeats.
    var searchResults: [[PullRequestSummary]] = []
    /// Details keyed by `owner/name#number`; missing keys are synthesised from the summary.
    var details: [String: PullRequestDetail] = [:]
    /// Head SHAs keyed by `owner/name#number`.
    var headOids: [String: String] = [:]
    /// One entry per notifications poll. The last entry repeats.
    var notificationPages: [NotificationsPage] = []

    var searchError: GitHubError?
    /// What every notifications poll throws, when a test wants the endpoint refused.
    var notificationsError: GitHubError?
    var detailError: GitHubError?
    var submitError: GitHubError?
    var mergeError: GitHubError?
    /// What every update-branch call throws, when a test wants GitHub to refuse it (ADR 0041).
    var updateBranchError: GitHubError?
    /// What every reaction call throws, when a test wants GitHub to refuse it (ADR 0043).
    var reactionError: GitHubError?
    /// What the "is the viewer's reaction still there?" read answers. Unscripted it is still
    /// there, so a refusal stands — the conservative answer, which the merged probe's `false` is
    /// for a merge.
    var viewerStillReacted = true
    /// What that read throws, when a test wants it to fail.
    var reactionProbeError: GitHubError?
    /// What every viewed-checkbox call throws, when a test wants GitHub to refuse it.
    var fileViewedError: GitHubError?
    /// `prID path viewed` for every viewed-checkbox call that got through, in order.
    private(set) var fileViewedCalls: [String] = []
    /// What the already-merged probe answers, keyed by number. A missing key answers `false` —
    /// "GitHub has not merged this", which is what every test that never scripts it means.
    var mergedPullRequests: [Int: Bool] = [:]
    /// What each pull request answers the branch-deletion probe with, keyed by `owner/name#n`.
    var branchContexts: [String: HeadBranchContext] = [:]
    var branchContextError: GitHubError?
    var deleteBranchError: GitHubError?
    /// What the asynchronous merge's `PUT` answers (ADR 0042). Unscripted, GitHub merges at once.
    var asyncMergeAnswer = AsyncMergeResult(status: .merged)
    /// What the asynchronous merge's `PUT` throws, when a test wants GitHub to refuse it.
    var asyncMergeError: GitHubError?
    /// What successive status polls answer; the last one repeats once the queue is drained.
    var asyncMergeStatuses: [AsyncMergeResult] = []
    /// What every status poll throws, when a test wants the poll to fail.
    var asyncMergeStatusError: GitHubError?
    /// Every asynchronous merge that got through, with its method and pin.
    private(set) var asyncMerges: [(number: Int, method: MergeMethod, sha: String?)] = []
    /// The uuid of every status poll, in order.
    private(set) var asyncMergePolls: [String] = []
    /// What the "is it stacked now?" read answers, keyed by number (ADR 0042). A missing key
    /// answers `false`.
    var stackedOnGitHub: [Int: Bool] = [:]
    /// The number of every "is it stacked now?" read, in order.
    private(set) var stackProbes: [Int] = []

    private(set) var searchCallCount = 0
    private(set) var detailRequests: [String] = []
    private(set) var submittedDrafts: [ReviewDraft] = []
    private(set) var resolvedThreads: [String] = []
    private(set) var unresolvedThreads: [String] = []
    /// Every reaction the engine sent, in the order it sent them.
    private(set) var reactions: [ReactionCall] = []
    /// `subjectID CONTENT` for every "is the viewer's reaction still there?" read, in order. The
    /// claim worth asserting is that it is made *only* when a removal came back refused.
    private(set) var reactionProbes: [String] = []
    /// Every edit the engine sent, in order.
    private(set) var edits: [(target: ConversationTarget, body: String, number: Int)] = []
    /// Every comment deletion the engine asked for, in order.
    private(set) var deletions: [ConversationTarget] = []
    private var editError: GitHubError?
    private var deleteError: GitHubError?
    private(set) var replies: [(commentID: Int, body: String)] = []
    private(set) var reviewComments: [(comment: DraftComment, commitOid: String)] = []
    private(set) var merges: [(number: Int, method: MergeMethod, sha: String?)] = []
    /// Every update-branch call that got through, with the head it was pinned to.
    private(set) var branchUpdates: [(number: Int, sha: String?)] = []
    private(set) var branchContextRequests: [String] = []
    /// `owner/name#number` for every already-merged probe, in order. The claim worth asserting is
    /// that it is made *only* when a merge came back refused.
    private(set) var mergedProbes: [String] = []
    private(set) var deletedBranches: [(repo: RepoRef, name: String)] = []
    /// Merges and branch deletions in the order they were asked for, and — when a test wires up
    /// ``MarkRecordingStore`` — the moment the sent row left the queue.
    ///
    /// A single list rather than two, because the order is the assertion twice over: a branch may
    /// only be deleted *after* the merge that made it a leftover, and only after the row has been
    /// marked succeeded (ADR 0005's 2026-09-05 amendment, ADR 0006).
    private(set) var writeLog: [String] = []
    private(set) var readyForReview: [String] = []
    private(set) var headOidRequests: [String] = []
    private(set) var notificationCallCount = 0

    private var lastSummaries: [PullRequestSummary] = []

    /// A latch the scripted calls can be parked on, so a test can hold one call suspended and
    /// drive a second one into the engine while the first is still in flight.
    private var gateIsClosed = false
    private var gateWaiters: [CheckedContinuation<Void, Never>] = []

    init() {}

    // MARK: - Gate

    /// Makes the next gated call suspend until ``openGate()``.
    func closeGate() {
        gateIsClosed = true
    }

    /// Releases everything parked on the gate and lets later calls through.
    func openGate() {
        gateIsClosed = false
        let waiters = gateWaiters
        gateWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    /// How many calls are currently parked. Tests poll this instead of sleeping.
    var gateWaiterCount: Int { gateWaiters.count }

    private func passGate() async {
        guard gateIsClosed else { return }
        await withCheckedContinuation { continuation in
            gateWaiters.append(continuation)
        }
    }

    // MARK: - Scripting

    func setSearchResults(_ results: [[PullRequestSummary]]) {
        searchResults = results
    }

    func setHeadOid(_ oid: String, repo: RepoRef, number: Int) {
        headOids["\(repo.fullName)#\(number)"] = oid
    }

    /// Scripts the detail one pull request comes back with, instead of the synthesised one.
    func setDetail(_ detail: PullRequestDetail, repo: RepoRef, number: Int) {
        details["\(repo.fullName)#\(number)"] = detail
    }

    func setNotificationPages(_ pages: [NotificationsPage]) {
        notificationPages = pages
    }

    func setSearchError(_ error: GitHubError?) {
        searchError = error
    }

    func setNotificationsError(_ error: GitHubError?) {
        notificationsError = error
    }

    func setSubmitError(_ error: GitHubError?) {
        submitError = error
    }

    func setMergeError(_ error: GitHubError?) {
        mergeError = error
    }

    func setUpdateBranchError(_ error: GitHubError?) {
        updateBranchError = error
    }

    func setEditError(_ error: GitHubError?) {
        editError = error
    }

    func setDeleteError(_ error: GitHubError?) {
        deleteError = error
    }

    func setReactionError(_ error: GitHubError?) {
        reactionError = error
    }

    /// Scripts what the "is the viewer's reaction still there?" read answers, or throws.
    func scriptReactionProbe(stillReacted: Bool, error: GitHubError? = nil) {
        viewerStillReacted = stillReacted
        reactionProbeError = error
    }

    /// Scripts what the already-merged probe answers for one pull request.
    func setIsMerged(_ isMerged: Bool, number: Int) {
        mergedPullRequests[number] = isMerged
    }

    /// Notes something that happened somewhere else — the store's mark, in the ordering test — so
    /// that one array carries the whole sequence.
    func record(_ entry: String) {
        writeLog.append(entry)
    }

    func setBranchContext(_ context: HeadBranchContext, repo: RepoRef, number: Int) {
        branchContexts["\(repo.fullName)#\(number)"] = context
    }

    func setBranchContextError(_ error: GitHubError?) {
        branchContextError = error
    }

    func setDeleteBranchError(_ error: GitHubError?) {
        deleteBranchError = error
    }

    func setDetailError(_ error: GitHubError?) {
        detailError = error
    }

    /// The raw search expressions of every sweep, in order.
    private(set) var requestedPullRequestQueries: [[String]] = []

    // MARK: - PullRequestFetching

    func searchOpenPullRequests(queries: [InboxQuery]) async throws -> [PullRequestSummary] {
        searchCallCount += 1
        requestedPullRequestQueries.append(queries.map(\.rawQuery))
        await passGate()
        if let searchError { throw searchError }
        if searchResults.isEmpty { return lastSummaries }
        let result = searchResults.count > 1 ? searchResults.removeFirst() : searchResults[0]
        lastSummaries = result
        return result
    }

    func pullRequestDetail(repo: RepoRef, number: Int) async throws -> PullRequestDetail {
        let key = "\(repo.fullName)#\(number)"
        detailRequests.append(key)
        if let detailError { throw detailError }
        if let detail = details[key] { return detail }
        guard let summary = lastSummaries.first(where: {
            $0.repo == repo && $0.number == number
        }) else {
            throw GitHubError.notFound(resource: key)
        }
        return PullRequestDetail(summary: summary, bodyMarkdown: "synthesised")
    }

    func headRefOid(repo: RepoRef, number: Int) async throws -> String {
        let key = "\(repo.fullName)#\(number)"
        headOidRequests.append(key)
        return headOids[key] ?? "unknown-head"
    }

    func notifications(
        since: Date?,
        lastModified: String?,
        participating: Bool
    ) async throws -> NotificationsPage {
        notificationCallCount += 1
        if let notificationsError { throw notificationsError }
        if notificationPages.isEmpty { return NotificationsPage(items: []) }
        if notificationPages.count > 1 { return notificationPages.removeFirst() }
        return notificationPages[0]
    }

    func submitReview(
        _ draft: ReviewDraft,
        repo: RepoRef,
        number: Int
    ) async throws -> SubmittedReview {
        await passGate()
        if let submitError { throw submitError }
        submittedDrafts.append(draft)
        return SubmittedReview(id: 1, nodeId: "PRR_1", state: "APPROVED", commitID: nil)
    }

    func replyToComment(repo: RepoRef, number: Int, commentID: Int, body: String) async throws {
        replies.append((commentID: commentID, body: body))
    }

    func addReviewComment(
        _ comment: DraftComment,
        commitOid: String,
        repo: RepoRef,
        number: Int
    ) async throws {
        reviewComments.append((comment: comment, commitOid: commitOid))
    }

    func resolveThread(id: String) async throws {
        resolvedThreads.append(id)
    }

    func unresolveThread(id: String) async throws {
        unresolvedThreads.append(id)
    }

    func editConversationText(
        _ target: ConversationTarget,
        body: String,
        repo: RepoRef,
        number: Int
    ) async throws {
        if let editError { throw editError }
        edits.append((target, body, number))
    }

    func deleteConversationComment(_ target: ConversationTarget, repo: RepoRef) async throws {
        deletions.append(target)
        if let deleteError { throw deleteError }
    }

    func setReaction(subjectID: String, content: ReactionContent, adding: Bool) async throws {
        if let reactionError { throw reactionError }
        reactions.append(ReactionCall(subjectID: subjectID, content: content, adding: adding))
    }

    func setFileViewedError(_ error: GitHubError?) {
        fileViewedError = error
    }

    func setFileViewed(pullRequestID: String, path: String, viewed: Bool) async throws {
        if let fileViewedError { throw fileViewedError }
        fileViewedCalls.append("\(pullRequestID) \(path) \(viewed)")
    }

    func viewerHasReacted(subjectID: String, content: ReactionContent) async throws -> Bool {
        reactionProbes.append("\(subjectID) \(content.rawValue)")
        if let reactionProbeError { throw reactionProbeError }
        return viewerStillReacted
    }

    func mergePullRequest(
        repo: RepoRef,
        number: Int,
        method: MergeMethod,
        expectedHeadOid: String?,
        commitTitle: String?
    ) async throws -> String? {
        if let mergeError { throw mergeError }
        merges.append((number: number, method: method, sha: expectedHeadOid))
        writeLog.append("merge #\(number)")
        return "merged-sha"
    }

    func isPullRequestMerged(repo: RepoRef, number: Int) async throws -> Bool {
        mergedProbes.append("\(repo.fullName)#\(number)")
        return mergedPullRequests[number] ?? false
    }

    func markReadyForReview(pullRequestID: String) async throws {
        readyForReview.append(pullRequestID)
    }

    func updatePullRequestBranch(
        repo: RepoRef,
        number: Int,
        expectedHeadOid: String?
    ) async throws {
        if let updateBranchError { throw updateBranchError }
        branchUpdates.append((number: number, sha: expectedHeadOid))
        writeLog.append("update branch #\(number)")
    }

    func mergePullRequestAsync(
        repo: RepoRef,
        number: Int,
        method: MergeMethod,
        expectedHeadOid: String?
    ) async throws -> AsyncMergeResult {
        if let asyncMergeError { throw asyncMergeError }
        asyncMerges.append((number: number, method: method, sha: expectedHeadOid))
        writeLog.append("merge-async #\(number)")
        return asyncMergeAnswer
    }

    func asyncMergeStatus(repo: RepoRef, number: Int, uuid: String) async throws -> AsyncMergeResult {
        asyncMergePolls.append(uuid)
        if let asyncMergeStatusError { throw asyncMergeStatusError }
        guard !asyncMergeStatuses.isEmpty else { return AsyncMergeResult(status: .pending, uuid: uuid) }
        return asyncMergeStatuses.count > 1 ? asyncMergeStatuses.removeFirst() : asyncMergeStatuses[0]
    }

    func pullRequestIsStacked(repo: RepoRef, number: Int) async throws -> Bool {
        stackProbes.append(number)
        return stackedOnGitHub[number] ?? false
    }

    func setStackedOnGitHub(_ stacked: Bool, number: Int) {
        stackedOnGitHub[number] = stacked
    }

    func scriptAsyncMerge(
        answer: AsyncMergeResult,
        statuses: [AsyncMergeResult] = [],
        error: GitHubError? = nil,
        statusError: GitHubError? = nil
    ) {
        asyncMergeAnswer = answer
        asyncMergeStatuses = statuses
        asyncMergeError = error
        asyncMergeStatusError = statusError
    }

    // MARK: - BranchDeleting

    func headBranchContext(repo: RepoRef, number: Int) async throws -> HeadBranchContext {
        let key = "\(repo.fullName)#\(number)"
        branchContextRequests.append(key)
        if let branchContextError { throw branchContextError }
        // An unscripted pull request answers "an ordinary branch of this repository", so a test
        // that is only about the order of the two calls needs to script nothing.
        return branchContexts[key] ?? HeadBranchContext(
            headRefName: "agent/branch-\(number)",
            headRepositoryFullName: repo.fullName,
            defaultBranchName: "main"
        )
    }

    func deleteBranch(repo: RepoRef, name: String) async throws {
        if let deleteBranchError { throw deleteBranchError }
        deletedBranches.append((repo: repo, name: name))
        writeLog.append("delete \(name)")
    }
}

/// A ``ShepherdSync/SyncStoring`` that forwards everything to a real ``DatabaseManager`` and
/// notes the one call whose *position* matters: the moment a sent row leaves the queue.
///
/// The drain's other outbox assertions read the database back once the drain is over, which says
/// what happened but not when. "The merge row was marked succeeded before the head branch was
/// deleted" is a claim about order, and it is the whole of the crash-safety argument (ADR 0006):
/// a crash after the mark costs the tidying-up, while a crash before it costs the merge, which
/// is re-sent on the next launch and refused with a `405`.
///
/// It logs into ``MockGitHub/writeLog`` rather than into an array of its own, because the
/// assertion spans both doubles and two arrays cannot be interleaved after the fact.
actor MarkRecordingStore: SyncStoring {
    private let wrapped: DatabaseManager
    private let log: MockGitHub

    init(wrapping wrapped: DatabaseManager, loggingInto log: MockGitHub) {
        self.wrapped = wrapped
        self.log = log
    }

    func markOutboxItemSucceeded(id: UUID) async throws {
        try await wrapped.markOutboxItemSucceeded(id: id)
        // Recorded after the call, so the entry means "this has happened" rather than "this is
        // about to".
        await log.record("mark succeeded")
    }

    // MARK: - Plain forwarding

    func savePullRequestSummaries(
        _ summaries: [PullRequestSummary],
        pruneMissing: Bool
    ) async throws {
        try await wrapped.savePullRequestSummaries(summaries, pruneMissing: pruneMissing)
    }

    func fetchInbox(filter: InboxFilter) async throws -> [PullRequestSummary] {
        try await wrapped.fetchInbox(filter: filter)
    }

    func pullRequestIDs() async throws -> Set<String> {
        try await wrapped.pullRequestIDs()
    }

    func pullRequestIDsWithOutdatedDetail() async throws -> Set<String> {
        try await wrapped.pullRequestIDsWithOutdatedDetail()
    }

    func savePullRequestDetail(_ detail: PullRequestDetail) async throws {
        try await wrapped.savePullRequestDetail(detail)
    }

    func fetchDraft(prID: String) async throws -> ReviewDraft? {
        try await wrapped.fetchDraft(prID: prID)
    }

    func deleteSentDraft(_ sent: ReviewDraft) async throws {
        try await wrapped.deleteSentDraft(sent)
    }

    func makeOutboxItemsDue(where isDue: @escaping @Sendable (String) -> Bool) async throws {
        try await wrapped.makeOutboxItemsDue(where: isDue)
    }

    func claimReadyOutboxItems(now: Date, limit: Int) async throws -> [OutboxItem] {
        try await wrapped.claimReadyOutboxItems(now: now, limit: limit)
    }

    func releaseOutboxItems(ids: [UUID]) async throws {
        try await wrapped.releaseOutboxItems(ids: ids)
    }

    func resetInFlightOutboxItems() async throws {
        try await wrapped.resetInFlightOutboxItems()
    }

    func markOutboxItemFailed(
        id: UUID,
        error: String,
        errorCode: String?,
        now: Date,
        retriable: Bool
    ) async throws {
        try await wrapped.markOutboxItemFailed(
            id: id,
            error: error,
            errorCode: errorCode,
            now: now,
            retriable: retriable
        )
    }

    func markOutboxItemConflicted(id: UUID, reason: String) async throws {
        try await wrapped.markOutboxItemConflicted(id: id, reason: reason)
    }

    func outboxItems(prID: String) async throws -> [OutboxItem] {
        try await wrapped.outboxItems(prID: prID)
    }

    func cancelPendingOutboxItem(id: UUID) async throws {
        try await wrapped.cancelPendingOutboxItem(id: id)
    }

    func viewedDecision(prID: String, path: String) async throws -> Bool? {
        try await wrapped.viewedDecision(prID: prID, path: path)
    }

    func syncState(forKey key: String) async throws -> String? {
        try await wrapped.syncState(forKey: key)
    }

    func setSyncState(_ value: String?, forKey key: String) async throws {
        try await wrapped.setSyncState(value, forKey: key)
    }
}

/// Collects the engine's events so a test can assert on them after the fact.
actor EventCollector {
    private(set) var events: [SyncEvent] = []

    func append(_ event: SyncEvent) {
        events.append(event)
    }
}

/// A ``ShepherdCore/Sleeping`` that gives the loops a bounded number of iterations: after
/// `allowedSleeps` waits it throws `CancellationError`, which both loops treat as "stop".
actor BoundedSleeper: Sleeping {
    private var remaining: Int
    private(set) var recorded: [Duration] = []

    init(allowedSleeps: Int) {
        self.remaining = allowedSleeps
    }

    func sleep(for duration: Duration) async throws {
        // Capped so a fast-spinning loop cannot grow the array without bound.
        if recorded.count < 500 {
            recorded.append(duration)
        }
        remaining -= 1
        if remaining < 0 {
            throw CancellationError()
        }
        await Task.yield()
    }

    /// The recorded waits expressed in seconds.
    var recordedSeconds: [Double] {
        recorded.map(\.inSeconds)
    }
}

enum SyncFixtures {
    static let repo = RepoRef(owner: "schnaq", name: "review")

    static func date(_ offset: TimeInterval) -> Date {
        Date(timeIntervalSince1970: 1_788_162_000 + offset)
    }

    static func agent() -> ShepherdCore.Actor {
        ShepherdCore.Actor(
            login: "claude[bot]",
            displayName: nil,
            avatarURL: nil,
            kind: .agent(
                AgentIdentity(id: "claude-code", displayName: "Claude Code", matchedBy: .login)
            )
        )
    }

    static func summary(
        id: String,
        number: Int,
        updatedAt: TimeInterval = 0,
        headRefOid: String = "head-1",
        relations: Set<Relation> = [.reviewRequested],
        checkState: CheckRollup.State? = nil,
        reviewDecision: ReviewDecision? = nil
    ) -> PullRequestSummary {
        PullRequestSummary(
            id: id,
            repo: repo,
            number: number,
            title: "PR \(number)",
            author: agent(),
            updatedAt: date(updatedAt),
            createdAt: date(-3_600),
            isDraft: false,
            additions: 10,
            deletions: 2,
            changedFiles: 1,
            headRefName: "claude/branch-\(number)",
            headRefOid: headRefOid,
            baseRefName: "main",
            reviewDecision: reviewDecision,
            checkRollup: checkState.map { CheckRollup(state: $0, total: 1) },
            myRelation: relations,
            labels: [],
            mergeable: .mergeable
        )
    }

    static func notification(
        id: String,
        reason: NotificationReason,
        number: Int = 1,
        type: String = "PullRequest"
    ) -> NotificationItem {
        NotificationItem(
            id: id,
            reason: reason,
            isUnread: true,
            updatedAt: date(0),
            subjectTitle: "PR \(number)",
            subjectType: type,
            repo: repo,
            pullRequestNumber: type == "PullRequest" ? number : nil
        )
    }
}

/// A counting stand-in for the interdiff's baseline store (ADR 0028).
///
/// The real store is `DatabaseManager`, which the drain tests already use as their `store`;
/// this one is here so a test can assert *what the drain asked for* — the pull request, the
/// head, and how often — without reading SQLite back.
actor FakeReviewSnapshotWriter: ReviewSnapshotWriting {
    /// Every capture the engine asked for, in order.
    private(set) var captures: [(prID: String, head: String, reviewedAt: Date)] = []
    /// The heads that already have a baseline.
    private var existing: Set<String> = []
    /// What ``captureReviewSnapshot(prID:reviewedHeadOid:reviewedAt:)`` reports back.
    private var result = true

    init(existing: [(prID: String, head: String)] = [], result: Bool = true) {
        for entry in existing { self.existing.insert("\(entry.prID):\(entry.head)") }
        self.result = result
    }

    func hasReviewSnapshot(prID: String, reviewedHeadOid: String) async throws -> Bool {
        existing.contains("\(prID):\(reviewedHeadOid)")
    }

    func captureReviewSnapshot(
        prID: String,
        reviewedHeadOid: String,
        reviewedAt: Date
    ) async throws -> Bool {
        captures.append((prID: prID, head: reviewedHeadOid, reviewedAt: reviewedAt))
        existing.insert("\(prID):\(reviewedHeadOid)")
        return result
    }
}

/// A recording stand-in for the track record's two ports (ADR 0027).
///
/// One double for both halves rather than two, because every test that cares asserts on the
/// *pair*: what the engine read, and what it then stored. It also keeps the interesting
/// scripting in one place — how many pages a repository has, and which pull request the read
/// refuses.
actor FakeOutcomeStore: OutcomeRecording, ClosedPullRequestReading {
    /// The rows on disk, keyed by node id.
    private(set) var stored: [String: ClosedPullRequest] = [:]
    /// Every `closedPullRequest(repo:number:)` the engine made, in order.
    private(set) var singleReads: [String] = []
    /// Every `searchClosedPullRequests` the pager made, as `repo|cursor`.
    private(set) var pageReads: [String] = []
    /// The links that were applied, merged.
    private(set) var links: [String: String] = [:]

    /// What the single read answers with, keyed by `owner/name#number`. A missing key answers
    /// `nil`, which is the "it is still open" case.
    private var singleResults: [String: ClosedPullRequest] = [:]
    /// The pages one repository answers with, in order, keyed by `owner/name`.
    private var pages: [String: [ClosedPullRequestPage]] = [:]
    private var readError: GitHubError?

    init() {}

    // MARK: - Scripting

    func setSingleResult(_ closed: ClosedPullRequest?, repo: RepoRef, number: Int) {
        let key = "\(repo.fullName)#\(number)"
        if let closed {
            singleResults[key] = closed
        } else {
            singleResults.removeValue(forKey: key)
        }
    }

    func setPages(_ pages: [ClosedPullRequestPage], repo: RepoRef) {
        self.pages[repo.fullName] = pages
    }

    func setReadError(_ error: GitHubError?) {
        readError = error
    }

    // MARK: - OutcomeRecording

    func hasPullRequestOutcome(prID: String) async throws -> Bool {
        stored[prID] != nil
    }

    func savePullRequestOutcomes(_ closed: [ClosedPullRequest]) async throws -> Int {
        for entry in closed {
            stored[entry.outcome.prID] = entry
        }
        return closed.count
    }

    func mergedClosedPullRequests(
        repo: RepoRef,
        since: Date
    ) async throws -> [ClosedPullRequest] {
        stored.values
            .filter {
                $0.outcome.merged
                    && $0.outcome.repo.isSameRepository(as: repo)
                    && $0.outcome.closedAt >= since
            }
            .sorted { $0.outcome.closedAt < $1.outcome.closedAt }
    }

    func applyRevertLinks(_ links: [String: String]) async throws -> Int {
        var applied = 0
        for (target, reverting) in links where stored[target]?.outcome.merged == true {
            self.links[target] = reverting
            stored[target]?.outcome.revertedByPRID = reverting
            applied += 1
        }
        return applied
    }

    // MARK: - ClosedPullRequestReading

    func closedPullRequest(repo: RepoRef, number: Int) async throws -> ClosedPullRequest? {
        singleReads.append("\(repo.fullName)#\(number)")
        if let readError { throw readError }
        return singleResults["\(repo.fullName)#\(number)"]
    }

    func searchClosedPullRequests(
        repo: RepoRef,
        since: Date,
        cursor: String?,
        pageSize: Int
    ) async throws -> ClosedPullRequestPage {
        pageReads.append("\(repo.fullName)|\(cursor ?? "-")")
        if let readError { throw readError }
        var remaining = pages[repo.fullName] ?? []
        guard !remaining.isEmpty else {
            return ClosedPullRequestPage(pullRequests: [], totalCount: 0)
        }
        let page = remaining.removeFirst()
        pages[repo.fullName] = remaining
        return page
    }
}

extension SyncFixtures {
    /// One closed pull request, for the track record's tests.
    static func closed(
        prID: String,
        number: Int,
        repo: RepoRef = SyncFixtures.repo,
        title: String = "feat: something",
        body: String = "",
        merged: Bool = true,
        mergeCommitOid: String? = nil,
        closedAt: TimeInterval = 0
    ) -> ClosedPullRequest {
        ClosedPullRequest(
            outcome: PullRequestOutcome(
                prID: prID,
                repo: repo,
                agentName: "Claude Code",
                authorLogin: "claude[bot]",
                openedAt: SyncFixtures.date(closedAt - 3_600),
                closedAt: SyncFixtures.date(closedAt),
                merged: merged,
                firstPushCIGreen: true,
                reviewRounds: 1,
                changedLines: 42,
                source: .backfill
            ),
            number: number,
            title: title,
            bodyMarkdown: body,
            mergeCommitOid: mergeCommitOid
        )
    }
}

/// A scripted stand-in for the issues half of ``GitHubKit/GitHubClient`` (ADR 0032).
///
/// Its own double rather than more scripting on ``MockGitHub``, mirroring the port split: the
/// issues sweep hangs off ``IssueFetching``, so only the tests that care about it have to satisfy
/// anything. It records the facet strings it was asked for, because "the same connection with one
/// word changed" is a claim worth asserting from the engine's side too.
actor MockIssueGitHub: IssueFetching {
    /// One entry per sweep, consumed in order. The last entry repeats.
    private var results: [[IssueRowSummary]] = []
    private var error: GitHubError?
    private var last: [IssueRowSummary] = []
    /// What the by-number outcome read answers with, keyed by `owner/name#number`. A missing key
    /// answers `nil`, which is what "GitHub does not have that issue any more" looks like.
    private var rows: [String: IssueRowSummary] = [:]
    private var rowError: GitHubError?

    /// How many sweeps the engine ran.
    private(set) var callCount = 0
    /// The raw query strings of every sweep, in order.
    private(set) var requestedQueries: [[String]] = []
    /// `owner/name#number` for every outcome read, in order — the cap and the "read once" claim
    /// are both assertions about this array.
    private(set) var rowReads: [String] = []

    init() {}

    func setResults(_ results: [[IssueRowSummary]]) {
        self.results = results
    }

    func setError(_ error: GitHubError?) {
        self.error = error
    }

    /// Scripts what the by-number outcome read answers for one issue.
    func setRow(_ row: IssueRowSummary?, repo: RepoRef, number: Int) {
        let key = "\(repo.fullName)#\(number)"
        if let row {
            rows[key] = row
        } else {
            rows.removeValue(forKey: key)
        }
    }

    /// Scripts an outcome read that cannot be made at all — the offline case.
    func setRowError(_ error: GitHubError?) {
        rowError = error
    }

    func searchOpenIssues(queries: [IssueQuery]) async throws -> [IssueRowSummary] {
        callCount += 1
        requestedQueries.append(queries.map(\.rawQuery))
        if let error { throw error }
        if results.isEmpty { return last }
        let result = results.count > 1 ? results.removeFirst() : results[0]
        last = result
        return result
    }

    func issueRow(repo: RepoRef, number: Int) async throws -> IssueRowSummary? {
        rowReads.append("\(repo.fullName)#\(number)")
        if let rowError { throw rowError }
        return rows["\(repo.fullName)#\(number)"]
    }
}

/// A scripted stand-in for the issue-write half of ``GitHubKit/GitHubClient`` (ADR 0032's
/// Sprint 4a amendment).
///
/// Its own double rather than more scripting on ``MockGitHub`` or on ``MockIssueGitHub``,
/// mirroring the port split a third time: only a test that queues an issue write has to satisfy
/// ``IssueWriting``. It records the probe separately from the writes, because "nothing was sent"
/// and "nothing was even asked" are the two different failures the precondition can have.
actor MockIssueWriter: IssueWriting {
    /// One comment the drain posted.
    struct Comment: Equatable {
        var repo: RepoRef
        var number: Int
        var body: String
    }

    /// One state change the drain sent.
    struct StateChange: Equatable {
        var repo: RepoRef
        var number: Int
        var state: String
        var stateReason: String?
    }

    private var state: IssueState?
    private var probeError: GitHubError?
    private var commentError: GitHubError?

    /// `owner/name#number` for every probe, in order.
    private(set) var probes: [String] = []
    private(set) var comments: [Comment] = []
    private(set) var labels: [[String]] = []
    private(set) var assignees: [[String]] = []
    private(set) var stateChanges: [StateChange] = []
    /// Comments and state changes in the order they were made.
    ///
    /// Two lists cannot answer "which of these came first", and for "comment and close" the
    /// order *is* the behaviour: it decides what a retry after a half-failure does.
    private(set) var writeLog: [String] = []

    init() {}

    /// Scripts what the probe answers with.
    func setState(updatedAt: Date, isClosed: Bool = false) {
        state = IssueState(id: "I_1", updatedAt: updatedAt, isClosed: isClosed)
    }

    /// Scripts a probe that cannot be made at all — the offline case.
    func setProbeError(_ error: GitHubError?) {
        probeError = error
    }

    /// Scripts a comment GitHub refuses, which is the half of "comment and close" that can fail
    /// after the other half has already landed.
    func setCommentError(_ error: GitHubError?) {
        commentError = error
    }

    func issueState(repo: RepoRef, number: Int) async throws -> IssueState {
        probes.append("\(repo.fullName)#\(number)")
        if let probeError { throw probeError }
        guard let state else {
            throw GitHubError.notFound(resource: "\(repo.fullName)#\(number)")
        }
        return state
    }

    func addIssueComment(repo: RepoRef, number: Int, body: String) async throws {
        writeLog.append("comment")
        if let commentError { throw commentError }
        comments.append(Comment(repo: repo, number: number, body: body))
    }

    func addIssueLabels(repo: RepoRef, number: Int, labels newLabels: [String]) async throws {
        labels.append(newLabels)
    }

    func addIssueAssignees(repo: RepoRef, number: Int, logins: [String]) async throws {
        assignees.append(logins)
    }

    func setIssueState(
        repo: RepoRef,
        number: Int,
        state newState: String,
        stateReason: String?
    ) async throws {
        writeLog.append("state:\(newState)")
        stateChanges.append(
            StateChange(repo: repo, number: number, state: newState, stateReason: stateReason)
        )
    }

    /// Whether the drain sent anything at all.
    var sentAnything: Bool {
        !comments.isEmpty || !labels.isEmpty || !assignees.isEmpty || !stateChanges.isEmpty
    }
}

extension SyncFixtures {
    /// A machine that opens pull requests, for the "has an agent pull request" facet.
    static func machine() -> ShepherdCore.Actor {
        ShepherdCore.Actor(
            login: "dependabot[bot]",
            displayName: nil,
            avatarURL: nil,
            kind: .agent(
                AgentIdentity(id: "dependabot", displayName: "Dependabot", matchedBy: .login)
            )
        )
    }

    /// One issue row, for the issues sweep's tests.
    /// - Parameters:
    ///   - id: The node id.
    ///   - number: The issue number.
    ///   - updatedAt: When it was last updated, as an offset from the fixture epoch.
    ///   - relations: How the user relates to it.
    ///   - links: The pull requests that will close it.
    ///   - state: Whether it is open or closed — closed is what an outcome read answers with.
    ///   - stateReason: GitHub's raw word for *why* it closed.
    ///   - closedAt: When it closed, as an offset from the fixture epoch.
    static func issue(
        id: String,
        number: Int,
        updatedAt: TimeInterval = 0,
        relations: Set<IssueRelation> = [.assigned],
        links: [LinkedPullRequestReference] = [],
        state: IssueSummary.State = .open,
        stateReason: String? = nil,
        closedAt: TimeInterval? = nil
    ) -> IssueRowSummary {
        IssueRowSummary(
            id: id,
            repo: repo,
            number: number,
            title: "Issue \(number)",
            author: ShepherdCore.Actor(login: "octocat", kind: .human),
            createdAt: date(-3_600),
            updatedAt: date(updatedAt),
            closedAt: closedAt.map { date($0) },
            state: state,
            stateReason: stateReason,
            labels: ["bug"],
            myRelation: relations,
            commentCount: 1,
            linkedPullRequests: links
        )
    }

    /// One linked pull request, machine-authored by default so the facet has something to read.
    static func link(
        number: Int,
        author: ShepherdCore.Actor = SyncFixtures.machine()
    ) -> LinkedPullRequestReference {
        LinkedPullRequestReference(
            repo: repo,
            number: number,
            title: "fix: issue \(number)",
            state: "OPEN",
            author: author
        )
    }
}
