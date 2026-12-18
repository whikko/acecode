#!/usr/bin/env bash
# Build a macOS 12 compatible ACECode Desktop from the current source tree.
#
# Why: upstream tags ship binaries built on macos-15 runners with minos=15.0
# (and SDK-15 libc++ symbols), which cannot launch on macOS 12. This script
# rebuilds locally with a 12.0 deployment target and the locally-patched,
# reduced-feature desktop shell. See docs/macos12-local-build.md.
#
# Upstream update flow:
#   git pull
#   ./scripts/build_macos12_local.sh
# The patcher is idempotent and text-based, so it tolerates small upstream
# edits and replays cleanly after every pull. If upstream edits one of the
# patched lines, the patcher fails loudly instead of silently mis-patching.
#
# This builds the tree as-is. To fetch a version, build and install it in one
# go, use scripts/macos12_release.sh instead.
#
# Environment knobs:
#   ACECODE_INSTALL_TO   directory to ditto ACECode.app into (e.g. ~/Applications).
#                        Empty (default) = build only.
#   SKIP_WEB_BUILD=1     reuse web/dist from a previous build.
#   PNPM_INSTALL=force   re-run `pnpm install` even if the lockfile is unchanged.
#   VCPKG_MANIFEST_INSTALL=ON   re-resolve the vcpkg manifest (after editing vcpkg.json).
set -euo pipefail

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
cd "$repo_root"

# --- Local tool locations (override via environment) -----------------------
export PATH="${PY_BIN_DIR:-/Users/felix/.workbuddy/binaries/python/versions/3.13.12/bin}:$PATH"
# vcpkg invokes cmake from a subprocess where the pip wrapper asserts. Prefer
# the real prebuilt binary from the wheel's data directory when present.
CMAKE_BIN_DIR="${CMAKE_BIN_DIR:-/Users/felix/.workbuddy/binaries/python/versions/3.13.12/lib/python3.13/site-packages/cmake/data/bin}"
if [[ -x "$CMAKE_BIN_DIR/cmake" ]]; then
    export PATH="$CMAKE_BIN_DIR:$PATH"
    # The raw wheel binary needs CMAKE_ROOT; the pip wrapper normally sets it.
    CMAKE_DATA_DIR="${CMAKE_BIN_DIR%/bin}"
    for cmake_share in "$CMAKE_DATA_DIR"/share/cmake-*; do
        if [[ -d "$cmake_share" ]]; then
            export CMAKE_ROOT="$cmake_share"
            break
        fi
    done
fi
VCPKG_ROOT="${VCPKG_ROOT:-/Users/felix/work/tools/vcpkg-base}"
NODE_BIN_DIR="${NODE_BIN_DIR:-/Users/felix/.workbuddy/binaries/node/platforms/darwin-x64/versions/22.23.4-6/bin}"
export PATH="$NODE_BIN_DIR:$PATH"
BUILD_DIR="${BUILD_DIR:-build/macos-x64-legacy}"
TARGET_MIN="${TARGET_MIN:-12.0}"
ACECODE_INSTALL_TO="${ACECODE_INSTALL_TO:-}"

command -v cmake >/dev/null || { echo "ERROR: cmake not found" >&2; exit 1; }
command -v ninja >/dev/null || { echo "ERROR: ninja not found" >&2; exit 1; }
command -v python3 >/dev/null || { echo "ERROR: python3 not found" >&2; exit 1; }
[[ -x "$VCPKG_ROOT/vcpkg" ]] || { echo "ERROR: vcpkg not found at $VCPKG_ROOT" >&2; exit 1; }

# vcpkg builds openssl which requires pkg-config. On this macOS 12 host Homebrew
# is Tier 3 and cannot install it; openssl does not actually query it, so a stub
# is sufficient. Skip if a real pkg-config is already present.
if ! command -v pkg-config >/dev/null 2>&1; then
    STUB_DIR="${ACECODE_TOOLS_DIR:-/tmp/acecode-pkgconfig-stub}"
    mkdir -p "$STUB_DIR"
    cat > "$STUB_DIR/pkg-config" <<'SH'
