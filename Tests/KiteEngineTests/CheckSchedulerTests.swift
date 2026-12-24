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
        harness.finishCheck(.checked(.completed(UpdateStatus())))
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

    enum Unfinished: CaseIterable, Sendable { case thrown, interrupted }

    /// App path 2 and the helper's: a fresh check that fails, or whose pass
    /// stopped before it finished, keeps the change pending and retries soon.
    @Test(arguments: Unfinished.allCases)
    func unfinishedFreshCheckRetriesFresh(_ unfinished: Unfinished) async {
        let harness = SchedulerHarness(), scheduler = harness.makeScheduler()
        defer { harness.close(scheduler) }
        await scheduler.networkChanged()
        #expect(await harness.next() == .cancellingPass)
        #expect(await harness.next() == .waiting(1))
        harness.fire()
        #expect(await harness.next() == .checking(manual: false, fresh: true))
        switch unfinished {
        case .thrown: harness.failCheck(DDNSError.timeout)
        case .interrupted: harness.finishCheck(.checked(.interrupted(SchedulerHarness.cancelled)))
        }
        #expect(await harness.next() == .waiting(CheckScheduler.pendingRetry))
        #expect(scheduler.changePending)
        harness.fire()
        #expect(await harness.next() == .checking(manual: false, fresh: true))
        harness.finishCheck(.checked(.completed(UpdateStatus())))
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
        await scheduler.networkChanged()
        #expect(await harness.next() == .cancellingPass)
        #expect(await harness.next() == .waiting(1))
        harness.fire()
        #expect(await harness.next() == .checking(manual: false, fresh: true))
        harness.finishCheck(reason == .delegated ? .delegated : .checked(.skipped(UpdateStatus(), because: .credentialBlock)))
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
        await scheduler.networkChanged()
        #expect(await harness.next() == .cancellingPass)
        #expect(await harness.next() == .waiting(1))
        harness.fire()
        #expect(await harness.next() == .checking(manual: false, fresh: true))
        let manual = Task { await scheduler.checkNow() }
        #expect(await harness.next() == .checking(manual: true, fresh: true))
        // Had the replaced check's result settled the change or planned a
        // check, the retry below would come later, or be an ordinary check.
        harness.finishCheck(.checked(.completed(UpdateStatus())))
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
        await scheduler.networkChanged()
        #expect(await harness.next() == .cancellingPass)
        #expect(await harness.next() == .waiting(1))
        harness.fire()
        #expect(await harness.next() == .checking(manual: false, fresh: true))
        harness.finishCheck(.checked(.completed(UpdateStatus())))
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
        await scheduler.networkChanged()
        #expect(await harness.next() == .cancellingPass)
        #expect(await harness.next() == .waiting(1))
        harness.fire()
        #expect(await harness.next() == .checking(manual: false, fresh: true))
        harness.finishCheck(.checked(.coolingDown(UpdateStatus(), until: harness.now.addingTimeInterval(600))))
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
            harness.finishCheck(.checked(.rateLimited(UpdateStatus(), until: started.addingTimeInterval(limit.seconds))))
            #expect(await harness.next() == .waiting(limit.wait))
            #expect(scheduler.changePending)
        }
        harness.fire()
        #expect(await harness.next() == .checking(manual: false, fresh: true))
        harness.finishCheck(.checked(.completed(UpdateStatus())))
        #expect(await harness.next() == .waiting(SchedulerHarness.ordinaryDelay))
        #expect(!scheduler.changePending)
        await scheduler.networkChanged()
        #expect(await harness.next() == .cancellingPass)
        #expect(await harness.next() == .waiting(1))
        harness.fire()
        #expect(await harness.next() == .checking(manual: false, fresh: true))
        harness.finishCheck(.checked(.rateLimited(UpdateStatus(), until: harness.now.addingTimeInterval(1))))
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
        await scheduler.networkChanged()
        #expect(await harness.next() == .cancellingPass)
        #expect(await harness.next() == .waiting(1))
        harness.fire()
        #expect(await harness.next() == .checking(manual: false, fresh: true))
        // The check reads a limit saved before the change, which ends in a minute.
        let end = harness.now.addingTimeInterval(60)
        harness.finishCheck(.checked(.coolingDown(UpdateStatus(), until: end)))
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
        harness.finishCheck(.checked(.rateLimited(UpdateStatus(), until: harness.now.addingTimeInterval(20))))
        #expect(await harness.next() == .waiting(20))
        harness.fire()
        #expect(await harness.next() == .checking(manual: false, fresh: true))
        // Another 20-second limit, the second: Kite waits 30 seconds.
        harness.finishCheck(.checked(.rateLimited(UpdateStatus(), until: harness.now.addingTimeInterval(20))))
        #expect(await harness.next() == .waiting(CheckScheduler.pendingRetry))
        let retry = harness.now.addingTimeInterval(CheckScheduler.pendingRetry)
        await pathChangeAndSave(after: 21, then: 4, holdUntil: retry)
        harness.fire()
        #expect(harness.now == retry)
        #expect(await harness.next() == .checking(manual: false, fresh: true))
        // The other process saved a newer 10-second limit, which this check reads.
        harness.finishCheck(.checked(.coolingDown(UpdateStatus(), until: harness.now.addingTimeInterval(10))))
        #expect(await harness.next() == .waiting(10))
        harness.fire()
        #expect(await harness.next() == .checking(manual: false, fresh: true))
        harness.finishCheck(.checked(.rateLimited(UpdateStatus(), until: harness.now)))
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
        await scheduler.networkChanged()
        #expect(await harness.next() == .cancellingPass)
        #expect(await harness.next() == .waiting(1))
        harness.fire()
        #expect(await harness.next() == .checking(manual: false, fresh: true))
        harness.finishCheck(.checked(.coolingDown(UpdateStatus(), until: harness.now.addingTimeInterval(600))))
        #expect(await harness.next() == .waiting(600))
        // A manual check finds that the helper has the checks now.
        let manual = Task { await scheduler.checkNow() }
        #expect(await harness.next() == .checking(manual: true, fresh: true))
        harness.finishCheck(found == .delegated ? .delegated : .checked(.skipped(UpdateStatus(), because: .notOwner)))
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

