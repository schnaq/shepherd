import Foundation
import GitHubKit
import ShepherdCore
import ShepherdPersistence

/// Every write Shepherd performs, funnelled through the persisted outbox.
///
/// ADR 0006 is explicit: outbound mutations are written to SQLite first and executed by the
/// sync engine, so an approval survives a crash, a quit or a tunnel. Nothing here calls
/// `GitHubClient` directly for a mutation that the outbox models.
///
/// Every toast here is worded by what the drain *did* with the row rather than by what the user
/// asked for. The drain can park a write as a conflict or give up on it, and a screen that says
/// "Approved schnaq/review#182." either way is followed a second later by an alert saying the
/// review was never sent — so the outcome is read back off the queue and the sentence chosen
/// from it (``ShepherdCore/OutboxWriteOutcome``, ``enqueue(_:on:)``).
@MainActor
struct PullRequestActions {
    /// The active session.
    let session: SignedInSession
    /// Where failures are surfaced.
    let toasts: ToastCenter
    /// Which writes are already in flight.
    ///
    /// The funnel is where this belongs rather than in the buttons: a pull request is approved
    /// from the inbox panel, the composer bar, ⌘K and a keyboard shortcut, and only the funnel
    /// sees all four. Every write below marks its key for as long as it runs, so the button that
    /// started it can go quiet — and a second press of any of the four is refused here even if
    /// the surface that raised it never looked.
    let activity: ActionActivity
    /// Called with a pull request's node id the moment a *verdict* or a *merge* the user asked
    /// for has been written to the outbox — never for a reply, a thread toggle, or a viewed flag.
    ///
    /// This is the seam the focus review session advances on (``ReviewSession``), and it is
    /// deliberately here, beside the success toast, rather than in the drain: the session
    /// follows the *user's* action. Waiting for GitHub would stall the queue on a slow network,
    /// and a session driven by `mutationSent` would move again on every retry — including hours
    /// later, when the app has come back online and nobody is reviewing anything.
    ///
    /// `nil` for every caller that is not inside a session-capable screen, which is why adding
    /// it changed no existing call site.
    var onDidQueueVerdict: (@MainActor (String) -> Void)?
    /// Usage telemetry, or `nil` whenever it may not collect (ADR 0036).
    ///
    /// Here rather than in the buttons for the reason ``activity`` is here: this is the funnel
    /// every verdict and every merge passes through, and counting at the four surfaces above it
    /// would be four places to forget. A snapshot is safe because this struct is rebuilt with the
    /// view that owns it.
    var telemetry: UsageTelemetry?
    /// Where a merge recorded here came from (ADR 0036).
    ///
    /// `.detail` for every surface a person presses; the automatic pass sets `.autoRule` on the
    /// helper it builds, the same way it sets ``announcesSuccess``. The bulk path does not use
    /// this — it records its own source directly, because it is one gesture over *n* rows.
    var mergeSource: MergeSource = .detail
    /// Whether a *successful* enqueue puts a toast on screen. Failures always do.
    ///
    /// True for everything a human asked for — the toast is the confirmation of their keystroke.
    /// False for automatic merging (ADR 0018), which announces a whole pass in one notification
    /// and records every merge in its audit log: one toast per row would put a dozen banners on
    /// screen for a pass nobody was watching, which is the sibling of the argument
    /// ``PullRequestActions/queue(_:method:)`` makes about draining once for a batch.
    var announcesSuccess = true

    /// Creates the write helper.
    /// - Parameters:
    ///   - session: The signed-in session.
    ///   - toasts: Where failures are surfaced.
    ///   - activity: Which writes are already in flight. No default: a helper built without it
    ///     would be a surface whose buttons stay clickable, which is the bug this closed.
    ///   - onDidQueueVerdict: Called after a verdict or a merge reaches the outbox.
    ///   - announcesSuccess: Whether a successful enqueue toasts. Failures always do.
    ///   - telemetry: Where allow-listed counts go, or `nil` (ADR 0036).
    ///   - mergeSource: Which surface a merge recorded here came from.
    init(
        session: SignedInSession,
        toasts: ToastCenter,
        activity: ActionActivity,
        onDidQueueVerdict: (@MainActor (String) -> Void)? = nil,
        announcesSuccess: Bool = true,
        telemetry: UsageTelemetry? = nil,
        mergeSource: MergeSource = .detail
    ) {
        self.session = session
        self.toasts = toasts
        self.activity = activity
        self.onDidQueueVerdict = onDidQueueVerdict
        self.announcesSuccess = announcesSuccess
        self.telemetry = telemetry
        self.mergeSource = mergeSource
    }

    // MARK: - Reviews

    /// Submits (or queues) a review for a pull request.
    ///
    /// An existing local draft is reused so a queued verdict never throws away inline comments
    /// the user already wrote.
    /// - Parameters:
    ///   - summary: The pull request.
    ///   - verdict: Approve, request changes, or comment.
    ///   - body: The review summary text, or `nil` from a caller that shows none, which is refused
    ///     when the saved draft has one.
    /// - Returns: `false` when GitHub would have refused the verdict, another review of this pull
    ///   request is being sent, or a saved summary was not shown, and nothing was written,
    ///   `true` in every case where the review reached the local database. Callers that hold the
    ///   text the user typed — ``ReviewModel/submit(verdict:actions:)`` and the sheet above it —
    ///   must keep it on `false`: a refusal happens *before* ``ReviewDraft`` is saved, so this is
    ///   the only signal that the summary is not on disk anywhere yet. A second call while the
    ///   first is still running is `false` for the same reason and by the same rule — nothing was
    ///   written, so the summary stays in the field.
    @discardableResult
    func submitReview(
        on summary: PullRequestSummary,
        verdict: ReviewVerdict,
        body: String? = nil
    ) async -> Bool {
        await activity.run(summary.id, .review) {
            // The one place every verdict passes through, so it is the one place that has to know
            // what GitHub will refuse.
            if let blocker = Self.refusal(of: verdict, on: summary) {
                toasts.show(
                    Toast(message: Self.blockerMessage(blocker, slug: summary.slug), kind: .warning)
                )
                return false
            }
            // One review per pull request at a time. One that still waits is replaced below, so a
            // verdict can be corrected until it leaves; beside one being sent, a second one would
            // be posted as well.
            if await session.isSendingReview(for: summary.id) {
                toasts.info(String(localized: "A review of \(summary.slug) is already on its way."))
                return false
            }
            do {
                let existing = try await session.database.fetchDraft(prID: summary.id)
                // A verdict from a list shows no text, and a half-written summary is saved as soon
                // as the submit sheet closes: posting that unseen is not this button's to do.
                if body == nil, let existing, existing.hasSummary {
                    toasts.info(String(localized: "\(summary.slug) has a review summary you have not sent. Open the review to send or clear it."))
                    return false
                }
                let draft = ReviewDraft.verdict(
                    verdict,
                    on: summary,
                    existing: existing,
                    body: body
                )
                // GitHub answers 422 to `REQUEST_CHANGES` without a summary. Refused here, where
                // every verdict passes, rather than only by the buttons that know to open the
                // composer — a caller that forgot once queued a review that could only fail.
                if verdict == .requestChanges, !draft.hasSummary {
                    toasts.show(Toast(
                        message: String(localized: "Requesting changes needs a summary. Write one in the submit sheet."),
                        kind: .warning
                    ))
                    return false
                }
                try await session.database.saveDraft(draft)
                let outcome = try await enqueue(
                    .submitReview(draft),
                    on: summary,
                    replacingPending: { $0.reviewDraft != nil }
                )
                announce(outcome, of: .review(verdict), on: summary)
                onDidQueueVerdict?(summary.id)
                // Beside that seam and for its reason: the review has reached the outbox, which
                // is what "submitted" means here — waiting for GitHub would count retries
                // (ADR 0036).
                telemetry?.record(
                    .reviewSubmitted(
                        kind: Self.telemetryKind(verdict),
                        inlineComments: CountBucket(count: draft.comments.count)
                    )
                )
            } catch {
                toasts.failure(error, context: String(localized: "Could not queue the review"))
            }
            // `true` even after a local write failure, and deliberately: whichever of the two
            // writes threw, ``ReviewDraft/verdict(_:on:existing:body:at:)`` was built from the
            // text and a saved draft is restored by ``ReviewModel``'s draft observation. Only the
            // refusal above returns before anything has been written at all.
            return true
        } ?? false
    }

