import Foundation
import Testing

@testable import EscapementKit

private func calendar() -> Calendar {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(identifier: "America/Phoenix")!
    cal.locale = Locale(identifier: "en_US_POSIX")
    return cal
}

private func date(_ y: Int, _ mo: Int, _ d: Int, _ h: Int = 0, _ mi: Int = 0) -> Date {
    calendar().date(from: DateComponents(year: y, month: mo, day: d, hour: h, minute: mi))!
}

private func isFailed(_ outcome: BackupRun.Outcome) -> Bool {
    if case .failed = outcome { return true }
    return false
}

/// Builds a runner over temp-file stores with a hand-driven clock and fake TM.
private struct Harness {
    let fake = FakeTimeMachine()
    let clock: TestClock
    let config: ConfigurationStore
    let history: HistoryStore
    let state: StateStore
    let historyURL: URL
    let stateURL: URL
    let startupGrace: TimeInterval
    let retryCooldown: TimeInterval
    let closeConfirmation: TimeInterval
    let destinationListMaxAge: TimeInterval
    private let maxRetryCooldown: TimeInterval
    private let stallTimeout: TimeInterval
    private(set) var runner: SchedulerRunner!
    private let dir: URL

    init(
        now: Date,
        startupGrace: TimeInterval = 120,
        retryCooldown: TimeInterval = 15 * 60,
        closeConfirmation: TimeInterval = 30,
        destinationListMaxAge: TimeInterval = 60,
        maxRetryCooldown: TimeInterval = 12 * 60 * 60,
        stallTimeout: TimeInterval = 2 * 60 * 60
    ) {
        clock = TestClock(now)
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("escapement-runner-\(UUID().uuidString)", isDirectory: true)
        config = ConfigurationStore(url: dir.appendingPathComponent("configuration.json"))
        historyURL = dir.appendingPathComponent("history.json")
        history = HistoryStore(url: historyURL)
        stateURL = dir.appendingPathComponent("state.json")
        state = StateStore(url: stateURL)
        self.startupGrace = startupGrace
        self.retryCooldown = retryCooldown
        self.closeConfirmation = closeConfirmation
        self.destinationListMaxAge = destinationListMaxAge
        self.maxRetryCooldown = maxRetryCooldown
        self.stallTimeout = stallTimeout
        runner = makeRunner()
    }

    /// A runner over the same stores, fake and clock — what a restarted agent
    /// looks like.
    func makeRunner() -> SchedulerRunner {
        SchedulerRunner(
            control: fake,
            configuration: config,
            history: history,
            state: state,
            scheduler: Scheduler(calendar: calendar()),
            now: clock.now,
            startupGrace: startupGrace,
            retryCooldown: retryCooldown,
            maxRetryCooldown: maxRetryCooldown,
            stallTimeout: stallTimeout,
            closeConfirmation: closeConfirmation,
            destinationListMaxAge: destinationListMaxAge)
    }

    func cleanup() { try? FileManager.default.removeItem(at: dir) }

    /// Saves a schedule and lists its destination in the fake, so a scheduled
    /// destination is present unless a test removes it.
    func setSchedule(
        _ id: String, _ recurrence: Recurrence, from: Date, enabled: Bool = true
    ) async throws {
        var c = try config.load()
        c.upsert(
            DestinationSchedule(
                destinationID: id, recurrence: recurrence, isEnabled: enabled,
                effectiveFrom: from))
        try config.save(c)
        await fake.list(id)
    }

    func setDaily(_ id: String, at hour: Int, from: Date, enabled: Bool = true) async throws {
        try await setSchedule(
            id, .daily(times: [TimeOfDay(hour: hour, minute: 0)!])!, from: from, enabled: enabled)
    }

    func setHourly(_ id: String, from: Date) async throws {
        try await setSchedule(id, .hourly(everyHours: 1, minute: 0)!, from: from)
    }

    func setPaused(until: Date) throws {
        var s = try state.load()
        s.pause(until: until)
        try state.save(s)
    }

    /// Reports idle and lets the close be confirmed: idle, evaluate, wait out
    /// `closeConfirmation`, evaluate again.
    func goIdleAndConfirm() async {
        await fake.setActivity(.idle)
        await runner.evaluate()
        clock.advance(by: closeConfirmation)
        await runner.evaluate()
    }
}

/// A live backup of the given destination in the given phase.
private func live(_ id: String?, _ phase: BackupActivity.Phase = .copying) -> BackupActivity {
    .running(destinationID: id, phase: phase, progress: nil)
}

@Suite("SchedulerRunner")
struct SchedulerRunnerTests {

    @Test("starts a due backup and records it as a scheduled run")
    func startsDueBackup() async throws {
        // "Now" is just after the 03:00 occurrence, as it would be when the
        // timer fires on time, so the run is scheduled rather than a catch-up.
        let h = Harness(now: date(2026, 3, 10, 3, 1))
        defer { h.cleanup() }
        try await h.setDaily("A", at: 3, from: date(2026, 3, 9, 12, 0))

        await h.runner.evaluate()

        #expect(await h.fake.startCalls == ["A"])
        let runs = try h.history.load()
        #expect(runs.count == 1)
        #expect(runs[0].destinationID == "A")
        #expect(runs[0].trigger == .scheduled)
        #expect(runs[0].outcome == .running)
    }

    @Test("a failure to launch the tool closes the run immediately")
    func launchFailureClosesRun() async throws {
        // Nothing reached backupd, so there is nothing to wait for.
        let h = Harness(now: date(2026, 3, 10, 3, 1))
        defer { h.cleanup() }
        try await h.setDaily("A", at: 3, from: date(2026, 3, 9, 12, 0))
        await h.fake.setStartFailure(TMUtilController.ToolError.launchFailed(underlying: "nope"))

        await h.runner.evaluate()

        let runs = try h.history.load()
        #expect(runs.count == 1)
        #expect(runs[0].outcome == .failed(reason: "could not run tmutil: nope"))
    }

    @Test("a tmutil that stops answering leaves the run open to be confirmed")
    func timeoutLeavesRunOpen() async throws {
        // `startbackup` timing out says nothing about whether backupd took the
        // work. Closing the run as failed here would both lie and strand the
        // real backup, which would then be re-adopted as a second, external
        // record for the same physical run.
        let h = Harness(now: date(2026, 3, 10, 3, 1))
        defer { h.cleanup() }
        try await h.setDaily("A", at: 3, from: date(2026, 3, 9, 12, 0))
        await h.fake.setStartFailure(
            TMUtilController.ToolError.timedOut(arguments: ["startbackup"]))

        await h.runner.evaluate()

        let afterStart = try h.history.load()
        #expect(afterStart.count == 1)
        #expect(afterStart[0].outcome == .running)

        // The backup was in fact running all along; the next tick sees it.
        await h.fake.setStartFailure(nil)
        await h.fake.setActivity(
            .running(
                destinationID: "A", phase: .copying,
                progress: BackupProgress(fractionCompleted: 0.5)))
        h.clock.advance(by: 60)
        await h.runner.evaluate()

        // Still one record, and it is the original scheduled one — not a second
        // adopted as external.
        let running = try h.history.load()
        #expect(running.count == 1)
        #expect(running[0].id == afterStart[0].id)
        #expect(running[0].trigger == .scheduled)

        await h.fake.setActivity(live("A", .finishing))
        h.clock.advance(by: 60)
        await h.runner.evaluate()
        await h.goIdleAndConfirm()

        let done = try h.history.load()
        #expect(done.count == 1)
        #expect(done[0].outcome == .completed)
    }

    @Test("a backup that never appears after a timeout is closed honestly")
    func timeoutWithNoBackupClosesAsDidNotStart() async throws {
        let h = Harness(now: date(2026, 3, 10, 3, 1))
        defer { h.cleanup() }
        try await h.setDaily("A", at: 3, from: date(2026, 3, 9, 12, 0))
        await h.fake.setStartFailure(
            TMUtilController.ToolError.timedOut(arguments: ["startbackup"]))

        await h.runner.evaluate()
        await h.fake.setStartFailure(nil)

        // Past the startup grace with nothing ever showing up in tmutil status.
        h.clock.advance(by: 60 * 10)
        await h.goIdleAndConfirm()

        let runs = try h.history.load()
        #expect(runs.count == 1)
        #expect(runs[0].outcome == .failed(reason: "backup did not start"))
    }

    @Test("does not start when a backup is already running")
    func noStartWhenBusy() async throws {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        defer { h.cleanup() }
        try await h.setDaily("A", at: 3, from: date(2026, 3, 9, 12, 0))
        await h.fake.setActivity(
            .running(
                destinationID: "B", phase: .copying,
                progress: BackupProgress(fractionCompleted: 0.5)))

        await h.runner.evaluate()

        #expect(await h.fake.startCalls.isEmpty)
        let runs = try h.history.load()
        #expect(runs.count == 2)
        // The due occurrence is recorded as skipped rather than silently
        // dropped — a busy slot must leave a trace in the Activity Log.
        let a = try #require(runs.first { $0.destinationID == "A" })
        if case .skipped = a.outcome {
        } else {
            Issue.record("expected .skipped, got \(a.outcome)")
        }
        // B is a live, unattributed backup with no schedule of its own — it
        // is adopted rather than silently ignored (spec 015).
        let b = try #require(runs.first { $0.destinationID == "B" })
        #expect(b.trigger == .external)
        #expect(b.outcome == .running)
    }

    @Test("closes a run as completed once the backup is observed then stops")
    func completesRun() async throws {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        defer { h.cleanup() }
        try await h.setDaily("A", at: 3, from: date(2026, 3, 9, 12, 0))
        await h.fake.setAutoBecomeRunning(true)

        await h.runner.evaluate()  // starts; fake flips to running
        await h.runner.evaluate()  // observes running -> stays open
        #expect(try h.history.load()[0].outcome == .running)

        await h.fake.setActivity(live("A", .finishing))
        await h.runner.evaluate()  // observes a phase after copying

        h.clock.advance(by: 300)
        await h.goIdleAndConfirm()  // confirmed idle -> completed

        let runs = try h.history.load()
        // Own runs are not adoption candidates (conditions 2 and 3 exclude
        // them throughout), so this stays a single record.
        #expect(runs.count == 1)
        let run = runs[0]
        #expect(run.trigger != .external)
        #expect(run.outcome == .completed)
        #expect(run.finishedAt != nil)
    }

    @Test("does not fail a just-started run before it has had time to appear")
    func startupGrace() async throws {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        defer { h.cleanup() }
        try await h.setDaily("A", at: 3, from: date(2026, 3, 9, 12, 0))
        // Fake stays idle after start (backupd slow to spin up).

        await h.runner.evaluate()  // starts, activity still idle
        h.clock.advance(by: 5)
        await h.runner.evaluate()  // within grace: must not close as failed

        #expect(try h.history.load()[0].outcome == .running)
    }

    @Test("fails a run that never became active after the grace period")
    func failsRunThatNeverStarted() async throws {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        defer { h.cleanup() }
        try await h.setDaily("A", at: 3, from: date(2026, 3, 9, 12, 0))

        await h.runner.evaluate()  // starts, activity stays idle
        h.clock.advance(by: 600)  // well past grace
        await h.goIdleAndConfirm()

        #expect(isFailed(try h.history.load()[0].outcome))
    }

    @Test("records a launch failure as a failed run")
    func launchFailureRecorded() async throws {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        defer { h.cleanup() }
        try await h.setDaily("A", at: 3, from: date(2026, 3, 9, 12, 0))
        await h.fake.setStartFailure(FakeError())

        await h.runner.evaluate()

        let runs = try h.history.load()
        #expect(runs.count == 1)
        #expect(isFailed(runs[0].outcome))
        #expect(runs[0].finishedAt != nil)
    }

    @Test("a failed destination is retried only after the cooldown, not every tick")
    func retryCooldown() async throws {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        defer { h.cleanup() }
        try await h.setDaily("A", at: 3, from: date(2026, 3, 9, 12, 0))

        await h.runner.evaluate()  // attempt 1, stays idle
        h.clock.advance(by: 600)  // past startup grace, within cooldown
        await h.goIdleAndConfirm()  // closes failed; must NOT retry yet
        #expect(isFailed(try h.history.load()[0].outcome))
        #expect(await h.fake.startCalls.count == 1)
        #expect(try h.history.load().count == 1)

        h.clock.advance(by: 370)  // now past the 15-minute cooldown
        await h.runner.evaluate()  // retry permitted
        #expect(await h.fake.startCalls.count == 2)
        #expect(try h.history.load().count == 2)
    }

    @Test("an overdue occurrence is recorded as a missed catch-up")
    func missedTrigger() async throws {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        defer { h.cleanup() }
        // Effective from a week ago; the 03:00 occurrence is long past.
        try await h.setDaily("A", at: 3, from: date(2026, 3, 1, 12, 0))

        await h.runner.evaluate()

        #expect(try h.history.load()[0].trigger == .missed)
    }

    @Test("backUpNow starts a manual run when idle")
    func manualWhenIdle() async throws {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        defer { h.cleanup() }

        await h.runner.backUpNow(destinationID: "A")

        #expect(await h.fake.startCalls == ["A"])
        #expect(try h.history.load()[0].trigger == .manual)
    }

    @Test("backUpNow does nothing while busy")
    func manualWhenBusy() async throws {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        defer { h.cleanup() }
        await h.fake.setActivity(
            .running(
                destinationID: "X", phase: .copying,
                progress: BackupProgress(fractionCompleted: 0.5)))

        await h.runner.backUpNow(destinationID: "A")

        #expect(await h.fake.startCalls.isEmpty)
    }

