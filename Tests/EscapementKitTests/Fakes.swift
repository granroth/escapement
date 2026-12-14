import Foundation

@testable import EscapementKit

/// A hand-driven `TimeMachineControlling` for exercising the run loop without a
/// real backup: set what `activity()` should report, and inspect what the
/// runner asked it to do.
actor FakeTimeMachine: TimeMachineControlling {
    var currentActivity: BackupActivity = .idle
    var currentDestinations: [Destination] = []
    var currentAutomaticState: AutomaticBackupState = .manual

    /// What `backupRecords` reports. Unreadable by default, which is the
    /// no-Full-Disk-Access agent.
    var currentRecords: BackupRecordReading = .unreadable
    /// When set, `destinations()` throws it.
    var destinationsFailure: (any Error)?
    private(set) var destinationFetches = 0
    private(set) var recordReads = 0
    /// When set, `destinations()` changes the activity to this, as if a backup
    /// began while the list was being fetched.
    var activityAfterDestinations: BackupActivity?

    private(set) var startCalls: [String] = []
    private(set) var stopCalls = 0

    /// When set, `startBackup` throws this instead of recording a call —
    /// models a failure to launch the tool.
    var startFailure: (any Error)?
    /// When set, `startBackup` also flips `currentActivity` to running for the
    /// requested destination, imitating backupd spinning up promptly.
    var autoBecomeRunning = false

    func setActivity(_ activity: BackupActivity) { currentActivity = activity }
    func setDestinations(_ destinations: [Destination]) { currentDestinations = destinations }
    func setAutomaticState(_ state: AutomaticBackupState) { currentAutomaticState = state }
    func setStartFailure(_ error: (any Error)?) { startFailure = error }
    func setAutoBecomeRunning(_ value: Bool) { autoBecomeRunning = value }

    func setActivityAfterDestinations(_ activity: BackupActivity) {
        activityAfterDestinations = activity
    }
    func setRecords(_ reading: BackupRecordReading) { currentRecords = reading }
    func setDestinationsFailure(_ error: (any Error)?) { destinationsFailure = error }

    /// Adds a destination to the list, if it is not already there.
    func list(_ id: String) {
        guard !currentDestinations.contains(where: { $0.id == id }) else { return }
        currentDestinations.append(
            Destination(id: id, name: id, kind: .local, isLastUsed: false))
    }

    /// Removes a destination from the list.
    func unlist(_ id: String) { currentDestinations.removeAll { $0.id == id } }

    func destinations() async throws -> [Destination] {
        destinationFetches += 1
        if let activityAfterDestinations { currentActivity = activityAfterDestinations }
        if let destinationsFailure { throw destinationsFailure }
        return currentDestinations
    }
    func backupRecords() async -> BackupRecordReading {
        recordReads += 1
        return currentRecords
    }
    func activity() async throws -> BackupActivity { currentActivity }
    func automaticBackupState() async -> AutomaticBackupState { currentAutomaticState }

    func startBackup(destinationID: String) async throws {
        if let startFailure { throw startFailure }
        startCalls.append(destinationID)
        if autoBecomeRunning {
            currentActivity = .running(
                destinationID: destinationID, phase: .copying,
                progress: BackupProgress(fractionCompleted: 0.1))
        }
    }

    func stopBackup() async throws {
        stopCalls += 1
        currentActivity = .stopping(destinationID: nil)
    }
}

struct FakeError: Error {}

/// A hand-driven `UpdateSource` for exercising `UpdateChecker` without a real
/// network request: returns a canned release, or throws a canned error.
struct FakeUpdateSource: UpdateSource {
    var release: ReleaseInfo?
    var error: (any Error)?

    func latestRelease() async throws -> ReleaseInfo {
        if let error { throw error }
        return release!
    }
}

/// A clock the tests advance by hand, so time-dependent behaviour is
/// deterministic.
final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ start: Date) { current = start }

    var now: @Sendable () -> Date {
        { [self] in
            lock.lock()
            defer { lock.unlock() }
            return current
        }
    }

    func advance(by interval: TimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        current.addTimeInterval(interval)
    }

    func set(_ date: Date) {
        lock.lock()
        defer { lock.unlock() }
        current = date
    }
}
