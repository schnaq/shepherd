import ShepherdCore
import SwiftUI

/// The centre pane: a grouped, keyboard-driven pull-request list.
struct InboxListView: View {
    @Environment(AppEnvironment.self) private var environment
    /// The inbox model.
    let model: InboxModel
    /// Opens the full review screen for a pull request.
    var onOpen: (String) -> Void
    /// Whether the keyboard belongs to this list, or to something drawn over it (⌘K's palette).
    ///
    /// The palette is an overlay rather than a sheet or a window, so macOS does not take focus
    /// away from the list for it. Without this the two are both listening: an `x` typed into the
    /// search field also ticks the row under the cursor, and a `j` moves it.
    let isKeyboardOwner: Bool

    @FocusState private var isListFocused: Bool
    /// Whether the selection change about to arrive came from a click on a row, which is the
    /// one kind that must not scroll the list.
    @State private var isClickSelection = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(Theme.hairline)
            list
        }
        .background(Theme.background)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            ShortcutBar()
        }
        .focusable(isKeyboardOwner)
        .focusEffectDisabled()
        .focused($isListFocused)
        .onKeyPress(phases: .down) { press in
            // Both halves, because they answer different windows of time: not being focusable
            // stops the *next* key from arriving here, and this stops the one already in flight.
            guard isKeyboardOwner else { return .ignored }
            return handle(press)
        }
        .onAppear { isListFocused = true }
        // And back again when the palette closes. Nothing else would return focus — the list
        // stopped being focusable while the palette was up, so `j` and `k` would be dead until
        // the reader clicked a row. Why it takes a hop rather than a plain assignment is in
        // ``View/reassertingFocus(_:when:after:)``.
        .reassertingFocus($isListFocused, when: isKeyboardOwner)
    }

    // MARK: - Header

    /// How much of the bar fits: everything, then the count and the picker labels go, then the
    /// session button and both pickers keep their symbols alone.
    private enum HeaderDensity {
        case full, compact, minimal
    }

    /// The bar above the list, as wide as the column lets it be.
    ///
    /// Every control in it is sized to its own content, so a single fixed layout gave the column a
    /// minimum of its own: about 590 pt in English and 670 in German, against the 380 the split
    /// view declares. Measured on 2026-10-23, that pushed the split view 100 pt past a 1040 pt
    /// window, which centred it and cut the rail and the panel off at both edges — and before
    /// that, the title gave way first, so "Braucht mein Review" vanished from a 1300 pt window.
    /// The bar sheds the extras instead, and the smart view's name keeps its place.
    private var header: some View {
        ViewThatFits(in: .horizontal) {
            headerRow(.full)
            headerRow(.compact)
            headerRow(.minimal)
        }
        .padding(.horizontal, 16)
        .frame(height: 42)
        .background(Theme.background)
    }

    private func headerRow(_ density: HeaderDensity) -> some View {
        HStack(spacing: 10) {
            // The smart view's name is what tells the reader which list they are in, so it wins
            // the row's width: one line, and first claim on the space. At 1440 pt with both
            // pickers on fixed frames, "Braucht mein Review" wrapped to two lines inside a 42 pt
            // bar and the second line was clipped.
            Text(model.smartView.title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Theme.textStrong)
                .lineLimit(1)
                .layoutPriority(1)
            // While rows are ticked, the selection chip below takes the count's place: the bar is
            // the narrowest part of the window, and with both beside the pickers the count was cut
            // to "1(" and the chip squeezed to an empty pill.
            if !model.hasMarks, density == .full {
                Text(String(localized: "\(model.filteredRows.count) pull requests"))
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.textMuted)
                    .lineLimit(1)
                    .fixedSize()
            }

            if let filter = activeFilterLabel {
                ChipView(text: filter, color: Theme.accentText)
                Button {
                    model.clearFilter()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.textMuted)
                }
                .buttonStyle(.plain)
                .help(String(localized: "Clear filter"))
                .accessibilityLabel(Text(String(localized: "Clear filter")))
            }

            if model.hasMarks {
                ChipView(
                    text: String(localized: "\(model.markedIDs.count) selected"),
                    color: Theme.accent
                )
                .fixedSize()
                Button {
                    model.clearMarks()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.textMuted)
                }
                .buttonStyle(.plain)
                .help(String(localized: "Clear the selection (esc)"))
                .accessibilityLabel(Text(String(localized: "Clear the selection")))
            }

            Spacer(minLength: 8)

            // Only when there is something to work through: an entry point that starts an empty
            // session, or explains why it cannot, is worse than no entry point. Not while rows
            // are ticked either: a bulk selection is the other way through the list, and the bar
            // needs the width for the selection chip.
            if pendingReviewCount > 0 && !model.hasMarks {
                Button {
                    environment.request(.startReviewSession)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "play.circle").font(.system(size: 11))
                        if density != .minimal {
                            Text(String(localized: "Session · \(pendingReviewCount)"))
                        }
                    }
                }
                .buttonStyle(SecondaryButtonStyle(height: 26, tint: Theme.accentText))
                .accessibilityLabel(Text(String(localized: "Session · \(pendingReviewCount)")))
                .help(String(
                    localized: "Work through the \(pendingReviewCount) pull requests waiting for your review, one at a time (r f)"
                ))
                .layoutPriority(1)
            }

            barPicker(
                Picker(String(localized: "Group"), selection: groupBinding) {
                    Text(String(localized: "Agent")).tag(InboxFacet.provenance)
                    Text(String(localized: "Repository")).tag(InboxFacet.repository)
                    Text(String(localized: "Review state")).tag(InboxFacet.reviewState)
                },
                title: String(localized: "Group"),
                systemImage: "rectangle.3.group",
                density: density
            )
            .help(String(localized: "Group the list (g a / g r / g s)"))

            barPicker(
                Picker(String(localized: "Sort"), selection: sortBinding) {
                    ForEach(InboxSortOrder.allCases) { order in
                        Text(order.title).tag(order)
                    }
                },
                title: String(localized: "Sort"),
                systemImage: "arrow.up.arrow.down",
                density: density
            )
            .help(String(localized: "Sort the list"))
        }
    }

    /// One of the bar's two menu pickers: with its label, then without it — the selection alone,
    /// "Agent" or "Priority", still says what the list is grouped and sorted by — and at the
    /// narrowest as a symbol that opens the same choices. A menu picker is as wide as its longest
    /// option, so the two of them were most of the minimal bar's width.
    ///
    /// Sized to its own label and selection rather than to a guessed width: a menu picker on a
    /// fixed frame takes that width whether it needs it or not, and the two of them together took
    /// enough of a 1440 pt window to wrap the title beside them.
    @ViewBuilder
    private func barPicker(
        _ picker: some View,
        title: String,
        systemImage: String,
        density: HeaderDensity
    ) -> some View {
        switch density {
        case .full:
            picker.pickerStyle(.menu).fixedSize()
        case .compact:
            picker.pickerStyle(.menu).labelsHidden().fixedSize()
        case .minimal:
            Menu {
                picker.pickerStyle(.inline)
            } label: {
                Label(title, systemImage: systemImage)
            }
            .labelStyle(.iconOnly)
            .menuIndicator(.hidden)
            .fixedSize()
        }
    }

    // MARK: - List

    @ViewBuilder
    private var list: some View {
        if !model.hasLoaded {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if isAwaitingFirstSweep {
            LoadingStateView(
                title: String(localized: "Checking your repositories…"),
                message: String(
                    localized: "Pull requests waiting on you, yours, and the ones you are part of."
                )
            )
        } else if model.filteredRows.isEmpty {
            // Two empty states, because an empty list means two opposite things. The designed one
            // is for the pile actually being cleared; the generic one is still what a filter with
            // no matches gets, and what the three other rails get, because "you have no open pull
            // requests" is not an achievement.
            if model.showsInboxZero {
                InboxZeroView(message: model.inboxZeroMessage)
            } else {
                EmptyStateView(
                    systemImage: "checkmark.circle",
                    title: String(localized: "Nothing to review"),
                    message: emptyMessage,
                    // Only when a facet is on: an unfiltered empty rail has nothing to clear.
                    action: model.hasActiveFilter
                        ? (title: String(localized: "Clear filter"), run: { model.clearFilter() }) : nil
                )
            }
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                        ForEach(model.sections) { section in
                            Section {
                                ForEach(section.items) { row in
                                    InboxRowView(
                                        row: row,
                                        isSelected: model.selectedID == row.id,
                                        hasMarks: model.hasMarks,
                                        isMarked: model.markedIDs.contains(row.id),
                                        triage: model.triageSummary(for: row.id),
                                        rounds: model.reviewRounds(for: row.id),
                                        hasSession: model.sessionReference(for: row.id) != nil,
                                        trackRecord: model.trackRecord(for: row.id),
                                        write: RowWriteState.make(
                                            items: model.outboxItems,
                                            for: row.id,
                                            isMerging: environment.activity.isRunning(row.id, .merge),
                                            wasMerged: environment.session?.mergedPullRequestIDs.contains(row.id) ?? false,
                                            series: environment.mergeSeries.chip(for: row.id, row: row)
                                        ),
                                        onToggleMark: { model.toggleMark(row.id) }
                                    )
                                    .id(row.id)
                                    .contentShape(Rectangle())
                                    // A click selects at once, a double-click opens as well.
                                    // Not `onTapGesture(count: 2)` beside a single tap: that
                                    // pair holds every click back for the double-click interval,
                                    // which read as a list that ignores its clicks
                                    // (`onClick(_:onDoubleClick:)`).
                                    .onClick {
                                        // The row is under the pointer, so it is on screen:
                                        // scrolling to it would only move the list away from
                                        // where the reader is looking.
                                        if model.selectedID != row.id { isClickSelection = true }
                                        model.select(row.id)
                                    } onDoubleClick: {
                                        onOpen(row.id)
                                    }
                                    // ⌘-click ticks one row, ⇧-click ticks the range from the
                                    // cursor. Attached outermost so a modified click never
                                    // falls through to plain selection (ADR 0015).
                                    .highPriorityGesture(
                                        TapGesture()
                                            .modifiers(.command)
                                            .onEnded { _ in model.toggleMark(row.id) }
                                    )
                                    .highPriorityGesture(
                                        TapGesture()
                                            .modifiers(.shift)
                                            .onEnded { _ in model.extendMarks(to: row.id) }
                                    )
                                    .contextMenu {
                                        rowMenu(for: row)
                                    }
                                }
                            } header: {
                                InboxSectionHeader(section: section)
                            }
                        }
                    }
                }
                .scrollsToSelection(model.selectedID, proxy: proxy, skipNext: $isClickSelection)
            }
        }
    }

    @ViewBuilder
    private func rowMenu(for row: PullRequestSummary) -> some View {
        Button(String(localized: "Open review")) { onOpen(row.id) }
        Button(
            model.markedIDs.contains(row.id)
                ? String(localized: "Deselect")
                : String(localized: "Select")
        ) {
            model.toggleMark(row.id)
        }
        Divider()
        PullRequestMoreMenuItems(
            summary: row,
            actions: PullRequestActions(
                session: model.session,
                toasts: environment.toasts,
                activity: environment.activity
            ),
            onClose: {
                model.select(row.id)
                environment.request(.close)
            }
        )
        Button(String(localized: "Hide this pull request")) { hide(row) }
            .disabled(!InboxIgnoreList.canHide(row))
        if model.hasMarks {
            Divider()
            // Bulk actions act on the ticked rows, not on the row that was right-clicked —
            // the count is in the title so that cannot be misread.
            Text(String(localized: "\(model.markedIDs.count) selected"))
            ForEach(BulkTriageAction.allCases, id: \.self) { action in
                Button(action.commandTitle) {
                    environment.request(.bulkTriage(action))
                }
            }
            Button(MergeSeriesSheet.commandTitle) {
                environment.request(.mergeSeries)
            }
        }
    }

    /// Puts one pull request away, and offers the undo the architecture asks for instead of a
    /// confirmation dialog.
    ///
    /// The toast is the only place the reversal is offered at the moment it matters; afterwards
    /// the list lives in Settings → Sync, which is what the toast's wording points at.
    private func hide(_ row: PullRequestSummary) {
        let id = row.id
        model.ignore(row)
        environment.toasts.show(
            Toast(
                message: String(localized: "\(row.slug) hidden. A review request brings it back."),
                actionTitle: String(localized: "Undo"),
                action: { model.stopIgnoring(id: id) }
            )
        )
    }

    // MARK: - Bindings and helpers

    private var groupBinding: Binding<InboxFacet> {
        Binding(
            get: { model.settings.groupBy },
            set: { model.settings.groupBy = $0 }
        )
    }

    private var sortBinding: Binding<InboxSortOrder> {
        Binding(
            get: { model.settings.sortOrder },
            set: { model.settings.sortOrder = $0 }
        )
    }

    /// How many pull requests a focus session would have in its queue.
    ///
    /// The rail's count for "Needs my review", not the filtered list: the session ignores the
    /// facets on purpose (``ReviewSession/make(from:startedAt:)``), so the button has to promise
    /// the same number the session will actually show.
    private var pendingReviewCount: Int {
        model.count(for: .needsMyReview)
    }

    private var activeFilterLabel: String? {
        if let repo = model.repoFilter { return repo.fullName }
        // The lane before the two claims below it, because it is the coarsest of the three and
        // the one the reviewer chose a *mode of reading* with (ADR 0027).
        if let lane = model.laneFilter { return lane.facetTitle }
        // Risk before provenance, because it is the narrower claim of the two: a rail with both
        // selected is showing "this agent's high-risk pull requests", and the surprising half of
        // that sentence is the risk.
        if let risk = model.riskFilter { return risk.facetTitle }
        switch model.provenanceFilter {
        case .agent(let id):
            return model.provenanceFacets.first { $0.filter == .agent(id: id) }?.title ?? id
        case .bots: return String(localized: "Bots")
        case .humans: return String(localized: "Humans")
        case nil: return nil
        }
    }

    /// Whether the list is empty because Shepherd has not finished asking GitHub yet.
    ///
    /// Two conditions, and the second one is what keeps a facet honest. `hasLoaded` only says the
    /// local `SELECT` came back, which on a fresh database happens within a second of signing in
    /// while the sweep's five search queries are still in flight — so the empty state's "No one is
    /// waiting on you" was being drawn as a settled fact before anything had been asked. And the
    /// test is on ``InboxModel/allRows`` rather than on the *visible* rows on purpose: a rail
    /// selection or a filter that hides everything still has rows behind it, so it keeps its own
    /// "clear it to see everything again" sentence instead of being told the sync is still
    /// running.
    private var isAwaitingFirstSweep: Bool {
        model.allRows.isEmpty && !model.session.hasCompletedFirstSweep
    }

    private var emptyMessage: String {
        if model.hasActiveFilter {
            return String(localized: "No pull request matches this filter. Clear it to see everything again.")
        }
        switch model.smartView {
        case .needsMyReview:
            return String(localized: "No one is waiting on you. New review requests land here automatically.")
        case .myPullRequests:
            return String(localized: "You have no open pull requests.")
        case .involved:
            return String(localized: "Nothing synced yet. Press ⌘R to run a sync now.")
        case .watched:
            return String(
                localized: "Nothing here yet. Press ⇧⌘A to watch a repository and see the pull requests nobody asked you about."
            )
        case .approvedByMe:
            return String(localized: "Nothing you reviewed is still open.")
        }
    }

    private func handle(_ press: KeyPress) -> KeyPress.Result {
        // ⌘ is excluded so ⇧⌘⏎ — "Start Review Session" in the Review menu — cannot also read as
        // "open the row under the cursor" if it ever reaches the list instead of the main menu.
        if press.matches(.return), !press.modifiers.contains(.command) {
            if let id = model.selectedID {
                onOpen(id)
                return .handled
            }
            return .ignored
        }
        if press.matches(.downArrow) {
            model.moveSelection(by: 1)
            return .handled
        }
        if press.matches(.upArrow) {
            model.moveSelection(by: -1)
            return .handled
        }
        if press.matches(.escape) {
            model.keySequence.reset()
            // Escape is the way out of a selection as well as out of a half-typed command.
            model.clearMarks()
            return .handled
        }
        guard press.modifiers.isEmpty, let character = press.characters.first else {
            return .ignored
        }
        switch model.keySequence.consume(character) {
        case .action(let action):
            environment.request(action)
            return .handled
        case .awaitingSecondKey:
            return .handled
        case .unhandled:
            return .ignored
        }
    }
}

