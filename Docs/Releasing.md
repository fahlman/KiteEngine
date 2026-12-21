# Releasing KiteEngine

Read this before any release work. It holds only the steps. `REPO_AGENTS.md`
holds everything they rely on:

- [Releases](../REPO_AGENTS.md#releases): the approval, tag style, tag
  protection, release paths and holds, which apply to every step and every
  retry.
- [Release commands](../REPO_AGENTS.md#release-commands): the exact commands.
- [Checks](../REPO_AGENTS.md#checks): what the release checks are.

The release's owner takes these steps in order, recording each on the release's
issue:

1. **Find the commit.** It's the KiteEngine revision that Kite's release builds
   against: the `revision` under KiteEngine's package `requirement` in Kite's
   `Kite.xcodeproj/project.pbxproj`, on Kite's `main` or on the approved head of
   the Kite pull request that sets it. The command that checks that the commit
   is on `main` must succeed.
2. **Run the release checks** from [Checks](../REPO_AGENTS.md#checks) on that
   commit, as one light run.
3. **Ask Ryan** through the coordinator, naming the version and the commit.
4. **Tag that commit and push only its tag,** with step 4's
   [commands](../REPO_AGENTS.md#release-commands).

   Stop if either command fails, including because the tag already exists here,
   and record it on the release's issue. Never replace or delete that tag. If
   only the push failed, run the push alone again, once reading the local tag
   shows the approved commit and the message in the tag command.

5. **Show that it's published.** Reading the published tag must print the tag,
   and on its `^{}` line, the commit. Then, as one light run, a scratch package
   outside the checkout that depends on
   `.package(url: "https://github.com/fahlman/KiteEngine.git", exact: "<version>")`
   must resolve it, and its `Package.resolved` must show that version at that
   commit.
6. **Record** the version, tag, commit, checks and toolchain on the release's
   issue, and tell the coordinator that Kite's release can use it.