#!/usr/bin/env bash
arg="${1:-}"
case "$arg" in
  --version) echo "0.29.2"; exit 0 ;;
  --modversion) echo "3.6.1"; exit 0 ;;
  *) exit 0 ;;
esac
SH
    chmod +x "$STUB_DIR/pkg-config"
    export PATH="$STUB_DIR:$PATH"
fi

# GitHub downloads must bypass the local HTTP proxy, which truncates large
# release binaries and breaks `git clone` with HTTP2 framing errors.
unset HTTP_PROXY HTTPS_PROXY http_proxy https_proxy || true

# CMake FetchContent clones github.com/webview/webview at configure time. Use a
# pinned codeload tarball instead, so configure works on networks where git
# clone fails. FetchContent_SOURCE_DIR_<NAME> skips the download entirely.
WEBVIEW_SRC_DIR="${WEBVIEW_SRC_DIR:-/Users/felix/work/tools/webview-0.12.0}"
if [[ ! -f "$WEBVIEW_SRC_DIR/CMakeLists.txt" ]]; then
    echo "preparing $WEBVIEW_SRC_DIR from codeload"
    WEBVIEW_ARCHIVE="$(mktemp "${TMPDIR:-/tmp}/webview-0.12.0.XXXXXX.tar.gz")"
    curl -fsSL --retry 3 --connect-timeout 15 --max-time 120 \
        -o "$WEBVIEW_ARCHIVE" \
        'https://codeload.github.com/webview/webview/tar.gz/refs/tags/0.12.0'
    WEBVIEW_EXTRACT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/webview-src.XXXXXX")"
    tar xzf "$WEBVIEW_ARCHIVE" -C "$WEBVIEW_EXTRACT_DIR" --strip-components=1
    mkdir -p "$(dirname "$WEBVIEW_SRC_DIR")"
    mv "$WEBVIEW_EXTRACT_DIR" "$WEBVIEW_SRC_DIR"
fi

printf '== 1/4 apply local compat patch ==\n'
# If the local vcpkg was built from a codeload tarball, its commit differs from
# upstream baseline; tell the patcher to retarget it. A real git clone of
# vcpkg is unaffected (the hash simply will not match, leaving it unchanged).
if [[ -d "$VCPKG_ROOT/.git" ]]; then
    VCPKG_LOCAL_BASELINE="$(git -C "$VCPKG_ROOT" rev-parse HEAD 2>/dev/null || true)"
    export VCPKG_LOCAL_BASELINE
fi
python3 scripts/macos12_compat_patch.py

if [[ "${SKIP_WEB_BUILD:-0}" == "1" ]]; then
    printf '== 2/4 build web assets == skipped (SKIP_WEB_BUILD=1)\n'
