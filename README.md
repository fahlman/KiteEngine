# KiteEngine

KiteEngine is the Cloudflare dynamic DNS engine behind Kite, Ryan Fahlsing's
menu bar app for macOS. It keeps existing Cloudflare A and AAAA records pointed
at the Mac's current public address. Other Mac apps can use it with their own
interface, without Kite's menu bar design.

## What it does

- Finds the Mac's public IPv4 and IPv6 addresses with ipify (`api.ipify.org`
  and `api6.ipify.org`), without sending it any credentials.
- Finds each configured record in its Cloudflare zone and changes only its
  address, and only when the address has changed. It never creates or deletes
  records. A dry run reports what would change without changing anything.
- Runs one update pass at a time, even across processes. If the network changes,
  the running pass stops before its next change.
- Plans when checks run, and keeps retrying after a network change until a check
  on the new network completes.
- Waits out rate limits from Cloudflare and ipify, and can limit updates to one
  designated network.
- Keeps settings and status as property lists in a folder your app chooses.

Your app supplies the interface, the folder, and a zone-scoped Cloudflare API
token with DNS editing permission. A user API token and an account API token both
work. The engine stores no credentials, and it contacts only ipify and
Cloudflare's API. Results and problems come back as typed values (`UpdateStatus`
and `DDNSError`), never sentences, so your app can describe them in the user's
language.

## Requirements

macOS 27.3 or later on Apple silicon, built with Xcode 27.3. The package has
no dependencies. In a sandboxed app, the engine needs outgoing network access
(`com.apple.security.network.client`).

To limit updates to a designated network, every process that runs checks or
reads the current network, a background helper included, also needs the Network
Topology Observation capability
(`com.apple.developer.networking.topology-observation`). It's a restricted
entitlement, so each of them needs a provisioning profile that grants it. Without
the capability, macOS hides the router's hardware address, so no network can be
recognized and every check is held back. A limit you never turn on needs nothing.

## Using it

Add the package pinned to an exact commit:

```swift
.package(url: "https://github.com/fahlman/KiteEngine.git", revision: "<commit>")
```

Your app owns the engine's objects, and a `CheckScheduler` decides when they
check. This sketch follows Kite's own app:

```swift
import Foundation
import KiteEngine

@MainActor
final class Updates {
    /// The status to show in your interface.
    private(set) var status = UpdateStatus()
    private let store: SharedStore
    private let network: NetworkObserver
    private let coordinator: UpdateCoordinator
    private var scheduler: CheckScheduler?

    init(folder: URL) throws {
        // Your app chooses the folder for settings and status, and keeps the token.
        let store = try SharedStore(directory: folder)
        let network = NetworkObserver()
        let coordinator = UpdateCoordinator(
            store: store, network: network, role: .app,
            dependencies: .init(token: { try readToken() }),
            ownership: { true })                // whether this process may update now
        self.store = store; self.network = network; self.coordinator = coordinator
        scheduler = CheckScheduler(
            coordinator: coordinator,
            // The engine's rule for a process that runs its own checks, as
            // Kite's helper does: the due date in the status this check
            // returned, judged by the settings it read, or a retry soon if
            // the check threw.
            delay: { outcome in CheckScheduler.helperDelay(after: outcome) },
            onResult: { [weak self] result in self?.status = result.status })
    }

    /// The first network path arrives as a change, which brings a fresh check.
    /// A check before then, such as one after `save(_:)`, finds no connection.
    func start() async {
        await network.start { [weak self] in await self?.scheduler?.networkChanged() }
    }

    /// Call with true when the Mac goes to sleep, and with false after it wakes.
    func setSleeping(_ sleeping: Bool) async {
        await network.setSleeping(sleeping)
    }

    /// Checks now, for a Check Now button.
    func checkNow() async {
        await scheduler?.checkNow()
    }

    /// Replaces the records, then checks them.
    func save(_ records: [RecordConfiguration]) async throws {
        scheduler?.stop()                       // a pending network change stays pending
        defer { scheduler?.schedule(after: 1) } // checks resume even if saving fails
        await coordinator.cancel()
        // DDNSError.busy while another process checks.
        try await store.withLock { locked in
            var settings = try store.configuration()
            settings.records = records
            try locked.save(settings)
        }
    }
}
```

Keep it in a property that lives as long as checks should run, such as one on
your app's model. The engine holds it only weakly, so a local constant would
stop the checks once it goes out of scope. Start it, then save the records your
user enters:

```swift
@MainActor
final class AppModel {
    private var updates: Updates?

    func start(folder: URL, zoneID: String) async throws {
        let updates = try Updates(folder: folder)
        self.updates = updates              // keeps the checks running
        await updates.start()
        var record = RecordConfiguration()
        record.zoneID = zoneID              // the zone's 32-character ID
        record.name = "home.example.com"    // an existing A record
        try await updates.save([record])
    }
}
```

The example keeps the engine's rules for your app:

- **Check only through the scheduler.** It runs every check in one planned task,
  so a newer request replaces an older one, and only the newest decides what
  comes next. Use `checkNow()` for a manual check, and `stop()` and
  `schedule(after:)` around a save, rather than calling the coordinator's
  `check` yourself.
- **Check outside the network callback.** While your callback runs for a network
  change, the observer takes in no newer one, so a check run inside it could
  still write the previous connection's address. The callback only calls
  `networkChanged()`, which stops the running pass and plans a check.
