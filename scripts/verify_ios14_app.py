#!/usr/bin/env python3
"""Verify that a built Osmium Runner.app bundle is binary-compatible with iOS 14.2."""

import argparse
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys

MAX_IOS_VERSION = (14, 2)

MACHO_MAGICS = {
    b"\xcf\xfa\xed\xfe",  # MH_MAGIC_64
    b"\xfe\xed\xfa\xcf",  # MH_CIGAM_64
    b"\xce\xfa\xed\xfe",  # MH_MAGIC
    b"\xfe\xed\xfa\xce",  # MH_CIGAM
    b"\xca\xfe\xba\xbe",  # FAT_MAGIC
    b"\xbe\xba\xfe\xca",  # FAT_CIGAM
}

# System frameworks/dylibs that do NOT exist at these paths on iOS 14.2 (18B92).
# Hard-linking (LC_LOAD_DYLIB) any of these will crash immediately in dyld on launch.
FORBIDDEN_HARD_DYLIBS = (
    "/System/Library/Frameworks/AVFAudio.framework/",  # Split out in iOS 14.5
    "/System/Library/Frameworks/GroupActivities.framework/",
    "/System/Library/Frameworks/MusicKit.framework/",
    "/System/Library/Frameworks/ShazamKit.framework/",
    "/System/Library/Frameworks/Charts.framework/",
    "/System/Library/Frameworks/ActivityKit.framework/",
    "/System/Library/Frameworks/AppIntents.framework/",
    "/System/Library/Frameworks/WeatherKit.framework/",
    "/System/Library/Frameworks/BackgroundAssets.framework/",
    "/System/Library/Frameworks/ExtensionKit.framework/",
    "/System/Library/Frameworks/SharedWithYou.framework/",
    "/System/Library/Frameworks/MetalFX.framework/",
    "/System/Library/Frameworks/TipKit.framework/",
    "/System/Library/Frameworks/Cinematic.framework/",
    "/System/Library/Frameworks/DockKit.framework/",
    "/System/Library/Frameworks/SensitiveContentAnalysis.framework/",
    "/System/Library/Frameworks/BrowserEngineKit.framework/",
    "/System/Library/Frameworks/Translation.framework/",
    "/System/Library/Frameworks/WritingTools.framework/",
    "/System/Library/Frameworks/LiveCommunicationKit.framework/",
    "/usr/lib/swift/libswift_Concurrency.dylib",  # System copy requires iOS 15.0+
    "/usr/lib/swift/libswift_StringProcessing.dylib",  # iOS 16.0+
    "/usr/lib/swift/libswift_RegexParser.dylib",  # iOS 16.0+
)

REQUIRED_EXPORTS = (
    "OsmiumMobile_GenerateKeyPair",
    "OsmiumMobile_CreateTransport",
    "OsmiumMobile_StartSession",
    "OsmiumMobile_GetPresentationMetrics",
    "OsmiumMac_CreateFrameSink",
    "OsmiumMac_CopyPixelBufferEx",
    "OsmiumMac_PopPendingPixelBuffer",
    "OsmiumMac_IsHardwareDecodeSupported",
    "OsmiumMobile_GetBuildCommit",
)


def parse_version(raw: str) -> tuple[int, ...]:
    nums = [int(x) for x in re.findall(r"\d+", raw)]
    return tuple(nums) if nums else (0,)


def is_macho(path: Path) -> bool:
    if not path.is_file() or path.is_symlink():
        return False
    try:
        with path.open("rb") as f:
            return f.read(4) in MACHO_MAGICS
    except OSError:
        return False


def run_cmd(args: list[str]) -> str:
    return subprocess.check_output(args, text=True, stderr=subprocess.STDOUT)


