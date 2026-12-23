import Foundation
import OSLog

/// Which process runs a coordinator. A `helper` is a background process that
/// checks only while `Configuration.backgroundUpdatesRequested` is on. Either
/// role checks only while its `ownership` closure allows it.
public enum ExecutorRole: Sendable { case app, helper }

/// Whether the network allows a pass. `NetworkObserver` answers on a running Mac;
/// tests answer with their own.
public protocol NetworkEligibility: Sendable {
    /// Checks eligibility and returns the network generation the pass starts on.
    func context(policy: NetworkPolicy, types: Set<RecordType>) async throws -> UUID
    /// Throws if the network changed since `context` or is no longer eligible.
    func validate(_ expected: UUID, policy: NetworkPolicy, types: Set<RecordType>) async throws
}

/// What one call to `UpdateCoordinator.check` did. Only a completed pass
/// settles a network change (fahlman/Kite#18).
public enum PassResult: Sendable {
    /// Why no pass ran.
    public enum Skip: Sendable {
        /// Another process owns the checks.
        case notOwner
        /// A credential block held back a check that wasn't manual.
        case credentialBlock
        /// The next check isn't due.
        case notDue
    }
    /// A pass ran on the current network and reached its result, whatever each
    /// record's outcome. So did one stopped by a credential problem or an
    /// ineligible network: a retry soon on the same network can't change either,
    /// and each has its own way back: an edit or a manual check, the next due
    /// check for a locked Keychain, or the network observer's next change.
    case completed(UpdateStatus, configuration: Configuration)
    /// No pass ran, and the saved status is unchanged.
    case skipped(UpdateStatus, because: Skip, configuration: Configuration)
    /// The server's saved limit held this check back until `until`. No request
    /// was sent, so reading the limit again doesn't make it a new one.
    case coolingDown(UpdateStatus, until: Date, configuration: Configuration)
    /// The server limited this pass until `until`.
    case rateLimited(UpdateStatus, until: Date, configuration: Configuration)
    /// A pass started but didn't finish on the network it started on: the
    /// network or the checks' owner changed, it was cancelled, or it ran out of
    /// time.
    case interrupted(UpdateStatus, configuration: Configuration)

    /// The status the pass left, or the saved one if none ran.
    public var status: UpdateStatus {
        switch self {
        case .completed(let status, _), .skipped(let status, _, _), .coolingDown(let status, _, _),
             .rateLimited(let status, _, _), .interrupted(let status, _): status
        }
    }

    /// The saved configuration this check read under the lock. The status is
    /// judged against it, and so is the next check's timing, never against a
    /// later read: a host's own copy can be older than the store's
    /// (Codex-F6 on fahlman/Kite#19).
    public var configuration: Configuration {
        switch self {
        case .completed(_, let configuration), .skipped(_, _, let configuration), .coolingDown(_, _, let configuration),
             .rateLimited(_, _, let configuration), .interrupted(_, let configuration): configuration
        }
    }

    /// The wait before the next scheduled check, as the coordinator would
    /// allow it for the configuration this check read.
    public func scheduledDelay(now: Date = Date()) -> TimeInterval {
        status.scheduledDelay(configuration: configuration, now: now)
    }

    /// How a pass that ran ended.
    init(ran status: UpdateStatus, configuration: Configuration) {
        switch status.summary {
        case .stopped(.rateLimited(let until)): self = .rateLimited(status, until: until, configuration: configuration)
        case .stopped(.networkChanged), .stopped(.cancelled), .stopped(.timeout): self = .interrupted(status, configuration: configuration)
        default: self = .completed(status, configuration: configuration)
        }
    }
}

