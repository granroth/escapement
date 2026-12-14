# Spec 020 — Scheduler fixes: starvation, run results, missed times

Status: implemented

This spec is the whole brief for the work. It amends specs 004, 012 and 015
and `docs/ARCHITECTURE.md`; each of those carries a note at the amended
section. Where this spec and an older one disagree, this one holds.

## Summary

The page below was approved as written. The answers to its four choices
follow it.

### What we're building

Three repairs to Escapement's background agent, plus two small changes in the app, all found in one user's history. A stuck destination stops holding up healthy ones. A backup is recorded "completed" only when there is evidence it finished. The Activity Log gets an entry, with a reason, for every scheduled time that was missed. Power Nap is left alone: a test showed the agent already backs up during dark wake.

### What you get

- A destination that keeps failing waits out its own retry delay while the others run on time. Today it blocks everything for up to 12 hours at a stretch.
- A schedule whose destination was removed from Time Machine is never started. The app lists it as "No longer in Time Machine" with a Remove button. Today the app hides it, so it cannot be deleted, and the agent keeps trying it.
- A second backup no longer starts in the two minutes after the first was requested. That race is what left real runs marked "failed: interrupted".
- A run that goes idle is no longer assumed to have completed. How it is recorded depends on choices 2 and 3.
- A missed 21:30 gets its own "Skipped" entry, and every skipped entry says why: waiting for another destination's backup, or waiting to retry after a failure.
- Editing a schedule no longer makes earlier times that day count as missed. This is the likely cause of the 14:30 entry written at 23:27.

### How it works

The agent chooses among the destinations that may start now, not the single one that has waited longest. It judges a finished run by Time Machine's own record when it has Full Disk Access, and by the last phases it watched when it does not.

### Choices you might not expect

1. **Removed destinations are shown, not deleted automatically.** You remove the schedule yourself. The alternative is silent cleanup by the app. I recommend showing it: one failed read of the destination list could otherwise delete a good schedule.

2. **Full Disk Access stays optional, and without it results are a judgment.** Tested: without access the agent is refused Time Machine's record, so there is nothing to read. With access, the record gives an exact result. Without it, reaching the copying phase proves nothing: all three failed overnight backups in the user's history got to copying, one to 81%, and left no snapshot. The only evidence left is seeing the Finishing phase, which comes after copying. Settings gets one line saying access makes results exact; the app never prompts. The alternative is to require access; I recommend against, as the earlier specs did.

3. **What to record when Finishing was not seen and there is no access.** The agent checks every 5 seconds, and nobody has measured whether a short successful backup is reliably caught in Finishing. So this case mixes real failures with good backups the agent blinked through.
   - *Failed.* Retried, and the user is notified. If short backups slip past the check, good backups get repeated and reported as failures.
   - *Completed*, as today. The user's three failed backups would still read as completed and the schedule would still move on.
   - *"Ended, not confirmed"*, a new result shown as its own state. No failure notification. The backup is retried once after the usual 15 minutes; if that also ends unconfirmed, the schedule moves on.

   I recommend "Ended, not confirmed". It claims no more than the agent knows, and its cost is one extra incremental backup. The first step of the work measures how often Finishing is seen; if the answer is "always", this case shrinks to real failures and "failed" becomes the better word. I would bring that back to you.

4. **One skipped entry per missed time reverses spec 012**, which chose one entry per overdue streak. An hourly schedule blocked for six hours shows six entries. Times that pass while the Mac is asleep or the agent is paused still produce none. I recommend the change.

5. Nothing here is reproduced in a test yet; all of it is traced through the code and the history. The work starts with a failing test for each.

### What it needs from you

Answers to choices 1 to 4. Nothing to set up or check.

### What the full design adds

The exact rules for judging a finished run, the wording of each reason and result, the Finishing measurement, the tests, and the spec changes to 004, 012 and 015.

### The answers

1. Removed destinations are shown.
2. Full Disk Access stays optional.
3. The result is "Ended, not confirmed".
4. One skipped entry per missed time.

### What changed after approval

These details were settled while writing the design and attacking it. None
changes a choice above.

- Skipped entries have a third reason, "the previous backup was still
  running", for a destination whose own backup outlasts its next scheduled
  time. The two approved reasons would both be false there.
- After sleep or a pause, the newest scheduled time still gets one skipped
  entry if the destination is blocked when the agent next looks. The times
  before it get none. Spec 012 already behaved this way.
- The evidence of completion without access is any phase after copying, not
  `Finishing` alone. A probe showed about 70 seconds of work after copying
  ends, most of it in post-backup thinning, which the agent is far more
  likely to catch. This makes the "always seen" result in choice 3 more
  likely, and that still comes back to Kurt.
- The 15-minute wait before the one retry runs from when the unconfirmed
  backup ended, not from when it started.
- A Stop pressed in Escapement marks the run cancelled directly, without
  waiting to catch Time Machine's `Stopping` phase.
- The Mac used for the playtest already grants Full Disk Access to the app.
  Whether that grant covers the background agent is unknown, so one of the
  two playtest lines P8 and P9 needs about a minute of the owner's time in
  System Settings to switch the grant.

These were settled during the work, from the measurement in section 6.1 and
from the audit and review of the code. None changes a choice above either.

- The measurement saw a phase after copying in all 14 backups at the 5 s
  poll. The shortest such window was 7 s and no backup copied for less than
  144 s. Kurt was asked, as choice 3 promised, and kept "Ended, not
  confirmed".
- Time Machine writes the new snapshot date up to 8 s after the status goes
  idle. A run stranded by an agent restart is therefore given the same 30 s
  as any other before it is filed "Failed: interrupted", and nothing starts
  in that time (D2, D11).
- The agent keeps its 5 s poll while a run is open or held, so a row backed
  by Time Machine's record appears within about 15 s of the backup ending,
  not up to a minute (D9). This reverses one line of the first version of
  section 2.7.
- A run's finish time is when its backup ended, not when the agent judged it
  (D11).
- A destination gets no skipped row in the seconds between its own backup
  ending and the agent judging it (D16).
- A backup started outside Escapement is adopted even while a dead run record
  of another destination is waiting to be judged (D2a).
- A history file that cannot be read never holds the slot: neither an adopted
  run nor a run that was open when the file broke (D2).

## 1. Problem and findings

The evidence is one user's Activity Log across several weeks with three
destinations. Every root cause below is confirmed by reading the code. None is
reproduced by a test yet.

**F1. A destination in retry cooldown starves the others.**
`SchedulerRunner.evaluate` asks `Scheduler.decision` for one winner
(`Scheduler.fairestDue`: oldest attempt first). When that winner is inside its
cooldown, `actuallyStarting` stays nil and nothing else is tried. Cooldown is
exponential up to `maxRetryCooldown`, 12 hours, so a destination that keeps
failing blocks every other due destination for that long.

**F2. A removed destination is tried forever and cannot be deleted.**
`SchedulerRunner` never calls `control.destinations()`, so it starts schedules
whose destination Time Machine no longer has. Each attempt fails and feeds F1.
In the app, `RowBuilder.rows` maps over the destination list only, so a
schedule without a listed destination has no row, and "Remove Schedule" in the
inspector is unreachable for it.

**F3. A second start overwrites the first during its startup grace.**
`SchedulerRunner.start` assigns `openRun` unconditionally. For up to
`startupGrace` (120 s) after a start, `tmutil status` can still read idle;
`evaluate` then picks another due destination and starts it, and `backUpNow`
does the same. The first run's record is no longer the open run, so
`closeFinished` files it `.failed(reason: "interrupted")` although its backup
ran.

**F4. Going idle is recorded as completed.** `closeFinished` records
`.completed` for any run that was seen live once and not seen stopping. It
consults nothing else. Three overnight runs in the evidence reached `Copying`,
one to 81%, ended without a snapshot, and are recorded "Completed". A false
completion also advances the schedule's reference, so the missed backup is not
retried.

**F5. A status without a destination counts as every run's backup.** `isLive`
and `isStopping` return true for a nil `destinationID`. One such sample sets
`observedRunning` on the open run, and the next idle sample closes it
`.completed` with zero length. The evidence holds zero-length completed runs.
Whether `tmutil status` reports `Running = 1` without `DestinationID` in
practice is not established; W0 measures it.

