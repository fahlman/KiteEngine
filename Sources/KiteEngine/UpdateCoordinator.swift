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
public struct PassResult: Sendable {
    /// Why no pass ran.
    public enum Skip: Sendable {
        /// Another process owns the checks.
        case notOwner
        /// A credential block held back a check that wasn't manual.
        case credentialBlock
        /// The next check isn't due.
        case notDue
    }
    public enum Ending: Equatable, Sendable {
        /// A pass ran on the current network and reached its result, whatever each
        /// record's outcome. So did one stopped by a credential problem or an
        /// ineligible network: a retry soon on the same network can't change either,
        /// and each has its own way back: an edit or a manual check, the next due
        /// check for a locked Keychain, or the network observer's next change.
        case completed
        /// No pass ran, and the saved status is unchanged.
        case skipped(Skip)
        /// The server's saved limit held this check back until `until`. No request
        /// was sent, so reading the limit again doesn't make it a new one.
        case coolingDown(until: Date)
        /// The server limited this pass until `until`.
        case rateLimited(until: Date)
        /// A pass started but didn't finish on the network it started on: the
        /// network or the checks' owner changed, it was cancelled, or it ran out of
        /// time.
        case interrupted
    }

    public var ending: Ending
    /// The status the pass left, or the saved one if none ran.
    public var status: UpdateStatus
    /// The saved configuration this check read under the lock. The status is
    /// judged against it, and so is the next check's timing, never against a
    /// later read: a host's own copy can be older than the store's
    /// (Codex-F6 on fahlman/Kite#19).
    public var configuration: Configuration

    public init(_ ending: Ending, status: UpdateStatus, configuration: Configuration) {
        self.ending = ending; self.status = status; self.configuration = configuration
    }
    /// How a pass that ran ended.
    init(ran status: UpdateStatus, configuration: Configuration) {
        var ending = Ending.completed
        if case .stopped(let reason) = status.summary {
            switch reason.effect {
            case .limitsRequests(let until): ending = .rateLimited(until: until)
            case .interruptsPass: ending = .interrupted
            case .failsRecord, .refusesZone, .stopsPass, .blocksSettings: break
            }
        }
        self.init(ending, status: status, configuration: configuration)
    }

    /// The wait before the next scheduled check, as the coordinator would
    /// allow it for the configuration this check read.
    public func scheduledDelay(now: Date = Date()) -> TimeInterval {
        status.scheduledDelay(configuration: configuration, now: now)
    }
}

extension DDNSError {
    /// What a reason means for the pass that meets it.
    enum Effect: Equatable {
        /// It fails the record, or the address, it was met on. The pass goes on.
        case failsRecord
        /// The token is refused in the record's zone, so that zone's records fail.
        /// Once every zone has refused it, it blocks the settings.
        case refusesZone
        /// Every record would meet it, so the pass stops there. Another pass soon
        /// wouldn't help, but one at the next due date might.
        case stopsPass
        /// It stops the pass, and scheduled checks wait for an edit or a manual check.
        case blocksSettings
        /// It stops the pass, and no request may be sent until `until`.
        case limitsRequests(until: Date)
        /// It stops the pass before it could finish on the network it started on,
        /// so a network change stays pending.
        case interruptsPass
    }
    /// The one place that decides it. There's no `default`, so whoever adds a
    /// reason has to choose.
    var effect: Effect {
        switch self {
        case .invalidAddress, .invalidResponse, .http, .connection, .unexpected: .failsRecord
        case .recordMissing, .tooManyRecords, .identityChanged: .failsRecord
        case .authentication: .refusesZone
        case .missingToken, .invalidConfiguration: .blocksSettings
        case .rateLimited(let until): .limitsRequests(until: until)
        case .networkChanged, .timeout, .cancelled: .interruptsPass
        case .paused: .stopsPass
        // A locked Keychain opens again without an edit, and a check that finds it
        // locked sends nothing.
        case .keychain: .stopsPass
        case .storage, .unsupportedSchema, .busy, .helperUnavailable: .stopsPass
        }
    }
    /// The reason a request failed. Cancelling the task that sent it ends it with
    /// the transport's own error, `URLError.cancelled` from URLSession. That isn't
    /// a failed connection, so this throws `CancellationError` instead.
    static func reason(for error: any Error) throws -> Self {
        if !(error is DDNSError) { try Task.checkCancellation() }
        return DDNSError(error)
    }
}

