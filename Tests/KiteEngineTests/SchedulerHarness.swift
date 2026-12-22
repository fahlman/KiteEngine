import Foundation
import Testing
import KiteEngine

/// Stands in for the clock and the pass. Each planned wait, each check and,
/// when held, each pass cancellation suspends until the test ends it, and
/// every step is recorded in order, so a test waits for the step that proves
/// the scheduler acted, never for a set time.
@MainActor
final class SchedulerHarness {
    /// `wokeAfterCancel`: a wait that had ended returned in a task cancelled since.
    /// `outOfTime`: the test was cancelled, as by its time limit, before any step came.
    enum Event: Equatable { case waiting(TimeInterval), checking(manual: Bool, fresh: Bool), cancellingPass, wokeAfterCancel, outOfTime }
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
    private(set) var shown: [PassResult.Ending] = []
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

    /// The next recorded step, waiting for it if needed. A step that never comes
    /// fails the test when its time runs out, rather than hanging it.
    func next() async -> Event {
        if !events.isEmpty { return events.removeFirst() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { listener = $0 }
        } onCancel: {
            Task { @MainActor in
                self.listener?.resume(returning: .outOfTime)
                self.listener = nil
            }
        }
    }
    /// A network change, up to the fresh check it brings: it stops the running
    /// pass, and the check starts a second later.
    func changeNetwork(_ scheduler: CheckScheduler, sourceLocation: SourceLocation = #_sourceLocation) async {
        await scheduler.networkChanged()
        #expect(await next() == .cancellingPass, sourceLocation: sourceLocation)
        #expect(await next() == .waiting(1), sourceLocation: sourceLocation)
        fire()
        #expect(await next() == .checking(manual: false, fresh: true), sourceLocation: sourceLocation)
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
    func finishCheck(_ outcome: CheckScheduler.Outcome) { endCheck(.success(outcome)) }
    /// Ends the oldest running check with this error.
    func failCheck(_ error: any Error) { endCheck(.failure(error)) }
    private func endCheck(_ result: Result<CheckScheduler.Outcome, any Error>) {
        guard !checks.isEmpty else { Issue.record("No check is running."); return }
        checks.removeFirst().resume(returning: result)
    }
    /// Ends the oldest held pass cancellation, or the newest.
    func endCancellation(newest: Bool = false) {
        guard !cancellations.isEmpty else { Issue.record("No pass is being cancelled."); return }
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
        shown.append(result.ending)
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
        for check in checks { check.resume(returning: .success(checked(.interrupted, Self.cancelled))) }
        checks = []
        guard holdsCancellations else { return }
        await withCheckedContinuation { cancellations.append($0) }
    }
}