    /// Replies to an existing review comment.
    /// - Parameters:
    ///   - summary: The pull request.
    ///   - commentDatabaseID: The REST database id of the comment being replied to.
    ///   - body: The reply text.
    /// - Returns: What became of the row, or `nil` when nothing was written — a reply already on
    ///   its way, or a local write that failed.
    @discardableResult
    func reply(
        on summary: PullRequestSummary,
        commentDatabaseID: Int,
        body: String
    ) async -> OutboxWriteOutcome? {
        await activity.run(summary.id, .reply) {
            await queue(
                .replyToComment(commentDatabaseID: commentDatabaseID, body: body),
                on: summary,
                as: .reply,
                failureContext: String(localized: "Could not queue the reply")
            )
        } ?? nil
    }

    /// Posts one inline comment on its own, outside the pending review: GitHub's *Comment* beside
    /// *Start a review*. Pinned to the head the reviewer is reading.
    /// - Parameters:
    ///   - comment: Where the comment is anchored, and what it says.
    ///   - summary: The pull request.
    /// - Returns: Whether the comment is on its way — sent or queued. `false` when it could not be
    ///   queued or GitHub refused it, so the composer can stay open with the text still in it.
    func addReviewComment(_ comment: DraftComment, on summary: PullRequestSummary) async -> Bool {
        let outcome = await activity.run(summary.id, .reply) {
            await queue(
                .addReviewComment(comment, commitOid: summary.headRefOid),
                on: summary,
                as: .comment,
                failureContext: String(localized: "Could not queue the comment")
            )
        } ?? nil
        switch outcome {
        case .sent?, .queued?, .parked?: return true
        case .failed?, nil: return false
        }
    }

    /// Resolves or unresolves a review thread.
    /// - Parameters:
    ///   - summary: The pull request.
    ///   - threadID: The thread's GraphQL node id.
    ///   - resolved: The state to move to.
    func setThread(on summary: PullRequestSummary, threadID: String, resolved: Bool) async {
        // Keyed by the *thread*, not the pull request: a card can show a dozen conversations,
        // and resolving one of them is no reason for the other eleven buttons to report a write.
        await activity.run(threadID, .thread) {
            await queue(
                resolved ? .resolveThread(threadID: threadID) : .unresolveThread(threadID: threadID),
                on: summary,
                as: .thread(resolved: resolved),
                failureContext: String(localized: "Could not update the thread")
            )
        }
    }

    // MARK: - Conversation

    /// Posts a comment on the pull request's conversation.
    ///
    /// The conversation and not a review: this is GitHub's *Comment* button, which writes an
    /// issue comment. A `COMMENT` review — ``submitReview(on:verdict:body:)`` with
    /// ``ShepherdCore/ReviewVerdict/comment`` — is the other thing, and says "I looked at the
    /// diff and have no verdict"; this one says something about the pull request.
    /// - Parameters:
    ///   - summary: The pull request.
    ///   - body: The comment as Markdown source.
    /// - Returns: What became of the row, or `nil` when nothing was written — an empty body, a
    ///   comment already on its way, or a local write that failed. The conversation tab's composer
    ///   keeps its text on `nil` and on `.failed`.
    @discardableResult
    func comment(on summary: PullRequestSummary, body: String) async -> OutboxWriteOutcome? {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return await activity.run(summary.id, .comment) {
            await queue(
                .addPullRequestComment(body: trimmed),
                on: summary,
                as: .comment,
                failureContext: String(localized: "Could not queue the comment")
            )
        } ?? nil
    }

    /// Closes the pull request, with or without a comment.
    ///
    /// One row for both halves rather than a comment row and a close row, because "comment and
    /// close" is one intent: two rows could be drained by two Macs or in two sweeps, and a pull
    /// request closed by the machine whose comment was still queued is a close with its reason
    /// missing. The drain closes first and comments second, which is what makes a retry after a
    /// half-failure safe.
    ///
    /// No verdict callback: closing is not a review, so a focus session does not advance on it.
    /// - Parameters:
    ///   - summary: The pull request.
    ///   - comment: What to say while closing, or `nil` to close without a word.
    func close(_ summary: PullRequestSummary, comment: String? = nil) async {
        let trimmed = comment?.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = (trimmed?.isEmpty ?? true) ? nil : trimmed
        do {
            try await enqueueInBackground(
                .closePullRequest(comment: body),
                on: summary,
                as: .close(withComment: body != nil)
            )
        } catch {
            toasts.failure(error, context: String(localized: "Could not queue the close"))
        }
    }

    // MARK: - Reactions (ADR 0043, B)