def parse_otool_l(output: str) -> tuple[list[str], list[str], list[str]]:
    minos_list: list[str] = []
    hard_dylibs: list[str] = []
    weak_dylibs: list[str] = []

    current_cmd = None
    for line in output.splitlines():
        s = line.strip()
        if s.startswith("cmd "):
            current_cmd = s.split()[1]
        elif current_cmd == "LC_BUILD_VERSION" and s.startswith("minos "):
            minos_list.append(s.split()[1])
        elif current_cmd == "LC_VERSION_MIN_IPHONEOS" and s.startswith("version "):
            minos_list.append(s.split()[1])
        elif current_cmd in ("LC_LOAD_DYLIB", "LC_LOAD_WEAK_DYLIB") and s.startswith("name "):
            dylib = s[5:].split(" (", 1)[0].strip()
            if current_cmd == "LC_LOAD_DYLIB":
                hard_dylibs.append(dylib)
            else:
                weak_dylibs.append(dylib)

    return minos_list, hard_dylibs, weak_dylibs


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("app_path", type=Path, help="Path to built Runner.app")
    parser.add_argument("--report", type=Path, default=None, help="Optional path to save report")
    args = parser.parse_args()

    app = args.app_path.resolve()
    if not app.is_dir():
        print(f"ERROR: App bundle not found: {app}", file=sys.stderr)
        return 1

    lines: list[str] = []
    errors: list[str] = []

    def log(msg: str) -> None:
        print(msg)
        lines.append(msg)

    log(f"=== iOS 14.2 Compatibility Audit: {app} ===")

    # 1. Inspect Info.plist MinimumOSVersion across app & embedded frameworks
    log("\n--- 1. Info.plist MinimumOSVersion ---")
    plists = [app / "Info.plist"]
    fw_dir = app / "Frameworks"
    if fw_dir.is_dir():
        plists.extend(sorted(fw_dir.glob("*.framework/Info.plist")))

    for plist_path in plists:
        if not plist_path.is_file():
            continue
        rel = plist_path.relative_to(app)
        with plist_path.open("rb") as f:
            data = plistlib.load(f)
        min_os = data.get("MinimumOSVersion")
        log(f"  {rel}: MinimumOSVersion = {min_os!r}")
        if min_os is not None and parse_version(str(min_os)) > MAX_IOS_VERSION:
            errors.append(f"{rel} has MinimumOSVersion={min_os} > 14.2")

    # 2. Discover all Mach-O binaries inside Runner.app
    binaries: list[Path] = []
    main_bin = app / "Runner"
    if is_macho(main_bin):
        binaries.append(main_bin)
    else:
        errors.append(f"Main executable not found or not Mach-O: {main_bin}")

    if fw_dir.is_dir():
        for root, _, files in os.walk(fw_dir):
            for name in sorted(files):
                p = Path(root) / name
                if is_macho(p):
                    binaries.append(p)

    # 3. Inspect Mach-O load commands (minos & linked dylibs)
    log(f"\n--- 2. Mach-O Binaries Audited ({len(binaries)}) ---")
    for b in binaries:
        rel = b.relative_to(app)
        out = run_cmd(["xcrun", "otool", "-l", str(b)])
        minos_list, hard_dylibs, weak_dylibs = parse_otool_l(out)
        log(f"\n[{rel}]")
        log(f"  minos: {minos_list or ['(none)']}")
        for m in minos_list:
            if parse_version(m) > MAX_IOS_VERSION:
                errors.append(f"{rel}: Mach-O minos={m} > 14.2")

        log(f"  hard dylibs ({len(hard_dylibs)}):")
        for d in hard_dylibs:
            log(f"    LOAD      {d}")
            for forbidden in FORBIDDEN_HARD_DYLIBS:
                if d.startswith(forbidden):
                    errors.append(f"{rel}: hard-links forbidden post-14.2 dylib: {d}")
            if d.startswith("@rpath/"):
                rpath_target = fw_dir / d[len("@rpath/"):]
                if not rpath_target.exists():
                    errors.append(f"{rel}: missing @rpath dylib {d} (expected {rpath_target})")

        if weak_dylibs:
            log(f"  weak dylibs ({len(weak_dylibs)}):")
            for d in weak_dylibs:
                log(f"    WEAK_LOAD {d}")

    # 4. Verify architecture & required native engine exports on Runner
    if main_bin.is_file():
        log("\n--- 3. Runner Arch & Native Engine Symbols ---")
        archs = run_cmd(["xcrun", "lipo", "-archs", str(main_bin)]).strip()
        log(f"  archs: {archs}")
        if archs != "arm64":
            errors.append(f"Expected arm64-only Runner binary, got: {archs}")

        nm_out = run_cmd(["xcrun", "nm", "-gU", str(main_bin)])
        for sym in REQUIRED_EXPORTS:
            if re.search(rf"[ \t]_{re.escape(sym)}$", nm_out, re.MULTILINE):
                log(f"  symbol OK: _{sym}")
            else:
                errors.append(f"Missing required native export: _{sym}")

    # Summary
    log("\n=== Audit Summary ===")
    if errors:
        log(f"FAILED with {len(errors)} error(s):")
        for err in errors:
            log(f"  - {err}")
    else:
        log("PASSED: All Mach-O minos, dylib links, Info.plist versions, and native exports are iOS 14.2 compatible!")

    if args.report:
        args.report.parent.mkdir(parents=True, exist_ok=True)
        args.report.write_text("\n".join(lines) + "\n", encoding="utf-8")

    return 1 if errors else 0


if __name__ == "__main__":
    raise SystemExit(main())
