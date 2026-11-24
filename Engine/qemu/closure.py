#!/usr/bin/env python3
"""Dependency closure of UTM's QEMU frameworks (step 1 of docs/qemu-plan.md).

Usage: closure.py <UTM.app> <framework name> [<framework name> ...]

Follows `otool -L` from each requested framework through @rpath / @executable_path / @loader_path references
inside <UTM.app>/Frameworks and prints, for every framework that would have to ship with 3012, its size and the
libraries it links. Also prints a JSON summary on the last line (consumed by the workflow summary).
The binaries come from a downloaded IPA: they are only read with otool, never executed.
"""
import json
import os
import subprocess
import sys


def linked_libraries(binary):
    out = subprocess.run(["otool", "-L", binary], capture_output=True, text=True, check=False).stdout
    libs = []
    for line in out.splitlines()[1:]:
        line = line.strip()
        if not line:
            continue
        libs.append(line.split(" (", 1)[0])
    return libs


def framework_binary(frameworks_dir, name):
    path = os.path.join(frameworks_dir, name + ".framework", name)
    return path if os.path.isfile(path) else None


def resolve(frameworks_dir, ref):
    """Maps an install name to a framework inside the app (None for system libraries)."""
    for prefix in ("@rpath/", "@executable_path/Frameworks/", "@loader_path/Frameworks/", "@loader_path/../"):
        if ref.startswith(prefix):
            rest = ref[len(prefix):]
            first = rest.split("/", 1)[0]
            if first.endswith(".framework"):
                return first[: -len(".framework")]
            if first.endswith(".dylib"):
                return first
    return None


def dir_size(path):
    total = 0
    for root, _, files in os.walk(path):
        for f in files:
            try:
                total += os.path.getsize(os.path.join(root, f))
            except OSError:
                pass
    return total


def main():
    if len(sys.argv) < 3:
        print(__doc__)
        return 2
    app = sys.argv[1]
    frameworks_dir = os.path.join(app, "Frameworks")
    queue = list(sys.argv[2:])
    seen = {}
    missing = []
    while queue:
        name = queue.pop(0)
        if name in seen:
            continue
        binary = framework_binary(frameworks_dir, name)
        if binary is None:
            dylib = os.path.join(frameworks_dir, name)
            binary = dylib if os.path.isfile(dylib) else None
        if binary is None:
            missing.append(name)
            seen[name] = None
            continue
        libs = linked_libraries(binary)
        deps = []
        for ref in libs:
            dep = resolve(frameworks_dir, ref)
            if dep and dep != name:
                deps.append(dep)
                queue.append(dep)
        container = os.path.dirname(binary) if binary.endswith(name) and ".framework" in binary else binary
        size = dir_size(container) if os.path.isdir(container) else os.path.getsize(binary)
        seen[name] = {"size": size, "deps": sorted(set(deps)), "system": sorted(l for l in libs if l.startswith("/"))}

    total = 0
    for name, info in sorted(seen.items()):
        if info is None:
            print(f"MISSING  {name}")
            continue
        total += info["size"]
        print(f"{info['size'] / 1e6:8.1f} MB  {name}")
        for dep in info["deps"]:
            print(f"             -> {dep}")
    print(f"TOTAL {total / 1e6:.1f} MB in {len([v for v in seen.values() if v])} frameworks; missing: {missing or 'none'}")
    print(json.dumps({"total_bytes": total, "frameworks": sorted(k for k, v in seen.items() if v), "missing": missing}))
    return 0


if __name__ == "__main__":
    sys.exit(main())