    @Test("closes a run stranded in running across a restart")
    func closesStrandedRun() async throws {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        defer { h.cleanup() }
        // A record left open by a previous process, with no in-memory memory
        // of it, and the system now idle.
        try h.history.append(
            BackupRun(
                destinationID: "A", trigger: .scheduled,
                startedAt: date(2026, 3, 10, 3, 0)))

        await h.runner.evaluate()
        h.clock.advance(by: h.closeConfirmation)
        await h.runner.evaluate()

        #expect(isFailed(try h.history.load()[0].outcome))
    }

    @Test("nextWakeUp reflects the configured schedules")
    func nextWakeUp() async throws {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        defer { h.cleanup() }
        try await h.setDaily("A", at: 3, from: date(2026, 3, 1))

        let next = await h.runner.nextWakeUp()
        #expect(next == date(2026, 3, 11, 3, 0))
    }

    // MARK: - Pause

    @Test("a due backup does not start while paused")
    func pauseSuppressesScheduledFire() async throws {
        let h = Harness(now: date(2026, 3, 10, 3, 1))
        defer { h.cleanup() }
        try await h.setDaily("A", at: 3, from: date(2026, 3, 9, 12, 0))
        try h.setPaused(until: date(2026, 3, 10, 6, 0))

        await h.runner.evaluate()

        #expect(await h.fake.startCalls.isEmpty)
        #expect(try h.history.load().isEmpty)
    }

    @Test("the schedule fires again once the pause expires")
    func pauseExpiryResumesSchedule() async throws {
        let h = Harness(now: date(2026, 3, 10, 3, 1))
        defer { h.cleanup() }
        try await h.setDaily("A", at: 3, from: date(2026, 3, 9, 12, 0))
        try h.setPaused(until: date(2026, 3, 10, 6, 0))

        await h.runner.evaluate()
        #expect(await h.fake.startCalls.isEmpty)

        h.clock.set(date(2026, 3, 10, 6, 1))
        await h.runner.evaluate()

        #expect(await h.fake.startCalls == ["A"])
    }

    @Test("a manual backUpNow still runs while paused — pause suppresses the schedule, not the user")
    func pauseDoesNotBlockManual() async throws {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        defer { h.cleanup() }
        try h.setPaused(until: date(2026, 3, 10, 18, 0))

        await h.runner.backUpNow(destinationID: "A")

        #expect(await h.fake.startCalls == ["A"])
        #expect(try h.history.load()[0].trigger == .manual)
    }

    @Test("an open run is still closed out while paused")
    func pauseStillReconciles() async throws {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        defer { h.cleanup() }
        // A record stranded open by a previous process, with the system idle.
        try h.history.append(
            BackupRun(
                destinationID: "A", trigger: .scheduled,
                startedAt: date(2026, 3, 10, 3, 0)))
        try h.setPaused(until: date(2026, 3, 10, 18, 0))

        await h.runner.evaluate()
        h.clock.advance(by: h.closeConfirmation)
        await h.runner.evaluate()

        // Pausing must not strand history: bookkeeping continues regardless.
        #expect(isFailed(try h.history.load()[0].outcome))
    }

    // MARK: - Fairness

    @Test("fairness ordering survives a restart because it is derived from history, not memory")
    func fairnessSurvivesRestart() async throws {
        let h = Harness(now: date(2026, 3, 10, 3, 1))
        defer { h.cleanup() }
        // A has never completed, so its due occurrence (from effectiveFrom) is
        // far more overdue than B's. A previous process attempted A recently
        // and failed; that attempt lives only in history, not in this
        // runner's in-memory state, as it would after a restart. B has not
        // been attempted since it completed a week ago.
        try await h.setDaily("A", at: 3, from: date(2026, 3, 1, 12, 0))
        try await h.setDaily("B", at: 3, from: date(2026, 3, 1, 12, 0))
        try h.history.append(
            BackupRun(
                destinationID: "A", trigger: .scheduled,
                startedAt: date(2026, 3, 10, 2, 0),
                finishedAt: date(2026, 3, 10, 2, 5),
                outcome: .failed(reason: "stalled")))
        try h.history.append(
            BackupRun(
                destinationID: "B", trigger: .scheduled,
                startedAt: date(2026, 3, 3, 3, 0),
                finishedAt: date(2026, 3, 3, 3, 5),
                outcome: .completed))

        await h.runner.evaluate()

        #expect(await h.fake.startCalls == ["B"])
    }

    // MARK: - Stall watchdog

    @Test("a run that stops progressing past the stall timeout is stopped and marked stalled")
    func stallWatchdogStopsAStuckRun() async throws {
        let h = Harness(now: date(2026, 3, 10, 3, 1), stallTimeout: 3600)
        defer { h.cleanup() }
        try await h.setDaily("A", at: 3, from: date(2026, 3, 9, 12, 0))
        await h.fake.setAutoBecomeRunning(true)

        await h.runner.evaluate()  // starts; fake flips to running
        await h.runner.evaluate()  // observes running, records the baseline snapshot

        h.clock.advance(by: 3700)  // past the stall timeout with no change at all
        await h.runner.evaluate()

        #expect(await h.fake.stopCalls == 1)
        let run = try h.history.load()[0]
        #expect(isFailed(run.outcome))
        if case .failed(let reason) = run.outcome {
            #expect(reason == "stalled")
        }
    }

    @Test("byte or file movement resets the stall clock even without a phase change")
    func progressChangeResetsStallClock() async throws {
        let h = Harness(now: date(2026, 3, 10, 3, 1), stallTimeout: 3600)
        defer { h.cleanup() }
        try await h.setDaily("A", at: 3, from: date(2026, 3, 9, 12, 0))
        await h.fake.setAutoBecomeRunning(true)

        await h.runner.evaluate()  // starts
        await h.runner.evaluate()  // baseline recorded

        h.clock.advance(by: 3000)  // within the timeout
        await h.fake.setActivity(
            .running(
                destinationID: "A", phase: .copying,
                progress: BackupProgress(fractionCompleted: 0.2, bytesCopied: 500)))
        await h.runner.evaluate()  // progress changed -> resets the baseline

        h.clock.advance(by: 3000)  // 6000s since start, but only 3000s since the reset
        await h.runner.evaluate()

        #expect(await h.fake.stopCalls == 0)
        #expect(try h.history.load()[0].outcome == .running)
    }

    @Test("a phase change alone counts as progress even without byte movement")
    func phaseChangeAloneCountsAsProgress() async throws {
        // Guards against a false positive during a legitimate phase like
        // Thinning that reports no byte movement of its own.
        let h = Harness(now: date(2026, 3, 10, 3, 1), stallTimeout: 3600)
        defer { h.cleanup() }
        try await h.setDaily("A", at: 3, from: date(2026, 3, 9, 12, 0))
        await h.fake.setAutoBecomeRunning(true)

        await h.runner.evaluate()  // starts
        await h.runner.evaluate()  // baseline recorded

        h.clock.advance(by: 3000)
        await h.fake.setActivity(.running(destinationID: "A", phase: .thinning, progress: nil))
        await h.runner.evaluate()  // phase changed -> resets the baseline

        h.clock.advance(by: 3000)
        await h.runner.evaluate()

        #expect(await h.fake.stopCalls == 0)
        #expect(try h.history.load()[0].outcome == .running)
    }

    // MARK: - Backoff

    @Test("consecutive non-completing attempts lengthen the retry cooldown exponentially")
    func backoffLengthensCooldownExponentially() async throws {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        defer { h.cleanup() }
        try await h.setDaily("A", at: 3, from: date(2026, 3, 9, 12, 0))

        // Attempt 1 fails.
        await h.runner.evaluate()
        h.clock.advance(by: 600)
        await h.goIdleAndConfirm()  // closes failed #1
        #expect(await h.fake.startCalls.count == 1)

        // The base cooldown (900s) has elapsed since attempt 1 started;
        // attempt 2 begins and also fails.
        h.clock.advance(by: 370)  // 1000s since attempt 1's start
        await h.runner.evaluate()
        #expect(await h.fake.startCalls.count == 2)
        h.clock.advance(by: 600)
        await h.goIdleAndConfirm()  // closes failed #2

        // Two consecutive failures require 2x the base cooldown (1800s), not
        // the flat 900s that a single failure would.
        h.clock.advance(by: 870)  // 1500s since attempt 2's start: still short
        await h.runner.evaluate()
        #expect(await h.fake.startCalls.count == 2)

        h.clock.advance(by: 301)  // 1801s since attempt 2's start: enough
        await h.runner.evaluate()
        #expect(await h.fake.startCalls.count == 3)
    }

    @Test("a completed run resets the consecutive-failure count")
    func completionResetsBackoff() async throws {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        defer { h.cleanup() }
        try await h.setDaily("A", at: 3, from: date(2026, 3, 9, 12, 0))

        // Attempt 1 fails.
        await h.runner.evaluate()
        h.clock.advance(by: 600)
        await h.goIdleAndConfirm()

        // Attempt 2, after the base cooldown, succeeds.
        h.clock.advance(by: 871)
        await h.fake.setAutoBecomeRunning(true)
        await h.runner.evaluate()
        await h.runner.evaluate()
        await h.fake.setActivity(live("A", .finishing))
        await h.runner.evaluate()
        h.clock.advance(by: 60)
        await h.goIdleAndConfirm()
        #expect(
            try h.history.load().first(where: { $0.destinationID == "A" })?.outcome == .completed)

        // A day later the schedule is due again; attempt 3 fails. If the
        // failure streak had not reset, two in a row would demand 1800s —
        // confirm the base 900s is sufficient instead.
        h.clock.advance(by: 24 * 60 * 60)
        await h.fake.setAutoBecomeRunning(false)
        await h.fake.setActivity(.idle)
        await h.runner.evaluate()  // starts attempt 3
        h.clock.advance(by: 600)
        await h.goIdleAndConfirm()  // closes failed

        h.clock.advance(by: 871)  // base cooldown only
        await h.runner.evaluate()
        #expect(await h.fake.startCalls.count == 4)
    }

    // MARK: - Skipped occurrences

    @Test("a due destination blocked by a busy slot is recorded once as skipped, not once per tick")
    func skippedRecordedOncePerOccurrence() async throws {
        let h = Harness(now: date(2026, 3, 10, 3, 1))
        defer { h.cleanup() }
        try await h.setDaily("A", at: 3, from: date(2026, 3, 9, 12, 0))
        await h.fake.setActivity(.running(destinationID: "B", phase: .copying, progress: nil))

        await h.runner.evaluate()
        h.clock.advance(by: 60)
        await h.runner.evaluate()
        h.clock.advance(by: 60)
        await h.runner.evaluate()

        let skipped = try h.history.load().filter {
            if case .skipped = $0.outcome { return true }
            return false
        }
        #expect(skipped.count == 1)
        #expect(skipped[0].destinationID == "A")
    }

    @Test("the destination that starts is not itself recorded as skipped")
    func startedDestinationNotRecordedSkipped() async throws {
        let h = Harness(now: date(2026, 3, 10, 3, 1))
        defer { h.cleanup() }
        try await h.setDaily("A", at: 3, from: date(2026, 3, 9, 12, 0))

        await h.runner.evaluate()

        let skipped = try h.history.load().filter {
            if case .skipped = $0.outcome { return true }
            return false
        }
        #expect(skipped.isEmpty)
    }

    // MARK: - Waiting state

    @Test("AgentState.waiting is set while a due backup is blocked and cleared once one starts")
    func waitingStateReflectsBlocking() async throws {
        let h = Harness(now: date(2026, 3, 10, 3, 1))
        defer { h.cleanup() }
        try await h.setDaily("A", at: 3, from: date(2026, 3, 9, 12, 0))
        // B is live with no schedule of its own, so it is adopted (spec 015)
        // rather than being an unattributed busy slot — the destination the
        // waiting state should still name as the holder either way.
        await h.fake.setActivity(.running(destinationID: "B", phase: .copying, progress: nil))

        await h.runner.evaluate()

        let waiting = try h.state.load().waiting
        #expect(waiting?.blockedDestinationID == "A")
        #expect(waiting?.holderDestinationID == "B")

        await h.fake.setActivity(.idle)
        h.clock.advance(by: 10)
        await h.runner.evaluate()  // arms B's close confirmation; still blocked

        let stillWaiting = try h.state.load().waiting
        #expect(stillWaiting?.blockedDestinationID == "A")
        #expect(stillWaiting?.holderDestinationID == nil)  // idle, so no named holder

        h.clock.advance(by: h.closeConfirmation)
        await h.runner.evaluate()  // B's confirmed idle closes it; A can start

        #expect(try h.state.load().waiting == nil)
    }

    @Test("waiting.since is set once and does not reset on every blocked tick")
    func waitingSincePersistsAcrossTicks() async throws {
        let h = Harness(now: date(2026, 3, 10, 3, 1))
        defer { h.cleanup() }
        try await h.setDaily("A", at: 3, from: date(2026, 3, 9, 12, 0))
        await h.fake.setActivity(.running(destinationID: "B", phase: .copying, progress: nil))

        await h.runner.evaluate()
        let firstSince = try h.state.load().waiting?.since

        h.clock.advance(by: 120)
        await h.runner.evaluate()
        let secondSince = try h.state.load().waiting?.since

        #expect(firstSince != nil)
        #expect(firstSince == secondSince)
    }

    @Test("waiting during a retry cooldown reports no holder — the slot is genuinely idle")
    func waitingDuringCooldownHasNoHolder() async throws {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        defer { h.cleanup() }
        try await h.setDaily("A", at: 3, from: date(2026, 3, 9, 12, 0))

        await h.runner.evaluate()
        h.clock.advance(by: 600)
        await h.goIdleAndConfirm()  // closes failed, still within cooldown -> blocked
        #expect(isFailed(try h.history.load()[0].outcome))

        let waiting = try h.state.load().waiting
        #expect(waiting?.blockedDestinationID == "A")
        #expect(waiting?.holderDestinationID == nil)
    }

    @Test("nextWakeUp returns the pause expiry so the agent resumes on its own")
    func nextWakeUpDuringPause() async throws {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        defer { h.cleanup() }
        try await h.setDaily("A", at: 3, from: date(2026, 3, 1))
        try h.setPaused(until: date(2026, 3, 10, 18, 0))

        // Without this the agent would sleep past the expiry and stay dormant
        // until something else happened to wake it.
        #expect(await h.runner.nextWakeUp() == date(2026, 3, 10, 18, 0))
    }

    @Test("a long pause does not fire a burst of catch-up backups when it ends")
    func pauseDoesNotCauseCatchUpBurst() async throws {
        // Paused across three days of a daily 03:00 schedule. When it ends the
        // engine must run one backup, not one per missed occurrence.
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        defer { h.cleanup() }
        try await h.setDaily("A", at: 3, from: date(2026, 3, 1))
        try h.setPaused(until: date(2026, 3, 13, 12, 0))

        // Up to but not including the expiry instant — the pause window is
        // half-open, so noon on the 13th is already resumed.
        for day in 10...12 {
            h.clock.set(date(2026, 3, day, 12, 0))
            await h.runner.evaluate()
        }
        #expect(await h.fake.startCalls.isEmpty)

        // Pause over: exactly one catch-up, and no second one on the next tick.
        h.clock.set(date(2026, 3, 13, 12, 1))
        await h.runner.evaluate()
        #expect(await h.fake.startCalls.count == 1)

        h.clock.advance(by: 30)
        await h.runner.evaluate()
        #expect(await h.fake.startCalls.count == 1)
    }

    @Test("nextWakeUp ignores a pause that has already expired")
    func nextWakeUpAfterPauseExpired() async throws {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        defer { h.cleanup() }
        try await h.setDaily("A", at: 3, from: date(2026, 3, 1))
        try h.setPaused(until: date(2026, 3, 10, 9, 0))

        #expect(await h.runner.nextWakeUp() == date(2026, 3, 11, 3, 0))
    }
}

