# KiteEngine

KiteEngine is the Cloudflare dynamic DNS engine behind Kite, Ryan Fahlsing's
menu bar app for macOS. It keeps existing Cloudflare A and AAAA records pointed
at the Mac's current public address. Other Mac apps can use it with their own
interface, without Kite's menu bar design.

The engine's code moves here from Kite in
[fahlman/KiteEngine#1](https://github.com/fahlman/KiteEngine/issues/1),
coordinated by [fahlman/Kite#14](https://github.com/fahlman/Kite/issues/14).
Until that lands, this repository holds only its rules.

The repository is private and has no license. See `REPO_AGENTS.md` for the
project's decisions, toolchain and commands.
