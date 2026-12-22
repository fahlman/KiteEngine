import Foundation
import Testing
import KiteEngine

/// The scheduling rules the app and the helper share, with the clock and the
/// pass replaced, so each test decides when a planned check starts and how it
/// ends. Each case is one of the paths in fahlman/Kite#18 that lost a network
/// change, or one that Codex's review of #19 found (Codex-F1, F2 and F4).
@MainActor @Suite(.timeLimit(.minutes(1)))
struct CheckSchedulerTests {
    /// App path 1: a change heard during a save is checked fresh once the save
    /// ends, even if the save failed and the configuration didn't change.
    @Test func changeDuringSaveIsCheckedFreshAfterIt() async {
        let harness = SchedulerHarness(), scheduler = harness.makeScheduler()
        defer { harness.close(scheduler) }
        scheduler.stop()  // The save starts.
        await scheduler.networkChanged()
        #expect(await harness.next() == .cancellingPass)
        #expect(await harness.next() == .waiting(1))
        // The check comes during the save, which holds the lock.
        harness.fire()
        #expect(await harness.next() == .checking(manual: false, fresh: true))
        harness.failCheck(DDNSError.busy)
        #expect(await harness.next() == .waiting(CheckScheduler.pendingRetry))
        scheduler.schedule(after: 1)  // The save ends.
        #expect(await harness.next() == .waiting(1))
        harness.fire()
        #expect(await harness.next() == .checking(manual: false, fresh: true))
        harness.finishCheck(checked(.completed))
        #expect(await harness.next() == .waiting(SchedulerHarness.ordinaryDelay))
        #expect(!scheduler.changePending)
    }

    /// Helper path: the app's cancel before a save keeps its five seconds and
    /// keeps the change pending, so a failed save, which sends no reload,
    /// can't turn the change's check into an ordinary one.
    @Test func helperCancelKeepsTheChangePending() async {
        let harness = SchedulerHarness(), scheduler = harness.makeScheduler()
        defer { harness.close(scheduler) }
        await scheduler.networkChanged()
        #expect(await harness.next() == .cancellingPass)
        #expect(await harness.next() == .waiting(1))
        await scheduler.interrupt(checkAfter: 5)
        #expect(await harness.next() == .cancellingPass)
        #expect(await harness.next() == .waiting(5))
        harness.fire()
        #expect(await harness.next() == .checking(manual: false, fresh: true))
    }