@Suite("External backup detection")
struct ExternalBackupDetectionTests {

    @Test("a live external backup is adopted as an ordinary history record")
    func adoptsExternalBackup() async throws {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        defer { h.cleanup() }
        await h.fake.setActivity(.running(destinationID: "A", phase: .copying, progress: nil))

        await h.runner.evaluate()
        var runs = try h.history.load()
        #expect(runs.count == 1)
        #expect(runs[0].destinationID == "A")
        #expect(runs[0].trigger == .external)
        #expect(runs[0].outcome == .running)

        await h.fake.setActivity(live("A", .finishing))
        await h.runner.evaluate()
        await h.fake.setActivity(.idle)
        await h.runner.evaluate()  // first non-live poll only arms confirmation
        #expect(try h.history.load()[0].outcome == .running)

        h.clock.advance(by: h.closeConfirmation)
        await h.runner.evaluate()  // confirmed non-live: closes
        runs = try h.history.load()
        #expect(runs[0].outcome == .completed)
        #expect(runs[0].finishedAt != nil)
    }

    @Test("an external backup is adopted once, not once per tick")
    func adoptsOnce() async throws {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        defer { h.cleanup() }
        await h.fake.setActivity(.running(destinationID: "A", phase: .copying, progress: nil))

        await h.runner.evaluate()
        await h.runner.evaluate()
        await h.runner.evaluate()

        #expect(try h.history.load().count == 1)
    }

    @Test("a nil destination id is never adopted")
    func nilDestinationNotAdopted() async throws {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        defer { h.cleanup() }
        await h.fake.setActivity(.running(destinationID: nil, phase: .copying, progress: nil))

        await h.runner.evaluate()
        await h.runner.evaluate()
        #expect(try h.history.load().isEmpty)

        await h.fake.setActivity(.idle)
        await h.runner.evaluate()
        #expect(try h.history.load().isEmpty)
    }

    @Test("a backup first observed already stopping is not adopted")
    func stoppingNotAdopted() async throws {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        defer { h.cleanup() }
        await h.fake.setActivity(.stopping(destinationID: "A"))

        await h.runner.evaluate()

        #expect(try h.history.load().isEmpty)
    }

    @Test("an external backup on another destination is not adopted while a run awaits its startup grace")
    func noOverlapDuringStartupGrace() async throws {
        let h = Harness(now: date(2026, 3, 10, 3, 1))
        defer { h.cleanup() }
        try await h.setDaily("A", at: 3, from: date(2026, 3, 9, 12, 0))
        // Fake stays idle after start (autoBecomeRunning left off), so A sits
        // inside its startup grace throughout.

        await h.runner.evaluate()  // starts A
        await h.fake.setActivity(.running(destinationID: "B", phase: .copying, progress: nil))
        await h.runner.evaluate()
        h.clock.advance(by: h.closeConfirmation)  // confirmed non-live, still in grace
        await h.runner.evaluate()

        let runs = try h.history.load()
        #expect(runs.count == 1)
        #expect(runs[0].destinationID == "A")
        #expect(runs[0].outcome == .running)
    }

    @Test("adopts a new external backup on the same tick a run closes")
    func adoptsOnSameTickAnotherCloses() async throws {
        let h = Harness(now: date(2026, 3, 10, 3, 1))
        defer { h.cleanup() }
        try await h.setDaily("A", at: 3, from: date(2026, 3, 9, 12, 0))
        await h.fake.setAutoBecomeRunning(true)

        await h.runner.evaluate()  // starts A; fake flips to running(A)
        await h.runner.evaluate()  // observes A running -> stays open

        // A's own activity is replaced by B's in one step, as it would be if
        // A finished and B started between polls: this tick's reconciliation
        // must close A from a *fresh* read, not the stale pre-loop snapshot,
        // or it will wrongly refuse to adopt B.
        await h.fake.setActivity(live("A", .finishing))
        await h.runner.evaluate()
        await h.fake.setActivity(.running(destinationID: "B", phase: .copying, progress: nil))
        await h.runner.evaluate()
        h.clock.advance(by: h.closeConfirmation)
        await h.runner.evaluate()

        let runs = try h.history.load()
        #expect(runs.count == 2)
        let a = try #require(runs.first { $0.destinationID == "A" })
        let b = try #require(runs.first { $0.destinationID == "B" })
        #expect(a.trigger == .scheduled)
        #expect(a.outcome == .completed)
        #expect(b.trigger == .external)
        #expect(b.outcome == .running)
    }

    @Test("a stopped external backup closes as cancelled, not completed")
    func externalCancellation() async throws {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        defer { h.cleanup() }
        await h.fake.setActivity(.running(destinationID: "A", phase: .copying, progress: nil))
        await h.runner.evaluate()  // adopt

        await h.fake.setActivity(.stopping(destinationID: "A"))
        await h.runner.evaluate()  // observes stopping -> observedStopping = true

        await h.goIdleAndConfirm()

        let runs = try h.history.load()
        #expect(runs.count == 1)
        #expect(runs[0].outcome == .cancelled)
    }

    @Test("Escapement's own stopped run also closes as cancelled, not completed")
    func ownRunStoppedClosesAsCancelled() async throws {
        let h = Harness(now: date(2026, 3, 10, 3, 1))
        defer { h.cleanup() }
        try await h.setDaily("A", at: 3, from: date(2026, 3, 9, 12, 0))
        await h.fake.setAutoBecomeRunning(true)

        await h.runner.evaluate()  // starts; fake flips to running
        await h.runner.evaluate()  // observes running

        // The GUI/menu-bar Stop command calls this directly, with no
        // knowledge of which run is open — exactly what the fake models.
        try await h.fake.stopBackup()
        await h.runner.evaluate()  // observes stopping -> observedStopping = true

        await h.goIdleAndConfirm()

        #expect(try h.history.load()[0].outcome == .cancelled)
    }

    @Test("a manual Stop reaches an adopted run — it is not restricted to Escapement's own")
    func manualStopReachesAdoptedRun() async throws {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        defer { h.cleanup() }
        await h.fake.setActivity(.running(destinationID: "A", phase: .copying, progress: nil))
        await h.runner.evaluate()  // adopt

        try await h.fake.stopBackup()  // the menu bar / AgentCommand.stop path
        await h.runner.evaluate()

        await h.goIdleAndConfirm()

        let runs = try h.history.load()
        #expect(runs.count == 1)
        #expect(runs[0].outcome == .cancelled)
    }

    @Test("a one-poll blip to idle does not duplicate an adopted record")
    func blipDoesNotDuplicate() async throws {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        defer { h.cleanup() }
        await h.fake.setActivity(.running(destinationID: "A", phase: .copying, progress: nil))
        await h.runner.evaluate()
        let id = try h.history.load()[0].id

        await h.fake.setActivity(.idle)
        await h.runner.evaluate()  // arms confirmation
        await h.fake.setActivity(.running(destinationID: "A", phase: .copying, progress: nil))
        await h.runner.evaluate()  // the blip resolves; same open run, not a new one

        var runs = try h.history.load()
        #expect(runs.count == 1)
        #expect(runs[0].id == id)
        #expect(runs[0].outcome == .running)

        await h.fake.setActivity(live("A", .finishing))
        await h.runner.evaluate()
        await h.goIdleAndConfirm()

        runs = try h.history.load()
        #expect(runs.count == 1)
        #expect(runs[0].outcome == .completed)
    }

    @Test("a run awaiting close confirmation holds the slot for the whole tick")
    func pendingConfirmationHoldsSlot() async throws {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        defer { h.cleanup() }
        await h.fake.setActivity(.running(destinationID: "A", phase: .copying, progress: nil))
        await h.runner.evaluate()  // adopt A

        // B is already overdue, so it is this tick's nominal winner — the
        // case the deferral must actually catch.
        try await h.setDaily("B", at: 3, from: date(2026, 3, 1, 12, 0))

        await h.fake.setActivity(live("A", .finishing))
        await h.runner.evaluate()

        await h.fake.setActivity(.idle)
        await h.runner.evaluate()  // arms A's confirmation; must not start B

        #expect(await h.fake.startCalls.isEmpty)
        var runs = try h.history.load()
        #expect(runs.first { $0.destinationID == "A" }?.outcome == .running)
        // B may have a skipped row for its blocked time, but no run.
        #expect(!runs.contains { $0.destinationID == "B" && $0.outcome == .running })

        h.clock.advance(by: h.closeConfirmation)
        await h.runner.evaluate()  // A closes; B starts in the same tick

        #expect(await h.fake.startCalls == ["B"])
        runs = try h.history.load()
        #expect(runs.first { $0.destinationID == "A" }?.outcome == .completed)
        #expect(runs.first { $0.destinationID == "B" }?.outcome == .running)
    }

    @Test("backUpNow also respects a pending close confirmation, not just evaluate()")
    func backUpNowRespectsPendingConfirmation() async throws {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        defer { h.cleanup() }
        await h.fake.setActivity(.running(destinationID: "A", phase: .copying, progress: nil))
        await h.runner.evaluate()  // adopt A

        await h.fake.setActivity(.idle)
        await h.runner.evaluate()  // arms A's confirmation; the idle sample is not trusted yet

        // The GUI/menu bar's own activity read is fooled by the same blip,
        // so the user can still press Back Up Now for another destination.
        await h.runner.backUpNow(destinationID: "B")

        #expect(await h.fake.startCalls.isEmpty)
        var runs = try h.history.load()
        #expect(runs.first { $0.destinationID == "A" }?.outcome == .running)
        #expect(!runs.contains { $0.destinationID == "B" })

        // Once A is genuinely confirmed closed, backUpNow works normally.
        h.clock.advance(by: h.closeConfirmation)
        await h.runner.evaluate()  // A's confirmed idle closes it
        await h.runner.backUpNow(destinationID: "B")

        #expect(await h.fake.startCalls == ["B"])
        runs = try h.history.load()
        #expect(runs.first { $0.destinationID == "B" }?.trigger == .manual)
    }

    @Test("a completed external run advances due-ness like a completed scheduled one")
    func externalCompletionAdvancesDueness() async throws {
        let h = Harness(now: date(2026, 3, 10, 8, 0))
        defer { h.cleanup() }
        try await h.setDaily("A", at: 3, from: date(2026, 3, 1, 12, 0))

        await h.fake.setActivity(.running(destinationID: "A", phase: .copying, progress: nil))
        await h.runner.evaluate()  // adopt at 08:00
        await h.fake.setActivity(live("A", .finishing))
        await h.runner.evaluate()
        await h.goIdleAndConfirm()  // close .completed
        #expect(try h.history.load().first?.outcome == .completed)

        await h.runner.evaluate()  // A must not start again today
        #expect(await h.fake.startCalls.isEmpty)

        h.clock.set(date(2026, 3, 11, 3, 1))
        await h.runner.evaluate()  // due again at the following 03:00
        #expect(await h.fake.startCalls == ["A"])
    }

