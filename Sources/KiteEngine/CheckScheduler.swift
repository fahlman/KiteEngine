import Foundation

/// Decides when one process runs its checks, and whether each may run before
/// it's due.
///
/// The app and the helper each own one, so both follow the same rule: a network
/// change stays pending until a pass on the new network completes. A save, a
/// busy lock, a server cooldown, the other process's turn or a newer request can
/// delay that fresh check, but can't drop it (fahlman/Kite#18). Every check runs
/// in the one planned task, so a newer request replaces an older one, and only
/// the newest decides what comes next.
@MainActor
public final class CheckScheduler {
    /// What one check did.
    public enum Outcome: Sendable {
        /// This process asked its coordinator for a pass, with this result.
        case checked(PassResult)
        /// Another process runs the checks now; this one only refreshed what it shows.
        case delegated

        /// How the check ended for this process. Asking the process that has the
        /// checks and finding that out from the coordinator come to the same.
        fileprivate var ending: PassResult.Ending {
            switch self {
            case .checked(let result): result.ending
            case .delegated: .skipped(.notOwner)
            }
        }
    }
    /// Runs one check. `fresh` lets a scheduled check run before it's due. The
    /// scheduler cancels the check's task when a newer request replaces it; by
    /// then what the check learns is out of date, so it shouldn't show it. A
    /// pass's result is better shown from `OnResult`, which never gets an old one.
    public typealias Check = @MainActor (_ manual: Bool, _ fresh: Bool) async throws -> Outcome
    /// The host's wait before its next check, given what the last one did, or
    /// nil if it threw. Take the wait from `outcome`: `OnResult` runs after this,
    /// so whatever it updates still shows the check before.
    public typealias Delay = @MainActor (_ outcome: Outcome?) -> TimeInterval
    /// Shows the result of a pass this process asked for. It runs once for each
    /// check that returned one, unless a newer request replaced the check. A
    /// request the host makes here decides what comes next, as any other does.
    public typealias OnResult = @MainActor (_ result: PassResult) -> Void

    /// While a network change is pending, the longest wait before retrying a
    /// check that was interrupted or failed. It's also the first step of the
    /// back-off between server limits, which doubles from there up to the
    /// host's own wait (Codex-O3 on fahlman/Kite#19). The app's and the
    /// helper's delay rules retry a failed check after it too.
    public static let pendingRetry: TimeInterval = 30

    /// A network change that no pass on the new network has completed for yet.
    public var changePending: Bool { pending != nil }
    /// The pending change, if any.
    private var pending: PendingChange?
    private struct PendingChange {
        /// Passes the server has limited while this change is pending.
        var limits = 0
        /// No automatic check here starts before this: the end of the server's
        /// limit, or later after repeated limits.
        var retry: Date?
    }
    private let check: Check
    private let delay: Delay
    private let cancelPass: @MainActor () async -> Void
    private let onResult: OnResult
    private let minimumDelay: TimeInterval
    private let sleep: @MainActor (TimeInterval) async throws -> Void
    private let now: @MainActor () -> Date
    private var planned: Task<Void, Never>?
    /// The newest request's number. Each request that replaces the plan takes
    /// the next one, so a check or an interruption that waited can tell whether
    /// a newer request came meanwhile, and leave what comes next to it.
    private var newest = 0

    /// For a host that runs every check in this process: `coordinator` runs them,
    /// and the scheduler tells it which are manual or fresh, learns how each pass
    /// ended, and stops the running one when a newer request needs that. The other
    /// parameters are those of the initializer below.
    ///
    /// A check that throws, such as one that can't read the settings, reaches only
    /// `delay`, as nil. A host that shows such a problem uses the initializer below
    /// and catches the error in its own `check`.
    public convenience init(coordinator: UpdateCoordinator, delay: @escaping Delay,
                            onResult: @escaping OnResult = { _ in },
                            minimumDelay: TimeInterval = 1,
                            sleep: @escaping @MainActor (TimeInterval) async throws -> Void = CheckScheduler.wait,
                            now: @escaping @MainActor () -> Date = { Date() }) {
        self.init(check: { manual, fresh in
                      .checked(try await coordinator.check(manual: manual, freshContext: fresh))
                  },
                  delay: delay, cancelPass: { await coordinator.cancel() }, onResult: onResult,
                  minimumDelay: minimumDelay, sleep: sleep, now: now)
    }

