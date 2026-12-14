#!/bin/bash
# Automated plan runner: planner -> executor/tester -> code reviewer -> QA by the developer.
# Role rules: .harness/core/docs/AUTOMATION.md (+ stack automation.md).
# Project manifest: harness.json. Models and limits: scripts/automation.env.
#
# Usage:
#   scripts/run-plan.sh plan "<what to plan>"   Planner writes the tasks, then stops for your OK
#   scripts/run-plan.sh execute                 Runs every pending task, then the final review
#   scripts/run-plan.sh review [--redo|--full]  Runs the final review (--redo repeats last; --full reviews from branch base)
#   scripts/run-plan.sh qa                      After you fill in the QA file's last Results table:
#                                               merge if all pass with no comments, otherwise the planner acts on
#                                               every Fail and every comment (What you saw on a Pass or N/A row)
#   scripts/run-plan.sh qa --resume             After answering in the design chat the questions a QA round raised:
#                                               the planner adds the missing fix tasks for that round
#
# Follow the planner or reviewer live (needs jq): scripts/follow-log.sh planning/run/logs/plan.log

set -u

# Keep macOS awake while the script runs (no idle, system on power, or disk sleep).
if command -v caffeinate >/dev/null 2>&1; then
    caffeinate -ims -w $$ &
fi

HARNESS_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
REPO_ROOT="${HARNESS_PROJECT_ROOT:-$(git rev-parse --show-toplevel 2>/dev/null || pwd)}"
cd "$REPO_ROOT" || exit 1
export HARNESS_PROJECT_ROOT="$REPO_ROOT"

# Load merged harness.json + stack.json defaults, then project automation.env overrides.
eval "$(python3 -I "$HARNESS_DIR/bin/harness-config.py" shell-env)" || {
    echo "error: failed to load harness.json" >&2
    exit 1
}
[ -f scripts/automation.env ] || { echo "error: missing scripts/automation.env" >&2; exit 1; }
. scripts/automation.env

PROJECT_NAME="${HARNESS_PROJECT_NAME:-$(basename "$REPO_ROOT")}"
QA_TARGET="${HARNESS_QA_TARGET:-your QA environment}"
AUTOMATION_DOC="${HARNESS_REL_DIR}/core/docs/AUTOMATION.md"
QA_FORMAT_DOC="${HARNESS_REL_DIR}/core/docs/QA-FORMAT.md"
STACK_AUTO_NOTE=""
[ -n "${HARNESS_STACK_AUTOMATION:-}" ] && STACK_AUTO_NOTE=" and ${HARNESS_STACK_AUTOMATION}"

# Default tool lists from stack.json if scripts/automation.env did not override them.
XCODE_MCP="${XCODE_MCP:-mcp__plugin_xcode-integration_xcode}"
if [ -z "${PLANNER_TOOLS:-}" ]; then
    PLANNER_TOOLS="$(printf '%s' "$HARNESS_DEFAULT_PLANNER_TOOLS" | sed "s|\${XCODE_MCP}|$XCODE_MCP|g")"
fi
if [ -z "${REVIEWER_TOOLS:-}" ]; then
    REVIEWER_TOOLS="$(printf '%s' "$HARNESS_DEFAULT_REVIEWER_TOOLS" | sed "s|\${XCODE_MCP}|$XCODE_MCP|g")"
fi

RUN_DIR=planning/run
PENDING=planning/tasks/pending
DONE=planning/tasks/done
QUESTIONS=planning/QUESTIONS.md
STATUS="$RUN_DIR/status.tsv"
CLAUDE_AUTO_SETTINGS="$REPO_ROOT/.claude/automation-settings.json"
mkdir -p "$RUN_DIR/logs"
touch "$STATUS"

log() { echo "[$(date '+%H:%M:%S')] $*" | tee -a "$RUN_DIR/run.log"; }