    @Test("cooldown applies after an adopted run is cancelled, same as any other")
    func cooldownAppliesAfterCancellation() async throws {
        let h = Harness(now: date(2026, 3, 10, 3, 1))
        defer { h.cleanup() }
        try await h.setDaily("A", at: 3, from: date(2026, 3, 9, 12, 0))

        await h.fake.setActivity(.running(destinationID: "A", phase: .copying, progress: nil))
        await h.runner.evaluate()  // adopt
        await h.fake.setActivity(.stopping(destinationID: "A"))
        await h.runner.evaluate()
        await h.goIdleAndConfirm()  // close .cancelled
        #expect(try h.history.load()[0].outcome == .cancelled)

        await h.runner.evaluate()  // A is due again immediately, but cooldown applies
        #expect(await h.fake.startCalls.isEmpty)

        h.clock.advance(by: 16 * 60)  // past the default 15-minute retryCooldown
        await h.runner.evaluate()
        #expect(await h.fake.startCalls == ["A"])
    }

    @Test("an adopted run costs its destination its place in the fairness rotation")
    func adoptedRunCostsFairnessPriority() async throws {
        // No cooldown, so A stays eligible after its unconfirmed close and only
        // the attempt ordering can hand B the slot.
        let h = Harness(now: date(2026, 3, 10, 12, 0), retryCooldown: 0)
        defer { h.cleanup() }
        try await h.setDaily("A", at: 3, from: date(2026, 3, 1, 12, 0))
        try await h.setDaily("B", at: 3, from: date(2026, 3, 1, 12, 0))

        await h.fake.setActivity(.running(destinationID: "A", phase: .copying, progress: nil))
        await h.runner.evaluate()  // adopt A
        h.clock.advance(by: 60)
        await h.goIdleAndConfirm()  // close A; B must win, since A just ran
        #expect(await h.fake.startCalls == ["B"])
    }

    @Test("the stall watchdog does not touch an adopted run")
    func watchdogExemptForExternalRuns() async throws {
        // Paired with `stallWatchdogStopsAStuckRun`: same activity shape,
        // same timeout, same held snapshot — differing only in the trigger.
        let h = Harness(now: date(2026, 3, 10, 3, 1), stallTimeout: 3600)
        defer { h.cleanup() }
        await h.fake.setActivity(.running(destinationID: "A", phase: .copying, progress: nil))

        await h.runner.evaluate()  // adopts A
        await h.runner.evaluate()  // records the baseline snapshot

        h.clock.advance(by: 3700)  // past the stall timeout with no change at all
        await h.runner.evaluate()

        #expect(await h.fake.stopCalls == 0)
        #expect(try h.history.load()[0].outcome == .running)
    }

    @Test("adoption and close-out happen while paused; no scheduled run starts")
    func adoptionWorksWhilePaused() async throws {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        defer { h.cleanup() }
        try await h.setDaily("A", at: 3, from: date(2026, 3, 1, 12, 0))  // due
        try h.setPaused(until: date(2026, 3, 20, 0, 0))

        await h.fake.setActivity(.running(destinationID: "B", phase: .copying, progress: nil))
        await h.runner.evaluate()  // adopts B despite the pause

        #expect(try h.history.load().first { $0.destinationID == "B" }?.trigger == .external)
        #expect(await h.fake.startCalls.isEmpty)  // A's own due schedule stays suppressed

        await h.fake.setActivity(live("B", .finishing))
        await h.runner.evaluate()
        await h.goIdleAndConfirm()

        #expect(try h.history.load().first { $0.destinationID == "B" }?.outcome == .completed)
        #expect(await h.fake.startCalls.isEmpty)
    }

    @Test("a backup that starts and finishes between polls is never recorded")
    func betweenPollsMiss() async throws {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        defer { h.cleanup() }
        await h.fake.setActivity(.running(destinationID: "A", phase: .copying, progress: nil))
        await h.fake.setActivity(.idle)  // both changes land before any evaluate()

        await h.runner.evaluate()

        #expect(try h.history.load().isEmpty)
    }
}

// MARK: - Spec 020

private func isSkipped(_ run: BackupRun) -> Bool {
    if case .skipped = run.outcome { return true }
    return false
}

private func skippedRows(_ h: Harness, for id: String) throws -> [BackupRun] {
    try h.history.load()
        .filter { $0.destinationID == id && isSkipped($0) }
        .sorted { $0.startedAt < $1.startedAt }
}

/// The newest run of a destination that was not a skipped occurrence.
private func newestAttempt(_ h: Harness, _ id: String) throws -> BackupRun {
    try #require(try h.history.load().first { $0.destinationID == id && !isSkipped($0) })
}

private func readableEntry(
    _ id: String, latestSnapshot: Date?, result: Int? = 0
) -> BackupRecordReading {
    .readable([id: DestinationRecord(latestSnapshot: latestSnapshot, result: result)])
}

private let waitingForAnother = "waiting for another destination's backup"

@Suite("Spec 020: choosing what to start")
struct ChoosingTests {

    @Test("T7: a destination in cooldown does not starve an eligible one")
    func coolingDestinationDoesNotStarve() async throws {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        defer { h.cleanup() }
        await h.fake.list("B")
        try await h.setDaily("A", at: 3, from: date(2026, 3, 9, 12, 0))

        await h.runner.evaluate()  // A, attempt 1
        h.clock.advance(by: 600)
        await h.goIdleAndConfirm()  // failed #1
        h.clock.advance(by: 400)
        await h.runner.evaluate()  // A, attempt 2
        h.clock.advance(by: 600)
        await h.goIdleAndConfirm()  // failed #2: A now cools for 30 minutes
        #expect(await h.fake.startCalls == ["A", "A"])

        // B was attempted after A, so A holds the older attempt.
        h.clock.advance(by: 70)
        try h.history.append(
            BackupRun(
                destinationID: "B", trigger: .manual,
                startedAt: h.clock.now().addingTimeInterval(-60),
                finishedAt: h.clock.now().addingTimeInterval(-30),
                outcome: .failed(reason: "unreachable")))
        try await h.setDaily("B", at: 3, from: date(2026, 3, 9, 12, 0))

        await h.runner.evaluate()

        #expect(await h.fake.startCalls == ["A", "A", "B"])
    }

    @Test("T8: an open run holds the slot through its startup grace")
    func openRunHoldsSlotDuringStartupGrace() async throws {
        let h = Harness(now: date(2026, 3, 10, 12, 59))
        defer { h.cleanup() }
        try await h.setDaily("A", at: 3, from: date(2026, 3, 9, 12, 0))
        try await h.setDaily("B", at: 13, from: date(2026, 3, 10, 12, 0))

        await h.runner.evaluate()  // A starts; status stays idle
        h.clock.advance(by: 70)  // B is now due, A still inside its grace
        await h.runner.evaluate()
        h.clock.advance(by: 30)
        await h.runner.evaluate()

        #expect(await h.fake.startCalls == ["A"])
        #expect(try newestAttempt(h, "A").outcome == .running)

        await h.fake.setActivity(live("A", .finishing))
        await h.runner.evaluate()
        await h.goIdleAndConfirm()

        #expect(try newestAttempt(h, "A").outcome == .completed)
        #expect(await h.fake.startCalls == ["A", "B"])
    }

    @Test("T9: Back Up Now is refused during an open run's startup grace")
    func manualRefusedDuringStartupGrace() async throws {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        defer { h.cleanup() }
        try await h.setDaily("A", at: 3, from: date(2026, 3, 9, 12, 0))

        await h.runner.evaluate()  // A starts; status stays idle
        h.clock.advance(by: 5)
        await h.runner.backUpNow(destinationID: "B")

        #expect(await h.fake.startCalls == ["A"])
        #expect(try h.history.load().map(\.destinationID) == ["A"])
    }

    @Test("T9: Back Up Now is refused when the open run has gone idle but not been closed")
    func manualRefusedBeforeTheEndIsNoticed() async throws {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        defer { h.cleanup() }
        try await h.setDaily("A", at: 3, from: date(2026, 3, 9, 12, 0))
        await h.fake.setAutoBecomeRunning(true)

        await h.runner.evaluate()  // A starts
        await h.runner.evaluate()  // observed running
        await h.fake.setActivity(.idle)
        await h.runner.backUpNow(destinationID: "B")  // no evaluate in between

        #expect(await h.fake.startCalls == ["A"])
        #expect(try h.history.load().map(\.destinationID) == ["A"])
    }

    @Test("T10: an unreadable history still backs up and leaves no open run behind")
    func unreadableHistoryKeepsNoOpenRun() async throws {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        defer { h.cleanup() }
        try FileManager.default.createDirectory(
            at: h.historyURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: h.historyURL)

        await h.runner.backUpNow(destinationID: "A")
        await h.runner.backUpNow(destinationID: "B")

        #expect(await h.fake.startCalls == ["A", "B"])
        #expect(try Data(contentsOf: h.historyURL) == Data("not json".utf8))
    }

    @Test("T10: an open run whose record has gone is cleared on the next tick")
    func openRunWithoutARecordIsCleared() async throws {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        defer { h.cleanup() }
        await h.runner.backUpNow(destinationID: "A")
        try Data("[]".utf8).write(to: h.historyURL)

        // Adoption needs an empty slot, so it shows the run was cleared.
        await h.fake.setActivity(live("C"))
        await h.runner.evaluate()
        #expect(try h.history.load().map(\.destinationID) == ["C"])

        await h.fake.setActivity(live("C", .finishing))
        await h.runner.evaluate()
        await h.goIdleAndConfirm()
        await h.runner.backUpNow(destinationID: "B")
        #expect(await h.fake.startCalls == ["A", "B"])
    }
}

@Suite("Spec 020: removed destinations")
struct AbsentDestinationTests {

    @Test("T11: a destination Time Machine does not list is never started and gets no skipped row")
    func absentDestinationIsNeverStarted() async throws {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        defer { h.cleanup() }
        try await h.setDaily("A", at: 3, from: date(2026, 3, 9, 12, 0))
        try await h.setDaily("B", at: 3, from: date(2026, 3, 9, 12, 0))
        await h.fake.unlist("A")
        await h.fake.setAutoBecomeRunning(true)

        await h.runner.evaluate()
        await h.runner.evaluate()
        await h.fake.setActivity(live("B", .finishing))
        await h.runner.evaluate()
        await h.goIdleAndConfirm()
        h.clock.advance(by: 1000)
        await h.runner.evaluate()

        #expect(await h.fake.startCalls == ["B"])
        #expect(try h.history.load().allSatisfy { $0.destinationID == "B" })
    }

    @Test("T11: an absent destination gets no skipped row while another backup is running")
    func absentDestinationNotSkippedWhileBusy() async throws {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        defer { h.cleanup() }
        try await h.setDaily("A", at: 3, from: date(2026, 3, 9, 12, 0))
        try await h.setDaily("B", at: 3, from: date(2026, 3, 9, 12, 0))
        await h.fake.unlist("A")
        await h.fake.setActivity(live("B"))

        await h.runner.evaluate()
        h.clock.advance(by: 300)
        await h.runner.evaluate()

        #expect(await h.fake.startCalls.isEmpty)
        #expect(try h.history.load().allSatisfy { $0.destinationID == "B" })
        #expect(try h.state.load().waiting?.blockedDestinationID != "A")
    }

    @Test("T11: Back Up Now still starts an absent destination")
    func backUpNowStartsAbsentDestination() async throws {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        defer { h.cleanup() }
        try await h.setDaily("A", at: 3, from: date(2026, 3, 9, 12, 0))
        await h.fake.unlist("A")
        await h.fake.setActivity(live(nil))
        await h.runner.evaluate()
        #expect(await h.fake.destinationFetches == 1)

        await h.fake.setActivity(.idle)
        await h.runner.backUpNow(destinationID: "A")

        #expect(await h.fake.startCalls == ["A"])
    }

    @Test("T12: with no successful fetch yet, a failed one leaves nothing absent")
    func failedFirstFetchStartsAsToday() async throws {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        defer { h.cleanup() }
        try await h.setDaily("A", at: 3, from: date(2026, 3, 9, 12, 0))
        await h.fake.setDestinationsFailure(FakeError())

        await h.runner.evaluate()

        #expect(await h.fake.startCalls == ["A"])
    }

    @Test("T12: a failed fetch keeps a listed destination listed")
    func failedFetchKeepsListedDestination() async throws {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        defer { h.cleanup() }
        try await h.setDaily("A", at: 3, from: date(2026, 3, 9, 12, 0))
        await h.fake.setActivity(live(nil))
        await h.runner.evaluate()  // fetch succeeds, listing A

        await h.fake.setDestinationsFailure(FakeError())
        h.clock.advance(by: h.destinationListMaxAge + 1)
        await h.fake.setActivity(.idle)
        await h.runner.evaluate()

        #expect(await h.fake.startCalls == ["A"])
    }

    @Test("T12: a failed fetch keeps an absent destination absent")
    func failedFetchKeepsAbsentDestination() async throws {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        defer { h.cleanup() }
        try await h.setDaily("A", at: 3, from: date(2026, 3, 9, 12, 0))
        await h.fake.unlist("A")
        await h.runner.evaluate()

        await h.fake.setDestinationsFailure(FakeError())
        h.clock.advance(by: h.destinationListMaxAge + 1)
        await h.runner.evaluate()

        #expect(await h.fake.startCalls.isEmpty)
    }

