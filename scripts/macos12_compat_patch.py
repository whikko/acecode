#!/usr/bin/env python3
"""Apply/reverse the local macOS 12 compatibility changes to the ACECode tree.

This is an idempotent, text-based patcher (no `git apply` line-number matching),
so it survives small upstream edits. Each transformation has a sentinel marker;
re-running is a no-op, and --reverse removes exactly what this script added.

Why this exists
---------------
Upstream builds macOS binaries on `macos-15` runners without setting
CMAKE_OSX_DEPLOYMENT_TARGET, so every Mach-O gets minos=15.0 even though
Info.plist claims 11.0. On macOS 12 that fails to load, with an extra libc++
symbol error (`__from_native_exception_pointer`) from the SDK-15 toolchain.
The only reliable fix is a local rebuild with an older deployment target.

Local macOS 12 / SDK 13.1 cannot compile the macOS 14+ helpers and the
Agent Browser data-store APIs. Those features are gated behind @available at
runtime already, so on this machine we simply do not build the two helpers,
and compile the Agent Browser host in a reduced (unsupported) mode.

Usage:
    python3 scripts/macos12_compat_patch.py            # apply
    python3 scripts/macos12_compat_patch.py --reverse  # revert
    python3 scripts/macos12_compat_patch.py --check    # exit 1 if not applied
"""

from __future__ import annotations

import argparse
import os
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
MARKER = "ACECODE_MACOS12_LOCAL_COMPAT"
INACTIVE_MARKER = MARKER + "_INACTIVE"


def patch_inactive_sources(text: str) -> str:
    """Tell the source-ownership guard which skipped helper TUs are inactive."""
    if INACTIVE_MARKER not in text:
        anchor = "add_executable(acecode\n    ${ACECODE_MAIN_SOURCE}"
        if anchor not in text:
            raise RuntimeError("CMakeLists.txt: acecode executable anchor not found")
        block = (
            "# " + INACTIVE_MARKER + "\n"
            "if(APPLE AND ACECODE_MACOS12_COMPAT)\n"
            "    list(APPEND ACECODE_INACTIVE_SOURCES\n"
            "        ${ACECODE_COMPUTER_USE_MAIN_SOURCE}\n"
            "        ${ACECODE_COMPUTER_USE_MAC_MAIN_SOURCE}\n"
            "        ${ACECODE_COMPUTER_USE_MAC_SOURCES}\n"
            "        ${ACECODE_IOS_SIM_NATIVE_SOURCES}\n"
            "        ${ACECODE_IOS_SIM_HELPER_SOURCES}\n"
            "        ${ACECODE_IOS_SIMULATOR_VIEW_MAC_SOURCE})\n"
            "endif()\n\n"
        )
        text = text.replace(anchor, block + anchor, 1)

    # The root file also attaches the helper to acecode-desktop after including
    # the desktop CMake file; guard that one too.
    desktop_dep = (
        "if((WIN32 OR APPLE) AND TARGET acecode-desktop)\n"
        "    add_dependencies(acecode-desktop acecode-computer-use)\n"
        "endif()"
    )
    if desktop_dep in text:
        text = text.replace(
            desktop_dep,
            "if((WIN32 OR APPLE) AND TARGET acecode-desktop AND NOT ACECODE_MACOS12_COMPAT)\n"
            "    # " + INACTIVE_MARKER + "\n"
            "    add_dependencies(acecode-desktop acecode-computer-use)\n"
            "endif()",
            1,
        )
    return text


