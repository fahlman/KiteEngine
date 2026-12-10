import Foundation
import Testing
import KiteEngine

/// The shared rules that decide whether a pass may write DNS, run through
/// `UpdateCoordinator` with every outside part replaced.
@Suite struct UpdateCoordinatorTests {
    enum CredentialProblem: Sendable { case missing, rejected }
    enum OlderGuard: Sendable, CaseIterable { case none, cooldown, credentialBlock, dueDate }

    /// A status file from a version 1 development build still holds back a scheduled
    /// check: only its sentences are dropped (Codex-F1 on fahlman/Kite#5). With no
    /// guard in it, the check runs and replaces the file.
    @Test(arguments: OlderGuard.allCases)
    func olderStatusKeepsItsSchedulingGuards(_ held: OlderGuard) async throws {
        let pass = try PassHarness(); defer { pass.remove() }
        var older = StatusVersion1(configurationRevision: pass.configuration.revision)
        switch held {
        case .none: break
        case .cooldown: older.cooldownUntil = pass.now.addingTimeInterval(3_600)
        case .credentialBlock: older.blockedRevision = pass.configuration.revision
        case .dueDate: older.nextDue = pass.now.addingTimeInterval(120)
        }
        let encoder = PropertyListEncoder(); encoder.outputFormat = .binary
        try encoder.encode(older).write(to: pass.directory.appending(path: "Status.plist"))

        _ = try await pass.coordinator().check()
        let checked = try pass.store.status()
        if held == .none {
            #expect(await !pass.services.requests.isEmpty)
            #expect(checked.lastCheck == pass.now && checked.schemaVersion == UpdateStatus.currentSchema)
        } else {
            #expect(await pass.services.requests.isEmpty)
            #expect(checked.lastCheck == nil)
        }
    }

    @Test func cooldownStopsScheduledAndManualChecks() async throws {
        let pass = try PassHarness(); defer { pass.remove() }
        var status = UpdateStatus(); status.cooldownUntil = pass.now.addingTimeInterval(3_600)
        try pass.store.save(status)
        _ = try await pass.coordinator().check()
        _ = try await pass.coordinator().check(manual: true)
        #expect(await pass.services.requests.isEmpty)
        #expect(try pass.store.status().lastCheck == nil)
    }

    @Test func scheduledChecksWaitForTheInterval() async throws {
        let pass = try PassHarness(); defer { pass.remove() }
        _ = try await pass.coordinator().check()
        let first = await pass.services.listedNames.count
        #expect(first == 2)
        _ = try await pass.coordinator(at: pass.now.addingTimeInterval(299)).check()
        #expect(await pass.services.listedNames.count == first)
        _ = try await pass.coordinator(at: pass.now.addingTimeInterval(301)).check()
        #expect(await pass.services.listedNames.count == first + 2)
    }

