# KiteEngine

KiteEngine is the Cloudflare dynamic DNS engine behind Kite, Ryan Fahlsing's
menu bar app for macOS. It keeps existing Cloudflare A and AAAA records pointed
at the Mac's current public address. Other Mac apps can use it with their own
interface, without Kite's menu bar design.

## What it does

- Finds the Mac's public IPv4 and IPv6 addresses.
- Finds each configured record in its Cloudflare zone and changes only its
  address, and only when the address has changed. It never creates or deletes
  records. A dry run reports what would change without changing anything.
- Runs one update pass at a time, even across processes, and stops a pass before
  it changes anything if the network changes.
- Waits out Cloudflare's rate limits, and can limit updates to one designated
  network.
- Keeps settings and status as property lists in a folder your app chooses.

Your app supplies the interface, the folder, and a zone-scoped Cloudflare API
token with DNS editing permission. The engine stores no credentials. Results and
problems come back as typed values (`UpdateStatus` and `DDNSError`), never
sentences, so your app can describe them in the user's language.

## Requirements

macOS 27.2.1 or later on Apple silicon, built with Xcode 27.2. The package has
no dependencies.

## Using it

Add the package pinned to an exact commit:

```swift
.package(url: "https://github.com/fahlman/KiteEngine.git", revision: "<commit>")
```

Then save the settings and let the coordinator run passes:

```swift
import KiteEngine

// Your app chooses the folder for settings and status, and keeps the token.
let store = try SharedStore(directory: folder)
var settings = try store.configuration()
var record = RecordConfiguration()
record.zoneID = zoneID              // the zone's 32-character ID
record.name = "home.example.com"    // an existing A record
settings.records = [record]
try store.save(settings)

let network = NetworkObserver()
let coordinator = UpdateCoordinator(
    store: store, network: network, role: .app,
    dependencies: .init(token: { try readToken() }),
    ownership: { true })            // whether this process may update now
await network.start { _ = try? await coordinator.check() }  // after network changes
let status = try await coordinator.check(manual: true)
```

`status.scheduledDelay(configuration:)` says when the next check is due.

## Status

The repository is private and has no license. The engine's code moved here from
Kite in [fahlman/KiteEngine#1](https://github.com/fahlman/KiteEngine/issues/1),
coordinated by [fahlman/Kite#14](https://github.com/fahlman/Kite/issues/14). See
`REPO_AGENTS.md` for the project's decisions, toolchain and commands.