    /// A reaction click: its row written at once, then drained, read back and announced in a task
    /// of its own.
    ///
    /// Returns once the row is on disk, not once it is sent, because a click the bar shows has to
    /// be in the outbox at once, like every write (ADR 0006): a drain can hang on a bad network for
    /// a minute, and a click waiting behind it would live only on screen. The caller runs these one
    /// after another and awaits the returned tasks beside them, so the rows are written in click
    /// order — which is the order the drain claims them in.
    ///
    /// No toast unless the row was refused: the bar already shows the click
    /// (``ReviewModel/conversationOverlay``), a reviewer may press three emojis in a row, and a toast
    /// per emoji would be noise. No ``activity`` key either, for the same three emojis.
    /// - Parameters:
    ///   - summary: The pull request the post belongs to.
    ///   - subjectID: The post's node id — the pull request's own for the description.
    ///   - content: Which reaction.
    ///   - adding: `true` to add the viewer's reaction, `false` to take it back.
    /// - Returns: The running task that settles the click's row, with what became of it; `nil` when
    ///   nothing was written because the outbox could not be read or written — toasted here.
    func react(
        on summary: PullRequestSummary,
        subjectID: String,
        content: ReactionContent,
        adding: Bool
    ) async -> Task<OutboxWriteOutcome, Never>? {
        do {
            let item = try await Self.writeReaction(
                subjectID: subjectID,
                content: content,
                adding: adding,
                on: summary,
                in: session.database
            )
            return settle(item, as: .reaction, on: summary)
        } catch {
            toasts.failure(error, context: String(localized: "Could not queue the reaction"))
            return nil
        }
    }

    /// Writes a reaction click's row, after taking out the still-waiting row it undoes.
    ///
    /// The cancel only makes sure the undone row can never land after this click: a row in a
    /// retry's backoff would otherwise be sent behind it and leave the reaction the reviewer took
    /// back. It decides nothing, so the click's own row is queued all the same. Nothing on this Mac
    /// could decide it: the stored detail lags every row still in flight or landed but not yet
    /// re-read. The cost is at most one redundant mutation and one read, and neither direction
    /// leaves a failed row unless that one read fails: GitHub answers an add of a reaction already there with success, and
    /// refuses a removal of one that is not there with the `FORBIDDEN` of a real permission
    /// refusal, which the drain tells apart by reading the post's reactions once (ADR 0043).
    ///
    /// Static, over the database alone, so the sequence it exists for runs against a real outbox
    /// in the tests.
    /// - Parameters:
    ///   - subjectID: The post's node id.
    ///   - content: Which reaction.
    ///   - adding: The click's direction.
    ///   - summary: The pull request the post belongs to.
    ///   - database: The outbox.
    /// - Returns: The click's row.
    /// - Throws: When the outbox could not be read or written.
    static func writeReaction(
        subjectID: String,
        content: ReactionContent,
        adding: Bool,
        on summary: PullRequestSummary,
        in database: DatabaseManager
    ) async throws -> OutboxItem {
        let items = try await database.allOutboxItems()
        if let undone = queuedReaction(
            undoneBy: adding,
            subjectID: subjectID,
            content: content,
            prID: summary.id,
            in: items
        ) {
            try await database.cancelPendingOutboxItem(id: undone.id)
        }
        return try await write(.react(subjectID: subjectID, content: content, adding: adding), on: summary, in: database)
    }

    /// The still-waiting row a reaction click undoes: the same post and emoji on the same pull
    /// request, the other direction, and not claimed by the drain yet. The newest, should there be
    /// two.
    /// - Parameters:
    ///   - adding: The click's direction; the row it undoes went the other way.
    ///   - subjectID: The post's node id.
    ///   - content: Which reaction.
    ///   - prID: The pull request's node id.
    ///   - items: The outbox, oldest first.
    /// - Returns: The row to cancel, or `nil` when there is none.
    static func queuedReaction(
        undoneBy adding: Bool,
        subjectID: String,
        content: ReactionContent,
        prID: String,
        in items: [OutboxItem]
    ) -> OutboxItem? {
        items.last { item in
            guard item.prID == prID, item.state == .pending,
                  case .react(let rowSubject, let rowContent, let rowAdding) = item.action
            else { return false }
            return rowSubject == subjectID && rowContent == content && rowAdding != adding
        }
    }

    // MARK: - Edits and deletes (ADR 0043, C)

    /// An edit of one of the viewer's own posts: its row written at once, then drained, read back
    /// and announced in a task of its own — ``react(on:subjectID:content:adding:)``'s shape, for its
    /// reason: the post shows the new text on the click (``ReviewModel/conversationOverlay``), so
    /// the text is on disk at once too, and survives the screen being closed before it is sent.
    ///
    /// No toast unless the row was refused: the post already says it. An edit whose row a newer
    /// edit or a delete took out of the outbox also reads back as sent — the row is gone — so a
    /// success toast could claim an edit that never went out.
    /// - Parameters:
    ///   - summary: The pull request the post belongs to.
    ///   - target: Which post.
    ///   - body: The new text, exactly as the post now shows it.
    /// - Returns: The running task that settles the row, with what became of it; `nil` when nothing
    ///   was written because the outbox could not be read or written — toasted here.
    func edit(
        on summary: PullRequestSummary,
        target: ConversationTarget,
        body: String
    ) async -> Task<OutboxWriteOutcome, Never>? {
        await persist(
            .editComment(target, body: body),
            of: target,
            on: summary,
            as: .edit,
            failureContext: String(localized: "Could not queue the edit")
        )
    }

    /// A delete of one of the viewer's own comments, written and settled like
    /// ``edit(on:target:body:)`` and silent for its reason: the comment is gone from the screen on
    /// the click. The confirmation is the caller's; nothing here asks.
    /// - Parameters:
    ///   - summary: The pull request the comment belongs to.
    ///   - target: Which comment — one of the two kinds GitHub deletes.
    /// - Returns: The running task that settles the row; `nil` when nothing was written — toasted
    ///   here.
    func delete(
        on summary: PullRequestSummary,
        target: ConversationTarget
    ) async -> Task<OutboxWriteOutcome, Never>? {
        await persist(
            .deleteComment(target),
            of: target,
            on: summary,
            as: .delete,
            failureContext: String(localized: "Could not queue the delete")
        )
    }

    /// Writes an edit's or a delete's row (``write(_:replacingEditsOf:on:in:)``) and settles it, or
    /// toasts why it could not be written.
    private func persist(
        _ action: OutboxAction,
        of target: ConversationTarget,
        on summary: PullRequestSummary,
        as kind: WriteKind,
        failureContext: String
    ) async -> Task<OutboxWriteOutcome, Never>? {
        do {
            let item = try await Self.write(action, replacingEditsOf: target, on: summary, in: session.database)
            return settle(item, as: kind, on: summary)
        } catch {
            toasts.failure(error, context: failureContext)
            return nil
        }
    }

    /// Writes an edit's or a delete's row, taking out every edit of the same post still waiting in
    /// the outbox in the same transaction.
    ///
    /// A delete makes a waiting edit pointless, and a newer edit makes an older one wrong: an older
    /// edit in a retry's backoff would be sent after the newer one and put back the text the
    /// reviewer replaced. Taking it out is what lets the last word win. A row the drain already
    /// holds is in flight and is left alone, since the store only replaces waiting rows: it may
    /// already be on GitHub. Should it fail and wait out a backoff, the new row would be sent first; the drain
    /// takes it out then, when it sends the new row (`SyncEngine`'s `isSuperseded`). Static, over the
    /// database alone, so the sequence runs against a real outbox in the tests.
    /// - Parameters:
    ///   - action: The edit or the delete.
    ///   - target: The post it is about.
    ///   - summary: The pull request the post belongs to.
    ///   - database: The outbox.
    /// - Returns: The new row.
    /// - Throws: When the outbox could not be read or written.
    static func write(
        _ action: OutboxAction,
        replacingEditsOf target: ConversationTarget,
        on summary: PullRequestSummary,
        in database: DatabaseManager
    ) async throws -> OutboxItem {
        try await write(action, on: summary, in: database, replacingPending: isEdit(of: target))
    }

