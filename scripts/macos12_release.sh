#!/usr/bin/env bash
# One-stop macOS 12 build for ACECode Desktop: fetch a version, apply the local
# compat patch, build, and (optionally) install to ~/Applications.
#
#   ./scripts/macos12_release.sh                # latest upstream master
#   ./scripts/macos12_release.sh 1.0.55         # a release tag (v-prefix optional)
#   ./scripts/macos12_release.sh v1.0.55 --smoke
#   ./scripts/macos12_release.sh latest --no-install
#
# Why this exists and what the patch does: see docs/macos12-local-build.md.
#
# Defaults are tuned to this machine, but every path is overridable:
#   ACECODE_UPSTREAM_URL  upstream repo (default tmoonlight/acecode; the git
#                         "origin" here is a fork that lags behind).
#   ACECODE_INSTALL_TO    install directory (default ~/Applications).
#   BUILD_DIR             build directory (default build/macos-x64-legacy).
# Everything else (cmake/ninja/node/vcpkg locations) is handled by
# build_macos12_local.sh.
#
# Safety: this refuses to run if the working tree has changes other than the
# known compat-patch edits and helper scripts. Revert those first.
set -euo pipefail

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
cd "$repo_root"

UPSTREAM_URL="${ACECODE_UPSTREAM_URL:-https://github.com/tmoonlight/acecode}"
INSTALL_TO="${ACECODE_INSTALL_TO:-$HOME/Applications}"
DO_INSTALL=1
DO_BUILD=1
DO_SMOKE=0
BUILD_DIR_OVERRIDE=""
VERSION=""

# Tracked files the compat patch is allowed to modify.
PATCH_FILES=(
    "CMakeLists.txt"
    "cmake/acecode_desktop.cmake"
    "src/adapters/plugin_install/plugin_install.cpp"
    "src/apps/desktop/agent_browser_host_mac.mm"
    "src/host/channels/core/host.cpp"
    "vcpkg-configuration.json"
)
# Untracked helper files this workflow owns (and may also be edited while
# iterating on the workflow itself; tracked-or-untracked both allowed).
OWN_UNTRACKED=(
    "scripts/build_macos12_local.sh"
    "scripts/macos12_compat_patch.py"
    "scripts/macos12_release.sh"
    "docs/macos12-local-build.md"
    ".acecode/skills/macos12-desktop-build/SKILL.md"
)

usage() {
    sed -n '2,20p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --no-install)   DO_INSTALL=0 ;;
        --no-build)     DO_BUILD=0 ;;
        --smoke)        DO_SMOKE=1 ;;
        --install-to)   INSTALL_TO="$2"; shift ;;
        --build-dir)    BUILD_DIR_OVERRIDE="$2"; shift ;;
        --upstream)     UPSTREAM_URL="$2"; shift ;;
        -h|--help)      usage; exit 0 ;;
        -*)             echo "unknown option: $1" >&2; usage >&2; exit 2 ;;
        *)              VERSION="$1" ;;
    esac
    shift
done
VERSION="${VERSION:-latest}"

die() { echo "ERROR: $*" >&2; exit 1; }
info() { printf '== %s ==\n' "$*"; }

in_list() { local needle="$1"; shift; local x; for x in "$@"; do [[ "$x" == "$needle" ]] && return 0; done; return 1; }

