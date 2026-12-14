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
        #expect(try await pass.coordinator().check().kind == .coolingDown)
        #expect(try await pass.coordinator().check(manual: true).kind == .coolingDown)
        #expect(await pass.services.requests.isEmpty)
        #expect(try pass.store.status().lastCheck == nil)
    }

    @Test func scheduledChecksWaitForTheInterval() async throws {
        let pass = try PassHarness(); defer { pass.remove() }
        _ = try await pass.coordinator().check()
        let first = await pass.services.listedNames.count
        #expect(first == 2)
        #expect(try await pass.coordinator(at: pass.now.addingTimeInterval(299)).check().kind == .skipped)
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
        let result = try await pass.coordinator().check()
        // A retry soon can't fix the credentials, so the pass counts as completed.
        #expect(result.kind == .completed)
        let blocked = result.status
        let reason: DDNSError = problem == .missing ? .missingToken : .authentication
        #expect(blocked.blockedRevision == pass.configuration.revision)
        #expect(blocked.summary == .stopped(reason))
        #expect(blocked.outcomes.map(\.result) == (problem == .missing
            ? [.notCompleted(reason), .notCompleted(reason)] : [.failed(reason), .notCompleted(reason)]))

        // Scheduled checks stay blocked, even after the interval has passed.
        let later = pass.now.addingTimeInterval(3_600)
        #expect(try await pass.coordinator(at: later).check().kind == .skipped)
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
        #expect(try await pass.coordinator(role: role, owns: role == .helper).check(manual: true).kind == .skipped)
        #expect(await pass.services.requests.isEmpty)
        #expect(try pass.store.status().lastCheck == nil)
    }

    @Test func rateLimitStopsThePassAndStartsACooldown() async throws {
        let pass = try PassHarness(); defer { pass.remove() }
        await pass.services.answer(one, with: HTTPResponse(data: Data(), status: 429, retryAfter: "600"))
        let result = try await pass.coordinator().check()
        #expect(result.kind == .rateLimited)
        let status = result.status
        let cooldown = try #require(status.cooldownUntil)
        #expect(cooldown > pass.now.addingTimeInterval(500))
        #expect(status.outcomes.map(\.result) == [.failed(.rateLimited(cooldown)), .notCompleted(.rateLimited(cooldown))])
        #expect(await pass.services.listedNames == [one])
        #expect(await pass.services.patches == 0)
        #expect(try await pass.coordinator().check(manual: true).kind == .coolingDown)
        #expect(await pass.services.listedNames == [one])
    }

    @Test func aFailedRecordDoesNotStopTheNext() async throws {
        let pass = try PassHarness(); defer { pass.remove() }
        await pass.services.remove(one)
        let result = try await pass.coordinator().check()
        #expect(result.kind == .completed)
        let status = result.status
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
        let result = try await pass.coordinator().check()
        #expect(result.kind == .interrupted)
        let status = result.status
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
        let result = try await pass.coordinator().check()
        // A retry soon can't make the network eligible; the observer reports when it changes.
        #expect(result.kind == .completed)
        let status = result.status
        #expect(await pass.services.requests.isEmpty)
        #expect(status.summary == .stopped(.paused(.offline)))
        #expect(status.outcomes.map(\.result) == [.notCompleted(.paused(.offline)), .notCompleted(.paused(.offline))])
        #expect(status.blockedRevision == nil)
    }

    /// Codex-F2 on fahlman/Kite#19: a check from a task that was cancelled
    /// before it got here, such as one its scheduler replaced, starts no pass,
    /// so none begins after `cancel` has returned.
    @Test func cancelledCallerStartsNoPass() async throws {
        let pass = try PassHarness(); defer { pass.remove() }
        let coordinator = pass.coordinator()
        let check = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await coordinator.check(manual: true)
        }
        await #expect(throws: CancellationError.self) { try await check.value }
        #expect(await pass.services.requests.isEmpty)
        #expect(try pass.store.status().lastCheck == nil)
    }

    enum OwnershipLoss: CaseIterable, Sendable { case underTheLock, duringThePass }

    /// Codex-F1 on fahlman/Kite#19: the checks move to the other process after
    /// this one chose to check, before its pass starts or while it runs. Neither
    /// settles a network change, so when the checks come back, with the settings
    /// unchanged and the next check not yet due, the first check is fresh and
    /// discovers the address.
    @MainActor @Test(arguments: OwnershipLoss.allCases)
    func checksThatComeBackAreFresh(_ loss: OwnershipLoss) async throws {
        let pass = try PassHarness(); defer { pass.remove() }
        let owner = Ownership()
        let coordinator = pass.coordinator(ownership: { await owner.answer() })
        // A completed pass makes the next check due in five minutes.
        _ = try await coordinator.check()
        let discoveries = await pass.services.discoveries
        let timers = SchedulerHarness()
        let scheduler = timers.makeScheduler(
            check: { manual, fresh in .checked(try await coordinator.check(manual: manual, freshContext: fresh)) },
            cancelPass: { await coordinator.cancel() })
        defer { timers.close(scheduler) }

        await owner.lose(loss)
        await scheduler.networkChanged()
        #expect(await timers.next() == .cancellingPass)
        #expect(await timers.next() == .waiting(1))
        timers.fire()
        #expect(await timers.next() == .checking(manual: false, fresh: true))
        // No pass ran, so the next check waits as long as the host says; or the
        // pass stopped when the checks moved, so it retries soon.
        let wait = loss == .underTheLock ? SchedulerHarness.ordinaryDelay : CheckScheduler.pendingRetry
        #expect(await timers.next() == .waiting(wait))
        #expect(scheduler.changePending)
        #expect(await pass.services.discoveries == discoveries)

        await owner.restore()
        timers.fire()
        #expect(await timers.next() == .checking(manual: false, fresh: true))
        #expect(await timers.next() == .waiting(SchedulerHarness.ordinaryDelay))
        #expect(!scheduler.changePending)
        #expect(await pass.services.discoveries == discoveries + 1)
    }

    enum Hold: CaseIterable, Sendable { case credentialBlock, cooldown }

    /// Codex-F3 on fahlman/Kite#19: a manual check that comes while a scheduled
    /// pass waits to learn whether it owns the checks joins that pass. When the
    /// pass skips what a manual check may not skip, a credential block, the
    /// manual check still runs, once. A server cooldown holds both.
    @Test(arguments: Hold.allCases)
    func manualCheckThatJoinsASkippedPassStillRuns(_ hold: Hold) async throws {
        let pass = try PassHarness(); defer { pass.remove() }
        var held = UpdateStatus()
        switch hold {
        case .credentialBlock: held.blockedRevision = pass.configuration.revision
        case .cooldown: held.cooldownUntil = pass.now.addingTimeInterval(3_600)
        }
        try pass.store.save(held)
        let gate = OwnershipGate()
        let coordinator = pass.coordinator(ownership: { await gate.answer() })
        let scheduled = Task { try await coordinator.check() }
        // The scheduled pass holds the lock and waits for its answer.
        await gate.asked()
        let manual = await startCheck(on: coordinator, manual: true)
        await gate.open()
        let first = try await scheduled.value.kind, second = try await manual.value.kind
        switch hold {
        case .credentialBlock:
            #expect(first == .skipped && second == .completed)
            // One manual attempt: one discovery, and each record listed once.
            #expect(await pass.services.discoveries == 1)
            #expect(await pass.services.listedNames == [one, two])
        case .cooldown:
            #expect(first == .coolingDown && second == .coolingDown)
            #expect(await pass.services.requests.isEmpty)
        }
    }

    /// Codex-F4 on fahlman/Kite#19: while the server's saved limit holds, the
    /// network changes every ten seconds. The first change's fresh check reads
    /// the limit and sends nothing, and the later changes wait for it to end
    /// without a check. The retry comes when the limit ends, long before the
    /// next check is due: no discovery until then, and one then.
    @MainActor @Test func savedLimitIsRetriedWhenItEnds() async throws {
        let pass = try PassHarness(); defer { pass.remove() }
        let timers = SchedulerHarness()
        // Each check's coordinator reads the harness's clock.
        let scheduler = timers.makeScheduler(
            check: { manual, fresh in
                .checked(try await pass.coordinator(at: timers.now).check(manual: manual, freshContext: fresh))
            },
            cancelPass: {})
        defer { timers.close(scheduler) }
        // A completed pass makes the next check due in five minutes. Then the
        // server limits checks for one.
        _ = try await pass.coordinator(at: timers.now).check()
        var limited = try pass.store.status()
        let end = timers.now.addingTimeInterval(60)
        limited.cooldownUntil = end
        try pass.store.save(limited)
        let discoveries = await pass.services.discoveries

        await scheduler.networkChanged()
        #expect(await timers.next() == .cancellingPass)
        #expect(await timers.next() == .waiting(1))
        timers.fire()
        #expect(await timers.next() == .checking(manual: false, fresh: true))
        #expect(await timers.next() == .waiting(end.timeIntervalSince(timers.now)))
        for _ in 1...5 {
            timers.advance(by: 10)
            await scheduler.networkChanged()
            #expect(await timers.next() == .cancellingPass)
            #expect(await timers.next() == .waiting(end.timeIntervalSince(timers.now)))
        }
        #expect(await pass.services.discoveries == discoveries)
        timers.fire()
        #expect(timers.now == end)
        #expect(await timers.next() == .checking(manual: false, fresh: true))
        #expect(await timers.next() == .waiting(SchedulerHarness.ordinaryDelay))
        #expect(!scheduler.changePending)
        #expect(await pass.services.discoveries == discoveries + 1)
    }

    /// Codex-F4 on fahlman/Kite#19: after two server limits in a row, Kite's
    /// retry comes 30 seconds after the second, later than the server asks.
    /// Here the server asks for no wait at all, so its saved limit has always
    /// ended and can't hold a check back. A path change after 21 seconds and a
    /// failed save's restart after 25 start no pass, the one retry comes at 30
    /// seconds, and a third limit still doubles the wait.
    @MainActor @Test func repeatedLimitsHoldPathChangesAndSaves() async throws {
        let pass = try PassHarness(); defer { pass.remove() }
        // The transport dates a limit's end by the real clock, so the harness's
        // clock runs an hour ahead of it: each saved limit has ended at once.
        let timers = SchedulerHarness(startingAt: Date().addingTimeInterval(3600))
        let scheduler = timers.makeScheduler(
            check: { manual, fresh in
                .checked(try await pass.coordinator(at: timers.now).check(manual: manual, freshContext: fresh))
            },
            cancelPass: {})
        defer { timers.close(scheduler) }
        // A completed pass makes the next check due in five minutes. Then the
        // server limits every pass, with no wait.
        _ = try await pass.coordinator(at: timers.now).check()
        await pass.services.answer(one, with: HTTPResponse(data: Data(), status: 429, retryAfter: "0"))
        let discoveries = await pass.services.discoveries

        await scheduler.networkChanged()
        #expect(await timers.next() == .cancellingPass)
        #expect(await timers.next() == .waiting(1))
        timers.fire()
        #expect(await timers.next() == .checking(manual: false, fresh: true))
        // The first limit's retry comes as soon as the host allows.
        #expect(await timers.next() == .waiting(1))
        timers.fire()
        #expect(await timers.next() == .checking(manual: false, fresh: true))
        #expect(await timers.next() == .waiting(CheckScheduler.pendingRetry))
        let retry = timers.now.addingTimeInterval(CheckScheduler.pendingRetry)
        #expect(await pass.services.discoveries == discoveries + 2)

        timers.advance(by: 21)
        await scheduler.networkChanged()
        #expect(await timers.next() == .cancellingPass)
        #expect(await timers.next() == .waiting(9))
        timers.advance(by: 4)
        scheduler.stop(); scheduler.schedule(after: 1)
        #expect(await timers.next() == .waiting(5))
        #expect(await pass.services.discoveries == discoveries + 2)
        timers.fire()
        #expect(timers.now == retry)
        #expect(await timers.next() == .checking(manual: false, fresh: true))
        #expect(await timers.next() == .waiting(2 * CheckScheduler.pendingRetry))
        #expect(await pass.services.discoveries == discoveries + 3)
        #expect(scheduler.changePending)
    }

    enum Handback: CaseIterable, Sendable { case beforeTheReply, afterAnOwnershipSkip }

    /// Codex-F1 on fahlman/Kite#19: the checks come back to the app just after
    /// its check found that the helper had them. Approval for the helper ends
    /// before the app reads the helper's reply, or the coordinator skipped the
    /// app's pass because the helper had the checks for a moment. With the
    /// settings unchanged and the next check due in five minutes, the app's own
    /// delay rule checks back within its handback window, and that check
    /// discovers the address here.
    @MainActor @Test(arguments: Handback.allCases)
    func checksHandedBackToTheAppComeSoon(_ handback: Handback) async throws {
        let pass = try PassHarness(); defer { pass.remove() }
        let app = AppSide()
        let coordinator = pass.coordinator(ownership: { await app.ownsChecks() })
        // A completed pass makes the next check due in five minutes.
        _ = try await coordinator.check()
        let discoveries = await pass.services.discoveries
        let timers = SchedulerHarness()
        let scheduler = timers.makeScheduler(
            // As the app's check does: ask the helper while it's enabled, and
            // otherwise run the pass here.
            check: { manual, fresh in
                if app.helperEnabled {
                    // The helper answers, and approval for it ends before the
                    // app takes in the answer.
                    let reply = try pass.store.status()
                    app.helperEnabled = false
                    app.shown = reply
                    return .delegated
                }
                let result = try await coordinator.check(manual: manual, freshContext: fresh)
                app.shown = result.status
                return .checked(result)
            },
            delay: { outcome in
                CheckScheduler.appDelay(after: outcome, helperEnabled: app.helperEnabled, status: app.shown,
                                        configuration: pass.configuration, now: pass.now)
            },
            cancelPass: { await coordinator.cancel() })
        defer { timers.close(scheduler) }
        switch handback {
        case .beforeTheReply: app.helperEnabled = true
        case .afterAnOwnershipSkip: app.helperHasNextQuestion = true
        }

        await scheduler.networkChanged()
        #expect(await timers.next() == .cancellingPass)
        #expect(await timers.next() == .waiting(1))
        timers.fire()
        #expect(await timers.next() == .checking(manual: false, fresh: true))
        #expect(await timers.next() == .waiting(CheckScheduler.handbackWindow))
        #expect(scheduler.changePending)
        #expect(await pass.services.discoveries == discoveries)

        timers.fire()
        #expect(await timers.next() == .checking(manual: false, fresh: true))
        // The pass settles the change, and the next check is due in five minutes.
        #expect(await timers.next() == .waiting(Double(pass.configuration.updateIntervalSeconds)))
        #expect(!scheduler.changePending)
        #expect(await pass.services.discoveries == discoveries + 1)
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
        coordinator(role: role, ownership: { owns }, at: time)
    }
    func coordinator(role: ExecutorRole = .app, ownership: @escaping @Sendable () async -> Bool,
                     at time: Date? = nil) -> UpdateCoordinator {
        let services = services, token = token, now = time ?? now
        return UpdateCoordinator(store: store, network: network, role: role,
                                 dependencies: .init(token: token, transport: { services }, now: { now }),
                                 ownership: ownership)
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
    /// Requests for the address, to ipify.
    var discoveries: Int { requests.filter { $0.url?.host() != "api.cloudflare.com" }.count }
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

/// Starts a check on the coordinator's own actor. `Task.immediate` runs it
/// there at once, up to its first wait, so when this returns, the check has
/// reached the coordinator. Here, it has joined the running pass.
private func startCheck(on coordinator: isolated UpdateCoordinator, manual: Bool) -> Task<PassResult, any Error> {
    Task.immediate { try await coordinator.check(manual: manual) }
}

/// Answers whether this process owns the checks, each time the coordinator
/// asks: under the lock before a pass, and during it. A test can move the
/// checks away, from the next question or from the one after it, and bring
/// them back.
private actor Ownership {
    private var owns = true
    private var losesAfterNextAnswer = false
    func answer() -> Bool {
        let answer = owns
        if losesAfterNextAnswer { losesAfterNextAnswer = false; owns = false }
        return answer
    }
    func lose(_ loss: UpdateCoordinatorTests.OwnershipLoss) {
        switch loss {
        case .underTheLock: owns = false
        case .duringThePass: losesAfterNextAnswer = true
        }
    }
    func restore() { owns = true }
}

/// What the app's check and delay rule read: whether the helper is enabled, and
/// the status the app shows. The helper can also have the checks for just the
/// coordinator's next ownership question, as when approval comes and goes during
/// the app's own check.
@MainActor private final class AppSide {
    var helperEnabled = false
    var shown = UpdateStatus()
    var helperHasNextQuestion = false
    func ownsChecks() -> Bool {
        if helperHasNextQuestion { helperHasNextQuestion = false; return false }
        return !helperEnabled
    }
}

/// Holds each ownership question until the test opens the gate, then answers
/// yes to every one.
private actor OwnershipGate {
    private var isOpen = false
    private var held: [CheckedContinuation<Void, Never>] = []
    private var waitingForQuestion: [CheckedContinuation<Void, Never>] = []
    func answer() async -> Bool {
        if !isOpen {
            for waiter in waitingForQuestion { waiter.resume() }
            waitingForQuestion = []
            await withCheckedContinuation { held.append($0) }
        }
        return true
    }
    /// Returns once a question waits at the closed gate.
    func asked() async {
        guard held.isEmpty else { return }
        await withCheckedContinuation { waitingForQuestion.append($0) }
    }
    func open() {
        isOpen = true
        for question in held { question.resume() }
        held = []
    }
}
