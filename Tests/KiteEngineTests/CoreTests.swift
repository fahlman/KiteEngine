import Foundation
import Testing
@testable import KiteEngine

extension PassContext {
    /// A pass with time left. It runs on any network, unless `validate` says otherwise.
    init(validate: @escaping @Sendable () async throws -> Void = {}) {
        self.init(deadline: .now.advanced(by: .seconds(120)), validate: validate)
    }
}

@Suite struct ConfigurationTests {
    @Test func defaultsAndValidation() throws {
        let configuration = try Configuration().validated()
        #expect(configuration.records.isEmpty)
        #expect(configuration.networkPolicy == .followCurrent)
        #expect(!configuration.backgroundUpdatesRequested)
        var invalid = configuration; invalid.updateIntervalSeconds = 59
        #expect(throws: DDNSError.self) { try invalid.validated() }
        var duplicate = configuration; duplicate.records = [record(), record()]
        #expect(throws: DDNSError.self) { try duplicate.validated() }
    }
    /// A new installation reads its settings many times before the first save. A
    /// host that reloads them, in either process, mustn't see that as an edit.
    @Test func unsavedSettingsReadAsOneValue() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try SharedStore(directory: directory)
        let unsaved = try store.configuration()
        #expect(try store.configuration() == unsaved)
        // The app and the helper are separate processes, so the revision is fixed.
        #expect(unsaved.revision.uuidString == "00000000-0000-0000-0000-000000000000")
        #expect(unsaved.records.isEmpty && !unsaved.backgroundUpdatesRequested)
        // Each save is an edit, whether or not it changed anything.
        let saved = try await store.withLock { try $0.save(unsaved) }
        #expect(saved.revision != unsaved.revision && saved.records == unsaved.records)
        #expect(try store.configuration() == saved)
    }
    @Test func namesAndIDNA() throws {
        #expect(try DNSName.normalize("HOME.Example.COM.") == "home.example.com")
        #expect(try DNSName.normalize("bücher.example") == "xn--bcher-kva.example")
        for name in ["", "a..com", "bad/name.com", "user@example.com", "example.com?x", "-bad.example"] {
            #expect(throws: DDNSError.self) { try DNSName.normalize(name) }
        }
    }
    @Test func binaryPersistenceAndUnknownSchemaPreserved() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try SharedStore(directory: directory)
        var config = Configuration(); config.records = [record()]
        config = try await store.withLock { try $0.save(config) }
        let url = directory.appending(path: "Configuration.plist")
        #expect(try Data(contentsOf: url).starts(with: Data("bplist00".utf8)))
        #expect(try store.configuration() == config)
        config.schemaVersion = 99
        let encoder = PropertyListEncoder(); encoder.outputFormat = .binary
        let future = try encoder.encode(config); try future.write(to: url)
        #expect(throws: DDNSError.unsupportedSchema) { try store.configuration() }
        #expect(try Data(contentsOf: url) == future)
        // A newer version may also have changed the fields this one would read.
        let changed: [String: Any] = ["schemaVersion": 2, "records": "elsewhere"]
        try PropertyListSerialization.data(fromPropertyList: changed, format: .binary, options: 0).write(to: url)
        #expect(throws: DDNSError.unsupportedSchema) { try store.configuration() }
        // Settings with no version are damaged, not newer.
        try PropertyListSerialization.data(fromPropertyList: ["records": [Any]()], format: .binary, options: 0).write(to: url)
        #expect(throws: DDNSError.storage) { try store.configuration() }
    }
    /// A host shows `.storage` as a problem with the saved settings. The file
    /// system's own error would reach it as `.unexpected`.
    @Test func failedSavesAreStorageProblems() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try SharedStore(directory: directory)
        // Both files can still be read, as not saved yet, so only the writes fail.
        try await store.withLock { locked in
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
            #expect(throws: DDNSError.storage) { try locked.save(Configuration()) }
            #expect(throws: DDNSError.storage) { try locked.save(UpdateStatus()) }
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        }
        let file = directory.appending(path: "file"); try Data().write(to: file)
        #expect(throws: DDNSError.storage) { try SharedStore(directory: file.appending(path: "store")) }
    }
    @Test func designatedNetworkPersistsAndNeedsARouter() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try SharedStore(directory: directory)
        var config = Configuration()
        config.networkPolicy = .designated(NetworkBinding(kind: .wifi, interface: "en0", routerHardwareAddress: "aa:bb:cc:dd:ee:ff"))
        config = try await store.withLock { try $0.save(config) }
        #expect(try store.configuration() == config)
        config.networkPolicy = .designated(NetworkBinding(kind: .ethernet, interface: "en0", routerHardwareAddress: ""))
        #expect(throws: DDNSError.self) { try config.validated() }
    }
    /// The connection, the interface and the router must all match.
    @Test func onlyTheDesignatedNetworkIsAllowed() throws {
        let home = NetworkBinding(kind: .wifi, interface: "en0", routerHardwareAddress: "aa:bb:cc:dd:ee:ff")
        var otherKind = home, otherInterface = home, otherRouter = home
        otherKind.kind = .ethernet; otherInterface.interface = "en1"; otherRouter.routerHardwareAddress = "aa:bb:cc:dd:ee:00"
        try NetworkPolicy.designated(home).check(home)
        for elsewhere in [otherKind, otherInterface, otherRouter] {
            #expect(throws: DDNSError.paused(.awayFromDesignatedNetwork)) { try NetworkPolicy.designated(home).check(elsewhere) }
        }
        // Without a designated network, the current one isn't looked up at all.
        func unknown() throws -> NetworkBinding { throw DDNSError.paused(.unidentifiedRouter) }
        try NetworkPolicy.followCurrent.check(unknown())
    }
    enum Unreadable: CaseIterable, Sendable { case newerSettings, damagedSettings, newerStatus }
    /// Settings that a host couldn't load are never saved over, and nor are good
    /// ones beside a status it couldn't load, since it may have shown neither.
    @Test(arguments: Unreadable.allCases) func settingsThatCannotBeLoadedAreKept(_ file: Unreadable) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try SharedStore(directory: directory)
        var config = Configuration(); config.records = [record()]
        try await store.withLock { try $0.save(config) }
        let settings = directory.appending(path: "Configuration.plist"), encoder = PropertyListEncoder()
        switch file {
        case .newerSettings: config.schemaVersion += 1; try encoder.encode(config).write(to: settings)
        case .damagedSettings: try Data("not settings".utf8).write(to: settings)
        case .newerStatus:
            var status = UpdateStatus(); status.schemaVersion += 1
            try encoder.encode(status).write(to: directory.appending(path: "Status.plist"))
        }
        let saved = try Data(contentsOf: settings)
        await #expect(throws: file == .damagedSettings ? DDNSError.storage : .unsupportedSchema) {
            try await store.withLock { try $0.save(Configuration()) }
        }
        #expect(try Data(contentsOf: settings) == saved)
    }
    @Test func statusKeepsTypedReasonsAndSetsAsideOlderFiles() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try SharedStore(directory: directory)
        let url = directory.appending(path: "Status.plist")
        var status = UpdateStatus()
        status.summary = .stopped(.paused(.awayFromDesignatedNetwork))
        status.outcomes = [RecordOutcome(id: UUID(), result: .notCompleted(.rateLimited(Date(timeIntervalSince1970: 1_000))))]
        try await store.withLock { try $0.save(status) }
        let saved = try store.status()
        #expect(saved.summary == status.summary && saved.outcomes == status.outcomes)

        // A version 1 file from a development build saved English sentences, which
        // aren't read. UpdateCoordinatorTests checks the scheduling guards it keeps.
        let older: [String: Any] = ["schemaVersion": 1, "summary": "Add a token and DNS records to get started.", "outcomes": [Any]()]
        try PropertyListSerialization.data(fromPropertyList: older, format: .binary, options: 0).write(to: url)
        let replaced = try store.status()
        #expect(replaced.summary == .gettingStarted && replaced.outcomes.isEmpty)
        // A newer version's file is kept and not read.
        var newer = status; newer.schemaVersion = UpdateStatus.currentSchema + 1
        let encoder = PropertyListEncoder(); encoder.outputFormat = .binary
        let future = try encoder.encode(newer); try future.write(to: url)
        #expect(throws: DDNSError.unsupportedSchema) { try store.status() }
        #expect(try Data(contentsOf: url) == future)
    }

    /// A damaged status holds no settings, so it can't stop the checks until
    /// someone deletes it. A server's limit in it still counts if it can be read.
    @Test func damagedStatusReadsAsNoStatus() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try SharedStore(directory: directory)
        let url = directory.appending(path: "Status.plist"), limit = Date(timeIntervalSince1970: 1_000)
        let damaged: [String: Any] = ["schemaVersion": UpdateStatus.currentSchema, "summary": 7, "outcomes": [Any](), "cooldownUntil": limit]
        let files = [Data(), Data("not a status".utf8),
                     try PropertyListSerialization.data(fromPropertyList: damaged, format: .binary, options: 0)]
        for (file, cooldown) in zip(files, [nil, nil, limit]) {
            try file.write(to: url)
            let status = try store.status()
            #expect(status.summary == .gettingStarted && status.outcomes.isEmpty && status.lastCheck == nil)
            #expect(status.cooldownUntil == cooldown)
        }
        // A file that can't be read at all may be good, so it isn't replaced.
        try FileManager.default.removeItem(at: url)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        #expect(throws: DDNSError.storage) { try store.status() }
    }

    @Test func blockedScheduleDoesNotPollAnExpiredDueDate() {
        let now = Date(timeIntervalSince1970: 1_000)
        let configuration = Configuration()
        var status = UpdateStatus()
        status.configurationRevision = configuration.revision
        status.nextDue = now.addingTimeInterval(-60)
        status.blockedRevision = configuration.revision
        #expect(status.scheduledDelay(configuration: configuration, now: now) == 300)
        status.cooldownUntil = now.addingTimeInterval(7_200)
        #expect(status.scheduledDelay(configuration: configuration, now: now) == 7_200)
        status.blockedRevision = nil
        #expect(status.scheduledDelay(configuration: configuration, now: now) == 7_200)
        status.cooldownUntil = nil
        #expect(status.scheduledDelay(configuration: configuration, now: now) == 1)
    }

    /// Times that a later clock saved hold back neither a check nor the wait
    /// before one. A credential block isn't a time, so it stays.
    @Test func timesFromALaterClockDontCount() {
        let now = Date(timeIntervalSince1970: 1_000)
        let configuration = Configuration()
        var status = UpdateStatus()
        status.configurationRevision = configuration.revision
        status.lastCheck = now.addingTimeInterval(86_400)
        status.nextDue = now.addingTimeInterval(86_700)
        status.cooldownUntil = now.addingTimeInterval(87_000)
        #expect(status.hold(configuration: configuration, now: now) == nil)
        #expect(status.scheduledDelay(configuration: configuration, now: now) == 1)
        status.blockedRevision = configuration.revision
        #expect(status.hold(configuration: configuration, now: now) == .credentialBlock)
        #expect(status.scheduledDelay(configuration: configuration, now: now) == 300)
    }

    /// Codex-F6 on fahlman/Kite#19: a status's due date counts only for the
    /// settings it was checked against. For other settings, or none, the next
    /// check is due now, still after a server limit, and a credential block
    /// holds only the settings it blocked.
    @Test func dueDateCountsOnlyForItsOwnSettings() {
        let now = Date(timeIntervalSince1970: 1_000)
        let checked = Configuration()
        var edited = checked; edited.revision = UUID()
        var status = UpdateStatus()
        status.configurationRevision = checked.revision
        status.nextDue = now.addingTimeInterval(21_600)
        status.cooldownUntil = now.addingTimeInterval(540)
        // The same settings keep their later due date; others wait only for the limit.
        #expect(status.scheduledDelay(configuration: checked, now: now) == 21_600)
        #expect(status.scheduledDelay(configuration: edited, now: now) == 540)
        // A limit that ends later holds either way.
        status.cooldownUntil = now.addingTimeInterval(30_000)
        #expect(status.scheduledDelay(configuration: checked, now: now) == 30_000)
        #expect(status.scheduledDelay(configuration: edited, now: now) == 30_000)
        status.cooldownUntil = nil
        #expect(status.scheduledDelay(configuration: edited, now: now) == 1)
        // A status checked against no settings.
        status.configurationRevision = nil
        #expect(status.scheduledDelay(configuration: checked, now: now) == 1)
        // A credential block holds the settings it blocked, and no others.
        status.configurationRevision = checked.revision
        status.blockedRevision = checked.revision
        #expect(status.scheduledDelay(configuration: checked, now: now) == 300)
        #expect(status.scheduledDelay(configuration: edited, now: now) == 1)
    }
}