    @Test(arguments: [CredentialProblem.missing, .rejected])
    func credentialProblemWaitsForAManualCheckOrAnEdit(_ problem: CredentialProblem) async throws {
        var pass = try PassHarness(); defer { pass.remove() }
        switch problem {
        case .missing: pass.token = { throw DDNSError.missingToken }
        case .rejected: await pass.services.answer(one, with: HTTPResponse(data: Data(), status: 401))
        }
        let blocked = try await pass.coordinator().check()
        let reason: DDNSError = problem == .missing ? .missingToken : .authentication
        #expect(blocked.blockedRevision == pass.configuration.revision)
        #expect(blocked.summary == .stopped(reason))
        #expect(blocked.outcomes.map(\.result) == (problem == .missing
            ? [.notCompleted(reason), .notCompleted(reason)] : [.failed(reason), .notCompleted(reason)]))

        // Scheduled checks stay blocked, even after the interval has passed.
        let later = pass.now.addingTimeInterval(3_600)
        _ = try await pass.coordinator(at: later).check()
        #expect(try pass.store.status().lastCheck == pass.now)
        // A manual check tries again.
        _ = try await pass.coordinator(at: later).check(manual: true)
        #expect(try pass.store.status().lastCheck == later)
        // So does a scheduled check once the settings change.
        let edited = later.addingTimeInterval(60)
        var configuration = pass.configuration; configuration.revision = UUID()
        try pass.store.save(configuration)
        _ = try await pass.coordinator(at: edited).check()
        #expect(try pass.store.status().lastCheck == edited)
    }

    @Test(arguments: [ExecutorRole.helper, .app])
    func onlyTheOwnerChecks(role: ExecutorRole) async throws {
        let pass = try PassHarness(); defer { pass.remove() }
        // Background updates are off, so the helper doesn't own them; the app
        // doesn't own them while the helper does.
        _ = try await pass.coordinator(role: role, owns: role == .helper).check(manual: true)
        #expect(await pass.services.requests.isEmpty)
        #expect(try pass.store.status().lastCheck == nil)
    }

    @Test func rateLimitStopsThePassAndStartsACooldown() async throws {
        let pass = try PassHarness(); defer { pass.remove() }
        await pass.services.answer(one, with: HTTPResponse(data: Data(), status: 429, retryAfter: "600"))
        let status = try await pass.coordinator().check()
        let cooldown = try #require(status.cooldownUntil)
        #expect(cooldown > pass.now.addingTimeInterval(500))
        #expect(status.outcomes.map(\.result) == [.failed(.rateLimited(cooldown)), .notCompleted(.rateLimited(cooldown))])
        #expect(await pass.services.listedNames == [one])
        #expect(await pass.services.patches == 0)
        _ = try await pass.coordinator().check(manual: true)
        #expect(await pass.services.listedNames == [one])
    }

    @Test func aFailedRecordDoesNotStopTheNext() async throws {
        let pass = try PassHarness(); defer { pass.remove() }
        await pass.services.remove(one)
        let status = try await pass.coordinator().check()
        #expect(status.outcomes.map(\.result) == [.failed(.recordMissing), .updated])
        #expect(status.summary == .needAttention(failed: 1, of: 2))
        #expect(await pass.services.patches == 1)
    }

    @Test func eachConfirmedWriteIsSavedBeforeTheNextRecord() async throws {
        let pass = try PassHarness(); defer { pass.remove() }
        let saved = Recorder<[RecordOutcome.Kind]>()
        let store = pass.store
        await pass.services.whenListing { name in
            if name == two { await saved.record(try store.status().outcomes.map(\.kind)) }
        }
        _ = try await pass.coordinator().check()
        #expect(await saved.values == [[.updated]])
    }

    @Test func networkChangeStopsThePassBeforeAnyWrite() async throws {
        let pass = try PassHarness(); defer { pass.remove() }
        let network = pass.network
        await pass.services.whenListing { _ in await network.change() }
        let status = try await pass.coordinator().check()
        #expect(status.outcomes.map(\.result) == [.failed(.networkChanged), .notCompleted(.networkChanged)])
        #expect(await pass.services.listedNames == [one])
        #expect(await pass.services.patches == 0)
        #expect(status.blockedRevision == nil && status.cooldownUntil == nil)
    }

    @Test func cancellingAPassStopsItBeforeAnyWrite() async throws {
        let pass = try PassHarness(); defer { pass.remove() }
        let (listing, started) = AsyncStream.makeStream(of: Void.self)
        await pass.services.whenListing { _ in
            started.yield()
            // Cloudflare doesn't answer until the pass is cancelled.
            try await Task.sleep(for: .seconds(600))
        }
        let coordinator = pass.coordinator()
        let check = Task { try await coordinator.check() }
        for await _ in listing { break }
        // cancel() returns once the pass has ended and saved its status. The check
        // itself may end with the cancellation error, as the app's checks do.
        await coordinator.cancel()
        _ = try? await check.value
        #expect(try pass.store.status().outcomes.map(\.result) == [.notCompleted(.cancelled), .notCompleted(.cancelled)])
        #expect(await pass.services.patches == 0)
    }

    @Test func ineligibleNetworkMakesNoRequests() async throws {
        let pass = try PassHarness(); defer { pass.remove() }
        await pass.network.pause()
        let status = try await pass.coordinator().check()
        #expect(await pass.services.requests.isEmpty)
        #expect(status.summary == .stopped(.paused(.offline)))
        #expect(status.outcomes.map(\.result) == [.notCompleted(.paused(.offline)), .notCompleted(.paused(.offline))])
        #expect(status.blockedRevision == nil)
    }
}

