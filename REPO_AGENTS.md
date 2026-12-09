# KiteEngine — Project Profile

## Status and owning documents

Bootstrap. The engine's code moves here from Kite in
[fahlman/KiteEngine#1](https://github.com/fahlman/KiteEngine/issues/1), which
[fahlman/Kite#14](https://github.com/fahlman/Kite/issues/14) coordinates.

- Read `AGENTS.md` for the installed shared rules and their linked workflow
  guides. `CLAUDE.md` points to the same entry point.
- Ryan approved creating this repository on 2026-12-09, when he asked to "Plan
  and execute the split" and chose the name KiteEngine. Ownership, evidence and
  handoffs are recorded in fahlman/KiteEngine#1 and fahlman/Kite#14.

## Purpose, scope, and identity

KiteEngine is the Cloudflare dynamic DNS engine behind Kite, packaged so other
Mac apps can use it without Kite's menu bar app. Ryan's reason for the split is
that someone may dislike Kite's menu-bar-only design but want the engine.

- **Kind:** a library. It is a standalone Swift package with `Package.swift` at
  the repository root, and it builds no app, so it has no Xcode project.
- **Names:** repository and package `KiteEngine`, on GitHub as the private
  repository `fahlman/KiteEngine`. The library product and its module are also
  `KiteEngine`. The first PR records the test target's name and the test-only
  tool's name.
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
- **Product rules:** Kite's `PLAN.md` and `REPO_AGENTS.md` in fahlman/Kite own
  the update behavior and its safeguards. Change them together with this
  package's behavior.
- **Licensing:** private, with no license file. Kite's profile records "no
  open-source license", but in chat on 2026-12-09 Ryan described Kite as one of
  his open-source projects. Publishing or licensing this package needs Ryan's
  decision first.
- **Users:** Kite, which pins an exact reviewed commit of this package.
- **Dependencies:** none.

## Platform and toolchain

Checked on 2026-12-09 on Apple's and Swift's release pages:
- Apple's [Xcode requirements](https://developer.apple.com/xcode/system-requirements/)
  list Xcode 27.2 with the macOS 27.2 SDK as the newest release. Xcode 27.3 is
  beta 2.
- Apple's [security releases](https://support.apple.com/en-us/100100) name macOS
  27.2.1 (09 Nov 2026) as the latest macOS.
- [Swift.org](https://www.swift.org/install/macos/) offers Swift 6.4.3.

| Setting | Required value |
| --- | --- |
| Xcode | 27.2, build `27B52`, selected with `xcode-select` |
| Swift compiler | Apple Swift 6.4.2 (`swiftlang-6.4.2.1.9`), the compiler bundled with Xcode 27.2; no separate toolchain |
| Swift language mode | Swift 6 |
| macOS SDK | 27.2 |
| Minimum deployment target | macOS 27.2.1 |
| Architectures | `arm64` only |

**Compiler exception.** KiteEngine builds into Kite, which ships through the Mac
App Store. Swift.org's
[package installer page](https://www.swift.org/install/macos/package_installer/)
says App Store submissions must be built with the Swift that ships inside Xcode.
So, like Kite, this package uses Xcode 27.2's Swift 6.4.2 and not Swift.org's
6.4.3. Ryan decided this exception for Kite on 2026-12-05
([fahlman/Kite#2](https://github.com/fahlman/Kite/pull/2#issuecomment-7433981067)).
Don't select a toolchain with `-toolchain` or `TOOLCHAINS`. A compiler upgrade
comes with a newer stable Xcode, together with Kite.

## Build, test, and release commands

Pending bootstrap. The first PR, fahlman/KiteEngine#1, adds the package and
replaces this section with the exact build and test commands.

- **Automated GitHub checks:** none. No runner has macOS 27.2.1 and Xcode 27.2,
  so the local commands are required.
- **Release:** no release process is approved. Kite pins an exact reviewed
  commit on `main`. Tags and releases need Ryan's approval.

Before builds and tests, reread the shared reservation list,
[fahlman/AgentGuidelines#22](https://github.com/fahlman/AgentGuidelines/issues/22),
and check for automatic jobs. Record every attempt, with its exact revision, in
its issue or PR.