**F6. Blocked scheduled times leave no record, or one for the wrong time.**
`recordSkipped` writes one `.skipped` row per overdue streak, keyed on the
oldest due occurrence, with `reason: nil`, and writes none for the winner even
when its cooldown defers it. A destination blocked from 14:30 through 21:30
shows one row for 14:30 and nothing for 21:30, and no row says why.

**F7. Editing a schedule makes earlier times due.** `Scheduler.dueOccurrence`
uses `lastRuns[id] ?? schedule.effectiveFrom` as its reference, so
`effectiveFrom` is ignored once a completed run exists. `effectiveFrom` is set
to the current time by `InspectorViewController.commit` on every Apply. An
edit at 23:27 therefore leaves the 14:30 occurrence due, contrary to the
comment on `DestinationSchedule.effectiveFrom`.

## 2. Decisions

Two words are used strictly below. A *run record* is a `BackupRun` in
`history.json`. A *Time Machine entry* is one destination's dictionary in
Time Machine's own preferences file.

### 2.1 Choosing what to start

**D1. The winner is chosen among eligible destinations.** A destination is
eligible when its schedule is enabled and due, it is not absent (D5), and it
is not in cooldown. Among the eligible, the order is unchanged from spec 012
§1: oldest attempt, then earlier due occurrence, then configuration order.
*Reason: a destination that may not start has no claim on the slot.*

`Scheduler.decision` gains a parameter and nothing else changes in its
signature:

    public func decision(
        now: Date, schedules: [DestinationSchedule], lastRuns: [String: Date],
        lastAttempts: [String: Date] = [:], excluding: Set<String> = [],
        activity: BackupActivity) -> SchedulerDecision

A destination in `excluding` is never returned. The runner passes the cooling
ids. Cooldown is computed as today: from the in-memory `lastAttempt`, with the
failure count from history. Because a cooling destination is never the winner,
the separate cooldown test on the winner in `evaluate` (the `actuallyStarting`
computation) has nothing left to do and goes; the only thing that can defer a
winner is D2.

**D2. An open run holds the slot until it is closed.** Nothing starts while
`openRun` is non-nil, in `evaluate` and in `backUpNow`. This covers the
startup grace, the close confirmation (D9), and the moment between a backup
ending and the next tick noticing. `start` is never reached with an open run.
*Reason: Time Machine runs one backup at a time, and a request that has not
shown up in `tmutil status` yet is still that one backup.* The
`awaitingCloseConfirmation` guards from spec 015 §4 become instances of this
rule. `backUpNow` refuses silently, as its other refusals do today.

Three guards keep the slot from being held by nothing. Their common reason:
a broken history file must not stop backups.

- `start` sets `openRun` only if appending the run record succeeded. If the
  append throws (an unreadable `history.json`), it still calls `tmutil`, as
  today, and tracks nothing. `adoptIfNeeded` follows the same rule and, when
  the append throws, sets neither `openRun` nor `lastAttempt`: Escapement did
  not ask for that backup, so it costs the destination no cooldown. Adoption
  is tried again on every tick.
- At the top of `reconcileOpenRuns`, after a successful history load, an
  `openRun` whose id is not among the `.running` run records is cleared.
- `reconcileOpenRuns` tells a failed history load from an empty history. On a
  tick where the load fails and a run is open, the runner judges liveness
  from the status with what `OpenRun` holds. A live status updates the
  observations and clears `nonLiveSince`. A non-live status sets
  `nonLiveSince` if it is nil, and once `now - nonLiveSince >=
  closeConfirmation` the runner sets `openRun = nil` and writes nothing: no
  outcome, no `backupRecords()` call, `lastAttempt` untouched. R4's startup
  grace is not applied on such a tick, and the stall watchdog and adoption
  are skipped. If the file becomes readable before the run is dropped, the
  normal rules resume with the observations intact. If it becomes readable
  after, the `.running` record is a stranded record and closes by D11.

**The slot is also held while a stranded record waits to be judged.** A
*stranded record* is a `.running` run record that is not the open run. It is
*held* from the first tick that finds it non-live until a tick has judged it
(D11): the record is closed, or the write that closes it failed. The runner
is *settling* when `openRun` is non-nil or a stranded record is held. `evaluate` starts nothing
while settling. *Reason: without the hold the destination is still due and a
second backup starts on the tick that found the record.*