# Refuse if the tree carries edits we did not make (would be clobbered by checkout).
check_working_tree() {
    local unexpected=()
    local line xy path
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        xy="${line:0:2}"
        path="${line:3}"
        path="${path##* -> }"   # renames: keep the destination
        if [[ "$xy" == "??" ]]; then
            in_list "$path" "${OWN_UNTRACKED[@]}" || unexpected+=("?? $path")
        elif [[ "$xy" == " M" || "$xy" == "M " || "$xy" == "MM" ]]; then
            in_list "$path" "${PATCH_FILES[@]}" || in_list "$path" "${OWN_UNTRACKED[@]}" || unexpected+=("$xy $path")
        else
            unexpected+=("$xy $path")
        fi
    done < <(git status --porcelain)
    if [[ ${#unexpected[@]} -gt 0 ]]; then
        echo "Working tree has changes this tool does not own:" >&2
        printf '  %s\n' "${unexpected[@]}" >&2
        die "commit/stash them (or revert the patch) before running this script."
    fi
}

git_fetch() {
    # HTTP/2 framing errors are intermittent against GitHub here; HTTP/1.1 is stable.
    # lowSpeed* aborts a stalled transfer instead of hanging forever (the
    # best-effort tag refresh would otherwise block a rerun on a flaky link).
    git -c http.version=HTTP/1.1 -c http.postBuffer=524288000 \
        -c http.lowSpeedLimit=1000 -c http.lowSpeedTime=30 "$@"
}

# ---------------------------------------------------------------------------
info "preflight"
git rev-parse --git-dir >/dev/null 2>&1 || die "not a git repository: $repo_root"
check_working_tree

orig_branch="$(git symbolic-ref --short -q HEAD || true)"
orig_sha="$(git rev-parse --short HEAD)"
echo "current: ${orig_branch:-<detached>} @ $orig_sha"

# The vcpkg baseline override is only reverted/applied when VCPKG_LOCAL_BASELINE
# is set, so export it up front. Harmless if the patcher never needs it.
if [[ -d "${VCPKG_ROOT:-/Users/felix/work/tools/vcpkg-base}/.git" ]]; then
    export VCPKG_LOCAL_BASELINE="$(git -C "${VCPKG_ROOT:-/Users/felix/work/tools/vcpkg-base}" rev-parse HEAD 2>/dev/null || true)"
fi

# Resolve the target BEFORE touching the worktree: fetching does not modify it.
if [[ "$VERSION" == "latest" ]]; then
    info "fetch upstream master"
    git_fetch fetch "$UPSTREAM_URL" master
    TARGET_REF="$(git rev-parse FETCH_HEAD)"
    TARGET_LABEL="master@$(git rev-parse --short FETCH_HEAD)"
else
    case "$VERSION" in
        v[0-9]*) tag="$VERSION"; is_tag=1 ;;
        [0-9]*)  tag="v$VERSION"; is_tag=1 ;;
        *)       is_tag=0 ;;
    esac
    if [[ "$is_tag" == "1" ]]; then
        if git rev-parse "refs/tags/$tag^{commit}" >/dev/null 2>&1; then
            # Already cached locally; refresh best-effort so a flaky network
            # does not block a rerun of a version we already have.
            info "tag $tag present locally; refreshing best-effort"
            git_fetch fetch --force "$UPSTREAM_URL" "+refs/tags/$tag:refs/tags/$tag" 2>/dev/null || true
        else
            info "fetch tag $tag"
            git_fetch fetch --force "$UPSTREAM_URL" "+refs/tags/$tag:refs/tags/$tag" \
                || die "cannot fetch tag $tag from $UPSTREAM_URL"
        fi
        # Tags may be annotated; peel to the underlying commit for comparisons.
        TARGET_REF="$(git rev-parse "refs/tags/$tag^{commit}")"
        TARGET_LABEL="$tag"
    else
        info "fetch ref $VERSION"
        git_fetch fetch "$UPSTREAM_URL" "$VERSION" || die "cannot fetch ref $VERSION"
        TARGET_REF="$(git rev-parse FETCH_HEAD)"
        TARGET_LABEL="$VERSION"
    fi
fi
echo "target: $TARGET_LABEL ($(git rev-parse --short "$TARGET_REF"))"

cur_sha="$(git rev-parse HEAD)"
patch_applied=0
python3 scripts/macos12_compat_patch.py --check >/dev/null 2>&1 && patch_applied=1

if [[ "$cur_sha" == "$TARGET_REF" && "$patch_applied" == "1" ]]; then
    # Already on the requested version with the patch applied. Do not touch the
    # tree, so object timestamps stay valid and a rerun is a fast no-op build.
    info "already at $TARGET_LABEL with patch applied; nothing to change"