    /// For a host whose checks sometimes ask another process instead, as Kite's
    /// app does.
    /// - Parameters:
    ///   - check: passes `fresh` to the coordinator as `freshContext`, and returns
    ///     its result as `.checked`, or `.delegated` if another process checks.
    ///   - cancelPass: stops this process's running pass, if any, and returns
    ///     once it has ended.
    ///   - minimumDelay: the shortest wait the host allows between a check and
    ///     the next one planned after it.
    ///   - sleep: waits before a planned check, throwing if cancelled. Tests
    ///     replace it and `now` to control time.
    public init(check: @escaping Check, delay: @escaping Delay,
                cancelPass: @escaping @MainActor () async -> Void,
                onResult: @escaping OnResult = { _ in },
                minimumDelay: TimeInterval = 1,
                sleep: @escaping @MainActor (TimeInterval) async throws -> Void = CheckScheduler.wait,
                now: @escaping @MainActor () -> Date = { Date() }) {
        self.check = check; self.delay = delay; self.cancelPass = cancelPass; self.onResult = onResult
        self.minimumDelay = minimumDelay; self.sleep = sleep; self.now = now
    }

    /// A released scheduler's wait would do nothing when it ends, up to a day later,
    /// so it ends now.
    deinit { planned?.cancel() }

    /// A cancellable wait with tolerance, so the system can coalesce timers.
    public nonisolated static func wait(_ seconds: TimeInterval) async throws {
        try await Task.sleep(for: .seconds(seconds), tolerance: .seconds(min(seconds / 10, 2)))
    }

    /// Call from the network observer's callback. It only marks the change and
    /// plans a check: a check run inside the callback could still write the
    /// previous connection's address.
    public func networkChanged() async {
        if pending == nil { pending = PendingChange() }
        await interrupt(checkAfter: 1)
    }

    /// Stops the running check and its pass, then plans the next check, unless
    /// a newer request came while the pass was ending. That one, a stop
    /// included, decides what comes next.
    public func interrupt(checkAfter seconds: TimeInterval) async {
        let request = replace()
        await cancelPass()
        guard request == newest else { return }
        schedule(after: seconds)
    }

    /// Plans a check, replacing any planned or running one. While a pending
    /// change has a retry time, the check comes no sooner, so a path change, a
    /// save or a request from the other process can't start network work
    /// before the server and the back-off allow (Codex-F4 on fahlman/Kite#19).
    /// No single wait is longer than the longest update interval. If a saved
    /// limit is, the coordinator still holds the check that comes then.
    public func schedule(after seconds: TimeInterval) {
        let request = replace()
        let held = pending?.retry.map { $0.timeIntervalSince(now()) } ?? 0
        let wait = min(max(seconds, held), Configuration.longestInterval)
        planned = Task { [weak self] in
            guard let sleep = self?.sleep else { return }
            do { try await sleep(wait) } catch { return }
            await self?.run(manual: false, request: request)
        }
    }

    /// Runs a manual check now in place of any planned one, and waits for it.
    public func checkNow() async {
        let request = replace()
        let task = Task { [weak self] in
            guard let self else { return }
            await self.run(manual: true, request: request)
        }
        planned = task
        await task.value
    }

    /// Cancels the planned check, or stops waiting for the running one, without
    /// planning another. A running pass goes on; `interrupt` stops that too.
    /// A pending network change stays pending.
    public func stop() {
        replace()
    }

    /// Cancels the planned or running check, and numbers the request that
    /// replaces it.
    @discardableResult private func replace() -> Int {
        planned?.cancel(); planned = nil
        newest += 1
        return newest
    }

    private func run(manual: Bool, request: Int) async {
        // A newer request cancelled this check's task, but its wait may have
        // ended first, or it may not have started yet. Either way it starts
        // nothing, so no check begins after a stop or a pass's cancellation.
        guard request == newest else { return }
        let outcome: Outcome?
        do { outcome = try await check(manual, changePending) } catch { outcome = nil }
        // A newer request replaced this check while it ran, and it plans what
        // comes next. A network change heard while this check ran came with such
        // a request; one heard later marks itself pending again. So settling
        // below loses nothing.
        guard request == newest else { return }
        let ordinary = delay(outcome)
        let next = changePending ? pendingWait(after: outcome, ordinary: ordinary) : ordinary
        if case .checked(let result)? = outcome {
            onResult(result)
            // The host may have made a request there, such as a stop. That one
            // decides what comes next.
            guard request == newest else { return }
        }
        schedule(after: max(minimumDelay, next))
    }

