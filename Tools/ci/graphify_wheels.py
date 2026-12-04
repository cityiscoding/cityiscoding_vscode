#!/usr/bin/env python3
"""graphify's compiled packages for musl/aarch64 VMs (Alpine, Alpine Tiny, OpenWrt).

PyPI has no musllinux aarch64 wheels for tree-sitter and most of the grammars graphifyy depends on, and their source
packages miss tree_sitter/parser.h, so a musl VM can neither download nor build them. The workflow
graphify-wheels.yml builds them on an arm64 runner and publishes them as the prerelease `graphify-musl-wheels`, with a
manifest that GraphContext.installScript reads:

    graphifyy <version>
    wheel <sha256> <file name> <name>==<version>
    exclude <name> <version>          (could not be built: the VM installs graphify without it)
    failed <name> <version>           (this version did not build, another one did: the VM uses that one)

plan      resolves the newest graphifyy for aarch64 musl and each CPython 3.11-3.14 it accepts (uv; pins differ between
          them), lists the pinned packages without a wheel on PyPI for one of those Pythons with their sources (the
          sdist, then the repository's tag archive), and says whether the published manifest already covers exactly
          that set (GITHUB_OUTPUT build=true|false).
manifest  writes the manifest for the wheels that were built.
"""
import argparse
import hashlib
import json
import os
import re
import subprocess
import sys
import urllib.error
import urllib.request

RELEASE = "graphify-musl-wheels"
MANIFEST = "manifest-aarch64.txt"


def fetch(url, timeout=30):
    request = urllib.request.Request(url, headers={"User-Agent": "graphify-wheels"})
    with urllib.request.urlopen(request, timeout=timeout) as response:
        return response.read()


def pypi(name, version=None):
    path = f"{name}/{version}/json" if version else f"{name}/json"
    return json.loads(fetch(f"https://pypi.org/pypi/{path}"))


def normalized(name):
    return re.sub(r"[-_.]+", "-", name).lower()


def covers(filename, minor):
    """Whether this wheel installs on CPython 3.<minor> with musl on aarch64."""
    if not filename.endswith(".whl"):
        return False
    parts = filename[:-len(".whl")].split("-")
    if len(parts) < 5:
        return False
    pythons, abis, platforms = (set(tag.split(".")) for tag in parts[-3:])
    if "any" not in platforms and not any(p.startswith("musllinux_") and p.endswith("_aarch64") for p in platforms):
        return False
    if "none" in abis and pythons & {"py3", f"py3{minor}", f"cp3{minor}"}:
        return True
    if "abi3" in abis:
        return any(p.startswith("cp3") and p[3:].isdigit() and int(p[3:]) <= minor for p in pythons)
    return f"cp3{minor}" in pythons and f"cp3{minor}" in abis


def python_versions(requires):
    """CPython 3.11-3.14 as graphifyy accepts them, each at the lowest patch it allows (uv reads "3.11" as 3.11.0)."""
    lower = re.search(r">=\s*3\.(\d+)(?:\.(\d+))?", requires or "")
    upper = re.search(r"<\s*3\.(\d+)", requires or "")
    versions = []
    for minor in range(11, 15):
        if (lower and int(lower.group(1)) > minor) or (upper and int(upper.group(1)) <= minor):
            continue
        patch = int(lower.group(2) or 0) if lower and int(lower.group(1)) == minor else 0
        versions.append(f"3.{minor}.{patch}")
    return versions


def repository(info):
    """The GitHub repository named in the package metadata."""
    urls = list((info.get("project_urls") or {}).values()) + [info.get("home_page") or ""]
    for url in urls:
        match = re.match(r"https?://github\.com/([\w.-]+)/([\w.-]+?)(?:\.git)?(?:/|$)", url or "")
        if match:
            return f"https://github.com/{match.group(1)}/{match.group(2)}"
    return None


def tag_archive(repo, version):
    """The archive of the repository's tag for `version` (v1.2.3, then 1.2.3); the tag holds the generated
    src/tree_sitter/parser.h that the sdist lacks."""
    for tag in (f"v{version}", version):
        result = subprocess.run(["git", "ls-remote", "--tags", "--refs", repo, f"refs/tags/{tag}"],
                                capture_output=True, text=True, timeout=60)
        if result.returncode == 0 and result.stdout.strip():
            return f"{repo}/archive/refs/tags/{tag}.tar.gz"
    return None


def resolve(uv, version, pythons):
    """What uv installs for graphifyy==version on aarch64 musl: {(name, version): {CPython minors that pin it}}."""
    pins = {}
    for python in pythons:
        result = subprocess.run([uv, "pip", "compile", "-", "--python-platform", "aarch64-unknown-linux-musl",
                                 "--python-version", python, "--no-header", "--no-annotate", "--quiet"],
                                input=f"graphifyy=={version}\n", capture_output=True, text=True, timeout=600)
        if result.returncode != 0:
            sys.exit(f"uv pip compile for Python {python} failed:\n{result.stderr[-3000:]}")
        names = {}
        for line in result.stdout.splitlines():
            match = re.match(r"^([A-Za-z0-9._-]+)==(\S+)", line.strip())
            if match:
                names[normalized(match.group(1))] = match.group(2)
        if names.get("graphifyy") != version:
            sys.exit(f"Python {python}: resolution did not keep graphifyy=={version}: {names.get('graphifyy')}")
        for pair in names.items():
            pins.setdefault(pair, set()).add(int(python.split(".")[1]))
    return pins