    @Test(
        "T13: the destination list is fetched at most once per maximum age",
        arguments: [false, true])
    func fetchIsThrottled(fetchFails: Bool) async throws {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        defer { h.cleanup() }
        try await h.setDaily("A", at: 3, from: date(2026, 3, 9, 12, 0))
        if fetchFails { await h.fake.setDestinationsFailure(FakeError()) }
        // Busy, so A stays due; the list is wanted whether or not the slot is free.
        await h.fake.setActivity(live(nil))

        for _ in 0..<3 {
            await h.runner.evaluate()
            h.clock.advance(by: 20)
        }
        #expect(await h.fake.destinationFetches == 1)

        h.clock.advance(by: 1)  // 61 s after the first fetch
        await h.runner.evaluate()
        #expect(await h.fake.destinationFetches == 2)
    }

    @Test("T13: nothing is fetched on a tick with nothing due")
    func noFetchWithNothingDue() async throws {
        let h = Harness(now: date(2026, 3, 10, 2, 0))
        defer { h.cleanup() }
        try await h.setDaily("A", at: 3, from: date(2026, 3, 9, 12, 0))

        await h.runner.evaluate()

        #expect(await h.fake.destinationFetches == 0)
    }

    @Test("T14: one live sample without a destination is not proof of completion")
    func nilDestinationSampleDoesNotComplete() async throws {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        defer { h.cleanup() }
        try await h.setDaily("A", at: 3, from: date(2026, 3, 9, 12, 0))

        await h.runner.evaluate()
        await h.fake.setActivity(live(nil))
        await h.runner.evaluate()
        await h.goIdleAndConfirm()

        #expect(try newestAttempt(h, "A").outcome == .unconfirmed)
    }
}

@Suite("Spec 020: Escapement's own Stop")
struct StopRequestTests {

    @Test("T15: a requested stop cancels the run without Stopping being observed")
    func requestedStopCancels() async throws {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        defer { h.cleanup() }
        try await h.setDaily("A", at: 3, from: date(2026, 3, 9, 12, 0))
        await h.fake.setAutoBecomeRunning(true)
        await h.runner.evaluate()
        await h.runner.evaluate()

        await h.runner.noteStopRequested()
        await h.goIdleAndConfirm()

        #expect(try newestAttempt(h, "A").outcome == .cancelled)
    }

    @Test("T15: a stop requested with no open run does nothing")
    func requestedStopWithoutARun() async throws {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        defer { h.cleanup() }
        await h.runner.noteStopRequested()
        #expect(try h.history.load().isEmpty)

        // Nor does it carry over to the next run.
        await h.fake.setAutoBecomeRunning(true)
        await h.runner.backUpNow(destinationID: "A")
        await h.fake.setActivity(live("A", .finishing))
        await h.runner.evaluate()
        await h.goIdleAndConfirm()

        #expect(try newestAttempt(h, "A").outcome == .completed)
    }

    @Test("T15: a stop requested before the run is seen running cancels it")
    func requestedStopBeforeRunningCancels() async throws {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        defer { h.cleanup() }
        try await h.setDaily("A", at: 3, from: date(2026, 3, 9, 12, 0))
        await h.runner.evaluate()  // starts; status stays idle

        h.clock.advance(by: 5)
        await h.runner.noteStopRequested()
        await h.goIdleAndConfirm()  // still inside the startup grace

        #expect(try newestAttempt(h, "A").outcome == .cancelled)
    }

    @Test("T16: a Stopping status without a destination still cancels the open run")
    func nilStoppingCancels() async throws {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        defer { h.cleanup() }
        try await h.setDaily("A", at: 3, from: date(2026, 3, 9, 12, 0))
        await h.fake.setAutoBecomeRunning(true)
        await h.runner.evaluate()
        await h.runner.evaluate()

        await h.fake.setActivity(.stopping(destinationID: nil))
        await h.runner.evaluate()
        await h.goIdleAndConfirm()

        #expect(try newestAttempt(h, "A").outcome == .cancelled)
    }
}

@Suite("Spec 020: skipped rows")
struct SkippedRowTests {

    @Test("T17: each missed scheduled time gets its own row, once")
    func oneRowPerMissedTime() async throws {
        let h = Harness(now: date(2026, 3, 10, 10, 1))
        defer { h.cleanup() }
        try await h.setHourly("B", from: date(2026, 3, 10, 9, 30))
        await h.fake.setActivity(live("A"))

        while h.clock.now() < date(2026, 3, 10, 13, 0) {
            await h.runner.evaluate()
            h.clock.advance(by: 5 * 60)
        }

        let rows = try skippedRows(h, for: "B")
        #expect(
            rows.map(\.startedAt) == [
                date(2026, 3, 10, 10, 0), date(2026, 3, 10, 11, 0), date(2026, 3, 10, 12, 0),
            ])
        #expect(rows.allSatisfy { $0.outcome == .skipped(reason: waitingForAnother) })
        #expect(rows.allSatisfy { $0.trigger == .scheduled && $0.finishedAt != nil })
    }

    @Test("T18: a destination's own long backup is named as the reason")
    func reasonOwnBackupStillRunning() async throws {
        let h = Harness(now: date(2026, 3, 10, 10, 1))
        defer { h.cleanup() }
        try await h.setHourly("A", from: date(2026, 3, 10, 9, 30))
        await h.fake.setAutoBecomeRunning(true)

        await h.runner.evaluate()
        await h.runner.evaluate()
        h.clock.set(date(2026, 3, 10, 11, 2))
        await h.runner.evaluate()

        let rows = try skippedRows(h, for: "A")
        #expect(rows.map(\.startedAt) == [date(2026, 3, 10, 11, 0)])
        #expect(
            rows.map(\.outcome) == [.skipped(reason: "the previous backup was still running")])
    }

    private let stillRunning = BackupRun.Outcome.skipped(
        reason: "the previous backup was still running")

    @Test("T18: an own backup whose status names no destination is named as the reason")
    func reasonOwnBackupWithoutDestination() async throws {
        let h = Harness(now: date(2026, 3, 10, 10, 1))
        defer { h.cleanup() }
        try await h.setHourly("A", from: date(2026, 3, 10, 9, 30))
        await h.runner.evaluate()
        await h.fake.setActivity(live(nil))
        await h.runner.evaluate()

        h.clock.set(date(2026, 3, 10, 11, 2))
        await h.runner.evaluate()

        #expect(try skippedRows(h, for: "A").map(\.outcome) == [stillRunning])
    }

    @Test("T18: an own backup in its startup grace gets its row once seen, naming itself")
    func reasonOwnBackupInStartupGrace() async throws {
        let h = Harness(now: date(2026, 3, 10, 10, 59).addingTimeInterval(50))
        defer { h.cleanup() }
        try await h.setHourly("A", from: date(2026, 3, 10, 9, 30))
        await h.runner.evaluate()  // starts; status stays idle
        #expect(await h.fake.startCalls == ["A"])
        h.clock.advance(by: 5)
        await h.runner.evaluate()  // first idle tick, before 11:00

        h.clock.set(date(2026, 3, 10, 11, 0).addingTimeInterval(20))
        await h.runner.evaluate()
        #expect(try skippedRows(h, for: "A").isEmpty)  // deferred, not judged yet

        h.clock.advance(by: 20)
        await h.fake.setActivity(live("A"))
        await h.runner.evaluate()

        #expect(try skippedRows(h, for: "A").map(\.outcome) == [stillRunning])
    }

    @Test("T18: a run awaiting confirmation writes no row of its own, but still blocks others")
    func reasonOwnBackupAwaitingConfirmation() async throws {
        let h = Harness(now: date(2026, 3, 10, 10, 1))
        defer { h.cleanup() }
        try await h.setHourly("A", from: date(2026, 3, 10, 9, 30))
        try await h.setHourly("B", from: date(2026, 3, 10, 9, 30))
        await h.fake.setAutoBecomeRunning(true)
        await h.runner.evaluate()
        await h.runner.evaluate()

        h.clock.set(date(2026, 3, 10, 10, 59).addingTimeInterval(55))
        await h.fake.setActivity(.idle)
        await h.runner.evaluate()  // first non-live tick
        h.clock.set(date(2026, 3, 10, 11, 0).addingTimeInterval(20))
        await h.runner.evaluate()  // still awaiting confirmation

        #expect(try skippedRows(h, for: "A").isEmpty)
        let others = try skippedRows(h, for: "B")
        #expect(others.map(\.startedAt).last == date(2026, 3, 10, 11, 0))
        #expect(others.allSatisfy { $0.outcome == .skipped(reason: waitingForAnother) })
    }

    @Test("T18: every row of a long cooldown after a failure says so")
    func reasonHoldsThroughALongCooldown() async throws {
        let h = Harness(now: date(2026, 3, 10, 10, 50), retryCooldown: 3 * 60 * 60)
        defer { h.cleanup() }
        try await h.setHourly("A", from: date(2026, 3, 10, 9, 30))
        await h.runner.evaluate()  // starts at 10:50; never appears
        h.clock.advance(by: 130)
        await h.goIdleAndConfirm()

        h.clock.set(date(2026, 3, 10, 11, 1))
        await h.runner.evaluate()
        h.clock.set(date(2026, 3, 10, 12, 1))
        await h.runner.evaluate()

        let rows = try skippedRows(h, for: "A")
        #expect(rows.map(\.startedAt) == [date(2026, 3, 10, 11, 0), date(2026, 3, 10, 12, 0)])
        #expect(
            rows.allSatisfy {
                $0.outcome == .skipped(reason: "waiting to retry after a failure")
            })
    }

    @Test("T18: losing the decision on a free slot is waiting for another destination")
    func reasonLostTheDecision() async throws {
        let h = Harness(now: date(2026, 3, 10, 3, 1))
        defer { h.cleanup() }
        try await h.setDaily("A", at: 3, from: date(2026, 3, 9, 12, 0))
        try await h.setDaily("B", at: 3, from: date(2026, 3, 9, 12, 0))

        await h.runner.evaluate()

        #expect(await h.fake.startCalls == ["A"])
        #expect(
            try skippedRows(h, for: "B").map(\.outcome) == [.skipped(reason: waitingForAnother)])
    }

    @Test("T18: a cooldown after a failure is named as the reason")
    func reasonCooldownAfterFailure() async throws {
        let h = Harness(now: date(2026, 3, 10, 10, 50))
        defer { h.cleanup() }
        try await h.setHourly("A", from: date(2026, 3, 10, 9, 30))

        await h.runner.evaluate()  // starts at 10:50; never appears
        h.clock.advance(by: 130)
        await h.goIdleAndConfirm()
        #expect(isFailed(try newestAttempt(h, "A").outcome))

        h.clock.set(date(2026, 3, 10, 11, 1))
        await h.runner.evaluate()

        let rows = try skippedRows(h, for: "A")
        #expect(rows.map(\.startedAt) == [date(2026, 3, 10, 11, 0)])
        #expect(rows.map(\.outcome) == [.skipped(reason: "waiting to retry after a failure")])
    }

    @Test("T18: a cooldown after anything else is just waiting to retry")
    func reasonCooldownAfterCancellation() async throws {
        let h = Harness(now: date(2026, 3, 10, 10, 50))
        defer { h.cleanup() }
        try await h.setHourly("A", from: date(2026, 3, 10, 9, 30))
        await h.fake.setAutoBecomeRunning(true)

        await h.runner.evaluate()
        await h.fake.setActivity(.stopping(destinationID: "A"))
        await h.runner.evaluate()
        await h.goIdleAndConfirm()
        #expect(try newestAttempt(h, "A").outcome == .cancelled)

        h.clock.set(date(2026, 3, 10, 11, 1))
        await h.runner.evaluate()

        let rows = try skippedRows(h, for: "A")
        #expect(rows.map(\.startedAt) == [date(2026, 3, 10, 11, 0)])
        #expect(rows.map(\.outcome) == [.skipped(reason: "waiting to retry")])
    }

    @Test("T19: after sleeping through several times, only the newest gets a row")
    func sleepLeavesOneRow() async throws {
        let h = Harness(now: date(2026, 3, 10, 10, 1))
        defer { h.cleanup() }
        try await h.setHourly("B", from: date(2026, 3, 10, 9, 30))
        h.clock.advance(by: 6 * 60 * 60)  // asleep: no evaluate
        await h.fake.setActivity(live(nil))

        await h.runner.evaluate()
        h.clock.advance(by: 60)
        await h.runner.evaluate()

        #expect(try skippedRows(h, for: "B").map(\.startedAt) == [date(2026, 3, 10, 16, 0)])
    }

    @Test("T19: a paused agent writes no rows")
    func pausedWritesNoRows() async throws {
        let h = Harness(now: date(2026, 3, 10, 10, 1))
        defer { h.cleanup() }
        try await h.setHourly("B", from: date(2026, 3, 10, 9, 30))
        try h.setPaused(until: date(2026, 3, 10, 18, 0))
        await h.fake.setActivity(live(nil))

        for _ in 0..<3 {
            await h.runner.evaluate()
            h.clock.advance(by: 60 * 60)
        }

        #expect(try h.history.load().isEmpty)
    }

    @Test("T19: a run started at or after the time leaves no row")
    func attemptedTimeLeavesNoRow() async throws {
        let h = Harness(now: date(2026, 3, 10, 16, 20))
        defer { h.cleanup() }
        try await h.setHourly("B", from: date(2026, 3, 10, 9, 30))
        try h.history.append(
            BackupRun(
                destinationID: "B", trigger: .manual, startedAt: date(2026, 3, 10, 16, 0),
                finishedAt: date(2026, 3, 10, 16, 5), outcome: .failed(reason: "unreachable")))
        await h.fake.setActivity(live(nil))

        await h.runner.evaluate()

        #expect(try skippedRows(h, for: "B").isEmpty)
    }
}

