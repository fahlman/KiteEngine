# KiteEngine — Project Profile

Read `AGENTS.md` for the installed shared rules and their linked workflow
guides. `CLAUDE.md` points to the same entry point.

## Purpose

KiteEngine is the Cloudflare dynamic DNS engine behind Kite, packaged so other
Mac apps can use it without Kite's menu bar app. Ryan's reason for the split is
that someone may dislike Kite's menu-bar-only design but want the engine.

- **Status:** active. The engine's code moved here from Kite's `KiteCore`
  (fahlman/Kite at `23200655c2e9b5ecd8247c0709bd737f4c23fe26`) in
  [fahlman/KiteEngine#1](https://github.com/fahlman/KiteEngine/issues/1), which
  [fahlman/Kite#14](https://github.com/fahlman/Kite/issues/14) coordinates.
  Ownership, evidence and handoffs are recorded in those two issues.
- **Owner:** Ryan Fahlsing.
- **Kind:** a library. It is a standalone Swift package with `Package.swift` at
  the repository root, and it builds no app, so it has no Xcode project.
- **Names:** repository and package `KiteEngine`, on GitHub as
  `fahlman/KiteEngine`. The library product and its module are also
  `KiteEngine`. The test target is `KiteEngineTests`. `KiteEngineTestLockHolder`
  is a test-only tool that the lock test runs as a second process; it is not a
  product, so packages that use KiteEngine never build it.
- **Primary checkout:** `/Users/ryan/Developer/KiteEngine`.
- **Scope:** what Kite's shared core did, apart from Kite's own identity: check
  settings, find the Mac's public addresses, decide and make Cloudflare record
  updates, coordinate passes, follow the network policy, and keep settings and
  status in a folder its host chooses. It supports Cloudflare only, and only
  existing A and AAAA records. It never creates or deletes DNS records. It runs
  on macOS only. It has no portability layer and is not a generic framework for
  other providers.
- **What the host supplies:** the API token, the folder for settings and status,
  the user interface, and any background process. The engine stores no
  credentials and depends on no app identity, App Group, Keychain group or XPC
  service.
- **Users:** Kite, which pins an exact reviewed commit of this package.
- **Key documents:** `README.md` says how an app uses the package. Kite's
  documents own the update behavior, as [Project rules](#project-rules) says.

## Toolchain

Checked on 2026-12-16 on Apple's and Swift's release pages:
- Apple's [Xcode requirements](https://developer.apple.com/xcode/system-requirements/)
  list Xcode 27.3 with the macOS 27.3 SDK as the newest release.
- Apple's [releases](https://developer.apple.com/news/releases/) list Xcode 27.3
  (`27C47`) and macOS 27.3 (`26C62`) on 14 Dec 2026. A macOS 27.4 beta followed
  on 15 Dec 2026.
- Apple's [security releases](https://support.apple.com/en-us/100100) name macOS
  27.3 (14 Dec 2026) as the latest macOS.
- [Swift.org](https://www.swift.org/install/macos/) offers Swift 6.4.4.

| Setting | Required value |
| --- | --- |
| Xcode | 27.3, build `27C47`, selected with `xcode-select` |
| Swift compiler | Apple Swift 6.4.4 (`swiftlang-6.4.4.3.6`), the compiler bundled with Xcode 27.3; no separate toolchain |
| Swift language mode | Swift 6 |
| macOS SDK | 27.3 |
| Minimum deployment target | macOS 27.3 |
| Architectures | `arm64` only |

**Compiler.** KiteEngine builds code that goes into Mac apps, so the shared
rules in `AGENTS.md` (section 1) have it use the Swift that comes with the
newest Xcode. Kite builds the package with that compiler, so the commands below
check the package with Kite's compiler. Don't select a toolchain with
`-toolchain` or `TOOLCHAINS`. A compiler upgrade comes with a newer stable
Xcode, together with Kite.

## Commands

Run these from the repository root. `swift` must be `/usr/bin/swift`, which runs
the Xcode chosen with `xcode-select`: `swift --version` must report
`swiftlang-6.4.4.3.6`, and `TOOLCHAINS` must be unset. Build output stays in
`.build/`.

| Purpose | Command |
| --- | --- |
| Build the library and the test tool | `swift build` |
| Run all tests | `swift test` |

`swift test` builds everything it needs first, including the test tool.

- **Release:** an annotated version tag, made only as [Releases](#releases)
  says. Each release needs Ryan's approval.

## Checks

Ryan asked on 2026-12-16 for testing in proportion to each change. Run the
smallest set of checks that would catch a mistake in the change, as section 4
of the shared rules says, and reuse a passing result for the same commit,
settings and toolchain instead of running it again.

| Change | Checks |
| --- | --- |
| Markdown only, such as this file or the README | The documentation check, plus the README example build when it edits the README's Swift code |
| Comments only, in Swift files | One `env -u TOOLCHAINS /usr/bin/swift build --build-tests`, which compiles the tests too without running them, to catch a slip outside a comment in any target |
| Settings, toolchain or minimum macOS, with no source change | The fast check |
| Engine or test code | The fast check, plus each extra check below that guards what the change touches |
| A release, before its tag | The fast check and the README example build, on the exact commit to be tagged, in a fresh detached worktree |

**The documentation check** builds and runs nothing. Read the change as GitHub
renders it, and check that every command, flag, path, name, version and link
it gives exists and matches the code.

**The fast check** is one clean build, then all the tests, from the repository
root:

```sh
env -u TOOLCHAINS /usr/bin/swift package clean
env -u TOOLCHAINS /usr/bin/swift build
env -u TOOLCHAINS /usr/bin/swift test
```

A fresh worktree has no `.build/` yet, so it can skip `swift package clean`.

**Extra checks.** Run each one only when the change touches what it guards.

- **Fault patches** show that the tests would catch a rule breaking. Use them
  when a change fixes a bug or adds or changes a rule of the engine's behavior,
  such as when `UpdateCoordinator` updates a record, or how `CheckScheduler`
  waits, retries, backs off or holds a network change. For each rule the change
  adds or fixes, apply a temporary patch that breaks it (restoring the old code
  is often enough) and run `swift test`. Confirm from the log that the run
  compiled, and that the tests guarding that rule fail on their assertions
  because of the fault, not on a build error or an unrelated test. Then revert
  the patch and confirm with `git status` that the tree is clean again. Rules
  the change doesn't touch need no patches.
- **The repeat run** catches failures that depend on timing and show up only in
  some runs. Use it when a change touches concurrency or timing: one pass at a
  time in `UpdateCoordinator`, the scheduler's waits and cancellation, the
  cross-process lock in `SharedStore`, or how the tests wait for that work.
  Repeat only the suites that test the changed code: `UpdateCoordinatorTests`
  and `CheckSchedulerTests` for the coordinator and the scheduler, and
  `ProcessLockTests` for the lock. For example:

  ```sh
  env -u TOOLCHAINS /usr/bin/swift test --filter 'CheckSchedulerTests|UpdateCoordinatorTests' \
    --maximum-repetitions 50 --repeat-until fail
  ```

- **The README example build** shows that the README's example still compiles
  against the public interface. Use it when a change edits the README's Swift
  code, or renames or changes a public declaration the example uses, and before
  each release. Put the
  README's host sketch and usage example in a scratch package outside the
  checkout that depends on the checkout by path, add a stub for the
  `readToken()` function the README leaves to the host, and run `swift build`
  there. Version numbers and prose in the README aren't code, so they need only
  the documentation check.

**Automated GitHub checks:** none. On 2026-12-16 no GitHub-hosted runner had
macOS 27.3 and Xcode 27.3, so the local commands are required.

Before builds and tests, reread the shared reservation list,
[fahlman/AgentGuidelines#22](https://github.com/fahlman/AgentGuidelines/issues/22),
and check for automatic jobs. Record every attempt, with its exact revision, in
its issue or PR.

**Load on the shared Mac.** Every check here is light. None measures speed, so
none needs the Mac to itself, and each takes seconds to a few minutes. They
still follow the shared reservation list above, so none runs during someone
else's active reservation.

## Modules

The package is one module. Each file owns one area:

| File | Owns |
| --- | --- |
| `Configuration.swift` | Settings, their validation, DNS name normalization, and the typed reasons (`DDNSError`) |
| `Status.swift` | The saved status, each record's outcome, and when the next check is due |
| `SharedStore.swift` | Saving settings and status in the host's folder, and the cross-process lock |
| `CloudflareClient.swift` | Cloudflare requests: the token check, finding the one matching record, and changing its content |
| `HTTPTransport.swift` | Web requests (redirects refused), a pass's deadline and retries, and public address discovery |
| `IPAddress.swift` | Which addresses count as public |
| `NetworkObserver.swift` | Whether the network allows a pass: sleep, connection, and the designated network's router |
| `UpdateCoordinator.swift` | Running one pass at a time, deciding each record's update, and reporting how each pass ended, with the settings it read (`PassResult`) |
| `CheckScheduler.swift` | When a host's checks run: keeping a network change pending until a pass on the new network completes, retries and server back-off, and the app's and the helper's waits between checks |

- The engine uses only Apple's frameworks. It must not depend on SwiftUI, an
  app lifecycle, or any host's identity, App Group, Keychain group or XPC
  service.
- **Tests:** `UpdateCoordinatorTests.swift`, `CheckSchedulerTests.swift` and
  `Fixtures.swift` import `KiteEngine` plainly, so the compiler limits them to
  the public interface. The other tests use `@testable import` because they
  check internal parts.
- **Packages:** none.

## Tools

Where each tool the commands above need lives, and how to get it back if it goes
missing:

| Tool | Where it is | If it goes missing |
| --- | --- | --- |
| Xcode, the version recorded above | `/Applications/Xcode.app`, selected with `xcode-select`: `xcode-select -p` prints `/Applications/Xcode.app/Contents/Developer` | Ryan reinstalls that version from the Mac App Store or Apple's developer downloads, opens it once to finish its setup, then selects it with `sudo xcode-select -s /Applications/Xcode.app`. These steps need his Apple Account and password. |
| `swift` and `git` | `/usr/bin/swift` and `/usr/bin/git`, which are part of macOS and run the selected Xcode's Swift and Git | Restore Xcode, as above. |
| `gh`, for the release steps | `/opt/local/bin/gh`, installed with MacPorts | Ryan reinstalls it with `sudo port install gh` and signs in with `gh auth login`. |

## Releases

A KiteEngine release is an annotated version tag on a commit of `main`. It has
no GitHub release, download or signing of its own, because KiteEngine is
compiled into Kite and signed with it. Kite pins an exact KiteEngine commit, and
a package is released before the app that uses it, so a KiteEngine tag goes on
the commit that Kite's release pins.

- **Approval:** each release needs Ryan's own yes, naming the version and the
  commit. Approval to merge isn't approval to release.
- **Tags:** `X.Y.Z`, with no `v`, such as `0.1.0`. Each tag is annotated, with
  a message that names its author and version, such as
  `[Claude] KiteEngine 0.1.0`, and isn't signed. A tag is never moved or
  deleted; fixing a mistaken tag is Ryan's decision.
- **Tag protection:** no tag is made until the tag ruleset "Protect release
  tags" is active. It covers every tag (`~ALL`) and blocks deleting, moving or
  force-pushing one. It has no bypass, so it binds Claude and Codex too.
  Creating or changing it is a repository setting, so it's Ryan's decision. To
  check it, find its ID with `gh api repos/fahlman/KiteEngine/rulesets`. Then
  `gh api repos/fahlman/KiteEngine/rulesets/<ID>` must show target `tag`,
  enforcement `active`, `~ALL` under `conditions.ref_name.include` with nothing
  under `exclude`, the `deletion`, `update` and `non_fast_forward` rules, and
  no bypass actors.
- **Release paths and holds:** releases are published only by hand: an agent
  pushes a tag, after Ryan's yes. KiteEngine has no workflow,
  scheduled job or other automation, so nothing can release on its own and
  there's no job switch:
  `gh api repos/fahlman/KiteEngine/actions/workflows --jq .total_count` prints
  `0`. A written hold, here or on the release's issue, binds the hand path:
  never tag through one. A workflow or job that could tag or publish needs a
  switch recorded here before it's added. Adding one is release work, so it
  needs Ryan's task.

The release's owner takes these steps in order, recording each on the release's
issue:

1. **Find the commit.** It's the KiteEngine revision that Kite's release builds
   against: the `revision` under KiteEngine's package `requirement` in Kite's
   `Kite.xcodeproj/project.pbxproj`, on Kite's `main` or on the approved head of
   the Kite pull request that sets it. After `git fetch origin`,
   `git merge-base --is-ancestor <commit> origin/main` must succeed.
2. **Run the release checks** from [Checks](#checks) on that commit, as one
   light run.
3. **Ask Ryan** through the coordinator, naming the version and the commit.
4. **Tag that commit and push only its tag:**

   ```sh
   git tag --no-sign -a <version> <commit> -m "[Claude] KiteEngine <version>" &&
     git push --signed=false --no-follow-tags origin refs/tags/<version>:refs/tags/<version>
   ```

   Stop if either command fails, including because the tag already exists here,
   and record it on the release's issue. Never replace or delete that tag. If
   only the push failed, run the push alone again, once
   `git cat-file -p refs/tags/<version>` shows the approved commit and this
   message.

5. **Show that it's published.**
   `git ls-remote origin refs/tags/<version> 'refs/tags/<version>^{}'` must
   print the tag, and on its `^{}` line, the commit. Then, as one light run, a
   scratch package outside the checkout that depends on
   `.package(url: "https://github.com/fahlman/KiteEngine.git", exact: "<version>")`
   must resolve it with `swift package resolve`, and its `Package.resolved` must
   show that version at that commit.
6. **Record** the version, tag, commit, checks and toolchain on the release's
   issue, and tell the coordinator that Kite's release can use it.

## Project rules

- **Creation:** Ryan approved creating this repository on 2026-12-09, when he
  asked to "Plan and execute the split" and chose the name KiteEngine.
- **Product rules:** Kite's `PLAN.md` and `REPO_AGENTS.md` in fahlman/Kite own
  the update behavior and its safeguards. Change them together with this
  package's behavior.
- **Saved formats:** settings (`Configuration.plist`, schema 1) and status
  (`Status.plist`, schema 2) are binary property lists that installed copies of
  Kite already hold. Change them only with a new schema version and a migration
  that Kite's plan approves.
- **Public interface:** Kite uses only the public interface. When you change it
  on purpose, say so in the PR and update Kite in step.
- **Licensing:** MIT, in `LICENSE`, with "Copyright (c) 2026 Ryan Fahlsing".
  Ryan chose the MIT license for KiteEngine and approved publishing it on GitHub
  ([decision](https://github.com/fahlman/KiteEngine/issues/1#issuecomment-7663246975)).
  It became public on 2026-12-13, with the steps recorded in
  [fahlman/KiteEngine#3](https://github.com/fahlman/KiteEngine/issues/3). The
  Kite app's code became public under the MIT license too, on 2026-12-14
  ([fahlman/Kite#20](https://github.com/fahlman/Kite/issues/20)). Any other
  licensing or publishing change, such as another license or a release, still
  needs Ryan's decision first.
