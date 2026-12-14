import Foundation

/// The stateful coordinator that turns the pure `Scheduler`'s decisions into
/// real backups and records what happened.
///
/// An `actor` because timer ticks, wake events, activity polling, and UI
/// actions all reach it; it must never evaluate twice at once. The clock is a
/// closure so the whole loop is testable without waiting.
public actor SchedulerRunner {

    /// How long after a start to keep waiting for the backup to appear before
    /// concluding it never got going. backupd can take a little while to spin
    /// up, so a just-started run is not failed prematurely.
    private let startupGrace: TimeInterval

    /// How overdue an occurrence must be to count as a slept-through catch-up
    /// rather than an on-time run.
    private let missedGrace: TimeInterval

    /// The base gap between attempts on the same destination, before backoff.
    ///
    /// A failed attempt does not advance the last-completed reference — we
    /// still want the backup to happen — so without this the destination would
    /// stay due and be retried on every tick, hammering an unreachable disk.
    /// The cooldown turns that into an occasional retry instead of a storm.
    /// It doubles with each consecutive failed or cancelled attempt, up to
    /// `maxRetryCooldown` — see `cooldown(consecutiveFailures:)`.
    private let retryCooldown: TimeInterval

    /// The ceiling `retryCooldown` backs off to for a destination that keeps
    /// failing, so it fades into the background instead of retrying forever
    /// on a schedule that never gets shorter.
    private let maxRetryCooldown: TimeInterval

    /// How long a run may report no change at all — same phase, same bytes
    /// copied, same files copied — before it is treated as stalled and the
    /// slot is reclaimed. Generous by design: a long `FindingChanges` or
    /// `Thinning` phase legitimately reports no byte movement.
    private let stallTimeout: TimeInterval

    /// How long a run must stay non-live before it is judged.
    private let closeConfirmation: TimeInterval

    /// How old the destination list may grow before it is fetched again.
    private let destinationListMaxAge: TimeInterval

    private let control: any TimeMachineControlling
    private let configuration: ConfigurationStore
    private let history: HistoryStore
    private let state: StateStore
    private let scheduler: Scheduler
    private let now: @Sendable () -> Date

    /// The run this runner most recently started or adopted and has not yet
    /// closed out.
    private struct OpenRun {
        let id: UUID
        let destinationID: String
        /// Whether the backup has been observed live at least once.
        var observedRunning: Bool
        /// Whether activity has been observed as `.stopping` for this run —
        /// distinguishes a cancellation from a clean finish, since both reach
        /// `.idle` the same way. Set for every run, not just adopted ones: it
        /// is also what makes Escapement's own Stop command record
        /// `.cancelled`.
        var observedStopping: Bool
        /// Whether a phase that only follows a finished copy has been seen —
        /// the one sign of completion available without Time Machine's record.
        var observedAfterCopy = false
        /// When the run was first seen not live, cleared by any live
        /// observation. Short of a new snapshot, a run is judged only once it
        /// has stayed not live for `closeConfirmation`: one bad sample must
        /// not decide an outcome, and nothing would re-open a record closed
        /// too early.
        var nonLiveSince: Date?
    }

    /// Holds Time Machine's one slot: nothing is started while this is non-nil,
    /// whatever `tmutil status` says (spec 020 D2).
    private var openRun: OpenRun?

    /// When each stranded record — `.running` in history but not the open run —
    /// was first seen not live. The record holds the slot from then until a
    /// tick judges it; the date decides only when S2 may apply. The entry
    /// outlives a failed close, so a record that cannot be rewritten does not
    /// start a new wait.
    private var strandedNonLiveSince: [BackupRun.ID: Date] = [:]

    /// Stranded records a tick judged but could not close because the write
    /// failed. They no longer hold the slot: a broken history file must not
    /// stop backups.
    private var unwritableStrandedRuns: Set<BackupRun.ID> = []

    /// The destination ids of the last successful `destinations()`, or `nil`
    /// if none has succeeded.
    private var listedDestinationIDs: Set<String>?

    /// When the destination list was last asked for, successfully or not.
    private var destinationsFetchedAt: Date?

    /// The last instant a backup was attempted per destination, in memory only.
    /// Reset across launches, which is acceptable: a stale attempt from before
    /// a restart should not suppress a fresh one. This only gates *retry
    /// timing* for `evaluate()`'s own next attempt; it plays no part in
    /// fairness ordering between destinations, which is derived fresh from
    /// history every tick so it survives a restart — see
    /// `Scheduler.fairestDue`.
    private var lastAttempt: [String: Date] = [:]

    /// What each currently-open run last reported, and when that was last
    /// observed to change — the stall watchdog's bookkeeping. Keyed by run
    /// id rather than destination so a run adopted after a restart is timed
    /// from the moment this process first observes it, not from a history it
    /// cannot see.
    private var progressSnapshots: [UUID: ProgressSnapshot] = [:]
    private var progressSince: [UUID: Date] = [:]

    private struct ProgressSnapshot: Equatable {
        let phase: BackupActivity.Phase?
        let bytesCopied: Int64?
        let filesCopied: Int64?

        init(_ activity: BackupActivity) {
            switch activity {
            case .idle, .stopping:
                phase = nil
                bytesCopied = nil
                filesCopied = nil
            case .running(_, let phase, let progress):
                self.phase = phase
                bytesCopied = progress?.bytesCopied
                filesCopied = progress?.filesCopied
            }
        }
    }

    /// Whether Time Machine's record has been asked for yet, which is what
    /// publishes `AgentState.backupRecordReadable`.
    private var hasReadRecords = false

    /// Guards against actor reentrancy: an `await` inside `evaluate` could
    /// otherwise let a second `evaluate` interleave and double-start.
    private var isWorking = false

    public init(
        control: any TimeMachineControlling,
        configuration: ConfigurationStore,
        history: HistoryStore,
        state: StateStore = StateStore(),
        scheduler: Scheduler,
        now: @escaping @Sendable () -> Date,
        startupGrace: TimeInterval = 120,
        missedGrace: TimeInterval = 15 * 60,
        retryCooldown: TimeInterval = 15 * 60,
        maxRetryCooldown: TimeInterval = 12 * 60 * 60,
        stallTimeout: TimeInterval = 2 * 60 * 60,
        closeConfirmation: TimeInterval = 30,
        destinationListMaxAge: TimeInterval = 60
    ) {
        self.control = control
        self.configuration = configuration
        self.history = history
        self.state = state
        self.scheduler = scheduler
        self.now = now
        self.startupGrace = startupGrace
        self.missedGrace = missedGrace
        self.retryCooldown = retryCooldown
        self.maxRetryCooldown = maxRetryCooldown
        self.stallTimeout = stallTimeout
        self.closeConfirmation = closeConfirmation
        self.destinationListMaxAge = destinationListMaxAge
    }

    // MARK: - The tick

    /// One evaluation: close out finished runs, then start a due backup if one
    /// is warranted and nothing is already running.
    public func evaluate() async {
        guard !isWorking else { return }
        isWorking = true
        defer { isWorking = false }

        // These two come before the status read, so that no subprocess runs
        // between the status and the start it permits: a backup that began in
        // between would go unseen, and a second one would be requested.
        if !hasReadRecords { _ = await readBackupRecords() }
        if !dueSchedules(runs: (try? history.load()) ?? []).isEmpty {
            await refreshDestinationList()
        }

        // If activity cannot be read, do nothing this tick rather than act on a
        // guess — starting a second backup blindly is worse than a skipped tick.
        guard let activity = try? await control.activity() else { return }

        await reconcileOpenRuns(activity: activity)

        let config = (try? configuration.load()) ?? Configuration()
        let runs = (try? history.load()) ?? []
        let lastRuns = HistoryStore.lastCompleted(in: runs)
        let lastAttempts = HistoryStore.mostRecentAttempts(in: runs)
        var due = scheduler.dueSchedules(now: now(), schedules: config.schedules, lastRuns: lastRuns)
        let absent = absentDestinations(among: config.schedules)
        due.removeAll { absent.contains($0.destinationID) }

        // A pause suppresses *scheduled* fires only, and only from here down:
        // the reconciliation above still runs, so pausing never strands an open
        // run in history. A manual `backUpNow` is deliberately unaffected —
        // pausing suppresses the schedule, not the user.
        let currentState = (try? state.load()) ?? AgentState()
        guard !currentState.isPaused(at: now()) else {
            return
        }

        // A destination still cooling down has no claim on the slot, so it is
        // left out of the decision rather than winning it and then waiting.
        let cooling = coolingDestinations(among: config.schedules, runs: runs)

        let decision = scheduler.decision(
            now: now(), schedules: config.schedules, lastRuns: lastRuns,
            lastAttempts: lastAttempts, excluding: cooling.union(absent), activity: activity)
        let winnerID: String? = {
            if case .start(let id) = decision { return id }
            return nil
        }()
        let settling = isSettling
        let actuallyStarting = settling ? nil : winnerID

        recordSkipped(
            due: due,
            blockage: Blockage(
                startingID: actuallyStarting, winnerID: winnerID,
                isBusy: activity != .idle || settling,
                holderID: openRun?.destinationID ?? heldStrandedRun(in: runs)?.destinationID
                    ?? holder(activity) ?? actuallyStarting,
                cooling: cooling),
            heldDestinations: Set(runs.filter { isHeld($0.id) }.map(\.destinationID)),
            lastAttempts: lastAttempts, runs: runs)

        updateWaiting(
            due: due, excluding: actuallyStarting, holderID: holder(activity),
            currentState: currentState)

        guard let destinationID = actuallyStarting else { return }

        let trigger = triggerFor(
            destinationID: destinationID, schedules: config.schedules, lastRuns: lastRuns)
        await start(destinationID: destinationID, trigger: trigger)
    }

    private func dueSchedules(
        runs: [BackupRun]
    ) -> [(destinationID: String, occurrence: Date, latestOccurrence: Date)] {
        let config = (try? configuration.load()) ?? Configuration()
        return scheduler.dueSchedules(
            now: now(), schedules: config.schedules,
            lastRuns: HistoryStore.lastCompleted(in: runs))
    }

    /// Starts a backup at the user's explicit request, if nothing is running.
    public func backUpNow(destinationID: String) async {
        guard !isWorking else { return }
        isWorking = true
        defer { isWorking = false }

        // A run still holds the slot even when the status reads idle: its backup
        // may not have appeared yet, or its end may not be confirmed. Starting
        // here over an open run would also overwrite `openRun` and strand its
        // record. A stranded record no tick has judged yet holds it too.
        guard !isSettling, !hasUnjudgedStrandedRecord(),
            let activity = try? await control.activity(), activity == .idle
        else { return }
        await start(destinationID: destinationID, trigger: .manual)
    }

    /// The earliest future instant any enabled schedule fires, for arming the
    /// caller's timer.
    public func nextWakeUp() async -> Date? {
        let config = (try? configuration.load()) ?? Configuration()
        let scheduled = scheduler.nextWakeUp(
            now: now(), schedules: config.schedules, lastRuns: [:])

        // While paused, nothing can happen before the pause expires, so that is
        // the next instant worth waking for — otherwise the agent would sleep
        // through the expiry and stay dormant until something else woke it. It
        // may wake to find nothing due yet and simply re-arm; one spare wake is
        // cheaper than a pause that never ends on its own.
        let currentState = (try? state.load()) ?? AgentState()
        guard let pausedUntil = currentState.pausedUntil, now() < pausedUntil else {
            return scheduled
        }
        return pausedUntil
    }

    // MARK: - Settling

    /// Whether a run is open, or a stranded one is held: seen non-live and
    /// not yet judged by a tick.
    public var isSettling: Bool {
        openRun != nil || strandedNonLiveSince.keys.contains(where: isHeld)
    }

    private func isAwaitingJudgement(nonLiveSince: Date) -> Bool {
        now().timeIntervalSince(nonLiveSince) < closeConfirmation
    }

    /// Whether a stranded record seen non-live still holds the slot. Its
    /// wait elapsing is not enough: only a tick that judged it releases it,
    /// by closing it or by failing to write the close.
    private func isHeld(_ id: BackupRun.ID) -> Bool {
        strandedNonLiveSince[id] != nil && !unwritableStrandedRuns.contains(id)
    }

    private func heldStrandedRun(in runs: [BackupRun]) -> BackupRun? {
        runs.first { isHeld($0.id) }
    }

    /// Whether history holds a stranded record no tick has judged, counting
    /// one no tick has looked at yet: `backUpNow` can arrive before the first
    /// `evaluate`, between a live tick and the next, or after the wait has
    /// elapsed but before a tick has closed it. Only a record whose closing
    /// write failed does not block, and an unreadable history blocks nothing.
    private func hasUnjudgedStrandedRecord() -> Bool {
        let runs = (try? history.load()) ?? []
        return runs.contains { run in
            run.outcome == .running && run.id != openRun?.id
                && !unwritableStrandedRuns.contains(run.id)
        }
    }

    /// Whether a destination's own run has ended and still awaits judgement
    /// at this scheduled time, so a skipped row's reason would not yet be
    /// true (D16): a held stranded record, whose end is unknown, covers any
    /// time; the open run covers only times after it was first seen non-live,
    /// since it is dated as ending then and was running at earlier ones.
    private func awaitsJudgement(
        _ destinationID: String, at occurrence: Date, heldDestinations: Set<String>
    ) -> Bool {
        if heldDestinations.contains(destinationID) { return true }
        guard let open = openRun, open.destinationID == destinationID,
            let nonLiveSince = open.nonLiveSince
        else { return false }
        return occurrence > nonLiveSince
    }

    // MARK: - Stop

    /// Records that the user asked Escapement to stop the running backup. A run
    /// that was seen running and has since gone had already ended, so the
    /// request is not what ended it.
    public func noteStopRequested() {
        if let open = openRun, open.observedRunning, open.nonLiveSince != nil { return }
        openRun?.observedStopping = true
    }

    // MARK: - Pause

    /// The current pause state, for the menu bar extra and the GUI's banner.
    public func currentState() -> AgentState {
        (try? state.load()) ?? AgentState()
    }

    /// Suppresses scheduled backups until the given instant, or indefinitely
    /// when `nil`. The runner owns this write because the agent is the sole
    /// writer of `state.json`.
    public func pause(until date: Date?) {
        try? state.mutate { current in
            if let date {
                current.pause(until: date)
            } else {
                current.pauseIndefinitely()
            }
        }
    }

    public func resume() {
        try? state.mutate { $0.resume() }
    }

    // MARK: - Starting

    private func start(destinationID: String, trigger: BackupRun.Trigger) async {
        lastAttempt[destinationID] = now()
        let run = BackupRun(destinationID: destinationID, trigger: trigger, startedAt: now())
        // A run that could not be recorded is not tracked, so it cannot hold
        // the slot. The backup is still requested: a broken history file must
        // not stop backups.
        do {
            try history.append(run)
            openRun = OpenRun(
                id: run.id, destinationID: destinationID, observedRunning: false,
                observedStopping: false)
        } catch {}

        do {
            try await control.startBackup(destinationID: destinationID)
        } catch let error as any PossiblyDispatchedError where error.mayHaveDispatched {
            // The tool stopped answering, but `backupd` may already have the
            // work — and killing `tmutil` does not recall a request it already
            // accepted. Leave the run open and let the ordinary observation
            // path settle it: `closeFinished` gives it `startupGrace` to appear
            // in `tmutil status`, then closes it as "backup did not start" only
            // if it genuinely never did. Recording a failure here instead would
            // both lie about a backup that is running and strand it, to be
            // re-adopted afterwards as a second, external-looking record.
        } catch {
            // A failure to launch the tool is final: close the run now rather
            // than leave it waiting for a backup that will never appear.
            close(run: run, outcome: .failed(reason: String(describing: error)), finishedAt: now())
            openRun = nil
        }
    }

    // MARK: - Closing out runs

    /// Reconciles open `.running` records against what is actually happening,
    /// reclaims the slot from one that is live but has stopped making
    /// progress, and adopts a live backup Escapement did not itself start
    /// (spec 015).
    private func reconcileOpenRuns(activity: BackupActivity) async {
        let runs: [BackupRun]
        do {
            runs = try history.load()
        } catch {
            // No records to see, so none of them can hold the slot.
            strandedNonLiveSince = [:]
            unwritableStrandedRuns = []
            reconcileWithoutHistory(activity: activity)
            return
        }
        let stillOpen = Set(runs.filter { $0.outcome == .running }.map(\.id))
        if let open = openRun, !stillOpen.contains(open.id) { openRun = nil }
        progressSnapshots = progressSnapshots.filter { stillOpen.contains($0.key) }
        progressSince = progressSince.filter { stillOpen.contains($0.key) }
        strandedNonLiveSince = strandedNonLiveSince.filter { stillOpen.contains($0.key) }
        unwritableStrandedRuns.formIntersection(stillOpen)

        // Read at most once in this pass, and only if some run is not live.
        var records: BackupRecordReading?

        for run in runs where run.outcome == .running {
            guard isLive(activity, forDestination: run.destinationID) else {
                if run.id != openRun?.id {
                    strandedNonLiveSince[run.id] = strandedNonLiveSince[run.id] ?? now()
                } else if openRun?.nonLiveSince == nil {
                    openRun?.nonLiveSince = now()
                }
                let reading: BackupRecordReading
                if let records {
                    reading = records
                } else {
                    reading = await readBackupRecords()
                    records = reading
                }
                closeFinished(run: run, records: reading)
                continue
            }
            strandedNonLiveSince[run.id] = nil
            unwritableStrandedRuns.remove(run.id)
            if run.id == openRun?.id { observeLive(activity) }

            let snapshot = ProgressSnapshot(activity)
            if progressSnapshots[run.id] != snapshot {
                progressSnapshots[run.id] = snapshot
                progressSince[run.id] = now()
                continue
            }
            let since = progressSince[run.id] ?? now()
            // The watchdog never acts on a backup Escapement did not start —
            // someone else asked for it, and may be watching it (spec 015
            // §6). Progress is still tracked above so the bookkeeping stays
            // uniform; only the reclaim itself is skipped.
            if now().timeIntervalSince(since) >= stallTimeout, run.trigger != .external {
                await stall(run: run)
                // `stall` just issued `stopBackup()`, so `activity` — captured
                // once at the top of this tick — no longer reflects reality:
                // adopting on it would immediately re-mint the run this tick
                // just stopped, reading its own pre-stop snapshot as a brand
                // new external backup. The next tick's fresh read settles it.
                return
            }
        }

        adoptIfNeeded(activity: activity)
    }

    /// Notes what a status that is live for the open run shows about it.
    private func observeLive(_ activity: BackupActivity) {
        guard let open = openRun else { return }
        openRun?.observedRunning = true
        openRun?.nonLiveSince = nil
        if isStopping(activity, forDestination: open.destinationID) {
            openRun?.observedStopping = true
        }
        if isAfterCopy(activity) { openRun?.observedAfterCopy = true }
    }

    private func isAfterCopy(_ activity: BackupActivity) -> Bool {
        guard case .running(_, let phase, _) = activity else { return false }
        return phase.isAfterCopy
    }

    /// Reads Time Machine's record, publishing whether it could be read so the
    /// app can say what kind of result the user is getting. Only the agent can
    /// know that: the grant belongs to its process.
    private func readBackupRecords() async -> BackupRecordReading {
        let reading = await control.backupRecords()
        hasReadRecords = true
        let readable = reading != .unreadable
        if (try? state.load())?.backupRecordReadable != readable {
            try? state.mutate { $0.setBackupRecordReadable(readable) }
        }
        return reading
    }

    /// The tick's reconciliation when the history cannot be read. There is no
    /// record to judge or write, so the open run only holds the slot until it
    /// has been non-live for `closeConfirmation`, and is then dropped.
    private func reconcileWithoutHistory(activity: BackupActivity) {
        guard let open = openRun else { return }
        guard !isLive(activity, forDestination: open.destinationID) else {
            observeLive(activity)
            return
        }
        let since = open.nonLiveSince ?? now()
        openRun?.nonLiveSince = since
        if now().timeIntervalSince(since) >= closeConfirmation { openRun = nil }
    }

    /// Adopts a live backup Escapement did not start as an ordinary history
    /// record (spec 015 §1). Conditions 1 and 3 are checked first since they
    /// are free; condition 2 re-reads history rather than trusting `runs`
    /// above, which is a snapshot taken before this method's loop closed
    /// whatever it closed — filtering that stale copy would refuse to adopt
    /// on exactly the tick a run closes and an external one is already live.
    ///
    /// Condition 2 looks only at the destination the status names (spec 020
    /// D2a): it keeps a stranded record's own backup from being adopted a
    /// second time, and a record of another destination cannot be that one.
    private func adoptIfNeeded(activity: BackupActivity) {
        guard case .running(let destinationID, _, _) = activity, let destinationID else { return }
        guard openRun == nil else { return }
        let stillRunning = ((try? history.load()) ?? []).contains {
            $0.outcome == .running && $0.destinationID == destinationID
        }
        guard !stillRunning else { return }

        let run = BackupRun(destinationID: destinationID, trigger: .external, startedAt: now())
        // Unrecorded, it is not adopted at all, and costs the destination no
        // cooldown: Escapement did not ask for this backup. The next tick
        // tries again.
        do {
            try history.append(run)
        } catch {
            return
        }
        openRun = OpenRun(
            id: run.id, destinationID: destinationID, observedRunning: true,
            observedStopping: false, observedAfterCopy: isAfterCopy(activity))
        lastAttempt[destinationID] = now()
    }

    /// Closes a `.running` record whose backup is not live, if it can be
    /// judged yet (spec 020 D11).
    private func closeFinished(run: BackupRun, records: BackupRecordReading) {
        var entry: DestinationRecord?
        if case .readable(let entries) = records { entry = entries[run.destinationID] }
        // A snapshot newer than the run is the only proof of completion.
        let hasNewSnapshot = entry?.latestSnapshot.map { $0 > run.startedAt } ?? false

        guard let open = openRun, open.id == run.id else {
            closeStranded(run: run, snapshot: hasNewSnapshot ? entry?.latestSnapshot : nil)
            return
        }

        // Dated to when the backup was first seen gone, not to when it is judged.
        let finishedAt = open.nonLiveSince ?? now()
        if hasNewSnapshot {
            close(run: run, outcome: .completed, finishedAt: finishedAt)
        } else {
            guard let outcome = outcomeWithoutSnapshot(of: open, run: run, entry: entry)
            else { return }
            close(run: run, outcome: outcome, finishedAt: finishedAt)
            // An unconfirmed run is retried after the cooldown, counted from
            // when it was judged rather than from when it started.
            if outcome == .unconfirmed { lastAttempt[run.destinationID] = now() }
        }
        openRun = nil
    }

    /// Closes a record stranded by a previous process, which left no
    /// observations to judge it by. A newer snapshot completes it at once, and
    /// dates it, since its end was not seen. Without one it waits, because the
    /// snapshot date can reach the record after the status reads idle, and is
    /// then closed honestly as interrupted rather than left open forever.
    private func closeStranded(run: BackupRun, snapshot: Date?) {
        let written: Bool
        if let snapshot {
            written = close(run: run, outcome: .completed, finishedAt: min(snapshot, now()))
        } else {
            let since = strandedNonLiveSince[run.id] ?? now()
            guard !isAwaitingJudgement(nonLiveSince: since) else { return }
            written = close(
                run: run, outcome: .failed(reason: "interrupted"), finishedAt: since)
        }
        if written {
            strandedNonLiveSince[run.id] = nil
        } else {
            unwritableStrandedRuns.insert(run.id)
        }
    }

    /// The outcome of the open run when nothing proves it completed, or `nil`
    /// while it is too soon to say.
    private func outcomeWithoutSnapshot(
        of open: OpenRun, run: BackupRun, entry: DestinationRecord?
    ) -> BackupRun.Outcome? {
        guard let nonLiveSince = open.nonLiveSince,
            now().timeIntervalSince(nonLiveSince) >= closeConfirmation
        else { return nil }

        if open.observedStopping { return .cancelled }
        if !open.observedRunning {
            // Give a just-started backup time to appear before judging it.
            if now().timeIntervalSince(run.startedAt) < startupGrace { return nil }
            return .failed(reason: "backup did not start")
        }
        // With the entry in hand, its silence is evidence. Not for an external
        // run, whose `startedAt` is when it was first seen and may be later
        // than the snapshot it did produce.
        if let entry, run.trigger != .external {
            var reason = "no backup was recorded"
            if let result = entry.result, result != 0 {
                reason += " (Time Machine result \(result))"
            }
            return .failed(reason: reason)
        }
        return open.observedAfterCopy ? .completed : .unconfirmed
    }

    /// A run that is live but has reported no change — same phase, same
    /// bytes, same files — for `stallTimeout`. Stopping it is safe: Time
    /// Machine's in-progress bundle is incremental, so the next attempt
    /// resumes rather than restarting from zero.
    private func stall(run: BackupRun) async {
        try? await control.stopBackup()
        close(run: run, outcome: .failed(reason: "stalled"), finishedAt: now())
        if run.id == openRun?.id { openRun = nil }
    }

    /// Writes the run's outcome, returning whether history took it.
    @discardableResult
    private func close(run: BackupRun, outcome: BackupRun.Outcome, finishedAt: Date) -> Bool {
        var closed = run
        closed.finishedAt = finishedAt
        closed.outcome = outcome
        progressSnapshots[run.id] = nil
        progressSince[run.id] = nil
        do {
            try history.update(closed)
            return true
        } catch {
            return false
        }
    }

    private func isLive(_ activity: BackupActivity, forDestination id: String) -> Bool {
        switch activity {
        case .idle:
            return false
        case .running(let destinationID, _, _), .stopping(let destinationID):
            // A nil destination in the status means "some backup is live"; we
            // cannot attribute it elsewhere, so we treat it as ours.
            return destinationID == nil || destinationID == id
        }
    }

    private func isStopping(_ activity: BackupActivity, forDestination id: String) -> Bool {
        guard case .stopping(let destinationID) = activity else { return false }
        return destinationID == nil || destinationID == id
    }

    // MARK: - Trigger classification

    private func triggerFor(
        destinationID: String, schedules: [DestinationSchedule], lastRuns: [String: Date]
    ) -> BackupRun.Trigger {
        guard let schedule = schedules.first(where: { $0.destinationID == destinationID }),
            let occurrence = scheduler.dueOccurrence(
                for: schedule, now: now(), lastRuns: lastRuns)
        else { return .scheduled }
        return now().timeIntervalSince(occurrence) > missedGrace ? .missed : .scheduled
    }

    // MARK: - Backoff

    /// The retry gap for a destination with this many consecutive attempts
    /// that did not complete: the base cooldown, doubled per failure beyond
    /// the first, capped at `maxRetryCooldown`.
    private func cooldown(consecutiveFailures failures: Int) -> TimeInterval {
        guard failures > 0 else { return retryCooldown }
        return min(retryCooldown * pow(2, Double(failures - 1)), maxRetryCooldown)
    }

    /// How many attempts on this destination, most recent first, failed or
    /// were cancelled before the streak was broken by one that completed or
    /// ended unconfirmed. A `.skipped` occurrence was not an attempt and does not
    /// break or extend the streak.
    private static func consecutiveFailures(for destinationID: String, in runs: [BackupRun]) -> Int
    {
        let relevant = runs.filter { $0.destinationID == destinationID }
            .sorted { $0.startedAt > $1.startedAt }
        var count = 0
        for run in relevant {
            switch run.outcome {
            case .completed, .unconfirmed: return count
            case .failed, .cancelled: count += 1
            case .running, .skipped: continue
            }
        }
        return count
    }

    /// The scheduled destinations still waiting out a retry cooldown.
    private func coolingDestinations(
        among schedules: [DestinationSchedule], runs: [BackupRun]
    ) -> Set<String> {
        Set(
            schedules.map(\.destinationID).filter { destinationID in
                guard let last = lastAttempt[destinationID] else { return false }
                let wait = cooldown(
                    consecutiveFailures: Self.consecutiveFailures(for: destinationID, in: runs))
                return now().timeIntervalSince(last) < wait
            })
    }

    // MARK: - Removed destinations

    /// Fetches the destination list if it has not been asked for within
    /// `destinationListMaxAge`. A failed fetch keeps the previous list.
    private func refreshDestinationList() async {
        if let last = destinationsFetchedAt,
            now().timeIntervalSince(last) <= destinationListMaxAge
        {
            return
        }
        destinationsFetchedAt = now()
        guard let destinations = try? await control.destinations() else { return }
        listedDestinationIDs = Set(destinations.map(\.id))
    }

    /// The scheduled destinations Time Machine no longer lists. Nothing is
    /// absent until a fetch has succeeded.
    private func absentDestinations(among schedules: [DestinationSchedule]) -> Set<String> {
        guard let listedDestinationIDs else { return [] }
        return Set(schedules.map(\.destinationID)).subtracting(listedDestinationIDs)
    }

    // MARK: - Skipped occurrences

    /// Why this tick's due destinations are not starting.
    private struct Blockage {
        let startingID: String?
        let winnerID: String?
        let isBusy: Bool
        let holderID: String?
        let cooling: Set<String>

        /// The reason stored on, and shown for, a skipped row.
        func reason(for destinationID: String, in runs: [BackupRun]) -> String {
            let taken = winnerID != nil && winnerID != destinationID
            if isBusy || taken {
                return holderID == destinationID
                    ? "the previous backup was still running"
                    : "waiting for another destination's backup"
            }
            let newestAttempt = runs
                .filter {
                    if case .skipped = $0.outcome { return false }
                    return $0.destinationID == destinationID
                }
                .max { $0.startedAt < $1.startedAt }
            if cooling.contains(destinationID), case .failed = newestAttempt?.outcome {
                return "waiting to retry after a failure"
            }
            return "waiting to retry"
        }
    }

    /// Records one `.skipped` entry for every due destination this tick did
    /// not start, for its newest scheduled time, so each missed time yields one
    /// entry however many ticks it stays blocked.
    ///
    /// A destination with a run started at or after that time was attempted,
    /// not skipped, and already has its own record of what happened. One whose
    /// own run awaits judgement for that time gets its row, if any, once that
    /// is decided.
    private func recordSkipped(
        due: [(destinationID: String, occurrence: Date, latestOccurrence: Date)],
        blockage: Blockage,
        heldDestinations: Set<String>,
        lastAttempts: [String: Date],
        runs: [BackupRun]
    ) {
        let alreadyRecorded = Set(
            runs.compactMap { run -> String? in
                guard case .skipped = run.outcome else { return nil }
                return skipKey(destinationID: run.destinationID, occurrence: run.startedAt)
            })
        for (destinationID, _, latest) in due where destinationID != blockage.startingID {
            if awaitsJudgement(destinationID, at: latest, heldDestinations: heldDestinations) {
                continue
            }
            if let attempted = lastAttempts[destinationID], attempted >= latest { continue }
            let key = skipKey(destinationID: destinationID, occurrence: latest)
            guard !alreadyRecorded.contains(key) else { continue }
            let run = BackupRun(
                destinationID: destinationID, trigger: .scheduled, startedAt: latest,
                finishedAt: now(),
                outcome: .skipped(reason: blockage.reason(for: destinationID, in: runs)))
            try? history.append(run)
        }
    }

    private func skipKey(destinationID: String, occurrence: Date) -> String {
        "\(destinationID)|\(occurrence.timeIntervalSinceReferenceDate)"
    }

    // MARK: - Waiting state

    /// Publishes why a due backup could not start, for the GUI and the menu
    /// bar extra, and clears it the instant one does. A destination held back
    /// by its own retry cooldown shows as blocked too: the UI should not go
    /// silent just because the cause is self-inflicted. `since` is carried
    /// forward across ticks rather than reset, so the UI can show how
    /// long the block has lasted.
    private func updateWaiting(
        due: [(destinationID: String, occurrence: Date, latestOccurrence: Date)],
        excluding startingID: String?,
        holderID: String?,
        currentState: AgentState
    ) {
        let blocked = due.filter { $0.destinationID != startingID }
            .min { $0.occurrence < $1.occurrence }

        guard let blocked else {
            if currentState.waiting != nil { try? state.mutate { $0.setWaiting(nil) } }
            return
        }

        let since =
            if let previous = currentState.waiting,
                previous.blockedDestinationID == blocked.destinationID
            {
                previous.since
            } else {
                now()
            }
        let waiting = AgentState.Waiting(
            blockedDestinationID: blocked.destinationID, holderDestinationID: holderID,
            since: since)
        if currentState.waiting != waiting {
            try? state.mutate { $0.setWaiting(waiting) }
        }
    }

    private func holder(_ activity: BackupActivity) -> String? {
        switch activity {
        case .idle: return nil
        case .running(let destinationID, _, _), .stopping(let destinationID):
            return destinationID
        }
    }
}
