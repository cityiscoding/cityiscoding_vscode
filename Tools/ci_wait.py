#!/usr/bin/env python3
"""Poll GitHub Actions on main without printing credentials."""
from __future__ import annotations

import json
import subprocess
import sys
import time
import urllib.error
import urllib.request

REPO = "cityiscoding/cityiscoding_vscode"
HEAD = subprocess.check_output(
    ["git", "-C", "/home/city/3012", "rev-parse", "HEAD"], text=True
).strip()
REMOTE = subprocess.check_output(
    ["git", "-C", "/home/city/3012", "remote", "get-url", "origin"], text=True
).strip()

token = ""
if "://" in REMOTE and "@github.com" in REMOTE:
    cred = REMOTE.split("://", 1)[1].split("@", 1)[0]
    token = cred.split(":", 1)[1] if ":" in cred else cred


def fetch(path: str) -> dict:
    req = urllib.request.Request(
        f"https://api.github.com{path}",
        headers={
            "Authorization": f"Bearer {token}",
            "Accept": "application/vnd.github+json",
            "User-Agent": "3012-ci-wait",
            "X-GitHub-Api-Version": "2022-11-28",
        },
    )
    with urllib.request.urlopen(req, timeout=30) as resp:
        return json.load(resp)


def main() -> int:
    if not token:
        print("NO_TOKEN", file=sys.stderr)
        return 2
    deadline = time.time() + 2400
    last = ""
    while time.time() < deadline:
        data = fetch(f"/repos/{REPO}/actions/runs?branch=main&per_page=15")
        runs = [
            r
            for r in data.get("workflow_runs", [])
            if r.get("head_sha") == HEAD
        ]
        if not runs:
            msg = f"waiting_for_run sha={HEAD[:8]}"
            if msg != last:
                print(msg, flush=True)
                last = msg
            time.sleep(20)
            continue
        lines = []
        pending = False
        failed = []
        for r in runs:
            st = r.get("status")
            conc = r.get("conclusion") or "-"
            name = r.get("name")
            rid = r.get("id")
            lines.append(f"{rid} {name} {st} {conc}")
            if st != "completed":
                pending = True
            elif conc not in ("success", "skipped", "cancelled"):
                failed.append(r)
        blob = "\n".join(lines)
        if blob != last:
            print(blob, flush=True)
            last = blob
        if pending:
            time.sleep(25)
            continue
        if failed:
            for r in failed:
                rid = r["id"]
                print(f"FAILED {r['name']} {r.get('html_url')}", flush=True)
                jobs = fetch(f"/repos/{REPO}/actions/runs/{rid}/jobs")
                for job in jobs.get("jobs", []):
                    print(
                        f"JOB {job.get('name')} {job.get('conclusion')}",
                        flush=True,
                    )
                    for step in job.get("steps", []):
                        if step.get("conclusion") not in ("success", "skipped", None):
                            print(
                                f"STEP {step.get('name')} {step.get('conclusion')}",
                                flush=True,
                            )
                logs_url = f"https://api.github.com/repos/{REPO}/actions/runs/{rid}/logs"
                print(f"LOGS_API {logs_url}", flush=True)
            return 1
        print("ALL_GREEN", flush=True)
        return 0
    print("TIMEOUT", flush=True)
    return 3


if __name__ == "__main__":
    raise SystemExit(main())