/// The inbox actually being empty, as opposed to a filter matching nothing.
///
/// Inbox Zero and the end of a focus session are the only two moments this app has anything to
/// celebrate, and both of them were a plain string: this one was the same ``EmptyStateView``,
/// with the same muted grey tick, that "no pull request matches this filter" gets. A tick that
/// means "you are done" and a tick that means "there is nothing here" should not be the same
/// tick.
///
/// So: a larger sealed check in the success colour rather than a muted outline, a headline that
/// says it, and a second line that is *useful* — either where the user's own work is or what will
/// bring the next review request (``InboxModel/inboxZeroMessage(openPullRequestsOfMine:)``).
/// There is no sound and no confetti; the reward for finishing a review queue is a quiet screen.
///
/// The entrance is one quarter-second fade and a very small scale, and it is **off** when the
/// system's Reduce Motion is on (ADR 0033). That switch is why the animation is driven by a state
/// flag rather than by a `.transition`: with motion reduced the flag is simply set outside
/// `withAnimation`, so the view arrives at its final opacity and scale in one frame instead of
/// animating a shorter distance.
struct InboxZeroView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The second line: what to look at next, or what will bring the next review request.
    let message: String

    /// Whether the entrance has run. `false` for exactly one frame.
    @State private var hasEntered = false

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "checkmark.seal")
                .font(.system(size: 36, weight: .light))
                .foregroundStyle(Theme.success)
            Text(String(localized: "You are caught up."))
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Theme.textStrong)
            // Not vertically fixed — see ``EmptyStateView``.
            Text(message)
                .font(.system(size: 12))
                .foregroundStyle(Theme.textMuted)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: 320)
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .opacity(hasEntered ? 1 : 0)
        .scaleEffect(hasEntered ? 1 : 0.96)
        .onAppear {
            guard !reduceMotion else {
                hasEntered = true
                return
            }
            withAnimation(.easeOut(duration: 0.25)) { hasEntered = true }
        }
        // Combined and *not* relabelled, which is the other half of ADR 0033's rule: with no
        // `.accessibilityLabel` beside it the children keep their own labels, so this is
        // announced as the headline followed by the line under it — everything it draws, in the
        // order it draws it. The symbol carries no label of its own and adds nothing.
        .accessibilityElement(children: .combine)
    }
}