/// A runner that has started A at 12:00 and seen it copying.
private func copyingHarness() async throws -> Harness {
    let h = Harness(now: date(2026, 3, 10, 12, 0))
    try await h.setDaily("A", at: 3, from: date(2026, 3, 9, 12, 0))
    await h.fake.setAutoBecomeRunning(true)
    await h.runner.evaluate()
    await h.runner.evaluate()
    return h
}

@Suite("Spec 020: judging a finished run")
struct ClosingRuleTests {

    @Test("T20: a new snapshot completes the run on the first idle tick")
    func snapshotCompletesAtOnce() async throws {
        let h = try await copyingHarness()
        defer { h.cleanup() }
        h.clock.advance(by: 60)
        await h.fake.setRecords(readableEntry("A", latestSnapshot: h.clock.now()))
        await h.fake.setActivity(.idle)

        await h.runner.evaluate()

        #expect(try newestAttempt(h, "A").outcome == .completed)
    }

    @Test("T20: a new snapshot outranks an observed Stopping")
    func snapshotOutranksStop() async throws {
        let h = try await copyingHarness()
        defer { h.cleanup() }
        await h.fake.setActivity(.stopping(destinationID: "A"))
        await h.runner.evaluate()
        h.clock.advance(by: 60)
        await h.fake.setRecords(readableEntry("A", latestSnapshot: h.clock.now()))
        await h.fake.setActivity(.idle)

        await h.runner.evaluate()

        #expect(try newestAttempt(h, "A").outcome == .completed)
    }

    @Test(
        "T21: a new snapshot completes a run that was never seen running",
        arguments: [10.0, 600.0])
    func snapshotCompletesUnseenRun(delay: TimeInterval) async throws {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        defer { h.cleanup() }
        try await h.setDaily("A", at: 3, from: date(2026, 3, 9, 12, 0))
        await h.runner.evaluate()  // status never leaves idle

        h.clock.advance(by: delay)
        await h.fake.setRecords(readableEntry("A", latestSnapshot: h.clock.now()))
        await h.runner.evaluate()

        #expect(try newestAttempt(h, "A").outcome == .completed)
    }

    /// A harness holding a run left `.running` by a previous process, whose
    /// entry's newest snapshot is `snapshot`.
    private func strandedHarness(snapshot: Date) async throws -> Harness {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        try h.history.append(
            BackupRun(
                destinationID: "A", trigger: .scheduled, startedAt: date(2026, 3, 10, 3, 0)))
        await h.fake.setRecords(readableEntry("A", latestSnapshot: snapshot))
        return h
    }

    @Test("T22: a stranded run with a newer snapshot closes as completed")
    func strandedRunWithSnapshot() async throws {
        let h = try await strandedHarness(snapshot: date(2026, 3, 10, 3, 30))
        defer { h.cleanup() }

        await h.makeRunner().evaluate()

        #expect(try newestAttempt(h, "A").outcome == .completed)
    }

    @Test("T22: a stranded run without a newer snapshot is interrupted once confirmed idle")
    func strandedRunWithoutSnapshot() async throws {
        let h = try await strandedHarness(snapshot: date(2026, 3, 9, 3, 30))
        defer { h.cleanup() }
        let restarted = h.makeRunner()

        await restarted.evaluate()
        #expect(try newestAttempt(h, "A").outcome == .running)
        h.clock.advance(by: h.closeConfirmation - 1)
        await restarted.evaluate()
        #expect(try newestAttempt(h, "A").outcome == .running)
        h.clock.advance(by: 1)
        await restarted.evaluate()

        let run = try newestAttempt(h, "A")
        #expect(run.outcome == .failed(reason: "interrupted"))
        // It ended when it was first seen gone, not when it was judged.
        #expect(run.finishedAt == date(2026, 3, 10, 12, 0))
    }

    @Test(
        "T23: an entry that recorded nothing fails the run, once confirmed",
        arguments: [
            (Int?.some(0), "no backup was recorded"),
            (Int?.none, "no backup was recorded"),
            (Int?.some(22), "no backup was recorded (Time Machine result 22)"),
        ])
    func noSnapshotIsAFailure(result: Int?, reason: String) async throws {
        let h = try await copyingHarness()
        defer { h.cleanup() }
        await h.fake.setRecords(
            readableEntry("A", latestSnapshot: date(2026, 3, 9, 3, 0), result: result))
        await h.fake.setActivity(.idle)

        await h.runner.evaluate()
        #expect(try newestAttempt(h, "A").outcome == .running)
        h.clock.advance(by: h.closeConfirmation - 1)
        await h.runner.evaluate()
        #expect(try newestAttempt(h, "A").outcome == .running)
        h.clock.advance(by: 1)
        await h.runner.evaluate()

        #expect(try newestAttempt(h, "A").outcome == .failed(reason: reason))
    }

    @Test(
        "T23: an entry that recorded nothing outranks a phase after copying",
        arguments: [BackupActivity.Phase.finishing, .postBackupThinning])
    func silentEntryOutranksAfterCopyPhase(phase: BackupActivity.Phase) async throws {
        let silent = readableEntry("A", latestSnapshot: date(2026, 3, 9, 3, 0))
        #expect(
            try await outcome(after: phase, records: silent)
                == .failed(reason: "no backup was recorded"))
    }

    @Test("T20: a snapshot stamped at the run's start is not later than it")
    func snapshotAtStartIsNotProof() async throws {
        let h = try await copyingHarness()
        defer { h.cleanup() }
        let startedAt = try newestAttempt(h, "A").startedAt
        await h.fake.setRecords(readableEntry("A", latestSnapshot: startedAt))
        await h.fake.setActivity(.idle)

        await h.runner.evaluate()
        #expect(try newestAttempt(h, "A").outcome == .running)

        h.clock.advance(by: h.closeConfirmation)
        await h.runner.evaluate()
        #expect(
            try newestAttempt(h, "A").outcome == .failed(reason: "no backup was recorded"))
    }

    @Test("T27: a phase after copying without a destination counts for the open run")
    func nilDestinationAfterCopyCounts() async throws {
        let h = try await copyingHarness()
        defer { h.cleanup() }
        await h.fake.setActivity(live(nil, .finishing))
        await h.runner.evaluate()

        await h.goIdleAndConfirm()

        #expect(try newestAttempt(h, "A").outcome == .completed)
    }

    @Test("T24: a snapshot that appears before confirmation completes the run")
    func lateSnapshotBeatsFailure() async throws {
        let h = try await copyingHarness()
        defer { h.cleanup() }
        await h.fake.setRecords(readableEntry("A", latestSnapshot: date(2026, 3, 9, 3, 0)))
        await h.fake.setActivity(.idle)
        await h.runner.evaluate()
        #expect(try newestAttempt(h, "A").outcome == .running)

        h.clock.advance(by: 10)
        await h.fake.setRecords(readableEntry("A", latestSnapshot: h.clock.now()))
        await h.runner.evaluate()

        #expect(try newestAttempt(h, "A").outcome == .completed)
    }

    /// An adopted run whose entry's newest snapshot predates the adoption.
    private func adoptedRun(phase: BackupActivity.Phase) async throws -> BackupRun {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        defer { h.cleanup() }
        await h.fake.setRecords(readableEntry("A", latestSnapshot: date(2026, 3, 10, 11, 59)))
        await h.fake.setActivity(live("A", phase))
        await h.runner.evaluate()

        await h.goIdleAndConfirm()

        return try newestAttempt(h, "A")
    }

    @Test("T25: an external run is not failed for its entry's silence")
    func externalRunSeenAfterCopy() async throws {
        let run = try await adoptedRun(phase: .postBackupThinning)
        #expect(run.trigger == .external)
        #expect(run.outcome == .completed)
    }

    @Test("T25: an external run seen only copying is unconfirmed")
    func externalRunSeenOnlyCopying() async throws {
        let run = try await adoptedRun(phase: .copying)
        #expect(run.outcome == .unconfirmed)
    }

    /// Ends A's run after it has reported `phase`, checking it is not judged on
    /// the first idle tick.
    private func outcome(
        after phase: BackupActivity.Phase, records: BackupRecordReading = .unreadable
    ) async throws -> BackupRun.Outcome {
        let h = try await copyingHarness()
        defer { h.cleanup() }
        await h.fake.setRecords(records)
        await h.fake.setActivity(live("A", phase))
        await h.runner.evaluate()
        await h.fake.setActivity(.idle)
        await h.runner.evaluate()
        #expect(try newestAttempt(h, "A").outcome == .running)

        h.clock.advance(by: h.closeConfirmation)
        await h.runner.evaluate()
        return try newestAttempt(h, "A").outcome
    }

    @Test("T26: with no entry for the destination, a phase after copying completes the run")
    func noEntrySeenAfterCopy() async throws {
        let other = readableEntry("OTHER", latestSnapshot: date(2026, 3, 9, 3, 0))
        #expect(try await outcome(after: .finishing, records: other) == .completed)
    }

    @Test("T26: with no entry for the destination, copying only is unconfirmed")
    func noEntrySeenOnlyCopying() async throws {
        let other = readableEntry("OTHER", latestSnapshot: date(2026, 3, 9, 3, 0))
        #expect(try await outcome(after: .copying, records: other) == .unconfirmed)
    }

    @Test(
        "T27: without access, a phase after copying completes the run",
        arguments: [BackupActivity.Phase.finishing, .postBackupThinning])
    func afterCopyPhaseCompletes(phase: BackupActivity.Phase) async throws {
        #expect(try await outcome(after: phase) == .completed)
    }

    @Test("T27: thinning alone is not a phase after copying")
    func thinningDoesNotComplete() async throws {
        #expect(try await outcome(after: .thinning) == .unconfirmed)
    }

    @Test("T28: without access, a run seen only copying is unconfirmed")
    func copyingOnlyIsUnconfirmed() async throws {
        #expect(try await outcome(after: .copying) == .unconfirmed)
    }

    @Test("T28: a phase after copying on another destination does not count")
    func otherDestinationPhaseDoesNotCount() async throws {
        let h = try await copyingHarness()
        defer { h.cleanup() }
        await h.fake.setActivity(live("B", .finishing))
        await h.runner.evaluate()

        await h.goIdleAndConfirm()

        #expect(try newestAttempt(h, "A").outcome == .unconfirmed)
    }

    @Test("T29: a live sample restarts the confirmation")
    func liveSampleClearsConfirmation() async throws {
        let h = try await copyingHarness()
        defer { h.cleanup() }
        await h.fake.setActivity(.idle)
        await h.runner.evaluate()
        h.clock.advance(by: 20)
        await h.fake.setActivity(live("A"))
        await h.runner.evaluate()
        h.clock.advance(by: 20)  // 40 s after the first idle tick
        await h.fake.setActivity(.idle)
        await h.runner.evaluate()
        #expect(try newestAttempt(h, "A").outcome == .running)

        h.clock.advance(by: h.closeConfirmation - 1)
        await h.runner.evaluate()
        #expect(try newestAttempt(h, "A").outcome == .running)
        h.clock.advance(by: 1)
        await h.runner.evaluate()
        #expect(try newestAttempt(h, "A").outcome == .unconfirmed)
    }
}

@Suite("Spec 020: one retry after an unconfirmed run")
struct UnconfirmedRetryTests {

    @Test("T30: retried once, a cooldown after it ended, then the schedule moves on")
    func oneRetry() async throws {
        let h = Harness(now: date(2026, 3, 10, 3, 1))
        defer { h.cleanup() }
        try await h.setDaily("A", at: 3, from: date(2026, 3, 9, 12, 0))
        await h.fake.setAutoBecomeRunning(true)
        await h.runner.evaluate()
        await h.runner.evaluate()

        h.clock.advance(by: 40 * 60)
        await h.goIdleAndConfirm()
        #expect(try newestAttempt(h, "A").outcome == .unconfirmed)
        #expect(await h.fake.startCalls.count == 1)

        h.clock.advance(by: h.retryCooldown - 1)
        await h.runner.evaluate()
        #expect(await h.fake.startCalls.count == 1)
        h.clock.advance(by: 1)
        await h.runner.evaluate()
        #expect(await h.fake.startCalls.count == 2)

        await h.runner.evaluate()
        await h.goIdleAndConfirm()
        #expect(try newestAttempt(h, "A").outcome == .unconfirmed)
        h.clock.advance(by: h.retryCooldown + 1)
        await h.runner.evaluate()
        #expect(await h.fake.startCalls.count == 2)

        h.clock.set(date(2026, 3, 11, 3, 1))
        await h.runner.evaluate()
        #expect(await h.fake.startCalls.count == 3)
    }

    @Test("T31: an unconfirmed run ends the failure streak")
    func unconfirmedResetsBackoff() async throws {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        defer { h.cleanup() }
        for hour in [9, 10] {
            try h.history.append(
                BackupRun(
                    destinationID: "A", trigger: .scheduled, startedAt: date(2026, 3, 10, hour),
                    finishedAt: date(2026, 3, 10, hour, 5),
                    outcome: .failed(reason: "unreachable")))
        }
        try await h.setDaily("A", at: 3, from: date(2026, 3, 9, 12, 0))
        await h.fake.setAutoBecomeRunning(true)
        await h.runner.evaluate()
        await h.runner.evaluate()
        await h.goIdleAndConfirm()
        #expect(try newestAttempt(h, "A").outcome == .unconfirmed)

        h.clock.advance(by: h.retryCooldown)
        await h.runner.evaluate()

        #expect(await h.fake.startCalls.count == 2)
    }
}

@Suite("Spec 020: publishing whether the record is readable")
struct RecordReadableTests {