The wait in rule S2a runs on the runner's clock, `strandedNonLiveSince:
[BackupRun.ID: Date]`. An entry is set on a non-live tick, removed by a live
tick for that record, and dropped when the record is no longer `.running` in
history. The runner also remembers the ids of stranded records whose closing
write failed, until the record is no longer `.running`. Such a record keeps
its entry, is not held again, and never blocks a start.

The hold ends at the judgement and not when the wait elapses, because the
two are a tick apart. A Back Up Now for the same destination in that gap
would add a second `.running` record, and the old one would later be closed
`.completed` on the new backup's snapshot.

`backUpNow` can run before any tick has looked at a stranded record:
`AgentService.runTick` handles commands before it calls `evaluate`, and the
status menu calls `backUpNow` directly. So `backUpNow` reads history itself
and refuses when a readable history holds a `.running` record that is not the
open run, unless that record's closing write is one the runner remembers as
failed. A record with no entry blocks, and so does one whose wait has elapsed
but which no tick has judged yet. `backUpNow` neither creates the entry nor
judges the record; the next `evaluate` does.

**D2a. Adoption is blocked only by a run record of the same destination.**
Spec 015 §1, condition 2, becomes: no `.running` run record exists for the
destination the status names. The other two conditions stand. *Reason: the
condition exists so that a backup belonging to a stranded record is not
adopted a second time, and a record of another destination cannot be that
backup.* A stranded record of A is then judged on its own clock beside the
adopted open run of B, which holds the slot and takes a Stop like any
external run. A stranded record of the same destination that is live still
blocks adoption (section 2.7).

**D3. Due-ness never looks behind `effectiveFrom`.** In
`Scheduler.dueOccurrence` the reference is the later of the last reference run
(D13) and `effectiveFrom`. *Reason: the property's own contract, "configuring a
schedule never triggers an immediate backup".* An Apply that only toggles
Enabled also moves `effectiveFrom`, as today, so re-enabling a schedule does
not fire the times that passed while it was off. `effectiveFrom` stays the
recurrence anchor.

**D4. A status without a destination still counts as the open run's.**
`isLive` and `isStopping` keep their rule: a nil destination matches. F5's
zero-length completed runs came from that rule only because one live sample
was enough to record `.completed`. Under D11 it is not, so the rule stays and
the outcome is corrected there. *Reason: with D2 nothing else can be running
when the agent has just started a backup, and refusing nil samples would file
a real backup as "did not start" if `tmutil` ever omits the id.* A status
naming a different destination does not count, as today.

**D4a. Escapement's own Stop is recorded without waiting to observe it.**
`SchedulerRunner` gains `public func noteStopRequested()`, which sets
`observedStopping` on the open run if there is one. `AgentService` calls it in
both places that call `control.stopBackup()` for the user:
`processCommands` (`.stop`) and `statusItemStop`. *Reason: a local disk can
finish stopping inside one poll, and the run would otherwise be judged as if
nobody had stopped it.* The stall watchdog's own stop is not a user stop and
keeps its `.failed("stalled")`.

The call comes before `stopBackup()` and stands even if that call then
throws, because a tick can run during the `await` and find the backup already
gone. `noteStopRequested` does nothing when the open run has been seen
running and is no longer live (`observedRunning` and `nonLiveSince != nil`):
that backup has ended, and the Stop was aimed at something else. A run not
yet seen running is still marked, so a Stop during the startup grace works.

### 2.2 Removed destinations

**D5. The agent does not start a schedule whose destination Time Machine does
not list.** The runner keeps the id set from the last successful
`control.destinations()` and the time of the last attempt, successful or not.
On a tick where at least one schedule is due and the last attempt is missing
or older than `destinationListMaxAge` (60 s, injected in `init` like the other
intervals), it fetches, whether or not the slot is free. A destination is
*absent* when the last successful fetch did not contain it. A failed fetch
changes nothing: the previous set stays, and with no previous set nothing is
absent. *Reason: answer 1's premise, that one failed read must not cost a good
schedule.*

In `evaluate`, absent ids are removed from the result of `dueSchedules` before
anything else uses it. An absent destination is therefore not due for any
purpose: not in the decision, no skipped rows, not in `AgentState.waiting`.
`backUpNow` does not consult the list.

Checked: `tmutil destinationinfo -X` on a Mac with no destination prints an
empty dictionary, which the parser reads as an empty list (fixture
`destinationinfo-none.plist`). Every schedule is then absent, which is the
correct reading.

**D6. The app shows a schedule without a destination and lets the user remove
it.** `AppController` gains `hasLoadedDestinations`, false until a destination
fetch succeeds in this run of the app. When it is true, `RowBuilder.rows`
appends one *detached* row per configured schedule whose destination is not in
the list. `AppController` already keeps the last good list when a fetch fails,
so a failed read detaches nothing, at launch included. *Reason: answer 1.*
Nothing removes a schedule but the user.

`DestinationRow` gains `isDetached: Bool`. A detached row's `destination` is
`Destination(id: <the schedule's id>, name: "Removed destination", kind:
.local, isLastUsed: false)`, so it takes the local-disk icon. It shows:

| Field | Value |
| --- | --- |
| Name | "Removed destination" |
| Schedule summary | as for any schedule |
| Status | "No longer in Time Machine", whatever the activity |
| Busy state, progress | never busy, no progress, even when a status has no destination |
| Next line | the empty string, not "Next: " |
| Last | as for any destination, from history |

Detached rows come after all listed destinations, in configuration order,
under every sort. Search matches them by "Removed destination" and by id.

The inspector learns of the detached state with the selection (a flag beside
the destination in `showDestination`). For a detached row it shows the name,
the destination id where a listed destination shows its kind, the sentence
"This destination is no longer set up in Time Machine, so its schedule does
not run.", and the existing "Remove Schedule" button, enabled. The Enabled
switch, the schedule editor, Cancel and Apply are hidden. "Remove Schedule"
is the Remove button the summary promises.

Four behaviours follow, each a change from today:

- Remove Schedule on a detached row calls
  `AppController.removeSchedule(destinationID:)` with no confirmation, then
  clears the selection and shows the inspector's placeholder. Today
  `InspectorViewController.remove` re-shows the destination it was holding.
- When the selected row changes between listed and detached, the inspector is
  shown again for it, although the id is the same.
  (`reconcileSelection` reports only id changes today.) Unsaved edits are
  dropped without a prompt.
- A detached selection never has unsaved edits, so
  `MainWindowController.confirmDiscardIfNeeded` does not prompt for it and
  `commit` is never reached for it.
- Back Up Now does nothing for a detached selection: `backupAction` and
  `menuBackUpNow` return early, and the toolbar button is disabled wherever
  its title and enabled state are set today. The menu item has no validation
  today and stays enabled.

**D7. The agent's menu does not name an absent destination.**
`AgentService.refreshStatusItem` keeps the fetch result optional instead of
flattening a failure to an empty list. `StatusSummaryBuilder.stateLine` takes
the listed ids as an optional set: with a set, schedules outside it are
ignored for "Next backup:", and when that leaves none the line is "No backups
scheduled"; with nil (the fetch failed) it behaves as today, raw-id fallback
included. The destination list for the Back Up Now submenu is unchanged.

### 2.3 Judging a finished run

**D8. The runner records whether it saw a phase after copying.**
`BackupActivity.Phase` gains `case postBackupThinning`, mapped from the raw
phase `ThinningPostBackup`; `ThinningPreBackup` and `Thinning` stay
`.thinning`. Its `displayName` is "Cleaning up", the same as `.thinning`.
`Phase` gains `var isAfterCopy: Bool`, true for `.finishing` and
`.postBackupThinning` only. `OpenRun` gains `observedAfterCopy: Bool`, set
when a live status for the run reports a phase with `isAfterCopy`. Adoption
(spec 015 §1) seeds it from the adopting status.

Checked by probe on macOS 27.2: the system's phase names include `Copying`,
`Finishing`, `ThinningPostBackup` and `DeletingOldBackups`, and in one logged
backup the snapshot was completed 70 s before the backup session ended, with
thinning in between. Not checked: the order in which `tmutil status` reports
those phases. W0 measured it: `Copying`, `Finishing`, `ThinningPostBackup`,
then idle, in all 14 backups, with neither later phase before `Copying`
ended. `DeletingOldBackups` is not counted because nothing shows it only
follows a finished copy.

**D9. A run closes at once on a new snapshot; otherwise only after it has been
non-live for `closeConfirmation`.** `OpenRun.awaitingCloseConfirmation`
becomes `nonLiveSince: Date?`: set on the first non-live tick, cleared by any
live tick. A run is closed by rules R3 to R8 only on a tick where
`now - nonLiveSince >= closeConfirmation` (30 s, injected). This replaces spec
015 §4's count of two polls and applies to every trigger. *Reasons: the
outcomes now include a notified failure and a retry, so one bad sample must
not decide them; Time Machine was seen to write its file about 7 s after a
backup ended; and a count of ticks proves nothing here, because the agent's
own writes re-trigger a tick within milliseconds.* D2 holds the slot
meanwhile.

The agent keeps its 5 s poll while the runner is settling, so the confirming
tick comes within about 5 s of `closeConfirmation`. `SchedulerRunner` exposes
`public var isSettling: Bool` (D2), and `AgentService.rescheduleTimer` uses
`activePoll` when the status is not idle or `isSettling` is true. *Reason:
the snapshot date reaches Time Machine's file 2 to 8 s after the status goes
idle in most backups (section 6.1), so the first idle tick rarely has it. On
the 60 s idle timer every backup would hold the slot, and refuse Back Up Now,
for up to a minute after it ended.* The extra polling is bounded by
`startupGrace` for a run never seen and by `closeConfirmation` otherwise.

**D10. The agent reads Time Machine's entries when it can.**
`TimeMachineControlling` gains one method that never throws:

    func backupRecords() async -> BackupRecordReading

    public enum BackupRecordReading: Hashable, Sendable {
        case unreadable
        case readable([String: DestinationRecord])   // keyed by destination id
    }
    public struct DestinationRecord: Hashable, Sendable {
        public let latestSnapshot: Date?   // newest SnapshotDates entry
        public let result: Int?            // RESULT
    }

`TMUtilController` reads the plist at its existing `preferencesURL`. A file
that cannot be read or parsed, or has no `Destinations` array, is
`.unreadable`. An entry without `DestinationID` is left out. The parsing lives
in `TimeMachineOutputParser` so it is tested against a fixture.

Checked on macOS 27.2 from a process with access: the file is a binary plist
with a top-level `Destinations` array; each entry has `DestinationID` (a
string equal to the `ID` that `destinationinfo -X` reports), `SnapshotDates`
(dates, ascending) and `RESULT` (integer; 0 on a destination that backs up, 22
on one unreachable for months). The newest snapshot date is stamped when
copying ends: 26 minutes after the request in the backup examined, and 40 to
113 s before the agent saw idle in four backups. Entries also carry
`AttemptDates`, which is not one-per-backup and is not used. Reported by the
investigation and not re-checked: a launchd job without Full Disk Access is
refused the file with "permission denied". Not checked, and measured in W0:
how long after idle the new date is in the file, and which bundle the Full
Disk Access grant must name for the agent's read to succeed. W0 measured the
first: 3 s before the first idle sample to 8 s after it. The second is still
open and is settled by playtest line P9.

**D11. The rules for closing a `.running` run record on a non-live tick.**
One `backupRecords()` call is made on such a tick. The run's *entry* is the
Time Machine entry for its destination; there is none when the reading is
`.unreadable` or lacks that id.

For a stranded record (a `.running` run record that is not the open run,
left by a restart; it has no observations), the first rule that fits:

| Rule | Condition | Outcome |
| --- | --- | --- |
| S1 | its entry's `latestSnapshot` is later than its `startedAt` | `.completed`, on this tick |
| S2a | it has been non-live for less than `closeConfirmation` (D2) | stays `.running` |
| S2 | otherwise | `.failed(reason: "interrupted")` |

For the open run, the first rule that fits:

| Rule | Condition | Outcome |
| --- | --- | --- |
| R1 | its entry's `latestSnapshot` is later than its `startedAt` | `.completed`, on this tick |
| R2 | `now - nonLiveSince < closeConfirmation` | stays `.running` |
| R3 | `observedStopping` | `.cancelled` |
| R4 | not `observedRunning`, and `now - startedAt < startupGrace` | stays `.running` |
| R5 | not `observedRunning` | `.failed(reason: "backup did not start")` |
| R6 | it has an entry, and its trigger is not `.external` | `.failed(reason: "no backup was recorded")`, or `"no backup was recorded (Time Machine result N)"` when `result` is non-zero |
| R7 | `observedAfterCopy` | `.completed` |
| R8 | otherwise | `.unconfirmed` |

Both sets of rules are applied afresh, with a new reading, on every non-live
tick until one closes the run. The stall watchdog (spec 012 §2) and the
failure to launch `tmutil` are unchanged.

`finishedAt` is when the backup ended as far as the agent can tell, never
when the agent got round to judging it. `close(run:outcome:)` takes the date:

| Close | `finishedAt` |
| --- | --- |
| The open run, by R1, R3, R5, R6, R7 or R8 | `openRun.nonLiveSince ?? now()` |
| A stranded record, by S1 | `min(entry.latestSnapshot, now())` |
| A stranded record, by S2 | `strandedNonLiveSince[id] ?? now()` |
| `stall`, a failure to launch `tmutil`, skipped rows | `now()`, as before |

*Reason: `finishedAt` is the reference date for due-ness (D13). Stamped at
the confirming tick, it counts a scheduled time that fell inside the
confirmation as covered, and after a sleep or days with the agent off it
counts every time in between.* R1 does not use the snapshot date for the open
run. That date is stamped when copying ends, 7 to 51 s before idle in the
measurement, so a time that passes during thinning would start a second
backup straight after the first; a time that passes while a destination's own
backup runs is covered by that backup. S1 uses the snapshot date because the
agent saw no end for a stranded record.

*Reasons.* R1 comes first because a snapshot is the only proof there is; it
also rescues a short backup that ran wholly between two polls, which today is
filed "backup did not start". R6 is a failure because with the entry in hand
its silence is evidence. R6 skips external runs because their `startedAt` is
when the agent first saw them, which can be after the snapshot was stamped; a
good external backup adopted late would otherwise be filed as failed. Such a
run is judged by R7 and R8. R8 is answer 3.

**D12. `BackupRun.Outcome` gains `case unconfirmed`.** The backup ended, the
agent did not see it reach a phase after copying, and it has no entry to
check. It is not a failure: no notification, and `consecutiveFailures` stops
counting at it as it does at `.completed`, so the wait after it is the flat
`retryCooldown` (15 min). When the runner closes a run `.unconfirmed` it sets
`lastAttempt[destinationID] = now()`, so the wait runs from the end of the
backup: at the confirming tick, 30 to 35 s after the backup's `finishedAt`,
which is close enough not to need a second clock. It is an attempt for
fairness (`mostRecentAttempts`), like every outcome but `.skipped`. The retry's trigger comes from `triggerFor` as for any
start, so it usually reads "Catch-up".

**D13. One retry, then the schedule moves on.** `HistoryStore.lastCompleted`
returns, per destination, the date of the newest *reference run*. Walk the
destination's run records oldest first by `startedAt`, ignoring `.skipped`
and `.running`, with a counter starting at 0:

- `.completed`: a reference run; counter to 0.
- `.unconfirmed`: counter plus 1. If it is now 2, this is a reference run and
  the counter returns to 0.
- `.failed`, `.cancelled`: counter to 0.

The reference date is `finishedAt ?? startedAt`, as today. *Reason: answer 3,
"retried once … if that also ends unconfirmed, the schedule moves on".* The
count is per destination, not per scheduled time: a manual or external run
that ends unconfirmed counts in the same walk.

**D14. The agent publishes whether it can read the entries.** `AgentState`
gains `public private(set) var backupRecordReadable: Bool?` with a mutating
setter, optional so existing `state.json` files decode. The runner sets it
from a reading on its first `evaluate` and from each reading it takes under
D11, and writes `state.json` only when the value changes. *Reason: the grant
belongs to the agent's process, so only the agent can say whether it has it.*

**D15. Settings says which kind of result the user is getting.** One wrapping
label in `SettingsWindowController.build`, directly under `notifyCheckbox`,
420 wide like the separators:

| `backupRecordReadable` | Text |
| --- | --- |
| `true` | "Backup results come from Time Machine's own record." |
| `false` or nil | "Backup results are estimated. With Full Disk Access, Escapement reads them from Time Machine's own record." |

The label is always shown. `refresh()` resizes the window when its text
changes, as it does for `isShowingMenuBarBlocked`. No button and no prompt.
The one-time alert in `MainWindowController.maybePromptForFullDiskAccess` is
about the automatic backup conflict and is not changed.

### 2.4 Skipped entries

**D16. One skipped row per missed scheduled time.** On every tick that gets
past the pause guard, for each destination that is due, not absent, and not
started on this tick:

1. Take its *newest* scheduled time at or before now. `Scheduler.dueSchedules`
   returns it beside the due occurrence, and the runner's `recordSkipped` and
   `updateWaiting` take the new shape:
   `[(destinationID: String, occurrence: Date, latestOccurrence: Date)]`.
   `Recurrence` only walks forward, so the scheduler computes it by calling
   `nextFireDate(after:calendar:anchor:)` repeatedly, starting after the
   later of the due-ness reference (D3) and `now` minus 32 days, and keeping
   the last result at or before now. If that walk finds none, it is repeated
   starting after the later of the reference and `now` minus 400 days. If
   that also finds none, it is the due occurrence. The 32-day bound keeps an
   hourly schedule with an old reference cheap on every tick. The second pass
   covers sparse schedules: the widest gap a valid recurrence has is 366 days
   (`daily(everyDays: 366)`), so the newest time is at most 398 days back,
   and a schedule with no time in the last 32 days has few to step over.
2. Write no row if a run for the destination started at or after that time
   (`lastAttempts[id] >= latestOccurrence`), or if a `.skipped` row with the
   same destination and time exists. The key format is unchanged.
3. Otherwise append
   `BackupRun(destinationID:, trigger: .scheduled, startedAt: latestOccurrence, finishedAt: now(), outcome: .skipped(reason:))`.

No row is written for a destination whose own backup had ended before the
scheduled time and is waiting to be judged: the open run is this
destination's and `latestOccurrence` is later than its `nonLiveSince`, or a
held stranded record is this destination's, whatever the time. Rows for other
destinations are unaffected. A time at or before the open run's
`nonLiveSince` gets its row as usual, with "the previous backup was still
running": the run will be dated as ending at `nonLiveSince` (D11), so by the
agent's own account it was running at that time, and this is the row a time
gets when the first tick after a sleep finds the backup gone. *Reason: in that window "the previous backup was still
running" is false, and what follows is decided within seconds. If the run
closes as a reference run that finished before the scheduled time, the time
is started and needs no row. If it closes failed, cancelled or unconfirmed,
the destination is in cooldown on the next tick and gets its row then, with
the true reason. A stranded record has no known end, so none of its
destination's times gets a row while it is held.* During a startup grace the
row is only deferred: it is written once the run is seen live with the time
behind it.

*Reason: answer 4.* Because the row is for the newest time, an hourly
schedule blocked for six waking hours gets six rows, one as each hour passes,
and a Mac that slept through five of them gets at most one, for the newest,
and only if the destination is blocked when the agent next evaluates. A paused
agent writes none, because the pause guard returns first, as today. A
destination in cooldown gets rows like any other; today it gets none when it
is the winner.

**D17. Every skipped row carries a reason.** The stored string is the
displayed text, like the existing failure reasons. The holder is
`openRun?.destinationID`, else the destination of a held stranded record
(D2), else the destination `tmutil status` names, else the destination
starting on this tick.

| Condition, first that fits | `reason` |
| --- | --- |
| the slot is busy or taken this tick, and the holder is this destination | "the previous backup was still running" |
| the slot is busy or taken this tick, any other or unknown holder | "waiting for another destination's backup" |
| in cooldown, and its newest attempt in history is `.failed` | "waiting to retry after a failure" |
| in cooldown otherwise | "waiting to retry" |

"Busy" means activity is not `.idle` or the runner is settling (D2). "Taken this
tick" means another destination won the decision. Every due destination that
does not start meets one of the four. Rows written by earlier versions keep
`reason: nil` and display as "Skipped".

### 2.5 Display

**D18. Strings for the new outcome.** `.unconfirmed` is a finished outcome:
`RowBuilder.lastRunText` and `StatusSummary.latestLine` include it where they
choose the run to show, as they include `.cancelled`.

| Place | Text |
| --- | --- |
| Activity Log Result (`LogWindowController`) | "Ended, not confirmed" |
| Card (`RowBuilder.lastRunText`) | "Not confirmed \(ago)" |
| Agent menu (`StatusSummary.latestLine`) | "Latest backup: not confirmed \(when)" |
| Notification | none |

The Activity Log's "Skipped: \(reason)" format already exists and now always
has a reason for new rows.

### 2.6 Compatibility

**D19. `history.json` is forward-only, as it was for `.skipped` and
`.external`.** A file written before this change decodes unchanged. A file
containing `.unconfirmed` does not decode in an older build: the whole array
fails, the older agent schedules as if it had no history and cannot append,
the older app shows an empty log, and the file is left untouched, so
reinstalling the newer build restores everything. The app and the agent ship
in one bundle, so the two differ only across a downgrade or while an old
process is still running after an update. *Reason: a tolerant decoder cannot
help builds already shipped, and a build that mapped an unknown case to a
known one would write the mapped value back and lose the original.* Skipped
reasons need no schema change (`reason` is already `String?`). `state.json`
gains an optional key, which older builds ignore.

### 2.7 Out of scope

Power Nap and wake scheduling: a probe on a real Mac showed the backup daemon
holds its own sleep assertion and backups already run in dark wake.
Re-adopting a run stranded by an agent restart whose backup is still live
(spec 015, Out of scope). Storing destination names in the configuration. Any
change to the stall watchdog, the backoff formula, or the 500-row history
retention. The timer cadence changes in one respect only, the 5 s poll while
settling (D9).

## 3. Forks

None open. One opened in W0 and is closed. Every measured backup showed a
phase after copying at the 5 s poll, which raised the question from choice 3
of whether "failed" describes R8 better than "ended, not confirmed". Kurt
kept "Ended, not confirmed". The measurement covers one network destination,
a shortest window of 7 s against a 5 s poll, and no backup that copied for
less than 144 s.

## 4. Site inventory

Gathered by search at v0.9.0. `Kit/` is `Sources/EscapementKit`, `Agent/` is
`Sources/EscapementAgent`, `App/` is `Sources/EscapementApp`.

**Starting a backup.** Both reach `SchedulerRunner.start`:

- `SchedulerRunner.evaluate`, driven by `AgentService.runTick` (timer, wake
  plus 10 s, the support-directory watcher, status-menu actions). `runTick`
  runs `processCommands()` before `evaluate()`.
- `SchedulerRunner.backUpNow`, from `AgentCommand.backUpNow` in
  `AgentService.processCommands` (toolbar "Back Up Now":
  `MainWindowController.backupAction`; menu Schedule › Back Up Now, ⌘B:
  `AppDelegate.backUpNow` to `MainWindowController.menuBackUpNow`) and
  directly from `AgentService.statusItemBackUpNow` (status menu).

**Stopping a backup.** `control.stopBackup()` is called from
`AgentService.processCommands` (`.stop`), `AgentService.statusItemStop`, and
`SchedulerRunner.stall`.

**Choosing the winner.** `Scheduler.decision`, `Scheduler.fairestDue`,
`Scheduler.dueSchedules`, `Scheduler.dueOccurrence`, `Scheduler.nextWakeUp`;
`Recurrence.nextFireDate(after:calendar:anchor:)`; the `actuallyStarting`
computation, `cooldown(consecutiveFailures:)`,
`consecutiveFailures(for:in:)`, `triggerFor`, `recordSkipped`, `skipKey`,
`updateWaiting` and `holder` in `SchedulerRunner`.

**Setting an outcome.** All in `SchedulerRunner`: `start` (`.running`; and
`.failed` when `tmutil` could not be launched), `adoptIfNeeded` (`.running`),
`closeFinished` (`.completed`, `.cancelled`, `.failed("backup did not
start")`, `.failed("interrupted")`), `stall` (`.failed("stalled")`),
`recordSkipped` (`.skipped`), all through `close(run:outcome:)` except the
appends. Liveness: `isLive`, `isStopping`, the `OpenRun` struct, and the loop
in `reconcileOpenRuns`.

**Reading history for decisions.** `HistoryStore.lastCompleted(in:)`,
`lastCompletedRuns()`, `mostRecentAttempts(in:)`, `mostRecentAttempts()`,
`append` (trims to `retentionLimit`, 500) in `Kit/Stores.swift`.

**Reading Time Machine.** `TimeMachineControlling` (`Kit/`), implemented by
`TMUtilController` and by `FakeTimeMachine` in
`Tests/EscapementKitTests/Fakes.swift`. The plist is read today only by
`TMUtilController.automaticBackupState`, called only from
`AppController.refreshState`. Status phases:
`BackupActivity.Phase.init(rawValue:)`, `Phase.displayName` in
`Kit/StatusSummary.swift`, and
`TimeMachineOutputParser.activity(fromStatusOutput:)`. Destination list:
`TimeMachineOutputParser.destinations(fromDestinationInfoPlist:)`; callers
`AppController.refreshState` (keeps the last good list on failure),
`AgentService.refreshStatusItem` and `AgentService.notifyOfNewFailures` (both
treat failure as an empty list, on every tick).

**Rendering an outcome.** `LogWindowController.tableView(_:objectValueFor:row:)`;
`DisplayModel.RowBuilder.lastRunText`; `StatusSummary.latestLine`;
`AgentService.notifyOfNewFailures` and `seedKnownFailures` (only `.failed`).
Each switches on `Outcome`.

**Rendering destinations and schedules.** `DisplayModel.DestinationRow`,
`RowBuilder.rows`, `statusText`, `isBusy`, `progress`, `nextRunText`,
`scheduleSummary`; `DestinationCardView.configure`;
`DestinationListViewController` (search, sort "Name", "Next backup", "Status",
`reconcileSelection`, `onSelect`); `InspectorViewController`
(`showDestination`, `commit`, `apply`, `remove`, `revert`);
`MainWindowController.backupAction`, `menuBackUpNow`,
`confirmDiscardIfNeeded`; `StatusSummaryBuilder.stateLine`;
`StatusItemController.menuNeedsUpdate`. `AppDelegate.validateMenuItem` exists
but is never invoked; no menu item is validated today.

**Setting `effectiveFrom`.** `InspectorViewController.commit` only, reached
from Apply and from the discard prompt's Save in
`MainWindowController.confirmDiscardIfNeeded`.

**Agent state.** `AgentState` (`Kit/AgentState.swift`); writers
`SchedulerRunner.pause`, `resume`, `updateWaiting`,
`AgentService.observeMenuBarSuppression`, `performUpdateCheck`; reader
`AppController.refreshState`. `AgentState.waiting` is read by no UI code.

**Settings.** `SettingsWindowController.build` and `refresh`.

**Commands that touch scheduling.** `AgentCommand.backUpNow`, `.stop`,
`.pause`, `.resume`; the user actions are toolbar and menu Back Up Now and
Stop, menu and banner Pause and Resume, inspector Apply, Enabled and Remove
Schedule, the discard prompt's Save and Discard, Settings Turn On and Turn
Off, and the status menu's Back Up Now, Stop Backup, Pause, Resume and Turn
Off Background Backups.

## 5. State matrix

Everything not listed behaves as it does today.

| State | Command | Result |
| --- | --- | --- |
| A run is open and status reads idle: startup grace, close confirmation, or just ended | Back Up Now, any entry point, any destination | Refused silently. Today it starts and strands the open run. |
| same | Scheduled start comes due | Deferred; the destination gets a skipped row per D16 and D17. |
| A stranded record is held, or has not been looked at yet | Back Up Now, any entry point, any destination | Refused silently (D2). |
| A stranded record is held | Scheduled start comes due | Deferred. Another destination gets a skipped row; the record's own destination gets none (D16). |
| A stranded record of one destination is held | A backup of another destination starts outside Escapement | Adopted on the next tick (D2a). |
| The open run was seen running and is no longer live | Stop from Escapement | `stopbackup` is issued; the run is not marked stopped (D4a). |
| A run is open, any status | Stop from Escapement (toolbar, menu, status menu) | `stopbackup` is issued as today and the run is marked stopped (D4a). It closes `.cancelled` by R3, or `.completed` by R1 if the snapshot already exists. |
| same | Stop from outside Escapement | `.cancelled` if `Stopping` is observed; otherwise judged by R5 to R8 like any run. |
| same | Pause | Reconciliation continues and the run closes by D11. Nothing new starts. |
| Detached row selected | Toolbar and menu Back Up Now | No effect; the toolbar button is disabled. |
| same | Apply, Enabled, Cancel | Not shown. |
| same | Selecting another row | No discard prompt. |
| same | Remove Schedule | The schedule is removed, the row disappears, the inspector shows its placeholder. |
| Selected row becomes detached, or a detached row's destination returns | none (a refresh) | The inspector is shown again in the new state; unsaved edits are dropped. |
| Destination absent | Scheduled time passes | No start, no skipped row. |
| same | `AgentCommand.backUpNow` for its id, however it arrives | As today: started, and closed by D11 (normally R5). |
| Last run `.unconfirmed`, retry pending | Back Up Now on that destination | Starts at once (manual starts ignore cooldown). If it also ends unconfirmed the schedule moves on. |
| same | Apply on that destination's schedule | `effectiveFrom` moves to now, so the pending retry is dropped (D3). |
| same | Pause, then Resume after the cooldown | The retry starts on the first tick after Resume. |
| Destination in cooldown, another due | Scheduled start | The other destination starts. Today nothing starts. |
| Destination in cooldown | Back Up Now on it | Starts, as today. |
| `backupRecordReadable` true or false | every command | No difference in commands; only D11's rules differ. |

## 6. Work packages

Strict TDD per `CLAUDE.md`. The tests in W1 are written by a different agent
from the one that implements against them. W2, W3 and W4 edit the same files
and run in that order. W6 can run beside W3 and W4. The project's quick check
is `swift test` (303 tests pass at the starting commit);
`scripts/build-app.sh release` builds and signs the app for the playtest, and
an ad-hoc build cannot register the agent. Count builds already running on the
machine before starting one.

| Id | Delivers | Type | Tier | Oracle |
| --- | --- | --- | --- | --- |
| W0 | The measurement in section 6.1, written to a file. No product code. | `diagnosis` | Sonnet | The numbers. Gates in 6.1. |
| W1 | Failing tests T1 to T34 (section 6.2), the fake and harness extensions they need, and the compiling stubs (enum cases, protocol method, parameters, `noteStopRequested`) that let them build. Each test confirmed to fail for the stated reason. | `core-specs` | Sonnet | This spec's test list. |
| W2 | D1's `excluding`, D3, D16's `latestOccurrence`, in `Kit/Scheduler.swift`. | `impl-against-tests` | Haiku | T1 to T6. |
| W3 | D1, D2, D4a, D5, D16, D17 in `SchedulerRunner`, and the two `noteStopRequested` calls in `AgentService`. | `core-fix-reproduced` | Sonnet, Opus reads the diff | T7 to T19. |
| W4 | D8 to D14: the phase case, `backupRecords` in `TMUtilController` and the parser, the closing rules, `.unconfirmed`, the reference-run walk, `backupRecordReadable`. | `core-fix-reproduced` | Sonnet, Opus reads the diff | T20 to T34. |
| W5 | D15 and D18: the strings, the Settings label, the exhaustive switches. | `ui-sibling` | Haiku | Sites in section 4 under "Rendering an outcome" and "Settings"; T34 covers the Kit string. |
| W6 | D6 and D7: detached rows, the inspector's detached state, the selection and discard changes, Back Up Now guards, the agent menu line. | `ui-judgment` | Sonnet | T33 for `stateLine`; playtest P5 to P7. `RowBuilder` is in the app target and has no unit test. |
| W7 | Prose that names Full Disk Access or run results: `README.md`, `web/content/docs.md`, `web/content/faq.md`; the W0 findings in `ARCHITECTURE.md`; flip this spec's Status line. One agent. | `other` (docs) | Fable, with the `human-voice` skill | Read against D10 and D15. |

The escalation trigger "an edit to a test written first" applies to T1 to T34
as W1 delivered them. T6a, T10a, T10b, T22a to T22c and T35 to T48 were added
after the audit and review, and T22 was reworded with rule S2a; those are
amendments to the design, made by the test author. `web/content/_index.md` and `web/content/download.md`
say Full Disk Access is not required. That stays true and they are not edited.

### 6.1 W0: what to measure

On a real Mac with at least one reachable destination, before any product
code. A scratch script polls `tmutil status` once a second (one call takes
under 10 ms) and marks every fifth sample as what the agent would have seen;
delete it afterwards. Back up at least ten times with
`tmutil startbackup --destination <id>`, at least three of them small
incrementals that copy for under a minute.

Record, per backup:

1. Whether a fifth-sample poll saw `Finishing` or `ThinningPostBackup`, and
   how long each lasted at one-second resolution.
2. The raw `BackupPhase` sequence, to show what follows `Copying` and that
   neither phase appears before it.
3. Whether any sample had `Running = 1` and no `DestinationID`, and in which
   phase.
4. From a process that can read
   `/Library/Preferences/com.apple.TimeMachine.plist`: the new `SnapshotDates`
   value, when it first appeared in the file relative to the first idle
   sample, and that it is later than the time `startbackup` was issued.

Then:

- If a fifth-sample poll saw a phase after copying in every backup, stop and
  return to Kurt (section 3).
- If the new snapshot date appears in the file more than 20 s after the first
  idle sample, or is not later than the request time, stop and ask Fable:
  `closeConfirmation` or R1 needs another margin.
- If `ThinningPostBackup` or `Finishing` is ever seen before `Copying` ends,
  stop and ask Fable: D8 counts it as proof.
- A status with `Running = 1` and no `DestinationID` needs no decision (D4).
  Record what was seen in `ARCHITECTURE.md` under platform findings.

### 6.2 W1: the tests

All in `Tests/EscapementKitTests`. `FakeTimeMachine` gains a scriptable
`backupRecords` reading (default `.unreadable`, which keeps existing tests on
the no-access rules) and a way to make `destinations()` throw.
`Harness.setDaily` and its siblings add the destination to the fake's list, so
a scheduled destination is listed unless a test removes it; without that,
every existing scheduled-start test would find its destination absent.
`Harness` exposes `startupGrace`, `retryCooldown`, `closeConfirmation` and
`destinationListMaxAge`, and a way to build a second runner over the same
stores (a restart).

"Goes idle and is confirmed" below means: set activity `.idle`, `evaluate`,
advance the clock by `closeConfirmation`, `evaluate` again.

Existing tests that pin behaviour this spec changes are updated in W1, not
deleted, each keeping its intent. Any test that closes a run on a single idle
tick, or expects `.completed` with no evidence, is one of them. Known ones:
`completesRun`, `closesStrandedRun`, `failsRunThatNeverStarted`,
`timeoutLeavesRunOpen`, `timeoutWithNoBackupClosesAsDidNotStart`,
`completionResetsBackoff`, `backoffLengthensCooldownExponentially`,
`ownRunStoppedClosesAsCancelled`, `adoptsOnSameTickAnotherCloses`,
`noOverlapDuringStartupGrace`, `skippedRecordedOncePerOccurrence`,
`waitingStateReflectsBlocking`, `waitingDuringCooldownHasNoHolder`,
`retryCooldown`, `externalCompletionAdvancesDueness`,
`manualStopReachesAdoptedRun`, and the rest of the "External backup detection"
suite, whose adopted runs now end `.unconfirmed` unless the test scripts a
phase after copying or a Time Machine entry; give each whichever its intent
needs. The `StatusSummaryTests` case that expects "Next backup: GONE at …"
stays, passing nil for the listed ids.

Scheduler (`SchedulerTests`):

- T1. Two due destinations, the one with the older attempt in `excluding`:
  the other is returned.
- T2. Every due destination excluded: `.idle`.
- T3. A completed run at 09:00, `effectiveFrom` 23:27, a daily 14:30
  schedule, now 23:30: not due. Due at 14:30 the next day.
- T4. No completed run: the reference is `effectiveFrom`, as today.
- T5. Hourly schedule, reference six hours old: `latestOccurrence` is the
  newest hour at or before now, and `occurrence` is the oldest. A daily
  schedule due once: the two are equal.
- T6. `latestOccurrence` never precedes `effectiveFrom`, and with a reference
  90 days old it is still the newest time at or before now.
- T6a. Monthly on the 31st at 03:00, `effectiveFrom` 1 December, no completed
  run, now 30 March 12:00: `occurrence` is 31 December 03:00 and
  `latestOccurrence` is 31 January 03:00. `daily(everyDays: 100)` with a
  reference 250 days old: `latestOccurrence` is the newest firing day at or
  before now.

Runner, choosing (`SchedulerRunnerTests`):

- T7. Starvation. A has failed twice and is in cooldown with the older
  attempt; B is due and eligible. One `evaluate` starts B.
- T8. Slot held in startup grace. Start A with `autoBecomeRunning` off; B
  comes due; `evaluate` within `startupGrace` starts nothing and A's run
  record is still `.running`. After A is seen running and closes, B starts.
- T9. `backUpNow(B)` during A's startup grace starts nothing. `backUpNow(B)`
  after A's status has gone idle and before any `evaluate` starts nothing.
- T10. If `history.append` fails in `start` (make the history file
  undecodable), the backup is still requested and no open run is kept: a
  following `backUpNow` for another destination, with status idle, is not
  refused. Separately, an `openRun` whose run record has been removed from a
  readable history is cleared on the next `evaluate`, and the next start
  proceeds.
- T10a. History undecodable, the status reports a backup of A that Escapement
  did not start, `evaluate`; the status goes idle; `backUpNow(B)` is
  requested with no further `evaluate` and no wait.
- T10b. Start A, one live sample, make the history file undecodable, go idle
  and `evaluate`: `backUpNow(B)` is refused. Advance `closeConfirmation`,
  `evaluate`: `backUpNow(B)` is requested. A live sample after the first idle
  tick restarts the wait.
- T11. Absent destination. The fake lists only B; A and B are due; A is never
  started across several ticks, gets no skipped row, and B starts. The same
  holds when the first `evaluate` happens while B's backup is running.
- T12. `destinations()` throws with no earlier success: A is started as
  today. Throws after a success that listed A: A is still started.
- T13. The list is fetched at most once per `destinationListMaxAge`, whether
  the fetch succeeds or throws, and not at all on a tick with nothing due.
- T14. Start A (not auto-running), report one `.running(destinationID: nil,
  phase: .copying, …)` sample, then go idle and be confirmed: `.unconfirmed`,
  not `.completed`.
- T15. `noteStopRequested()` during a run seen copying, then idle with no
  `.stopping` sample, confirmed: `.cancelled`. With no open run it does
  nothing.
- T16. `.stopping(destinationID: nil)` still cancels the open run (spec 015
  test 9 keeps passing).

Runner, skipped rows:

- T17. Hourly B blocked by a running A for three hours, evaluated every few
  minutes: three rows for B, one per hour, each with reason "waiting for
  another destination's backup", none duplicated.
- T18. Reasons: own backup still running across the next hour ("the previous
  backup was still running"); B loses the decision to A on a free slot
  ("waiting for another destination's backup"); in cooldown after `.failed`
  when the next hour passes ("waiting to retry after a failure"); in cooldown
  after `.cancelled` ("waiting to retry").
- T19. The clock jumps six hours with no `evaluate` (sleep), then B is
  blocked: exactly one row, for the newest hour. Paused across three hours:
  no rows. A run started at or after the time: no row.

Runner, results:

- T20. R1: readable with a snapshot later than `startedAt`; the first idle
  tick closes `.completed`.
- T21. R1 for a run never seen running, inside and after `startupGrace`:
  `.completed`.
- T22. S1, S2a and S2 after a restart: a stranded record with a newer
  snapshot closes `.completed` on the first tick; without one it stays
  `.running` on the first idle tick and on a tick before `closeConfirmation`,
  and is `.failed("interrupted")` once confirmed.
- T22a. A stranded record live across a restart, idle with the old snapshot
  date, the new date in the reading 5 s later: `.completed`, no failure row,
  and no start for that destination in between.
- T22b. While a stranded record is held, `backUpNow` for another destination
  is refused and a due destination gets a skipped row with "waiting for
  another destination's backup"; after the record closes, the start proceeds.
- T22c. The closing write fails after the wait has elapsed: the slot is free
  and a start proceeds. If the harness cannot make `update` fail while `load`
  works, the rule is traced only.
- T23. R6: readable, entry present, no new snapshot, run seen copying: still
  `.running` on the first idle tick and on a second tick before
  `closeConfirmation`; `.failed("no backup was recorded")` once confirmed;
  with `result` 22 the reason ends "(Time Machine result 22)".
- T24. R6 gives way to R1 when the snapshot appears before confirmation.
- T25. R6 skips external runs: an adopted run with an entry whose newest
  snapshot predates adoption, seen in `.postBackupThinning`, confirmed:
  `.completed`; seen only copying: `.unconfirmed`.
- T26. Readable but no entry for the destination: judged by R7 and R8.
- T27. R7: unreadable, `.finishing` seen, confirmed: `.completed`. The same
  with `.postBackupThinning`. `.thinning` alone does not count.
- T28. R8: unreadable, seen copying only, confirmed: `.unconfirmed`. A phase
  after copying reported for a different destination does not count.
- T29. A live sample after the first idle tick clears the confirmation: the
  run stays `.running` and needs a full `closeConfirmation` of idle again
  (own run, not external).
- T30. One retry. Daily A ends `.unconfirmed` after a 40-minute backup: still
  due; not restarted until `retryCooldown` after it ended; restarted then; a
  second `.unconfirmed` makes A not due until its next occurrence.
  `.unconfirmed` then `.completed`: the reference is the completed run.
  `.unconfirmed`, `.failed`, `.unconfirmed`: still due.
- T31. `consecutiveFailures` stops at `.unconfirmed`: after two failures and
  an unconfirmed run the cooldown is `retryCooldown`. `mostRecentAttempts`
  counts `.unconfirmed`.
- T32. `backupRecordReadable` is nil before the first `evaluate`, then
  matches the fake's reading, and `state.json` is not rewritten when it has
  not changed. An `AgentState` file without the key decodes.
- T35. Daily 03:00, completed 9 March, a stranded record from 10 March 03:00
  with a snapshot at 03:40, agent back on 13 March 12:00: the record is
  `.completed` with `finishedAt` 10 March 03:40, and a catch-up starts.
- T36. Hourly A goes idle at 10:59:50 after `.finishing` and is confirmed at
  11:00:20: `finishedAt` is 10:59:50 and A is due for 11:00. The same with a
  six-hour clock jump between the first idle tick and the confirming one.
- T37. R1 on the first idle tick: `finishedAt` is that tick's time, and a
  time that passed while the run was live is not due afterwards.
- T38. `isSettling` is true from `start` through the startup grace and the
  confirmation and false once the run closes; true while a stranded record is
  held and false after; false with no open run.
- T39. A run seen copying goes idle for one tick, `noteStopRequested()` is
  called, the close is confirmed: `.unconfirmed`, not `.cancelled`.
- T40. A second runner over a history with a `.running` record, status idle:
  `backUpNow(B)` before any `evaluate` requests nothing; after the record is
  judged it is requested.
- T41. A stranded record seen live after a restart, then idle with no further
  `evaluate`: `backUpNow` for A and for B both request nothing. After the
  wait the record closes by S1 or S2 and that backup has exactly one record.
- T42. A dead stranded record for hourly A, a later time of A already
  passed, runner restarted: no skipped row for A while the record is held;
  once it closes `.failed("interrupted")` A starts, and no skipped row for
  that time exists.
- T43. T36's first case with ticks at 11:00:05 and 11:00:20: no skipped row
  for A at 11:00, and A is started for 11:00.
- T44. T43 with the run seen copying only and no access: it closes
  `.unconfirmed`, and on the next tick A gets one row for 11:00 with "waiting
  to retry".
- T45. A second runner over a history with a dead `.running` record for A,
  status running for B: the first `evaluate` adopts B as `.external`;
  `noteStopRequested()` and a confirmed idle close B `.cancelled`; A's record
  closes `.failed("interrupted")` after its own wait.
- T46. A short B in the same setup, live for one tick only, has a history
  row.
- T47. A dead stranded record for A, `evaluate` at T and at T plus 29 s,
  then `backUpNow(A)` at T plus 31 s with no `evaluate` between: nothing is
  requested and history holds one `.running` record. The next `evaluate`
  closes it `.failed("interrupted")`, and `backUpNow(A)` is then requested.
- T48. Hourly A, last live tick 10:59:57 in `.finishing`, first idle tick
  11:00:02, no access: one skipped row for 11:00 with "the previous backup
  was still running"; the run closes `.completed` with `finishedAt` 11:00:02
  and A is not started for 11:00. The same after a sleep: last seen in
  `.postBackupThinning` at 10:58, next tick 14:30 idle: one row, for 14:00.

Coding, parsing, strings:

- T33. `StatusSummaryBuilder.stateLine` with listed ids: a schedule outside
  the set is not named; with every schedule outside it, "No backups
  scheduled"; with nil, as today.
- T34. A history containing `.unconfirmed` round-trips; the existing "written
  before" fixtures still decode. `Phase(rawValue: "ThinningPostBackup")` is
  `.postBackupThinning` with `displayName` "Cleaning up" and `isAfterCopy`
  true; `Copying` and `ThinningPreBackup` are false.
  `TimeMachineOutputParser` reads a fixture plist (invented ids and names; add
  a row to `Fixtures/README.md`) into `[id: DestinationRecord]`, skipping an
  entry with no `DestinationID`; `TMUtilController.backupRecords` returns
  `.unreadable` for a missing file and for garbage.
  `StatusSummary.latestLine` renders "Latest backup: not confirmed …".

## 7. Standing decisions and known non-defects

A reviewer must not report these.

- No personal data from the evidence is in the repository: no user name, host,
  share, machine name or destination id. Fixtures use invented values.
- `tmutil`'s exit status is still ignored. Plain `startbackup`, never
  `--auto`.
- The agent never changes a system setting, never prompts for Full Disk
  Access, and never removes a schedule.
- Without access, a failed backup that never showed `Stopping` is recorded
  "Ended, not confirmed", retried once, and then the schedule moves on. A
  destination that fails every night without access therefore makes two
  attempts a night and never notifies. Accepted in answer 3.
- With access, a run stopped from outside Escapement so fast that `Stopping`
  fell between polls is recorded "Failed: no backup was recorded" and
  notifies.
- Without access, external backups that the agent did not see past copying
  are `.unconfirmed`, and Escapement makes one extra attempt 15 minutes later.
- With access, an external backup is never failed by R6; it can be
  `.unconfirmed`.
- The one-retry count is per destination, not per scheduled time (D13). A
  manual unconfirmed run followed by a scheduled one uses up the pair.
- A retry usually shows the trigger "Catch-up".
- A row without positive proof appears about 30 to 35 s after the backup
  ends, and the next destination starts that much later (D9).
- A run stranded by an agent restart is still "Failed: interrupted" when
  there is no entry to check. After a restart that finds a dead `.running`
  record, that row and the next start come about 30 s later than they used
  to (D11, rule S2a).
- A stranded record closed by S1 takes the snapshot date as its finish time.
  A scheduled time that falls between that date and the real end of the
  backup gets one extra backup. A snapshot from a later backup made outside
  Escapement also satisfies S1, and its date is then the reference.
- The retry after an unconfirmed run comes 15 minutes after the confirming
  tick, 30 to 35 s later than 15 minutes after the backup ended.
- With `history.json` unreadable, an open run is dropped without a result
  about 30 to 35 s after its backup ends. If the file comes back later, its
  record can close "Failed: interrupted" although the backup was good.
- A Stop from Escapement marks the run stopped even when `tmutil stopbackup`
  could not be run. Without access, a backup that then carried on and ended
  with no proof reads "Cancelled".
- A backup that stays wedged after the stall watchdog's stop is adopted as
  external and is not stopped again. This was so before the change and is
  open.
- With access, a run whose new snapshot is in the file on the first idle
  tick closes on that tick, and a scheduled time that passed since the last
  live tick gets no skipped row. It is covered by the run all the same.
- The agent polls `tmutil status` every 5 s while a run is open or held, for
  at most `startupGrace` after a start that never appears and
  `closeConfirmation` otherwise.
- A nil-destination status still counts as the open run's (D4).
- With `history.json` unreadable the agent still starts backups and tracks
  none of them, as before.
- A detached row is titled "Removed destination", not the old name, and uses
  the local-disk icon.
- "Remove Schedule" has no confirmation, as before.
- The menu's Back Up Now item stays enabled for a detached selection and does
  nothing.
- The Settings line says "come from Time Machine's own record" whenever the
  file is readable, even if one destination has no entry in it, and shows the
  agent's last published value while the agent is off.
- The cooldown clock is in memory and is lost on an agent restart, as before.
- `AgentState.waiting` is still written and still read by no UI.
- The agent may run `tmutil destinationinfo -X` once a minute from the runner
  while a schedule is due, also while paused. `AgentService` already runs it
  on every tick.
- History retention is unchanged. Trimming the first of a pair of unconfirmed
  runs can change D13's answer, and trimming a destination's last completed
  run makes its reference fall back to `effectiveFrom`, as it does today.
  Skipped rows fill the 500 rows somewhat faster than before.
- `history.json` written by this version does not decode in an older one
  (D19).
- `StatusMenuModel.scheduledDestinationIDs` is filled and never read, and
  `AppDelegate.validateMenuItem` is never invoked. Both were so before.
- The one-time Full Disk Access alert in `MainWindowController` is unchanged.

## 8. Acceptance playtest

Desktop only. Build with `scripts/build-app.sh release`, install to
`/Applications`, reset with
`launchctl bootout gui/$UID/com.granroth.Escapement.Agent` before replacing
the bundle, hold the display awake (`caffeinate -u -t N`, backgrounded), and
capture windows by window id, all per `CLAUDE.md`. Do not save any identifier
from the Mac into the repository. Read `backupRecordReadable` in `state.json`
first: it says whether the agent has access, which decides the expected text
in several lines and which of P8 and P9 needs Kurt.

- P1. Two destinations due at the same time, one of them listed but
  unreachable. The reachable one starts at its time and gets no skipped row
  longer than the other's single attempt. The unreachable one's row reads
  "Failed: backup did not start" if it was never seen running; otherwise
  "Failed: no backup was recorded" with access, or "Ended, not confirmed"
  without.
- P2. Press Back Up Now for a second destination within a few seconds of
  starting the first (toolbar, then repeat from the status menu). Only the
  first backup runs; no "Failed: interrupted" row appears.
- P3. Give one destination an hourly schedule whose next time is a few
  minutes away, and start a backup of another destination that outlasts it.
  When the time passes, a "Skipped: waiting for another destination's backup"
  row appears for that time, and only one. (T17 covers one row per hour.)
- P4. Edit a schedule's time after one of today's times has passed and press
  Apply. Nothing starts, and no "Catch-up" or "Skipped" row appears for the
  earlier time.
- P5. With the app closed, add a schedule to `configuration.json` for an
  invented destination id, due in a few minutes. The main window lists
  "Removed destination" with status "No longer in Time Machine" and no "Next:"
  text; the agent's menu "Next backup:" line names a listed destination or
  reads "No backups scheduled", never the invented id; when the time passes
  nothing starts and the Activity Log gains no row for it.
- P6. Select that row: the inspector shows the sentence from D6 and Remove
  Schedule, with no editor; the toolbar Back Up Now is disabled and ⌘B does
  nothing. Select another row: no discard prompt.
- P7. Select the detached row again and press Remove Schedule: the row
  disappears, the inspector shows its placeholder, and `configuration.json`
  no longer has the schedule.
- P8. With `backupRecordReadable` false: run a backup to completion. The row
  appears about 30 to 35 s after the backup ends and reads "Completed" if
  a phase after copying was caught, else "Ended, not confirmed"; in the second
  case the card reads "Last: Not confirmed …", no notification is posted, and
  a retry starts about 15 minutes after the first ended. Settings shows
  "Backup results are estimated. …". If the agent has access, ask Kurt to
  switch Escapement off under Privacy & Security › Full Disk Access and
  restart the agent first.
- P9. With `backupRecordReadable` true: Settings shows "Backup results come
  from Time Machine's own record."; a completed backup's row reads "Completed"
  and appears within about 15 seconds of the backup ending (up to 8 s for
  Time Machine to write the date, plus one poll); a backup stopped
  with Escapement's Stop reads "Cancelled". If the agent has no access, ask
  Kurt to add Escapement under Full Disk Access and restart the agent. If the
  value stays false with the app granted, report it and stop before shipping
  D15's text: the grant then has to name the nested agent, and the Settings
  line needs Kurt's wording.
- P10. Start a backup, then `launchctl bootout` the agent while it runs, wait
  for the backup to end, and turn background backups on again from Settings.
  With access the row reads "Completed"; without, "Failed: interrupted",
  about 30 s after the agent is back, and nothing starts before it appears.
- P11. Pause from the menu while a backup runs: the run still closes with a
  result, and nothing new starts until Resume.
- P12. Stop a running backup from the toolbar, and another from the status
  menu: each row reads "Cancelled" and no backup of that destination starts
  for 15 minutes.
- P13. Open the Activity Log on a history that predates this version: old
  "Skipped" rows show without a reason and nothing is missing.
