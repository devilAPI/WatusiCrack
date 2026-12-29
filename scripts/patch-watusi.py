#!/usr/bin/env python3
"""Patch Watusi.dylib Sentinel guard comparisons so licence checks pass.

Usage: patch-watusi.py <Watusi.dylib> [-o output] [--no-sign]

The input must be the matching Watusi 2.0 build. Every expected instruction is
verified before anything is written, so a mismatched build is left untouched.
After patching, the dylib is ad-hoc signed with ldid or codesign when available.
"""

import argparse
import os
import shutil
import struct
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
TABLE = os.path.join(HERE, "sentinel-patches.txt")

HELPER_OFFSET = 0x45259C
HELPER_ORIGINAL = bytes.fromhex("fc6fbaa9fa6701a9")
HELPER_PATCHED = struct.pack("<II", 0xD2800000, 0xD65F03C0)  # mov w0, #0; ret
VARIANT_OFFSET = 0x4525C0
VARIANTS = {
    0xF942D508: "WTCSentinelPatchesSideload",
    0xF9453908: "WTCSentinelPatchesJB",
}
REPLACEMENT = 0xEB1F03FF  # cmp xzr, xzr


def load_tables():
    tables = {}
    current = None
    with open(TABLE, "r", encoding="ascii") as handle:
        for raw in handle:
            line = raw.strip()
            if not line or line.startswith("#"):
                continue
            if line.startswith("[") and line.endswith("]"):
                current = line[1:-1]
                tables[current] = []
                continue
            parts = line.split()
            if len(parts) == 2 and current is not None:
                tables[current].append((int(parts[0], 16), int(parts[1], 16)))
    return tables


def find_signer():
    if os.environ.get("LDID"):
        return ("ldid", os.environ["LDID"])
    for name in ("ldid", "codesign"):
        path = shutil.which(name)
        if path:
            return (name, path)
    return (None, None)


def sign(path):
    kind, tool = find_signer()
    if tool is None:
        print("No signing tool found (ldid or codesign). Re-sign before installing:", file=sys.stderr)
        print(f"  ldid -S -Cadhoc -Hsha256 '{path}'", file=sys.stderr)
        return False
    if kind == "ldid":
        cmd = [tool, "-S", "-Cadhoc", "-Hsha256", path]
    else:
        cmd = [tool, "--force", "--sign", "-", "--timestamp=none", path]
    subprocess.run(cmd, check=True)
    print(f"Signed {path} with {kind}")
    return True


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("dylib", help="path to Watusi.dylib")
    parser.add_argument("-o", "--output", help="output path (default: patch in place)")
    parser.add_argument("--no-sign", action="store_true")
    args = parser.parse_args()

    with open(args.dylib, "rb") as handle:
        data = bytearray(handle.read())

    if len(data) < 0xC30000:
        print("Input is too small to be Watusi 2.0; refusing", file=sys.stderr)
        return 1

    variant = struct.unpack_from("<I", data, VARIANT_OFFSET)[0]
    table_name = VARIANTS.get(variant)
    if table_name is None:
        print(f"Unknown Watusi build (variant word {variant:#010x}); refusing", file=sys.stderr)
        return 1

    tables = load_tables()
    entries = tables.get(table_name, [])
    if not entries:
        print(f"Patch table {table_name} missing", file=sys.stderr)
        return 1

    if bytes(data[HELPER_OFFSET:HELPER_OFFSET + len(HELPER_ORIGINAL)]) != HELPER_ORIGINAL:
        print("Sentinel helper prologue does not match Watusi 2.0; refusing", file=sys.stderr)
        return 1

    mismatches = []
    for offset, expected in entries:
        if offset + 4 > len(data):
            mismatches.append((offset, None, expected))
            continue
        current = struct.unpack_from("<I", data, offset)[0]
        if current != expected:
            mismatches.append((offset, current, expected))
    if mismatches:
        print(f"{len(mismatches)} of {len(entries)} expected instructions did not match; refusing to patch", file=sys.stderr)
        for offset, current, expected in mismatches[:8]:
            current_text = "out-of-range" if current is None else f"{current:#010x}"
            print(f"  {offset:#x}: found {current_text}, expected {expected:#010x}", file=sys.stderr)
        return 1

    for offset, _expected in entries:
        struct.pack_into("<I", data, offset, REPLACEMENT)
    data[HELPER_OFFSET:HELPER_OFFSET + len(HELPER_PATCHED)] = HELPER_PATCHED

    output = args.output or args.dylib
    if output != args.dylib:
        with open(output, "wb") as handle:
            handle.write(data)
    else:
        with open(output, "wb") as handle:
            handle.write(data)

    print(f"Patched Sentinel helper and {len(entries)} guard comparisons in {output} ({table_name})")
    if not args.no_sign:
        sign(output)
    return 0


if __name__ == "__main__":
    sys.exit(main())
