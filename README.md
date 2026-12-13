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
- Runs one update pass at a time, even across processes, and stops a pass before
  it changes anything if the network changes.
- Waits out Cloudflare's rate limits, and can limit updates to one designated
  network.
- Keeps settings and status as property lists in a folder your app chooses.

Your app supplies the interface, the folder, and a zone-scoped Cloudflare API
token with DNS editing permission. The engine stores no credentials, and it
contacts only ipify and Cloudflare's API. Results and problems come back as
typed values (`UpdateStatus` and `DDNSError`), never sentences, so your app can
describe them in the user's language.

## Requirements

macOS 27.2.1 or later on Apple silicon, built with Xcode 27.2. The package has
no dependencies. In a sandboxed app, the engine needs outgoing network access
(`com.apple.security.network.client`).

## Using it

Add the package pinned to an exact commit:

```swift
.package(url: "https://github.com/fahlman/KiteEngine.git", revision: "<commit>")
```

Your app owns the engine's objects and decides when checks run. This sketch
follows Kite's own app:

```swift
import Foundation
import KiteEngine

actor Updates {
    private let store: SharedStore
    private let network: NetworkObserver
    private let coordinator: UpdateCoordinator
    private var scheduled: Task<Void, Never>?
    /// A network change that no check on the new network has finished for yet.
    private var networkChangePending = false

    init(folder: URL) throws {
        // Your app chooses the folder for settings and status, and keeps the token.
        let store = try SharedStore(directory: folder)
        let network = NetworkObserver()
        self.store = store; self.network = network
        coordinator = UpdateCoordinator(
            store: store, network: network, role: .app,
            dependencies: .init(token: { try readToken() }),
            ownership: { true })            // whether this process may update now
    }

    /// The first network path arrives as a change, which brings a fresh check.
    /// A check before then, such as one after `save(_:)`, finds no connection.
    func start() async {
        await network.start { [weak self] in await self?.networkChanged() }
    }

    /// Call with true when the Mac goes to sleep, and with false after it wakes.
    func setSleeping(_ sleeping: Bool) async {
        await network.setSleeping(sleeping)
    }

    /// Replaces the records, then checks them.
    func save(_ records: [RecordConfiguration]) async throws {
        scheduled?.cancel()
        defer { schedule(after: 1) }        // checks resume even if saving fails
        await coordinator.cancel()
        do {
            let lock = try store.lock()     // DDNSError.busy while another process checks
            defer { withExtendedLifetime(lock) {} }
            var settings = try store.configuration()
            settings.records = records
            settings.revision = UUID()
            try store.save(settings)
        }
    }

    private func networkChanged() async {
        networkChangePending = true
        scheduled?.cancel()
        await coordinator.cancel()          // a running pass belongs to the old network
        schedule(after: 1)
    }

    private func schedule(after seconds: TimeInterval) {
        scheduled?.cancel()
        scheduled = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            await self?.check()
        }
    }

    private func check() async {
        // Only a pending network change lets a check run before it's due.
        let fresh = networkChangePending
        var delay: TimeInterval = 60
        do {
            let asked = Date.now                      // before the coordinator reads its clock
            let status = try await coordinator.check(freshContext: fresh)
            guard !Task.isCancelled else { return }   // a newer request replaced this one
            delay = status.scheduledDelay(configuration: try store.configuration())
            if fresh, let until = status.cooldownUntil, until > asked {
                // A server cooldown held this check back or stopped it. The change
                // stays pending, and the next check comes when the cooldown ends.
                delay = max(1, until.timeIntervalSinceNow)
            } else if fresh {
                networkChangePending = false
            }
            // Show `status` in your interface.
        } catch {
            guard !Task.isCancelled else { return }
            // Show `DDNSError(error)` in your interface. A network change stays
            // pending, so the retry in a minute is fresh too.
        }
        schedule(after: delay)
    }
}
```

Start it, then save the records your user enters:

```swift
let updates = try Updates(folder: folder)
await updates.start()
var record = RecordConfiguration()
record.zoneID = zoneID              // the zone's 32-character ID
record.name = "home.example.com"    // an existing A record
try await updates.save([record])
```

The example keeps the engine's rules for your app:

- **Check outside the network callback.** While your callback runs for a network
  change, the observer takes in no newer one, so a check run inside it could
  still write the previous connection's address. The callback only marks the
  change pending, stops the running pass and schedules a check.
- **Keep a network change pending until a check on the new network finishes.**
  While a change is pending, checks pass `freshContext: true`, which runs them
  even if the next check isn't due yet. A failed save, a busy lock or a newer
  request leaves the change pending, so the next check is fresh too. So does a
  server cooldown, and then the next check comes when the cooldown ends. Other
  checks wait until they're due.
- **Capture weakly.** The observer keeps your callback. A callback that strongly
  holds the observer, the coordinator (which keeps the observer) or your own
  object keeps them all alive.
- **Wait for the network.** `start(onChange:)` returns before the first network
  path arrives, and that path arrives as the first change. A check before then,
  such as one after a save, finds no connection. The first path's check is fresh,
  so a due date that check left doesn't hold it back.
- **Edit settings under the lock, with a new revision.** Hold `store.lock()` from
  reading the settings to saving them, so no pass runs meanwhile, in this process
  or another. The new `revision` keeps a block or due date saved for the old
  settings from holding back the new ones. `lock()` throws `DDNSError.busy`
  while another process checks; try again shortly. Check after the lock is
  released.
- **Schedule the next check** with `status.scheduledDelay(configuration:)`.

When the Mac goes to sleep, `setSleeping(true)` runs your callback like a
network change, which stops a running pass. Checks make no requests until
`setSleeping(false)` after the Mac wakes.

## Status

The engine's code moved here from Kite in
[fahlman/KiteEngine#1](https://github.com/fahlman/KiteEngine/issues/1),
coordinated by [fahlman/Kite#14](https://github.com/fahlman/Kite/issues/14). See
`REPO_AGENTS.md` for the project's decisions, toolchain and commands.

## License

KiteEngine is available under the MIT license. See [LICENSE](LICENSE).