- **Let the scheduler run the coordinator.** Given the coordinator, it passes each
  check on to it, and stops the running pass when a newer request needs that. It
  keeps a network change pending until a pass on the new network completes. Until
  then, it asks for fresh checks, which run even if the next check isn't due yet.
  A failed save, a busy lock, a server cooldown or a newer request leaves the
  change pending, and after a server limit the scheduler retries no sooner than
  the server allows, waiting longer if limits repeat.
- **Ask another process only through your own `check`.** If another process
  sometimes checks instead, as with Kite's app and its helper, use the initializer
  that takes a `check` closure. When it checks here, pass `fresh` on as
  `freshContext` and return the result as `.checked(result)`, so the scheduler
  knows how the pass ended. When it asks the other process, return `.delegated`.
  `onResult` never gets that process's answer, so call
  `Task.checkCancellation()` before you show it: a newer request cancels the
  check, and its answer is then out of date.
- **Show results from `onResult`.** When a newer request replaces a check, what
  that check learned is out of date, so the scheduler doesn't pass it on. A check
  that throws, such as one that can't read the settings, has no result, so your
  app goes on showing the last status. To show that problem, use the initializer
  that takes a `check` closure. Catch the error there, call
  `Task.checkCancellation()` before you show it, and throw it again so the
  scheduler plans a retry.
- **Capture weakly, and keep your object.** The observer keeps your callback, and
  the scheduler keeps its closures, so capture your own object weakly in them. A
  network callback that strongly holds the observer, the coordinator (which
  keeps the observer) or your object keeps them all alive. Since nothing else
  holds your object strongly, keep it in a long-lived property, as `AppModel`
  does.
- **Wait for the network.** `start(onChange:)` returns before the first network
  path arrives, and that path arrives as the first change. A check before then,
  such as one after a save, finds no connection. The first path's check is fresh,
  so a due date that check left doesn't hold it back.
- **Edit settings inside `withLock`.** Only what it hands your closure can save,
  so no pass runs between reading the settings and saving them, in this process
  or another. First stop the scheduler, then stop the running pass with the
  coordinator's `cancel()`, because `stop()` lets it go on. Allow no manual check
  until the save is done, since its pass could take the lock first. Plan the next
  check once `withLock` has returned. It throws `DDNSError.busy` while a pass runs, here
  or in another process; pass `waiting:` to keep trying for a while. Each save
  gives the settings a new `revision`, so a block or due date saved for the old
  ones doesn't hold them back. `save(_:)` changes nothing and throws if the saved
  settings or status can't be read, as when a newer version wrote them, so your
  defaults never replace them.
- **Wait until the next check is due.** Your `delay` closure returns the wait
  before an ordinary check. `CheckScheduler.helperDelay(after:)` takes it from
  the check itself: the status it returned, judged by the settings it read under
  the lock. That keeps the update interval, credential blocks and server
  cooldowns. A status left from settings that a save has since replaced is due
  at once, after any server limit. A new installation, with no settings saved,
  waits an interval. After a check that threw, it retries after
  `CheckScheduler.pendingRetry` instead.
- **Ask the status what holds checks back.** `UpdateStatus.hold(configuration:)`
  says whether it's the server's limit, a credential block or the due date, and
  when a limit or due date ends. Pass `manual: true` for what you start because
  the user asked, such as a manual check or a token test: only the server's limit
  holds that back. Don't compare the saved dates yourself. After the Mac's clock
  is set back, the ones the later clock saved no longer count.
- **Say why the token can't be read.** Your `token` closure throws
  `DDNSError.missingToken` when no token is saved. Scheduled checks then wait for
  an edit or a manual check, as they do when Cloudflare rejects the token. It
  throws `DDNSError.keychain` with the Keychain's status when the Keychain can't
  be read, such as while it's locked, and the next due check tries again. Read the
  token without letting the Keychain ask the user, or a prompt the user refuses
  comes back at every due check.
- **Limit updates to one network with `networkPolicy`.** While the Mac is on that
  network, save `.designated(try await network.currentBinding())`. Call it only
  after your network callback has run once: before that, it throws even on a good
  network. The engine knows the network by its interface and its router's hardware
  address, so it needs an IPv4 router and the capability under
  [Requirements](#requirements). On any other network, checks change nothing and
  the status says why, such as
  `.stopped(.paused(.awayFromDesignatedNetwork))`.
- **Test the token with `testToken()`.** The coordinator reads each saved record
  and changes nothing. It holds the run lock and keeps to the server's limits, as
  a check does. So stop the scheduler and the running pass first, allow no manual
  check until the test ends, and plan the next check afterward, as for a save. It
  returns how many records it read: with none saved, 0 says nothing about the token.

When the Mac goes to sleep, `setSleeping(true)` runs your callback like a
network change, which stops a running pass. Checks make no requests until
`setSleeping(false)` after the Mac wakes. Make the two calls in order: a task for
each doesn't keep it, and if the one for waking came first, checks would send
nothing until the Mac had slept and woken again.

## Status

The engine's code moved here from Kite in
[fahlman/KiteEngine#1](https://github.com/fahlman/KiteEngine/issues/1),
coordinated by [fahlman/Kite#14](https://github.com/fahlman/Kite/issues/14). See
`REPO_AGENTS.md` for the project's decisions, toolchain and commands.

## License

KiteEngine is available under the MIT license. See [LICENSE](LICENSE).