@Suite struct AddressTests {
    @Test func publicFamiliesAndCanonicalComparison() throws {
        #expect(try IPAddress("2606:4700::1111", type: .AAAA) == IPAddress("2606:4700:0:0:0:0:0:1111", type: .AAAA))
        for address in ["127.0.0.1", "10.0.0.1", "100.64.0.1", "192.0.2.1", "198.18.0.1", "203.0.113.1", "224.0.0.1", "8.8.8.8 1.1.1.1", ""] {
            #expect(throws: DDNSError.self) { try IPAddress(address, type: .A) }
        }
        for address in ["::", "::1", "::ffff:8.8.8.8", "fe80::1%en0", "fc00::1", "2001:db8::1", "3fff::1", "ff02::1"] {
            #expect(throws: DDNSError.self) { try IPAddress(address, type: .AAAA) }
        }
        #expect(throws: DDNSError.self) { try IPAddress("8.8.8.8", type: .AAAA) }
    }
    @Test func discoveryNeverSendsCredentials() async throws {
        let http = FixtureTransport([.success(HTTPResponse(data: Data(" 1.1.1.1\n".utf8)))])
        let result = try await IPDiscovery(transport: http).address(for: .A, context: PassContext())
        #expect(result.text == "1.1.1.1")
        let requests = await http.requests
        #expect(requests.first?.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(requests.first?.url?.host() == "api.ipify.org")
    }
    /// Name lookup can fail for a moment after the network changes.
    @Test func failedNameLookupIsRetried() async throws {
        let http = FixtureTransport([.failure(URLError(.cannotFindHost)), .success(HTTPResponse(data: Data("1.1.1.1".utf8)))])
        let result = try await IPDiscovery(transport: http).address(for: .A, context: PassContext())
        #expect(result.text == "1.1.1.1")
        #expect(await http.requests.count == 2)
    }
}