private let one = "one.example.com"
private let two = "two.example.com"
private func cloudflareID(_ name: String) -> String { String(repeating: name == one ? "b" : "c", count: 32) }

/// `Status.plist` as version 1 development builds wrote it (fahlman/Kite#2 at
/// `fbd16e8`): English sentences, and the scheduling fields under the names used today.
private struct StatusVersion1: Encodable {
    var schemaVersion = 1
    var configurationRevision: UUID?
    var nextDue: Date?
    var cooldownUntil: Date?
    var blockedRevision: UUID?
    var summary = "Add a token and DNS records to get started."
    var outcomes: [String] = []
}

/// A coordinator's surroundings: a temporary store holding two enabled A records,
/// a token, an eligible network, fake services and a fixed clock.
private struct PassHarness {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let store: SharedStore
    let configuration: Configuration
    let services = FakeServices(names: [one, two])
    let network = TestNetwork()
    let now = Date()
    var token: @Sendable () throws -> String = { "fixture" }

    init() throws {
        store = try SharedStore(directory: directory)
        var configuration = Configuration()
        configuration.records = [record(name: one), record(name: two)]
        try store.save(configuration)
        self.configuration = try store.configuration()
    }
    func coordinator(role: ExecutorRole = .app, owns: Bool = true, at time: Date? = nil) -> UpdateCoordinator {
        let services = services, token = token, now = time ?? now
        return UpdateCoordinator(store: store, network: network, role: role,
                                 dependencies: .init(token: token, transport: { services }, now: { now }),
                                 ownership: { owns })
    }
    func remove() { try? FileManager.default.removeItem(at: directory) }
}

/// Stands in for ipify, which reports 1.1.1.1, and Cloudflare, where each record
/// exists once with the address 8.8.8.8 until a PATCH changes it.
private actor FakeServices: HTTPTransport {
    private(set) var requests: [URLRequest] = []
    private(set) var listedNames: [String] = []
    private var contents: [String: String]
    private var answers: [String: HTTPResponse] = [:]
    private var onListing: (@Sendable (String) async throws -> Void)?

    init(names: [String]) { contents = Dictionary(uniqueKeysWithValues: names.map { ($0, "8.8.8.8") }) }
    var patches: Int { requests.filter { $0.httpMethod == "PATCH" }.count }
    func remove(_ name: String) { contents[name] = nil }
    /// Answers Cloudflare's listing for `name` with `response` instead.
    func answer(_ name: String, with response: HTTPResponse) { answers[name] = response }
    /// Runs `action` whenever Cloudflare is asked to list a record, before it answers.
    func whenListing(_ action: @escaping @Sendable (String) async throws -> Void) { onListing = action }

    func send(_ request: URLRequest, limit: Int) async throws -> HTTPResponse {
        requests.append(request)
        guard let url = request.url, url.host() == "api.cloudflare.com" else { return HTTPResponse(data: Data("1.1.1.1\n".utf8)) }
        if request.httpMethod == "PATCH" {
            let id = url.lastPathComponent
            guard let name = contents.keys.first(where: { cloudflareID($0) == id }), let body = request.httpBody,
                  let patch = try JSONSerialization.jsonObject(with: body) as? [String: String],
                  let content = patch["content"] else { return HTTPResponse(data: Data(), status: 400) }
            contents[name] = content
            return single(content: content, name: name, id: id)
        }
        let name = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "name" }?.value ?? ""
        listedNames.append(name)
        try await onListing?(name)
        if let answer = answers[name] { return answer }
        guard let content = contents[name] else { return emptyList() }
        return list(content: content, name: name, id: cloudflareID(name))
    }
}

/// Eligible until paused, and unchanged until changed.
private actor TestNetwork: NetworkEligibility {
    private let generation = UUID()
    private var paused = false
    private var changed = false
    func pause() { paused = true }
    func change() { changed = true }
    func context(policy: NetworkPolicy, types: Set<RecordType>) throws -> UUID {
        if paused { throw DDNSError.paused(.offline) }
        return generation
    }
    func validate(_ expected: UUID, policy: NetworkPolicy, types: Set<RecordType>) throws {
        if changed || expected != generation { throw DDNSError.networkChanged }
    }
}

private actor Recorder<Value: Sendable> {
    private(set) var values: [Value] = []
    func record(_ value: Value) { values.append(value) }
}