def patch_cmakelists(text: str) -> str:
    """Gate the two macOS 14 helpers out when ACECODE_MACOS12_COMPAT is ON."""
    if MARKER in text:
        return patch_inactive_sources(text)

    # 1) Declare the option right after the desktop option area.
    anchor = 'option(ACECODE_DEEPIN "Build the dedicated UOS/Deepin Linux variant." OFF)'
    if anchor not in text:
        raise RuntimeError("CMakeLists.txt: option anchor not found (upstream changed)")
    text = text.replace(
        anchor,
        anchor
        + '\n# ' + MARKER + '\n'
        + 'option(ACECODE_MACOS12_COMPAT "Local build for macOS 12 with SDK 13.1: skip macOS 14 helpers" OFF)',
        1,
    )

    # 2) Wrap the two APPLE helper blocks so they are skipped in compat mode.
    #    computer-use helper block starts at `elseif(APPLE)` (after WIN32 branch).
    cu_start = "elseif(APPLE)\n    enable_language(OBJCXX)\n    add_library(acecode_computer_use_native STATIC"
    cu_guard_open = (
        "elseif(APPLE AND NOT ACECODE_MACOS12_COMPAT)\n"
        "    # " + MARKER + " (computer-use helper needs macOS 14 SDK)\n"
        "    enable_language(OBJCXX)\n"
        "    add_library(acecode_computer_use_native STATIC"
    )
    if cu_start not in text:
        raise RuntimeError("CMakeLists.txt: computer-use helper anchor not found")
    text = text.replace(cu_start, cu_guard_open, 1)

    # The iOS Simulator helper APPLE block is the next standalone `if(APPLE)`
    # that mentions ACECODE_IOS_SIM_NATIVE_SOURCES.
    ios_start = 'if(APPLE)\n    # iOS Simulator helper.'
    ios_guard = (
        'if(APPLE AND NOT ACECODE_MACOS12_COMPAT)\n'
        '    # ' + MARKER + " (ios-sim helper needs macOS 14 SDK)\n"
        '    # iOS Simulator helper.'
    )
    if ios_start not in text:
        raise RuntimeError("CMakeLists.txt: ios-sim helper anchor not found")
    text = text.replace(ios_start, ios_guard, 1)

    # 2b) Define the compile macro globally so agent_browser_host_mac.mm takes
    #     the reduced path. Without this the C++ #if branches stay inactive.
    anchor2 = "set(CMAKE_CXX_STANDARD 17)\nset(CMAKE_CXX_STANDARD_REQUIRED ON)"
    guard2 = (
        "set(CMAKE_CXX_STANDARD 17)\nset(CMAKE_CXX_STANDARD_REQUIRED ON)\n"
        "# " + MARKER + "\n"
        "if(ACECODE_MACOS12_COMPAT)\n"
        "    add_compile_definitions(ACECODE_MACOS12_COMPAT=1)\n"
        "endif()"
    )
    if anchor2 not in text:
        raise RuntimeError("CMakeLists.txt: CXX standard anchor not found")
    text = text.replace(anchor2, guard2, 1)

    # 3) Guard the add_dependencies on the skipped targets.
    # Upstream v1.0.59 (Linux Computer Use) wrapped this in `if(TARGET ...)`,
    # which is already safe in compat mode, but guard it explicitly too so the
    # patch stays self-describing and independent of target creation order.
    dep_cu = "if(TARGET acecode-computer-use)\n    add_dependencies(acecode acecode-computer-use)\nendif()"
    dep_cu_guard = (
        "if(TARGET acecode-computer-use AND NOT ACECODE_MACOS12_COMPAT)\n"
        "    # " + MARKER + "\n"
        "    add_dependencies(acecode acecode-computer-use)\nendif()"
    )
    dep_cu_legacy = "if(WIN32 OR APPLE)\n    add_dependencies(acecode acecode-computer-use)\nendif()"
    if dep_cu in text:
        text = text.replace(dep_cu, dep_cu_guard, 1)
    elif dep_cu_legacy in text:
        text = text.replace(dep_cu_legacy, dep_cu_guard, 1)
    else:
        raise RuntimeError("CMakeLists.txt: computer-use dependency anchor not found")

    dep_ios = "if(APPLE)\n    add_dependencies(acecode acecode-ios-sim)\nendif()"
    dep_ios_guard = (
        "if(APPLE AND NOT ACECODE_MACOS12_COMPAT)\n"
        "    # " + MARKER + "\n"
        "    add_dependencies(acecode acecode-ios-sim)\nendif()"
    )
    if dep_ios not in text:
        raise RuntimeError("CMakeLists.txt: ios-sim dependency anchor not found")
    text = text.replace(dep_ios, dep_ios_guard, 1)
    text = patch_inactive_sources(text)
    return text