    /// Whether a row is an edit of one post — what an edit or a delete of it replaces while the
    /// row waits. Every such row: there can be several, one per *Update comment* while offline.
    /// - Parameter target: The post.
    static func isEdit(of target: ConversationTarget) -> @Sendable (OutboxAction) -> Bool {
        { action in
            if case .editComment(target, _) = action { true } else { false }
        }
    }

    // MARK: - Merge

    /// Merges a pull request.
    /// - Parameters:
    ///   - summary: The pull request.
    ///   - method: Merge, squash or rebase.
    ///   - deletesHeadBranch: Whether to delete the head branch once the merge has landed
    ///     (ADR 0005's 2026-09-05 amendment). Defaults to `false`, which is what the automatic
    ///     rules get: ADR 0018 lets a rule *record* a decision a human made, and a deletion
    ///     nobody ticked would be a wider decision than the approval it stands on.
    /// - Returns: Whether a row reached the outbox. `false` when the merge was refused before
    ///   anything was written — a blocker, a merge already on its way, a second press while the
    ///   first runs, a local write error. Only a merge series reads it (ADR 0041): an entry
    ///   waiting for a row that was never written would wait for ever.
    @discardableResult
    func merge(
        _ summary: PullRequestSummary,
        method: MergeMethod,
        deletesHeadBranch: Bool = false
    ) async -> Bool {
        await activity.run(summary.id, .merge) { () async -> Bool in
            // Same refusal, before the row is written rather than after the drain has been told
            // "Pull Request is still a draft" — the outbox was carrying exactly that failure.
            if let blocker = summary.mergeBlocker {
                toasts.show(
                    Toast(message: Self.blockerMessage(blocker, slug: summary.slug), kind: .warning)
                )
                return false
            }
            // One merge per pull request. The sheet, the `m` key, the inbox's bulk action and the
            // automatic rules all end here, so this is the one place a second merge behind a
            // queued or a landed one can be refused — before it is written, rather than after
            // GitHub has turned it into a failed row with a Retry button that can never succeed.
            if await session.hasMergeOnItsWay(for: summary.id) {
                toasts.show(
                    Toast(
                        message: String(localized: "A merge of \(summary.slug) is already on its way."),
                        kind: .info
                    )
                )
                return false
            }
            do {
                try await enqueueInBackground(
                    .merge(
                        method: method.rawValue,
                        expectedHeadOid: summary.headRefOid,
                        deletesHeadBranch: deletesHeadBranch
                    ),
                    on: summary,
                    as: .merge
                )
                onDidQueueVerdict?(summary.id)
                telemetry?.record(
                    .pullRequestMerged(method: Self.telemetryMethod(method), source: mergeSource)
                )
                return true
            } catch {
                toasts.failure(error, context: String(localized: "Could not queue the merge"))
                return false
            }
        } ?? false
    }

    /// Brings a pull request's branch up to date with its base: GitHub's *Update branch*
    /// (ADR 0041).
    ///
    /// Only a merge series calls this, for a pull request that fell behind while the one before
    /// it was merged. Pinned to the summary's head exactly like a merge — the drain sends it as
    /// `expected_head_sha`, and a head that moved in between parks the row instead of updating a
    /// commit nobody saw. No success toast whatever ``announcesSuccess`` says: the update is a
    /// step of the series, whose chip shows it; a refusal still toasts, like every refusal.
    /// - Parameter summary: The pull request, at the head the series pinned.
    /// - Returns: Whether a row reached the outbox.
    @discardableResult
    func updateBranch(_ summary: PullRequestSummary) async -> Bool {
        await activity.run(summary.id, .updateBranch) { () async -> Bool in
            do {
                let outcome = try await enqueue(
                    .updateBranch(expectedHeadOid: summary.headRefOid),
                    on: summary
                )
                switch outcome {
                case .sent, .queued:
                    break
                case .parked, .failed:
                    announce(outcome, of: .updateBranch, on: summary)
                }
                return true
            } catch {
                toasts.failure(error, context: String(localized: "Could not queue the branch update"))
                return false
            }
        } ?? false
    }

    // MARK: - Bulk triage (ADR 0015)

    /// What queueing a bulk-triage plan actually did, so the caller can say something true.
    struct BulkTriageOutcome: Sendable, Equatable {
        /// How many pull requests got at least one row into the outbox.
        var queuedPullRequests = 0
        /// How many outbox rows that amounted to (a merge behind an approval counts twice).
        var queuedWrites = 0
        /// How many selected pull requests the plan left out.
        var skipped = 0
        /// The pull requests whose rows could not be written locally, as `owner/repo#n`.
        var failed: [String] = []
    }

    /// Queues a whole bulk-triage plan through the ordinary outbox.
    ///
    /// There is no bulk endpoint and Shepherd invents none: a plan becomes *n* ordinary outbox
    /// rows, which is what gives every one of them the retry, offline and staleness behaviour a
    /// single approval has (ADR 0006, ADR 0015). The drain runs once at the end rather than per
    /// row, and so does the *write*: the whole batch is one transaction
    /// (``ShepherdPersistence/DatabaseManager/saveBulkTriage(writes:)``), so twenty approvals
    /// cost one commit and one drain instead of forty and twenty. Webhooks need nothing here —
    /// they hang off `mutationSent`, after each row really reached GitHub (ADR 0012).
    /// - Parameters:
    ///   - plan: The confirmed plan.
    ///   - method: The merge method for whatever the plan merges.
    /// - Returns: What was queued, for the summary toast. An empty outcome when a run was
    ///   already in flight: nothing was written, so there is nothing to report.
    @discardableResult
    func queue(_ plan: BulkTriagePlan, method: MergeMethod) async -> BulkTriageOutcome {
        // Keyed `"bulk"` rather than per pull request, because that is what a second click would
        // duplicate: the plan is one gesture over *n* rows, and two runs of it are 2n rows.
        await activity.run("bulk", .bulk) {
            var outcome = BulkTriageOutcome(skipped: plan.skipped.count)
            let planned = plan.writes(
                mergeMethod: method.rawValue,
                existingDrafts: await existingDrafts(for: plan)
            )
            let writes = Self.sendable(
                planned,
                outbox: (try? await session.database.allOutboxItems()) ?? [],
                merged: session.mergedPullRequestIDs
            )
            outcome.skipped += Set(planned.map(\.item.prID)).subtracting(writes.map(\.item.prID)).count
            guard !writes.isEmpty else {
                toasts.info(
                    String(localized: "Nothing to queue — every selected pull request was skipped.")
                )
                return outcome
            }
            do {
                // Every draft and every row in one transaction, each draft still written before
                // the row that carries it. A local write failure is a broken database rather than
                // one unlucky pull request, so the batch is all or nothing: better a run the user
                // can retry whole than an approval queued without the merge meant to follow it.
                try await session.database.saveBulkTriage(writes: writes)
                outcome.queuedWrites = writes.count
                outcome.queuedPullRequests = Set(writes.map(\.item.prID)).count
            } catch {
                // Reported in the plan's order, not a set's, so the message is reproducible.
                outcome.failed = plan.eligible.map(\.pullRequest.slug)
            }

            await session.drainOutbox()
            report(outcome, action: plan.action)
            // One event for the gesture, and one merge event per row it merged — the same two
            // questions the single-row path answers, asked of a batch (ADR 0036).
            telemetry?.record(
                .bulkTriagePerformed(
                    action: Self.telemetryTriageAction(plan.action),
                    size: CountBucket(count: outcome.queuedPullRequests)
                )
            )
            if plan.action.includesMerge {
                for write in writes where write.item.action.kind == "merge" {
                    telemetry?.record(
                        .pullRequestMerged(method: Self.telemetryMethod(method), source: .bulk)
                    )
                }
            }
            return outcome
        } ?? BulkTriageOutcome()
    }

