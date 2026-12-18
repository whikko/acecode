---
name: macos12-desktop-build
description: Fetch an upstream ACECode release tag, apply the local macOS 12 compatibility patch, build the desktop app with deployment target 12.0, and install it to ~/Applications on an AppleClang 14 / macOS 12 host. Use when asked to pull a version and produce a macOS 12-compatible ACECode Desktop locally, or to repair/rerun that workflow.
platforms: [macos]
compatibility: AppleClang 14 / macOS 12.7.x / x86_64 host, local vcpkg + webview source
metadata:
  tags: [packaging, macos, macos12, desktop, local-build]
---

# macOS 12 Desktop Build & Install

One-command workflow that turns an upstream release into a runnable ACECode
Desktop bundle on this macOS 12 / x86_64 / AppleClang 14 host. Upstream official
packages are built on `macos-15` runners with `minos=15.0` and SDK-15 libc++
symbols, so they cannot launch here; the only reliable fix is a local rebuild
with `CMAKE_OSX_DEPLOYMENT_TARGET=12.0` plus a small source patch that skips the
macOS 14-only helpers. Full rationale and history: [docs/macos12-local-build.md](../../docs/macos12-local-build.md).

## Use it

```bash
cd <repo-root>
./scripts/macos12_release.sh 1.0.56 --smoke     # fetch tag + patch + build + install + verify
./scripts/macos12_release.sh                    # latest upstream master
./scripts/macos12_release.sh 1.0.56 --no-install # build only
```

Flags: `--no-install`, `--no-build`, `--smoke`, `--install-to <dir>`,
`--build-dir <dir>`, `--upstream <url>`. Defaults: upstream
`https://github.com/tmoonlight/acecode` (the git `origin` here is a stale fork),
install dir `~/Applications`, build dir `build/macos-x64-legacy`.

Only build the current source tree (no version switch): run
`[scripts/build_macos12_local.sh](../../scripts/build_macos12_local.sh)` directly,
optionally with `ACECODE_INSTALL_TO="$HOME/Applications" ACECODE_SMOKE=1`.

## What happens

1. `scripts/macos12_compat_patch.py` applies an idempotent, text-anchored patch
   (option `ACECODE_MACOS12_COMPAT`, skip the computer-use / iOS-sim helpers, guard
   three `WKWebsiteDataStore` macOS 14 APIs, fix two C++17 structured-binding lambda
   captures). It is reversible: `--check`, `--reverse`.
2. `scripts/build_macos12_local.sh` builds `web/dist` (skips if unchanged), configures
   with `-DACECODE_MACOS12_COMPAT=ON -DCMAKE_OSX_DEPLOYMENT_TARGET=12.0
   -DACECODE_BUILD_DESKTOP=ON -DVCPKG_TARGET_TRIPLET=x64-osx`, builds
   `acecode acecode-desktop`, then `ditto`s `ACECode.app` into the install dir and
   verifies every Mach-O `minos` plus `acecode-daemon --version`.
3. `--smoke` launches the installed app once and waits for `stage=ui_ready`.

## Environment prerequisites (this host)

- cmake / ninja: pip wheels under `/Users/felix/.workbuddy/binaries/python/versions/3.13.12`
  (script prepends them; the pip cmake needs `CMAKE_ROOT`, which the script sets).
- vcpkg: `/Users/felix/work/tools/vcpkg-base` (deps already installed under
  `build/macos-x64-legacy/vcpkg_installed`; the script passes
  `-DVCPKG_MANIFEST_INSTALL=OFF` to avoid a lock EPERM).
- webview: pinned source at `/Users/felix/work/tools/webview-0.12.0`
  (passed via `-DFETCHCONTENT_SOURCE_DIR_WEBVIEW`).
- pnpm: the node bin dir has no pnpm by default — run `corepack enable pnpm` once.
- Proxy: the local HTTP proxy truncates GitHub downloads; scripts `unset` it and use
  codeload tarballs where needed.

## Pitfalls (already handled, do not regress)

- **`--smoke` single instance**: the desktop shell enforces one instance. If the
  installed app is already running (including the ACECode Desktop hosting the agent
  session), relaunching only focuses it and killing it ends the session. The smoke
  step now detects a running instance and prints `SMOKE_SKIPPED_ALREADY_RUNNING`
  instead of relaunching/killing; it only launches when nothing is running, then
  quits only what it started.
- **`pgrep -f` / `pkill -f` are unreliable on this host** for long argv; match
  processes with `ps -axo pid=,command= | grep -F <path>` instead.
- **Patch anchors**: if upstream edits an anchored line, the patcher fails loudly
  with the missing anchor instead of mis-patching — update that anchor string.

## Expected result

`INSTALL_OK` with `minos=12.0` on `ACECode` / `acecode-daemon` / `acecode-cli`,
`daemon: acecode v<version>`, and (when it can launch) `SMOKE_OK` / `ui_ready`.
Installed bundle: `~/Applications/ACECode.app`.

## Revert the local patch

```bash
python3 scripts/macos12_compat_patch.py --reverse
git status --short   # only the helper scripts/docs remain untracked
```
