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

    public func scheduledDelay(configuration: Configuration, now: Date = Date()) -> TimeInterval {
        let interval = Double(configuration.updateIntervalSeconds)
        // A credential/configuration failure waits for an edit or manual check.
        // Its old due date must not turn the scheduler into a tight polling loop.
        let due = blockedRevision == configuration.revision
            ? now.addingTimeInterval(interval)
            : nextDue ?? now.addingTimeInterval(interval)
        return max(1, max(due, cooldownUntil ?? .distantPast).timeIntervalSince(now))
    }
}
