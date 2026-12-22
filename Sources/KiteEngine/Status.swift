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

public struct UpdateStatus: Codable, Sendable {
    public enum Summary: Codable, Sendable, Equatable {
        case gettingStarted, previewComplete, allMatch
        case needAttention(failed: Int, of: Int)
        case stopped(DDNSError)
    }
    /// Version 1, from development builds before fahlman/Kite#2's fixes, saved
    /// English sentences; version 2 saves typed reasons.
    public static let currentSchema = 2
    public var schemaVersion = UpdateStatus.currentSchema
    public var configurationRevision: UUID?
    /// Names the pass this status describes. It changes only when a pass ends.
    public var runID: UUID?
    public var lastCheck: Date?
    public var lastSuccessfulCheck: Date?
    public var lastUpdate: Date?
    public var nextDue: Date?
    public var cooldownUntil: Date?
    public var blockedRevision: UUID?
    public var summary = Summary.gettingStarted
    public var outcomes: [RecordOutcome] = []
    public init() {}

    /// Drops the saved due date and server limit if the Mac's clock has been set
    /// back since the last check. They were saved by the later clock, so they'd
    /// hold checks back until the clock reached them again, however long that is.
    mutating func dropTimesFromLaterClock(now: Date) {
        guard let lastCheck, lastCheck > now else { return }
        nextDue = nil; cooldownUntil = nil
    }

    /// When the server's saved limit ends, if it still holds requests back.
    func serverLimit(now: Date) -> Date? {
        guard let cooldownUntil, cooldownUntil > now else { return nil }
        return cooldownUntil
    }
    /// Keeps the limit the server set at `now`. No check is due before it ends.
    mutating func limit(until: Date, now: Date) {
        // If a later clock dated the last check, no saved time counts, and this
        // limit has to.
        if let lastCheck, lastCheck > now { self.lastCheck = nil; nextDue = nil }
        cooldownUntil = until; nextDue = max(nextDue ?? until, until)
    }

    /// The wait before the next scheduled check of `configuration`, as the
    /// coordinator would allow it: after any server limit, and for a status
    /// checked against these settings, after its due date.
    public func scheduledDelay(configuration: Configuration, now: Date = Date()) -> TimeInterval {
        let interval = Double(configuration.updateIntervalSeconds)
        let due: Date
        if blockedRevision == configuration.revision {
            // A credential/configuration failure waits for an edit or manual check.
            // Its old due date must not turn the scheduler into a tight polling loop.
            due = now.addingTimeInterval(interval)
        } else if configurationRevision == configuration.revision {
            due = nextDue ?? now.addingTimeInterval(interval)
        } else {
            // This status was checked against other settings, or none, so its due
            // date isn't theirs. The coordinator skips a check as not due only for
            // the settings it was checked against, so these are due now (Codex-F6
            // on fahlman/Kite#19).
            due = now
        }
        return max(1, max(due, cooldownUntil ?? .distantPast).timeIntervalSince(now))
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
