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

public actor UpdateCoordinator {
    /// What a pass uses from outside the shared rules, so hosts and tests can
    /// replace each part. The host supplies the token; the engine stores none.
    public struct Dependencies: Sendable {
        public var token: @Sendable () throws -> String
        /// Makes the transport for one pass; address discovery and Cloudflare share it.
        public var transport: @Sendable () -> any HTTPTransport
        public var now: @Sendable () -> Date
        public init(token: @escaping @Sendable () throws -> String,
                    transport: @escaping @Sendable () -> any HTTPTransport = { SystemHTTPTransport() },
                    now: @escaping @Sendable () -> Date = { Date() }) {
            self.token = token; self.transport = transport; self.now = now
        }
    }

    private let store: SharedStore
    private let network: any NetworkEligibility
    private let dependencies: Dependencies
    private let role: ExecutorRole
    private let ownership: @Sendable () async -> Bool
    private var active: Task<UpdateStatus, any Error>?
    private let logger: Logger

    /// - Parameter logger: where pass summaries go. A host passes its own
    ///   subsystem so its log filters keep working.
    public init(store: SharedStore, network: any NetworkEligibility, role: ExecutorRole,
                dependencies: Dependencies, logger: Logger = Logger(subsystem: "KiteEngine", category: "Updates"),
                ownership: @escaping @Sendable () async -> Bool) {
        self.store = store; self.network = network; self.role = role
        self.dependencies = dependencies; self.logger = logger; self.ownership = ownership
    }
    public func cancel() async {
        let task = active; task?.cancel(); _ = try? await task?.value
    }
    /// Runs a pass and returns the status it saved. While a pass is running, this
    /// waits for that one instead. A server cooldown always applies.
    /// - Parameters:
    ///   - manual: the user asked, so it runs even if the settings are blocked or
    ///     the next check isn't due yet.
    ///   - freshContext: the network changed, so it runs even if the next check
    ///     isn't due yet.
    public func check(manual: Bool = false, freshContext: Bool = false) async throws -> UpdateStatus {
        if let active { return try await active.value }
        let task = Task {
            try await withThrowingTaskGroup(of: UpdateStatus.self) { group in
                group.addTask { try await self.perform(manual: manual, freshContext: freshContext) }
                group.addTask { try await Task.sleep(for: .seconds(120)); throw DDNSError.timeout }
                defer { group.cancelAll() }
                guard let result = try await group.next() else { throw DDNSError.timeout }
                return result
            }
        }
        active = task
        defer { active = nil }
        return try await task.value
    }
    private func perform(manual: Bool, freshContext: Bool) async throws -> UpdateStatus {
        let lock = try store.lock()
        defer { withExtendedLifetime(lock) {} }
        let config = try store.configuration()
        var status = try store.status()
        guard await ownership(), role != .helper || config.backgroundUpdatesRequested else { return status }
        let now = dependencies.now()
        if let until = status.cooldownUntil, until > now { return status }
        if status.blockedRevision == config.revision, !manual { return status }
        if !manual, !freshContext, status.configurationRevision == config.revision, let due = status.nextDue, due > now { return status }
        let records = config.records.filter(\.enabled)
        status.configurationRevision = config.revision; status.runID = UUID()
        status.lastCheck = now; status.outcomes = []; status.cooldownUntil = nil
        status.nextDue = now.addingTimeInterval(Double(config.updateIntervalSeconds)); status.blockedRevision = nil
        if records.isEmpty {
            status.summary = .gettingStarted
            try store.save(status); return status
        }
        do {
            let types = Set(records.map(\.type))
            let generation = try await network.context(policy: config.networkPolicy, types: types)
            let context = PassContext { [network, ownership] in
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
                catch let error as DDNSError {
                    if case .rateLimited = error { throw error }
                    addresses[type] = .failure(error)
                } catch is CancellationError { throw CancellationError() }
                catch { addresses[type] = .failure(DDNSError(error)) }
            }
            for record in records {
                do {
                    try await context.check()
                    guard let observation = addresses[record.type] else { throw DDNSError.invalidAddress }
                    let outcome = try await client.update(record, address: observation.get(), dryRun: config.dryRun, context: context)
                    status.outcomes.append(outcome)
                    if outcome.kind == .updated { status.lastUpdate = dependencies.now() }
                    // Preserve confirmed writes even if a subsequent record fails or the process exits.
                    try store.save(status)
                } catch let error as DDNSError {
                    status.outcomes.append(RecordOutcome(id: record.id, result: .failed(error)))
                    switch error {
                    case .rateLimited, .authentication, .networkChanged, .timeout: throw error
                    default: break
                    }
                } catch is CancellationError { throw CancellationError() }
                catch { status.outcomes.append(RecordOutcome(id: record.id, result: .failed(DDNSError(error)))) }
            }
            let failed = status.outcomes.filter { $0.kind == .failed }.count
            if failed == 0 {
                status.lastSuccessfulCheck = dependencies.now()
                status.summary = config.dryRun ? .previewComplete : .allMatch
            } else { status.summary = .needAttention(failed: failed, of: records.count) }
        } catch {
            let reason = DDNSError(error)
            status.summary = .stopped(reason)
            let finished = Set(status.outcomes.map(\.id))
            status.outcomes += records.filter { !finished.contains($0.id) }.map {
                RecordOutcome(id: $0.id, result: .notCompleted(reason))
            }
            if case .rateLimited(let until) = reason {
                status.cooldownUntil = until; status.nextDue = max(status.nextDue ?? until, until)
            }
            switch reason {
            case .authentication, .missingToken, .invalidConfiguration, .keychain: status.blockedRevision = config.revision
            default: break
            }
        }
        try store.save(status)
        logger.info("Completed check with \(status.outcomes.count) record outcomes.")
        return status
    }
}