/// The pinned section header of the grouped list.
struct InboxSectionHeader: View {
    /// The section being rendered.
    let section: InboxSection

    var body: some View {
        HStack(spacing: 8) {
            if let color = dotColor {
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .fill(color)
                    .frame(width: 8, height: 8)
            }
            Text(section.localizedTitle.uppercased())
                .font(.system(size: 11, weight: .semibold))
                .kerning(0.5)
                .foregroundStyle(Theme.textSecondary)
            Text(String(localized: "· \(section.count) shown"))
                .font(.system(size: 11))
                .foregroundStyle(Theme.textMuted)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .frame(height: 32)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.panel)
    }

    private var dotColor: Color? { InboxRowText.sectionDot(for: section) }
}

/// One inbox row, exactly as the mockup lays it out.
struct InboxRowView: View {
    /// The pull request.
    let row: PullRequestSummary
    /// Whether it is the selected row.
    let isSelected: Bool
    /// Whether anything in the list is ticked at all.
    ///
    /// The tick column is always there (ADR 0015's 2026-09-28 amendment): with it only appearing
    /// on the first tick, the way to that first tick — `x`, ⌘- or ⇧-click — was one nobody found.
    /// What this still decides is how loud an empty box is: faint in a list nobody is
    /// bulk-triaging, so it reads as a place to click rather than as a column of unticked boxes,
    /// and at full strength once a selection is under way.
    var hasMarks = false
    /// Whether this row is ticked for a bulk action.
    var isMarked = false
    /// The row's triage state, or `nil` when there is nothing to show (ADR 0023).
    ///
    /// Passed in rather than read from the coordinator here, for ``PullRequestSearchResult``'s
    /// reason: a row is a value renderer, and a row that fetched its own chip would make the list
    /// depend on a coordinator it otherwise knows nothing about.
    var triage: TriageRowSummary?
    /// What this row says about its review rounds, or `nil` when it has none (ADR 0028).
    ///
    /// Passed in for ``triage``'s reason: a row is a value renderer, and the numbers come from
    /// the model that read them.
    var rounds: ReviewRoundsSummary?
    /// Whether this pull request's head commits carry a session to answer to (ADR 0030).
    ///
    /// Passed in for ``triage``'s reason again: the trailer lives in the detail row the model
    /// read, and a row that went looking for it itself would make the list depend on the
    /// database.
    var hasSession = false
    /// The author's track record in this repository, or `nil` when there is no history (ADR 0027).
    ///
    /// Passed in for ``triage``'s reason once more. A row with none renders exactly as it did
    /// before this feature: no badge, and the provenance chip in the agent palette's own colour.
    var trackRecord: TrackRecord?
    /// What the outbox is doing for this pull request, or `nil` when nothing is on its way.
    ///
    /// Passed in for ``triage``'s reason. It takes the status chip's place while it lasts,
    /// because "your merge is on its way" is what the reviewer who just pressed it is looking for.
    var write: RowWriteState?
    /// Ticks or unticks this row.
    var onToggleMark: (() -> Void)?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Whether the pointer is over the row, which brings a faint empty tick box up to strength.
    @State private var isHovered = false

