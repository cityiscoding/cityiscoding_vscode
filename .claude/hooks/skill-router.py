#!/usr/bin/env python3
"""UserPromptSubmit hook: names the project skills that fit the request, from the English and Vietnamese
keywords in .agents/skill-triggers.json, so the agent opens them even when a request shares no words with their
English descriptions; points at find-skills when the request asks for a capability. Never blocks the prompt:
on any problem it prints nothing and exits 0."""
import json
import os
import re
import sys
from pathlib import Path


def matches(text, keyword):
    # Plain words match whole words ("view" not "review"); anything else ("giao diện", ".swift") as a substring.
    if re.fullmatch(r"[a-z0-9_]+", keyword):
        return re.search(r"(?<![a-z0-9_])" + re.escape(keyword) + r"(?![a-z0-9_])", text) is not None
    return keyword in text


def route(prompt, root):
    text = prompt.lower()
    if not text.strip() or text.lstrip().startswith("/"):
        return ""  # a slash command picks its own skill
    triggers = json.loads((root / ".agents" / "skill-triggers.json").read_text(encoding="utf-8"))
    found = []
    for name, rule in triggers.items():
        if name.startswith("_") or not (root / ".claude" / "skills" / name / "SKILL.md").exists():
            continue
        hits = [k for k in rule.get("keywords", []) if matches(text, k.lower())]
        if hits:
            found.append((-len(hits), name, hits[:3]))
    lines = []
    if found:
        found.sort()
        lines.append("Project skills that fit this request (open the SKILL.md and follow it before editing): "
                     + "; ".join(f"/{name} (matched: {', '.join(hits)})" for _, name, hits in found[:3]))
    if any(matches(text, k.lower()) for k in triggers.get("_find_skills", {}).get("keywords", [])):
        lines.append("For a skill that is not installed use /find-skills (`npx skills find <keywords>`); install one "
                     "only after the user agrees, for every agent: `npx skills add <owner/repo> --skill <name> "
                     "-a claude-code cursor codex github-copilot -y`, then add its keywords to .agents/skill-triggers.json.")
    return "\n".join(lines)


def main():
    try:
        event = json.load(sys.stdin)
        root = Path(os.environ.get("CLAUDE_PROJECT_DIR") or event.get("cwd") or ".")
        context = route(str(event.get("prompt") or ""), root)
    except Exception:
        return
    if context:
        print(json.dumps({"hookSpecificOutput": {"hookEventName": "UserPromptSubmit", "additionalContext": context}}))


if __name__ == "__main__":
    main()
