# Escapement — Architecture

Escapement schedules Time Machine backups on a user-defined cadence instead of
Apple's fixed hourly/daily/weekly options. It does not create, configure, or
destroy Time Machine destinations; those are set up normally in System
Settings. Escapement only decides *when* each existing destination runs.

The name comes from horology: the escapement is the component that converts
stored energy into regular, measured ticks.

## Platform findings

These were established empirically against macOS 26.5.1 and drive the design.
They are recorded here because several contradict what the documentation
implies.

### Apple sanctions this use case

`man tmutil`, under `startbackup --auto`:

> The `--auto` option provides a supported mechanism with which to trigger
> "automatic-like" backups [...] it provides custom schedulers the ability to
> achieve some (but not all) behavior normally exhibited when operating in
> automatic mode.

### Backup frequency is a system-wide setting, not per-destination

`/Library/Preferences/com.apple.TimeMachine.plist` carries `AutoBackup` (bool)
and `AutoBackupInterval` (seconds) at the *top level*. Individual entries in
the `Destinations` array contain no automatic-backup or interval key of any
kind.

macOS therefore cannot place one destination on "Manually" and another on
"Every hour". "Manually" is all-or-nothing.

Consequence: Escapement treats manual mode as a global precondition. When
`AutoBackup` is on, the destination list is shown but scheduling is disabled,
behind an explanation and a button that opens Time Machine in System Settings.
Escapement never changes the setting itself — `tmutil enable`/`disable`
require root and Full Disk Access, and the backup frequency is the user's
system-wide decision to make.

### No elevated privileges are required to trigger a backup

`tmutil startbackup --destination <id>` run as an ordinary user starts a
backup. `stopbackup` likewise. Neither appears in the man page's list of verbs
requiring root and Full Disk Access, and both were confirmed to work
unprivileged.

Escapement needs no privileged helper, no `SMAppService.daemon`, no XPC
service, and no admin authorization prompt.

### `--auto` is throttled and unsuitable for custom schedules

Invoking `startbackup --auto` when the previous backup was recent produces, in
the unified log:

    backupd: Backup failed: BACKUP_DELAYED_NOT_ENOUGH_ELAPSED_TIME (107)

`--auto` submits to backupd's own elapsed-time policy, which is governed by
`AutoBackupInterval`. A user asking for a four-hour cadence on a system whose
interval is 86400 would simply get nothing.

Escapement therefore issues plain `startbackup --destination <id>`, which is
not throttled. The trade-off is that a plain start does not inherit every
automatic-mode behavior; that is the accepted cost of honouring the user's
stated schedule.

### `tmutil`'s exit code carries no information

In the throttled case above, `tmutil` exited **0** while backupd refused the
work. The command is fire-and-forget: it dispatches a request and returns.

Escapement must never treat exit 0 as "the backup succeeded". Outcome is
determined by observing `tmutil status` and, when the agent has Full Disk
Access, by Time Machine's own record of snapshots (spec 020).

### Reaching `Copying` does not mean the backup finished

Three overnight backups in one user's history reached `Copying`, one to 81%,
then returned to `Running = 0` and left no snapshot. A status that goes idle
is not evidence of completion. The phases that follow copying are `Finishing`
and `ThinningPostBackup`; in one logged backup the snapshot was complete 70
seconds before the session ended.

### What a backup looks like from outside, measured

Fourteen backups to one network destination on macOS 27.2.1 were sampled once
a second, `tmutil status` and Time Machine's preferences file together. No
local-disk destination was measured, and no backup copied for less than 144
seconds, so nothing below is established for a short local backup.

Every backup reported the same phases in the same order:

    FindingBackupVol -> MountingDiskImage -> HealthCheckFsck ->
    PreparingSourceVolumes -> FindingChanges -> Copying -> Finishing ->
    ThinningPostBackup -> (Running = 0)

`Finishing` and `ThinningPostBackup` each appeared once, and only after
`Copying`. `ThinningPreBackup`, `Thinning` and `DeletingOldBackups` never
appeared.

The two phases after copying lasted 7 to 50 seconds together: `Finishing` 2 to
9 seconds, `ThinningPostBackup` 4 to 46. A poll every 5 seconds saw at least
one of them in all 14 backups, whichever of the five possible offsets it ran
on. `Finishing` alone was not always caught. The shortest window is only 2
seconds longer than the poll, so a late tick can miss it, and the agent treats
a run it did not see past copying as unconfirmed, not as failed.

The new `SnapshotDates` value is stamped as copying ends, 7 to 51 seconds
before the status goes idle. It reaches the file later than that: between 3
seconds before the first idle sample and 8 seconds after it, and after idle in
12 of the 14. A reader that checks the file on the first idle sample therefore
usually finds the old date. Every new date was later than the time the backup
was requested, by 161 to 1189 seconds.