notify() { # title message
    log "NOTIFY [$1] $2"
    printf '\n=== %s ===\n%s\n\n' "$1" "$2"
    if command -v osascript >/dev/null 2>&1; then
        p=$(printf '%s' "$PROJECT_NAME" | sed 's/\\/\\\\/g; s/"/\\"/g')
        t=$(printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g')
        m=$(printf '%s' "$2" | sed 's/\\/\\\\/g; s/"/\\"/g')
        osascript -e "display notification \"$m\" with title \"$p: $t\" sound name \"Glass\"" >/dev/null 2>&1 || true
    fi
    if [ -n "${NTFY_TOPIC:-}" ]; then
        curl -s -H "Title: $PROJECT_NAME: $1" -d "$2" "https://ntfy.sh/$NTFY_TOPIC" >/dev/null 2>&1 || true
    fi
}

die() { notify "Stopped" "$1"; exit 1; }

# Checksum of blocking content in planning/QUESTIONS.md: ignores fenced examples and
# sections marked "Severity: wording". Any unlabelled addition still triggers a stop (fail-safe).
questions_sum() {
    awk '
        function flush() {
            if (buf != "" && !is_wording) printf "%s", buf
            buf = ""; is_wording = 0
        }
        /^```/ { in_fence = !in_fence; next }
        in_fence { next }
        /^## / { flush(); in_sec = 1 }
        {
            if (in_sec) {
                buf = buf $0 "\n"
                if (tolower($0) ~ /severity:[*[:space:]]*wording/) is_wording = 1
            } else if ($0 ~ /[^[:space:]]/) {
                print
            }
        }
        END { flush() }
    ' "$QUESTIONS" | cksum
}

# Count of non-blocking "Severity: wording" sections in planning/QUESTIONS.md.
wording_questions_count() {
    awk '
        /^```/ { in_fence = !in_fence; next }
        in_fence { next }
        /^## / { if (in_sec && is_wording) n++; in_sec = 1; is_wording = 0 }
        in_sec && tolower($0) ~ /severity:[*[:space:]]*wording/ { is_wording = 1 }
        END { if (in_sec && is_wording) n++; print n + 0 }
    ' "$QUESTIONS"
}

wording_note() {
    wc=$(wording_questions_count)
    [ "$wc" -gt 0 ] && printf ' (Also: %s wording-only spec note(s) in %s to batch-apply in the design chat.)' "$wc" "$QUESTIONS"
}

# status.tsv lines: id, status, attempt. The last line for an id wins.
get_status() { awk -F'\t' -v t="$1" '$1==t{s=$2} END{print s}' "$STATUS"; }
set_status() { printf '%s\t%s\t%s\n' "$1" "$2" "$3" >> "$STATUS"; }
list_status() { awk -F'\t' -v w="$1" '{s[$1]=$2} END{for (k in s) if (s[k]==w) printf "%s ", k}' "$STATUS"; }
task_id() { basename "$1" | cut -c1-3; }
task_title() { sed -n '1s/^# [0-9]* — //p' "$1"; }
is_done() { ls "$DONE/$1"-*.md >/dev/null 2>&1; }
task_deps() { sed -n 's/^Depends on:[[:space:]]*//p' "$1" | head -1 | grep -oE '[0-9]{3}'; }

next_task() {
    for f in $(ls "$PENDING"/*.md 2>/dev/null | sort); do
        id=$(task_id "$f")
        case "$(get_status "$id")" in blocked|failed) continue ;; esac
        ready=1
        for d in $(task_deps "$f"); do is_done "$d" || { ready=0; break; }; done
        if [ "$ready" = 1 ]; then echo "$f"; return; fi
    done
}

ensure_branch() {
    [ -z "$(git status --porcelain)" ] || die "Working tree not clean. Commit or stash first."
    branch=$(git rev-parse --abbrev-ref HEAD)
    case "$branch" in
        auto/*) ;;
        *)  branch="auto/$(date '+%Y%m%d-%H%M')"
            git checkout -q -b "$branch" || die "Could not create branch $branch."
            echo 0 > "$RUN_DIR/review-round"; echo 0 > "$RUN_DIR/qa-round" ;;
    esac
    BASE_FILE="$RUN_DIR/base-$(echo "$branch" | tr '/' '-')"
    [ -f "$BASE_FILE" ] || git rev-parse HEAD > "$BASE_FILE"
}

oc() { # agent model logfile prompt
    opencode run --agent "$1" --model "$2" "$4" > "$3" 2>&1
}

park() { # id status reason. Keeps the questions, stashes the rest of the work for inspection.
    if ! git diff --quiet -- "$QUESTIONS"; then
        git commit -q -m "Add questions from task $1" -- "$QUESTIONS"
    fi
    if [ -n "$(git status --porcelain)" ]; then
        git stash push -u -q -m "auto: task $1 $2" || true
    fi
    set_status "$1" "$2" "$attempt"
    log "Task $1 $2: $3"
}

commit_task() { # file id title
    git mv "$1" "$DONE/" && git add -A &&
        git commit -q -m "Add implementation for task $2. $3 (automated run)" ||
        die "Commit failed for task $2."
    set_status "$2" done "$attempt"
    log "Task $2 done"
}

# Lists modified, staged, or untracked paths relative to repo root (excluding planning/run/).
changed_paths() {
    git status --porcelain -uall | while IFS= read -r line; do
        path="${line#???}"
        case "$path" in
            *" -> "*) path="${path#* -> }" ;;
        esac
        path="${path#\"}"
        path="${path%\"}"
        case "$path" in
            planning/run/*) continue ;;
            *) printf '%s\n' "$path" ;;
        esac
    done
}

# Verifies that changed paths obey role boundaries defined in harness.json + stack.json.
# Usage: verify_changed_paths <executor|tester|planner_reviewer> [task_file]
verify_changed_paths() {
    role="$1"
    task_file="${2:-}"
    changed_paths | python3 -I "$HARNESS_DIR/bin/harness-config.py" verify-paths "$role" "$task_file"
}

# Always interactive: notifies and waits in the terminal for the developer.
# Sets CHOICE to retry, skip or quit.
wait_developer() { # title message
    notify "$1" "$2"
    if [ ! -r /dev/tty ]; then
        log "No interactive terminal (/dev/tty); stopping"
        CHOICE=quit
        return
    fi
    while :; do
        printf '  [Enter] retry   [s] skip this task   [q] stop the run\n> ' > /dev/tty
        read -r ans < /dev/tty || ans=q
        case "$ans" in
            "")  CHOICE=retry; log "Developer: retry"; return ;;
            s|S) CHOICE=skip;  log "Developer: skip"; return ;;
            q|Q) CHOICE=quit;  log "Developer: stop"; return ;;
        esac
    done
}

# Interactive failure handling: retry, skip (park and continue), or quit (park and stop).
# Returns 0 to retry the task; returns 1 to park and continue; exits on quit.
on_failure() { # id reason log
    wait_developer "Task $1 failed" "$2. Check $3, fix the cause, then press Enter to retry."
    case "$CHOICE" in
        retry) return 0 ;;
        skip)  return 1 ;;
        quit)  park "$1" failed "$2"; die "Stopped at task $1 ($2). Fix the cause, then run: scripts/run-plan.sh execute" ;;
    esac
}

# The plan's QA file: the line "QA: planning/qa/<task>-<topic>.md" in planning/PLAN.md.
qa_file() { sed -n 's/^QA:[[:space:]]*//p' planning/PLAN.md 2>/dev/null | head -1 | tr -d '[:space:]`'; }
qa_round() { cat "$RUN_DIR/qa-round" 2>/dev/null || echo 0; }
is_spike_task() { grep -qE '^Verification:[[:space:]]*spike([[:space:]]|$|\()' "$1"; }
spike_qa_file() {
    sq=$(sed -n 's/^Verification:[[:space:]]*spike[[:space:]]*(\([^)]*\)).*/\1/p' "$1" | head -1 | tr -d '[:space:]`')
    [ -n "$sq" ] && echo "$sq" || qa_file
}
deferred_tester_id() {
    sed -n 's/^Verification:[[:space:]]*unit[[:space:]]*(tests:[[:space:]]*\([0-9][0-9]*\)).*/\1/p' "$1" | head -1
}

# Rows of the last "## Results" table: number<TAB>result (lowercase, trimmed)<TAB>1 if "What you saw" has text.
qa_results() {
    start=$(grep -n '^## Results' "$1" | tail -1 | cut -d: -f1)
    [ -n "$start" ] || return
    awk -F'|' -v start="$start" '
        NR > start && (/^##+ / || /^---/) { exit }
        NR > start && $2 ~ /^[[:space:]]*[0-9]+[[:space:]]*$/ {
            n = $2; r = $4; c = $5
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", n); gsub(/^[[:space:]]+|[[:space:]]+$/, "", r); gsub(/^[[:space:]]+|[[:space:]]+$/, "", c)
            print n "\t" tolower(r) "\t" (c == "" ? 0 : 1)
        }' "$1"
}

run_task() {
    f=$1; id=$(task_id "$f"); title=$(task_title "$f")
    agent=executor; model=$EXECUTOR_MODEL
    if grep -q '^Role: Tester' "$f"; then agent=tester; model=$TESTER_MODEL; fi
    q=$(questions_sum)
    w=$(wording_questions_count)
    feedback=""
    attempt=0
    log "Task $id ($agent): $title"
    while :; do
        if [ "$attempt" -ge $((MAX_ATTEMPTS + 1)) ]; then
            reason="still failing after $attempt attempts"
            log "Task $id: $reason"
            if on_failure "$id" "$reason" "$RUN_DIR/logs/"; then
                attempt=0; model=$([ "$agent" = tester ] && echo "$TESTER_MODEL" || echo "$EXECUTOR_MODEL")
                continue
            fi
            park "$id" failed "$reason"; return
        fi
        attempt=$((attempt + 1))
        [ "$attempt" -gt "$MAX_ATTEMPTS" ] && model=$ESCALATION_MODEL
        set_status "$id" running "$attempt"

        agent_log="$RUN_DIR/logs/$id-$agent-$attempt.log"
        if ! oc "$agent" "$model" "$agent_log" \
            "Run task $f in automated mode ($AUTOMATION_DOC, Executor and Tester$STACK_AUTO_NOTE).$feedback"; then
            log "Task $id attempt $attempt: OpenCode exited with an error"
            if on_failure "$id" "OpenCode exited with an error (usage limit or crash)" "$agent_log"; then
                attempt=$((attempt - 1)); continue
            fi
            park "$id" failed "OpenCode exited with an error"; return
        fi
        if [ "$(questions_sum)" != "$q" ]; then
            log "Task $id attempt $attempt: blocking question added to $QUESTIONS"
            wait_developer "Question in task $id" "Read $QUESTIONS, answer in the design chat, update the spec and remove the question, then press Enter to retry."
            case "$CHOICE" in
                retry) q=$(questions_sum); w=$(wording_questions_count); attempt=$((attempt - 1))
                       feedback=" The developer answered your question in the spec: re-read the rules the task quotes, keep the work you already did, and finish the task."
                       continue ;;
                skip)  park "$id" blocked "question added to $QUESTIONS"; return ;;
                quit)  park "$id" blocked "question added to $QUESTIONS"; die "Stopped at task $id (question in $QUESTIONS). Answer it, then run: scripts/run-plan.sh execute" ;;
            esac
        fi
        w_now=$(wording_questions_count)
        if [ "$w_now" != "$w" ]; then
            log "Task $id attempt $attempt: wording-only spec note added to $QUESTIONS (continuing)"
            w=$w_now
        fi
        check_log="$RUN_DIR/logs/$id-check-$attempt.log"
        : > "$check_log"

        if ! verify_changed_paths "$agent" "$f" >> "$check_log" 2>&1; then
            log "Task $id attempt $attempt: forbidden path(s) modified"
            feedback=" Attempt $attempt modified forbidden path(s): read $check_log, revert those files, and keep edits within your role's allowed paths."
            continue
        fi

        if ! grep -q '^## Handover' "$f"; then
            printf 'error: Missing "## Handover" section in %s (AGENTS.md, Handover).\n' "$f" >> "$check_log"
            log "Task $id attempt $attempt: missing handover in $f"
            feedback=" Attempt $attempt did not append '## Handover' to $f (see $check_log). Append the required handover section."
            continue
        fi

        check_cmd="scripts/check.sh"
        deferred_id=$(deferred_tester_id "$f")
        if [ -n "$deferred_id" ] && ls "$PENDING/$deferred_id"-*.md >/dev/null 2>&1; then
            check_cmd="scripts/check.sh --build-only"
            log "Task $id attempt $attempt: test execution deferred to tester task $deferred_id (running build-only check)"
        fi
        if ! $check_cmd >> "$check_log" 2>&1; then
            log "Task $id attempt $attempt: checks failed"
            feedback=" Attempt $attempt failed $check_cmd: read $check_log and fix every error."
            continue
        fi
        log "Task $id attempt $attempt: checks passed"
        commit_task "$f" "$id" "$title"; return
    done
}

