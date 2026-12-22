import Foundation

public struct RecordOutcome: Codable, Identifiable, Sendable, Equatable {
    public enum Result: Codable, Sendable, Equatable {
        case unchanged, preview, updated
        /// The write's reply was lost, and reading the record back showed the change.
        case confirmedAfterReconnecting
        case failed(DDNSError)
        /// The pass stopped before it reached this record.
        case notCompleted(DDNSError)
    }
    public enum Kind: Sendable { case unchanged, updated, preview, failed }
    public var id: UUID
    public var result: Result
    /// The Mac's address, which the record now has, or would get in a dry run.
    /// It's nil if the record failed.
    public var address: String?
    public init(id: UUID, result: Result, address: String? = nil) {
        self.id = id; self.result = result; self.address = address
    }
    public var kind: Kind {
        switch result {
        case .unchanged: .unchanged
        case .preview: .preview
        case .updated, .confirmedAfterReconnecting: .updated
        case .failed, .notCompleted: .failed
        }
    }
}

public struct UpdateStatus: Codable, Equatable, Sendable {
    public enum Summary: Codable, Sendable, Equatable {
        case gettingStarted, previewComplete, allMatch
        case needAttention(failed: Int, of: Int)
        case stopped(DDNSError)
    }
    /// Version 1, from development builds before fahlman/Kite#2's fixes, saved
    /// English sentences; version 2 saves typed reasons.
    public static let currentSchema = 2
    public var schemaVersion = UpdateStatus.currentSchema
    /// The settings the pass checked. After a save, they aren't the saved ones
    /// until the next pass ends.
    public var configurationRevision: UUID?
    /// Names the pass this status describes. It changes only when a pass ends.
    public var runID: UUID?
    /// When the last pass started, however it ended.
    public var lastCheck: Date?
    /// When a pass last checked records and none failed.
    public var lastSuccessfulCheck: Date?
    /// When the engine last changed a record.
    public var lastUpdate: Date?
    /// When the next check is due. This, `cooldownUntil` and `blockedRevision` each
    /// count only sometimes, so ask `hold` or `scheduledDelay` what holds a check
    /// back rather than reading them.
    public var nextDue: Date?
    /// When the server's limit ends. It counts only sometimes; see `nextDue`.
    public var cooldownUntil: Date?
    /// The settings that a credential problem blocks. It counts only sometimes; see
    /// `nextDue`.
    public var blockedRevision: UUID?
    public var summary = Summary.gettingStarted
    public var outcomes: [RecordOutcome] = []
    public init() {}

    /// What holds a check back.
    public enum Hold: Equatable, Sendable {
        /// The server's limit. It holds every check back, and a token test.
        case serverLimit(until: Date)
        /// Cloudflare refused these settings' token, or it's missing, or they
        /// can't be used. Waiting won't change that, but an edit or a manual check may.
        case credentialBlock
        /// These settings were checked, and their next check isn't due.
        case notDue(until: Date)
    }
    /// What holds back a check of `configuration` at `now`, or nil if it may run.
    /// This is the one place that decides it: the coordinator asks it before each
    /// pass, and `scheduledDelay` how long to wait.
    /// - Parameters:
    ///   - manual: the user asked for the check, so only the server's limit holds it.
    ///   - fresh: the network changed, so the check needn't be due.
    public func hold(configuration: Configuration, manual: Bool = false, fresh: Bool = false, now: Date = Date()) -> Hold? {
        // If the Mac's clock has been set back since the last check, the later
        // clock saved these times. They'd hold checks back until the clock reached
        // them again, however long that is, so they don't count.
        let timesCount = lastCheck.map { $0 <= now } ?? true
        if timesCount, let cooldownUntil, cooldownUntil > now { return .serverLimit(until: cooldownUntil) }
        if manual { return nil }
        if blockedRevision == configuration.revision { return .credentialBlock }
        // A due date counts only for the settings it was set for. Others are due
        // now (Codex-F6 on fahlman/Kite#19).
        if !fresh, timesCount, configurationRevision == configuration.revision, let nextDue, nextDue > now {
            return .notDue(until: nextDue)
        }
        return nil
    }
    /// The wait before the next scheduled check of `configuration`: until nothing
    /// holds it back. Nothing ends a credential block by itself, so then it's an
    /// ordinary interval, which keeps the scheduler from polling.
    public func scheduledDelay(configuration: Configuration, now: Date = Date()) -> TimeInterval {
        var time = now
        while let held = hold(configuration: configuration, now: time) {
            switch held {
            case .serverLimit(let until), .notDue(let until): time = until
            case .credentialBlock: return max(Double(configuration.updateIntervalSeconds), time.timeIntervalSince(now))
            }
        }
        return max(1, time.timeIntervalSince(now))
    }
    /// Keeps the limit the server set at `now`. No check is due before it ends.
    mutating func limit(until: Date, now: Date) {
        // If a later clock dated the last check, no saved time counts, and this
        // limit has to.
        if let lastCheck, lastCheck > now { self.lastCheck = nil; nextDue = nil }
        cooldownUntil = until; nextDue = max(nextDue ?? until, until)
    }

    /// Adds a write that a pass still running has confirmed. The rest goes on
    /// describing the last pass that ended, so nobody takes the running one for
    /// finished, and if it never ends, the next check is still due.
    mutating func confirm(_ outcome: RecordOutcome, at date: Date) {
        if let index = outcomes.firstIndex(where: { $0.id == outcome.id }) { outcomes[index] = outcome }
        else { outcomes.append(outcome) }
        lastUpdate = date
    }
}