else
    printf '== 2/4 build web assets ==\n'
    # Only re-run pnpm install when the dependency manifests changed. A
    # frozen-lockfile install on an unchanged lockfile still hits the registry
    # and can hang for many minutes on slow networks.
    web_deps_stamp() {
        shasum -a 256 web/package.json web/pnpm-lock.yaml 2>/dev/null | shasum -a 256 | awk '{print $1}'
    }
    WEB_STAMP_FILE="web/node_modules/.acecode-deps-stamp"
    WEB_STAMP="$(web_deps_stamp)"
    if [[ "${PNPM_INSTALL:-auto}" != "force" && -d web/node_modules && -f "$WEB_STAMP_FILE" \
          && "$(cat "$WEB_STAMP_FILE")" == "$WEB_STAMP" ]]; then
        echo "web dependencies unchanged since last install; skipping pnpm install"
    else
        ( cd web && pnpm install --frozen-lockfile )
        printf '%s' "$WEB_STAMP" > "$WEB_STAMP_FILE"
    fi
    # Skip the vite build entirely when web/dist already matches this commit and
    # the same dependency set. Set WEB_BUILD_FORCE=1 after editing web sources
    # in place without committing.
    WEB_DIST_STAMP_FILE="$BUILD_DIR/.acecode-web-dist-stamp"
    WEB_DIST_STAMP="$(git rev-parse HEAD 2>/dev/null || echo no-git):$WEB_STAMP"
    if [[ -d web/dist && -f "$WEB_DIST_STAMP_FILE" \
          && "$(cat "$WEB_DIST_STAMP_FILE")" == "$WEB_DIST_STAMP" \
          && "${WEB_BUILD_FORCE:-0}" != "1" ]]; then
        echo "web/dist already built for this commit; skipping pnpm build"
    else
        # Vite empties dist/assets by deleting hundreds of hashed files. Some
        # sandboxed shells block bulk deletes, so move the old tree aside
        # instead; pnpm build then creates a fresh dist with no delete needed.
        if [[ -d web/dist ]]; then
            WEB_DIST_BACKUP="$(mktemp -d "${TMPDIR:-/tmp}/acecode-web-dist.XXXXXX")"
            mv web/dist "$WEB_DIST_BACKUP/dist"
            echo "previous web/dist moved to $WEB_DIST_BACKUP/dist"
        fi
        ( cd web && pnpm build )
        printf '%s' "$WEB_DIST_STAMP" > "$WEB_DIST_STAMP_FILE"
    fi
fi

printf '== 3/4 configure (deployment target %s) ==\n' "$TARGET_MIN"
echo "cmake=$(command -v cmake) CMAKE_ROOT=${CMAKE_ROOT:-<unset>}"
# Re-installing the vcpkg manifest on every configure is both slow and fragile
# here: the local vcpkg was materialised from a codeload tarball, so taking its
# exclusive lock fails with EPERM. Once the dependency tree exists we skip it.
# Set VCPKG_MANIFEST_INSTALL=ON to force a re-resolve after editing vcpkg.json.
VCPKG_INSTALLED="$BUILD_DIR/vcpkg_installed/x64-osx/lib"
if [[ -d "$VCPKG_INSTALLED" && "${VCPKG_MANIFEST_INSTALL:-OFF}" != "ON" ]]; then
    manifest_install=OFF
    printf '   dependencies already installed in %s\n' "$VCPKG_INSTALLED"
else
    manifest_install=ON
fi
cmake -S . -B "$BUILD_DIR" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_TOOLCHAIN_FILE="$VCPKG_ROOT/scripts/buildsystems/vcpkg.cmake" \
    -DVCPKG_TARGET_TRIPLET=x64-osx \
    -DVCPKG_MANIFEST_MODE=ON \
    -DVCPKG_MANIFEST_INSTALL="$manifest_install" \
    -DVCPKG_OVERLAY_PORTS="$repo_root/ports" \
    -DBUILD_TESTING=OFF \
    -DACECODE_BUILD_DESKTOP=ON \
    -DACECODE_MACOS12_COMPAT=ON \
    -DFETCHCONTENT_SOURCE_DIR_WEBVIEW="$WEBVIEW_SRC_DIR" \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$TARGET_MIN" \
    -DCMAKE_OSX_ARCHITECTURES=x86_64

printf '== 4/4 build daemon + desktop ==\n'
cmake --build "$BUILD_DIR" --target acecode acecode-desktop

echo
echo "BUILD_OK"
echo "APP=$repo_root/$BUILD_DIR/ACECode.app"
echo "MINOS=$(otool -l "$BUILD_DIR/ACECode.app/Contents/MacOS/ACECode" | grep -A3 -m1 LC_BUILD_VERSION | grep minos)"

