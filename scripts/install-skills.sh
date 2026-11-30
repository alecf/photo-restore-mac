#!/usr/bin/env bash
# Restores the agent skills pinned in skills-lock.json into .agents/skills
# (and links them into .claude/skills). Runs from the Claude Code SessionStart
# hook in .claude/settings.json; safe to run by hand. It only does work when
# skills-lock.json is newer than the last restore, or with --force.
#
# To add or update skills, use the skills CLI and commit skills-lock.json:
#   npx skills add <owner/repo> --skill <name> --agent claude-code -y
#   npx skills update -p -y
set -euo pipefail

cd "$(dirname "$0")/.."
lock=skills-lock.json
stamp=.agents/.skills-restored

if [[ "${1:-}" != "--force" && -f "$stamp" && ! "$lock" -nt "$stamp" ]]; then
  exit 0
fi

if ! command -v npx >/dev/null 2>&1; then
  echo "install-skills: npx not found; install Node.js to restore the project's agent skills" >&2
  exit 0
fi

log=$(mktemp)
if npx -y skills experimental_install --agent claude-code -y --force >"$log" 2>&1; then
  touch "$stamp"
else
  echo "install-skills: restoring skills from $lock failed:" >&2
  tail -20 "$log" >&2
fi
rm -f "$log"
