#!/bin/sh
# One-time agent tooling setup for a fresh clone or another machine: graphify (code graph, git hooks, watcher for
# Cursor / VS Code) and the project skills for Claude Code, Cursor, Codex and GitHub Copilot. Safe to run again.
set -eu
cd "$(git rev-parse --show-toplevel)"

if ! command -v graphify >/dev/null 2>&1; then
    if command -v uv >/dev/null 2>&1; then
        uv tool install "graphifyy[watch]"
    elif command -v pipx >/dev/null 2>&1; then
        pipx install "graphifyy[watch]"
    else
        echo "Install uv (https://docs.astral.sh/uv/) or pipx, then run this again." >&2
        exit 1
    fi
fi

# Rebuild the graph on commit, checkout, merge and rebase (AST only, no LLM).
graphify hook install
PYTHONHASHSEED=0 GRAPHIFY_NO_TIPS=1 graphify update .

# Skills pinned in skills-lock.json: .agents/skills for Cursor, Codex and Copilot, linked into .claude/skills.
if command -v npx >/dev/null 2>&1; then
    npx -y skills@1.10.0 install -a claude-code cursor codex github-copilot -y
else
    echo "Node.js (npx) is missing: the committed skills work as they are, but cannot be restored or updated." >&2
fi
echo "Agent tooling ready: $(graphify --version 2>/dev/null | head -n 1), skills in .agents/skills."