No sample of 4339 taken while a backup ran had `Running = 1` without a
`DestinationID`.

### `tmutil status` is the status source

While running it reports the fields the UI needs:

    BackupPhase = MountingDiskImage
    DestinationID = 11111111-...
    DestinationMountPoint = /Volumes/Backups of example
    Percent = -1
    Running = 1

`Percent` is `-1` until a copying phase begins; the UI must render that as
indeterminate rather than 0%.

### Cancellation is not instant

After `stopbackup`, a network destination sat in `BackupPhase = Stopping` for
roughly 30 seconds before returning to `Running = 0`. `Stopping` is a real
state the UI models and displays; it is not an instant transition.

### Avoiding Full Disk Access

Reading `com.apple.TimeMachine.plist` directly requires Full Disk Access.
`tmutil destinationinfo -X` returns the destination list without it.

Escapement prefers the `tmutil` surface so that it works on a clean install
with no privacy prompts, and records its own run history rather than mining
Apple's plist for it. Full Disk Access remains an optional enhancement, never
a requirement.

With access, the agent reads one thing from the plist: each entry of
`Destinations` carries `DestinationID`, `SnapshotDates` (ascending dates) and
`RESULT` (an integer, 0 on a healthy destination). A snapshot dated after a
run started is proof the run completed. Because the date can reach the file
up to 8 seconds after the status goes idle, the agent keeps reading for 30
seconds before it concludes there is no snapshot. A launchd job without access
is refused the file with "permission denied", and the agent then judges a run
by whether it saw a phase after copying (spec 020).

## Process shape

Three pieces, so that schedules still fire when the GUI is closed.

**EscapementKit** — a pure-logic library: the recurrence model, the next-fire
engine, configuration and history stores, and a protocol-fronted Time Machine
adapter. No AppKit, no I/O in the core paths. This is where the tests live.

**EscapementAgent** — a small, UI-less LaunchAgent registered through
`SMAppService.agent`, so it appears in Login Items & Extensions where a Mac
user expects to find and disable it. It owns the timer, fires backups, watches
for wake, and appends to the run history. It is the only writer of history.

**Escapement.app** — the AppKit front end. Main window is the status
viewport: each destination, its state, last run, next run. Settings holds
per-destination schedule editing. The app is a reader of state and a writer of
configuration; it never fires a backup on a timer itself.

Coordination is through files in `~/Library/Application Support/Escapement/`
rather than XPC: the app writes `configuration.json`, the agent watches it
with a `DispatchSource` file-system source; the agent writes `state.json` and
`history.json`, the app watches those. This keeps both processes trivially
testable and removes an entire class of connection-lifecycle bugs.

## Checking for updates

The one deliberate exception to Escapement otherwise never touching the
network: the agent can check GitHub's release API for a newer version, on a
user-configured interval (`Configuration.updateCheckInterval`, defaulting to
`.onStartup`). See spec 014.

It runs from the agent rather than the app because the agent is the thing
actually running when it matters — the app is a viewer, opened on demand,
and the whole reason this exists is to reach a user who never opens it.
Escapement is expected to be near feature-complete shortly after 1.0, so
future releases will be rare and mostly critical (a `tmutil` behaviour
change, a security fix); "the user checks GitHub themselves" is a poor way
to deliver exactly the releases that matter most.

The network call is isolated behind an `UpdateSource` protocol in
`EscapementKit`, the same way `TMUtilController` fronts `tmutil` — the
comparison logic is pure and tested against a fake source, and the one real
`URLSession` request lives in `EscapementAgent`, verified by tracing and by
driving the real agent rather than by unit test. A match only ever produces
a version string and a link to the release page; nothing is downloaded or
executed. Denial of notification permission doesn't disable the feature —
unlike the failure notification, Settings' status line reports the result
either way, so there's no failure mode where the user learns nothing.

## Missed schedules

A run that comes due while the Mac is asleep or shut down fires shortly after
the agent next runs or the machine wakes, with a short debounce so that waking
to five overdue destinations does not start five simultaneous backups.

A scheduled time that passes while its destination is blocked, with the Mac
awake, is recorded in the Activity Log as skipped, with the reason. A time
that passes during sleep is not recorded; only the newest one is, and only if
the destination is still blocked after waking (spec 020).

The backup daemon holds its own sleep assertion while it works, and backups
started by the agent during a dark wake run to completion. Escapement takes no
power assertion of its own.

Escapement does not schedule wake-from-sleep power events. Doing so requires
root, and the resulting privileged helper is a poor trade for a utility this
small.