plan() {
    [ -n "${1:-}" ] || { echo "Usage: scripts/run-plan.sh plan \"<what to plan>\""; exit 1; }
    ensure_branch
    q=$(questions_sum)
    log "Planning: $1"
    claude -p "Act as the Planner (AGENTS.md, $AUTOMATION_DOC section Planner$STACK_AUTO_NOTE). Plan: $1" \
        --model "$PLANNER_MODEL" --permission-mode acceptEdits --allowedTools "$PLANNER_TOOLS" \
        --settings "$CLAUDE_AUTO_SETTINGS" \
        --output-format stream-json --verbose \
        > "$RUN_DIR/logs/plan.log" 2>&1 || die "Planner failed (usage limit?). See $RUN_DIR/logs/plan.log"
    verify_changed_paths planner_reviewer || die "Planner modified files outside planning/. Inspect git status."
    git add -A && git commit -q -m "Add plan: $1"
    qf=$(qa_file)
    missing_spike_qa=""
    bad_deferred=""
    for sf in "$PENDING"/*.md; do
        [ -f "$sf" ] || continue
        if is_spike_task "$sf"; then
            sq=$(spike_qa_file "$sf")
            if [ -z "$sq" ] || [ ! -f "$sq" ]; then
                missing_spike_qa="${missing_spike_qa}$(task_id "$sf") "
            fi
        fi
        did=$(deferred_tester_id "$sf")
        if [ -n "$did" ]; then
            tf=$(ls "$PENDING/$did"-*.md 2>/dev/null | head -1)
            if [ -z "$tf" ] || ! grep -q '^Role: Tester' "$tf"; then
                bad_deferred="${bad_deferred}$(task_id "$sf")->$did "
            fi
        fi
    done
    if grep -qE '^Verification:[[:space:]]*(device|manual)' "$PENDING"/*.md 2>/dev/null && { [ -z "$qf" ] || [ ! -f "$qf" ]; }; then
        notify "Plan incomplete" "Plan has device/manual tasks but planning/PLAN.md names no existing QA file. Add it ($QA_FORMAT_DOC), then run: scripts/run-plan.sh execute"
    elif [ -n "$missing_spike_qa" ]; then
        notify "Plan incomplete" "Spike task(s) $(printf '%s' "$missing_spike_qa" | sed 's/ *$//') have no existing QA file. Add it ($QA_FORMAT_DOC), then run: scripts/run-plan.sh execute"
    elif [ -n "$bad_deferred" ]; then
        notify "Plan incomplete" "Deferred-test task(s) $(printf '%s' "$bad_deferred" | sed 's/ *$//') do not point to a pending Tester task. Fix the plan, then run: scripts/run-plan.sh execute"
    elif [ "$(questions_sum)" != "$q" ]; then
        notify "Plan has questions" "Read $QUESTIONS, answer in the design chat and update the spec, then re-run: scripts/run-plan.sh plan \"...\""
    elif [ "${AUTO_APPROVE_PLAN:-0}" = 1 ]; then
        execute
    else
        notify "Plan ready" "Review planning/PLAN.md and $PENDING/, then run: scripts/run-plan.sh execute$(wording_note)"
    fi
}

execute() {
    ensure_branch
    : > "$STATUS"   # a new execute retries tasks that were blocked or failed
    while :; do
        f=$(next_task)
        [ -n "$f" ] || break
        id=$(task_id "$f")
        spike=0
        spike_qa=""
        if is_spike_task "$f"; then
            spike=1
            spike_qa=$(spike_qa_file "$f")
        fi
        run_task "$f"
        if [ "$spike" = 1 ] && is_done "$id"; then
            log "Spike gate: task $id done; stopping execute before dependent tasks"
            if [ -n "$spike_qa" ]; then
                notify "Spike ready" "Task $id committed. Test on $QA_TARGET using $spike_qa, then run: scripts/run-plan.sh execute"
            else
                notify "Spike ready" "Task $id committed. Test the spike on $QA_TARGET, then run: scripts/run-plan.sh execute"
            fi
            return
        fi
    done
    left=$(ls "$PENDING"/*.md 2>/dev/null | wc -l | tr -d ' ')
    if [ "$left" = 0 ]; then
        review
    else
        blocked_ids=$(list_status blocked | sed 's/ *$//')
        failed_ids=$(list_status failed | sed 's/ *$//')
        summary="$left pending task(s) left."
        [ -n "$blocked_ids" ] && summary="$summary Blocked: $blocked_ids."
        [ -n "$failed_ids" ] && summary="$summary Failed: $failed_ids."
        notify "Tasks skipped" "$summary Check $QUESTIONS and $RUN_DIR/run.log, then run: scripts/run-plan.sh execute"
    fi
}

review() {
    mode="${1:-}"
    case "$mode" in
        ""|--redo|--full) ;;
        *) echo "Usage: scripts/run-plan.sh review [--redo|--full]"; exit 1 ;;
    esac
    if [ -n "${HARNESS_REVIEW_PREFLIGHT:-}" ]; then
        sh -c "$HARNESS_REVIEW_PREFLIGHT" || die "Review preflight failed. Fix the requirement above, then run: scripts/run-plan.sh review"
    fi
    ensure_branch
    cur_round=$(cat "$RUN_DIR/review-round" 2>/dev/null || echo 0)
    qround=$(qa_round)
    prev_base=""; [ -f "$BASE_FILE.review" ] && prev_base=$(cat "$BASE_FILE.review")
    prev_file=""; [ -f "$BASE_FILE.review-file" ] && prev_file=$(cat "$BASE_FILE.review-file")
    case "$mode" in
        --redo)
            round=$cur_round; [ "$round" -lt 1 ] && round=1
            prev_base=""; [ -f "$BASE_FILE.review.prev" ] && prev_base=$(cat "$BASE_FILE.review.prev")
            prev_file=""; [ -f "$BASE_FILE.review-file.prev" ] && prev_file=$(cat "$BASE_FILE.review-file.prev")
            ;;
        --full)
            round=1
            prev_base=""
            prev_file=""
            ;;
        "")
            round=$(( cur_round + 1 ))
            ;;
    esac
    if [ "$mode" = "--full" ]; then
        tag="full"; [ "$qround" -gt 0 ] && tag="qa$qround-full"
    else
        tag=$round; [ "$qround" -gt 0 ] && tag="qa$qround-$round"
    fi
    out="planning/reviews/$(date '+%Y-%m-%d')-auto-review-$tag.md"
    log "Review round $tag${mode:+ ($mode)}"
    # The checks are scripted: run them here, not in the reviewer.
    check_log="$RUN_DIR/logs/review-check-$tag.log"
    scripts/check.sh > "$check_log" 2>&1 || die "scripts/check.sh failed before review $tag. See $check_log"
    last=""; [ "$round" -gt "$MAX_REVIEW_ROUNDS" ] && last=" This is the last review round."
    # Round 1 reviews the whole run; later rounds, and every review after a QA round, review only the fix tasks.
    scope="Base commit: $(cat "$BASE_FILE")."
    if [ "$mode" != "--full" ] && { [ "$round" -gt 1 ] || [ "$qround" -gt 0 ]; } && [ -n "$prev_base" ]; then
        scope="Fix round ($AUTOMATION_DOC, Reviewer, Fix rounds). Base commit: $prev_base. Previous review: $prev_file."
    fi
    claude -p "Act as the Reviewer ($AUTOMATION_DOC, Reviewer$STACK_AUTO_NOTE). $scope Checks log: $check_log (passed). QA file: $(qa_file). Write the review to $out.$last" \
        --model "$REVIEWER_MODEL" --permission-mode acceptEdits --allowedTools "$REVIEWER_TOOLS" \
        --settings "$CLAUDE_AUTO_SETTINGS" \
        --output-format stream-json --verbose \
        > "$RUN_DIR/logs/review-$tag.log" 2>&1 || die "Reviewer failed (usage limit?). See $RUN_DIR/logs/review-$tag.log"
    verify_changed_paths planner_reviewer || die "Reviewer modified files outside planning/. Inspect git status."
    verdict=$(sed -n '1s/^VERDICT:[[:space:]]*//p' "$out" 2>/dev/null | tr -d '[:space:]')
    git add -A && git commit -q -m "Add automated review $tag"
    # Commit review state only after the review succeeds, preserving the pre-review base for --redo.
    echo "$round" > "$RUN_DIR/review-round"
    if [ -n "$prev_base" ]; then
        printf '%s\n' "$prev_base" > "$BASE_FILE.review.prev"
        printf '%s\n' "$prev_file" > "$BASE_FILE.review-file.prev"
    else
        rm -f "$BASE_FILE.review.prev" "$BASE_FILE.review-file.prev"
    fi
    git rev-parse HEAD > "$BASE_FILE.review"; echo "$out" > "$BASE_FILE.review-file"
    case "$verdict" in
        pass) qf=$(qa_file)
              if [ -n "$qf" ] && [ -f "$qf" ]; then
                  notify "QA ready" "Code review passed. Run $qf on $QA_TARGET and fill in its last Results table, then run: scripts/run-plan.sh qa$(wording_note)"
              else
                  notify "Ready to merge" "All tasks done and reviewed (no QA file). Merge the branch.$(wording_note)"
              fi ;;
        fix)  if [ "$round" -le "$MAX_REVIEW_ROUNDS" ]; then log "Review asked for fixes"; execute
              else notify "Review failed" "Findings remain after $MAX_REVIEW_ROUNDS fix round(s). Read $out, resolve, then run: scripts/run-plan.sh execute"; fi ;;
        *)    notify "Review needs decision" "Read $out and $QUESTIONS, resolve, then run: scripts/run-plan.sh execute (or review --redo)" ;;
    esac
}

