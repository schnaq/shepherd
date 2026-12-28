import Foundation
import GRDB
import ShepherdCore

/// Narrows what ``DatabaseManager/fetchInbox(filter:)`` returns.
///
/// The inbox is small enough (hundreds of rows, not millions) that composing this in Swift
/// after an ordered SQL fetch is both faster to read and impossible to get subtly wrong.
public struct InboxFilter: Sendable, Hashable {
    /// Only rows from this repository.
    public var repo: RepoRef?
    /// Only rows the user relates to in at least one of these ways.
    public var anyOfRelations: Set<Relation>
    /// Only rows authored by this agent (``AgentIdentity/id``).
    public var agentID: String?
    /// Only rows authored by a machine (`true`) or by a human (`false`).
    public var isMachineAuthored: Bool?
    /// Whether draft pull requests are included.
    public var includeDrafts: Bool
    /// Cap on the number of rows returned.
    public var limit: Int?

    /// Creates a filter. All fields default to "no restriction".
    public init(
        repo: RepoRef? = nil,
        anyOfRelations: Set<Relation> = [],
        agentID: String? = nil,
        isMachineAuthored: Bool? = nil,
        includeDrafts: Bool = true,
        limit: Int? = nil
    ) {
        self.repo = repo
        self.anyOfRelations = anyOfRelations
        self.agentID = agentID
        self.isMachineAuthored = isMachineAuthored
        self.includeDrafts = includeDrafts
        self.limit = limit
    }

    /// Whether a row passes the filter.
    func matches(_ summary: PullRequestSummary) -> Bool {
        if let repo, summary.repo != repo { return false }
        if !anyOfRelations.isEmpty, summary.myRelation.isDisjoint(with: anyOfRelations) {
            return false
        }
        if let agentID, summary.author.kind.agentIdentity?.id != agentID { return false }
        if let isMachineAuthored, summary.author.kind.isMachine != isMachineAuthored {
            return false
        }
        if !includeDrafts, summary.isDraft { return false }
        return true
    }
}

extension DatabaseManager {
    // MARK: - Inbox rows

    /// The rows a sweep may **not** prune, whatever the search returned.
    ///
    /// `review_drafts`, `draft_comments` and `outbox` have no foreign key onto
    /// `pull_requests`, so pruning a row the user still has unfinished work on leaves the
    /// draft alive with nothing to render it against — and the review screen has nothing to
    /// show. That happens routinely: the `involves:@me` facet is capped at five pages, and a
    /// pull request queued for approval offline disappears from the search the moment someone
    /// else merges it.
    ///
    /// Terminal outbox rows (`failed`, `succeeded`) do not hold a pull request open; a
    /// `conflicted` row does, because it is waiting for the user to decide — until they discard
    /// it, or, for a parked merge or branch update, until the search stops returning the pull
    /// request (``savePullRequestSummaries(_:pruneMissing:)`` drops those first).
    private static let pruneGuardSQL = """
        id NOT IN (
            SELECT prID FROM review_drafts
            WHERE verdict IS NOT NULL OR prID IN (SELECT prID FROM draft_comments)
        )
        AND id NOT IN (
            SELECT prID FROM outbox WHERE state IN ('pending', 'sending', 'conflicted')
        )
        """

