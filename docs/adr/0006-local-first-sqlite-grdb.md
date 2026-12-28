# ADR 0006: Local-first — SQLite via GRDB as the app's source of truth

Status: Accepted · Date: 2026-08-31

## Context

The product premise is "everything stored locally": instant cold start from cache, offline
reading, drafts that survive restarts, no backend. This is also the single structural
differentiator against every cloud-first competitor
([research](../research/research-landscape.md)). GRDB.swift is the mature Swift SQLite
toolkit: migrations, typed queries, `DatabasePool`, and `ValueObservation` for reactive UI
updates straight off the cache.

## Decision

- All GitHub state Shepherd has seen (repos, PRs, files/diffs, threads, comments, checks,
  authors) is cached in a **SQLite database (GRDB)** in `~/Library/Application Support/Shepherd/`.
- The UI **always renders from the database** (via `ValueObservation`); the sync engine
  refreshes the database in the background. GitHub is a remote to sync with, not the model.
- **Review drafts live locally first**: pending review state (comments, verdict) is written to
  the DB immediately and pushed to GitHub explicitly, so a draft survives crash/offline.
  Outbound actions go through a persisted **outbox** with retry.
- Tokens are *not* in the database (Keychain only, ADR 0004). A "Sign out & erase" action
  deletes the DB.

## Consequences

- Inbox opens instantly with last-known state, works on the train, and never blocks on the
  network.
- Sync conflicts are possible (e.g. commenting on a PR that just got new commits); the sync
  engine re-validates before submit and surfaces conflicts instead of silently failing.
- Schema migrations are mandatory discipline from v1 (GRDB migrator, append-only).

## Amendment (2026-09-03): the third outbox state, and the first thing a user may do to a row

The original decision names two ways an outbound write can end badly: it is retried, or it is
surfaced as a conflict for the user to decide about. `OutboxState` has always had a third —
`failed`, "it failed in a way retrying cannot fix": a 4xx from GitHub, or a port the app was built
without. Nothing in this ADR said what happens to such a row, and so nothing did. It was neither
counted by `pendingOutboxCount()` nor by `conflictedOutboxCount()`, no `SyncEvent` outlived the
one-off `syncFailed` banner, and the queue never touched it again. A review or a comment the user
believed they had sent could sit there for ever with nothing on screen to say so.

Two things follow, and the second is genuinely new behaviour rather than a missing display:

- **It is a standing count, like the other two.** `failedOutboxCount()` /
  `observeFailedOutboxCount()` sit beside their siblings, `SignedInSession` publishes all three,
  and every surface that describes the outbox says all three: Settings → Sync, the title bar's sync
  indicator, and the morning digest — which was already reporting the parked count and is exactly
  the unattended moment at which "this will never arrive" is worth saying.
- **A failed row gets two buttons, and it is the only row that does.** Settings → Sync lists them
  by target, by what the write would have done, and by the reason already stored in
  `outbox.lastError`, with **Retry** (`retryOutboxItem(id:)` — back to `pending`, `attemptCount`
  and `nextAttemptAt` reset, then an ordinary drain) and **Discard** (`deleteOutboxItem(id:)`).

Retry is not another rung of `OutboxBackoff` and must not become one: `failed` means the queue has
established that time cannot help, so the next attempt only makes sense because a *person* changed
something the queue cannot see — a token, a permission, a branch rule. That is why it is a click
rather than a schedule, and why the row starts from zero instead of resuming a backoff that had
already run out. The write itself still goes out the one way any write does (drain, preflight,
`mutationSent`); nothing here lets a screen reach GitHub.

Parked rows are deliberately left as they were. A conflicted review is re-applied against the new
commit from the pull request it belongs to, where the draft and the diff are — offering to fling it
back at GitHub from a settings window would be the blind submit this ADR exists to prevent. The
`state = 'failed'` guard on `retryOutboxItem(id:)` enforces both halves of that: it cannot touch a
parked row, and it cannot pull a row out from under a drain that is currently sending it.

No schema change: `lastError` and `attemptCount` are columns the outbox has always had.

## Amendment (2026-09-04): the third state is visible on the pull request it belongs to

The amendment above made a row the drain gave up on *countable* — three standing counts, published
by `SignedInSession`, said in Settings → Sync, the title bar and the morning digest. All three are
account-wide, and that turned out to be the wrong altitude for the question a reviewer actually
asks. They press Approve, GitHub refuses the write, and the pull request in front of them looks
exactly as it did before: the only per-pull-request word about the queue was the one-shot alert a
*parked* review raises once (`DraftConflictQueue`), which says nothing about the other two states
and nothing at all to somebody who was away when it appeared. "Somewhere in this account, one write
failed" is not an answer you can act on while looking at the pull request it failed for.

