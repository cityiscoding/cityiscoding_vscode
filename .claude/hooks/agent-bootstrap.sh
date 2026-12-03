#!/bin/sh
# Session start: graphify's git hooks are not versioned and the graph is gitignored, so a fresh clone has neither.
# Install the hooks and start the first build when they are missing. Prints only what it changed (Claude Code adds
# SessionStart output to the context).
cd "${CLAUDE_PROJECT_DIR:-.}" || exit 0
if ! command -v graphify >/dev/null 2>&1; then
    echo "graphify is not installed, so there is no code graph: run \`sh Tools/agents/setup.sh\`."
    exit 0
fi
if graphify hook status 2>/dev/null | grep -q 'not installed'; then
    graphify hook install >/dev/null 2>&1 && echo "graphify: git hooks installed (the graph rebuilds on commit, checkout and merge)."
fi
if [ ! -f graphify-out/graph.json ]; then
    sh .claude/hooks/graphify-update.sh
    echo "graphify: building the code graph in the background (graphify-out/graph.json)."
fi
exit 0