    /// The planned writes without the reviews and merges already pending, being sent, or — a merge —
    /// confirmed: the single-row path's refusals, for a batch.
    ///
    /// A pull request whose saved review summary nobody was shown is left out whole, and so is one
    /// with a review on its way that is not an approval of the same commit: its merge was meant to
    /// follow this run's approval.
    /// - Parameters:
    ///   - writes: What the plan would queue.
    ///   - outbox: Every row in the outbox.
    ///   - merged: ``SignedInSession/mergedPullRequestIDs``.
    static func sendable(
        _ writes: [BulkTriageWrite],
        outbox: [OutboxItem],
        merged: Set<String>
    ) -> [BulkTriageWrite] {
        let heldBack = Set(
            writes.filter { $0.item.action.reviewDraft?.hasSummary == true }.map(\.item.prID)
                + outbox.filter { row in
                    guard row.isOnItsWay, let review = row.action.reviewDraft else { return false }
                    return review.verdict != .approve || writes.contains {
                        $0.item.prID == row.prID && $0.item.action.pinnedHeadOid != review.basedOnHeadOid
                    }
                }.map(\.prID)
        )
        return writes.filter { write in
            let kind = write.item.action.kind
            let prID = write.item.prID
            if heldBack.contains(prID) { return false }
            if kind == "merge", merged.contains(prID) { return false }
            return !outbox.contains { $0.isOnItsWay(kind, for: prID) }
        }
    }

    /// The drafts already on disk for the plan's eligible pull requests.
    ///
    /// Read up front, and in one query, so a bulk approval reuses inline comments the user wrote
    /// earlier instead of replacing the draft that holds them.
    ///
    /// A read failure yields no drafts rather than an error: the plan is still queueable, it
    /// simply cannot reuse anything, which is what would have happened for an absent draft too.
    /// Reduces a verdict to the value the allow-list knows.
    static func telemetryKind(_ verdict: ReviewVerdict) -> ReviewKind {
        switch verdict {
        case .approve: return .approve
        case .requestChanges: return .requestChanges
        case .comment: return .comment
        }
    }

    /// Reduces a merge method to the value the allow-list knows.
    ///
    /// A `switch` rather than `MergeMethodChoice(rawValue:)`: the raw values match today, and this
    /// is the line that would stop compiling rather than silently widening the payload if GitHubKit
    /// ever gained a fourth method (ADR 0036).
    static func telemetryMethod(_ method: MergeMethod) -> MergeMethodChoice {
        switch method {
        case .merge: return .merge
        case .squash: return .squash
        case .rebase: return .rebase
        }
    }

    /// Reduces a bulk-triage action to the value the allow-list knows.
    static func telemetryTriageAction(_ action: BulkTriageAction) -> TriageAction {
        switch action {
        case .approve: return .approve
        case .approveAndMerge: return .approveAndMerge
        case .merge: return .merge
        }
    }

    private func existingDrafts(for plan: BulkTriagePlan) async -> [String: ReviewDraft] {
        let ids = plan.eligible.map(\.id)
        return (try? await session.database.fetchDrafts(prIDs: ids)) ?? [:]
    }

    private func report(_ outcome: BulkTriageOutcome, action: BulkTriageAction) {
        if outcome.queuedPullRequests > 0 {
            let count = outcome.queuedPullRequests
            let suffix = outcome.skipped > 0
                ? String(localized: " · \(outcome.skipped) skipped")
                : ""
            switch action {
            case .approve:
                toasts.success(String(localized: "Queued \(count) approvals\(suffix)."))
            case .approveAndMerge:
                toasts.success(String(localized: "Queued \(count) approvals and merges\(suffix)."))
            case .merge:
                toasts.success(String(localized: "Queued \(count) merges\(suffix)."))
            }
        }
        guard !outcome.failed.isEmpty else { return }
        toasts.show(
            Toast(
                message: String(
                    localized: "Could not queue \(outcome.failed.count) of them: \(outcome.failed.joined(separator: ", "))"
                ),
                kind: .failure,
                duration: 8
            )
        )
    }

    /// Takes a pull request out of draft state.
    /// - Parameter summary: The pull request.
    func markReadyForReview(_ summary: PullRequestSummary) async {
        await activity.run(summary.id, .readyForReview) {
            do {
                let outcome = try await enqueue(.markReadyForReview, on: summary)
                announce(outcome, of: .readyForReview, on: summary)
            } catch {
                toasts.failure(
                    error,
                    context: String(localized: "Could not update the pull request")
                )
            }
        }
    }

    // MARK: - Local conveniences

    /// Opens the pull request on github.com — in the GitHub app when it claims the link.
    /// - Parameter summary: The pull request.
    func openOnGitHub(_ summary: PullRequestSummary) {
        PlatformServices.open(AppConfig.pullRequestURL(for: summary))
    }

    /// Copies the head branch name to the pasteboard.
    /// - Parameter summary: The pull request.
    func copyBranch(_ summary: PullRequestSummary) {
        PlatformServices.copyToPasteboard(summary.headRefName)
        toasts.info(String(localized: "Copied \(summary.headRefName)"))
    }