    /// Stores the result of one inbox sweep.
    ///
    /// Rows are upserted, keeping the detail columns (body, commits, timeline) of any pull
    /// request that was already fetched in detail. When `pruneMissing` is `true` — the normal
    /// case for a full sweep — pull requests that are no longer in the result set are deleted,
    /// which is how merged and closed pull requests leave the inbox.
    /// - Parameters:
    ///   - summaries: The rows the sweep returned.
    ///   - pruneMissing: Whether to delete rows absent from `summaries`.
    public func savePullRequestSummaries(
        _ summaries: [PullRequestSummary],
        pruneMissing: Bool = true
    ) async throws {
        try await writer.write { db in
            for summary in summaries {
                try RepoRecord(summary.repo).save(db)
                let existing = try PullRequestRecord.fetchOne(
                    db,
                    sql: "SELECT * FROM pull_requests WHERE id = ?",
                    arguments: [summary.id]
                )
                var record = PullRequestRecord(summary: summary, existing: existing)
                if summary.myRelation.isEmpty, let existing {
                    // A detail fetch cannot know the user's relation; keep what the sweep saw.
                    record.relations = existing.relations
                }
                if let existing {
                    record.keepTrailerAgent(from: existing)
                }
                try record.save(db)
            }

            guard pruneMissing else { return }
            let keep = summaries.map(\.id)
            // A parked merge or branch update of a pull request the open search no longer returns
            // — merged or closed, in the sweep's reading (`SyncEvent.prMerged`) — can never be
            // sent, and it would pin the pull request in the inbox below. Dropped first, so the
            // prune can take the row in the same sweep. A parked review is not: it holds text the
            // user wrote, and only they discard that (ADR 0006's 2026-10-29 amendment).
            try db.execute(
                sql: """
                    DELETE FROM outbox
                    WHERE state = 'conflicted' AND kind IN ('merge', 'updateBranch')
                    \(keep.isEmpty ? "" : "AND prID NOT IN (\(sqlPlaceholders(keep.count)))")
                    """,
                arguments: StatementArguments(keep)
            )
            if keep.isEmpty {
                try db.execute(sql: "DELETE FROM pull_requests WHERE \(DatabaseManager.pruneGuardSQL)")
            } else {
                let placeholders = sqlPlaceholders(keep.count)
                try db.execute(
                    sql: """
                        DELETE FROM pull_requests
                        WHERE id NOT IN (\(placeholders)) AND \(DatabaseManager.pruneGuardSQL)
                        """,
                    arguments: StatementArguments(keep)
                )
            }
            // Shared with the issues sweep, and it has to be: `repos` is the parent of both
            // tables with `ON DELETE CASCADE`, so a prune that only looked at `pull_requests`
            // would delete a repository the user has issues but no open pull requests in — and
            // take every one of those issues with it (ADR 0032).
            try DatabaseManager.pruneOrphanedRepos(db)
        }
    }

    /// Reads the inbox, most-recently-updated first.
    /// - Parameter filter: What to include.
    public func fetchInbox(filter: InboxFilter = InboxFilter()) async throws -> [PullRequestSummary] {
        try await writer.read { db in
            try DatabaseManager.loadInbox(db, filter: filter)
        }
    }

    /// Reads the ids of every cached pull request — ``fetchInbox(filter:)`` without decoding the
    /// rows, for a caller that only asks which ones are still there.
    public func pullRequestIDs() async throws -> Set<String> {
        try await writer.read { db in
            Set(try String.fetchAll(db, sql: "SELECT id FROM pull_requests"))
        }
    }

    /// Reads the ids of the cached pull requests whose stored files are not their head commit's:
    /// the detail fetch after a push failed or was cut off, or none was ever stored.
    public func pullRequestIDsWithOutdatedDetail() async throws -> Set<String> {
        try await writer.read { db in
            Set(try String.fetchAll(
                db,
                sql: "SELECT id FROM pull_requests WHERE detailHeadRefOid IS NOT headRefOid"
            ))
        }
    }

    /// Reads one inbox row.
    /// - Parameter id: The pull request's GraphQL node id.
    public func fetchPullRequestSummary(id: String) async throws -> PullRequestSummary? {
        try await writer.read { db in
            try PullRequestRecord.fetchOne(
                db,
                sql: "SELECT * FROM pull_requests WHERE id = ?",
                arguments: [id]
            )?.summary
        }
    }

    /// Whether the stored pull request is part of a GitHub stack — the drain's
    /// `StackMembershipLookup`, which picks the asynchronous merge for a stacked one (ADR 0042).
    ///
    /// Read off the same record as ``fetchPullRequestSummary(id:)``, so "stacked" means exactly
    /// what a row's chip shows: all four stack columns hold a value. A pull request the inbox does
    /// not hold reads as unstacked, which is how every merge worked before stacks.
    /// - Parameter id: The pull request's GraphQL node id.
    public func isInStack(prID id: String) async throws -> Bool {
        try await fetchPullRequestSummary(id: id)?.stack != nil
    }