    private func stateFileNumber(_ h: Harness) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: h.stateURL.path)
        return try #require(attributes[.systemFileNumber] as? Int)
    }

    @Test("T32: nothing is published before the first evaluation")
    func nilBeforeFirstEvaluate() throws {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        defer { h.cleanup() }
        #expect(try h.state.load().backupRecordReadable == nil)
    }

    @Test(
        "T32: the first evaluation publishes the reading and does not rewrite it unchanged",
        arguments: [false, true])
    func publishedOnce(readable: Bool) async throws {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        defer { h.cleanup() }
        if readable { await h.fake.setRecords(.readable([:])) }

        await h.runner.evaluate()
        #expect(try h.state.load().backupRecordReadable == readable)

        // An atomic rewrite would replace the file with a new one.
        let written = try stateFileNumber(h)
        h.clock.advance(by: 60)
        await h.runner.evaluate()
        await h.runner.evaluate()
        #expect(try stateFileNumber(h) == written)
    }

    @Test(
        "T32: an unchanged reading taken while judging a run does not rewrite state.json",
        arguments: [false, true])
    func unchangedLaterReadingIsNotRewritten(readable: Bool) async throws {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        defer { h.cleanup() }
        if readable { await h.fake.setRecords(.readable([:])) }
        try await h.setDaily("A", at: 3, from: date(2026, 3, 9, 12, 0))
        await h.fake.setAutoBecomeRunning(true)
        await h.runner.evaluate()
        await h.runner.evaluate()

        await h.fake.setActivity(.idle)
        // The first non-live tick may rewrite the file for the waiting state.
        await h.runner.evaluate()
        let written = try stateFileNumber(h)
        let reads = await h.fake.recordReads
        h.clock.advance(by: 10)
        await h.runner.evaluate()

        #expect(await h.fake.recordReads == reads + 1)
        #expect(try stateFileNumber(h) == written)
    }

    @Test("T32: a later reading that differs is published")
    func laterReadingIsPublished() async throws {
        let h = try await copyingHarness()
        defer { h.cleanup() }
        #expect(try h.state.load().backupRecordReadable == false)

        await h.fake.setRecords(readableEntry("A", latestSnapshot: h.clock.now()))
        await h.goIdleAndConfirm()

        #expect(try h.state.load().backupRecordReadable == true)
    }

    @Test("T32: a state file without the key decodes")
    func decodesWithoutKey() throws {
        let state = try JSONDecoder().decode(AgentState.self, from: Data("{}".utf8))
        #expect(state.backupRecordReadable == nil)
    }
}

// MARK: - Spec 020: an unreadable history

private func breakHistory(_ h: Harness) throws {
    try FileManager.default.createDirectory(
        at: h.historyURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("not json".utf8).write(to: h.historyURL)
}

/// A runner that has started A, seen one live sample, and then lost its history.
private func runningWithBrokenHistory() async throws -> Harness {
    let h = Harness(now: date(2026, 3, 10, 12, 0))
    await h.fake.setAutoBecomeRunning(true)
    await h.runner.backUpNow(destinationID: "A")
    await h.fake.setAutoBecomeRunning(false)
    await h.runner.evaluate()
    try breakHistory(h)
    return h
}

extension ChoosingTests {

    @Test("T10a: an external backup that cannot be recorded does not hold the slot")
    func unrecordedExternalBackupHoldsNothing() async throws {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        defer { h.cleanup() }
        try breakHistory(h)
        await h.fake.setActivity(live("A"))
        await h.runner.evaluate()

        await h.fake.setActivity(.idle)
        await h.runner.backUpNow(destinationID: "B")

        #expect(await h.fake.startCalls == ["B"])
    }

    @Test("T10a: an external backup that cannot be recorded costs its destination no cooldown")
    func unrecordedExternalBackupIsNotAnAttempt() async throws {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        defer { h.cleanup() }
        try await h.setDaily("A", at: 3, from: date(2026, 3, 9, 12, 0))
        try breakHistory(h)
        await h.fake.setActivity(live("A"))
        await h.runner.evaluate()

        try Data("[]".utf8).write(to: h.historyURL)
        await h.fake.setActivity(.idle)
        await h.runner.evaluate()

        #expect(await h.fake.startCalls == ["A"])
    }

    @Test("T10b: an open run with an unreadable history is dropped once confirmed idle")
    func openRunDroppedWhenHistoryBreaks() async throws {
        let h = try await runningWithBrokenHistory()
        defer { h.cleanup() }
        await h.fake.setActivity(.idle)

        await h.runner.evaluate()
        await h.runner.backUpNow(destinationID: "B")
        #expect(await h.fake.startCalls == ["A"])

        // The wait is time, not a number of ticks.
        h.clock.advance(by: h.closeConfirmation - 1)
        await h.runner.evaluate()
        await h.runner.backUpNow(destinationID: "B")
        #expect(await h.fake.startCalls == ["A"])

        h.clock.advance(by: 1)
        await h.runner.evaluate()
        await h.runner.backUpNow(destinationID: "B")
        #expect(await h.fake.startCalls == ["A", "B"])
        #expect(try Data(contentsOf: h.historyURL) == Data("not json".utf8))
    }

    @Test("T10b: a live sample restarts the wait when the history is unreadable")
    func liveSampleRestartsTheWaitWhenHistoryBreaks() async throws {
        let h = try await runningWithBrokenHistory()
        defer { h.cleanup() }
        await h.fake.setActivity(.idle)
        await h.runner.evaluate()
        h.clock.advance(by: 20)
        await h.fake.setActivity(live("A"))
        await h.runner.evaluate()
        h.clock.advance(by: 20)  // 40 s after the first idle tick
        await h.fake.setActivity(.idle)
        await h.runner.evaluate()
        await h.runner.backUpNow(destinationID: "B")
        #expect(await h.fake.startCalls == ["A"])

        h.clock.advance(by: h.closeConfirmation - 1)
        await h.runner.evaluate()
        await h.runner.backUpNow(destinationID: "B")
        #expect(await h.fake.startCalls == ["A"])

        h.clock.advance(by: 1)
        await h.runner.evaluate()
        await h.runner.backUpNow(destinationID: "B")
        #expect(await h.fake.startCalls == ["A", "B"])
    }
}

extension ChoosingTests {

    @Test("a backup that begins while the destination list is fetched is seen before starting")
    func backupBeginningDuringFetchIsSeen() async throws {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        defer { h.cleanup() }
        try await h.setDaily("A", at: 3, from: date(2026, 3, 9, 12, 0))
        await h.fake.setActivityAfterDestinations(live("B"))

        await h.runner.evaluate()

        #expect(await h.fake.startCalls.isEmpty)
    }
}

// MARK: - Spec 020: stranded runs, finishedAt and settling

@Suite("Spec 020: a run stranded by a restart")
struct StrandedRunTests {

    @Test("T22a: a snapshot date that arrives after idle still completes a stranded run")
    func lateSnapshotCompletesStrandedRun() async throws {
        let h = Harness(now: date(2026, 3, 10, 3, 1))
        defer { h.cleanup() }
        try await h.setDaily("A", at: 3, from: date(2026, 3, 9, 12, 0))
        await h.fake.setRecords(readableEntry("A", latestSnapshot: date(2026, 3, 9, 3, 30)))
        await h.fake.setAutoBecomeRunning(true)
        await h.runner.evaluate()
        await h.fake.setAutoBecomeRunning(false)

        let restarted = h.makeRunner()
        await restarted.evaluate()  // still live across the restart
        h.clock.advance(by: 600)
        await h.fake.setActivity(.idle)
        await restarted.evaluate()  // idle, the old date still in the file
        #expect(try newestAttempt(h, "A").outcome == .running)

        h.clock.advance(by: 5)
        await h.fake.setRecords(readableEntry("A", latestSnapshot: h.clock.now()))
        await restarted.evaluate()

        #expect(try h.history.load().map(\.outcome) == [.completed])
        #expect(await h.fake.startCalls == ["A"])
    }

    @Test("T22b: a stranded run holds the slot until it has been judged")
    func strandedRunHoldsTheSlot() async throws {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        defer { h.cleanup() }
        try h.history.append(
            BackupRun(
                destinationID: "A", trigger: .scheduled, startedAt: date(2026, 3, 10, 3, 0)))
        try await h.setDaily("B", at: 3, from: date(2026, 3, 9, 12, 0))

        await h.runner.evaluate()
        await h.runner.backUpNow(destinationID: "C")

        #expect(await h.fake.startCalls.isEmpty)
        #expect(
            try skippedRows(h, for: "B").map(\.outcome) == [.skipped(reason: waitingForAnother)])

        h.clock.advance(by: h.closeConfirmation)
        await h.runner.evaluate()

        #expect(try newestAttempt(h, "A").outcome == .failed(reason: "interrupted"))
        #expect(await h.fake.startCalls == ["B"])
    }

    @Test("T22c: a stranded run that cannot be rewritten stops holding the slot")
    func unwritableStrandedRunDoesNotHoldForever() async throws {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        let directory = h.historyURL.deletingLastPathComponent().path
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700], ofItemAtPath: directory)
            h.cleanup()
        }
        try h.history.append(
            BackupRun(
                destinationID: "A", trigger: .scheduled, startedAt: date(2026, 3, 10, 3, 0)))
        // The file still loads, but its atomic replacement cannot be written.
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o500], ofItemAtPath: directory)

        await h.runner.evaluate()
        await h.runner.backUpNow(destinationID: "B")
        #expect(await h.fake.startCalls.isEmpty)

        h.clock.advance(by: h.closeConfirmation)
        await h.runner.evaluate()
        await h.runner.backUpNow(destinationID: "B")
        #expect(try newestAttempt(h, "A").outcome == .running)
        #expect(await h.fake.startCalls == ["B"])

        // No new wait begins for the record that stayed behind.
        h.clock.advance(by: h.closeConfirmation)
        await h.runner.evaluate()
        await h.runner.backUpNow(destinationID: "C")
        #expect(await h.fake.startCalls == ["B", "C"])
    }
}

@Suite("Spec 020: finishedAt is when the backup ended")
struct FinishedAtTests {

    @Test("T35: a stranded run completed by its snapshot finished at the snapshot date")
    func strandedCompletionIsDatedBySnapshot() async throws {
        let h = Harness(now: date(2026, 3, 13, 12, 0))
        defer { h.cleanup() }
        try await h.setDaily("A", at: 3, from: date(2026, 3, 1, 12, 0))
        try h.history.append(
            BackupRun(
                destinationID: "A", trigger: .scheduled, startedAt: date(2026, 3, 9, 3, 0),
                finishedAt: date(2026, 3, 9, 3, 30), outcome: .completed))
        let stranded = BackupRun(
            destinationID: "A", trigger: .scheduled, startedAt: date(2026, 3, 10, 3, 0))
        try h.history.append(stranded)
        await h.fake.setRecords(readableEntry("A", latestSnapshot: date(2026, 3, 10, 3, 40)))

        await h.runner.evaluate()
        await h.runner.evaluate()  // the catch-up may wait for the next tick

        let closed = try #require(try h.history.load().first { $0.id == stranded.id })
        #expect(closed.outcome == .completed)
        #expect(closed.finishedAt == date(2026, 3, 10, 3, 40))
        #expect(await h.fake.startCalls == ["A"])
        #expect(try newestAttempt(h, "A").trigger == .missed)
    }

    /// Hourly A, started at 10:01 and still running just before 11:00.
    private func longHourlyRun() async throws -> Harness {
        let h = Harness(now: date(2026, 3, 10, 10, 1))
        try await h.setHourly("A", from: date(2026, 3, 10, 9, 30))
        await h.fake.setAutoBecomeRunning(true)
        await h.runner.evaluate()
        await h.runner.evaluate()
        h.clock.set(date(2026, 3, 10, 10, 59).addingTimeInterval(45))
        return h
    }

    private let endOfRun = date(2026, 3, 10, 10, 59).addingTimeInterval(50)

    @Test(
        "T36: a confirmed run finished at the first idle tick, however late it is judged",
        arguments: [30, 21_600] as [TimeInterval])
    func finishedAtTheFirstIdleTick(delay: TimeInterval) async throws {
        let h = try await longHourlyRun()
        defer { h.cleanup() }
        await h.fake.setActivity(live("A", .finishing))
        await h.runner.evaluate()
        h.clock.set(endOfRun)
        await h.fake.setActivity(.idle)
        await h.runner.evaluate()

        h.clock.advance(by: delay)
        await h.runner.evaluate()

        let first = try #require(
            try h.history.load().last { $0.destinationID == "A" && !isSkipped($0) })
        #expect(first.outcome == .completed)
        #expect(first.finishedAt == endOfRun)
        // So the 11:00 time, after the end, is due.
        #expect(await h.fake.startCalls == ["A", "A"])
    }

    @Test("T37: a snapshot on the first idle tick dates the end to that tick")
    func snapshotAtFirstSightIsDatedNow() async throws {
        let h = try await longHourlyRun()
        defer { h.cleanup() }
        h.clock.set(date(2026, 3, 10, 11, 2))
        await h.runner.evaluate()  // 11:00 passes while it is live
        h.clock.set(date(2026, 3, 10, 11, 10))
        await h.fake.setRecords(
            readableEntry("A", latestSnapshot: date(2026, 3, 10, 11, 9)))
        await h.fake.setActivity(.idle)

        await h.runner.evaluate()

        let run = try newestAttempt(h, "A")
        #expect(run.outcome == .completed)
        #expect(run.finishedAt == date(2026, 3, 10, 11, 10))
        #expect(await h.fake.startCalls == ["A"])
    }

    @Test("T37: a snapshot date that arrives late leaves the end at the first idle tick")
    func lateSnapshotKeepsTheFirstIdleTick() async throws {
        let h = try await longHourlyRun()
        defer { h.cleanup() }
        h.clock.set(endOfRun)
        await h.fake.setRecords(readableEntry("A", latestSnapshot: date(2026, 3, 9, 3, 0)))
        await h.fake.setActivity(.idle)
        await h.runner.evaluate()

        h.clock.advance(by: 8)
        await h.fake.setRecords(
            readableEntry("A", latestSnapshot: date(2026, 3, 10, 10, 59)))
        await h.runner.evaluate()

        let first = try #require(
            try h.history.load().last { $0.destinationID == "A" && !isSkipped($0) })
        #expect(first.outcome == .completed)
        #expect(first.finishedAt == endOfRun)
    }
}