    /// The wait before the next check while a network change is pending. Only a
    /// pass on the new network that completed settles the change; until then,
    /// each check here is fresh.
    private func pendingWait(after outcome: Outcome?, ordinary: TimeInterval) -> TimeInterval {
        switch outcome?.ending {
        case .completed?:
            pending = nil
            return ordinary
        case .rateLimited(let until)?:
            // Each pass the server limits counts once. The first retry comes as
            // soon as the server allows. Each limit after that doubles the wait,
            // up to the host's own, so short limits can't make a loop. No retry
            // comes before the server allows.
            let limits = (pending?.limits ?? 0) + 1, current = now()
            let backoff = limits == 1 ? 0 : min(ordinary, Self.pendingRetry * pow(2, Double(limits - 2)))
            let retry = max(until, current.addingTimeInterval(backoff))
            pending?.limits = limits; pending?.retry = retry
            return retry.timeIntervalSince(current)
        case .coolingDown(let until)?:
            // This check read a saved limit and sent nothing, so it isn't a new
            // limit. Checks here wait for it to end, or for the retry an earlier
            // limit set if that's later. A newer limit the other process saved
            // can only move the retry later (Codex-F4 on fahlman/Kite#19).
            let retry = max(until, pending?.retry ?? until)
            pending?.retry = retry
            return retry.timeIntervalSince(now())
        case .skipped(.notOwner)?:
            // Another process has the checks, so this one's retry time no longer
            // applies: asking that process for its status, or checking back for
            // the checks' return, waits only as long as the host says. The app
            // checks back soon (`appDelay`), and the helper hears when the
            // checks come to it. Either way, the first check after they come
            // back is fresh, and the coordinator still holds it for the
            // server's saved limit.
            pending?.retry = nil
            return ordinary
        case .skipped?:
            // No pass ran here: a credential block held this one back, and the
            // host's wait keeps it from being polled.
            return ordinary
        case .interrupted?, nil:
            // The pass stopped, or the check failed, before a pass completed on
            // the new network.
            return min(ordinary, Self.pendingRetry)
        }
    }
}

extension CheckScheduler {
    /// How often the app checks back while another process has the checks, to
    /// refresh what it shows and to notice when they come back to it.
    public static let handbackWindow: TimeInterval = 30

    /// The app's wait before its next check, given what the last one did and
    /// whether the helper is enabled now.
    ///
    /// While the helper is enabled, the app checks back within the handback
    /// window. So it does after a check that found another process had the
    /// checks (the app asked the helper, or the coordinator skipped its pass
    /// for them), whatever the registration reads now: approval can end, and
    /// the checks come back, between the two (Codex-F1 on fahlman/Kite#19).
    /// A check that failed here, which read no settings to judge by, retries
    /// after `pendingRetry`; a failure is usually brief, such as the other
    /// process holding the lock (Codex-F5 on fahlman/Kite#19). Otherwise the
    /// app waits for the check's due date, which keeps credential blocks and
    /// server cooldowns.
    public static func appDelay(after outcome: Outcome?, helperEnabled: Bool, now: Date = Date()) -> TimeInterval {
        switch outcome {
        case nil: helperEnabled ? handbackWindow : pendingRetry
        case .delegated?: handbackWindow
        case .checked(let result)?:
            helperEnabled || result.ending == .skipped(.notOwner) ? handbackWindow : result.scheduledDelay(now: now)
        }
    }

    /// The helper's wait before its next check, given what the last one did.
    ///
    /// A check that failed, such as one whose settings couldn't be read,
    /// retries after `pendingRetry`. When the helper doesn't have the checks,
    /// as while background updates are off, it waits an interval of the
    /// settings the check read: the app's save starts or reloads it when they
    /// come back on, and the status it reads, overdue or for other settings,
    /// would otherwise wake it every five seconds (Codex-F6 on
    /// fahlman/Kite#19). Otherwise it waits for the check's due date.
    public static func helperDelay(after outcome: Outcome?, now: Date = Date()) -> TimeInterval {
        guard case .checked(let result)? = outcome else { return pendingRetry }
        guard result.ending != .skipped(.notOwner) else { return Double(result.configuration.updateIntervalSeconds) }
        return result.scheduledDelay(now: now)
    }
}