    /// Marks a file viewed (or not) for the current head commit, here and on GitHub.
    ///
    /// The local decision is the record and is written first; GitHub's *Viewed* checkbox is a
    /// copy sent through the outbox afterwards, drained in the background and never announced — a
    /// reviewer pressing `a` down twenty files gets no toasts, and a token that may not write
    /// keeps the decisions on this Mac only (ADR 0028, 2026-11-19 amendment).
    ///
    /// Not inside ``activity``: keyed on the pull request, it refused the next press while the
    /// last one was still being written, and `a` down a list of files lost ticks. Nothing needs
    /// the guard — each press stores its own decision with the moment it was made, so presses
    /// land in order, and the row sends whatever decision is stored when it goes out.
    /// - Parameters:
    ///   - file: The file, as it was shown.
    ///   - headRefOid: The head commit the shown files belong to, which is not always the
    ///     summary's (``ShepherdCore/PullRequestDetail/filesHeadRefOid``).
    ///   - summary: The pull request.
    ///   - isViewed: The new state.
    /// - Returns: Whether the decision was stored — `false` when the write failed (toasted here).
    ///   The caller takes its optimistic tick back on `false`.
    @discardableResult
    func setFileViewed(
        _ file: ChangedFile,
        headRefOid: String,
        on summary: PullRequestSummary,
        isViewed: Bool
    ) async -> Bool {
        do {
            // `decidedAt` defaults to now, taken here on the main actor in press order.
            try await session.database.setFileViewed(
                prID: summary.id,
                path: file.path,
                headRefOid: headRefOid,
                blobSha: file.blobSha,
                isViewed: isViewed
            )
        } catch {
            toasts.failure(error, context: String(localized: "Could not save the viewed state"))
            return false
        }
        do {
            try await Self.writeFileViewed(path: file.path, viewed: isViewed, on: summary, in: session.database)
            let session = self.session
            Task { await session.drainOutbox() }
        } catch {
            // A row that could not be written costs GitHub's copy only, so it is not news.
        }
        return true
    }

    /// Writes a viewed toggle's row, taking out any still-waiting row for the same file in the
    /// same transaction.
    ///
    /// Only one row per file needs to wait: the drain sends the decision stored when the row
    /// goes out, not the one it was queued with, so `v` pressed three times offline sends one
    /// mutation, not three. Static, over the database alone, like
    /// ``write(_:replacingEditsOf:on:in:)``.
    /// - Parameters:
    ///   - path: The file path.
    ///   - viewed: The new state.
    ///   - summary: The pull request.
    ///   - database: The outbox.
    /// - Returns: The row.
    /// - Throws: When the outbox could not be written.
    @discardableResult
    static func writeFileViewed(
        path: String,
        viewed: Bool,
        on summary: PullRequestSummary,
        in database: DatabaseManager
    ) async throws -> OutboxItem {
        try await write(.setFileViewed(path: path, viewed: viewed), on: summary, in: database) { action in
            if case .setFileViewed(path, _) = action { true } else { false }
        }
    }

    // MARK: - What the user asked for

    /// Which write a toast is about, in the terms the user pressed a button in.
    ///
    /// A small enum of its own rather than the ``ShepherdCore/OutboxAction`` the row carries: the
    /// sentence is about what the *person* asked for, and two actions the outbox barely tells
    /// apart — resolving a thread and reopening one — are two different pieces of news.
    enum WriteKind: Sendable, Hashable {
        /// A review verdict.
        case review(ReviewVerdict)
        /// A reply to an existing review comment.
        case reply
        /// A review thread resolved (`true`) or reopened (`false`).
        case thread(resolved: Bool)
        /// A merge.
        case merge
        /// Taking the pull request out of draft state.
        case readyForReview
        /// A comment on the pull request's conversation.
        case comment
        /// Closing the pull request, with or without a comment.
        case close(withComment: Bool)
        /// Bringing the head branch up to date with its base (a merge series' step, ADR 0041).
        case updateBranch
        /// The viewer's reaction on a post, added or taken back (ADR 0043, B).
        case reaction
        /// The text of one of the viewer's own posts replaced (ADR 0043, C).
        case edit
        /// One of the viewer's own comments deleted (ADR 0043, C).
        case delete
    }

    /// Why this verdict would be refused on this pull request, or `nil` when it would not.
    ///
    /// A plain comment is exempt from everything: `COMMENT` on your own pull request is accepted,
    /// and only `APPROVE` and `REQUEST_CHANGES` come back as a 422. Pure and `static` so the one
    /// rule the funnel turns on can be asserted without a ``SignedInSession``.
    /// - Parameters:
    ///   - verdict: What the user asked for.
    ///   - summary: The pull request it targets.
    /// - Returns: The blocker, or `nil` when the verdict may be written.
    static func refusal(
        of verdict: ReviewVerdict,
        on summary: PullRequestSummary
    ) -> ReviewActionBlocker? {
        guard verdict != .comment else { return nil }
        return summary.verdictBlocker
    }

    /// What to tell a user whose click GitHub would have refused.
    ///
    /// `static` and pure for the reason the outcome wording below is: the sentence is the whole
    /// of what this path produces, and the app's tests cannot build a ``SignedInSession``. Each
    /// surface that greys a button out uses it as the button's tooltip, so the explanation the
    /// user hovers and the toast they would have got are the same sentence.
    /// - Parameters:
    ///   - blocker: What GitHub would refuse.
    ///   - slug: The pull request, as `owner/repo#123`.
    /// - Returns: One sentence naming the pull request and the way out of it.
    nonisolated static func blockerMessage(_ blocker: ReviewActionBlocker, slug: String) -> String {
        switch blocker {
        case .draft:
            return String(
                localized: "\(slug) is still a draft — GitHub refuses the merge until it is marked ready for review."
            )
        case .conflicting:
            return String(localized: "\(slug) has conflicts with its base branch. Resolve them first.")
        case .ownPullRequest:
            return String(
                localized: "GitHub does not accept an approve or request changes on your own pull request (\(slug))."
            )
        case .outdatedFiles:
            // "May be": the head they were fetched for can also simply be unknown.
            return String(
                localized: "The files shown for \(slug) may be from an older commit. Reload the pull request to review or merge it."
            )
        }
    }

    /// A button's tooltip: why GitHub would refuse it, or what it usually says.
    ///
    /// Four surfaces greyed a button out and each wrote the same two lines — "is there a blocker,
    /// then ``blockerMessage(_:slug:)``, otherwise the shortcut" — around the inbox panel's
    /// buttons, the review composer's verdicts, the submit sheet and the review header's Merge.
    /// One function, because the rule is one rule: a dark button whose reason lives only in a
    /// toast the user never triggers explains nothing, and a tooltip that falls back to its
    /// shortcut is what makes hovering worth doing on a button that *is* live.
    /// - Parameters:
    ///   - blocker: What GitHub would refuse, or `nil` when it would refuse nothing.
    ///   - summary: The pull request the button acts on, for the slug the sentence names.
    ///   - otherwise: The tooltip for a button that is live.
    /// - Returns: The tooltip text.
    static func help(
        for blocker: ReviewActionBlocker?,
        on summary: PullRequestSummary,
        otherwise: String
    ) -> String {
        guard let blocker else { return otherwise }
        return blockerMessage(blocker, slug: summary.slug)
    }