else
    # If HEAD already contains the target and the only difference is this
    # workflow's own files (scripts/docs/skill committed on top of the release
    # tag), build in place instead of detaching away from that commit — a
    # checkout to the bare tag would delete the very scripts being run.
    target_is_ancestor=0
    git merge-base --is-ancestor "$TARGET_REF" "$cur_sha" 2>/dev/null && target_is_ancestor=1
    extra_all_own=1
    if [[ "$target_is_ancestor" == "1" && "$cur_sha" != "$TARGET_REF" ]]; then
        while IFS= read -r p; do
            [[ -z "$p" ]] && continue
            in_list "$p" "${OWN_UNTRACKED[@]}" || extra_all_own=0
        done < <(git diff --name-only "$TARGET_REF" "$cur_sha")
    fi
    # Tracked files modified outside the workflow's own set (patch files are
    # reverted separately below, so they are not considered here).
    unowned_dirty() {
        local line xy path
        while IFS= read -r line; do
            [[ -z "$line" ]] && continue
            xy="${line:0:2}"; path="${line:3}"; path="${path##* -> }"
            in_list "$path" "${OWN_UNTRACKED[@]}" && continue
            echo "$xy $path"
        done < <(git status --porcelain --untracked-files=no)
    }

    if [[ "$target_is_ancestor" == "1" && "$extra_all_own" == "1" ]]; then
        if [[ "$patch_applied" == "1" ]]; then
            info "HEAD already contains $TARGET_LABEL (only workflow files ahead); building in place"
        else
            info "HEAD already contains $TARGET_LABEL (only workflow files ahead); applying patch"
            python3 scripts/macos12_compat_patch.py
        fi
    else
        # Reverse before moving the tree, so a failed checkout leaves upstream-clean
        # sources behind rather than a half-applied patch. Reverse is idempotent.
        if [[ "$patch_applied" == "1" ]]; then
            info "revert local compat patch"
            python3 scripts/macos12_compat_patch.py --reverse
        fi
        if [[ -n "$(unowned_dirty)" ]]; then
            unowned_dirty >&2
            die "tracked files still modified after reverting the patch; resolve manually."
        fi

        if [[ "$cur_sha" == "$TARGET_REF" ]]; then
            info "already at $TARGET_LABEL"
        elif [[ -n "$orig_branch" ]] && git merge-base --is-ancestor "$cur_sha" "$TARGET_REF"; then
            # Fast-forward on the current branch (the common "latest" case).
            info "fast-forward $orig_branch -> $TARGET_LABEL"
            git merge --ff-only "$TARGET_REF"
        else
            # Older/other tag, or detached state: detach at the exact commit.
            info "check out $TARGET_LABEL (detached)"
            git checkout --detach "$TARGET_REF" >/dev/null 2>&1 || die "git checkout failed"
        fi

        info "apply local compat patch"
        python3 scripts/macos12_compat_patch.py
    fi
fi

src_version="$(grep -m1 'project(acecode VERSION' CMakeLists.txt | sed -E 's/.*VERSION ([0-9.]+).*/\1/')"
echo "source version: ${src_version:-unknown}"

# ---------------------------------------------------------------------------
if [[ "$DO_BUILD" == "0" ]]; then
    info "skipping build (--no-build)"
else
    build_env=(BUILD_DIR="${BUILD_DIR_OVERRIDE:-build/macos-x64-legacy}")
    if [[ "$DO_INSTALL" == "1" ]]; then
        build_env+=(ACECODE_INSTALL_TO="$INSTALL_TO")
    fi
    if [[ "$DO_SMOKE" == "1" ]]; then
        build_env+=(ACECODE_SMOKE=1)
    fi
    info "build (this takes ~30-60 min on a cold tree)"
    env "${build_env[@]}" ./scripts/build_macos12_local.sh
fi

# ---------------------------------------------------------------------------
echo
echo "DONE version=${src_version:-?} target=$TARGET_LABEL"
if [[ "$DO_INSTALL" == "1" && "$DO_BUILD" == "1" ]]; then
    echo "installed: $INSTALL_TO/ACECode.app"
fi
# Report the actual post-run state, not where we started.
now_branch="$(git symbolic-ref --short -q HEAD || true)"
if [[ "$now_branch" != "" ]]; then
    echo "source is on branch '$now_branch' @ $(git rev-parse --short HEAD)"
else
    echo "source is detached @ $(git rev-parse --short HEAD)"
    echo "to go back: revert the patch (python3 scripts/macos12_compat_patch.py --reverse)"
    echo "            then: git checkout ${orig_branch:-master}   # was $orig_sha"
fi