    var body: some View {
        // The tick box sits outside the row's 12 pt spacing, against the left edge: that is where
        // the list idiom puts it, and the column costs the title 20 pt rather than 34.
        HStack(spacing: 2) {
            markBox

            HStack(spacing: 12) {
                CheckDotView(state: row.checkRollup?.state)

                // Two lines, not one. On one line the title shared the row with the slug and four
                // chips, and every one of them had a claim on the width: at 1045 pt the inbox read
                // "fix(mobile):…" four times over, which is a list of pull requests that does not
                // say what any of them changes. The title is the row's sentence and the rest is
                // metadata *about* that sentence, so the title gets a line of its own and the
                // metadata gets the line under it.
                VStack(alignment: .leading, spacing: 3) {
                    Text(row.title)
                        .font(.system(size: 13, weight: isSelected ? .medium : .regular))
                        .foregroundStyle(isSelected ? Theme.textStrong : Theme.text)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    HStack(spacing: 8) {
                        // Shortened in the middle, exactly as the sidebar shortens the same slug, and
                        // first on the metadata line because a pull request you cannot place is one
                        // you cannot judge — an inbox spanning four owners used to render "rhe…#238"
                        // beside "swift-…es #50" (2026-09-09 live test). It outranks the chips beside
                        // it so it is the last thing on this line to give up width; the full
                        // `owner/name#number` is on the tooltip either way.
                        Text(verbatim: "\(row.repo.name) #\(row.number)")
                            .font(Theme.mono(11))
                            .foregroundStyle(Theme.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .layoutPriority(2)
                            .help(Text(verbatim: row.slug))

                        // The chip is tinted by the track record when there is one — that is ADR
                        // 0027's "colours the provenance chip" — and keeps the agent palette's colour
                        // when there is not. Since 2026-09-17 this tint is *all* a row says about a
                        // track record: the "2 merged" chip and the popover behind it were the
                        // loudest thing on a line whose job is to say what the pull request is, and
                        // the same numbers are still in the fleet, where someone looking for them
                        // would go.
                        ProvenanceChip(actor: row.author, tint: trackRecord?.chipColor)
                            .layoutPriority(1)

                        // Beside the provenance chip, because it says the same kind of thing: this
                        // pull request came from a session, and that session can still be answered
                        // (ADR 0030).
                        if hasSession {
                            Image(systemName: "bubble.left.and.text.bubble.right")
                                .font(.system(size: 11))
                                .foregroundStyle(Theme.agent)
                                .layoutPriority(1)
                                .help(String(localized: "Has a session to answer to"))
                                .accessibilityLabel(Text(String(localized: "Has a session to answer to")))
                        }

                        if let triage {
                            TriageChip(summary: triage)
                                .layoutPriority(1)
                        }

                        if row.isDraft {
                            ChipView(text: String(localized: "Draft"), color: Theme.textMuted)
                                .layoutPriority(1)
                        }

                        // "Stack 2/3": where this pull request sits in a GitHub stack (ADR 0042). A
                        // tag and nothing more — neutral, because it is a fact about the pull request
                        // rather than something to act on, and it neither groups nor sorts the list:
                        // provenance stays the grouping.
                        if let stack = row.stack {
                            ChipView(text: stack.chipText, color: Theme.textSecondary)
                                .layoutPriority(1)
                                .help(stack.chipHelp)
                        }

                        // "3 rounds · 2 findings unchanged": the one thing a reviewer wants to know
                        // before opening a pull request they have already reviewed once (ADR 0028).
                        if let text = rounds?.chipText {
                            ChipView(
                                text: text,
                                color: (rounds?.unchangedFindingCount ?? 0) > 0
                                    ? Theme.pending
                                    : Theme.textSecondary
                            )
                            .layoutPriority(1)
                            .help(String(localized: "Rounds you have reviewed on this Mac"))
                        }

                        Spacer(minLength: 0)
                    }
                }

                Spacer(minLength: 8)

                if let status = statusChip {
                    ChipView(text: status.text, color: status.color)
                        .layoutPriority(1)
                        .help(write?.help ?? "")
                        .contentTransition(.opacity)
                        .animation(reduceMotion ? nil : .snappy, value: status.text)
                }

                // The two trailing columns are numbers, and a number that wraps is unreadable:
                // "+1.896 −117" came out as "+1 .8 96" / "−1 17" while the slug beside it was
                // wrapping too. `fixedSize` is what keeps them out of the width fight altogether —
                // the age's 52 pt frame stays outside it, so the column still lines up.
                DiffCountsView(additions: row.additions, deletions: row.deletions)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .layoutPriority(1)

                RelativeDateText(date: row.updatedAt)
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textMuted)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .frame(width: 52, alignment: .trailing)
                    .layoutPriority(1)
            }
        }
        .padding(.leading, 4)
        .padding(.trailing, 16)
        .frame(height: 58)
        .onHover { isHovered = $0 }
        .background(isSelected ? Theme.selection : Color.clear)
        .overlay(alignment: .leading) {
            if isSelected {
                Rectangle().fill(Theme.accent).frame(width: 2)
            }
        }
        .overlay(alignment: .top) {
            Rectangle().fill(Theme.hairline).frame(height: 1)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(accessibilityText))
        // Stated rather than inherited. A combined element takes its role from what it contains,
        // and the only button-shaped child a row has is the triage chip — so a row *without* a
        // verdict came out as `AXUnknown` between neighbours that were `AXButton`s (2026-09-09
        // live test), which is a list VoiceOver reads in two different voices. Every row does the
        // same thing when it is activated, so every row says the same thing about itself.
        .accessibilityAddTraits(.isButton)
    }