    /// Reads one inbox row by repository and number.
    ///
    /// The node id is the primary key everywhere in Shepherd, so this is the *only* lookup that
    /// does not have one — and it exists because a link is written the way GitHub writes it:
    /// `owner/name#number`, never a node id (ADR 0032). It is what resolves the issue side's
    /// links against the local inbox, and `idx_pull_requests_repo_number` is exactly this query's
    /// unique index, so it is a lookup rather than a scan.
    /// - Parameters:
    ///   - repo: The repository.
    ///   - number: The pull request number within it.
    /// - Returns: The row, or `nil` when this pull request is not cached — which is an ordinary
    ///   answer and not a failure: the linked pull request may be somebody else's.
    public func fetchPullRequestSummary(
        repo: RepoRef,
        number: Int
    ) async throws -> PullRequestSummary? {
        try await writer.read { db in
            try PullRequestRecord.fetchOne(
                db,
                // `COLLATE NOCASE`, as the outcome store compares this column: a reference that
                // arrived through another GraphQL field may spell the owner differently from the
                // sweep that stored the row, and GitHub treats the two as one repository.
                sql: "SELECT * FROM pull_requests WHERE repoFullName = ? COLLATE NOCASE AND number = ?",
                arguments: [repo.fullName, number]
            )?.summary
        }
    }

    /// The inbox query, shared by ``fetchInbox(filter:)`` and ``observeInbox(filter:)``.
    static func loadInbox(_ db: Database, filter: InboxFilter) throws -> [PullRequestSummary] {
        let records = try PullRequestRecord.fetchAll(
            db,
            sql: "SELECT * FROM pull_requests ORDER BY updatedAt DESC, repoFullName ASC, number DESC"
        )
        var results = records.map(\.summary).filter(filter.matches)
        if let limit = filter.limit, results.count > limit {
            results = Array(results.prefix(limit))
        }
        return results
    }

    // MARK: - Detail

    /// Stores a full detail fetch, replacing the pull request's files, threads, checks and the
    /// issues it closes. The conversation is replaced only when the fetch carries one
    /// (``PullRequestDetail/conversation``); `nil` keeps what is stored.
    /// - Parameter detail: The detail record to store.
    public func savePullRequestDetail(_ detail: PullRequestDetail) async throws {
        let fetchedAt = Date().timeIntervalSince1970
        // Encoded before the transaction rather than inside it: up to five pages of comment bodies
        // go through `JSONEncoder` here, and every other write in the app waits on this one.
        let conversation = detail.conversation.map {
            PullRequestConversationRecord(prID: detail.id, conversation: $0)
        }
        try await writer.write { db in
            try RepoRecord(detail.repo).save(db)
            let existing = try PullRequestRecord.fetchOne(
                db,
                sql: "SELECT * FROM pull_requests WHERE id = ?",
                arguments: [detail.id]
            )
            var record = PullRequestRecord(summary: detail.summary, existing: existing)
            if detail.summary.myRelation.isEmpty, let existing {
                record.relations = existing.relations
            }
            if detail.checks.isEmpty, let existing {
                // A detail fetch derives its rollup from `/commits/{sha}/check-runs`, which
                // knows nothing about classic commit statuses. Repositories on Jenkins or
                // Buildkite therefore report *no* check runs, and writing that through would
                // null the rollup the GraphQL sweep computed from `statusCheckRollup` — the
                // badge would appear after a sweep and vanish a second later. Same treatment
                // as the body/commits/timeline columns: absent means "unknown", not "empty".
                record.checkState = existing.checkState
                record.checkTotal = existing.checkTotal
                record.checkSuccess = existing.checkSuccess
                record.checkFailure = existing.checkFailure
                record.checkPending = existing.checkPending
            }
            if detail.summary.mergeStateStatus == nil, let existing {
                // REST's `mergeable_state` normally carries the same state the sweep read from
                // `mergeStateStatus`; when a detail fetch lacks it, absent means "unknown", so the
                // sweep's `behind` survives for the merge series (ADR 0041).
                record.mergeStateStatus = existing.mergeStateStatus
            }
            if detail.summary.stack == nil, let existing {
                // REST documents `stack` as present "when a pull request belongs to a stack",
                // without saying whether an API version or preview gates it, so its absence is
                // read as "unknown". Clearing it wrongly would send a stacked merge to the
                // synchronous endpoint GitHub refuses; keeping it wrongly lasts until the next
                // sweep, which writes GraphQL's `null` through (ADR 0042).
                record.keepStack(from: existing)
            }
            record.bodyMarkdown = detail.bodyMarkdown
            record.commitsJSON = ColumnCoding.encodeJSON(detail.commits)
            record.timelineJSON = ColumnCoding.encodeJSON(detail.timeline)
            record.detailFetchedAt = fetchedAt
            record.detailHeadRefOid = detail.filesHeadRefOid
            try record.save(db)

            // A table of its own, so a sweep neither carries it forward nor wipes it. `nil` is a
            // read that failed or was not made: the stored row stays. An empty conversation is
            // GitHub's answer and replaces it (ADR 0043). Above the checks' early return, like
            // the closing issues below.
            try conversation?.save(db)

            // GitHub's *Viewed* checkboxes as this fetch read them, or — `nil`, the read failed —
            // as the last fetch did: a failed read is "unknown", not "nothing viewed".
            let viewedOnGitHub = try detail.viewedOnGitHub ?? Set(
                String.fetchAll(
                    db,
                    sql: "SELECT path FROM changed_files WHERE prID = ? AND viewedOnGitHub",
                    arguments: [detail.id]
                )
            )
            try db.execute(
                sql: "DELETE FROM changed_files WHERE prID = ?",
                arguments: [detail.id]
            )
            for (index, file) in detail.files.enumerated() {
                try ChangedFileRecord(
                    prID: detail.id,
                    file: file,
                    sortIndex: index,
                    viewedOnGitHub: viewedOnGitHub.contains(file.path)
                ).save(db)
            }

            // Replaced on every detail write, exactly as `changed_files` is, and for the same
            // reason: this fetch selects `closingIssuesReferences` unconditionally, so it is the
            // authority on the list and an empty answer means "this pull request closes nothing"
            // (ADR 0032). It sits here, above the checks' early return, so a repository with no
            // check runs still gets its links replaced.
            try db.execute(
                sql: "DELETE FROM pull_request_closing_issues WHERE prID = ?",
                arguments: [detail.id]
            )
            for (index, issue) in detail.closingIssues.enumerated() {
                try PullRequestClosingIssueRecord(
                    prID: detail.id,
                    reference: issue,
                    sortIndex: index
                ).save(db)
            }

            // Comments cascade with their thread.
            try db.execute(
                sql: "DELETE FROM review_threads WHERE prID = ?",
                arguments: [detail.id]
            )
            for (threadIndex, thread) in detail.threads.enumerated() {
                try ReviewThreadRecord(
                    prID: detail.id,
                    thread: thread,
                    sortIndex: threadIndex
                ).save(db)
                for (commentIndex, comment) in thread.comments.enumerated() {
                    try ReviewCommentRecord(
                        threadID: thread.id,
                        comment: comment,
                        sortIndex: commentIndex
                    ).save(db)
                }
            }

            // Same reasoning as the check columns above: an empty listing means "this fetch
            // learned nothing about the checks", so the stored rows are left alone.
            guard !detail.checks.isEmpty else { return }
            try db.execute(sql: "DELETE FROM check_runs WHERE prID = ?", arguments: [detail.id])
            for (index, run) in detail.checks.enumerated() {
                try CheckRunRecord(prID: detail.id, run: run, sortIndex: index).save(db)
            }
        }
    }