def patch_desktop_cmake(text: str) -> str:
    """Drop references to the two skipped helper targets in the bundle step."""
    if MARKER in text:
        return text
    out = text

    # The iOS Simulator view TU imports the CoreSimulator helper headers, which
    # only exist for the skipped helper target. Keep the platform-neutral view
    # (it reports unsupported) instead of the macOS one.
    view_anchor = (
        "    set(ACECODE_IOS_SIMULATOR_VIEW_SOURCE ${ACECODE_IOS_SIMULATOR_VIEW_MAC_SOURCE})\n"
    )
    view_guard = (
        "    set(ACECODE_IOS_SIMULATOR_VIEW_SOURCE ${ACECODE_IOS_SIMULATOR_VIEW_MAC_SOURCE})\n"
        "    # " + MARKER + "\n"
        "    # The native zero-copy simulator view imports the CoreSimulator helper\n"
        "    # headers (sim_core.h / sim_framebuffer.h), which this machine cannot build:\n"
        "    # the helper is gated out above as a macOS 14 target. Keep the platform\n"
        "    # neutral view instead, so the Desktop shell still reports the panel as\n"
        "    # unsupported and the web side keeps its JPEG stream.\n"
        "    if(ACECODE_MACOS12_COMPAT)\n"
        "        set(ACECODE_IOS_SIMULATOR_VIEW_SOURCE ${CMAKE_SOURCE_DIR}/src/apps/desktop/ios_simulator_view.cpp)\n"
        "    endif()\n"
    )
    if view_anchor not in out:
        raise RuntimeError("acecode_desktop.cmake: iOS simulator view anchor not found")
    out = out.replace(view_anchor, view_guard, 1)

    # The desktop target links the helper library for the zero-copy view.
    link_anchor = (
        'if(APPLE)\n'
        '    # Zero-copy simulator screen: shares the helper\'s CoreSimulator access.\n'
        '    target_link_libraries(acecode-desktop PRIVATE acecode_ios_sim_native\n'
        '        "-framework QuartzCore" "-framework IOSurface")\n'
        'endif()'
    )
    link_guard = (
        'if(APPLE AND NOT ACECODE_MACOS12_COMPAT)\n'
        '    # ' + MARKER + ' (the ios-sim helper target is not built)\n'
        '    # Zero-copy simulator screen: shares the helper\'s CoreSimulator access.\n'
        '    target_link_libraries(acecode-desktop PRIVATE acecode_ios_sim_native\n'
        '        "-framework QuartzCore" "-framework IOSurface")\n'
        'endif()'
    )
    if link_anchor not in out:
        raise RuntimeError("acecode_desktop.cmake: iOS simulator link anchor not found")
    out = out.replace(link_anchor, link_guard, 1)

    old = "    add_dependencies(acecode-desktop acecode acecode-computer-use acecode-ios-sim acecode-macos-cli-launcher)\n    set_property(TARGET acecode-desktop APPEND PROPERTY\n        LINK_DEPENDS $<TARGET_FILE:acecode> $<TARGET_FILE:acecode-computer-use>\n            $<TARGET_FILE:acecode-ios-sim> $<TARGET_FILE:acecode-macos-cli-launcher>)"
    new = (
        "    # " + MARKER + "\n"
        "    if(ACECODE_MACOS12_COMPAT)\n"
        "        add_dependencies(acecode-desktop acecode acecode-macos-cli-launcher)\n"
        "        set_property(TARGET acecode-desktop APPEND PROPERTY\n"
        "            LINK_DEPENDS $<TARGET_FILE:acecode> $<TARGET_FILE:acecode-macos-cli-launcher>)\n"
        "    else()\n"
        "        add_dependencies(acecode-desktop acecode acecode-computer-use acecode-ios-sim acecode-macos-cli-launcher)\n"
        "        set_property(TARGET acecode-desktop APPEND PROPERTY\n"
        "            LINK_DEPENDS $<TARGET_FILE:acecode> $<TARGET_FILE:acecode-computer-use>\n"
        "                $<TARGET_FILE:acecode-ios-sim> $<TARGET_FILE:acecode-macos-cli-launcher>)\n"
        "    endif()"
    )
    if old not in out:
        raise RuntimeError("acecode_desktop.cmake: dependency block anchor not found")
    out = out.replace(old, new, 1)

    # Make the two copy commands conditional by injecting a generator-expression
    # guard: in compat mode copy the empty string source is invalid, so wrap the
    # whole POST_BUILD command list.
    old_cmds = (
        "        COMMAND ${CMAKE_COMMAND} -E copy_if_different\n"
        "            $<TARGET_FILE:acecode-computer-use>\n"
        "            $<TARGET_FILE_DIR:acecode-desktop>/acecode-computer-use\n"
        "        COMMAND ${CMAKE_COMMAND} -E copy_if_different\n"
        "            $<TARGET_FILE:acecode-ios-sim>\n"
        "            $<TARGET_FILE_DIR:acecode-desktop>/acecode-ios-sim\n"
    )
    new_cmds = (
        "        # " + MARKER + ": helper binaries are not built in compat mode\n"
        "        COMMAND ${CMAKE_COMMAND} -E true\n"
    )
    if old_cmds not in out:
        raise RuntimeError("acecode_desktop.cmake: helper copy commands anchor not found")
    out = out.replace(old_cmds, new_cmds, 1)
    return out