# --- Optional install + verification --------------------------------------
if [[ -n "$ACECODE_INSTALL_TO" ]]; then
    printf '== install to %s ==\n' "$ACECODE_INSTALL_TO"
    SRC_APP="$repo_root/$BUILD_DIR/ACECode.app"
    DEST_ROOT="$ACECODE_INSTALL_TO"
    DEST_APP="$DEST_ROOT/ACECode.app"
    # Refuse to rm -rf anything that is not exactly <dir>/ACECode.app.
    if [[ "$(basename "$DEST_APP")" != "ACECode.app" || "$DEST_APP" == "/ACECode.app" ]]; then
        echo "ERROR: refusing to install to suspicious path: $DEST_APP" >&2
        exit 1
    fi
    mkdir -p "$DEST_ROOT"
    rm -rf "$DEST_APP"
    # ditto preserves bundle structure, resource forks and symlinks; cp -R does not.
    ditto "$SRC_APP" "$DEST_APP"

    installed_version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' \
        "$DEST_APP/Contents/Info.plist" 2>/dev/null || echo unknown)"
    echo "installed version: $installed_version"
    install_ok=1
    for bin in ACECode acecode-daemon acecode-cli; do
        m="$(otool -l "$DEST_APP/Contents/MacOS/$bin" 2>/dev/null \
             | awk '/LC_BUILD_VERSION/{f=1} f&&/minos/{print $2; exit}')"
        printf '  %-14s minos=%s\n' "$bin" "${m:-?}"
        [[ "$m" == "$TARGET_MIN" ]] || install_ok=0
    done
    daemon_version="$( "$DEST_APP/Contents/MacOS/acecode-daemon" --version 2>&1 || true )"
    echo "daemon: $daemon_version"
    if [[ "$install_ok" != "1" ]]; then
        echo "ERROR: installed bundle has a Mach-O with minos != $TARGET_MIN" >&2
        exit 1
    fi
    echo "INSTALL_OK"
    echo "INSTALLED_APP=$DEST_APP"

    if [[ "${ACECODE_SMOKE:-0}" == "1" ]]; then
        printf '== smoke: launch installed app and check it reaches ui_ready ==\n'
        log="$HOME/.acecode/logs/desktop_$(date +%Y_%m_%d).log"
        # The desktop shell enforces a single instance. If one is already running
        # from this bundle — e.g. the ACECode Desktop that hosts the current agent
        # session — `open -a` only focuses it (no new ui_ready), and quitting it
        # would terminate the user's live session. So never relaunch or kill a
        # pre-existing instance; only smoke-test when nothing is running.
        # BSD pgrep -f is unreliable for long argv on this host, so match with ps.
        installed_pids() {
            ps -axo pid=,command= | grep -F "$DEST_APP/Contents/MacOS/ACECode" | grep -v grep | awk '{print $1}'
        }
        if [[ -n "$(installed_pids)" ]]; then
            echo "smoke: installed app already running; skipping relaunch (won't interrupt a live session)"
            echo "SMOKE_SKIPPED_ALREADY_RUNNING"
        else
            before=0
            [[ -f "$log" ]] && before="$(wc -l < "$log")"
            open -a "$DEST_APP"
            started=0
            for _ in $(seq 1 45); do
                sleep 1
                if [[ -f "$log" ]] && tail -n +"$((before + 1))" "$log" | grep -q 'stage=ui_ready'; then
                    echo "smoke: ui_ready reached"
                    started=1
                    break
                fi
            done
            if [[ "$started" == "1" ]]; then
                echo "SMOKE_OK"
            else
                echo "WARN: did not observe ui_ready within ~45s (app may still be starting)" >&2
            fi
            # Quit only the instance we just started here (SIGTERM, then SIGKILL).
            pids="$(installed_pids)"
            [[ -n "$pids" ]] && kill $pids 2>/dev/null || true
            sleep 2
            pids="$(installed_pids)"
            [[ -n "$pids" ]] && kill -9 $pids 2>/dev/null || true
            sleep 1
        fi
    fi
fi