    /// The toast an outcome deserves, or `nil` when that outcome is announced elsewhere.
    ///
    /// `static` and pure so the wording can be asserted on its own. The app's tests cannot build
    /// a ``SignedInSession`` — it wants the Keychain and the real database file — and the wording
    /// is the whole point of this path, so it is written where a test can reach it.
    /// - Parameters:
    ///   - outcome: What the drain did with the row.
    ///   - write: What the user asked for.
    ///   - slug: The pull request, as `owner/repo#123`.
    /// - Returns: The toast to show, or `nil` when nothing is to be said here.
    static func announcement(
        for outcome: OutboxWriteOutcome,
        of write: WriteKind,
        slug: String
    ) -> Toast? {
        switch outcome {
        case .sent:
            guard let message = sentMessage(write, slug: slug) else { return nil }
            return Toast(message: message, kind: .success)
        case .queued:
            guard let message = queuedMessage(write, slug: slug) else { return nil }
            return Toast(message: message, kind: .success)
        case .parked:
            // A warning rather than a failure, because nothing is lost: the draft is still on
            // disk, and the alert, the pull request's panel and the toolbar's unsent list all
            // offer Send anyway and Discard (ADR 0006's 2026-10-29 amendment). The reason the row
            // carries is not shown — it names two commit SHAs, and "the pull request changed" is
            // the part a person acts on.
            return Toast(message: parkedMessage(write, slug: slug), kind: .warning, duration: 8)
        case .failed(let reason):
            let sentence = failedMessage(write, slug: slug)
            // The shape ``ToastCenter/failure(_:context:)`` builds, for its reason: what GitHub
            // or the drain said is one sentence from somewhere else — localised by `enqueue`
            // when the row kept its typed error, GitHub's own words inside it either way — so it
            // is appended after this one rather than interpolated into it.
            return Toast(
                message: reason.map { "\(sentence): \($0)" } ?? sentence,
                kind: .failure,
                duration: 8
            )
        }
    }

    /// What to say about a write that actually reached GitHub.
    private static func sentMessage(_ write: WriteKind, slug: String) -> String? {
        switch write {
        case .review(.approve):
            return String(localized: "Approved \(slug).")
        case .review(.requestChanges):
            return String(localized: "Requested changes on \(slug).")
        case .review(.comment):
            return String(localized: "Commented on \(slug).")
        case .reply:
            return String(localized: "Reply sent.")
        case .thread(let resolved):
            return resolved
                ? String(localized: "Thread resolved.")
                : String(localized: "Thread reopened.")
        case .merge:
            // Said once, from the other end: a merge that lands is announced by
            // `AppEnvironment.handle(_:)` off ``ShepherdSync/SyncEvent/mutationSent(_:)``, which
            // is also the only thing that can announce a merge a *later* drain sent. Saying it
            // here as well would put two toasts on screen for one merge.
            return nil
        case .readyForReview:
            return String(localized: "Marked ready for review.")
        case .comment:
            return String(localized: "Comment posted on \(slug).")
        case .close(let withComment):
            return withComment
                ? String(localized: "Commented and closed \(slug).")
                : String(localized: "Closed \(slug).")
        case .updateBranch:
            return String(localized: "Updated the branch of \(slug).")
        case .reaction:
            // The bar says it: the capsule changed on the click.
            return nil
        case .edit, .delete:
            // The post says it: it shows the new text, or is gone, since the click. A row a newer
            // edit or a delete took out reads back as sent too, so this would also claim an edit
            // that never went out.
            return nil
        }
    }

    /// What to say about a write that is on disk but has not landed yet, or `nil` when the
    /// screen already shows it.
    ///
    /// Not a failure and not a lie: an offline approval, a backoff or a drain that is still
    /// running is the ordinary local-first promise (ADR 0006), and the queue keeps it.
    private static func queuedMessage(_ write: WriteKind, slug: String) -> String? {
        switch write {
        case .review(.approve):
            return String(localized: "Approval queued for \(slug).")
        case .review(.requestChanges):
            return String(localized: "Change request queued for \(slug).")
        case .review(.comment):
            return String(localized: "Review comment queued for \(slug).")
        case .reply:
            return String(localized: "Reply queued.")
        case .thread:
            // One sentence for both directions: which way the toggle went is on screen behind
            // the toast, and "queued" is the whole of what this adds to it.
            return String(localized: "Thread update queued.")
        case .merge:
            return String(localized: "Merge queued for \(slug).")
        case .readyForReview:
            return String(localized: "Ready for review queued.")
        case .comment:
            return String(localized: "Comment queued for \(slug).")
        case .close:
            // One sentence for both, and it names the close rather than the comment: the close
            // is the part that changes what the pull request *is*, and the comment goes with it
            // in the same row either way.
            return String(localized: "Close queued for \(slug).")
        case .updateBranch:
            return String(localized: "Branch update queued for \(slug).")
        case .reaction:
            // While the screen is open the click stays on the bar until it is sent, which is the
            // whole of what a toast would add.
            return nil
        case .edit, .delete:
            // The same for the post: while the screen is open it shows the edit or the delete
            // until GitHub has it.
            return nil
        }
    }

    /// What to say about a write the drain parked because the pull request moved on.
    private static func parkedMessage(_ write: WriteKind, slug: String) -> String {
        switch write {
        case .review:
            return String(
                localized: "Review parked — \(slug) got new commits since you wrote it. Send it anyway or discard it."
            )
        case .merge:
            return String(
                localized: "Merge parked — \(slug) got new commits. Look at them, then merge again."
            )
        case .updateBranch:
            // A series handles its own parked update and skips the entry
            // (``MergeSeriesCoordinator/handlesConflict(_:)``).
            return String(localized: "Branch update parked — \(slug) changed since the series started.")
        case .comment, .close, .reply, .thread, .readyForReview, .reaction, .edit, .delete:
            // Nothing parks these today — only a review draft, a merge and a branch update are
            // checked against the head commit — but the outcome is read off the queue rather than
            // guessed, so the sentence exists for the day the drain learns to park one of them.
            return String(localized: "Parked — \(slug) changed since you started.")
        }
    }