public actor UpdateCoordinator {
    /// What a pass uses from outside the shared rules, so hosts and tests can
    /// replace each part. The host supplies the token; the engine stores none.
    public struct Dependencies: Sendable {
        /// Reads the API token at the start of each pass. If none is saved, throw
        /// `DDNSError.missingToken`: scheduled checks then wait for an edit or a
        /// manual check. If the Keychain can't be read now, throw
        /// `DDNSError.keychain` with its status: the next due check tries again.
        public var token: @Sendable () throws -> String
        /// Makes the transport for one pass; address discovery and Cloudflare share it.
        public var transport: @Sendable () -> any HTTPTransport
        public var now: @Sendable () -> Date
        /// How long a pass may run. Only tests shorten it.
        var timeLimit = PassContext.timeLimit
        public init(token: @escaping @Sendable () throws -> String,
                    transport: @escaping @Sendable () -> any HTTPTransport = { SystemHTTPTransport() },
                    now: @escaping @Sendable () -> Date = { Date() }) {
            self.token = token; self.transport = transport; self.now = now
        }
    }

    /// What a request lets a pass skip. A scheduled check skips a pass that
    /// isn't due; a fresh one runs before the due date; a manual one also runs
    /// despite a credential block. None runs during a server cooldown, or in a
    /// process that doesn't own the checks.
    private struct Request: Sendable {
        var manual: Bool, freshContext: Bool
        /// Whether a pass for this request skips nothing that `other` may not.
        func covers(_ other: Request) -> Bool {
            manual || !other.manual && (freshContext || !other.freshContext)
        }
    }

    private let store: SharedStore
    private let network: any NetworkEligibility
    private let dependencies: Dependencies
    private let role: ExecutorRole
    private let ownership: @Sendable () async -> Bool
    /// The running pass, and the request it runs for.
    private var active: (request: Request, task: Task<PassResult, any Error>)?
    private let logger: Logger

    /// - Parameter logger: where pass summaries go. A host passes its own
    ///   subsystem so its log filters keep working.
    public init(store: SharedStore, network: any NetworkEligibility, role: ExecutorRole,
                dependencies: Dependencies, logger: Logger = Logger(subsystem: "KiteEngine", category: "Updates"),
                ownership: @escaping @Sendable () async -> Bool) {
        self.store = store; self.network = network; self.role = role
        self.dependencies = dependencies; self.logger = logger; self.ownership = ownership
    }
    /// Stops the running pass, if any, and returns once it has ended.
    public func cancel() async {
        let task = active?.task; task?.cancel(); _ = try? await task?.value
    }
    /// Runs one pass, or joins the running one. A request that joins a pass
    /// shares its result, unless the pass skipped what this request may not
    /// skip; then this request runs its own pass once the joined one has ended.
    /// A server cooldown always applies.
    /// - Parameters:
    ///   - manual: the user asked, so it runs even if the settings are blocked or
    ///     the next check isn't due yet.
    ///   - freshContext: the network changed, so it runs even if the next check
    ///     isn't due yet.
    public func check(manual: Bool = false, freshContext: Bool = false) async throws -> PassResult {
        // A caller cancelled before it got here, such as a check its scheduler
        // has replaced, starts nothing, so no pass begins after `cancel` returned.
        try Task.checkCancellation()
        let request = Request(manual: manual, freshContext: freshContext)
        if let joined = active {
            let result = try await joined.task.value
            // A manual check runs despite a credential block, and a manual or
            // fresh one before the due date (Codex-F3 on fahlman/Kite#19).
            guard case .skipped = result, !joined.request.covers(request) else { return result }
            // The joined pass has ended, though its caller may not have cleared it yet.
            if active?.task == joined.task { active = nil }
            return try await check(manual: manual, freshContext: freshContext)
        }
        let deadline = ContinuousClock.now.advanced(by: dependencies.timeLimit)
        let task = Task { try await perform(manual: manual, freshContext: freshContext, deadline: deadline) }
        // Running out of time cancels the pass, which saves that reason and
        // returns it like any other.
        let timer = Task { try await Task.sleep(until: deadline); task.cancel() }
        active = (request, task)
        // By the time this resumes, a request that joined this pass may have
        // started the next one, which stays.
        defer { timer.cancel(); if active?.task == task { active = nil } }
        return try await task.value
    }
    private func perform(manual: Bool, freshContext: Bool, deadline: ContinuousClock.Instant) async throws -> PassResult {
        let lock = try store.lock()
        defer { withExtendedLifetime(lock) {} }
        let config = try store.configuration()
        var status = try store.status()
        guard await ownership(), role != .helper || config.backgroundUpdatesRequested else { return .skipped(status, because: .notOwner, configuration: config) }
        let now = dependencies.now()
        status.dropTimesFromLaterClock(now: now)
        if let until = status.cooldownUntil, until > now { return .coolingDown(status, until: until, configuration: config) }
        if status.blockedRevision == config.revision, !manual { return .skipped(status, because: .credentialBlock, configuration: config) }
        if !manual, !freshContext, status.configurationRevision == config.revision, let due = status.nextDue, due > now { return .skipped(status, because: .notDue, configuration: config) }
        // Until this pass ends, the saved status stays the last one's, plus the
        // writes this one confirms.
        var saved = status
        let records = config.records.filter(\.enabled)
        status.configurationRevision = config.revision; status.runID = UUID()
        status.lastCheck = now; status.outcomes = []; status.cooldownUntil = nil
        status.nextDue = now.addingTimeInterval(Double(config.updateIntervalSeconds)); status.blockedRevision = nil
        if records.isEmpty {
            status.summary = .gettingStarted
            try store.save(status); return .completed(status, configuration: config)
        }
        do {
            let types = Set(records.map(\.type))
            let generation = try await network.context(policy: config.networkPolicy, types: types)
            var context = PassContext { [network, ownership] in
                guard await ownership() else { throw DDNSError.networkChanged }
                try await network.validate(generation, policy: config.networkPolicy, types: types)
            }
            context.deadline = deadline
            let token = try dependencies.token()
            let transport = dependencies.transport()
            let client = CloudflareClient(token: token, transport: transport)
            let discovery = IPDiscovery(transport: transport)
            var addresses: [RecordType: Result<IPAddress, DDNSError>] = [:]
            for type in RecordType.allCases where types.contains(type) {
                do { addresses[type] = .success(try await discovery.address(for: type, context: context)) }
                catch let error as DDNSError {
                    if case .rateLimited = error { throw error }
                    addresses[type] = .failure(error)
                } catch is CancellationError { throw CancellationError() }
                catch { addresses[type] = .failure(DDNSError(error)) }
            }
            // A token can work in one zone and not in another, so a refusal ends
            // the work in its zone, and the pass only once every zone refused.
            let zones = Set(records.map(\.zoneID))
            var askedZones: Set<String> = [], refusedZones: Set<String> = []
            for record in records {
                do {
                    try await context.check()
                    guard !refusedZones.contains(record.zoneID) else { throw DDNSError.authentication }
                    guard let observation = addresses[record.type] else { throw DDNSError.invalidAddress }
                    let firstInZone = askedZones.insert(record.zoneID).inserted
                    if case .failure = observation, firstInZone, zones.count > 1 {
                        // Nothing can be written without an address, but until this
                        // zone is asked, a token that every zone refuses would look
                        // like one that only some refuse.
                        try await client.checkRecordAccess(record, context: context)
                    }
                    let outcome = try await client.update(record, address: observation.get(), dryRun: config.dryRun, context: context)
                    status.outcomes.append(outcome)
                    if outcome.kind == .updated {
                        let updated = dependencies.now()
                        status.lastUpdate = updated
                        // Preserve confirmed writes even if a subsequent record fails or the process exits.
                        // A failed save isn't this record's failure, so its result stands and the pass
                        // goes on. The save that ends the pass reports the problem if it lasts.
                        saved.confirm(outcome, at: updated)
                        try? store.save(saved)
                    }
                } catch let error as DDNSError {
                    status.outcomes.append(RecordOutcome(id: record.id, result: .failed(error)))
                    switch error {
                    case .rateLimited, .networkChanged, .paused, .timeout: throw error
                    case .authentication:
                        refusedZones.insert(record.zoneID)
                        if refusedZones == zones { throw error }
                    default: break
                    }
                } catch {
                    // Cancelling the pass ends its request with the transport's own
                    // error, `URLError.cancelled` from URLSession. That stops the
                    // pass; it isn't this record's failure.
                    try Task.checkCancellation()
                    status.outcomes.append(RecordOutcome(id: record.id, result: .failed(DDNSError(error))))
                }
            }
            let failed = status.outcomes.filter { $0.kind == .failed }.count
            if failed == 0 {
                status.lastSuccessfulCheck = dependencies.now()
                status.summary = config.dryRun ? .previewComplete : .allMatch
            } else { status.summary = .needAttention(failed: failed, of: records.count) }
        } catch {
            let ranOut = error is CancellationError && ContinuousClock.now >= deadline
            let reason = ranOut ? DDNSError.timeout : DDNSError(error)
            status.summary = .stopped(reason)
            // The host stopped this pass, so the next check may run as soon as the host
            // wants one. A pass that ran out of time waits for the interval as usual,
            // or a slow server would get one pass after another.
            if reason == .cancelled { status.nextDue = now }
            let finished = Set(status.outcomes.map(\.id))
            status.outcomes += records.filter { !finished.contains($0.id) }.map {
                RecordOutcome(id: $0.id, result: .notCompleted(reason))
            }
            if case .rateLimited(let until) = reason {
                status.cooldownUntil = until; status.nextDue = max(status.nextDue ?? until, until)
            }
            switch reason {
            // Not `.keychain`: a locked Keychain opens again without an edit, and
            // the next check that finds it locked sends nothing.
            case .authentication, .missingToken, .invalidConfiguration: status.blockedRevision = config.revision
            default: break
            }
        }
        try store.save(status)
        logger.info("Completed check with \(status.outcomes.count) record outcomes.")
        return PassResult(ran: status, configuration: config)
    }
}
