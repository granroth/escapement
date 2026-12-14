import Foundation

/// The on-disk locations Escapement uses, all under Application Support so the
/// app and the agent agree without hard-coding paths in two places.
public enum EscapementPaths {

    /// `~/Library/Application Support/Escapement`, created lazily by the stores
    /// when first written.
    public static func supportDirectory(
        fileManager: FileManager = .default
    ) -> URL {
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base.appendingPathComponent("Escapement", isDirectory: true)
    }

    public static func configurationURL(fileManager: FileManager = .default) -> URL {
        supportDirectory(fileManager: fileManager).appendingPathComponent("configuration.json")
    }

    public static func historyURL(fileManager: FileManager = .default) -> URL {
        supportDirectory(fileManager: fileManager).appendingPathComponent("history.json")
    }

    /// The pending manual command from the GUI to the agent.
    public static func commandURL(fileManager: FileManager = .default) -> URL {
        supportDirectory(fileManager: fileManager).appendingPathComponent("command.json")
    }

    /// Agent-owned state published for the GUI to read.
    public static func stateURL(fileManager: FileManager = .default) -> URL {
        supportDirectory(fileManager: fileManager).appendingPathComponent("state.json")
    }
}

/// Reads and writes the agent's own state. The agent is the sole writer; the
/// GUI reads it for display and asks for changes through `AgentCommand`.
public struct StateStore: Sendable {
    private let store: JSONFileStore<AgentState>

    public init(url: URL = EscapementPaths.stateURL()) {
        store = JSONFileStore(url: url, default: AgentState())
    }

    public func load() throws -> AgentState { try store.load() }
    public func save(_ state: AgentState) throws { try store.save(state) }

    /// Read-modify-write under the store's lock. Safe because only the agent
    /// writes this file, so the in-process lock is sufficient.
    public func mutate(_ transform: @Sendable (inout AgentState) -> Void) throws {
        try store.mutate(transform)
    }
}

/// Reads and writes the user's schedules.
public struct ConfigurationStore: Sendable {
    private let store: JSONFileStore<Configuration>

    public init(url: URL = EscapementPaths.configurationURL()) {
        store = JSONFileStore(url: url, default: Configuration())
    }

    public func load() throws -> Configuration { try store.load() }
    public func save(_ configuration: Configuration) throws { try store.save(configuration) }
}

/// Reads and writes the run history, newest first, capped so the file cannot
/// grow without bound.
public struct HistoryStore: Sendable {

    /// How many runs to retain. Generous enough for a meaningful log, bounded
    /// so an always-on Mac backing up several times a day does not grow the
    /// file forever.
    public static let retentionLimit = 500

    private let store: JSONFileStore<[BackupRun]>
    private let limit: Int

    public init(url: URL = EscapementPaths.historyURL(), retentionLimit: Int = retentionLimit) {
        store = JSONFileStore(url: url, default: [])
        limit = retentionLimit
    }

    /// All retained runs, newest first.
    public func load() throws -> [BackupRun] { try store.load() }

    /// Records a new run at the front, trimming the oldest beyond the limit.
    /// The read-modify-write runs under the store's file lock so concurrent
    /// appends cannot drop each other's entries.
    public func append(_ run: BackupRun) throws {
        try store.mutate { runs in
            runs.insert(run, at: 0)
            if runs.count > limit { runs.removeLast(runs.count - limit) }
        }
    }

    /// Replaces a run with the same id — used to move a run from `.running` to
    /// its final outcome. A no-op if the id is not present. Atomic against
    /// concurrent writers, as with `append`.
    public func update(_ run: BackupRun) throws {
        try store.mutate { runs in
            guard let index = runs.firstIndex(where: { $0.id == run.id }) else { return }
            runs[index] = run
        }
    }

    /// The most recent reference run per destination, for the scheduler's
    /// last-run reference. A `.completed` run is one, and so is the second of
    /// two `.unconfirmed` runs in a row: an unconfirmed backup is retried once,
    /// then the schedule moves on. A failed, cancelled, or skipped attempt did
    /// not back anything up, so it must not suppress the next scheduled
    /// attempt.
    public func lastCompletedRuns() throws -> [String: Date] {
        Self.lastCompleted(in: try load())
    }

    /// The most recent *attempt* per destination, for fairness ordering
    /// between destinations that are both due. Every outcome counts except
    /// `.skipped` — a skipped occurrence made no attempt, so it must not cost
    /// the destination its place in the rotation.
    public func mostRecentAttempts() throws -> [String: Date] {
        Self.mostRecentAttempts(in: try load())
    }

    /// Pure form of `lastCompletedRuns()`, for callers that already hold a
    /// loaded run list and want to avoid a second read within one tick.
    static func lastCompleted(in runs: [BackupRun]) -> [String: Date] {
        var result: [String: Date] = [:]
        var unconfirmed: [String: Int] = [:]
        // Oldest first: whether an unconfirmed run counts depends on what
        // came before it.
        for run in runs.reversed().sorted(by: { $0.startedAt < $1.startedAt }) {
            switch run.outcome {
            case .running, .skipped:
                continue
            case .failed, .cancelled:
                unconfirmed[run.destinationID] = 0
                continue
            case .unconfirmed:
                let count = unconfirmed[run.destinationID, default: 0] + 1
                unconfirmed[run.destinationID] = count % 2
                if count < 2 { continue }
            case .completed:
                unconfirmed[run.destinationID] = 0
            }
            let when = run.finishedAt ?? run.startedAt
            if let existing = result[run.destinationID], existing >= when { continue }
            result[run.destinationID] = when
        }
        return result
    }

    /// Pure form of `mostRecentAttempts()`, for the same reason.
    static func mostRecentAttempts(in runs: [BackupRun]) -> [String: Date] {
        var result: [String: Date] = [:]
        for run in runs {
            if case .skipped = run.outcome { continue }
            let when = run.startedAt
            if let existing = result[run.destinationID], existing >= when { continue }
            result[run.destinationID] = when
        }
        return result
    }
}