    /// The tick box, a click target of its own at the row's left edge.
    ///
    /// A button, so its click is the button's and not the row's: SwiftUI hands a click to the
    /// innermost gesture, and the row's select-on-click (`onClick(_:onDoubleClick:)`) sits
    /// outside it. The target is 30 × 40 pt rather than the glyph's 12 — "click at the far left"
    /// has to land even when it lands a little off the square.
    private var markBox: some View {
        Button {
            onToggleMark?()
        } label: {
            Image(systemName: isMarked ? "checkmark.square.fill" : "square")
                .font(.system(size: 12))
                .foregroundStyle(isMarked ? Theme.accent : Theme.textMuted)
                // `isMarked` rows are always covered by `hasMarks` too, since a row cannot be
                // marked while the marks set is empty.
                .opacity(hasMarks || isHovered ? 1 : 0.4)
                .frame(width: 30, height: 40)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(
            isMarked
                ? String(localized: "Remove from the selection (x)")
                : String(localized: "Add to the selection (x)")
        )
        .accessibilityLabel(
            isMarked
                ? Text(String(localized: "Selected"))
                : Text(String(localized: "Not selected"))
        )
    }

    /// The row's spoken label: everything the row shows, in the order it shows it — the shared
    /// sentence (``InboxRowText/spokenLabel(for:selection:hasSession:triage:rounds:write:)``),
    /// which the iPhone's row speaks too (ADR 0044), plus the tick this row alone has.
    private var accessibilityText: String {
        InboxRowText.spokenLabel(
            for: row,
            // Said only once something is ticked: "not selected" on every row of a list nobody is
            // bulk-triaging would be the first words of each one, and tell the listener nothing.
            selection: hasMarks
                ? (isMarked
                    ? String(localized: "Selected")
                    : String(localized: "Not selected"))
                : nil,
            hasSession: hasSession,
            triage: triage.flatMap { TriageChip.spokenTitle(for: $0) },
            rounds: rounds,
            write: write
        )
    }

    /// The status chip, decided where the iPhone's row decides it too (``InboxRowText``).
    private var statusChip: (text: String, color: Color)? {
        InboxRowText.statusChip(for: row, write: write)
    }
}

/// The footer with the key hints from the mockup.
struct ShortcutBar: View {
    /// One key hint, and whether it survives in the compact set.
    private struct Hint {
        let keys: [String]
        let label: String
        /// The ones a reviewer reaches for on nearly every row (navigate, open, select) plus the
        /// one escape hatch to everything else (⌘K) — not the ones used once per pull request
        /// (approve, merge, session).
        let isCompact: Bool
    }