    /// Releasing a scheduler ends its planned wait, which could last a day.
    @Test func releasedSchedulerEndsItsWait() async {
        let (starts, started) = AsyncStream.makeStream(of: Void.self)
        let (ends, ended) = AsyncStream.makeStream(of: Bool.self)
        var scheduler: CheckScheduler? = CheckScheduler(
            check: { _, _ in .delegated }, delay: { _ in 60 }, cancelPass: {},
            sleep: { _ in
                started.yield()
                // If nothing cancels the wait, it ends by itself, and the test fails.
                do { try await Task.sleep(for: .seconds(20)) } catch { ended.yield(true); throw error }
                ended.yield(false)
            })
        scheduler?.schedule(after: 60)
        for await _ in starts { break }
        scheduler = nil
        for await cancelled in ends { #expect(cancelled); break }
    }

    enum Unfinished: CaseIterable, Sendable { case thrown, interrupted }

    /// App path 2 and the helper's: a fresh check that fails, or whose pass
    /// stopped before it finished, keeps the change pending and retries soon.
    @Test(arguments: Unfinished.allCases)
    func unfinishedFreshCheckRetriesFresh(_ unfinished: Unfinished) async {
        let harness = SchedulerHarness(), scheduler = harness.makeScheduler()
        defer { harness.close(scheduler) }
        await harness.changeNetwork(scheduler)
        switch unfinished {
        case .thrown: harness.failCheck(DDNSError.timeout)
        case .interrupted: harness.finishCheck(checked(.interrupted, SchedulerHarness.cancelled))
        }
        #expect(await harness.next() == .waiting(CheckScheduler.pendingRetry))
        #expect(scheduler.changePending)
        harness.fire()
        #expect(await harness.next() == .checking(manual: false, fresh: true))
        harness.finishCheck(checked(.completed))
        #expect(await harness.next() == .waiting(SchedulerHarness.ordinaryDelay))
        harness.fire()
        #expect(await harness.next() == .checking(manual: false, fresh: false))
    }

    enum NoPassHere: CaseIterable, Sendable { case delegated, skipped }

    /// Codex-F1: while the other process runs the checks, or when the
    /// coordinator ran no pass because they had moved there or a credential
    /// block held this one back, the change stays pending, so this process's
    /// next check of its own is fresh. It waits as long as the host says, so
    /// neither the other process's turn nor a credential block is polled.
    @Test(arguments: NoPassHere.allCases)
    func checkWithoutAPassHereLeavesTheChangePending(_ reason: NoPassHere) async {
        let harness = SchedulerHarness(), scheduler = harness.makeScheduler()
        defer { harness.close(scheduler) }
        await harness.changeNetwork(scheduler)
        harness.finishCheck(reason == .delegated ? .delegated : checked(.skipped(.credentialBlock)))
        #expect(await harness.next() == .waiting(SchedulerHarness.ordinaryDelay))
        #expect(scheduler.changePending)
        harness.fire()
        #expect(await harness.next() == .checking(manual: false, fresh: true))
    }

    /// With no change pending, a failed check waits as long as its host says.
    @Test func failedOrdinaryCheckUsesTheHostDelay() async {
        let harness = SchedulerHarness(), scheduler = harness.makeScheduler()
        defer { harness.close(scheduler) }
        scheduler.schedule(after: 1)
        #expect(await harness.next() == .waiting(1))
        harness.fire()
        #expect(await harness.next() == .checking(manual: false, fresh: false))
        harness.failCheck(DDNSError.busy)
        #expect(await harness.next() == .waiting(SchedulerHarness.failureDelay))
    }

    enum Request: CaseIterable, Sendable { case networkChange, helperCancel, helperReload }

    /// App path 3 and the helper's: when a newer request cancels a running
    /// check, the request plans what comes next. The cancelled check's late
    /// result plans nothing, so it can't replace the fresh check or shorten the
    /// helper's five seconds.
    @Test(arguments: Request.allCases)
    func cancelledCheckDoesNotReplaceTheNewerPlan(_ request: Request) async {
        let harness = SchedulerHarness(), scheduler = harness.makeScheduler()
        defer { harness.close(scheduler) }
        scheduler.schedule(after: 1)
        #expect(await harness.next() == .waiting(1))
        harness.fire()
        #expect(await harness.next() == .checking(manual: false, fresh: false))
        let wait: TimeInterval
        switch request {
        case .networkChange: await scheduler.networkChanged(); wait = 1
        case .helperCancel: await scheduler.interrupt(checkAfter: 5); wait = 5
        case .helperReload: await scheduler.interrupt(checkAfter: 1); wait = 1
        }
        #expect(await harness.next() == .cancellingPass)
        // Had the cancelled check planned anything, an extra wait would come
        // before the check: ahead of this one, or replacing it after it.
        #expect(await harness.next() == .waiting(wait))
        harness.fire()
        #expect(await harness.next() == .checking(manual: false, fresh: request == .networkChange))
    }

    /// App path 4 and the helper's manual check: a newer check replaces the
    /// running one rather than being dropped, and only the newer one's result
    /// decides what comes next or could be shown. The replaced check's result
    /// comes first, as it does from the coordinator, where the manual check joins
    /// the running pass.
    @Test func manualCheckReplacesTheRunningOne() async {
        let harness = SchedulerHarness(), scheduler = harness.makeScheduler()
        defer { harness.close(scheduler) }
        await harness.changeNetwork(scheduler)
        let manual = Task { await scheduler.checkNow() }
        #expect(await harness.next() == .checking(manual: true, fresh: true))
        // Had the replaced check's result settled the change or planned a
        // check, the retry below would come later, or be an ordinary check.
        harness.finishCheck(checked(.completed))
        // The manual check fails, so the change stays pending.
        harness.failCheck(DDNSError.busy)
        await manual.value
        #expect(harness.shown.isEmpty)
        #expect(await harness.next() == .waiting(CheckScheduler.pendingRetry))
        harness.fire()
        #expect(await harness.next() == .checking(manual: false, fresh: true))
        harness.failCheck(DDNSError.busy)
        #expect(await harness.next() == .waiting(CheckScheduler.pendingRetry))
        #expect(scheduler.changePending)
    }

    /// A request the host makes when it's shown a result decides what comes next,
    /// and the pass that result is from still settles the network change.
    @Test func requestMadeWhileShowingAResultPlansTheNextCheck() async {
        let harness = SchedulerHarness(), scheduler = harness.makeScheduler()
        defer { harness.close(scheduler) }
        harness.whenShown = { [weak scheduler] in scheduler?.schedule(after: 7) }
        await harness.changeNetwork(scheduler)
        harness.finishCheck(checked(.completed))
        // Had the check still planned its own next one, that wait would come here.
        #expect(await harness.next() == .waiting(7))
        #expect(harness.shown == [.completed])
        #expect(!scheduler.changePending)
    }

    /// A server cooldown keeps the change pending, and its check comes when the
    /// cooldown ends rather than at the next due date.
    @Test func cooldownKeepsTheChangePendingUntilItEnds() async {
        let harness = SchedulerHarness(), scheduler = harness.makeScheduler()
        defer { harness.close(scheduler) }
        await harness.changeNetwork(scheduler)
        harness.finishCheck(checked(.coolingDown(until: harness.now.addingTimeInterval(600))))
        #expect(await harness.next() == .waiting(600))
        #expect(scheduler.changePending)
        harness.fire()
        #expect(await harness.next() == .checking(manual: false, fresh: true))
    }

    /// Codex-F4: after a server limit, the first retry comes as soon as the
    /// server and the host allow. Each further limit doubles the wait, up to the
    /// host's own, and no retry comes before the server allows, however short or
    /// long its limits. Once a pass completes, a later limit gets a prompt retry
    /// again.
    @Test func repeatedLimitsBackOff() async {
        let harness = SchedulerHarness(), scheduler = harness.makeScheduler(minimumDelay: 5)
        defer { harness.close(scheduler) }
        await scheduler.networkChanged()
        #expect(await harness.next() == .cancellingPass)
        #expect(await harness.next() == .waiting(1))
        // Each check takes two seconds, and the server limits checks for this
        // long from the check's start, so its short limits end before the check does.
        let limits: [(seconds: TimeInterval, wait: TimeInterval)] = [
            (0, 5),  // A prompt retry, but not before the host allows.
            (1, 30), (1, 60),
            (600, 598),  // A long limit is waited out.
            (1, 240),
            (1, SchedulerHarness.ordinaryDelay),  // The backoff stops at the host's own wait.
        ]
        for limit in limits {
            harness.fire()
            #expect(await harness.next() == .checking(manual: false, fresh: true))
            let started = harness.now
            harness.advance(by: 2)
            harness.finishCheck(checked(.rateLimited(until: started.addingTimeInterval(limit.seconds))))
            #expect(await harness.next() == .waiting(limit.wait))
            #expect(scheduler.changePending)
        }
        harness.fire()
        #expect(await harness.next() == .checking(manual: false, fresh: true))
        harness.finishCheck(checked(.completed))
        #expect(await harness.next() == .waiting(SchedulerHarness.ordinaryDelay))
        #expect(!scheduler.changePending)
        await harness.changeNetwork(scheduler)
        harness.finishCheck(checked(.rateLimited(until: harness.now.addingTimeInterval(1))))
        #expect(await harness.next() == .waiting(5))
    }

    /// Codex-F4 on fahlman/Kite#19: while a pending change waits out a server
    /// limit, no automatic check starts before its retry time, however the wait
    /// is replaced. A saved limit holds checks until it ends, and reading it
    /// isn't a new limit. After a second limit, Kite's retry comes later than
    /// the server's: a path change once the server's limit has ended, and a
    /// save after it, start no check, and the one retry comes when Kite's wait
    /// ends. A newer limit the other process saved can move it later. A third
    /// limit, even one of no seconds, still doubles the wait.
    @Test func retryTimeHoldsEveryAutomaticCheck() async {
        let harness = SchedulerHarness(), scheduler = harness.makeScheduler()
        defer { harness.close(scheduler) }
        await harness.changeNetwork(scheduler)
        // The check reads a limit saved before the change, which ends in a minute.
        let end = harness.now.addingTimeInterval(60)
        harness.finishCheck(checked(.coolingDown(until: end)))
        #expect(await harness.next() == .waiting(60))
        // A path change, then a save that fails at once and plans its check.
        func pathChangeAndSave(after first: TimeInterval, then second: TimeInterval, holdUntil retry: Date) async {
            harness.advance(by: first)
            await scheduler.networkChanged()
            #expect(await harness.next() == .cancellingPass)
            #expect(await harness.next() == .waiting(retry.timeIntervalSince(harness.now)))
            harness.advance(by: second)
            scheduler.stop(); scheduler.schedule(after: 1)
            #expect(await harness.next() == .waiting(retry.timeIntervalSince(harness.now)))
        }
        await pathChangeAndSave(after: 10, then: 10, holdUntil: end)
        harness.fire()
        #expect(harness.now == end)
        #expect(await harness.next() == .checking(manual: false, fresh: true))
        // The server limits this pass for 20 seconds. Reading the saved limit
        // didn't count, so this first limit gets no back-off.
        harness.finishCheck(checked(.rateLimited(until: harness.now.addingTimeInterval(20))))
        #expect(await harness.next() == .waiting(20))
        harness.fire()
        #expect(await harness.next() == .checking(manual: false, fresh: true))
        // Another 20-second limit, the second: Kite waits 30 seconds.
        harness.finishCheck(checked(.rateLimited(until: harness.now.addingTimeInterval(20))))
        #expect(await harness.next() == .waiting(CheckScheduler.pendingRetry))
        let retry = harness.now.addingTimeInterval(CheckScheduler.pendingRetry)
        await pathChangeAndSave(after: 21, then: 4, holdUntil: retry)
        harness.fire()
        #expect(harness.now == retry)
        #expect(await harness.next() == .checking(manual: false, fresh: true))
        // The other process saved a newer 10-second limit, which this check reads.
        harness.finishCheck(checked(.coolingDown(until: harness.now.addingTimeInterval(10))))
        #expect(await harness.next() == .waiting(10))
        harness.fire()
        #expect(await harness.next() == .checking(manual: false, fresh: true))
        harness.finishCheck(checked(.rateLimited(until: harness.now)))
        #expect(await harness.next() == .waiting(2 * CheckScheduler.pendingRetry))
        #expect(scheduler.changePending)
    }

    enum AnotherOwner: CaseIterable { case delegated, ownershipSkip }

    /// Codex-F4 on fahlman/Kite#19: a retry time holds this process's own
    /// checks only. Once a check finds that another process has the checks,
    /// asking it for its status, or checking back for the checks' return, isn't
    /// held, and neither is the check a path change brings. The change stays
    /// pending.
    @Test(arguments: AnotherOwner.allCases)
    func checksThatFindAnotherOwnerAreNotHeld(_ found: AnotherOwner) async {
        let harness = SchedulerHarness(), scheduler = harness.makeScheduler()
        defer { harness.close(scheduler) }
        await harness.changeNetwork(scheduler)
        harness.finishCheck(checked(.coolingDown(until: harness.now.addingTimeInterval(600))))
        #expect(await harness.next() == .waiting(600))
        // A manual check finds that the helper has the checks now.
        let manual = Task { await scheduler.checkNow() }
        #expect(await harness.next() == .checking(manual: true, fresh: true))
        harness.finishCheck(found == .delegated ? .delegated : checked(.skipped(.notOwner)))
        await manual.value
        #expect(await harness.next() == .waiting(SchedulerHarness.ordinaryDelay))
        await scheduler.networkChanged()
        #expect(await harness.next() == .cancellingPass)
        #expect(await harness.next() == .waiting(1))
        #expect(scheduler.changePending)
    }

    /// Codex-F2: when two requests each wait for the pass to end, the newer one
    /// plans what comes next, even if its wait ends first.
    @Test func newerRequestPlansWhicheverCancellationEndsFirst() async {
        let harness = SchedulerHarness(holdingCancellations: true), scheduler = harness.makeScheduler()
        defer { harness.close(scheduler) }
        let change = Task { await scheduler.networkChanged() }
        #expect(await harness.next() == .cancellingPass)
        // The helper's cancel before a save comes next and asks for five seconds.
        let cancel = Task { await scheduler.interrupt(checkAfter: 5) }
        #expect(await harness.next() == .cancellingPass)
        harness.endCancellation(newest: true)
        #expect(await harness.next() == .waiting(5))
        harness.endCancellation()
        await change.value; await cancel.value
        // Had the older request planned its check, its wait would come next,
        // in place of this check.
        harness.fire()
        #expect(await harness.next() == .checking(manual: false, fresh: true))
    }

    /// Codex-F2: a stop that comes while an interruption waits for the pass to
    /// end holds. The interruption plans nothing after it.
    @Test func stopDuringCancellationHolds() async {
        let harness = SchedulerHarness(holdingCancellations: true), scheduler = harness.makeScheduler()
        defer { harness.close(scheduler) }
        let change = Task { await scheduler.networkChanged() }
        #expect(await harness.next() == .cancellingPass)
        scheduler.stop()  // A save starts.
        harness.endCancellation()
        await change.value
        // The save ends. Had the change planned its check during the save, that
        // check's wait would come first.
        scheduler.schedule(after: 2)
        #expect(await harness.next() == .waiting(2))
        harness.fire()
        #expect(await harness.next() == .checking(manual: false, fresh: true))
    }

    /// While the helper is enabled, the app looks again soon, whatever its own
    /// check left. Without the helper, it waits for the due date.
    @Test(arguments: [true, false]) func appChecksBackWhileTheHelperIsEnabled(enabled: Bool) {
        let now = Date(timeIntervalSinceReferenceDate: 1_000_000), configuration = Configuration()
        var status = UpdateStatus()
        status.lastCheck = now; status.nextDue = now.addingTimeInterval(300)
        status.configurationRevision = configuration.revision
        let outcome = CheckScheduler.Outcome.checked(PassResult(.completed, status: status, configuration: configuration))
        #expect(CheckScheduler.appDelay(after: outcome, helperEnabled: enabled, now: now)
                == (enabled ? CheckScheduler.handbackWindow : 300))
    }

    /// No single wait is longer than the longest update interval.
    @Test func plannedWaitIsCapped() async {
        let harness = SchedulerHarness(), scheduler = harness.makeScheduler()
        defer { harness.close(scheduler) }
        scheduler.schedule(after: 172_800)
        #expect(await harness.next() == .waiting(86_400))
    }

    /// Codex-F2: a planned check whose wait ends just as a newer request
    /// replaces it starts nothing, though its wait returned normally.
    @Test func replacedWakeStartsNoCheck() async {
        let harness = SchedulerHarness(), scheduler = harness.makeScheduler()
        defer { harness.close(scheduler) }
        scheduler.schedule(after: 1)
        #expect(await harness.next() == .waiting(1))
        harness.fire()  // The wait ends,
        scheduler.stop()  // just as a save starts.
        // The woken task goes on, as after a timer that had already fired.
        #expect(await harness.next() == .wokeAfterCancel)
        scheduler.schedule(after: 2)  // The save ends.
        // Had the woken check started, it would come before this wait.
        #expect(await harness.next() == .waiting(2))
        harness.fire()
        #expect(await harness.next() == .checking(manual: false, fresh: false))
    }
}
