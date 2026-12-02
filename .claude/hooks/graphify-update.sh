#!/bin/sh
# Keep graphify-out/ in step with the working tree so agents query current code.
# Claude Code runs this after file edits and before each prompt (.claude/settings.json).
# The update is incremental and AST-only: no LLM call, nothing leaves the machine.
command -v graphify >/dev/null 2>&1 || exit 0
cd "${CLAUDE_PROJECT_DIR:-.}" || exit 0
# Refresh only a graph that was built here; run `graphify update .` once to create it.
[ -f graphify-out/graph.json ] || exit 0

# PYTHONHASHSEED=0 matches graphify's git hooks so community ids don't churn between runs.
export GRAPHIFY_BACKEND=none GRAPHIFY_NO_TIPS=1 PYTHONHASHSEED=0
if graphify update . >graphify-out/.last-update.log 2>&1; then
    exit 0
fi
# Exit 1 is a non-blocking hook error: the user sees this line, the tool call stands.
echo "graphify update failed; see graphify-out/.last-update.log" >&2
exit 1