    /// Reads a full detail record back, including local viewed-file state.
    /// - Parameter id: The pull request's GraphQL node id.
    /// - Returns: The detail record, or `nil` when the pull request is not cached.
    public func fetchPullRequestDetail(id: String) async throws -> PullRequestDetail? {
        try await writer.read { db in
            try DatabaseManager.loadPullRequestDetail(db, id: id)
        }
    }

    /// The cached commits of several pull requests, in one query.
    ///
    /// The inbox's return-address glyph needs the commit trailers and nothing else, and reading
    /// them through ``fetchPullRequestDetail(id:)`` loaded every patch, thread and check run of
    /// up to forty pull requests one after another to throw all of it away. This reads the one
    /// column instead. A pull request whose detail was never fetched has no commits column and is
    /// absent from the result, as is an id that is not cached at all.
    /// - Parameter prIDs: The pull requests to read.
    /// - Returns: The commits, keyed by node id — the same list ``fetchPullRequestDetail(id:)``
    ///   would have carried in `commits`.
    /// - Throws: A `DatabaseError` when the read fails.
    public func commits(prIDs: [String]) async throws -> [String: [CommitInfo]] {
        let ids = Array(Set(prIDs))
        guard !ids.isEmpty else { return [:] }
        return try await writer.read { db in
            let placeholders = sqlPlaceholders(ids.count)
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT id, commitsJSON FROM pull_requests
                    WHERE id IN (\(placeholders)) AND commitsJSON IS NOT NULL
                    """,
                arguments: StatementArguments(ids)
            )
            var result: [String: [CommitInfo]] = [:]
            for row in rows {
                let id: String = row["id"]
                result[id] = PullRequestRecord.commits(fromJSON: row["commitsJSON"])
            }
            return result
        }
    }

    /// The detail query, shared by ``fetchPullRequestDetail(id:)`` and
    /// ``observePullRequestDetail(prID:)``.
    static func loadPullRequestDetail(_ db: Database, id: String) throws -> PullRequestDetail? {
        guard let record = try PullRequestRecord.fetchOne(
            db,
            sql: "SELECT * FROM pull_requests WHERE id = ?",
            arguments: [id]
        ) else { return nil }

        let viewed = try viewedPaths(db, prID: id)
        let fileRecords = try ChangedFileRecord.fetchAll(
            db,
            sql: "SELECT * FROM changed_files WHERE prID = ? ORDER BY sortIndex ASC",
            arguments: [id]
        )
        let files: [ChangedFile] = fileRecords.map { fileRecord in
            var file = fileRecord.changedFile
            file.isViewed = viewed.contains(file.path)
            return file
        }

        let threadRecords = try ReviewThreadRecord.fetchAll(
            db,
            sql: "SELECT * FROM review_threads WHERE prID = ? ORDER BY sortIndex ASC",
            arguments: [id]
        )
        // Every thread's comments in one read rather than one per thread; grouping keeps each
        // thread's comments in `sortIndex` order.
        let commentRecords = try ReviewCommentRecord.fetchAll(
            db,
            sql: """
                SELECT c.* FROM review_comments c
                JOIN review_threads t ON t.id = c.threadID
                WHERE t.prID = ? ORDER BY c.threadID, c.sortIndex ASC
                """,
            arguments: [id]
        )
        let commentsByThread = Dictionary(grouping: commentRecords, by: \.threadID)
        let threads: [ReviewThread] = threadRecords.map { threadRecord in
            threadRecord.reviewThread(
                comments: (commentsByThread[threadRecord.id] ?? []).map(\.reviewComment)
            )
        }

        let checkRecords = try CheckRunRecord.fetchAll(
            db,
            sql: "SELECT * FROM check_runs WHERE prID = ? ORDER BY sortIndex ASC",
            arguments: [id]
        )

        let closingIssueRecords = try PullRequestClosingIssueRecord.fetchAll(
            db,
            sql: """
                SELECT * FROM pull_request_closing_issues
                WHERE prID = ? ORDER BY sortIndex ASC
                """,
            arguments: [id]
        )

        // No row, or a document this build cannot decode, is "unknown" — never an empty one.
        let conversation = try PullRequestConversationRecord.fetchOne(
            db,
            sql: "SELECT * FROM pull_request_conversations WHERE prID = ?",
            arguments: [id]
        )?.conversation

        return PullRequestDetail(
            summary: record.summary,
            bodyMarkdown: record.bodyMarkdown ?? "",
            commits: record.commits,
            files: files,
            threads: threads,
            timeline: record.timeline,
            checks: checkRecords.map(\.checkRun),
            closingIssues: closingIssueRecords.map(\.reference),
            conversation: conversation,
            filesHeadRefOid: record.detailHeadRefOid ?? ""
        )
    }

    // MARK: - Viewed files

    /// The paths of a pull request's stored files that read back as viewed, without the rest of
    /// the detail — what a fresh fetch needs laid over it once it is stored.
    /// - Parameter prID: The pull request's node id.
    /// - Returns: The viewed paths, the same ones ``fetchPullRequestDetail(id:)`` marks.
    /// - Throws: A `DatabaseError` when the read fails.
    public func viewedPaths(prID: String) async throws -> Set<String> {
        try await writer.read { db in
            try DatabaseManager.viewedPaths(db, prID: prID)
        }
    }

    /// The viewed rule, shared by ``loadPullRequestDetail(_:id:)`` and ``viewedPaths(prID:)``.
    ///
    /// The reviewer's own decision while it applies (``decisionApplies``), else GitHub's
    /// checkbox as the last fetch read it. A decision is a tick *or* an untick: an untick made
    /// here stays an untick even while GitHub still says `VIEWED` — GitHub refused it, or has not
    /// been sent it yet — instead of coming back on every fetch (ADR 0028, 2026-11-19 amendment).
    static func viewedPaths(_ db: Database, prID: String) throws -> Set<String> {
        try Set(
            String.fetchAll(
                db,
                sql: """
                    SELECT f.path FROM changed_files f
                    JOIN pull_requests p ON p.id = f.prID
                    LEFT JOIN viewed_files v ON v.prID = f.prID AND v.path = f.path
                    WHERE f.prID = ?
                      AND CASE WHEN \(decisionApplies) THEN v.viewed ELSE f.viewedOnGitHub END
                    """,
                arguments: [prID]
            )
        )
    }

    /// When a stored decision (`v`) still speaks for the file (`f`) of the pull request (`p`):
    /// the head it was made at, or the same blob at a newer one. A push that changed the file
    /// voids it, as GitHub voids its own checkbox; one that left it alone does not. A decision
    /// without a blob SHA holds for its own head only — `NULL = …` is never true.
    private static let decisionApplies = "(v.headRefOid = p.headRefOid OR v.blobSha = f.blobSha)"

    /// The reviewer's decision for one file while it applies — what the outbox sends to GitHub,
    /// read when the row is sent rather than when it was queued, so rows sent out of order
    /// still leave GitHub with the last decision (ADR 0028, 2026-11-19 amendment).
    /// - Parameters:
    ///   - prID: The pull request's node id.
    ///   - path: The file path.
    /// - Returns: `true` or `false`, or `nil` when there is no decision that applies — none was
    ///   made, a push changed the file since, or the file is no longer in the pull request. Only
    ///   as good as the stored files: ask ``pullRequestIDsWithOutdatedDetail()`` first.
    /// - Throws: A `DatabaseError` when the read fails.
    public func viewedDecision(prID: String, path: String) async throws -> Bool? {
        try await writer.read { db in
            try Bool.fetchOne(
                db,
                sql: """
                    SELECT v.viewed FROM viewed_files v
                    JOIN changed_files f ON f.prID = v.prID AND f.path = v.path
                    JOIN pull_requests p ON p.id = v.prID
                    WHERE v.prID = ? AND v.path = ? AND \(DatabaseManager.decisionApplies)
                    """,
                arguments: [prID, path]
            )
        }
    }

    /// Records the reviewer's decision that a file is viewed, or not, at a head commit.
    ///
    /// Kept with the blob SHA of the file the reviewer saw, so it outlives a push that leaves the
    /// file alone and not one that changes it — what GitHub's own checkbox does
    /// (``loadPullRequestDetail(_:id:)``). From the caller rather than from `changed_files`: a
    /// sweep may have stored a newer head's files behind the ones on screen. An untick is stored
    /// as a decision too, and wins over GitHub's tick while it applies (ADR 0028, 2026-11-19
    /// amendment).
    /// - Parameters:
    ///   - prID: The pull request's node id.
    ///   - path: The file path.
    ///   - headRefOid: The head commit the file was reviewed at.
    ///   - blobSha: The blob SHA of the file as it was shown, or `nil` when GitHub sent none.
    ///   - isViewed: Whether the file is now viewed.
    ///   - decidedAt: When the reviewer decided. The default is evaluated at the call site, so
    ///     two presses whose writes reach the database out of order still leave the later
    ///     press's decision: an older one never replaces a newer one.
    public func setFileViewed(
        prID: String,
        path: String,
        headRefOid: String,
        blobSha: String?,
        isViewed: Bool,
        decidedAt: Date = Date()
    ) async throws {
        try await writer.write { db in
            try db.execute(
                sql: """
                    INSERT INTO viewed_files (prID, path, headRefOid, viewedAt, blobSha, viewed)
                    VALUES (?, ?, ?, ?, ?, ?)
                    ON CONFLICT (prID, path) DO UPDATE SET
                        headRefOid = excluded.headRefOid, viewedAt = excluded.viewedAt,
                        blobSha = excluded.blobSha, viewed = excluded.viewed
                    WHERE excluded.viewedAt >= viewed_files.viewedAt
                    """,
                arguments: [prID, path, headRefOid, decidedAt.timeIntervalSince1970, blobSha, isViewed]
            )
        }
    }

    // MARK: - The reviewer's own review comments

    /// Reads the review comments the signed-in user wrote, oldest first (ADR 0029).
    ///
    /// The one read the feedback loop needs, and it is deliberately narrow in three ways:
    ///
    /// - **The viewer's own comments only.** `authorLogin` is matched case-insensitively, because
    ///   GitHub treats a login that way and a casing difference between the account record and a
    ///   stored comment would silently return nothing. Nobody else's comment is returned at all,
    ///   so the feature *cannot* cluster a colleague's words even by accident (ADR 0020's
    ///   reasoning).
    /// - **Posted comments only.** A row with a `pendingLocalID` is a comment the reviewer has
    ///   written into a pending review and not sent yet; it is not something they have said, and
    ///   counting it would also double-count it the moment it is posted under its real node id.
    /// - **A time floor the caller states.** The window belongs to
    ///   ``ShepherdCore/RecurringFindingDetector``, not to SQL, but pushing the floor into the
    ///   query is what keeps a first sweep after a long absence from embedding a year of review.
    ///
    /// - Parameters:
    ///   - login: The signed-in user's login.
    ///   - since: The earliest `createdAt` to return.
    /// - Returns: The comments, oldest first, with the pull request each belongs to.
    public func viewerReviewComments(
        login: String,
        since: Date
    ) async throws -> [ViewerReviewComment] {
        let trimmed = login.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let floor = since.timeIntervalSince1970
        return try await writer.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT c.id AS id, c.bodyMarkdown AS body, c.createdAt AS createdAt,
                           p.id AS prID, p.number AS number, p.repoFullName AS repoFullName
                    FROM review_comments c
                    JOIN review_threads t ON t.id = c.threadID
                    JOIN pull_requests p ON p.id = t.prID
                    WHERE c.authorLogin = ? COLLATE NOCASE
                      AND c.pendingLocalID IS NULL
                      AND c.createdAt >= ?
                    ORDER BY c.createdAt ASC, c.id ASC
                    """,
                arguments: [trimmed, floor]
            )
            return rows.compactMap { row -> ViewerReviewComment? in
                guard let id: String = row["id"],
                      let prID: String = row["prID"],
                      let fullName: String = row["repoFullName"],
                      let number: Int = row["number"],
                      let body: String = row["body"],
                      let createdAt: Double = row["createdAt"]
                else { return nil }
                return ViewerReviewComment(
                    id: id,
                    // The same tolerant parse ``PullRequestRecord/summary`` uses, so a stored
                    // `repoFullName` without a slash degrades to a readable reference instead of
                    // dropping the row.
                    repo: RepoRef.parse(fullName: fullName)
                        ?? RepoRef(owner: fullName, name: fullName),
                    prID: prID,
                    number: number,
                    body: body,
                    createdAt: Date(timeIntervalSince1970: createdAt)
                )
            }
        }
    }

    // MARK: - Sync state

    /// Reads a scalar sync-state value.
    /// - Parameter key: The state key, e.g. `"notifications.lastModified"`.
    public func syncState(forKey key: String) async throws -> String? {
        try await writer.read { db in
            try String.fetchOne(
                db,
                sql: "SELECT value FROM sync_state WHERE key = ?",
                arguments: [key]
            )
        }
    }

    /// Writes a scalar sync-state value.
    /// - Parameters:
    ///   - value: The value, or `nil` to clear it.
    ///   - key: The state key.
    public func setSyncState(_ value: String?, forKey key: String) async throws {
        let now = Date().timeIntervalSince1970
        try await writer.write { db in
            try SyncStateRecord(key: key, value: value, updatedAt: now).save(db)
        }
    }

    // MARK: - Agent registry overrides

    /// Reads the user's agent-registry extensions.
    public func agentRegistryOverrides() async throws -> [AgentRegistryEntry] {
        try await writer.read { db in
            try AgentOverrideRecord.fetchAll(
                db,
                sql: "SELECT * FROM agent_registry_overrides WHERE isEnabled = 1 ORDER BY id ASC"
            ).map(\.registryEntry)
        }
    }

    /// Adds or replaces one agent-registry extension.
    /// - Parameter entry: The entry to store.
    public func saveAgentRegistryOverride(_ entry: AgentRegistryEntry) async throws {
        try await writer.write { db in
            try AgentOverrideRecord(entry: entry).save(db)
        }
    }

    /// Removes an agent-registry extension.
    /// - Parameter id: The entry's id.
    public func deleteAgentRegistryOverride(id: String) async throws {
        try await writer.write { db in
            try db.execute(
                sql: "DELETE FROM agent_registry_overrides WHERE id = ?",
                arguments: [id]
            )
        }
    }
}
