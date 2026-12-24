import Foundation
import Testing
import KiteEngine

/// The shared rules that decide whether a pass may write DNS, run through
/// `UpdateCoordinator` with every outside part replaced.
@Suite(.timeLimit(.minutes(1))) struct UpdateCoordinatorTests {
    enum CredentialProblem: Sendable { case missing, rejected }
    enum OlderGuard: Sendable, CaseIterable { case none, cooldown, credentialBlock, dueDate }

    /// A status file from a version 1 development build still holds back a scheduled
    /// check until its times have passed (Codex-F1 on fahlman/Kite#5). Its sentences are
    /// dropped, and so is a block, whose reason was one of them. With no time in it, the
    /// check runs and replaces the file.
    @Test(arguments: OlderGuard.allCases)
    func olderStatusKeepsItsSchedulingGuards(_ held: OlderGuard) async throws {
        let pass = try await PassHarness(); defer { pass.remove() }
        var older = StatusVersion1(configurationRevision: pass.configuration.revision)
        switch held {
        case .none: break
        case .cooldown: older.cooldownUntil = pass.now.addingTimeInterval(3_600)
        case .credentialBlock: older.blockedRevision = pass.configuration.revision
        case .dueDate: older.nextDue = pass.now.addingTimeInterval(120)
        }
        let encoder = PropertyListEncoder(); encoder.outputFormat = .binary
        try encoder.encode(older).write(to: pass.store.directory.appending(path: "Status.plist"))

        _ = try await pass.coordinator().check()
        let checked = try pass.store.status()
        if held == .none || held == .credentialBlock {
            #expect(await !pass.services.requests.isEmpty)
            #expect(checked.lastCheck == pass.now && checked.schemaVersion == UpdateStatus.currentSchema)
        } else {
            #expect(await pass.services.requests.isEmpty)
            #expect(checked.lastCheck == nil)
        }
    }

    /// A credential block whose reason can't be read, as when a newer version saved it,
    /// doesn't hold checks back with nothing to say why. The next due check finds the
    /// reason again, or that it's gone.
    @Test(arguments: [false, true]) func blockWithALostReasonIsCheckedAgain(stillRefused: Bool) async throws {
        let pass = try await PassHarness(); defer { pass.remove() }
        await pass.services.answer(one, with: HTTPResponse(data: Data(), status: 401))
        #expect(try await pass.coordinator().check().status.blockedRevision == pass.configuration.revision)
        let url = pass.store.directory.appending(path: "Status.plist")
        let saved = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), options: [], format: nil)
        var file = try #require(saved as? [String: Any])
        file["summary"] = ["stopped": ["_0": ["aLaterReason": [String: Any]()]]]
        try PropertyListSerialization.data(fromPropertyList: file, format: .binary, options: 0).write(to: url)
        if !stillRefused { await pass.services.answer(one, with: nil) }

        // The due date it saved still counts.
        #expect(try await pass.coordinator(at: pass.now.addingTimeInterval(299)).check().ending == .skipped(.notDue))
        let next = try await pass.coordinator(at: pass.now.addingTimeInterval(301)).check()
        #expect(next.ending == .completed && next.status.summary == (stillRefused ? .stopped(.authentication) : .allMatch))
        // A reason that was found again holds the checks as usual.
        let later = try await pass.coordinator(at: pass.now.addingTimeInterval(602)).check()
        #expect(later.ending == (stillRefused ? .skipped(.credentialBlock) : .completed))
    }

    /// Only records the user turned on are updated. One that's off isn't even read.
    @Test func disabledRecordIsLeftAlone() async throws {
        let pass = try await PassHarness(); defer { pass.remove() }
        var configuration = pass.configuration; configuration.records[0].enabled = false
        try await pass.save(configuration)
        let status = try await pass.coordinator().check().status
        #expect(status.outcomes.map(\.id) == [configuration.records[1].id])
        #expect(status.summary == .allMatch && status.lastSuccessfulCheck == pass.now)
        #expect(await pass.services.listedNames == [two])
    }

    /// With dry run on, a pass reads the records and says what it would change,
    /// but changes nothing and reports no update.
    @Test func dryRunPassWritesNothing() async throws {
        let pass = try await PassHarness(); defer { pass.remove() }
        var configuration = pass.configuration; configuration.dryRun = true
        try await pass.save(configuration)
        let status = try await pass.coordinator().check().status
        #expect(status.outcomes.map(\.result) == [.preview, .preview])
        #expect(status.summary == .previewComplete && status.lastUpdate == nil)
        #expect(await pass.services.listedNames == [one, two])
        #expect(await pass.services.patches == 0)
    }

    @Test func cooldownStopsScheduledAndManualChecks() async throws {
        let pass = try await PassHarness(); defer { pass.remove() }
        let limitEnds = pass.now.addingTimeInterval(3_600)
        var status = UpdateStatus(); status.cooldownUntil = limitEnds
        try pass.leave(status)
        for manual in [false, true] {
            #expect(try await pass.coordinator().check(manual: manual).ending == .coolingDown(until: limitEnds))
        }
        #expect(await pass.services.requests.isEmpty)
        #expect(try pass.store.status().lastCheck == nil)
    }

    @Test func scheduledChecksWaitForTheInterval() async throws {
        let pass = try await PassHarness(); defer { pass.remove() }
        _ = try await pass.coordinator().check()
        let first = await pass.services.listedNames.count
        #expect(first == 2)
        #expect(try await pass.coordinator(at: pass.now.addingTimeInterval(299)).check().ending == .skipped(.notDue))
        #expect(await pass.services.listedNames.count == first)
        _ = try await pass.coordinator(at: pass.now.addingTimeInterval(301)).check()
        #expect(await pass.services.listedNames.count == first + 2)
    }

    /// The scheduler waits just as long as the coordinator would hold the check
    /// back: whatever the saved status says, a scheduled check is refused until
    /// that wait is over, and then runs. Only a credential block outlasts it.
    @Test(arguments: [nil, -60, 600, 7_200] as [TimeInterval?], [nil, -60, 300, 21_600] as [TimeInterval?])
    func scheduledWaitMatchesTheDecision(limit: TimeInterval?, due: TimeInterval?) async throws {
        for (sameSettings, blocked) in [(true, false), (false, false), (true, true), (false, true)] {
            let pass = try await PassHarness(); defer { pass.remove() }
            let settings = pass.configuration
            var status = UpdateStatus()
            status.lastCheck = pass.now.addingTimeInterval(-3_600)
            status.configurationRevision = sameSettings ? settings.revision : UUID()
            status.blockedRevision = blocked ? settings.revision : nil
            status.cooldownUntil = limit.map { pass.now.addingTimeInterval($0) }
            status.nextDue = due.map { pass.now.addingTimeInterval($0) }
            try pass.leave(status)
            func runs(after wait: TimeInterval) async throws -> Bool {
                try await pass.coordinator(at: pass.now.addingTimeInterval(wait)).check().ending == .completed
            }

            let wait = status.scheduledDelay(configuration: settings, now: pass.now)
            #expect(try await runs(after: 0) == (wait == 1), "\(status)")
            if wait > 1 {
                #expect(try await !runs(after: wait - 1), "\(status)")
                #expect(try await runs(after: wait) == !blocked, "\(status)")
            }
        }
    }

    /// A Mac whose clock was ahead checks again as soon as the clock is right,
    /// not when it reaches the times saved while it was ahead.
    @Test(arguments: [false, true]) func clockSetBackDoesNotStopChecks(limited: Bool) async throws {
        let pass = try await PassHarness(); defer { pass.remove() }
        if limited { await pass.services.answer(one, with: HTTPResponse(data: Data(), status: 429, retryAfter: "600")) }
        _ = try await pass.coordinator().check()
        #expect(try (pass.store.status().cooldownUntil != nil) == limited)
        await pass.services.answer(one, with: nil)
        let corrected = pass.now.addingTimeInterval(-30 * 86_400)
        let result = try await pass.coordinator(at: corrected).check()
        #expect(result.ending == .completed && result.status.lastCheck == corrected)
        // The new times count as usual.
        #expect(try await pass.coordinator(at: corrected.addingTimeInterval(299)).check().ending == .skipped(.notDue))
    }

    @Test(arguments: [CredentialProblem.missing, .rejected])
    func credentialProblemWaitsForAManualCheckOrAnEdit(_ problem: CredentialProblem) async throws {
        var pass = try await PassHarness(); defer { pass.remove() }
        switch problem {
        case .missing: pass.token = { throw DDNSError.missingToken }
        case .rejected: await pass.services.answer(one, with: HTTPResponse(data: Data(), status: 401))
        }
        let result = try await pass.coordinator().check()
        // A retry soon can't fix the credentials, so the pass counts as completed.
        #expect(result.ending == .completed)
        let blocked = result.status
        let reason: DDNSError = problem == .missing ? .missingToken : .authentication
        #expect(blocked.blockedRevision == pass.configuration.revision)
        #expect(blocked.summary == .stopped(reason))
        #expect(blocked.outcomes.map(\.result) == (problem == .missing
            ? [.notCompleted(reason), .notCompleted(reason)] : [.failed(reason), .notCompleted(reason)]))

        // Scheduled checks stay blocked, even after the interval has passed.
        let later = pass.now.addingTimeInterval(3_600)
        #expect(try await pass.coordinator(at: later).check().ending == .skipped(.credentialBlock))
        // So does a network change's check, which can't mend a token.
        #expect(try await pass.coordinator(at: later).check(freshContext: true).ending == .skipped(.credentialBlock))
        #expect(try pass.store.status().lastCheck == pass.now)
        // A manual check tries again.
        _ = try await pass.coordinator(at: later).check(manual: true)
        #expect(try pass.store.status().lastCheck == later)
        // So does a scheduled check once the settings change.
        let edited = later.addingTimeInterval(60)
        try await pass.save(pass.configuration)
        _ = try await pass.coordinator(at: edited).check()
        #expect(try pass.store.status().lastCheck == edited)
    }

    /// The address service sees no token, so its refusal says nothing about one.
    /// Here its IPv6 host refuses: the IPv4 record is still updated, and the next
    /// scheduled check runs.
    @Test(arguments: [401, 403])
    func refusedAddressRequestDoesNotBlockTheToken(status: Int) async throws {
        let pass = try await PassHarness(); defer { pass.remove() }
        var configuration = pass.configuration; configuration.records[1].type = .AAAA
        try await pass.save(configuration)
        await pass.services.refuseDiscovery(at: "api6.ipify.org", with: HTTPResponse(data: Data(), status: status))
        let refused = try await pass.coordinator().check()
        #expect(refused.ending == .completed && refused.status.blockedRevision == nil)
        #expect(refused.status.outcomes.map(\.result) == [.updated, .failed(.http(status))])

        let later = pass.now.addingTimeInterval(301)
        #expect(try await pass.coordinator(at: later).check().status.lastCheck == later)
    }

    @Test(arguments: [ExecutorRole.helper, .app])
    func onlyTheOwnerChecks(role: ExecutorRole) async throws {
        let pass = try await PassHarness(); defer { pass.remove() }
        // Background updates are off, so the helper doesn't own them; the app
        // doesn't own them while the helper does.
        #expect(try await pass.coordinator(role: role, owns: role == .helper).check(manual: true).ending == .skipped(.notOwner))
        #expect(await pass.services.requests.isEmpty)
        #expect(try pass.store.status().lastCheck == nil)
    }

    /// A Keychain that couldn't be read once doesn't stop scheduled checks for
    /// good: the next one finds it unlocked, with no edit or manual check.
    @Test func lockedKeychainIsTriedAgain() async throws {
        var pass = try await PassHarness(); defer { pass.remove() }
        let locked = DDNSError.keychain(-25_308) // errSecInteractionNotAllowed
        pass.token = { throw locked }
        let stopped = try await pass.coordinator().check()
        #expect(stopped.ending == .completed && stopped.status.summary == .stopped(locked))
        #expect(await pass.services.requests.isEmpty)
        #expect(try await pass.coordinator(at: pass.now.addingTimeInterval(299)).check().ending == .skipped(.notDue))

        pass.token = { "fixture" }
        let later = pass.now.addingTimeInterval(301)
        #expect(try await pass.coordinator(at: later).check().status.summary == .allMatch)
    }

    @Test func rateLimitStopsThePassAndStartsACooldown() async throws {
        let pass = try await PassHarness(); defer { pass.remove() }
        await pass.services.answer(one, with: HTTPResponse(data: Data(), status: 429, retryAfter: "600"))
        let result = try await pass.coordinator().check()
        let status = result.status
        let cooldown = try #require(status.cooldownUntil)
        #expect(result.ending == .rateLimited(until: cooldown))
        #expect(cooldown > pass.now.addingTimeInterval(500))
        #expect(status.outcomes.map(\.result) == [.failed(.rateLimited(cooldown)), .notCompleted(.rateLimited(cooldown))])
        #expect(await pass.services.listedNames == [one])
        #expect(await pass.services.patches == 0)
        #expect(try await pass.coordinator().check(manual: true).ending == .coolingDown(until: cooldown))
        #expect(await pass.services.listedNames == [one])
    }

    /// The address service can set a limit too. That stops the pass before it asks
    /// Cloudflare anything, and holds the next check back like Cloudflare's own.
    @Test func addressServiceLimitStopsThePass() async throws {
        let pass = try await PassHarness(); defer { pass.remove() }
        await pass.services.refuseDiscovery(at: "api.ipify.org", with: HTTPResponse(data: Data(), status: 429, retryAfter: "600"))
        let result = try await pass.coordinator().check()
        let cooldown = try #require(result.status.cooldownUntil)
        #expect(result.ending == .rateLimited(until: cooldown))
        #expect(result.status.outcomes.map(\.result) == [.notCompleted(.rateLimited(cooldown)), .notCompleted(.rateLimited(cooldown))])
        #expect(await pass.services.listedNames.isEmpty)
        #expect(try await pass.coordinator().check(manual: true).ending == .coolingDown(until: cooldown))
    }

    @Test func aFailedRecordDoesNotStopTheNext() async throws {
        let pass = try await PassHarness(); defer { pass.remove() }
        await pass.services.remove(one)
        let result = try await pass.coordinator().check()
        #expect(result.ending == .completed)
        let status = result.status
        #expect(status.outcomes.map(\.result) == [.failed(.recordMissing), .updated])
        #expect(status.summary == .needAttention(failed: 1, of: 2))
        #expect(await pass.services.patches == 1)
    }

    /// A token can be limited to some of the user's zones. The records in the
    /// others are still updated, and the next scheduled check runs.
    @Test func refusedZoneDoesNotStopTheOthers() async throws {
        let pass = try await PassHarness(); defer { pass.remove() }
        var configuration = pass.configuration
        configuration.records[1].zoneID = String(repeating: "c", count: 32)
        configuration.records.append(record(name: "three.example.com")) // in the first record's zone
        try await pass.save(configuration)
        await pass.services.answer(one, with: HTTPResponse(data: Data(), status: 403))
        let result = try await pass.coordinator().check()
        #expect(result.ending == .completed && result.status.blockedRevision == nil)
        #expect(result.status.outcomes.map(\.result) == [.failed(.authentication), .updated, .failed(.authentication)])
        #expect(result.status.summary == .needAttention(failed: 2, of: 3))
        // The zone that refused isn't asked again in this pass.
        #expect(await pass.services.listedNames == [one, two])

        let later = pass.now.addingTimeInterval(301)
        #expect(try await pass.coordinator(at: later).check().status.lastCheck == later)
    }

    /// Once every zone has refused the token, only an edit or a manual check can help.
    @Test func tokenRefusedInEveryZoneStopsScheduledChecks() async throws {
        let pass = try await PassHarness(); defer { pass.remove() }
        var configuration = pass.configuration
        configuration.records[1].zoneID = String(repeating: "c", count: 32)
        configuration = try await pass.save(configuration)
        for name in [one, two] { await pass.services.answer(name, with: HTTPResponse(data: Data(), status: 401)) }
        let status = try await pass.coordinator().check().status
        #expect(status.summary == .stopped(.authentication) && status.blockedRevision == configuration.revision)
        #expect(status.outcomes.map(\.result) == [.failed(.authentication), .failed(.authentication)])
    }

    /// A zone whose only record has no address to write is still asked, so a
    /// rejected token stops scheduled checks there too. One that doesn't refuse
    /// the token keeps them going: its address may only be missing for now.
    @Test(arguments: [true, false])
    func zoneWithoutAnAddressIsStillAsked(_ refuses: Bool) async throws {
        let pass = try await PassHarness(); defer { pass.remove() }
        var configuration = pass.configuration
        configuration.records[1].zoneID = String(repeating: "c", count: 32)
        configuration.records[1].type = .AAAA // the fake address service has no IPv6 address
        configuration = try await pass.save(configuration)
        await pass.services.answer(one, with: HTTPResponse(data: Data(), status: 401))
        await pass.services.answer(two, with: refuses ? HTTPResponse(data: Data(), status: 401) : emptyList())
        let status = try await pass.coordinator().check().status
        #expect(await pass.services.listedNames == [one, two])
        #expect(status.blockedRevision == (refuses ? configuration.revision : nil))
        #expect(status.summary == (refuses ? .stopped(.authentication) : .needAttention(failed: 2, of: 2)))
        #expect(await pass.services.patches == 0)
    }

    @Test func eachConfirmedWriteIsSavedBeforeTheNextRecord() async throws {
        let pass = try await PassHarness(); defer { pass.remove() }
        let saved = Recorder<[RecordOutcome.Kind]>()
        let store = pass.store
        await pass.services.whenListing { name in
            if name == two { await saved.record(try store.status().outcomes.map(\.kind)) }
        }
        _ = try await pass.coordinator().check()
        #expect(await saved.values == [[.updated]])
    }

    /// While a pass runs, and after one that never ends, the saved status is the
    /// last finished check's, plus the writes confirmed since. A reader can't
    /// take the running pass for finished, and a host whose process exited
    /// midway isn't told to wait an interval for the records it didn't reach.
    @Test func unfinishedPassIsNotSavedAsAFinishedOne() async throws {
        let pass = try await PassHarness(); defer { pass.remove() }
        await pass.services.change(one, to: "1.1.1.1"); await pass.services.change(two, to: "1.1.1.1")
        let first = try await pass.coordinator().check().status
        #expect(first.summary == .allMatch && first.lastUpdate == nil)

        await pass.services.change(one, to: "8.8.8.8")
        let midway = Recorder<UpdateStatus>()
        let store = pass.store
        await pass.services.whenListing { name in
            if name == two { await midway.record(try store.status()) }
        }
        let later = pass.now.addingTimeInterval(301)
        let second = try await pass.coordinator(at: later).check().status
        #expect(second.runID != first.runID && second.lastCheck == later)

        let seen = try #require(await midway.values.first)
        #expect(seen.runID == first.runID && seen.lastCheck == first.lastCheck && seen.nextDue == first.nextDue)
        #expect(seen.outcomes.map(\.result) == [.updated, .unchanged])
        #expect(seen.lastUpdate == later)

        // The process exited there: the next one's scheduled check runs at once.
        try pass.leave(seen)
        #expect(try await pass.coordinator(at: later).check().ending == .completed)
    }

    /// A status that can't be saved doesn't change what happened to a record, or
    /// keep the next one from its update. If it still can't be saved when the
    /// pass ends, the check fails.
    @Test(arguments: [false, true]) func failedSaveIsNotARecordsFailure(lasts: Bool) async throws {
        let pass = try await PassHarness(); defer { pass.allowSaving(true); pass.remove() }
        await pass.services.whenListing { name in pass.allowSaving(name == two && !lasts) }
        if lasts {
            await #expect(throws: DDNSError.storage) { try await pass.coordinator().check() }
        } else {
            let status = try await pass.coordinator().check().status
            #expect(status.outcomes.map(\.result) == [.updated, .updated])
            #expect(status.summary == .allMatch)
        }
        #expect(await pass.services.patches == 2)
    }

    /// While its status can't be saved, a coordinator still keeps to the server's
    /// limit and the interval. Each check it holds back reports the problem, and
    /// the first one that can saves the status.
    @Test(arguments: [true, false]) func unsavedStatusStillHoldsChecksBack(limited: Bool) async throws {
        let pass = try await PassHarness(); defer { pass.allowSaving(true); pass.remove() }
        if limited { await pass.services.answer(one, with: HTTPResponse(data: Data(), status: 429, retryAfter: "600")) }
        let coordinator = pass.coordinator()
        pass.allowSaving(false)
        await #expect(throws: DDNSError.storage) { try await coordinator.check() }
        let sent = await pass.services.requests.count
        #expect(sent > 0)
        // Even a manual check waits for the server's limit.
        await #expect(throws: DDNSError.storage) { try await coordinator.check(manual: limited) }

        pass.allowSaving(true)
        let held = try await coordinator.check(manual: limited)
        let saved = try pass.store.status()
        if limited {
            let limit = try #require(saved.cooldownUntil)
            #expect(held.ending == .coolingDown(until: limit))
        } else {
            #expect(held.ending == .skipped(.notDue) && saved.summary == .allMatch)
        }
        #expect(saved.lastCheck == pass.now)
        #expect(await pass.services.requests.count == sent)
    }

    /// A limit that a token test couldn't save holds back the next check too.
    @Test func unsavedTokenTestLimitStillCounts() async throws {
        let pass = try await PassHarness(); defer { pass.allowSaving(true); pass.remove() }
        await pass.services.answer(one, with: HTTPResponse(data: Data(), status: 429, retryAfter: "600"))
        let coordinator = pass.coordinator()
        pass.allowSaving(false)
        await #expect(throws: DDNSError.storage) { try await coordinator.testToken() }
        await #expect(throws: DDNSError.storage) { try await coordinator.check(manual: true) }
        // It holds back another test as well, which says so.
        let held = await #expect(throws: DDNSError.self) { try await coordinator.testToken() }
        if case .rateLimited? = held {} else { Issue.record("Expected the limit, not \(String(describing: held))") }
        #expect(await pass.services.requests.count == 1)
    }

    /// The checks can move to the other process while a limit is unsaved. This one
    /// saves it as soon as it can, so it holds there too.
    @Test func unsavedLimitReachesTheOtherProcess() async throws {
        let pass = try await PassHarness(); defer { pass.allowSaving(true); pass.remove() }
        await pass.services.answer(one, with: HTTPResponse(data: Data(), status: 429, retryAfter: "600"))
        let ownership = Ownership()
        let coordinator = pass.coordinator(ownership: { await ownership.answer() })
        pass.allowSaving(false)
        await #expect(throws: DDNSError.storage) { try await coordinator.check() }
        pass.allowSaving(true)
        await ownership.lose(.underTheLock)
        #expect(try await coordinator.check().ending == .skipped(.notOwner))
        let limit = try #require(pass.store.status().cooldownUntil)
        #expect(try await pass.coordinator().check(manual: true).ending == .coolingDown(until: limit))
    }

    /// While the status can't be saved, a manual check that joins a held one still
    /// runs its own pass, though both report the problem.
    @Test func manualCheckRunsAfterJoiningAHeldOneThatCannotSave() async throws {
        let pass = try await PassHarness(); defer { pass.allowSaving(true); pass.remove() }
        let gate = OwnershipGate()
        let coordinator = pass.coordinator(ownership: { await gate.answer() })
        pass.allowSaving(false)
        await gate.open()
        await #expect(throws: DDNSError.storage) { try await coordinator.check() }
        #expect(await pass.services.discoveries == 1)

        await gate.close()
        let scheduled = Task { try await coordinator.check() }
        await gate.asked()
        let manual = await startCheck(on: coordinator, manual: true)
        await gate.open()
        await #expect(throws: DDNSError.storage) { try await scheduled.value }
        await #expect(throws: DDNSError.storage) { try await manual.value }
        #expect(await pass.services.discoveries == 2)
    }

    /// A status that this process couldn't save doesn't replace a newer one that
    /// another process saved since.
    @Test func newerStatusReplacesAnUnsavedOne() async throws {
        let pass = try await PassHarness(); defer { pass.allowSaving(true); pass.remove() }
        let coordinator = pass.coordinator()
        pass.allowSaving(false)
        await #expect(throws: DDNSError.storage) { try await coordinator.check() }
        pass.allowSaving(true)
        // The other process has its own coordinator, which knows of no unsaved status.
        let newer = try await pass.coordinator().check().status
        #expect(try await coordinator.check().ending == .skipped(.notDue))
        #expect(try pass.store.status().runID == newer.runID)
    }

    @Test func networkChangeStopsThePassBeforeAnyWrite() async throws {
        let pass = try await PassHarness(); defer { pass.remove() }
        let network = pass.network
        await pass.services.whenListing { _ in await network.change() }
        let result = try await pass.coordinator().check()
        #expect(result.ending == .interrupted)
        let status = result.status
        #expect(status.outcomes.map(\.result) == [.failed(.networkChanged), .notCompleted(.networkChanged)])
        #expect(await pass.services.listedNames == [one])
        #expect(await pass.services.patches == 0)
        #expect(status.blockedRevision == nil && status.cooldownUntil == nil)
    }

    @Test func cancellingAPassStopsItBeforeAnyWrite() async throws {
        let pass = try await PassHarness(); defer { pass.remove() }
        let (listing, started) = AsyncStream.makeStream(of: Void.self)
        await pass.services.whenListing { _ in
            started.yield()
            // Cloudflare doesn't answer until the pass is cancelled.
            try await Task.sleep(for: heldAnswer)
        }
        let coordinator = pass.coordinator()
        let check = Task { try await coordinator.check() }
        for await _ in listing { break }
        // cancel() returns once the pass has ended and saved its status.
        await coordinator.cancel()
        #expect(try await check.value.ending == .interrupted)
        #expect(try pass.store.status().outcomes.map(\.result) == [.notCompleted(.cancelled), .notCompleted(.cancelled)])
        #expect(await pass.services.patches == 0)
    }

    /// Settings that didn't change, as when the save that stopped a pass then
    /// failed, still get a check as soon as the host plans one, not an interval later.
    @Test func cancelledPassLeavesTheNextCheckDue() async throws {
        let pass = try await PassHarness(); defer { pass.remove() }
        let (listing, started) = AsyncStream.makeStream(of: Void.self)
        await pass.services.whenListing { _ in
            started.yield()
            try await Task.sleep(for: heldAnswer)
        }
        let coordinator = pass.coordinator()
        let check = Task { try await coordinator.check() }
        for await _ in listing { break }
        await coordinator.cancel()
        _ = try? await check.value
        #expect(try pass.store.status().summary == .stopped(.cancelled))

        await pass.services.whenListing { _ in }
        let next = try await coordinator.check()
        #expect(next.status.summary == .allMatch)
        #expect(await pass.services.discoveries == 2)
        // A pass that completed is followed by the interval, as before.
        #expect(next.status.nextDue == pass.now.addingTimeInterval(Double(pass.configuration.updateIntervalSeconds)))
    }

    /// A check asked for while a stopped pass is still ending, as when the network
    /// has just changed, runs its own pass. It doesn't report that it was cancelled.
    @Test func checkAfterACancellationRunsItsOwnPass() async throws {
        let pass = try await PassHarness(); defer { pass.remove() }
        let gate = OwnershipGate()
        let coordinator = pass.coordinator(ownership: { await gate.answer() })
        let stopped = Task { try await coordinator.check() }
        await gate.asked()
        let cancelling = await startCancelling(on: coordinator)
        let manual = await startCheck(on: coordinator, manual: true)
        await gate.open()
        await cancelling.value
        #expect(try await stopped.value.ending == .interrupted)
        #expect(try await manual.value.ending == .completed)
        #expect(await pass.services.discoveries == 1)
    }

    /// URLSession ends a cancelled request with `URLError.cancelled`, not
    /// `CancellationError`. On the last record, no later step notices the
    /// cancellation, so the pass must tell it from a failed connection.
    @Test func cancellingTheLastRequestInterruptsThePass() async throws {
        let pass = try await PassHarness(); defer { pass.remove() }
        let (listing, started) = AsyncStream.makeStream(of: Void.self)
        await pass.services.whenListing { name in
            guard name == two else { return }
            started.yield()
            do { try await Task.sleep(for: heldAnswer) } catch { throw URLError(.cancelled) }
        }
        let coordinator = pass.coordinator()
        let check = Task { try await coordinator.check() }
        for await _ in listing { break }
        await coordinator.cancel()
        _ = try? await check.value
        let status = try pass.store.status()
        #expect(status.summary == .stopped(.cancelled))
        #expect(status.outcomes.map(\.result) == [.updated, .notCompleted(.cancelled)])
    }

    /// The saved network choice reaches the network's own check, before a pass and
    /// each time during it. Without it, a pass would write DNS from any network.
    @Test func passFollowsTheSavedNetworkPolicy() async throws {
        let pass = try await PassHarness(); defer { pass.remove() }
        var configuration = pass.configuration
        configuration.networkPolicy = .designated(NetworkBinding(kind: .wifi, interface: "en0", routerHardwareAddress: "aa:bb:cc:dd:ee:ff"))
        configuration.records[1].type = .AAAA
        try await pass.save(configuration)
        _ = try await pass.coordinator().check()
        let expected = TestNetwork.Question(policy: configuration.networkPolicy, types: [.A, .AAAA])
        #expect(await pass.network.starts == [expected])
        let during = await pass.network.validations
        #expect(!during.isEmpty && during.allSatisfy { $0 == expected })
    }

    @Test func ineligibleNetworkMakesNoRequests() async throws {
        let pass = try await PassHarness(); defer { pass.remove() }
        await pass.network.pause()
        let result = try await pass.coordinator().check()
        // A retry soon can't make the network eligible; the observer reports when it changes.
        #expect(result.ending == .completed)
        let status = result.status
        #expect(await pass.services.requests.isEmpty)
        #expect(status.summary == .stopped(.paused(.offline)))
        #expect(status.outcomes.map(\.result) == [.notCompleted(.paused(.offline)), .notCompleted(.paused(.offline))])
        #expect(status.blockedRevision == nil)
    }

    /// A network that stops being eligible during a pass stops it too. That isn't
    /// a failure of each record left.
    @Test func ineligibleNetworkStopsARunningPass() async throws {
        let pass = try await PassHarness(); defer { pass.remove() }
        let network = pass.network
        await pass.services.whenListing { _ in await network.pause() }
        let status = try await pass.coordinator().check().status
        #expect(status.summary == .stopped(.paused(.offline)))
        #expect(status.outcomes.map(\.result) == [.failed(.paused(.offline)), .notCompleted(.paused(.offline))])
        #expect(await pass.services.patches == 0)
    }

    /// Codex-F2 on fahlman/Kite#19: a check from a task that was cancelled
    /// before it got here, such as one its scheduler replaced, starts no pass,
    /// so none begins after `cancel` has returned.
    @Test func cancelledCallerStartsNoPass() async throws {
        let pass = try await PassHarness(); defer { pass.remove() }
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
        let pass = try await PassHarness(); defer { pass.remove() }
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
        await timers.changeNetwork(scheduler)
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

    /// A scheduler given a coordinator runs it with no help from its host: an
    /// ordinary check keeps to the due date, a fresh or a manual one doesn't, each
    /// result reaches the host, and a network change stops the running pass.
    @MainActor @Test func schedulerRunsItsCoordinator() async throws {
        let pass = try await PassHarness(); defer { pass.remove() }
        let coordinator = pass.coordinator()
        let timers = SchedulerHarness(), scheduler = timers.makeScheduler(running: coordinator)
        defer { timers.close(scheduler) }
        // A completed pass makes the next check due in five minutes.
        _ = try await coordinator.check()

        scheduler.schedule(after: 1)
        #expect(await timers.next() == .waiting(1))
        timers.fire()
        #expect(await timers.next() == .waiting(SchedulerHarness.ordinaryDelay))
        #expect(timers.shown == [.skipped(.notDue)])

        await scheduler.networkChanged()
        #expect(await timers.next() == .waiting(1))
        timers.fire()
        // A fresh check that was skipped would leave the change pending.
        #expect(await timers.next() == .waiting(SchedulerHarness.ordinaryDelay))
        #expect(timers.shown == [.skipped(.notDue), .completed])
        #expect(!scheduler.changePending)

        await scheduler.checkNow()
        #expect(await timers.next() == .waiting(SchedulerHarness.ordinaryDelay))
        // Without this result, the check below would never reach Cloudflare.
        try #require(timers.shown == [.skipped(.notDue), .completed, .completed])

        // Cloudflare doesn't answer the next check until its pass is cancelled.
        let (listing, started) = AsyncStream.makeStream(of: Void.self)
        await pass.services.whenListing { _ in
            started.yield()
            try await Task.sleep(for: heldAnswer)
        }
        let manual = Task { await scheduler.checkNow() }
        for await _ in listing { break }
        await scheduler.networkChanged()
        // The pass had ended, and saved why, before that returned.
        #expect(try pass.store.status().summary == .stopped(.cancelled))
        await coordinator.cancel()
        await manual.value
        // The check was replaced, so its result isn't shown.
        #expect(timers.shown.count == 3)
    }

    /// A token test holds the run lock and reads every saved record, even one
    /// that's off. It does nothing else: it asks for no address, doesn't mind
    /// which network this is or who owns the checks, and changes neither DNS nor
    /// the saved status.
    @Test func tokenTestOnlyReadsTheRecords() async throws {
        let pass = try await PassHarness(); defer { pass.remove() }
        var configuration = pass.configuration; configuration.records[0].enabled = false
        try await pass.save(configuration)
        await pass.network.pause()
        let store = pass.store, locked = Recorder<Bool>()
        await pass.services.whenListing { _ in await locked.record((try? await store.withLock { _ in }) == nil) }
        #expect(try await pass.coordinator(owns: false).testToken() == 2)
        #expect(await pass.services.listedNames == [one, two])
        #expect(await pass.services.requests.count == 2)
        #expect(await locked.values == [true, true])
        let status = try store.status()
        #expect(status.lastCheck == nil && status.runID == nil && status.outcomes.isEmpty)
    }

    /// A server limit counts for token tests and checks alike: one that a test
    /// meets holds back the next check, and a saved one holds back a test.
    @Test func tokenTestKeepsTheServerLimit() async throws {
        let pass = try await PassHarness(); defer { pass.remove() }
        await pass.services.answer(one, with: HTTPResponse(data: Data(), status: 429, retryAfter: "600"))
        await #expect(throws: DDNSError.self) { try await pass.coordinator().testToken() }
        await pass.services.answer(one, with: nil)
        let limitEnds = try #require(pass.store.status().cooldownUntil)
        #expect(limitEnds > pass.now.addingTimeInterval(500))

        #expect(try await pass.coordinator().check(manual: true).ending == .coolingDown(until: limitEnds))
        await #expect(throws: DDNSError.rateLimited(limitEnds)) { try await pass.coordinator().testToken() }
        #expect(await pass.services.listedNames == [one])
        #expect(try await pass.coordinator(at: limitEnds).testToken() == 2)
    }

    /// A limit that a token test meets counts even if the clock was set back since
    /// the last check. The due date the later clock left still doesn't.
    @Test func tokenTestKeepsTheServerLimitAfterTheClockIsSetBack() async throws {
        let pass = try await PassHarness(); defer { pass.remove() }
        // A check ran while the clock was a day ahead.
        _ = try await pass.coordinator(at: pass.now.addingTimeInterval(86_400)).check()
        await pass.services.answer(one, with: HTTPResponse(data: Data(), status: 429, retryAfter: "600"))
        await #expect(throws: DDNSError.self) { try await pass.coordinator().testToken() }
        await pass.services.answer(one, with: nil)
        let limitEnds = try #require(pass.store.status().cooldownUntil)

        #expect(try await pass.coordinator().check(manual: true).ending == .coolingDown(until: limitEnds))
        #expect(try await pass.coordinator(at: limitEnds).check().ending == .completed)
    }

    /// What stops a token test reaches the host and isn't saved: whether checks
    /// stop for a rejected token stays the next check's decision.
    @Test func tokenTestReportsWhatStoppedIt() async throws {
        let pass = try await PassHarness(); defer { pass.remove() }
        await pass.services.answer(two, with: HTTPResponse(data: Data(), status: 401))
        await #expect(throws: DDNSError.authentication) { try await pass.coordinator().testToken() }
        #expect(try pass.store.status().blockedRevision == nil)

        // While a pass runs, a test asks nothing.
        try await pass.store.withLock { _ in
            await #expect(throws: DDNSError.busy) { try await pass.coordinator().testToken() }
        }
        #expect(await pass.services.listedNames == [one, two])
    }

    /// Cancelling a token test ends it as cancelled, though the transport reports
    /// a failed connection. Nothing is saved.
    @Test func cancelledTokenTestIsNotAFailedConnection() async throws {
        let pass = try await PassHarness(); defer { pass.remove() }
        let (listing, started) = AsyncStream.makeStream(of: Void.self)
        await pass.services.whenListing { _ in
            started.yield()
            do { try await Task.sleep(for: heldAnswer) } catch { throw URLError(.cancelled) }
        }
        let coordinator = pass.coordinator()
        let test = Task { try await coordinator.testToken() }
        for await _ in listing { break }
        test.cancel()
        await #expect(throws: CancellationError.self) { try await test.value }
        #expect(try pass.store.status().summary == .gettingStarted)
    }

    /// With no records, nothing tests the token, and the result says so.
    @Test func tokenTestWithNoRecordsReadsNone() async throws {
        let pass = try await PassHarness(saving: false); defer { pass.remove() }
        #expect(try await pass.coordinator().testToken() == 0)
        #expect(await pass.services.requests.isEmpty)
    }

    enum Hold: CaseIterable, Sendable { case nothing, credentialBlock, cooldown }

    /// Codex-F3 on fahlman/Kite#19: a manual check that comes while a scheduled
    /// pass waits to learn whether it owns the checks joins that pass. When the
    /// pass skips what a manual check may not skip, a credential block, the
    /// manual check still runs, once. A server cooldown holds both. When nothing
    /// holds the pass back, it answers both, and no second one runs.
    @Test(arguments: Hold.allCases)
    func manualCheckThatJoinsAPassGetsARealAnswer(_ hold: Hold) async throws {
        let pass = try await PassHarness(); defer { pass.remove() }
        var held = UpdateStatus()
        switch hold {
        case .nothing: break
        case .credentialBlock: held.blockedRevision = pass.configuration.revision
        case .cooldown: held.cooldownUntil = pass.now.addingTimeInterval(3_600)
        }
        try pass.leave(held)
        let gate = OwnershipGate()
        let coordinator = pass.coordinator(ownership: { await gate.answer() })
        let scheduled = Task { try await coordinator.check() }
        // The scheduled pass holds the lock and waits for its answer.
        await gate.asked()
        let manual = await startCheck(on: coordinator, manual: true)
        await gate.open()
        let first = try await scheduled.value.ending, second = try await manual.value.ending
        switch hold {
        case .nothing, .credentialBlock:
            let scheduledEnding: PassResult.Ending = hold == .nothing ? .completed : .skipped(.credentialBlock)
            #expect(first == scheduledEnding && second == .completed)
            // One pass ran: one discovery, and each record listed once.
            #expect(await pass.services.discoveries == 1)
            #expect(await pass.services.listedNames == [one, two])
        case .cooldown:
            let coolingDown = PassResult.Ending.coolingDown(until: pass.now.addingTimeInterval(3_600))
            #expect(first == coolingDown && second == coolingDown)
            #expect(await pass.services.requests.isEmpty)
        }
    }

    /// Codex-F4 on fahlman/Kite#19: while the server's saved limit holds, the
    /// network changes every ten seconds. The first change's fresh check reads
    /// the limit and sends nothing, and the later changes wait for it to end
    /// without a check. The retry comes when the limit ends, long before the
    /// next check is due: no discovery until then, and one then.
    @MainActor @Test func savedLimitIsRetriedWhenItEnds() async throws {
        let pass = try await PassHarness(); defer { pass.remove() }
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
        try pass.leave(limited)
        let discoveries = await pass.services.discoveries

        await timers.changeNetwork(scheduler)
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
        let pass = try await PassHarness(); defer { pass.remove() }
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

        await timers.changeNetwork(scheduler)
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
        let pass = try await PassHarness(); defer { pass.remove() }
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
                    app.helperEnabled = false
                    return .delegated
                }
                return .checked(try await coordinator.check(manual: manual, freshContext: fresh))
            },
            delay: { outcome in
                CheckScheduler.appDelay(after: outcome, helperEnabled: app.helperEnabled, now: pass.now)
            },
            cancelPass: { await coordinator.cancel() })
        defer { timers.close(scheduler) }
        switch handback {
        case .beforeTheReply: app.helperEnabled = true
        case .afterAnOwnershipSkip: app.helperHasNextQuestion = true
        }

        await timers.changeNetwork(scheduler)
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

    /// What stood in the way of the new configuration's first pass, besides the
    /// lock: the old configuration's next check was due in six hours, or was
    /// overdue, or a server limit the old configuration met holds checks for ten
    /// minutes, or the helper has the checks for a moment.
    enum AfterASave: CaseIterable, Sendable { case dueLater, overdue, coolingDown, helperHasTheChecks }

    /// Codex-F5 on fahlman/Kite#19: a save replaced configuration A with B, and
    /// the status is still A's. While another process holds the lock,
    /// each of the app's checks fails, sends nothing and retries in 30 seconds,
    /// rather than at A's due date or every second. Once the lock is free, B's
    /// pass runs as soon as the coordinator allows: at once, when the server's
    /// limit ends rather than at A's due date, or once the checks are back.
    /// Then B's own interval follows.
    @MainActor @Test(arguments: AfterASave.allCases)
    func checksAfterASaveDontWaitForTheOldSchedule(_ path: AfterASave) async throws {
        let pass = try await PassHarness(); defer { pass.remove() }
        var old = UpdateStatus()
        old.configurationRevision = pass.configuration.revision
        old.nextDue = pass.now.addingTimeInterval(path == .overdue ? -60 : 6 * 3_600)
        let limitEnds = pass.now.addingTimeInterval(600)
        if path == .coolingDown { old.cooldownUntil = limitEnds }
        try pass.leave(old)
        let saved = try await pass.save(pass.configuration)
        let app = AppSide()
        let timers = SchedulerHarness(startingAt: pass.now)
        let scheduler = pass.makeScheduler(for: .app, on: timers, ownership: { await app.ownsChecks() })
        defer { timers.close(scheduler) }

        // The helper, or another copy of the app, holds the lock.
        try await pass.store.withLock { _ in
            scheduler.schedule(after: 1)  // The save ends.
            #expect(await timers.next() == .waiting(1))
            for _ in 1...2 {
                timers.fire()
                #expect(await timers.next() == .checking(manual: false, fresh: false))
                #expect(await timers.next() == .waiting(CheckScheduler.pendingRetry))
            }
        }
        #expect(await pass.services.requests.isEmpty)

        if path == .helperHasTheChecks { app.helperHasNextQuestion = true }
        timers.fire()
        #expect(await timers.next() == .checking(manual: false, fresh: false))
        switch path {
        case .dueLater, .overdue: break
        case .coolingDown, .helperHasTheChecks:
            // No request during the limit, and none while the helper has the checks.
            let wait = path == .coolingDown ? limitEnds.timeIntervalSince(timers.now) : CheckScheduler.handbackWindow
            #expect(await timers.next() == .waiting(wait))
            #expect(await pass.services.requests.isEmpty)
            timers.fire()
            #expect(await timers.next() == .checking(manual: false, fresh: false))
        }
        #expect(await timers.next() == .waiting(Double(saved.updateIntervalSeconds)))
        #expect(await pass.services.discoveries == 1)
        #expect(try pass.store.status().configurationRevision == saved.revision)
    }

    enum CheckHost: CaseIterable, Sendable { case app, helper }

    /// Codex-F6 on fahlman/Kite#19: settings A, checked every six hours, meet a
    /// ten-minute server limit. Almost a minute in, without a network change, a
    /// save replaces them with B, and the app restarts its checks, or reloads
    /// the helper. Under that host's own delay rule, the check a second later
    /// reads the limit and sends nothing, and the next comes when the limit
    /// ends, 540 seconds later. B's pass runs then, and B's interval follows.
    /// Had the settings stayed A, that check would wait for A's due date.
    @MainActor @Test(arguments: CheckHost.allCases, [true, false])
    func limitHeldCheckAfterASaveWaitsOnlyForTheLimit(_ host: CheckHost, saved: Bool) async throws {
        let pass = try await PassHarness(); defer { pass.remove() }
        var a = pass.configuration
        a.updateIntervalSeconds = 21_600; a.backgroundUpdatesRequested = true
        try await pass.save(a)
        await pass.services.answer(one, with: HTTPResponse(data: Data(), status: 429, retryAfter: "600"))
        _ = try await pass.coordinator().check()
        await pass.services.answer(one, with: nil)
        let limited = try pass.store.status()
        let limitEnds = try #require(limited.cooldownUntil), aDue = try #require(limited.nextDue)
        #expect(aDue > limitEnds)
        var b = a; b.updateIntervalSeconds = 300
        if saved { b = try await pass.save(b) }
        let discoveries = await pass.services.discoveries
        // The save comes 541 seconds before the limit ends.
        let timers = SchedulerHarness(startingAt: limitEnds.addingTimeInterval(-541))
        let scheduler = pass.makeScheduler(for: host, on: timers)
        defer { timers.close(scheduler) }

        switch host {
        case .app: scheduler.schedule(after: 1)  // The save ends.
        case .helper:
            await scheduler.interrupt(checkAfter: 1)  // The app's save reloads the helper.
            #expect(await timers.next() == .cancellingPass)
        }
        #expect(await timers.next() == .waiting(1))
        timers.fire()
        #expect(await timers.next() == .checking(manual: false, fresh: false))
        guard saved else {
            #expect(await timers.next() == .waiting(aDue.timeIntervalSince(timers.now)))
            #expect(await pass.services.discoveries == discoveries)
            return
        }
        #expect(await timers.next() == .waiting(540))
        #expect(await pass.services.discoveries == discoveries)
        timers.fire()
        #expect(await timers.next() == .checking(manual: false, fresh: false))
        #expect(await timers.next() == .waiting(Double(b.updateIntervalSeconds)))
        #expect(await pass.services.discoveries == discoveries + 1)
        #expect(try pass.store.status().configurationRevision == b.revision)
    }

    /// Codex-F6 on fahlman/Kite#19: background updates are off, so the helper
    /// doesn't have the checks, and the status it reads is for older settings
    /// and overdue. Its checks come an interval apart rather than every five
    /// seconds, and send nothing. When the app's save turns background updates
    /// back on, its reload brings a prompt check, and the pass runs.
    @MainActor @Test func helperWithoutTheChecksWaitsQuietlyUntilReloaded() async throws {
        let pass = try await PassHarness(); defer { pass.remove() }
        var old = UpdateStatus()
        old.configurationRevision = pass.configuration.revision
        old.nextDue = pass.now.addingTimeInterval(-60)
        try pass.leave(old)
        var off = pass.configuration; off.backgroundUpdatesRequested = false
        try await pass.save(off)
        let timers = SchedulerHarness(startingAt: pass.now)
        let scheduler = pass.makeScheduler(for: .helper, on: timers)
        defer { timers.close(scheduler) }

        scheduler.schedule(after: 1)  // The helper starts.
        #expect(await timers.next() == .waiting(1))
        for _ in 1...2 {
            timers.fire()
            #expect(await timers.next() == .checking(manual: false, fresh: false))
            #expect(await timers.next() == .waiting(Double(off.updateIntervalSeconds)))
        }
        #expect(await pass.services.requests.isEmpty)

        var on = off; on.backgroundUpdatesRequested = true
        try await pass.save(on)
        await scheduler.interrupt(checkAfter: 1)  // The app's save reloads the helper.
        #expect(await timers.next() == .cancellingPass)
        #expect(await timers.next() == .waiting(1))
        timers.fire()
        #expect(await timers.next() == .checking(manual: false, fresh: false))
        #expect(await timers.next() == .waiting(Double(on.updateIntervalSeconds)))
        #expect(await pass.services.discoveries == 1)
    }

    /// Codex-F7 on fahlman/Kite#19: a new installation has saved no settings.
    /// The app's checks pass over no records an ordinary interval apart, with no
    /// request, rather than every second. The first real save brings a prompt
    /// check, and its pass runs.
    @MainActor @Test func newInstallationChecksAnIntervalApartUntilItsFirstSave() async throws {
        let pass = try await PassHarness(saving: false); defer { pass.remove() }
        let timers = SchedulerHarness(startingAt: pass.now)
        let scheduler = pass.makeScheduler(for: .app, on: timers)
        defer { timers.close(scheduler) }

        scheduler.schedule(after: 1)  // The app starts.
        #expect(await timers.next() == .waiting(1))
        for _ in 1...2 {
            timers.fire()
            #expect(await timers.next() == .checking(manual: false, fresh: false))
            #expect(await timers.next() == .waiting(Double(Configuration().updateIntervalSeconds)))
        }
        #expect(await pass.services.requests.isEmpty)

        let saved = try await pass.save(pass.configuration)
        scheduler.schedule(after: 1)  // The first save ends.
        #expect(await timers.next() == .waiting(1))
        timers.fire()
        #expect(await timers.next() == .checking(manual: false, fresh: false))
        #expect(await timers.next() == .waiting(Double(saved.updateIntervalSeconds)))
        #expect(await pass.services.discoveries == 1)
        #expect(try pass.store.status().configurationRevision == saved.revision)
    }

    /// Codex-F6 on fahlman/Kite#19: settings A's status is saved, with a
    /// six-hour due date and a ten-minute server limit, and then B is saved.
    /// Each host's rule judges each check by the settings that check read under
    /// the lock, not by any copy the host holds. So the first check waits only
    /// for the limit. While B can't be read, each check fails and retries in 30
    /// seconds, with no request; this is the helper's failure path too. Once B
    /// is read again its pass runs, and a prompt check before B's due date
    /// waits for that date rather than the host's minimum.
    @MainActor @Test(arguments: CheckHost.allCases)
    func checksJudgeTheSettingsTheyRead(_ host: CheckHost) async throws {
        let pass = try await PassHarness(); defer { pass.remove() }
        var a = UpdateStatus()
        a.configurationRevision = pass.configuration.revision
        a.nextDue = pass.now.addingTimeInterval(21_600)
        let limitEnds = pass.now.addingTimeInterval(600)
        a.cooldownUntil = limitEnds
        try pass.leave(a)
        // The helper has the checks only while the settings ask for background updates.
        var b = pass.configuration; b.backgroundUpdatesRequested = host == .helper
        try await pass.save(b)
        let timers = SchedulerHarness(startingAt: pass.now)
        let scheduler = pass.makeScheduler(for: host, on: timers)
        defer { timers.close(scheduler) }
        // A prompt check: the app plans one after a save or a token test, and
        // the app's request to reload brings one in the helper.
        func checkSoon() async {
            switch host {
            case .app: scheduler.schedule(after: 1)
            case .helper:
                await scheduler.interrupt(checkAfter: 1)
                #expect(await timers.next() == .cancellingPass)
            }
            #expect(await timers.next() == .waiting(1))
        }

        await checkSoon()  // The save ends.
        timers.fire()
        #expect(await timers.next() == .checking(manual: false, fresh: false))
        #expect(await timers.next() == .waiting(limitEnds.timeIntervalSince(timers.now)))

        let file = pass.store.directory.appending(path: "Configuration.plist")
        let readable = try Data(contentsOf: file)
        try Data("not settings".utf8).write(to: file)
        for _ in 1...2 {
            timers.fire()
            #expect(await timers.next() == .checking(manual: false, fresh: false))
            #expect(await timers.next() == .waiting(CheckScheduler.pendingRetry))
        }
        #expect(await pass.services.requests.isEmpty)
        try readable.write(to: file)
        timers.fire()
        #expect(await timers.next() == .checking(manual: false, fresh: false))
        #expect(await timers.next() == .waiting(Double(b.updateIntervalSeconds)))
        #expect(await pass.services.discoveries == 1)

        await checkSoon()
        timers.fire()
        #expect(await timers.next() == .checking(manual: false, fresh: false))
        let due = try #require(pass.store.status().nextDue)
        #expect(due.timeIntervalSince(timers.now) > 290)
        #expect(await timers.next() == .waiting(due.timeIntervalSince(timers.now)))
        #expect(await pass.services.discoveries == 1)
    }
}