/// Stands in for the clock and the pass. Each planned wait, each check and,
/// when held, each pass cancellation suspends until the test ends it, and
/// every step is recorded in order, so a test waits for the step that proves
/// the scheduler acted, never for a set time.
@MainActor
final class SchedulerHarness {
    /// `wokeAfterCancel`: a wait that had ended returned in a task cancelled since.
    enum Event: Equatable { case waiting(TimeInterval), checking(manual: Bool, fresh: Bool), cancellingPass, wokeAfterCancel }
    /// The host's waits: after a check, and after one that threw.
    static let ordinaryDelay: TimeInterval = 300, failureDelay: TimeInterval = 45
    /// A pass's status after its cancellation.
    static var cancelled: UpdateStatus {
        var status = UpdateStatus(); status.summary = .stopped(.cancelled); return status
    }

    /// The time the scheduler reads. It moves only when a wait ends or the
    /// test moves it.
    private(set) var now: Date
    /// The results the scheduler gave its host to show, in order.
    private(set) var shown: [PassResult.Kind] = []
    /// What the host does each time it shows one.
    var whenShown: (@MainActor () -> Void)?
    private let holdsCancellations: Bool
    private var events: [Event] = []
    private var listener: CheckedContinuation<Event, Never>?
    private var timer: (id: Int, seconds: TimeInterval, wake: CheckedContinuation<Bool, Never>)?
    private var timers = 0
    private var checks: [CheckedContinuation<Result<CheckScheduler.Outcome, any Error>, Never>] = []
    private var cancellations: [CheckedContinuation<Void, Never>] = []

    /// - Parameters:
    ///   - holdingCancellations: whether each pass cancellation waits for
    ///     `endCancellation`, as a real one waits for the pass to end, rather
    ///     than ending at once.
    ///   - start: where the clock starts. A test whose passes meet a real
    ///     server limit starts it ahead of the real clock, which the transport
    ///     reads for the limit's end.
    init(holdingCancellations: Bool = false, startingAt start: Date = Date(timeIntervalSinceReferenceDate: 1_000_000)) {
        holdsCancellations = holdingCancellations; now = start
    }