    /// Every shortcut the list understands, in display order. `commands` is always last so the
    /// row's trailing `Spacer` — inserted by ``hintRow(_:)`` — pins it to the far edge in both
    /// the full and the compact set.
    private static let hints: [Hint] = [
        Hint(keys: ["j", "k"], label: String(localized: "navigate"), isCompact: true),
        Hint(keys: ["⏎"], label: String(localized: "open review"), isCompact: true),
        Hint(keys: ["r a"], label: String(localized: "approve"), isCompact: false),
        Hint(keys: ["r x"], label: String(localized: "request changes"), isCompact: false),
        Hint(keys: ["m"], label: String(localized: "merge"), isCompact: false),
        Hint(keys: ["x"], label: String(localized: "select"), isCompact: true),
        Hint(keys: ["r f"], label: String(localized: "session"), isCompact: false),
        Hint(keys: ["⌘/"], label: String(localized: "all keyboard shortcuts"), isCompact: false),
        Hint(keys: ["⌘K"], label: String(localized: "commands"), isCompact: true),
    ]

    var body: some View {
        // The bar has a fixed 34 pt height, so the full row wrapping to a second line would clip
        // it rather than grow it — below the width the full row needs, the compact one (every
        // `isCompact` hint) takes over instead of letting it wrap.
        ViewThatFits(in: .horizontal) {
            hintRow(Self.hints)
            hintRow(Self.hints.filter(\.isCompact))
        }
        .padding(.horizontal, 16)
        .frame(height: 34)
        .frame(maxWidth: .infinity)
        .background(Theme.panel)
        .overlay(alignment: .top) {
            Rectangle().fill(Theme.border).frame(height: 1)
        }
    }

    /// One row of hints, with a `Spacer` before the last one — the shape both the full and the
    /// compact set share.
    private func hintRow(_ hints: [Hint]) -> some View {
        HStack(spacing: 14) {
            ForEach(hints.dropLast(), id: \.label) { hint in
                ShortcutHintView(keys: hint.keys, label: hint.label)
            }
            Spacer(minLength: 0)
            if let last = hints.last {
                ShortcutHintView(keys: last.keys, label: last.label)
            }
        }
        .lineLimit(1)
    }
}