qa() {
    file=$(qa_file)
    { [ -n "$file" ] && [ -f "$file" ]; } || die "planning/PLAN.md names no QA file that exists (line 'QA: planning/qa/...')."
    if grep -qiE '^Status:[[:space:]]*superseded' "$file"; then
        reason=$(grep -iE '^Status:[[:space:]]*superseded' "$file" | head -1)
        die "$file is superseded ($reason). Update the 'QA:' line in planning/PLAN.md to the active QA file."
    fi
    # Your results are the only change expected: commit them so the branch is clean.
    if [ -n "$(git status --porcelain -- "$file")" ]; then
        git add -- "$file" && git commit -q -m "Record QA results: $file" -- "$file"
    fi
    ensure_branch
    results=$(qa_results "$file")
    [ -n "$results" ] || die "No Results table found in $file."
    open=$(printf '%s\n' "$results" | awk -F'\t' '$2 == "" { printf "%s ", $1 }')
    bad=$(printf '%s\n' "$results" | awk -F'\t' '$2 != "" && $2 !~ /^(pass|fail|accepted|n\/a)$/ { printf "%s ", $1 }')
    [ -z "$open" ] || die "QA incomplete: use case(s) $open have no result in the last Results table of $file."
    [ -z "$bad" ] || die "Use case(s) $bad in $file: write Pass, Fail, Accepted or N/A."
    fails=$(printf '%s\n' "$results" | awk -F'\t' '$2 == "fail" { printf "%s ", $1 }')
    # A comment on a Pass or N/A row is a finding too (QA-FORMAT.md, Results values).
    comments=$(printf '%s\n' "$results" | awk -F'\t' '($2 == "pass" || $2 == "n/a") && $3 == 1 { printf "%s ", $1 }')
    if [ -z "$fails" ] && [ -z "$comments" ]; then
        log "QA passed: $file"
        notify "Ready to merge" "QA passed ($file). Merge the branch.$(wording_note)"
        return
    fi
    qround=$(( $(qa_round) + 1 ))
    q=$(questions_sum)
    log "QA round $qround: failed use cases ${fails:-none}; comments on ${comments:-none}"
    claude -p "Act as the Planner (AGENTS.md, $AUTOMATION_DOC section Planner, QA failures$STACK_AUTO_NOTE). QA file: $file. Failed use cases: ${fails:-none}. Use cases with comments: ${comments:-none}. Add the next Results table as '## Results, round $((qround + 1))'." \
        --model "$PLANNER_MODEL" --permission-mode acceptEdits --allowedTools "$PLANNER_TOOLS" \
        --settings "$CLAUDE_AUTO_SETTINGS" \
        --output-format stream-json --verbose \
        > "$RUN_DIR/logs/qa-$qround.log" 2>&1 || die "Planner failed on the QA failures (usage limit?). See $RUN_DIR/logs/qa-$qround.log"
    verify_changed_paths planner_reviewer || die "Planner modified files outside planning/. Inspect git status."
    git add -A && git commit -q -m "Add fix tasks after QA round $qround"
    echo "$qround" > "$RUN_DIR/qa-round"
    echo 0 > "$RUN_DIR/review-round"   # the review after these fixes is a fix round (see review)
    if [ "$(questions_sum)" != "$q" ]; then
        notify "QA fix tasks have questions" "QA round $qround: read $QUESTIONS, answer in the design chat, then run: scripts/run-plan.sh qa --resume"
    elif [ "${AUTO_APPROVE_PLAN:-0}" = 1 ]; then
        execute
    else
        notify "Fix tasks ready" "QA round $qround: review $PENDING/ and the new Results table in $file, then run: scripts/run-plan.sh execute"
    fi
}