So the pull-request detail panel says all three about the one pull request on screen —
`InboxDetailPanel.queueStatus(_:)`, backed by `InboxModel.queuedWriteCount(for:)`,
`parkedWriteCount(for:)` and `failedWriteCount(for:)`. It is the line the issues panel has carried
since ADR 0032's Sprint 4a amendment, with the same symbols, the same colours and two of the same
three sentences — the parked one names a pull request rather than an issue, so it is its own
string — and it is deliberately only a *statement*: Retry and Discard stay in Settings → Sync,
which the failed indicator names, because those two buttons exist for a person who has just changed
a token or a branch rule and wants to see the whole queue.

**This side observes the outbox; the issue side re-reads it.** That asymmetry is not an oversight,
and it is worth stating because it looks like one. A pull-request write is queued from four
different places — the list's bulk triage (ADR 0015), the detail panel, the review composer, and
automatic merging (ADR 0018), which queues with nobody watching — so there is no single call site
that could re-read the queue after enqueuing, and inventing one would leave the three it did not
know about silently stale. `observeOutboxItems()` is therefore a `ValueObservation` like every other
source this ADR describes, and the panel simply renders what the queue last said. Every issue write
goes through one model instead (`IssueInboxModel`), which is why a cheap re-read after each enqueue
and each drain is honest there. The price of the difference is one more observation on a table that
holds tens of rows.

No schema change and no new request: this is one more `SELECT` of the `outbox` table, and the write
path, the preflight and `mutationSent` are untouched.

## Amendment (2026-09-22): the row says what the outbox is doing, and a failure is retried where it is seen

The queue was honest and hard to see: a merge on its way looked like a pull request nobody had
touched until the next sweep removed it, and a failed write was visible only in Settings → Sync,
where a reviewer found it by accident. Nothing about the queue changes; what changes is where it is
read.

- **One chip per row and in the review header** (`Features/Inbox/RowWriteState.swift`), from three
  sources that already existed: `ActionActivity` for the click being written (*Merging…*), the
  observed outbox rows for what outlives it (*Merge queued*, *Sending*, *Parked*, *Not sent*), and
  the drain's `mutationSent` for *Merged*. **Merged is never shown on the click** — only after
  GitHub answered — so the optimistic part is "on its way", not the outcome. Failure outranks
  parked, parked outranks a merge in flight, because the order is what needs the reviewer most.
- **Retry in place.** The detail panel's queue line and the review header offer *Retry*, which is
  `SignedInSession.retryFailedWrites(for:)`: the same reset-and-drain Settings → Sync's per-row
  button does, for the failed rows of that one target. Settings keeps its list and its *Discard*.
- **A confirmed merge asks for one sweep**, three seconds later and coalesced across a drain that
  confirmed several, so the merged pull request leaves the inbox now instead of at the next
  scheduled sweep. The delay is for GitHub's search index, which the inbox query reads.
- **One merge per pull request.** `PullRequestActions.merge` — where the sheet, the `m` key, bulk
  triage and the automatic rules all end — refuses a merge while `SignedInSession.hasMergeOnItsWay`
  finds one queued, being sent or confirmed, and says so; the header's *Merge* and the `m` key follow
  the same state. Without that, a second merge behind a landed one became a failed row whose
  *Retry* could never succeed. The confirmed set lives on the session, so it ends with the account.

## Amendment (2026-10-29): a parked row has a way out, and the user hears about it

This reverses one sentence of the 2026-09-03 amendment: "Parked rows are deliberately left as they
were." Left as they were, a parked row could never leave. Nothing deleted it; re-reviewing queued a
second row beside it; and because `pruneGuardSQL` keeps any pull request with a `conflicted` row or a
draft, the pull request stayed in the inbox as *Parked* after it was merged or closed. The premise —
that the user would re-apply the draft from the pull request — had no button behind it, and the alert
that pointed there was shown once, from memory, and never again after *Later* or a relaunch.

What a parked row can now become, each a user decision except the last:

- **Discard** (`discardConflictedOutboxItem(id:)`, guarded on `state = 'conflicted'`). A parked
  review takes its draft with it in the same transaction — the draft is what would otherwise keep the
  pull request pinned — so every surface asks before discarding one.
- **Send anyway**, for a parked review only (`sendConflictedReviewAnyway(id:)`). The row goes back
  to `pending` with `ReviewDraft.sendsAgainstReviewedCommit` set in its payload (optional, so no
  migration), and the drain skips the staleness check for that one send. This is not the blind submit
  the ADR forbids: the user has been told the head moved and chose to send, and the review is
  submitted with `commit_id` = the reviewed commit, so GitHub anchors the inline comments where they
  were written (outdated where the lines have changed since). A commit a force-push made unreachable
  is refused by GitHub, and the row ends up *Not sent*, where Retry and Discard are. A parked merge or
  branch update gets no such button: the head it was pinned to is gone, so the user looks again and
  merges again.
- **Superseded.** Queuing a review, a merge or a branch update deletes the target's parked row of the
  same kind first (`DatabaseManager.supersedeParked`, inside the transaction of `enqueue(_:)` and
  `saveBulkTriage(writes:)`). The draft stays — the new row was just built from it.