    /// A scheduler whose clock and waits are this harness's. So are its checks
    /// and its host's delays, unless `check`, `delay` and `cancelPass` give real
    /// ones. Either way, each check and each cancellation is recorded.
    func makeScheduler(minimumDelay: TimeInterval = 1, check: CheckScheduler.Check? = nil,
                       delay: CheckScheduler.Delay? = nil,
                       cancelPass: (@MainActor () async -> Void)? = nil) -> CheckScheduler {
        CheckScheduler(
            check: { manual, fresh in
                self.record(.checking(manual: manual, fresh: fresh))
                if let check { return try await check(manual, fresh) }
                return try await withCheckedContinuation { self.checks.append($0) }.get()
            },
            delay: delay ?? { outcome in outcome == nil ? Self.failureDelay : Self.ordinaryDelay },
            cancelPass: {
                self.record(.cancellingPass)
                if let cancelPass { await cancelPass() } else { await self.cancelPass() }
            },
            onResult: { self.show($0) },
            minimumDelay: minimumDelay,
            sleep: { seconds in try await self.wait(seconds) },
            now: { self.now })
    }
    /// A scheduler that runs `coordinator`'s checks itself, with this harness's
    /// clock, waits and delays. Its waits and results are recorded, but not its
    /// checks and cancellations, which go straight to the coordinator.
    func makeScheduler(running coordinator: UpdateCoordinator) -> CheckScheduler {
        CheckScheduler(
            coordinator: coordinator,
            delay: { outcome in outcome == nil ? Self.failureDelay : Self.ordinaryDelay },
            onResult: { self.show($0) },
            sleep: { seconds in try await self.wait(seconds) },
            now: { self.now })
    }

    /// The next recorded step, waiting for it if needed.
    func next() async -> Event {
        if !events.isEmpty { return events.removeFirst() }
        return await withCheckedContinuation { listener = $0 }
    }
    /// Ends the current planned wait, so its check starts, and moves the clock
    /// to the wait's end. A wait that ends just before its task is cancelled
    /// still returns normally, as a real timer that already fired would.
    func fire() {
        guard let timer else { return }
        self.timer = nil
        now = now.addingTimeInterval(timer.seconds)
        timer.wake.resume(returning: true)
    }
    /// Moves the clock, as time spent in a check would.
    func advance(by seconds: TimeInterval) {
        now = now.addingTimeInterval(seconds)
    }
    /// Ends the oldest running check with this outcome.
    func finishCheck(_ outcome: CheckScheduler.Outcome) {
        checks.removeFirst().resume(returning: .success(outcome))
    }
    /// Ends the oldest running check with this error.
    func failCheck(_ error: any Error) {
        checks.removeFirst().resume(returning: .failure(error))
    }
    /// Ends the oldest held pass cancellation, or the newest.
    func endCancellation(newest: Bool = false) {
        (newest ? cancellations.removeLast() : cancellations.removeFirst()).resume()
    }
    /// Ends whatever the test left running, so no task outlives it.
    func close(_ scheduler: CheckScheduler) {
        scheduler.stop()
        for check in checks { check.resume(returning: .failure(CancellationError())) }
        checks = []
        for cancellation in cancellations { cancellation.resume() }
        cancellations = []
    }

    private func show(_ result: PassResult) {
        shown.append(result.kind)
        whenShown?()
    }
    private func record(_ event: Event) {
        if let listener { self.listener = nil; listener.resume(returning: event) } else { events.append(event) }
    }
    private func wait(_ seconds: TimeInterval) async throws {
        // A real sleep throws at once in a cancelled task, and when cancelled
        // while it waits. One that had ended returns normally even if its task
        // was cancelled since, as after a real timer that had fired, and the
        // harness records that, so a test can wait for the task to go on.
        try Task.checkCancellation()
        timers += 1
        let id = timers
        let ended = await withTaskCancellationHandler {
            await withCheckedContinuation { wake in
                timer = (id, seconds, wake)
                record(.waiting(seconds))
            }
        } onCancel: {
            // The scheduler cancels its tasks on the main actor.
            MainActor.assumeIsolated { self.cancelTimer(id) }
        }
        if !ended { throw CancellationError() }
        if Task.isCancelled { record(.wokeAfterCancel) }
    }
    /// Ends wait `id` as cancelled, unless it has ended already.
    private func cancelTimer(_ id: Int) {
        guard let timer, timer.id == id else { return }
        self.timer = nil
        timer.wake.resume(returning: false)
    }
    /// Like `UpdateCoordinator.cancel`: each running pass ends interrupted, and
    /// a held cancellation returns only when the test ends it. Like
    /// `UpdateCoordinator.check`, the harness's checks ignore their caller's
    /// cancellation; only a cancelled pass ends them early.
    private func cancelPass() async {
        for check in checks { check.resume(returning: .success(.checked(.interrupted(Self.cancelled)))) }
        checks = []
        guard holdsCancellations else { return }
        await withCheckedContinuation { cancellations.append($0) }
    }
}