private let one = "one.example.com"
private let two = "two.example.com"
/// How long a server that waits for its request to be cancelled holds its answer.
/// If nothing cancels it, the test goes on after this and fails; it doesn't hang.
private let heldAnswer = Duration.seconds(30)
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
    let store: SharedStore
    let configuration: Configuration
    let services = FakeServices(names: [one, two])
    let network = TestNetwork()
    let now = Date()
    var token: @Sendable () throws -> String = { "fixture" }

    /// - Parameter saving: whether the store starts with the records saved, or
    ///   with no settings at all, as on a new installation. `configuration`
    ///   holds the records either way.
    init(saving: Bool = true) async throws {
        store = try SharedStore.temporary()
        var configuration = Configuration()
        configuration.records = [record(name: one), record(name: two)]
        if saving { configuration = try await store.withLock { try $0.save(configuration) } }
        self.configuration = configuration
    }
    /// A scheduler that runs this harness's passes on `timers`' clock by the rules
    /// of one of Kite's processes: the app while the helper is off, or the helper,
    /// which never waits less than five seconds.
    @MainActor
    func makeScheduler(for host: UpdateCoordinatorTests.CheckHost, on timers: SchedulerHarness,
                       ownership: @escaping @Sendable () async -> Bool = { true }) -> CheckScheduler {
        timers.makeScheduler(
            minimumDelay: host == .app ? 1 : 5,
            check: { manual, fresh in
                .checked(try await coordinator(role: host == .app ? .app : .helper, ownership: ownership, at: timers.now)
                    .check(manual: manual, freshContext: fresh))
            },
            delay: { outcome in
                switch host {
                case .app: CheckScheduler.appDelay(after: outcome, helperEnabled: false, now: timers.now)
                case .helper: CheckScheduler.helperDelay(after: outcome, now: timers.now)
                }
            },
            cancelPass: {})
    }
    /// Saves `configuration` as a host does, and returns it with its new revision.
    @discardableResult
    func save(_ configuration: Configuration) async throws -> Configuration {
        try await store.withLock { try $0.save(configuration) }
    }
    /// Leaves `status` in the store, as if a pass had saved it.
    func leave(_ status: UpdateStatus) throws {
        let encoder = PropertyListEncoder(); encoder.outputFormat = .binary
        try encoder.encode(status).write(to: store.directory.appending(path: "Status.plist"))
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
    /// Lets the store save in its folder, or not, as when the disk is full.
    func allowSaving(_ allowed: Bool) {
        try? FileManager.default.setAttributes([.posixPermissions: allowed ? 0o700 : 0o500], ofItemAtPath: store.directory.path)
    }
    func remove() { store.remove() }
}