- **Dropped with the pull request.** When the sweep's open-pull-request search stops returning a pull
  request — merged or closed, in the reading `SyncEvent.prMerged` already uses —
  `savePullRequestSummaries(_:pruneMissing:)` deletes its parked merge and branch-update rows before
  the prune, so the pull request leaves the inbox in the same sweep. A parked review is never dropped
  automatically: it holds text the user wrote. A pull request that only fell out of a capped facet
  loses a parked merge that could not have been sent anyway.

Where the user meets them:

- **One "unsent" control** in the inbox's sync line and the review screen's toolbar —
  "*n* not sent · *n* parked", red and amber — whose popover lists every parked and failed row: the
  target and its title, what the write would have done, why it is stuck, and Show / Retry / Send
  anyway / Discard. Settings → Sync lists the same rows with the same row view (`UnsentWriteRow`),
  and the phone's Settings lists parked rows beside failed ones with Discard. The list is an
  observation of the outbox on `SignedInSession`, so it survives a relaunch where the alert does not.
- **The panel's queue line and the review toolbar** act on the pull request's own parked rows; the
  conflict alert names the write (review, merge or branch update) and offers Send anyway and Discard.
  The alert's Discard throws away only the write it names — "Approve & merge" parks two rows and
  raises an alert for each — and for a review it asks first, like every other surface.
- **One vocabulary.** *Parked* (amber) is a write the target moved on underneath; *Not sent* (red) is
  one the drain gave up on — in the row chip, the toolbar, the panel, toasts, notifications and
  Settings. Before, the toolbar called parked rows "not sent" and the chip drew them red.
- **Notifications show while Shepherd is frontmost** (`willPresent`), a click opens the pull request
  or issue a notice is about, `DraftConflict.write` lets a parked merge say "Merge parked", and a
  write the drain gives up on (`SyncFailure.abandonedWrite`) posts "Not sent" behind the same toggle
  as a parked one. A merge series' own refused writes stay the series' to report.

## Amendment (2026-12-28): what a flaky network and a suspended app left behind

The iPhone companion (ADR 0044) runs the same store and outbox on the go, where a fetch or a drain
is cut off as a matter of course. Reading them with that in mind found states the outbox allowed and
should not have:

- **The files know their head.** The sweep writes a new `headRefOid` on the row before the detail
  fetch that brings its files, so a fetch that failed left the old diff under the new head, and no
  later sweep repeated it. `pull_requests.detailHeadRefOid` (migration v13) is the head the stored
  files were fetched for; a sweep fetches every open pull request where the two differ, `NULL`
  included, except one GitHub refused for good at that very head. Until then a viewed tick waits in
  the outbox, and the review screen refuses a review, a merge and an inline comment
  (`ReviewActionBlocker.outdatedFiles`) and says why, because all three would be pinned to a head
  whose diff nobody was shown.
- **Discarding a review discards its row.** `discardReview(prID:)` deletes the draft and the pull
  request's pending, parked and failed review rows in one transaction. A row already `sending` cannot
  be taken back: nothing is deleted, and the user is told.
- **A sent review takes only itself out of the draft.** The draft stays editable while its review
  waits, so `deleteSentDraft(_:)` deletes the comments that were in the sent snapshot with the same
  text, and the draft only when nothing is left.
- **One review at a time, and the newest wins.** A review replaces one of the same pull request that
  is still pending, so a verdict can be corrected until it leaves, and is refused while another is
  being sent. The new row takes the replaced one's place in the queue, ahead of a merge queued behind
  it, and the fact that it had been tried, so the replay check asks GitHub first. A bulk run leaves out what is already on its way, and the merge
  too when the waiting review is not an approval of the same commit.
  A new review, merge or branch update now replaces the *failed* row of its kind as well as the
  parked one (`supersedeParked` is `supersedeUnsent` for it), so an old Retry cannot send it again.
- **A lost connection is not waited out.** Coming back to the phone app, leaving it, and pulling to
  refresh make the pending rows whose last failure was a transport error due at once, with their
  attempts counted from one again so that tries without a connection use up no limit, and a drain
  stops at the second such error, so the rest cost no time and no attempt. Rate limits and
  server errors keep their `nextAttemptAt`: GitHub answered, and asked for the pause.
- **A summary survives the app being ended.** It is saved into the draft when the submit sheet closes
  and when the phone app leaves the screen. Text nobody has finished must not go out unseen, so an
  approval from a list, or in bulk, is refused while the draft has a summary, and *Send anyway* sends
  the summary the parked review had. A draft that is only a summary does not keep a merged or closed
  pull request in the inbox.
- **Send anyway on the phone.** This reverses the 2026-10-29 amendment's "the phone's Settings lists
  parked rows … with Discard": for a review with inline comments, Discard alone meant writing it
  again. The phone's Settings now offers *Send anyway* for a parked review, with the Mac's wording and,
  like the Mac, without a question first; Discard still asks.