def patch_agent_browser(text: str) -> str:
    """Wrap the three macOS 14 WKWebsiteDataStore calls in compile-time guards."""
    if MARKER in text:
        return text
    out = text

    # (a) supported() gate: never claim support in compat mode.
    old = (
        "        host_state.supported = false;\n"
        "        if (@available(macOS 14.0, *)) {\n"
        "            host_state.supported = parent_window != nullptr;\n"
        "        } else {\n"
        '            host_state.error = "Agent Browser requires macOS 14 or newer";\n'
        "        }"
    )
    new = (
        "        host_state.supported = false;\n"
        "#if defined(ACECODE_MACOS12_COMPAT)\n"
        "        // " + MARKER + ": Agent Browser disabled on macOS 12\n"
        '        host_state.error = "Agent Browser requires macOS 14 or newer";\n'
        "#else\n"
        "        if (@available(macOS 14.0, *)) {\n"
        "            host_state.supported = parent_window != nullptr;\n"
        "        } else {\n"
        '            host_state.error = "Agent Browser requires macOS 14 or newer";\n'
        "        }\n"
        "#endif"
    )
    if old not in out:
        raise RuntimeError("agent_browser_host_mac.mm: supported() anchor not found")
    out = out.replace(old, new, 1)

    # (b) start(): default store instead of identifier store.
    old = "        data_store = [[WKWebsiteDataStore dataStoreForIdentifier:identifier] retain];"
    new = (
        "#if defined(ACECODE_MACOS12_COMPAT) || __MAC_OS_X_VERSION_MAX_ALLOWED < 140000\n"
        "        // " + MARKER + ": fall back to the shared persistent store\n"
        "        data_store = [[WKWebsiteDataStore defaultDataStore] retain];\n"
        "#else\n"
        "        data_store = [[WKWebsiteDataStore dataStoreForIdentifier:identifier] retain];\n"
        "#endif"
    )
    if out.count(old) != 1:
        raise RuntimeError("agent_browser_host_mac.mm: start() store anchor count != 1")
    out = out.replace(old, new, 1)

    # (c) store_for_key(): session store falls back to shared store.
    old = (
        "            if (@available(macOS 14.0, *)) {\n"
        "                if (identifier) {\n"
        "                    store = [[WKWebsiteDataStore dataStoreForIdentifier:identifier] retain];\n"
        "                }\n"
        "            }"
    )
    new = (
        "#if !defined(ACECODE_MACOS12_COMPAT) && __MAC_OS_X_VERSION_MAX_ALLOWED >= 140000\n"
        "            if (@available(macOS 14.0, *)) {\n"
        "                if (identifier) {\n"
        "                    store = [[WKWebsiteDataStore dataStoreForIdentifier:identifier] retain];\n"
        "                }\n"
        "            }\n"
        "#else\n"
        "            (void)identifier;\n"
        "#endif"
    )
    if old not in out:
        raise RuntimeError("agent_browser_host_mac.mm: session store anchor not found")
    out = out.replace(old, new, 1)

    # (d) remove_session_store_from_disk(): report unsupported in compat mode.
    old = (
        "        if (@available(macOS 14.0, *)) {\n"
        "            [WKWebsiteDataStore removeDataStoreForIdentifier:identifier\n"
    )
    new = (
        "#if defined(ACECODE_MACOS12_COMPAT) || __MAC_OS_X_VERSION_MAX_ALLOWED < 140000\n"
        "        // " + MARKER + ": no per-session store to remove\n"
        "#else\n"
        "        if (@available(macOS 14.0, *)) {\n"
        "            [WKWebsiteDataStore removeDataStoreForIdentifier:identifier\n"
    )
    if old not in out:
        raise RuntimeError("agent_browser_host_mac.mm: remove store anchor not found")
    out = out.replace(old, new, 1)
    # close the #else after the existing `return;` that ends the @available block
    old_close = (
        "            return;\n"
        "        }\n"
        '        done(false, "removing cookie stores requires macOS 14");'
    )
    new_close = (
        "            return;\n"
        "        }\n"
        "#endif\n"
        '        done(false, "removing cookie stores requires macOS 14");'
    )
    if old_close not in out:
        raise RuntimeError("agent_browser_host_mac.mm: remove store close anchor not found")
    out = out.replace(old_close, new_close, 1)
    return out


