import Foundation

/// The decision the agent should act on at a given instant.
public enum SchedulerDecision: Hashable, Sendable {
    case idle
    case start(destinationID: String)
}

/// The pure heart of the agent: given the world's current state, decide
/// whether to start a backup and compute when next to wake. No clock, no
/// timer, no I/O — every input is a parameter, so the whole thing is
/// exhaustively testable.
public struct Scheduler: Sendable {

    private let calendar: Calendar

    public init(calendar: Calendar = .current) {
        self.calendar = calendar
    }

    /// Whether and what to start right now.
    ///
    /// - Parameters:
    ///   - now: the current instant.
    ///   - schedules: the configured schedules.
    ///   - lastRuns: the last completed run per destination id.
    ///   - lastAttempts: the last *attempted* run per destination id — every
    ///     outcome except a skipped occurrence — used to order between
    ///     several due destinations. A destination absent from this map is
    ///     treated as never attempted.
    ///   - excluding: destination ids that may not be started now (for
    ///     example, those in retry cooldown). An excluded destination is
    ///     never returned, so it gives up the slot to the next due one.
    ///   - activity: what backupd is doing right now.
    public func decision(
        now: Date,
        schedules: [DestinationSchedule],
        lastRuns: [String: Date],
        lastAttempts: [String: Date] = [:],
        excluding: Set<String> = [],
        activity: BackupActivity
    ) -> SchedulerDecision {
        // Rule 1: one backup at a time. Anything but idle means wait.
        guard activity == .idle else { return .idle }

        guard
            let winner = fairestDue(
                now: now, schedules: schedules, lastRuns: lastRuns, lastAttempts: lastAttempts,
                excluding: excluding)
        else { return .idle }
        return .start(destinationID: winner.destinationID)
    }

    /// The due schedule that has waited longest since its last attempt —
    /// least-recently-attempted wins, not most-overdue. A destination that
    /// never completes stays due forever, so ordering by overdue-ness alone
    /// lets it monopolise the slot: it is always the most overdue schedule,
    /// so it reclaims the slot the instant it is free, ahead of destinations
    /// it has been starving. Ordering by last attempt instead means an
    /// attempt — successful or not — costs a destination its priority, so a
    /// failing destination cycles through the rotation rather than owning it.
    ///
    /// Ties break on the earlier due occurrence, then configuration order,
    /// preserving the original ordering when no destination has an attempt
    /// history — `min(by:)` keeps the earlier element on equal keys.
    private func fairestDue(
        now: Date,
        schedules: [DestinationSchedule],
        lastRuns: [String: Date],
        lastAttempts: [String: Date],
        excluding: Set<String>
    ) -> (destinationID: String, due: Date)? {
        schedules
            .compactMap { schedule -> (destinationID: String, due: Date)? in
                guard !excluding.contains(schedule.destinationID) else { return nil }
                guard let due = dueOccurrence(for: schedule, now: now, lastRuns: lastRuns) else {
                    return nil
                }
                return (schedule.destinationID, due)
            }
            .min { a, b in
                let attemptA = lastAttempts[a.destinationID] ?? .distantPast
                let attemptB = lastAttempts[b.destinationID] ?? .distantPast
                if attemptA != attemptB { return attemptA < attemptB }
                return a.due < b.due
            }
    }

    /// Every schedule that is due right now, independent of whether a backup
    /// can actually start. `SchedulerRunner` uses this to see past rule 1's
    /// single verdict: a due destination that does not start — because the
    /// slot is busy, another destination won it, or its own retry cooldown
    /// kept it out of the decision — is recorded as skipped in history, or
    /// surfaced as the live waiting reason, or both.
    public func dueSchedules(
        now: Date,
        schedules: [DestinationSchedule],
        lastRuns: [String: Date]
    ) -> [(destinationID: String, occurrence: Date, latestOccurrence: Date)] {
        schedules.compactMap { schedule in
            guard let due = dueOccurrence(for: schedule, now: now, lastRuns: lastRuns) else {
                return nil
            }
            let latest = latestOccurrence(for: schedule, due: due, now: now, lastRuns: lastRuns)
            return (schedule.destinationID, due, latest)
        }
    }

    /// The earliest strictly-future occurrence across all enabled schedules,
    /// or `nil` if nothing is scheduled. Independent of last-run history:
    /// overdue occurrences are handled by `decision`, so the timer only looks
    /// forward.
    public func nextWakeUp(
        now: Date,
        schedules: [DestinationSchedule],
        lastRuns: [String: Date]
    ) -> Date? {
        schedules
            .filter(\.isEnabled)
            .compactMap {
                $0.recurrence.nextFireDate(
                    after: now, calendar: calendar, anchor: $0.effectiveFrom)
            }
            .min()
    }

    // MARK: - Due determination

    /// The occurrence that makes this schedule due now, or `nil` if it is not
    /// due. The reference is the last run, or `effectiveFrom` if it has never
    /// run — so a long outage produces one overdue occurrence, not one per
    /// missed period.
    ///
    /// Exposed within the module so `SchedulerRunner` can classify a start as
    /// on-time or a slept-through catch-up from the same occurrence the
    /// decision used.
    func dueOccurrence(
        for schedule: DestinationSchedule,
        now: Date,
        lastRuns: [String: Date]
    ) -> Date? {
        guard schedule.isEnabled else { return nil }
        guard
            let occurrence = schedule.recurrence.nextFireDate(
                after: dueReference(for: schedule, lastRuns: lastRuns),
                calendar: calendar, anchor: schedule.effectiveFrom)
        else { return nil }
        return occurrence <= now ? occurrence : nil
    }

    /// The instant due-ness counts from: the last run, but never earlier than
    /// `effectiveFrom`. Editing a schedule must not make the times before the
    /// edit due, even when an older run exists.
    private func dueReference(
        for schedule: DestinationSchedule,
        lastRuns: [String: Date]
    ) -> Date {
        guard let lastRun = lastRuns[schedule.destinationID] else {
            return schedule.effectiveFrom
        }
        return max(lastRun, schedule.effectiveFrom)
    }

    /// The newest scheduled time at or before `now`, never earlier than the
    /// due occurrence's reference. `Recurrence` only walks forward, so this
    /// walks it from the later of the reference and 32 days before `now`,
    /// keeping the last time it reaches that is not after `now`. If that
    /// window holds no time (a sparse schedule, such as monthly on the 31st),
    /// it walks again from the later of the reference and 400 days before
    /// `now`. Falls back to `due` if both walks find nothing.
    private func latestOccurrence(
        for schedule: DestinationSchedule,
        due: Date,
        now: Date,
        lastRuns: [String: Date]
    ) -> Date {
        let reference = dueReference(for: schedule, lastRuns: lastRuns)
        for lookBackDays in [32, 400] {
            let window = calendar.date(byAdding: .day, value: -lookBackDays, to: now) ?? now
            if let latest = newestFiring(
                for: schedule, after: max(reference, window), at: now)
            {
                return latest
            }
        }
        return due
    }

    /// The last firing of `schedule` that is after `start` and not after
    /// `now`, found by walking forward from `start`; `nil` if there is none.
    private func newestFiring(
        for schedule: DestinationSchedule,
        after start: Date,
        at now: Date
    ) -> Date? {
        var cursor = start
        var latest: Date?
        while let next = schedule.recurrence.nextFireDate(
            after: cursor, calendar: calendar, anchor: schedule.effectiveFrom),
            next <= now
        {
            latest = next
            cursor = next
        }
        return latest
    }
}