/// Stands in for ipify, which reports 1.1.1.1, and Cloudflare, where each record
/// exists once with the address 8.8.8.8 until a PATCH changes it.
private actor FakeServices: HTTPTransport {
    private(set) var requests: [URLRequest] = []
    private(set) var listedNames: [String] = []
    private var contents: [String: String]
    private var answers: [String: HTTPResponse] = [:]
    private var refusals: [String: HTTPResponse] = [:]
    private var onListing: (@Sendable (String) async throws -> Void)?

    init(names: [String]) { contents = Dictionary(uniqueKeysWithValues: names.map { ($0, "8.8.8.8") }) }
    var patches: Int { requests.filter { $0.httpMethod == "PATCH" }.count }
    /// Requests for the address, to ipify.
    var discoveries: Int { requests.filter { $0.url?.host() != "api.cloudflare.com" }.count }
    func remove(_ name: String) { contents[name] = nil }
    /// Points a record at `address`, as someone else's edit would.
    func change(_ name: String, to address: String) { contents[name] = address }
    /// Answers Cloudflare's listing for `name` with `response` instead, or as
    /// usual again if it's nil.
    func answer(_ name: String, with response: HTTPResponse?) { answers[name] = response }
    /// Answers requests for the address at one of ipify's hosts with `response`.
    func refuseDiscovery(at host: String, with response: HTTPResponse) { refusals[host] = response }
    /// Runs `action` whenever Cloudflare is asked to list a record, before it answers.
    func whenListing(_ action: @escaping @Sendable (String) async throws -> Void) { onListing = action }

    func send(_ request: URLRequest, limit: Int) async throws -> HTTPResponse {
        requests.append(request)
        guard let url = request.url, url.host() == "api.cloudflare.com" else {
            return refusals[request.url?.host() ?? ""] ?? HTTPResponse(data: Data("1.1.1.1\n".utf8))
        }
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
    struct Question: Equatable, Sendable { var policy: NetworkPolicy; var types: Set<RecordType> }
    /// What passes asked at their start, and during them.
    private(set) var starts: [Question] = [], validations: [Question] = []
    private let generation = UUID()
    private var paused = false
    private var changed = false
    func pause() { paused = true }
    func change() { changed = true }
    func context(policy: NetworkPolicy, types: Set<RecordType>) throws -> UUID {
        starts.append(Question(policy: policy, types: types))
        if paused { throw DDNSError.paused(.offline) }
        return generation
    }
    func validate(_ expected: UUID, policy: NetworkPolicy, types: Set<RecordType>) throws {
        validations.append(Question(policy: policy, types: types))
        if changed || expected != generation { throw DDNSError.networkChanged }
        if paused { throw DDNSError.paused(.offline) }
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
/// Starts stopping the running pass in the same way: when this returns, the pass is
/// cancelled, but it may not have ended.
private func startCancelling(on coordinator: isolated UpdateCoordinator) -> Task<Void, Never> {
    Task.immediate { await coordinator.cancel() }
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

/// What the app's check and delay rule read: whether the helper is enabled. The
/// helper can also have the checks for just the coordinator's next ownership
/// question, as when approval comes and goes during the app's own check.
@MainActor private final class AppSide {
    var helperEnabled = false
    var helperHasNextQuestion = false
    func ownsChecks() -> Bool {
        if helperHasNextQuestion { helperHasNextQuestion = false; return false }
        return !helperEnabled
    }
}

/// Holds each ownership question until the test opens the gate, then answers
/// yes to every one until the test closes it.
private actor OwnershipGate {
    private var isOpen = false
    private var held: [CheckedContinuation<Void, Never>] = []
    private let (questions, question) = AsyncStream.makeStream(of: Void.self)
    func answer() async -> Bool {
        if !isOpen {
            question.yield()
            await withCheckedContinuation { held.append($0) }
        }
        return true
    }
    /// Returns once a question waits at the closed gate, or if the test runs out
    /// of time first.
    func asked() async {
        for await _ in questions { break }
    }
    func close() { isOpen = false }
    func open() {
        isOpen = true
        for question in held { question.resume() }
        held = []
    }
}