public actor UpdateCoordinator {
    /// What a pass uses from outside the shared rules, so hosts and tests can
    /// replace each part. The host supplies the token; the engine stores none.
    public struct Dependencies: Sendable {
        /// Reads the API token for each pass and token test. If none is saved, throw
        /// `DDNSError.missingToken`: scheduled checks then wait for an edit or a
        /// manual check. If the Keychain can't be read now, throw
        /// `DDNSError.keychain` with its status: the next due check tries again.
        public var token: @Sendable () throws -> String
        /// Makes the transport for one pass or token test. In a pass, address
        /// discovery and Cloudflare share it.
        public var transport: @Sendable () -> any HTTPTransport
        public var now: @Sendable () -> Date
        /// How long a pass or a token test may run. Only tests shorten it.
        var timeLimit = Duration.seconds(120)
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
    /// The last status, if it couldn't be saved, as when the disk is full, and the
    /// one the store kept instead.
    private var unsaved: (status: UpdateStatus, stored: UpdateStatus?)?
    private let logger: Logger

    /// - Parameter logger: where pass summaries go. A host passes its own
    ///   subsystem so its log filters keep working.
    public init(store: SharedStore, network: any NetworkEligibility, role: ExecutorRole,
                dependencies: Dependencies, logger: Logger = Logger(subsystem: "KiteEngine", category: "Updates"),
                ownership: @escaping @Sendable () async -> Bool) {
        self.store = store; self.network = network; self.role = role
        self.dependencies = dependencies; self.logger = logger; self.ownership = ownership
    }
    /// Stops the running pass, if any, and returns once it has ended. A check asked
    /// for in the meantime runs its own pass after that one, so ask for none until
    /// the work that needs the pass stopped, such as a save, is done.
    public func cancel() async {
        let task = active?.task; task?.cancel(); _ = try? await task?.value
    }
    /// Runs one pass, or joins the running one. A request that joins a pass
    /// shares its result, unless the pass had already been stopped, or skipped what
    /// this request may not skip; then this request runs its own pass once the
    /// joined one has ended.
    /// A server cooldown always applies.
    /// - Parameters:
    ///   - manual: the user asked, so it runs even if the settings are blocked or
    ///     the next check isn't due yet.
    ///   - freshContext: the network changed, so it runs even if the next check
    ///     isn't due yet.
    /// - Throws: `DDNSError.busy` while a save, a token test or another process
    ///   holds the run lock, why the settings or the status couldn't be read or
    ///   saved, or `CancellationError` if the caller was cancelled before its own
    ///   pass began. What stops a pass isn't thrown: the result's status says it.
    ///   If the status can't be saved, its server limit, credential block and due date
    ///   still hold back this coordinator's checks, and each one held back throws that
    ///   problem again.
    public func check(manual: Bool = false, freshContext: Bool = false) async throws -> PassResult {
        // A caller cancelled before it got here, such as a check its scheduler
        // has replaced, starts nothing, so no pass begins after `cancel` returned.
        try Task.checkCancellation()
        let request = Request(manual: manual, freshContext: freshContext)
        if let joined = active {
            if joined.task.isCancelled {
                // That pass was stopped before this request came, so how it ends
                // doesn't answer this one.
                _ = try? await joined.task.value
            } else {
                let result = try await joined.task.value
                // A manual check runs despite a credential block, and a manual or
                // fresh one before the due date (Codex-F3 on fahlman/Kite#19).
                guard case .skipped = result.ending, !joined.request.covers(request) else { return try reported(result) }
            }
            // The joined pass has ended, though its caller may not have cleared it yet.
            if active?.task == joined.task { active = nil }
            return try await check(manual: manual, freshContext: freshContext)
        }
        let deadline = ContinuousClock.now.advanced(by: dependencies.timeLimit)
        let task = Task {
            try await store.withLock {
                try await perform(in: $0, manual: manual, freshContext: freshContext, deadline: deadline)
            }
        }
        // Running out of time cancels the pass, which saves that reason and
        // returns it like any other.
        let timer = Task { try await Task.sleep(until: deadline); task.cancel() }
        active = (request, task)
        // By the time this resumes, a request that joined this pass may have
        // started the next one, which stays.
        defer { timer.cancel(); if active?.task == task { active = nil } }
        return try reported(await task.value)
    }
    /// What `check` returns. A check that was held back ran no pass, but while the
    /// status can't be saved, the host still has to hear that.
    private func reported(_ result: PassResult) throws -> PassResult {
        switch result.ending {
        case .skipped(.credentialBlock), .skipped(.notDue), .coolingDown:
            if unsaved != nil { throw DDNSError.storage }
        case .skipped(.notOwner), .completed, .rateLimited, .interrupted: break
        }
        return result
    }
    /// Tests the token by reading every saved record, even one that's turned off,
    /// as a pass reads it. It changes no DNS, so it runs on any network and in a
    /// process that doesn't own the checks, and it doesn't show whether the token
    /// may edit the records. It works with user and account API tokens alike;
    /// Cloudflare's own verify endpoints each answer for only one kind, and the
    /// account one needs an account ID (fahlman/Kite#9).
    ///
    /// It holds the run lock, so no pass runs meanwhile, and it honors the server's
    /// limit as a pass does: a saved one holds the test back, and a new one is
    /// saved for the next check. To stop it, cancel the task that called it.
    /// - Returns: how many records it read. With none saved, it asks Cloudflare
    ///   nothing, so 0 says nothing about the token.
    /// - Throws: `DDNSError.authentication` if Cloudflare rejects the token or its
    ///   access to a record's zone, `.rateLimited` while a server limit lasts,
    ///   `.busy` while a pass runs, `CancellationError` if cancelled, or the first
    ///   other problem.
    public func testToken() async throws -> Int {
        try await store.withLock { try await readEveryRecord(in: $0) }
    }
    /// The status that says what holds a check back. One that couldn't be saved still
    /// counts, or its server limit and due date would be forgotten. This tries to
    /// save it again. If the store's has changed since, another process saved a
    /// newer one, and that counts instead.
    private func latestStatus(in locked: LockedStore) throws -> UpdateStatus {
        let stored = try store.status()
        guard let kept = unsaved, kept.stored == stored else { unsaved = nil; return stored }
        try? save(kept.status, in: locked)
        return kept.status
    }
    /// Saves how a pass or a token test ended, or keeps it here if that fails.
    private func save(_ status: UpdateStatus, in locked: LockedStore) throws {
        do { try locked.save(status); unsaved = nil }
        catch { unsaved = (status, try? store.status()); throw error }
    }
    private func readEveryRecord(in locked: LockedStore) async throws -> Int {
        let config = try store.configuration()
        var status = try latestStatus(in: locked)
        let now = dependencies.now()
        // Like a manual check, only the server's limit holds a test back.
        if case .serverLimit(let until)? = status.hold(configuration: config, manual: true, now: now) {
            throw DDNSError.rateLimited(until)
        }
        let client = CloudflareClient(token: try dependencies.token(), transport: dependencies.transport())
        let context = PassContext(deadline: .now.advanced(by: dependencies.timeLimit), validate: {})
        do {
            for record in config.records { try await client.checkRecordAccess(record, context: context) }
        } catch {
            let reason = try DDNSError.reason(for: error)
            if case .limitsRequests(let until) = reason.effect {
                status.limit(until: until, now: now)
                try save(status, in: locked)
            }
            throw reason
        }
        return config.records.count
    }
    private func perform(in locked: LockedStore, manual: Bool, freshContext: Bool,
                         deadline: ContinuousClock.Instant) async throws -> PassResult {
        let config = try store.configuration()
        var status = try latestStatus(in: locked)
        guard await ownership(), role != .helper || config.backgroundUpdatesRequested else {
            return PassResult(.skipped(.notOwner), status: status, configuration: config)
        }
        let now = dependencies.now()
        if let hold = status.hold(configuration: config, manual: manual, fresh: freshContext, now: now) {
            let ending: PassResult.Ending = switch hold {
            case .serverLimit(let until): .coolingDown(until: until)
            case .credentialBlock: .skipped(.credentialBlock)
            case .notDue: .skipped(.notDue)
            }
            return PassResult(ending, status: status, configuration: config)
        }
        // Until this pass ends, the saved status stays the last one's, plus the
        // writes this one confirms.
        var saved = status
        let records = config.records.filter(\.enabled)
        status.configurationRevision = config.revision; status.runID = UUID()
        status.lastCheck = now; status.outcomes = []; status.cooldownUntil = nil
        status.nextDue = now.addingTimeInterval(Double(config.updateIntervalSeconds)); status.blockedRevision = nil
        if records.isEmpty {
            status.summary = .gettingStarted
            try save(status, in: locked)
            return PassResult(.completed, status: status, configuration: config)
        }
        do {
            let types = Set(records.map(\.type))
            let generation = try await network.context(policy: config.networkPolicy, types: types)
            let context = PassContext(deadline: deadline) { [network, ownership] in
                guard await ownership() else { throw DDNSError.networkChanged }
                try await network.validate(generation, policy: config.networkPolicy, types: types)
            }
            let token = try dependencies.token()
            let transport = dependencies.transport()
            let client = CloudflareClient(token: token, transport: transport)
            let discovery = IPDiscovery(transport: transport)
            var addresses: [RecordType: Result<IPAddress, DDNSError>] = [:]
            for type in RecordType.allCases where types.contains(type) {
                do { addresses[type] = .success(try await discovery.address(for: type, context: context)) }
                catch {
                    let reason = try DDNSError.reason(for: error)
                    guard reason.effect == .failsRecord else { throw reason }
                    addresses[type] = .failure(reason)
                }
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
                        try? locked.save(saved)
                    }
                } catch {
                    let reason = try DDNSError.reason(for: error)
                    status.outcomes.append(RecordOutcome(id: record.id, result: .failed(reason)))
                    switch reason.effect {
                    case .failsRecord: break
                    case .refusesZone:
                        refusedZones.insert(record.zoneID)
                        if refusedZones == zones { throw reason }
                    case .stopsPass, .blocksSettings, .limitsRequests, .interruptsPass: throw reason
                    }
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
            switch reason.effect {
            case .limitsRequests(let until): status.limit(until: until, now: now)
            case .refusesZone, .blocksSettings: status.blockedRevision = config.revision
            case .failsRecord, .stopsPass, .interruptsPass: break
            }
        }
        try save(status, in: locked)
        logger.info("Completed check with \(status.outcomes.count) record outcomes.")
        return PassResult(ran: status, configuration: config)
    }
}