@Suite struct CloudflareTests {
    @Test(arguments: [0, 1]) func missingRecordNeverWrites(pages: Int) async throws {
        let data = Data("{\"success\":true,\"result\":[],\"result_info\":{\"page\":1,\"total_pages\":\(pages),\"count\":0,\"total_count\":0}}".utf8)
        let http = FixtureTransport([.success(HTTPResponse(data: data))])
        await #expect(throws: DDNSError.recordMissing) {
            try await CloudflareClient(token: "fixture", transport: http).update(record(), address: IPAddress("1.1.1.1", type: .A), dryRun: false, context: PassContext())
        }
        #expect(await http.requests.map(\.httpMethod) == ["GET"])
    }

    @Test(arguments: [false, true]) func unchangedAndPreviewNeverWrite(dryRun: Bool) async throws {
        let http = FixtureTransport([.success(list(content: dryRun ? "8.8.8.8" : "1.1.1.1"))])
        let outcome = try await CloudflareClient(token: "fixture", transport: http).update(record(), address: IPAddress("1.1.1.1", type: .A), dryRun: dryRun, context: PassContext())
        #expect(outcome.kind == (dryRun ? .preview : .unchanged))
        #expect(await http.requests.map(\.httpMethod) == ["GET"])
    }
    @Test func mutationOnlyContainsContent() async throws {
        let http = FixtureTransport([.success(list(content: "8.8.8.8")), .success(single(content: "1.1.1.1"))])
        let result = try await CloudflareClient(token: "fixture", transport: http).update(record(), address: IPAddress("1.1.1.1", type: .A), dryRun: false, context: PassContext())
        #expect(result.kind == .updated)
        let requests = await http.requests
        #expect(requests.map(\.httpMethod) == ["GET", "PATCH"])
        let body = try #require(requests.last?.httpBody)
        let object = try JSONSerialization.jsonObject(with: body)
        let payload = try #require(object as? [String: String])
        #expect(payload == ["content": "1.1.1.1"])
    }
    /// Two matches, on two pages or on one. The first answer settles it.
    @Test(arguments: [
        list(content: "8.8.8.8", page: 1, pages: 2, total: 2),
        HTTPResponse(data: Data("{\"success\":true,\"result\":[\(wireRecord("8.8.8.8")),\(wireRecord("1.1.1.1"))],\"result_info\":{\"page\":1,\"total_pages\":1,\"count\":2,\"total_count\":2}}".utf8))])
    func multipleMatchesNeverWrite(answer: HTTPResponse) async throws {
        let http = FixtureTransport([.success(answer)])
        await #expect(throws: DDNSError.tooManyRecords) {
            try await CloudflareClient(token: "fixture", transport: http).update(record(), address: IPAddress("1.1.1.1", type: .A), dryRun: false, context: PassContext())
        }
        #expect(await http.requests.map(\.httpMethod) == ["GET"])
    }
    /// One record is written only if the reply shows that it's the only match.
    /// These replies hold one record, but their page details don't agree with
    /// that, or with the page asked for.
    @Test(arguments: [
        #""result_info":{"page":1,"total_pages":1,"count":1,"total_count":2}"#,
        #""result_info":{"page":1,"total_pages":1,"count":2,"total_count":1}"#,
        #""result_info":{"page":2,"total_pages":2,"count":1,"total_count":1}"#,
        #""result_info":{"page":1,"total_pages":0,"count":1,"total_count":1}"#,
        #""result_info":{"page":1,"total_pages":1,"count":1,"total_count":0}"#,
        #""messages":[]"#])
    func incompleteListNeverWrites(details: String) async throws {
        let reply = Data("{\"success\":true,\"result\":[\(wireRecord("8.8.8.8"))],\(details)}".utf8)
        let http = FixtureTransport([.success(HTTPResponse(data: reply))])
        await #expect(throws: DDNSError.invalidResponse) {
            try await CloudflareClient(token: "fixture", transport: http).update(record(), address: IPAddress("1.1.1.1", type: .A), dryRun: false, context: PassContext())
        }
        #expect(await http.requests.map(\.httpMethod) == ["GET"])
    }
    /// A listed record with another name or type, or an ID that isn't one, isn't
    /// the configured record.
    @Test(arguments: [
        wireRecord("8.8.8.8", name: "other.example.com"),
        wireRecord("8.8.8.8", name: "not a name"),
        wireRecord("8.8.8.8", id: "../zones"),
        wireRecord("8.8.8.8").replacing("\"type\":\"A\"", with: "\"type\":\"CNAME\"")])
    func anotherRecordIsNeverWritten(listed: String) async throws {
        let reply = Data("{\"success\":true,\"result\":[\(listed)],\"result_info\":{\"page\":1,\"total_pages\":1,\"count\":1,\"total_count\":1}}".utf8)
        let http = FixtureTransport([.success(HTTPResponse(data: reply))])
        await #expect(throws: DDNSError.identityChanged) {
            try await CloudflareClient(token: "fixture", transport: http).update(record(), address: IPAddress("1.1.1.1", type: .A), dryRun: false, context: PassContext())
        }
        #expect(await http.requests.map(\.httpMethod) == ["GET"])
    }
    /// A write counts as an update only if the reply shows the same record with
    /// the new address.
    @Test(arguments: [
        (single(content: "1.1.1.1", id: String(repeating: "c", count: 32)), DDNSError.identityChanged),
        (single(content: "1.1.1.1", name: "other.example.com"), .identityChanged),
        (single(content: "8.8.8.8"), .invalidResponse)])
    func unconfirmedWriteIsNotAnUpdate(reply: HTTPResponse, reason: DDNSError) async throws {
        let http = FixtureTransport([.success(list(content: "8.8.8.8")), .success(reply)])
        await #expect(throws: reason) {
            try await CloudflareClient(token: "fixture", transport: http).update(record(), address: IPAddress("1.1.1.1", type: .A), dryRun: false, context: PassContext())
        }
        #expect(await http.requests.map(\.httpMethod) == ["GET", "PATCH"])
    }
    /// A write whose reply was lost is sent again only to the record it was for,
    /// and only after reading that the record still has the old address.
    @Test(arguments: [true, false]) func lostWriteIsRetriedOnlyOnTheSameRecord(same: Bool) async throws {
        let current = same ? single(content: "8.8.8.8") : single(content: "8.8.8.8", id: String(repeating: "c", count: 32))
        let http = FixtureTransport([.success(list(content: "8.8.8.8")), .failure(URLError(.networkConnectionLost)),
                                     .success(current), .success(single(content: "1.1.1.1"))])
        let client = CloudflareClient(token: "fixture", transport: http)
        if same {
            let result = try await client.update(record(), address: IPAddress("1.1.1.1", type: .A), dryRun: false, context: PassContext())
            #expect(result.result == .updated)
        } else {
            await #expect(throws: DDNSError.identityChanged) {
                try await client.update(record(), address: IPAddress("1.1.1.1", type: .A), dryRun: false, context: PassContext())
            }
        }
        let requests = await http.requests
        #expect(requests.filter { $0.httpMethod == "PATCH" }.count == (same ? 2 : 1))
        // After the listing, every request names the record it was for.
        #expect(requests.dropFirst().allSatisfy { $0.url?.lastPathComponent == String(repeating: "b", count: 32) })
    }
    @Test func mutationTimeoutReadsBackBeforeRetry() async throws {
        let http = FixtureTransport([.success(list(content: "8.8.8.8")), .failure(URLError(.timedOut)), .success(single(content: "1.1.1.1"))])
        let result = try await CloudflareClient(token: "fixture", transport: http).update(record(), address: IPAddress("1.1.1.1", type: .A), dryRun: false, context: PassContext())
        #expect(result.kind == .updated)
        #expect(await http.requests.map(\.httpMethod) == ["GET", "PATCH", "GET"])
    }
    /// Cloudflare issues tokens to a user and to an account, and each kind has a
    /// verify endpoint that rejects the other. A token test reads the record
    /// instead, so both kinds pass, and nothing is written (fahlman/Kite#9).
    @Test(arguments: TokenKind.allCases) func tokenTestAcceptsBothKinds(_ kind: TokenKind) async throws {
        let cloudflare = TokenKindTransport()
        try await CloudflareClient(token: kind.token, transport: cloudflare).checkRecordAccess(record(), context: PassContext())
        let requests = await cloudflare.requests
        #expect(requests.map(\.httpMethod) == ["GET"])
        #expect(requests.first?.value(forHTTPHeaderField: "Authorization") == "Bearer \(kind.token)")
    }
    /// An unknown or expired token gets 401, and one without access to the zone 403.
    @Test(arguments: [401, 403]) func tokenTestReportsARejectedToken(status: Int) async throws {
        let http = FixtureTransport([.success(HTTPResponse(data: Data(), status: status))])
        await #expect(throws: DDNSError.authentication) {
            try await CloudflareClient(token: "fixture", transport: http).checkRecordAccess(record(), context: PassContext())
        }
    }
    @Test func changedContextPreventsMutation() async throws {
        let http = FixtureTransport([.success(list(content: "8.8.8.8"))])
        let gate = ContextGate()
        let context = PassContext { try await gate.check() }
        await #expect(throws: DDNSError.networkChanged) {
            try await CloudflareClient(token: "fixture", transport: http).update(record(), address: IPAddress("1.1.1.1", type: .A), dryRun: false, context: context)
        }
        #expect(await http.requests.map(\.httpMethod) == ["GET"])
    }
    /// Cloudflare answers 400, not 401, for a token it can't read. Any other 400
    /// is about the request, not the token.
    @Test(arguments: [(6003, DDNSError.authentication), (9106, .authentication), (9005, .http(400))])
    func unreadableTokenIsRejected(code: Int, reason: DDNSError) async throws {
        let body = Data("{\"success\":false,\"errors\":[{\"code\":\(code),\"message\":\"fixture\"}],\"messages\":[],\"result\":null}".utf8)
        let http = FixtureTransport([.success(HTTPResponse(data: body, status: 400))])
        await #expect(throws: reason) {
            try await CloudflareClient(token: "cut", transport: http).checkRecordAccess(record(), context: PassContext())
        }
    }
    @Test func serverCooldownIsNotClampedToLocalRetryLimit() throws {
        do { try validateHTTP(HTTPResponse(data: Data(), status: 429, retryAfter: "7200")); Issue.record("Expected cooldown") }
        catch DDNSError.rateLimited(let until) { #expect(until.timeIntervalSinceNow > 7100) }
    }
    /// A server can also give the time when its limit ends.
    @Test func retryAfterCanBeADate() throws {
        let end = Date(timeIntervalSinceNow: 3_600)
        do {
            try validateHTTP(HTTPResponse(data: Data(), status: 503, retryAfter: Date.HTTPFormatStyle().format(end)))
            Issue.record("Expected cooldown")
        } catch DDNSError.rateLimited(let until) { #expect(abs(until.timeIntervalSince(end)) <= 1) }
        // The form that RFC 9110 gives. A time that has passed is a limit all the same.
        do {
            try validateHTTP(HTTPResponse(data: Data(), status: 429, retryAfter: "Sun, 06 Nov 1994 08:49:37 GMT"))
            Issue.record("Expected cooldown")
        } catch DDNSError.rateLimited(let until) { #expect((-5...1).contains(until.timeIntervalSinceNow)) }
    }
    /// The wait a server asks for is capped at the longest update interval.
    @Test(arguments: ["172800", "99999999999", "Fri, 31 Dec 9999 23:59:59 GMT"])
    func retryAfterIsCapped(retryAfter: String) throws {
        do { try validateHTTP(HTTPResponse(data: Data(), status: 429, retryAfter: retryAfter)); Issue.record("Expected cooldown") }
        catch DDNSError.rateLimited(let until) { #expect((86_300...86_400).contains(until.timeIntervalSinceNow)) }
    }
}

// `PassResult(ran:)` is internal, so its test lives here rather than with the
// coordinator's tests, which use only the public interface.
@Suite struct PassResultTests {
    /// The whole table of what each reason does to a pass. A new reason needs a row.
    @Test func eachReasonHasItsEffect() {
        let until = Date(timeIntervalSinceReferenceDate: 1_000_000)
        let table: [(DDNSError.Effect, [DDNSError])] = [
            (.failsRecord, [.invalidAddress, .invalidResponse, .http(500), .connection, .unexpected,
                            .recordMissing, .tooManyRecords, .identityChanged]),
            (.refusesZone, [.authentication]),
            (.blocksSettings, [.missingToken, .invalidConfiguration(.tokenFormat)]),
            (.limitsRequests(until: until), [.rateLimited(until)]),
            (.interruptsPass, [.networkChanged, .timeout, .cancelled]),
            (.stopsPass, [.paused(.sleeping), .keychain(-25_308), .storage, .unsupportedSchema, .busy, .helperUnavailable]),
        ]
        for (effect, reasons) in table {
            for reason in reasons { #expect(reason.effect == effect, "\(reason)") }
        }
    }

    /// Codex-O2 on fahlman/Kite#19: how a pass that ran ended decides its
    /// result. One that stopped before it finished on its network, a timeout
    /// included, is interrupted, so it settles no network change.
    @Test func passResultFollowsHowThePassEnded() {
        func result(after summary: UpdateStatus.Summary) -> PassResult {
            var status = UpdateStatus(); status.summary = summary
            return PassResult(ran: status, configuration: Configuration())
        }
        for reason in [DDNSError.timeout, .networkChanged, .cancelled] {
            #expect(result(after: .stopped(reason)).ending == .interrupted)
        }
        let until = Date(timeIntervalSinceReferenceDate: 1_000_000)
        #expect(result(after: .stopped(.rateLimited(until))).ending == .rateLimited(until: until))
        #expect(result(after: .stopped(.authentication)).ending == .completed)
        #expect(result(after: .allMatch).ending == .completed)
    }
}

// `Dependencies.timeLimit` is internal, so this lives here too.
@Suite struct PassTimeLimitTests {
    /// A pass that runs out of time saves that as its reason, and returns it as
    /// interrupted, so a pending network change stays pending. Here its only
    /// record's request is the one stopped, which must not count as a failed
    /// connection.
    @Test func passOutOfTimeIsInterrupted() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try SharedStore(directory: directory)
        var configuration = Configuration(); configuration.records = [record()]
        try await store.withLock { [configuration] in try $0.save(configuration) }
        var dependencies = UpdateCoordinator.Dependencies(token: { "fixture" }, transport: { SilentTransport() })
        dependencies.timeLimit = .milliseconds(500)
        let coordinator = UpdateCoordinator(store: store, network: AnyNetwork(), role: .app, dependencies: dependencies, ownership: { true })
        let result = try await coordinator.check()
        #expect(result.ending == .interrupted)
        #expect(result.status.summary == .stopped(.timeout))
        let saved = try store.status()
        #expect(saved.summary == .stopped(.timeout) && saved.outcomes.map(\.result) == [.notCompleted(.timeout)])
        // The interval follows, so a slow server doesn't get one pass after another.
        let due = try #require(saved.nextDue), checked = try #require(saved.lastCheck)
        #expect(due > checked)
    }

    /// Gives an address, but Cloudflare never answers. That request ends only when
    /// its pass is cancelled, and with the error URLSession gives then.
    private struct SilentTransport: HTTPTransport {
        func send(_ request: URLRequest, limit: Int) async throws -> HTTPResponse {
            guard request.url?.host() == "api.cloudflare.com" else { return HTTPResponse(data: Data("8.8.8.8".utf8)) }
            do { try await Task.sleep(for: .seconds(600)) } catch { throw URLError(.cancelled) }
            throw DDNSError.invalidResponse
        }
    }
    /// Always eligible, and never changes.
    private struct AnyNetwork: NetworkEligibility {
        private let generation = UUID()
        func context(policy: NetworkPolicy, types: Set<RecordType>) -> UUID { generation }
        func validate(_ expected: UUID, policy: NetworkPolicy, types: Set<RecordType>) {}
    }
}

@Suite struct ProcessLockTests {
    @Test func anotherProcessCannotEnterAndCrashReleasesLock() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try SharedStore(directory: directory)
        // The KiteEngineTestLockHolder tool is built next to this test bundle.
        let holder = Bundle(for: TestBundleMarker.self).bundleURL.deletingLastPathComponent().appending(path: "KiteEngineTestLockHolder")
        let process = Process(); let output = Pipe(); let input = Pipe()
        process.executableURL = holder
        process.arguments = [directory.path]
        process.standardOutput = output; process.standardInput = input
        try process.run()
        defer { if process.isRunning { process.terminate(); process.waitUntilExit() } }
        #expect(output.fileHandleForReading.readData(ofLength: 2) == Data("L\n".utf8))
        await #expect(throws: DDNSError.busy) { try await store.withLock { _ in } }
        kill(process.processIdentifier, SIGKILL); process.waitUntilExit()
        try await store.withLock { _ in }
    }

    /// A save can wait for a pass it cancelled to let go of the lock. Only the
    /// lock is waited for: a busy error from the work itself comes back at once,
    /// and the work isn't done twice.
    @Test func lockCanBeWaitedFor() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try SharedStore(directory: directory)
        let (held, hold) = AsyncStream.makeStream(of: Void.self)
        let pass = Task {
            try await store.withLock { _ in
                hold.yield()
                try await Task.sleep(for: .milliseconds(300))
            }
        }
        for await _ in held { break }
        var runs = 0
        await #expect(throws: DDNSError.busy) {
            try await store.withLock(waiting: .seconds(30)) { _ in runs += 1; throw DDNSError.busy }
        }
        #expect(runs == 1)
        try await pass.value
    }
}