def published(repo):
    """(graphifyy version, set of 'name==version') of the manifest now in the release, or (None, set())."""
    try:
        text = fetch(f"https://github.com/{repo}/releases/download/{RELEASE}/{MANIFEST}").decode()
    except (urllib.error.URLError, OSError):
        return None, set()
    version, entries = None, set()
    for line in text.splitlines():
        fields = line.split()
        if len(fields) >= 2 and fields[0] == "graphifyy":
            version = fields[1]
        elif len(fields) == 4 and fields[0] == "wheel":
            entries.add(fields[3])
        elif len(fields) == 3 and fields[0] in ("exclude", "failed"):
            entries.add(f"{fields[1]}=={fields[2]}")
    return version, entries


def plan(arguments):
    os.makedirs(arguments.out, exist_ok=True)
    version = arguments.graphifyy or pypi("graphifyy")["info"]["version"]
    pythons = python_versions(pypi("graphifyy", version)["info"].get("requires_python"))
    if not pythons:
        sys.exit(f"graphifyy {version} accepts none of CPython 3.11-3.14")
    pins = resolve(arguments.uv, version, pythons)
    build, missing = [], []
    for (name, pinned), minors in sorted(pins.items()):
        if name == "graphifyy":
            continue
        meta = pypi(name, pinned)
        if all(any(covers(f["filename"], minor) for f in meta["urls"]) for minor in minors):
            continue
        sources = [f["url"] for f in meta["urls"] if f["packagetype"] == "sdist"]
        repo = repository(meta["info"])
        archive = tag_archive(repo, pinned) if repo else None
        if archive:
            sources.append(archive)
        (build if sources else missing).append((name, pinned, sources))
    with open(os.path.join(arguments.out, "graphifyy.txt"), "w") as out:
        out.write(version + "\n")
    with open(os.path.join(arguments.out, "build.txt"), "w") as out:
        for name, pinned, sources in build:
            out.write(" ".join([name, pinned] + sources) + "\n")
    with open(os.path.join(arguments.out, "missing.txt"), "w") as out:
        for name, pinned, _ in missing:
            out.write(f"{name} {pinned}\n")
    wanted = {f"{name}=={pinned}" for name, pinned, _ in build + missing}
    current_version, current = published(arguments.repo) if arguments.repo else (None, set())
    needed = arguments.force or current_version != version or current != wanted
    print(f"graphifyy {version} for CPython {', '.join(pythons)}: {len(pins) - 1} pinned dependencies, "
          f"{len(build)} to build for musl aarch64, "
          f"{len(missing)} without a source; published: {current_version or 'none'} "
          f"({'rebuild' if needed else 'up to date'})")
    for name, pinned, sources in build:
        print(f"  build {name}=={pinned}: {' | '.join(sources)}")
    for name, pinned, _ in missing:
        print(f"  no source for {name}=={pinned}: graphify is installed without it")
    if "GITHUB_OUTPUT" in os.environ:
        with open(os.environ["GITHUB_OUTPUT"], "a") as out:
            out.write(f"build={'true' if needed else 'false'}\n")


def wheel_identity(filename):
    """(normalized name, version) from a wheel file name."""
    parts = filename[:-len(".whl")].split("-")
    return normalized(parts[0]), parts[1]


def manifest(arguments):
    version = open(os.path.join(arguments.dir, "graphifyy.txt")).read().strip()
    planned = []
    for path in ("build.txt", "missing.txt"):
        with open(os.path.join(arguments.dir, path)) as source:
            planned += [line.split()[:2] for line in source if line.strip()]
    wheels_dir = os.path.join(arguments.dir, "out")
    wheels = sorted(f for f in os.listdir(wheels_dir) if f.endswith(".whl")) if os.path.isdir(wheels_dir) else []
    lines = [f"graphifyy {version}"]
    built = set()
    for filename in wheels:
        name, wheel_version = wheel_identity(filename)
        if [name, wheel_version] not in planned:
            sys.exit(f"{filename} was not planned (planned: {planned})")
        with open(os.path.join(wheels_dir, filename), "rb") as wheel:
            digest = hashlib.sha256(wheel.read()).hexdigest()
        lines.append(f"wheel {digest} {filename} {name}=={wheel_version}")
        built.add((name, wheel_version))
    # A package with no wheel at all is dropped in the VM (an override for its name); one built in another version
    # stays, and uv's --no-build resolution picks the version that has a wheel.
    for name, pinned in planned:
        if (name, pinned) not in built:
            print(f"no wheel for {name}=={pinned}", file=sys.stderr)
            kind = "failed" if any(built_name == name for built_name, _ in built) else "exclude"
            lines.append(f"{kind} {name} {pinned}")
    with open(arguments.out, "w") as out:
        out.write("\n".join(lines) + "\n")
    print("\n".join(lines))


def main():
    parser = argparse.ArgumentParser()
    commands = parser.add_subparsers(dest="command", required=True)
    p = commands.add_parser("plan")
    p.add_argument("--out", required=True)
    p.add_argument("--uv", default="uv")
    p.add_argument("--repo", help="owner/name whose release holds the current manifest")
    p.add_argument("--graphifyy", help="a version instead of the newest")
    p.add_argument("--force", action="store_true")
    m = commands.add_parser("manifest")
    m.add_argument("--dir", required=True)
    m.add_argument("--out", required=True)
    arguments = parser.parse_args()
    {"plan": plan, "manifest": manifest}[arguments.command](arguments)


if __name__ == "__main__":
    main()
