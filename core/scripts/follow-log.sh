#!/bin/bash
# Follows an agent log of scripts/run-plan.sh live, one readable line per step.
# Formats stream-json logs (claude, agy, gemini) cleanly and passes plain-text logs through.
# Needs jq (e.g. brew install jq or apt install jq).
# Usage: scripts/follow-log.sh planning/run/logs/plan.log
set -u
log="${1:?Usage: scripts/follow-log.sh <log file>}"
command -v jq >/dev/null || { echo "jq is missing (install via brew install jq, apt install jq, etc.)"; exit 1; }
tail -n +1 -f "$log" | jq -R -r --unbuffered '
  (try fromjson catch null) as $j |
  if $j == null then .
  elif $j.type == "assistant" then
    $j.message.content[]? |
    if .type == "tool_use" then "→ \(.name) \(.input.file_path // .input.path // .input.pattern // .input.command // "")"
    elif .type == "text" then "  \(.text | gsub("\n"; " ") | .[0:200])"
    else empty end
  elif $j.type == "message" and $j.role == "assistant" then
    "  \(($j.content // "") | tostring | gsub("\n"; " ") | .[0:200])"
  elif $j.type == "result" then "DONE (\($j.subtype // "")): \((($j.result // $j.response // "") | tostring) | .[0:300])"
  else empty end'