private final class TestBundleMarker {}

/// The two kinds of Cloudflare API token, told apart by their prefixes.
enum TokenKind: CaseIterable, Sendable {
    case user, account
    var token: String {
        switch self {
        case .user: "cfut_fixture"
        case .account: "cfat_fixture"
        }
    }
}
/// Answers as Cloudflare does for a working token of either kind: records are
/// readable, and each verify endpoint accepts only its own kind.
private actor TokenKindTransport: HTTPTransport {
    private(set) var requests: [URLRequest] = []
    func send(_ request: URLRequest, limit: Int) throws -> HTTPResponse {
        requests.append(request)
        let path = request.url?.path() ?? "", token = request.value(forHTTPHeaderField: "Authorization") ?? ""
        if path.hasSuffix("/dns_records") { return list(content: "8.8.8.8") }
        let kind = path.hasSuffix("/user/tokens/verify") ? TokenKind.user : .account
        guard path.hasSuffix("/tokens/verify"), token == "Bearer \(kind.token)" else { return HTTPResponse(data: Data(), status: 401) }
        return HTTPResponse(data: Data("{\"success\":true,\"result\":{\"id\":\"fixture\",\"status\":\"active\"}}".utf8))
    }
}

private actor ContextGate {
    var calls = 0
    func check() throws { calls += 1; if calls > 1 { throw DDNSError.networkChanged } }
}
private actor FixtureTransport: HTTPTransport {
    var replies: [Result<HTTPResponse, any Error>]
    var requests: [URLRequest] = []
    init(_ replies: [Result<HTTPResponse, any Error>]) { self.replies = replies }
    func send(_ request: URLRequest, limit: Int) throws -> HTTPResponse {
        requests.append(request)
        guard !replies.isEmpty else { throw DDNSError.invalidResponse }
        return try replies.removeFirst().get()
    }
}