@Suite("Spec 020: settling")
struct SettlingTests {

    @Test("T38: nothing is settling with no open run")
    func idleAgentIsNotSettling() async throws {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        defer { h.cleanup() }
        await h.runner.evaluate()
        #expect(await h.runner.isSettling == false)
    }

    @Test("T38: an open run is settling from its start until it closes")
    func openRunIsSettlingUntilClosed() async throws {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        defer { h.cleanup() }
        await h.runner.backUpNow(destinationID: "A")
        #expect(await h.runner.isSettling)
        h.clock.advance(by: 60)
        await h.runner.evaluate()  // in the startup grace, not yet seen
        #expect(await h.runner.isSettling)

        await h.fake.setActivity(live("A"))
        await h.runner.evaluate()
        #expect(await h.runner.isSettling)
        await h.fake.setActivity(.idle)
        await h.runner.evaluate()  // waiting for confirmation
        #expect(await h.runner.isSettling)

        h.clock.advance(by: h.closeConfirmation)
        await h.runner.evaluate()
        #expect(await h.runner.isSettling == false)
    }

    @Test("T38: a stranded run is settling only while it waits to be judged")
    func strandedRunIsSettlingWhileItWaits() async throws {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        defer { h.cleanup() }
        try h.history.append(
            BackupRun(
                destinationID: "A", trigger: .scheduled, startedAt: date(2026, 3, 10, 3, 0)))

        await h.runner.evaluate()
        #expect(await h.runner.isSettling)
        h.clock.advance(by: h.closeConfirmation)
        await h.runner.evaluate()
        #expect(await h.runner.isSettling == false)
    }

    @Test(
        "T39: a stop requested after a seen run has gone idle is ignored",
        arguments: [
            (BackupActivity.Phase.copying, BackupRun.Outcome.unconfirmed),
            (BackupActivity.Phase.finishing, BackupRun.Outcome.completed),
        ])
    func lateStopIsIgnored(phase: BackupActivity.Phase, outcome: BackupRun.Outcome) async throws {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        defer { h.cleanup() }
        await h.runner.backUpNow(destinationID: "A")
        await h.fake.setActivity(live("A", phase))
        await h.runner.evaluate()
        await h.fake.setActivity(.idle)
        await h.runner.evaluate()

        await h.runner.noteStopRequested()
        h.clock.advance(by: h.closeConfirmation)
        await h.runner.evaluate()

        #expect(try newestAttempt(h, "A").outcome == outcome)
    }

    @Test("T39: a run not yet seen is still marked after an idle tick in its grace")
    func stopAfterAnIdleTickInGraceCancels() async throws {
        let h = Harness(now: date(2026, 3, 10, 12, 0))
        defer { h.cleanup() }
        await h.runner.backUpNow(destinationID: "A")
        h.clock.advance(by: 5)
        await h.runner.evaluate()  // idle, not yet seen

        await h.runner.noteStopRequested()
        h.clock.advance(by: h.closeConfirmation)
        await h.runner.evaluate()

        #expect(try newestAttempt(h, "A").outcome == .cancelled)
    }
}

// MARK: - Spec 020: a run awaiting judgement

/// A history holding A's run from a previous process, and a fresh runner.
private func restartedOverRunningA(now: Date = date(2026, 3, 10, 12, 0)) throws -> Harness {
    let h = Harness(now: now)
    try h.history.append(
        BackupRun(destinationID: "A", trigger: .scheduled, startedAt: date(2026, 3, 10, 10, 0)))
    return h
}

extension StrandedRunTests {

    @Test("T40: Back Up Now is refused before any tick has looked at a stranded record")
    func manualRefusedBeforeTheFirstTick() async throws {
        let h = try restartedOverRunningA()
        defer { h.cleanup() }

        await h.runner.backUpNow(destinationID: "B")
        #expect(await h.fake.startCalls.isEmpty)

        await h.runner.evaluate()
        h.clock.advance(by: h.closeConfirmation)
        await h.runner.evaluate()
        #expect(try newestAttempt(h, "A").outcome != .running)

        await h.runner.backUpNow(destinationID: "B")
        #expect(await h.fake.startCalls == ["B"])
    }

    @Test(
        "T41: Back Up Now is refused when a live stranded run goes idle between ticks",
        arguments: [true, false])
    func manualRefusedWhenStrandedRunGoesIdle(snapshotTaken: Bool) async throws {
        let h = try restartedOverRunningA()
        defer { h.cleanup() }
        await h.fake.setRecords(
            readableEntry(
                "A",
                latestSnapshot: snapshotTaken
                    ? date(2026, 3, 10, 11, 0) : date(2026, 3, 9, 3, 0)))
        await h.fake.setActivity(live("A"))
        await h.runner.evaluate()  // seen live after the restart

        await h.fake.setActivity(.idle)
        await h.runner.backUpNow(destinationID: "A")
        await h.runner.backUpNow(destinationID: "B")

        #expect(await h.fake.startCalls.isEmpty)
        #expect(try h.history.load().count == 1)

        await h.runner.evaluate()
        h.clock.advance(by: h.closeConfirmation)
        await h.runner.evaluate()

        #expect(
            try h.history.load().map(\.outcome)
                == [snapshotTaken ? .completed : .failed(reason: "interrupted")])
    }

    @Test("T42: no skipped row for a destination whose stranded record is held")
    func heldStrandedRecordWritesNoRow() async throws {
        let h = try restartedOverRunningA(now: date(2026, 3, 10, 11, 20))
        defer { h.cleanup() }
        try await h.setHourly("A", from: date(2026, 3, 10, 9, 30))

        await h.runner.evaluate()
        #expect(try skippedRows(h, for: "A").isEmpty)
        h.clock.advance(by: 10)
        await h.runner.evaluate()
        #expect(try skippedRows(h, for: "A").isEmpty)

        h.clock.advance(by: h.closeConfirmation - 10)
        await h.runner.evaluate()

        let closed = try #require(try h.history.load().last { $0.destinationID == "A" })
        #expect(closed.outcome == .failed(reason: "interrupted"))
        #expect(await h.fake.startCalls == ["A"])
        #expect(try skippedRows(h, for: "A").isEmpty)
    }

    @Test("T45: a backup on another destination is adopted beside a held stranded record")
    func adoptsBesideAStrandedRecord() async throws {
        let h = try restartedOverRunningA()
        defer { h.cleanup() }
        await h.fake.setActivity(live("B"))

        await h.runner.evaluate()
        #expect(try newestAttempt(h, "B").trigger == .external)
        #expect(try newestAttempt(h, "A").outcome == .running)

        await h.runner.noteStopRequested()
        h.clock.advance(by: 10)
        await h.fake.setActivity(.idle)
        await h.runner.evaluate()
        h.clock.advance(by: h.closeConfirmation - 10)
        await h.runner.evaluate()  // A's own wait is over, B's is not
        #expect(try newestAttempt(h, "A").outcome == .failed(reason: "interrupted"))
        #expect(try newestAttempt(h, "B").outcome == .running)

        h.clock.advance(by: 10)
        await h.runner.evaluate()
        #expect(try newestAttempt(h, "B").outcome == .cancelled)
    }

    @Test("T46: a short backup beside a stranded record still gets a history row")
    func shortBackupBesideAStrandedRecordIsRecorded() async throws {
        let h = try restartedOverRunningA()
        defer { h.cleanup() }
        await h.fake.setActivity(live("B"))
        await h.runner.evaluate()  // the only tick that sees it live

        await h.fake.setActivity(.idle)
        h.clock.advance(by: 5)
        await h.runner.evaluate()

        let rows = try h.history.load().filter { $0.destinationID == "B" }
        #expect(rows.map(\.trigger) == [.external])
    }
}

extension FinishedAtTests {

    @Test("T43: no skipped row while the run that ended is awaiting confirmation")
    func noRowWhileAwaitingConfirmation() async throws {
        let h = try await longHourlyRun()
        defer { h.cleanup() }
        await h.fake.setActivity(live("A", .finishing))
        await h.runner.evaluate()
        h.clock.set(endOfRun)
        await h.fake.setActivity(.idle)
        await h.runner.evaluate()

        h.clock.set(date(2026, 3, 10, 11, 0).addingTimeInterval(5))
        await h.runner.evaluate()
        #expect(try skippedRows(h, for: "A").isEmpty)
        h.clock.set(date(2026, 3, 10, 11, 0).addingTimeInterval(20))
        await h.runner.evaluate()

        #expect(try skippedRows(h, for: "A").isEmpty)
        #expect(await h.fake.startCalls == ["A", "A"])
    }

    @Test("T44: an unconfirmed close leaves one row, waiting to retry")
    func unconfirmedCloseWritesTheTrueReason() async throws {
        let h = try await longHourlyRun()  // seen only copying
        defer { h.cleanup() }
        h.clock.set(endOfRun)
        await h.fake.setActivity(.idle)
        await h.runner.evaluate()

        h.clock.set(date(2026, 3, 10, 11, 0).addingTimeInterval(5))
        await h.runner.evaluate()
        #expect(try skippedRows(h, for: "A").isEmpty)
        h.clock.set(date(2026, 3, 10, 11, 0).addingTimeInterval(20))
        await h.runner.evaluate()  // closes unconfirmed
        h.clock.advance(by: 5)
        await h.runner.evaluate()

        let ran = try #require(
            try h.history.load().last { $0.destinationID == "A" && !isSkipped($0) })
        #expect(ran.outcome == .unconfirmed)
        let rows = try skippedRows(h, for: "A")
        #expect(rows.map(\.startedAt) == [date(2026, 3, 10, 11, 0)])
        #expect(rows.map(\.outcome) == [.skipped(reason: "waiting to retry")])
    }
}

// MARK: - Spec 020: held until judged, and rows for covered times

extension StrandedRunTests {

    @Test("T47: a stranded record holds the slot until a tick has judged it")
    func elapsedWaitStillHolds() async throws {
        let h = try restartedOverRunningA()
        defer { h.cleanup() }
        await h.runner.evaluate()
        h.clock.advance(by: h.closeConfirmation - 1)
        await h.runner.evaluate()

        h.clock.advance(by: 2)  // the wait has elapsed, but no tick has looked
        await h.runner.backUpNow(destinationID: "A")

        #expect(await h.fake.startCalls.isEmpty)
        #expect(try h.history.load().map(\.outcome) == [.running])

        await h.runner.evaluate()
        #expect(
            try h.history.load().map(\.outcome) == [.failed(reason: "interrupted")])
        await h.runner.backUpNow(destinationID: "A")
        #expect(await h.fake.startCalls == ["A"])
    }
}

extension FinishedAtTests {

    private var stillRunningAt: BackupRun.Outcome {
        .skipped(reason: "the previous backup was still running")
    }

    @Test("T48: a time that passed before the first idle tick gets its row")
    func timeBeforeTheFirstIdleTickHasARow() async throws {
        let h = try await longHourlyRun()
        defer { h.cleanup() }
        h.clock.set(date(2026, 3, 10, 10, 59).addingTimeInterval(57))
        await h.fake.setActivity(live("A", .finishing))
        await h.runner.evaluate()
        let firstIdle = date(2026, 3, 10, 11, 0).addingTimeInterval(2)
        h.clock.set(firstIdle)
        await h.fake.setActivity(.idle)
        await h.runner.evaluate()

        h.clock.advance(by: h.closeConfirmation)
        await h.runner.evaluate()
        h.clock.advance(by: 5)
        await h.runner.evaluate()

        let rows = try skippedRows(h, for: "A")
        #expect(rows.map(\.startedAt) == [date(2026, 3, 10, 11, 0)])
        #expect(rows.map(\.outcome) == [stillRunningAt])
        let ran = try #require(
            try h.history.load().last { $0.destinationID == "A" && !isSkipped($0) })
        #expect(ran.outcome == .completed)
        #expect(ran.finishedAt == firstIdle)
        #expect(await h.fake.startCalls == ["A"])
    }

    @Test("T48: after sleeping through the end, the newest covered time gets one row")
    func coveredTimeAfterSleepHasARow() async throws {
        let h = try await longHourlyRun()
        defer { h.cleanup() }
        h.clock.set(date(2026, 3, 10, 10, 58))
        await h.fake.setActivity(live("A", .postBackupThinning))
        await h.runner.evaluate()

        h.clock.set(date(2026, 3, 10, 14, 30))  // asleep until now
        await h.fake.setActivity(.idle)
        await h.runner.evaluate()
        h.clock.advance(by: h.closeConfirmation)
        await h.runner.evaluate()

        let rows = try skippedRows(h, for: "A")
        #expect(rows.map(\.startedAt) == [date(2026, 3, 10, 14, 0)])
        #expect(rows.map(\.outcome) == [stillRunningAt])
        #expect(await h.fake.startCalls == ["A"])
    }
}