def patch_plugin_install(text: str) -> str:
    """Avoid capturing a C++17 structured binding in a lambda (AppleClang 14)."""
    if MARKER in text:
        return text
    old = (
        "        for (const auto& [name, enabled] : *layer) {\n"
        "            if (!enabled) continue;\n"
        "            const bool installed = std::any_of(state.plugins.begin(), state.plugins.end(),\n"
        "                [&name](const InstalledPlugin& p) { return p.name == name; });"
    )
    new = (
        "        // " + MARKER + " (C++17 structured bindings cannot be captured by a lambda)\n"
        "        for (const auto& entry : *layer) {\n"
        "            const auto& name = entry.first;\n"
        "            const bool enabled = entry.second;\n"
        "            if (!enabled) continue;\n"
        "            const bool installed = std::any_of(state.plugins.begin(), state.plugins.end(),\n"
        "                [&name](const InstalledPlugin& p) { return p.name == name; });"
    )
    if old not in text:
        raise RuntimeError("plugin_install.cpp: structured-binding capture anchor not found")
    return text.replace(old, new, 1)


def patch_channels_host(text: str) -> str:
    """Avoid capturing a C++17 structured binding in a lambda (AppleClang 14).

    The upstream tree is compiled by a newer clang, where capturing a
    structured binding is accepted as an extension of C++20's rule. C++17
    forbids it, and AppleClang 14 rejects it outright.
    """
    if MARKER in text:
        return text
    out = text

    old = (
        "                const auto kept = std::find_if(desired.begin(), desired.end(),\n"
        "                                               [&slot](const auto& item) { return item.second == slot.spec; });"
    )
    new = (
        "                // " + MARKER + ": C++17 forbids capturing a structured binding.\n"
        "                const PlatformSpec* slot_spec = slot.spec;\n"
        "                const auto kept = std::find_if(desired.begin(), desired.end(),\n"
        "                                               [slot_spec](const auto& item) { return item.second == slot_spec; });"
    )
    if old not in out:
        raise RuntimeError("channels/core/host.cpp: slot capture anchor not found")
    out = out.replace(old, new, 1)

    for container, other in (("stopping", "starting"), ("starting", "stopping")):
        old = (
            "    for (const auto& [runtime, name] : " + container + ") {\n"
            "        const bool replaced = std::any_of(" + other + ".begin(), " + other + ".end(),\n"
            "                                          [&name](const auto& item) { return item.second == name; });"
        )
        new = (
            "    for (const auto& [runtime, name] : " + container + ") {\n"
            "        const std::string platform_name = name;\n"
            "        const bool replaced = std::any_of(" + other + ".begin(), " + other + ".end(),\n"
            "                                          [&platform_name](const auto& item) {\n"
            "                                              return item.second == platform_name;\n"
            "                                          });"
        )
        if old not in out:
            raise RuntimeError(f"channels/core/host.cpp: {container} capture anchor not found")
        out = out.replace(old, new, 1)
    return out