    /// What to say about a write the drain gave up on. No full stop: a reason is appended.
    private static func failedMessage(_ write: WriteKind, slug: String) -> String {
        switch write {
        case .review:
            return String(localized: "Could not send the review for \(slug)")
        case .reply:
            return String(localized: "Could not send the reply to \(slug)")
        case .thread:
            return String(localized: "Could not update the thread on \(slug)")
        case .merge:
            return String(localized: "Could not merge \(slug)")
        case .readyForReview:
            return String(localized: "Could not mark \(slug) ready for review")
        case .comment:
            return String(localized: "Could not comment on \(slug)")
        case .close:
            return String(localized: "Could not close \(slug)")
        case .updateBranch:
            return String(localized: "Could not update the branch of \(slug)")
        case .reaction:
            // Says what the screen did about it: the caller takes the click back off the bar.
            return String(localized: "Could not change your reaction on \(slug) — it is back as it was")
        case .edit:
            // No word on what the post shows: an edit queued behind this one may be on it by now.
            // Otherwise the caller takes this one off it and puts its text into the editor again.
            return String(localized: "Could not edit your post on \(slug)")
        case .delete:
            return String(localized: "Could not delete your comment on \(slug) — it is back")
        }
    }

    // MARK: - Plumbing

    /// Shows the toast the outcome deserves.
    ///
    /// ``announcesSuccess`` gates the two outcomes that are merely the queue doing its job —
    /// sent and still queued — and never the two that need somebody: a pass nobody watched
    /// (ADR 0018) still has to say when its write was parked or refused, which is exactly what
    /// that property has always claimed.
    /// - Parameters:
    ///   - outcome: What the drain did with the row.
    ///   - write: What the user asked for.
    ///   - summary: The pull request it targeted.
    private func announce(
        _ outcome: OutboxWriteOutcome,
        of write: WriteKind,
        on summary: PullRequestSummary
    ) {
        switch outcome {
        case .sent, .queued:
            guard announcesSuccess else { return }
        case .parked, .failed:
            break
        }
        guard let toast = Self.announcement(for: outcome, of: write, slug: summary.slug) else {
            return
        }
        toasts.show(toast)
    }

    /// ``enqueue(_:on:)`` with its toasts: the outcome announced, or the local write's failure
    /// said in `failureContext`'s words. The body every write that waits for its outcome shares;
    /// each keeps its own ``activity`` key and guards in front of it.
    /// - Parameters:
    ///   - action: The mutation.
    ///   - summary: The pull request it targets.
    ///   - write: What the user asked for, for the toast.
    ///   - failureContext: What the toast says when the row could not be written at all.
    /// - Returns: What became of the row, or `nil` when it could not be written.
    private func queue(
        _ action: OutboxAction,
        on summary: PullRequestSummary,
        as write: WriteKind,
        failureContext: String
    ) async -> OutboxWriteOutcome? {
        do {
            let outcome = try await enqueue(action, on: summary)
            announce(outcome, of: write, on: summary)
            return outcome
        } catch {
            toasts.failure(error, context: failureContext)
            return nil
        }
    }

    /// Writes one row and waits for the drain to say what became of it
    /// (``drainAndReadBack(_:)``).
    /// - Parameters:
    ///   - action: The mutation.
    ///   - summary: The pull request it targets.
    /// - Returns: What became of the row.
    /// - Throws: When the local write fails — the one failure that is not an outcome, because
    ///   nothing was queued at all.
    private func enqueue(
        _ action: OutboxAction,
        on summary: PullRequestSummary,
        replacingPending replaces: @escaping @Sendable (OutboxAction) -> Bool = { _ in false }
    ) async throws -> OutboxWriteOutcome {
        let item = try await Self.write(action, on: summary, in: session.database, replacingPending: replaces)
        return await drainAndReadBack(item)
    }

    /// ``enqueue(_:on:)`` without the wait: the row is written, and the drain and the toast for
    /// whatever became of it follow in the background.
    ///
    /// For the two writes a reviewer is *finished* with once they press the button — a merge and
    /// a close. Waiting for GitHub kept the merge sheet up for the whole round trip (seconds, and
    /// three polls more for a stack), when the row on disk is already the promise ADR 0006 makes.
    /// The row's chip shows the write in flight meanwhile, and a refusal still toasts.
    /// - Parameters:
    ///   - action: The mutation.
    ///   - summary: The pull request it targets.
    ///   - kind: What the user asked for, for the toast.
    /// - Throws: When the local write fails — then nothing was queued, and the caller says so.
    private func enqueueInBackground(
        _ action: OutboxAction,
        on summary: PullRequestSummary,
        as kind: WriteKind
    ) async throws {
        let item = try await Self.write(action, on: summary, in: session.database)
        settle(item, as: kind, on: summary)
    }

    /// Drains, reads back what became of the row (``drainAndReadBack(_:)``) and announces it, in a
    /// task of its own: for a write whose row is on disk and whose caller does not wait for GitHub
    /// — ``enqueueInBackground(_:on:as:)``'s, a reaction click's, an edit's and a delete's.
    /// - Parameters:
    ///   - item: The row just written.
    ///   - kind: What the user asked for, for the toast.
    ///   - summary: The pull request it targets.
    /// - Returns: The task, already running, with what became of the row.
    @discardableResult
    private func settle(
        _ item: OutboxItem,
        as kind: WriteKind,
        on summary: PullRequestSummary
    ) -> Task<OutboxWriteOutcome, Never> {
        Task {
            let outcome = await drainAndReadBack(item)
            announce(outcome, of: kind, on: summary)
            return outcome
        }
    }

    private static func write(
        _ action: OutboxAction,
        on summary: PullRequestSummary,
        in database: DatabaseManager,
        replacingPending replaces: @escaping @Sendable (OutboxAction) -> Bool = { _ in false }
    ) async throws -> OutboxItem {
        let item = OutboxItem(
            prID: summary.id,
            repo: summary.repo,
            number: summary.number,
            action: action
        )
        try await database.enqueue(item, replacingPending: replaces)
        return item
    }

    /// Drains, and reads back what became of *that* row.
    ///
    /// The read is the whole mechanism. ``ShepherdSync/SyncEngine/drainOutbox()`` returns nothing
    /// and needs to return nothing: the queue already records every outcome ADR 0006 defines — a
    /// sent row is deleted, a parked one is ``ShepherdCore/OutboxState/conflicted`` with its
    /// reason, a refused one is ``ShepherdCore/OutboxState/failed`` with GitHub's — so the row
    /// just written is looked up by its own id afterwards. Reading the store rather than
    /// plumbing an outcome out of the engine also answers correctly when a *concurrent* drain was
    /// the one that sent the row, which a return value could not.
    private func drainAndReadBack(_ item: OutboxItem) async -> OutboxWriteOutcome {
        await session.drainOutbox()
        do {
            let row = try await session.database.outboxItem(id: item.id)
            let outcome = OutboxWriteOutcome(row: row)
            // The row's reason is English by construction — the drain lives in a Foundation-only
            // package — so a refusal is re-read in the user's language from the typed error the
            // row keeps beside it (`OutboxItem.localizedLastError`, ADR 0022's 2026-09-22
            // amendment) before it reaches the toast.
            if case .failed = outcome {
                return .failed(reason: row?.localizedLastError)
            }
            return outcome
        } catch {
            // The row was written and only the read back failed, so "still queued" is both the
            // honest answer and the one that promises least.
            return .queued
        }
    }
}
