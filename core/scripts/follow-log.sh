#!/bin/bash
# Follows a planner or reviewer log of scripts/run-plan.sh live, one readable line per step.
# The log is Claude Code's stream-json output. Needs jq (e.g. brew install jq or apt install jq).
# Usage: scripts/follow-log.sh planning/run/logs/plan.log
set -u
log="${1:?Usage: scripts/follow-log.sh <log file>}"
command -v jq >/dev/null || { echo "jq is missing (install via brew install jq, apt install jq, etc.)"; exit 1; }
tail -n +1 -f "$log" | jq -R -r --unbuffered '
  fromjson? |
  if .type == "assistant" then
    .message.content[]? |
    if .type == "tool_use" then "→ \(.name) \(.input.file_path // .input.path // .input.pattern // .input.command // "")"
    elif .type == "text" then "  \(.text | gsub("\n"; " ") | .[0:200])"
    else empty end
  elif .type == "result" then "DONE (\(.subtype // "")): \((.result // "") | .[0:300])"
  else empty end'