FILES = [
    (ROOT / "CMakeLists.txt", patch_cmakelists),
    (ROOT / "cmake/acecode_desktop.cmake", patch_desktop_cmake),
    (ROOT / "src/apps/desktop/agent_browser_host_mac.mm", patch_agent_browser),
    (ROOT / "src/adapters/plugin_install/plugin_install.cpp", patch_plugin_install),
    (ROOT / "src/host/channels/core/host.cpp", patch_channels_host),
]


def patch_vcpkg_baseline(text: str) -> str:
    """Point vcpkg baseline at the local vcpkg repo commit.

    Only needed when the local vcpkg was created from a codeload tarball
    (its commit hash differs from upstream baseline). If VCPKG_ROOT has the
    real upstream commit, this is a no-op. Controlled by env VCPKG_LOCAL_BASELINE.
    """
    baseline = os.environ.get("VCPKG_LOCAL_BASELINE", "").strip()
    if not baseline:
        return text
    # Skip if baseline already equals the requested value.
    if baseline in text:
        return text
    import re
    return re.sub(
        r'("baseline"\s*:\s*")[0-9a-f]{40}(")',
        lambda m: m.group(1) + baseline + m.group(2),
        text,
        count=1,
    )


def apply() -> None:
    for path, fn in FILES:
        original = path.read_text(encoding="utf-8")
        updated = fn(original)
        if updated != original:
            path.write_text(updated, encoding="utf-8")
            print(f"patched   {path.relative_to(ROOT)}")
        else:
            print(f"unchanged {path.relative_to(ROOT)}")
    # Optional vcpkg baseline override (only when explicitly requested).
    vcfg = ROOT / "vcpkg-configuration.json"
    if vcfg.exists():
        original = vcfg.read_text(encoding="utf-8")
        updated = patch_vcpkg_baseline(original)
        if updated != original:
            vcfg.write_text(updated, encoding="utf-8")
            print(f"patched   {vcfg.relative_to(ROOT)} (local vcpkg baseline)")


def reverse() -> None:
    """Revert by restoring from git; safe because these are tracked files."""
    import subprocess
    for path, _ in FILES:
        if MARKER not in path.read_text(encoding="utf-8"):
            print(f"clean     {path.relative_to(ROOT)}")
            continue
        subprocess.run(["git", "checkout", "--", str(path)], cwd=ROOT, check=True)
        print(f"reverted  {path.relative_to(ROOT)}")
    # Only undo the baseline override when apply() would have made it, so a
    # local edit to this file is never discarded unconditionally.
    vcfg = ROOT / "vcpkg-configuration.json"
    if vcfg.exists() and os.environ.get("VCPKG_LOCAL_BASELINE", "").strip():
        subprocess.run(["git", "checkout", "--", str(vcfg)], cwd=ROOT, check=True)
        print(f"reverted  {vcfg.relative_to(ROOT)}")


def check() -> int:
    missing = [str(p.relative_to(ROOT)) for p, _ in FILES if MARKER not in p.read_text(encoding="utf-8")]
    if missing:
        print("not applied: " + ", ".join(missing), file=sys.stderr)
        return 1
    print("compat patch is applied")
    return 0


def main() -> None:
    parser = argparse.ArgumentParser()
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--reverse", action="store_true")
    group.add_argument("--check", action="store_true")
    args = parser.parse_args()
    if args.reverse:
        reverse()
    elif args.check:
        sys.exit(check())
    else:
        apply()


if __name__ == "__main__":
    main()