# After the developer answered, in the design chat, the questions a QA round raised.
qa_resume() {
    file=$(qa_file)
    { [ -n "$file" ] && [ -f "$file" ]; } || die "planning/PLAN.md names no QA file that exists (line 'QA: planning/qa/...')."
    qround=$(qa_round)
    [ "$qround" -gt 0 ] || die "No QA round to resume. Run: scripts/run-plan.sh qa"
    ensure_branch
    q=$(questions_sum)
    log "QA round $qround resumed after the design answers"
    claude -p "Act as the Planner (AGENTS.md, $AUTOMATION_DOC section Planner, QA failures, Resume$STACK_AUTO_NOTE). QA file: $file. Resume QA round $qround." \
        --model "$PLANNER_MODEL" --permission-mode acceptEdits --allowedTools "$PLANNER_TOOLS" \
        --settings "$CLAUDE_AUTO_SETTINGS" \
        --output-format stream-json --verbose \
        > "$RUN_DIR/logs/qa-$qround-resume.log" 2>&1 || die "Planner failed on the QA resume (usage limit?). See $RUN_DIR/logs/qa-$qround-resume.log"
    verify_changed_paths planner_reviewer || die "Planner modified files outside planning/. Inspect git status."
    git add -A && git commit -q -m "Add fix tasks after the answers to QA round $qround"
    if [ "$(questions_sum)" != "$q" ]; then
        notify "QA fix tasks have questions" "QA round $qround: read $QUESTIONS, answer in the design chat, then run: scripts/run-plan.sh qa --resume"
    elif [ "${AUTO_APPROVE_PLAN:-0}" = 1 ]; then
        execute
    else
        notify "Fix tasks ready" "QA round $qround: review $PENDING/ and the last Results table in $file, then run: scripts/run-plan.sh execute"
    fi
}

case "${1:-}" in
    plan)    shift; plan "$*" ;;
    execute) execute ;;
    review)  shift; review "${1:-}" ;;
    qa)      if [ "${2:-}" = "--resume" ]; then qa_resume; else qa; fi ;;
    *)       sed -n '2,17p' "$0"; exit 1 ;;
esac
