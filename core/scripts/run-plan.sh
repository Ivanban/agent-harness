#!/bin/bash
# Automated plan runner: planner -> executor/tester -> code reviewer -> human sign-off & feedback.
# Role rules: .harness/core/docs/AUTOMATION.md (+ stack automation.md).
# Project manifest: harness.json. Runners, models, and limits: scripts/automation.env.
#
# Usage:
#   scripts/run-plan.sh plan "<what to plan>"   Planner writes the tasks, then stops for your OK
#   scripts/run-plan.sh execute                 Runs every pending task, then the final review
#   scripts/run-plan.sh review [--redo|--full]  Runs the final review (--redo repeats last; --full reviews from branch base + full UI tests)
#   scripts/run-plan.sh signoff [--resume]      (alias: approve) Review Sign-off Brief -> [a] approve & finish or [f] submit feedback
#   scripts/run-plan.sh answer                  Resolves open blocking questions (via Spec Arbiter) and wording notes
#   scripts/run-plan.sh qa [--resume]           Legacy/optional: process a plan's structured QA file when PLAN.md sets QA:
#
# Follow any agent log live (needs jq): scripts/follow-log.sh planning/run/logs/plan.log

set -u

# Keep macOS awake while the script runs (no idle, system on power, or disk sleep).
if command -v caffeinate >/dev/null 2>&1; then
    caffeinate -ims -w $$ &
fi

HARNESS_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
REPO_ROOT="${HARNESS_PROJECT_ROOT:-$(git rev-parse --show-toplevel 2>/dev/null || pwd)}"
cd "$REPO_ROOT" || exit 1
export HARNESS_PROJECT_ROOT="$REPO_ROOT"

# Load project automation.env first (exported so harness-config.py can expand custom toolVars),
# then load merged harness.json + stack.json defaults.
[ -f scripts/automation.env ] || { echo "error: missing scripts/automation.env" >&2; exit 1; }
set -a
. scripts/automation.env
set +a
eval "$(python3 -I "$HARNESS_DIR/bin/harness-config.py" shell-env)" || {
    echo "error: failed to load harness.json" >&2
    exit 1
}

PROJECT_NAME="${HARNESS_PROJECT_NAME:-$(basename "$REPO_ROOT")}"
QA_TARGET="${HARNESS_QA_TARGET:-your QA environment}"
AUTOMATION_DOC="${HARNESS_REL_DIR}/core/docs/AUTOMATION.md"
QA_FORMAT_DOC="${HARNESS_REL_DIR}/core/docs/QA-FORMAT.md"
STACK_AUTO_NOTE=""
[ -n "${HARNESS_STACK_AUTOMATION:-}" ] && STACK_AUTO_NOTE=" and ${HARNESS_STACK_AUTOMATION}"

# Default tool lists from stack.json if scripts/automation.env did not override them.
PLANNER_TOOLS="${PLANNER_TOOLS:-$HARNESS_DEFAULT_PLANNER_TOOLS}"
REVIEWER_TOOLS="${REVIEWER_TOOLS:-$HARNESS_DEFAULT_REVIEWER_TOOLS}"

RUN_DIR=planning/run
ARBITER_DIR="$RUN_DIR/arbiter"
DESIGN_BRIEF="$RUN_DIR/design-brief.md"
PENDING=planning/tasks/pending
DONE=planning/tasks/done
QUESTIONS=planning/QUESTIONS.md
FEEDBACK_FILE=planning/FEEDBACK.md
STATUS="$RUN_DIR/status.tsv"
CLAUDE_AUTO_SETTINGS="$REPO_ROOT/.claude/automation-settings.json"
CLAUDE_SPEC_SETTINGS="$REPO_ROOT/.claude/spec-editor-settings.json"

# Per-role CLI runner defaults (backwards compatible when *_RUNNER is omitted in automation.env).
PLANNER_RUNNER="${PLANNER_RUNNER:-claude}"
REVIEWER_RUNNER="${REVIEWER_RUNNER:-claude}"
ARBITER_RUNNER="${ARBITER_RUNNER:-$REVIEWER_RUNNER}"
ARBITER_MODEL="${ARBITER_MODEL:-$REVIEWER_MODEL}"
EXECUTOR_RUNNER="${EXECUTOR_RUNNER:-opencode}"
TESTER_RUNNER="${TESTER_RUNNER:-opencode}"
ESCALATION_RUNNER="${ESCALATION_RUNNER:-$EXECUTOR_RUNNER}"

PLAN_RETRIES=0
QA_AUTO_RESUMED=0
SIGNOFF_AUTO_RESUMED=0
mkdir -p "$RUN_DIR/logs" "$ARBITER_DIR"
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
    elif command -v notify-send >/dev/null 2>&1; then
        notify-send "$PROJECT_NAME: $1" "$2" >/dev/null 2>&1 || true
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
    [ "$wc" -gt 0 ] && printf ' (Also: %s wording-only spec note(s) in %s — run scripts/run-plan.sh answer to apply.)' "$wc" "$QUESTIONS"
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

# Resolves custom shell command template for a role when *_RUNNER="custom".
custom_cmd_for_role() { # role
    case "$1" in
        planner)      printf '%s' "${PLANNER_CMD:-${CUSTOM_AGENT_CMD:-}}" ;;
        reviewer)     printf '%s' "${REVIEWER_CMD:-${CUSTOM_AGENT_CMD:-}}" ;;
        arbiter|spec_applier|discuss) printf '%s' "${ARBITER_CMD:-${CUSTOM_AGENT_CMD:-}}" ;;
        executor)     printf '%s' "${EXECUTOR_CMD:-${CUSTOM_AGENT_CMD:-}}" ;;
        tester)       printf '%s' "${TESTER_CMD:-${CUSTOM_AGENT_CMD:-}}" ;;
        escalation)   printf '%s' "${ESCALATION_CMD:-${EXECUTOR_CMD:-${CUSTOM_AGENT_CMD:-}}}" ;;
        *)            printf '%s' "${CUSTOM_AGENT_CMD:-}" ;;
    esac
}

# Headless agent invocation across pluggable CLI runners.
# Usage: run_agent <role> <runner> <model> <logfile> <prompt> [tools] [settings_file]
run_agent() {
    ra_role="$1"; ra_runner="$2"; ra_model="$3"; ra_log="$4"; ra_prompt="$5"
    ra_tools="${6:-}"; ra_settings="${7:-}"

    case "$ra_runner" in
        claude)
            set -- -p "$ra_prompt" --model "$ra_model"
            if [ "$ra_role" != "arbiter" ]; then
                set -- "$@" --permission-mode acceptEdits
            fi
            [ -n "$ra_tools" ] && set -- "$@" --allowedTools "$ra_tools"
            [ -n "$ra_settings" ] && [ -f "$ra_settings" ] && set -- "$@" --settings "$ra_settings"
            set -- "$@" --output-format stream-json --verbose
            claude "$@" > "$ra_log" 2>&1
            ;;
        opencode)
            case "$ra_role" in
                executor|tester)
                    opencode run --agent "$ra_role" --model "$ra_model" "$ra_prompt" > "$ra_log" 2>&1
                    ;;
                *)
                    opencode run --model "$ra_model" "$ra_prompt" > "$ra_log" 2>&1
                    ;;
            esac
            ;;
        agy)
            case "$ra_role" in
                arbiter)
                    agy -p "$ra_prompt" --model "$ra_model" --mode=default --output-format stream-json > "$ra_log" 2>&1
                    ;;
                planner|spec_applier)
                    agy -p "$ra_prompt" --model "$ra_model" --mode=accept-edits --output-format stream-json > "$ra_log" 2>&1
                    ;;
                *)
                    agy -p "$ra_prompt" --model "$ra_model" --mode=auto --sandbox --output-format stream-json > "$ra_log" 2>&1
                    ;;
            esac
            ;;
        gemini)
            case "$ra_role" in
                arbiter)
                    gemini -p "$ra_prompt" --model "$ra_model" --output-format stream-json > "$ra_log" 2>&1
                    ;;
                *)
                    gemini -p "$ra_prompt" --model "$ra_model" --approval-mode auto_edit --output-format stream-json > "$ra_log" 2>&1
                    ;;
            esac
            ;;
        codex)
            case "$ra_role" in
                arbiter)
                    codex exec --model "$ra_model" --sandbox read-only "$ra_prompt" > "$ra_log" 2>&1
                    ;;
                *)
                    codex exec --model "$ra_model" --full-auto "$ra_prompt" > "$ra_log" 2>&1
                    ;;
            esac
            ;;
        custom)
            ra_cmd=$(custom_cmd_for_role "$ra_role")
            if [ -z "$ra_cmd" ]; then
                printf 'error: %s runner is "custom" but no %s_CMD or CUSTOM_AGENT_CMD is set in scripts/automation.env\n' "$ra_role" "$(printf '%s' "$ra_role" | tr '[:lower:]' '[:upper:]')" > "$ra_log"
                return 1
            fi
            HARNESS_AGENT_ROLE="$ra_role" \
            HARNESS_AGENT_MODEL="$ra_model" \
            HARNESS_AGENT_PROMPT="$ra_prompt" \
            HARNESS_AGENT_TOOLS="$ra_tools" \
            HARNESS_AGENT_SETTINGS="$ra_settings" \
            HARNESS_AGENT_INTERACTIVE=0 \
            sh -c "$ra_cmd" > "$ra_log" 2>&1
            ;;
        *)
            printf 'error: unsupported runner "%s" for role "%s" (supported: claude, opencode, agy, gemini, codex, custom)\n' "$ra_runner" "$ra_role" > "$ra_log"
            return 1
            ;;
    esac
}

# Interactive terminal discussion ([d] option in question triage / wording sweep).
# Usage: run_interactive_agent <role> <runner> <model> <prompt> [settings_file]
run_interactive_agent() {
    ri_role="$1"; ri_runner="$2"; ri_model="$3"; ri_prompt="$4"; ri_settings="${5:-}"
    case "$ri_runner" in
        claude)
            if [ -n "$ri_settings" ] && [ ! -f "$ri_settings" ]; then
                printf 'Missing %s — run: python3 %s/bin/sync.py\n' "$ri_settings" "$HARNESS_REL_DIR" > /dev/tty
                return 1
            fi
            claude --model "$ri_model" --settings "$ri_settings" "$ri_prompt" < /dev/tty > /dev/tty 2>&1
            ;;
        agy)
            agy -i "$ri_prompt" --model "$ri_model" < /dev/tty > /dev/tty 2>&1
            ;;
        gemini)
            gemini -i "$ri_prompt" --model "$ri_model" < /dev/tty > /dev/tty 2>&1
            ;;
        opencode)
            opencode --model "$ri_model" --prompt "$ri_prompt" < /dev/tty > /dev/tty 2>&1
            ;;
        codex)
            codex --model "$ri_model" "$ri_prompt" < /dev/tty > /dev/tty 2>&1
            ;;
        custom)
            ri_cmd=$(custom_cmd_for_role "$ri_role")
            if [ -z "$ri_cmd" ]; then
                printf 'error: runner is "custom" but no ARBITER_CMD or CUSTOM_AGENT_CMD is set\n' > /dev/tty
                return 1
            fi
            HARNESS_AGENT_ROLE="$ri_role" \
            HARNESS_AGENT_MODEL="$ri_model" \
            HARNESS_AGENT_PROMPT="$ri_prompt" \
            HARNESS_AGENT_TOOLS="" \
            HARNESS_AGENT_SETTINGS="$ri_settings" \
            HARNESS_AGENT_INTERACTIVE=1 \
            sh -c "$ri_cmd" < /dev/tty > /dev/tty 2>&1
            ;;
        *)
            printf 'error: unsupported interactive runner "%s"\n' "$ri_runner" > /dev/tty
            return 1
            ;;
    esac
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

has_tty() { ( : < /dev/tty ) 2>/dev/null; }

# Always interactive: notifies and waits in the terminal for the developer.
# Sets CHOICE to retry, skip or quit.
wait_developer() { # title message
    notify "$1" "$2"
    if ! has_tty; then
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
is_ui_test_task() { grep -qE '^Verification:[[:space:]]*ui-test([[:space:]]|$|\()' "$1"; }
ui_test_suite() {
    sed -n 's/^Verification:[[:space:]]*ui-test[[:space:]]*(\([^)]*\)).*/\1/p' "$1" \
        | head -1 \
        | tr -d '`' \
        | sed 's/[[:space:]]*,[[:space:]]*/,/g; s/^[[:space:],]*//; s/[[:space:],]*$//; s/,,*/,/g'
}
# Returns 0 if a --changed ui-test.sh log indicates UI tests were skipped (no suites affected).
ui_tests_skipped() {
    grep -qiE \
        '(skip(ping|ped)?[[:space:]:-]+(ui[[:space:]]+(test|suite)|no[[:space:]])|ui[[:space:]]+(test|suite)s?[[:space:]]+skipped|no[[:space:]]+(affected[[:space:]]+|matching[[:space:]]+)?(ui[[:space:]-]+(suites?|tests?|files?|changes?|impacting|related)|suites?[[:space:]]+(affected|matched|to run))|0[[:space:]]+(ui[[:space:]]+)?suites?)' \
        "$1"
}

# Rows of the active QA round's Results table(s): number<TAB>result (lowercase, trimmed)<TAB>1 if "What you saw" has text.
qa_results() {
    python3 -I "$HARNESS_DIR/bin/qa-results.py" "$1"
}

arbiter_py() {
    python3 -I "$HARNESS_DIR/bin/arbiter.py" "$@"
}

current_base_commit() {
    if [ -n "${BASE_FILE:-}" ] && [ -f "${BASE_FILE:-}" ]; then
        cat "$BASE_FILE"
        return
    fi
    b=$(git rev-parse --abbrev-ref HEAD 2>/dev/null || true)
    bf="$RUN_DIR/base-$(echo "$b" | tr '/' '-')"
    [ -f "$bf" ] && cat "$bf"
}

copy_to_clipboard() {
    if command -v pbcopy >/dev/null 2>&1; then
        pbcopy
        return 0
    elif command -v wl-copy >/dev/null 2>&1; then
        wl-copy
        return 0
    elif command -v xclip >/dev/null 2>&1; then
        xclip -selection clipboard
        return 0
    fi
    return 1
}

# Commits only docs/spec and planning/QUESTIONS.md so WIP source edits stay untouched.
commit_spec_changes() { # commit_msg
    msg="$1"
    set --
    [ -d docs/spec ] && set -- "$@" docs/spec
    [ -f "$QUESTIONS" ] && set -- "$@" "$QUESTIONS"
    [ "$#" -gt 0 ] || return 0
    if [ -n "$(git status --porcelain -- "$@")" ]; then
        git add -- "$@" && git commit -q -m "$msg" -- "$@" || die "Failed to commit spec update ($msg)."
    fi
}

# Commits only files changed since snap_json (leaving any pre-existing WIP untouched).
commit_approved_changes() { # snap_json commit_msg
    ca_snap="$1"; ca_msg="$2"
    ca_list="$ARBITER_DIR/commit-paths-$$.txt"
    arbiter_py changed-since "$ca_snap" > "$ca_list"
    if [ ! -s "$ca_list" ]; then
        rm -f "$ca_list"
        return 1
    fi
    set --
    while IFS= read -r p; do
        [ -n "$p" ] && set -- "$@" "$p"
    done < "$ca_list"
    rm -f "$ca_list"
    [ "$#" -gt 0 ] || return 1
    git add -- "$@" && git commit -q -m "$ca_msg" -- "$@" || die "Failed to commit approved changes ($ca_msg)."
    return 0
}

# Runs the read-only Spec Arbiter on one blocking question.
# Sets ARBITER_MD and ARBITER_VERDICT (resolved | needs-human).
run_arbiter_for_question() { # tag q_id q_heading task_file
    a_tag="$1"; a_qid="$2"; a_heading="$3"; a_task="${4:-}"
    a_log="$RUN_DIR/logs/arbiter-$a_tag.log"
    a_md="$ARBITER_DIR/$a_tag.md"
    a_snap="$ARBITER_DIR/$a_tag.snap.json"
    task_note=""; [ -n "$a_task" ] && task_note=" Active task: $a_task."
    brief_note=""; [ -f "$DESIGN_BRIEF" ] && brief_note=" Phase design brief: $DESIGN_BRIEF."

    log "Spec Arbiter ($a_qid, $ARBITER_RUNNER/$ARBITER_MODEL): checking $a_heading"
    arbiter_py snapshot-tree "$a_snap"
    if run_agent arbiter "$ARBITER_RUNNER" "$ARBITER_MODEL" "$a_log" \
        "Act as the Spec Arbiter ($AUTOMATION_DOC, Spec Arbiter). Evaluate ONLY this open blocking question in $QUESTIONS: \"$a_heading\".${task_note}${brief_note} Output your structured report directly as your final response." \
        "Read,Grep,Glob" "$CLAUDE_AUTO_SETTINGS"; then
        arbiter_py verify-tree "$a_snap" || die "Spec Arbiter modified files unexpectedly. Inspect git status."
        arbiter_py extract-result "$a_log" "$a_md"
    else
        log "Spec Arbiter ($a_qid): $ARBITER_RUNNER exited with an error (see $a_log); falling back to human"
        printf 'VERDICT: needs-human\n\n## Question\n%s\n\n## Context found\nSpec Arbiter could not run (see %s).\n' \
            "$a_heading" "$a_log" > "$a_md"
    fi
    ARBITER_MD="$a_md"
    ARBITER_VERDICT=$(arbiter_py verdict "$a_md")
}

# Applies an approved numbered option from an Arbiter report to docs/spec/ and removes the question.
apply_spec_option() { # tag q_id q_heading arbiter_md opt_num
    ap_tag="$1"; ap_qid="$2"; ap_heading="$3"; ap_md="$4"; ap_opt="$5"
    if [ "$ARBITER_RUNNER" = "claude" ] && [ ! -f "$CLAUDE_SPEC_SETTINGS" ]; then
        echo "error: missing $CLAUDE_SPEC_SETTINGS — run: python3 ${HARNESS_REL_DIR}/bin/sync.py" > /dev/tty
        return 1
    fi
    ap_chosen="$ARBITER_DIR/$ap_tag-opt-$ap_opt.md"
    ap_log="$RUN_DIR/logs/spec-apply-$ap_tag-opt-$ap_opt.log"
    ap_snap="$ARBITER_DIR/$ap_tag.apply.snap.json"
    arbiter_py extract-option "$ap_md" "$ap_opt" > "$ap_chosen" || return 1

    log "Spec Applier ($ap_qid, $ARBITER_RUNNER/$ARBITER_MODEL): applying option $ap_opt"
    arbiter_py snapshot-tree "$ap_snap"
    if ! run_agent spec_applier "$ARBITER_RUNNER" "$ARBITER_MODEL" "$ap_log" \
        "Act as the Spec Applier ($AUTOMATION_DOC, Spec Applier). Apply the exact developer-approved option in $ap_chosen to the target file(s) it names (following ${HARNESS_REL_DIR}/core/docs/DOC-FORMAT.md for docs/spec/) and remove the answered question \"$ap_heading\" from $QUESTIONS. Do not make any unrelated edits." \
        "Read,Grep,Glob,Write,Edit" "$CLAUDE_SPEC_SETTINGS"; then
        log "Spec Applier ($ap_qid): $ARBITER_RUNNER exited with an error (see $ap_log)"
        return 1
    fi
    if arbiter_py has-question "$QUESTIONS" "$ap_heading"; then
        arbiter_py remove-question "$QUESTIONS" "$ap_heading" || true
    fi
    commit_approved_changes "$ap_snap" "Update docs for $ap_qid (option $ap_opt)" || true
    log "Spec Applier ($ap_qid): committed option $ap_opt"
    return 0
}

# Interactive resolution for a single needs-human blocking question.
# Sets RESOLVE_OUTCOME to: applied | manual | skip | quit.
resolve_question_interactive() { # tag q_id q_heading arbiter_md
    rq_tag="$1"; rq_qid="$2"; rq_heading="$3"; rq_md="$4"
    notify "Question $rq_qid" "Needs design decision: $rq_heading"
    if ! has_tty; then
        log "No interactive terminal (/dev/tty); parking question $rq_qid for: scripts/run-plan.sh answer"
        RESOLVE_OUTCOME=skip
        return
    fi

    opt_count=$(arbiter_py option-count "$rq_md")
    printf '\n' > /dev/tty
    arbiter_py print-summary "$rq_md" > /dev/tty

    while :; do
        if [ "$opt_count" -gt 0 ]; then
            printf '  [1..%s] apply option   [c] copy for Design Chat   [d] discuss inline (%s)   [s] skip   [q] stop\n> ' "$opt_count" "$ARBITER_RUNNER" > /dev/tty
        else
            printf '  [c] copy for Design Chat   [d] discuss inline (%s)   [s] skip   [q] stop\n> ' "$ARBITER_RUNNER" > /dev/tty
        fi
        read -r ans < /dev/tty || ans=q
        case "$ans" in
            [1-9]|[1-9][0-9])
                if [ "$ans" -ge 1 ] && [ "$ans" -le "$opt_count" ]; then
                    if apply_spec_option "$rq_tag" "$rq_qid" "$rq_heading" "$rq_md" "$ans"; then
                        RESOLVE_OUTCOME=applied
                        return
                    fi
                    printf 'Spec Applier failed (check %s/logs/). Choose another option.\n' "$RUN_DIR" > /dev/tty
                else
                    printf 'Enter a number between 1 and %s.\n' "$opt_count" > /dev/tty
                fi
                ;;
            c|C)
                brief_file="$ARBITER_DIR/$rq_tag-chat-brief.md"
                arbiter_py build-chat-brief "$QUESTIONS" "$rq_md" "$(current_base_commit)" > "$brief_file"
                if copy_to_clipboard < "$brief_file"; then
                    printf '\nCopied Design Chat brief to clipboard (also saved to %s).\n' "$brief_file" > /dev/tty
                else
                    printf '\n--- Copy this into your Design Chat ---\n' > /dev/tty
                    cat "$brief_file" > /dev/tty
                    printf '---------------------------------------\n' > /dev/tty
                fi
                while :; do
                    printf 'Update docs/spec/ and remove the question in %s, then press Enter (or "b" to go back): ' "$QUESTIONS" > /dev/tty
                    read -r wait_ans < /dev/tty || wait_ans=b
                    case "$wait_ans" in
                        b|B) break ;;
                    esac
                    if ! arbiter_py has-question "$QUESTIONS" "$rq_heading"; then
                        commit_spec_changes "Update spec for $rq_qid (design chat)"
                        log "Developer resolved $rq_qid via Design Chat"
                        RESOLVE_OUTCOME=manual
                        return
                    fi
                    printf 'Question "%s" is still in %s. Remove it once answered, or press "b" to go back.\n' "$rq_heading" "$QUESTIONS" > /dev/tty
                done
                ;;
            d|D)
                d_snap="$ARBITER_DIR/$rq_tag.discuss.snap.json"
                arbiter_py snapshot-tree "$d_snap"
                run_interactive_agent discuss "$ARBITER_RUNNER" "$ARBITER_MODEL" \
                    "Let's resolve this open question from $QUESTIONS: \"$rq_heading\". Read $rq_md first for the cross-spec analysis and options. Discuss with me, then once we agree, update the target file(s) we agree on (following ${HARNESS_REL_DIR}/core/docs/DOC-FORMAT.md for docs/spec/) and remove the question from $QUESTIONS." \
                    "$CLAUDE_SPEC_SETTINGS" || true
                if ! arbiter_py has-question "$QUESTIONS" "$rq_heading"; then
                    commit_approved_changes "$d_snap" "Update docs for $rq_qid (inline design)" || true
                    log "Developer resolved $rq_qid via inline $ARBITER_RUNNER session"
                    RESOLVE_OUTCOME=manual
                    return
                fi
                printf 'Question "%s" is still in %s.\n' "$rq_heading" "$QUESTIONS" > /dev/tty
                ;;
            s|S)
                log "Developer: skip question $rq_qid"
                RESOLVE_OUTCOME=skip
                return
                ;;
            q|Q)
                log "Developer: stop at question $rq_qid"
                RESOLVE_OUTCOME=quit
                return
                ;;
        esac
    done
}

# Triages blocking questions (new ones relative to before_file, or all blocking if before_file is empty).
# Sets TRIAGE_STATUS (none | resolved | answered | skipped | quit) and TRIAGE_RESOLVED_FILES.
triage_questions() { # ctx_tag before_file task_file
    tq_ctx="$1"; tq_before="$2"; tq_task="${3:-}"
    tq_list="$ARBITER_DIR/$tq_ctx-list.tsv"
    if [ -n "$tq_before" ] && [ -f "$tq_before" ]; then
        arbiter_py diff-questions "$tq_before" "$QUESTIONS" > "$tq_list"
    else
        arbiter_py list-questions "$QUESTIONS" --blocking | awk -F'\t' '{print $1 "\t" $3}' > "$tq_list"
    fi

    TRIAGE_STATUS=none
    TRIAGE_RESOLVED_FILES=""
    tq_any_resolved=0
    tq_any_answered=0
    tq_any_skipped=0
    tq_idx=0

    while IFS="$(printf '\t')" read -r q_id q_heading; do
        [ -n "$q_heading" ] || continue
        # Skip if already removed by an earlier multi-question Design Chat turn.
        if ! arbiter_py has-question "$QUESTIONS" "$q_heading"; then
            tq_any_answered=1
            continue
        fi
        tq_idx=$((tq_idx + 1))
        q_tag="${tq_ctx}-${tq_idx}-$(printf '%s' "$q_id" | tr -cd 'A-Za-z0-9_-')"
        run_arbiter_for_question "$q_tag" "$q_id" "$q_heading" "$tq_task"
        if [ "$ARBITER_VERDICT" = "resolved" ]; then
            log "Spec Arbiter resolved $q_id from existing spec ($ARBITER_MD)"
            arbiter_py remove-question "$QUESTIONS" "$q_heading" || true
            [ -z "$tq_task" ] && commit_spec_changes "Resolve false-blocker question $q_id from existing spec"
            tq_any_resolved=1
            TRIAGE_RESOLVED_FILES="${TRIAGE_RESOLVED_FILES:+$TRIAGE_RESOLVED_FILES }$ARBITER_MD"
        else
            resolve_question_interactive "$q_tag" "$q_id" "$q_heading" "$ARBITER_MD"
            case "$RESOLVE_OUTCOME" in
                applied|manual) tq_any_answered=1 ;;
                skip)           tq_any_skipped=1 ;;
                quit)           TRIAGE_STATUS=quit; return ;;
            esac
        fi
    done < "$tq_list"

    if [ "$tq_any_skipped" = 1 ]; then
        TRIAGE_STATUS=skipped
    elif [ "$tq_any_answered" = 1 ]; then
        TRIAGE_STATUS=answered
    elif [ "$tq_any_resolved" = 1 ]; then
        TRIAGE_STATUS=resolved
    fi
}

run_task() {
    f=$1; id=$(task_id "$f"); title=$(task_title "$f")
    agent=executor; runner=$EXECUTOR_RUNNER; model=$EXECUTOR_MODEL
    if grep -q '^Role: Tester' "$f"; then agent=tester; runner=$TESTER_RUNNER; model=$TESTER_MODEL; fi
    q=$(questions_sum)
    w=$(wording_questions_count)
    feedback=""
    attempt=0
    arbiter_resolutions=0
    log "Task $id ($agent, $runner/$model): $title"
    while :; do
        if [ "$attempt" -ge $((MAX_ATTEMPTS + 1)) ]; then
            reason="still failing after $attempt attempts"
            log "Task $id: $reason"
            if on_failure "$id" "$reason" "$RUN_DIR/logs/"; then
                attempt=0
                runner=$([ "$agent" = tester ] && echo "$TESTER_RUNNER" || echo "$EXECUTOR_RUNNER")
                model=$([ "$agent" = tester ] && echo "$TESTER_MODEL" || echo "$EXECUTOR_MODEL")
                continue
            fi
            park "$id" failed "$reason"; return
        fi
        attempt=$((attempt + 1))
        if [ "$attempt" -gt "$MAX_ATTEMPTS" ]; then
            runner=$ESCALATION_RUNNER
            model=$ESCALATION_MODEL
        fi
        set_status "$id" running "$attempt"

        before_q="$ARBITER_DIR/$id-attempt-$attempt-before.txt"
        arbiter_py snapshot-questions "$QUESTIONS" > "$before_q"
        agent_log="$RUN_DIR/logs/$id-$agent-$attempt.log"
        if ! run_agent "$agent" "$runner" "$model" "$agent_log" \
            "Run task $f in automated mode ($AUTOMATION_DOC, Executor and Tester$STACK_AUTO_NOTE).$feedback"; then
            log "Task $id attempt $attempt: $runner exited with an error"
            if on_failure "$id" "$runner exited with an error (usage limit or crash)" "$agent_log"; then
                attempt=$((attempt - 1)); continue
            fi
            park "$id" failed "$runner exited with an error"; return
        fi
        if [ "$(questions_sum)" != "$q" ]; then
            log "Task $id attempt $attempt: blocking question added to $QUESTIONS"
            triage_questions "task-$id-a$attempt" "$before_q" "$f"
            case "$TRIAGE_STATUS" in
                resolved)
                    q=$(questions_sum); w=$(wording_questions_count)
                    arbiter_resolutions=$((arbiter_resolutions + 1))
                    [ "$arbiter_resolutions" -le 2 ] && attempt=$((attempt - 1))
                    feedback=" The Spec Arbiter answered your question from existing specs: read ${TRIAGE_RESOLVED_FILES}, keep the work you already did, and finish the task."
                    continue ;;
                answered)
                    q=$(questions_sum); w=$(wording_questions_count)
                    attempt=$((attempt - 1))
                    resolved_extra=""
                    [ -n "$TRIAGE_RESOLVED_FILES" ] && resolved_extra=" Also read ${TRIAGE_RESOLVED_FILES}."
                    feedback=" Your question was answered in the spec: re-read the updated rules in docs/spec/ that the task quotes,${resolved_extra} keep the work you already did, and finish the task."
                    continue ;;
                skipped)
                    park "$id" blocked "question added to $QUESTIONS"; return ;;
                quit)
                    park "$id" blocked "question added to $QUESTIONS"
                    die "Stopped at task $id (question in $QUESTIONS). Run: scripts/run-plan.sh answer, then scripts/run-plan.sh execute" ;;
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
        if is_ui_test_task "$f" && [ -x scripts/ui-test.sh ]; then
            ui_suite=$(ui_test_suite "$f")
            if [ -n "$ui_suite" ]; then
                log "Task $id attempt $attempt: running scripts/ui-test.sh --only $ui_suite"
                if ! scripts/ui-test.sh --only "$ui_suite" >> "$check_log" 2>&1; then
                    log "Task $id attempt $attempt: UI tests ($ui_suite) failed"
                    feedback=" Attempt $attempt failed scripts/ui-test.sh --only $ui_suite: read $check_log and fix every error."
                    continue
                fi
            else
                log "Task $id attempt $attempt: running scripts/ui-test.sh"
                if ! scripts/ui-test.sh >> "$check_log" 2>&1; then
                    log "Task $id attempt $attempt: UI tests failed"
                    feedback=" Attempt $attempt failed scripts/ui-test.sh: read $check_log and fix every error."
                    continue
                fi
            fi
        fi
        log "Task $id attempt $attempt: checks passed"
        commit_task "$f" "$id" "$title"; return
    done
}

plan() {
    [ -n "${1:-}" ] || { echo "Usage: scripts/run-plan.sh plan \"<what to plan>\""; exit 1; }
    ensure_branch
    q=$(questions_sum)
    before_q="$ARBITER_DIR/plan-r$PLAN_RETRIES-before.txt"
    arbiter_py snapshot-questions "$QUESTIONS" > "$before_q"
    brief_note=""
    [ -f "$DESIGN_BRIEF" ] && brief_note=" Read phase design brief: $DESIGN_BRIEF."
    log "Planning ($PLANNER_RUNNER/$PLANNER_MODEL): $1"
    run_agent planner "$PLANNER_RUNNER" "$PLANNER_MODEL" "$RUN_DIR/logs/plan.log" \
        "Act as the Planner (AGENTS.md, $AUTOMATION_DOC section Planner$STACK_AUTO_NOTE).${brief_note} Plan: $1" \
        "$PLANNER_TOOLS" "$CLAUDE_AUTO_SETTINGS" \
        || die "Planner failed ($PLANNER_RUNNER error or usage limit). See $RUN_DIR/logs/plan.log"
    verify_changed_paths planner_reviewer || die "Planner modified files outside planning/. Inspect git status."
    git add -A && git commit -q -m "Add plan: $1"
    if [ "$(questions_sum)" != "$q" ]; then
        triage_questions "plan-r$PLAN_RETRIES" "$before_q" ""
        case "$TRIAGE_STATUS" in
            resolved|answered)
                if [ "$PLAN_RETRIES" -lt 1 ]; then
                    PLAN_RETRIES=$((PLAN_RETRIES + 1))
                    log "Plan questions resolved; re-running Planner with updated specs"
                    plan "$1"
                    return
                fi
                notify "Plan questions resolved" "Specs updated. Review planning/PLAN.md or re-run: scripts/run-plan.sh plan \"$1\""
                return ;;
            *)
                notify "Plan has questions" "Run: scripts/run-plan.sh answer, then re-run: scripts/run-plan.sh plan \"$1\""
                return ;;
        esac
    fi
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
    if [ -n "$missing_spike_qa" ]; then
        notify "Plan incomplete" "Spike task(s) $(printf '%s' "$missing_spike_qa" | sed 's/ *$//') have no existing spike verification file. Add it ($QA_FORMAT_DOC), then run: scripts/run-plan.sh execute"
    elif [ -n "$bad_deferred" ]; then
        notify "Plan incomplete" "Deferred-test task(s) $(printf '%s' "$bad_deferred" | sed 's/ *$//') do not point to a pending Tester task. Fix the plan, then run: scripts/run-plan.sh execute"
    else
        notify "Plan ready" "Review planning/PLAN.md and $PENDING/ for approval, then run: scripts/run-plan.sh execute$(wording_note)"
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
        next_hint="run: scripts/run-plan.sh execute"
        [ -n "$blocked_ids" ] && next_hint="run: scripts/run-plan.sh answer, then scripts/run-plan.sh execute"
        notify "Tasks skipped" "$summary Check $QUESTIONS and $RUN_DIR/run.log, then $next_hint"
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
    # Round 1 reviews the whole run; later rounds, and every review after a QA round, review only the fix tasks.
    review_base=$(cat "$BASE_FILE")
    scope="Base commit: $review_base."
    if [ "$mode" != "--full" ] && { [ "$round" -gt 1 ] || [ "$qround" -gt 0 ]; } && [ -n "$prev_base" ]; then
        review_base="$prev_base"
        scope="Fix round ($AUTOMATION_DOC, Reviewer, Fix rounds). Base commit: $prev_base. Previous review: $prev_file."
    fi
    ui_test_note=""
    # Normal reviews run scoped UI tests (--changed <base>) when supported; --full always runs the full regression gate.
    if [ -x scripts/ui-test.sh ]; then
        ui_test_log="$RUN_DIR/logs/review-ui-test-$tag.log"
        if [ "$mode" != "--full" ] && grep -q -- '--changed' scripts/ui-test.sh 2>/dev/null; then
            log "Review round $tag: running scoped UI tests (scripts/ui-test.sh --changed $review_base)"
            if scripts/ui-test.sh --changed "$review_base" > "$ui_test_log" 2>&1; then
                if ui_tests_skipped "$ui_test_log"; then
                    log "Review round $tag: scoped UI tests skipped (no UI suites affected since $review_base)"
                    ui_test_note=" UI tests log: $ui_test_log (skipped — scoped --changed $review_base found no affected UI suites; run scripts/run-plan.sh review --full for the full regression gate)."
                else
                    log "Review round $tag: scoped UI tests passed"
                    ui_test_note=" UI tests log: $ui_test_log (passed, scoped --changed $review_base)."
                fi
            else
                log "Review round $tag: scoped UI tests failed (see $ui_test_log); passing failure log to Reviewer"
                ui_test_note=" UI tests log: $ui_test_log (FAILED, scoped --changed $review_base — inspect every failure, diagnose app vs test bug, and issue VERDICT: fix or VERDICT: needs-developer)."
            fi
        else
            log "Review round $tag: running full UI tests (scripts/ui-test.sh)"
            if scripts/ui-test.sh > "$ui_test_log" 2>&1; then
                log "Review round $tag: full UI tests passed"
                ui_test_note=" UI tests log: $ui_test_log (passed, full suite)."
            else
                log "Review round $tag: full UI tests failed (see $ui_test_log); passing failure log to Reviewer"
                ui_test_note=" UI tests log: $ui_test_log (FAILED, full suite — inspect every failure, diagnose app vs test bug, and issue VERDICT: fix or VERDICT: needs-developer)."
            fi
        fi
    fi
    last=""; [ "$round" -gt "$MAX_REVIEW_ROUNDS" ] && last=" This is the last review round."
    q=$(questions_sum)
    before_q="$ARBITER_DIR/review-$tag-before.txt"
    arbiter_py snapshot-questions "$QUESTIONS" > "$before_q"
    qf=$(qa_file)
    qa_note=""
    [ -n "$qf" ] && qa_note=" QA file: $qf."
    log "Review round $tag ($REVIEWER_RUNNER/$REVIEWER_MODEL)"
    run_agent reviewer "$REVIEWER_RUNNER" "$REVIEWER_MODEL" "$RUN_DIR/logs/review-$tag.log" \
        "Act as the Reviewer ($AUTOMATION_DOC, Reviewer$STACK_AUTO_NOTE). $scope Review tag: $tag. Checks log: $check_log (passed).${ui_test_note}${qa_note} Write the review to $out.$last" \
        "$REVIEWER_TOOLS" "$CLAUDE_AUTO_SETTINGS" \
        || die "Reviewer failed ($REVIEWER_RUNNER error or usage limit). See $RUN_DIR/logs/review-$tag.log"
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
                  notify "Ready for sign-off" "Code review passed ($out). Smoke-test on $QA_TARGET (or run $qf), then run: scripts/run-plan.sh signoff (or qa)$(wording_note)"
              else
                  notify "Ready for sign-off" "Code review passed ($out). Smoke-test on $QA_TARGET, then run: scripts/run-plan.sh signoff$(wording_note)"
              fi ;;
        fix)  if [ "$round" -le "$MAX_REVIEW_ROUNDS" ]; then log "Review asked for fixes"; execute
              else notify "Review failed" "Findings remain after $MAX_REVIEW_ROUNDS fix round(s). Read $out, resolve, then run: scripts/run-plan.sh execute"; fi ;;
        *)    if [ "$(questions_sum)" != "$q" ]; then
                  triage_questions "review-$tag" "$before_q" ""
                  case "$TRIAGE_STATUS" in
                      resolved|answered)
                          notify "Review questions resolved" "Specs updated ($out). Run: scripts/run-plan.sh review --redo (or execute)" ;;
                      *)
                          notify "Review needs decision" "Read $out. Run: scripts/run-plan.sh answer, then scripts/run-plan.sh execute (or review --redo)" ;;
                  esac
              else
                  notify "Review needs decision" "Read $out and $QUESTIONS, resolve, then run: scripts/run-plan.sh execute (or review --redo)"
              fi ;;
    esac
}

latest_review_file() {
    if [ -n "${BASE_FILE:-}" ] && [ -f "$BASE_FILE.review-file" ]; then
        rf=$(cat "$BASE_FILE.review-file")
        [ -f "$rf" ] && { printf '%s\n' "$rf"; return; }
    fi
    ls -t planning/reviews/*.md 2>/dev/null | head -1 || true
}

# Interactive Step 5: Human sign-off & feedback gate (Options A + C).
# Prints the Reviewer's Sign-off Brief and prompts: [a] approve & finish, [f] request changes, [q] quit.
signoff() {
    # If the developer edited planning/FEEDBACK.md before running signoff, keep it intact until [f].
    branch=$(git rev-parse --abbrev-ref HEAD)
    case "$branch" in
        auto/*) ;;
        *) die "Not on an auto/* branch (currently on $branch)." ;;
    esac
    BASE_FILE="$RUN_DIR/base-$(echo "$branch" | tr '/' '-')"
    rev_file=$(latest_review_file)

    if ! has_tty; then
        die "scripts/run-plan.sh signoff requires an interactive terminal (/dev/tty)."
    fi

    printf '\n============================================================\n' > /dev/tty
    printf '  HUMAN SIGN-OFF (%s)\n' "$branch" > /dev/tty
    printf '============================================================\n' > /dev/tty
    if [ -n "$rev_file" ] && [ -f "$rev_file" ]; then
        rev_verdict=$(sed -n '1s/^VERDICT:[[:space:]]*//p' "$rev_file" 2>/dev/null | tr -d '[:space:]')
        printf 'Latest review: %s (VERDICT: %s)\n\n' "$rev_file" "${rev_verdict:-unknown}" > /dev/tty
        brief=$(arbiter_py extract-section "$rev_file" "Sign-off Brief" 2>/dev/null || true)
        if [ -n "$brief" ]; then
            printf '%s\n\n' "$brief" > /dev/tty
        else
            printf '(No "## Sign-off Brief" section in %s — inspect the review file directly.)\n\n' "$rev_file" > /dev/tty
        fi
    else
        printf 'Warning: no automated review file found yet. Consider running: scripts/run-plan.sh review\n\n' > /dev/tty
    fi

    wc=$(wording_questions_count)
    [ "$wc" -gt 0 ] && printf 'Open wording-only spec notes: %s (in %s)\n' "$wc" "$QUESTIONS" > /dev/tty
    if [ -f "$FEEDBACK_FILE" ] && [ -n "$(git status --porcelain -- "$FEEDBACK_FILE")" ]; then
        printf 'Detected uncommitted notes in %s (press [f] to submit them).\n' "$FEEDBACK_FILE" > /dev/tty
    fi
    printf '\n' > /dev/tty

    while :; do
        printf '  [a] approve & finish (ready to merge)   [f] request changes (feedback)   [q] quit\n> ' > /dev/tty
        read -r so_ans < /dev/tty || so_ans=q
        case "$so_ans" in
            a|A)
                if [ -n "$(git status --porcelain)" ]; then
                    printf 'Working tree has uncommitted changes. Commit or stash them before approving.\n' > /dev/tty
                    continue
                fi
                wc=$(wording_questions_count)
                if [ "$wc" -gt 0 ]; then
                    printf 'Apply %s wording-only spec note(s) now before finishing? [y/N]: ' "$wc" > /dev/tty
                    read -r sw_ans < /dev/tty || sw_ans=n
                    case "$sw_ans" in
                        y|Y) answer ;;
                    esac
                fi
                log "Sign-off approved on $branch"
                notify "Ready to merge" "Sign-off approved on $branch. Next: git checkout main && git merge $branch && scripts/clean-run.sh"
                return 0
                ;;
            f|F)
                fround=$(( $(qa_round) + 1 ))
                if [ -f "$FEEDBACK_FILE" ] && [ -n "$(git status --porcelain -- "$FEEDBACK_FILE")" ]; then
                    printf 'Using uncommitted feedback from %s.\n' "$FEEDBACK_FILE" > /dev/tty
                else
                    printf '\nEnter feedback items (one bullet per line; empty line to finish, or "c" to cancel):\n' > /dev/tty
                    fb_lines=""
                    while :; do
                        printf '  - ' > /dev/tty
                        IFS= read -r fb_line < /dev/tty || break
                        [ -z "$fb_line" ] && break
                        if [ -z "$fb_lines" ] && { [ "$fb_line" = "c" ] || [ "$fb_line" = "C" ]; }; then
                            fb_lines=""
                            break
                        fi
                        fb_lines="${fb_lines}- ${fb_line}
"
                    done
                    if [ -z "$fb_lines" ]; then
                        printf 'No feedback entered.\n' > /dev/tty
                        continue
                    fi
                    if [ ! -f "$FEEDBACK_FILE" ]; then
                        printf '# Sign-off Feedback\n' > "$FEEDBACK_FILE"
                    fi
                    printf '\n## Feedback, round %s (%s)\n\n%s' "$fround" "$(date '+%Y-%m-%d')" "$fb_lines" >> "$FEEDBACK_FILE"
                fi
                if [ -n "$(git status --porcelain -- "$FEEDBACK_FILE")" ]; then
                    git add -- "$FEEDBACK_FILE" && git commit -q -m "Record sign-off feedback round $fround" -- "$FEEDBACK_FILE"
                fi
                ensure_branch
                q=$(questions_sum)
                before_q="$ARBITER_DIR/signoff-$fround-before.txt"
                arbiter_py snapshot-questions "$QUESTIONS" > "$before_q"
                log "Sign-off feedback round $fround ($PLANNER_RUNNER/$PLANNER_MODEL)"
                run_agent planner "$PLANNER_RUNNER" "$PLANNER_MODEL" "$RUN_DIR/logs/signoff-$fround.log" \
                    "Act as the Planner (AGENTS.md, $AUTOMATION_DOC section Planner, Sign-off feedback$STACK_AUTO_NOTE). Feedback file: $FEEDBACK_FILE. Process feedback round $fround." \
                    "$PLANNER_TOOLS" "$CLAUDE_AUTO_SETTINGS" \
                    || die "Planner failed on sign-off feedback ($PLANNER_RUNNER error or usage limit). See $RUN_DIR/logs/signoff-$fround.log"
                verify_changed_paths planner_reviewer || die "Planner modified files outside planning/. Inspect git status."
                git add -A && git commit -q -m "Add fix tasks after sign-off feedback round $fround"
                echo "$fround" > "$RUN_DIR/qa-round"
                echo 0 > "$RUN_DIR/review-round"   # the review after these fixes is a fix round (see review)
                if [ "$(questions_sum)" != "$q" ]; then
                    triage_questions "signoff-$fround" "$before_q" ""
                    case "$TRIAGE_STATUS" in
                        resolved|answered)
                            if [ "$SIGNOFF_AUTO_RESUMED" -lt 1 ]; then
                                SIGNOFF_AUTO_RESUMED=$((SIGNOFF_AUTO_RESUMED + 1))
                                log "Sign-off round $fround questions resolved; resuming feedback planning"
                                signoff_resume
                                return
                            fi
                            notify "Feedback questions resolved" "Sign-off round $fround: specs updated. Run: scripts/run-plan.sh signoff --resume" ;;
                        *)
                            notify "Feedback has questions" "Sign-off round $fround: run scripts/run-plan.sh answer, then scripts/run-plan.sh signoff --resume" ;;
                    esac
                else
                    notify "Fix tasks ready" "Sign-off round $fround: review planning/PLAN.md (Feedback Coverage) and $PENDING/ for approval, then run: scripts/run-plan.sh execute"
                fi
                return 0
                ;;
            q|Q)
                log "Sign-off deferred by developer"
                return 0
                ;;
        esac
    done
}

# After resolving blocking questions raised by a sign-off feedback round.
signoff_resume() {
    [ -f "$FEEDBACK_FILE" ] || die "Missing $FEEDBACK_FILE. Run: scripts/run-plan.sh signoff"
    fround=$(qa_round)
    [ "$fround" -gt 0 ] || die "No feedback round to resume. Run: scripts/run-plan.sh signoff"
    ensure_branch
    q=$(questions_sum)
    before_q="$ARBITER_DIR/signoff-$fround-resume-before.txt"
    arbiter_py snapshot-questions "$QUESTIONS" > "$before_q"
    log "Sign-off feedback round $fround resumed ($PLANNER_RUNNER/$PLANNER_MODEL)"
    run_agent planner "$PLANNER_RUNNER" "$PLANNER_MODEL" "$RUN_DIR/logs/signoff-$fround-resume.log" \
        "Act as the Planner (AGENTS.md, $AUTOMATION_DOC section Planner, Sign-off feedback, Resume$STACK_AUTO_NOTE). Feedback file: $FEEDBACK_FILE. Resume feedback round $fround." \
        "$PLANNER_TOOLS" "$CLAUDE_AUTO_SETTINGS" \
        || die "Planner failed on sign-off resume ($PLANNER_RUNNER error or usage limit). See $RUN_DIR/logs/signoff-$fround-resume.log"
    verify_changed_paths planner_reviewer || die "Planner modified files outside planning/. Inspect git status."
    git add -A && git commit -q -m "Add fix tasks after answers to sign-off round $fround"
    if [ "$(questions_sum)" != "$q" ]; then
        triage_questions "signoff-$fround-resume" "$before_q" ""
        case "$TRIAGE_STATUS" in
            resolved|answered)
                notify "Feedback questions resolved" "Sign-off round $fround: specs updated. Run: scripts/run-plan.sh signoff --resume" ;;
            *)
                notify "Feedback has questions" "Sign-off round $fround: run scripts/run-plan.sh answer, then scripts/run-plan.sh signoff --resume" ;;
        esac
    else
        notify "Fix tasks ready" "Sign-off round $fround: review planning/PLAN.md (Feedback Coverage) and $PENDING/ for approval, then run: scripts/run-plan.sh execute"
    fi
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
    results=$(qa_results "$file") || die "Failed to parse Results tables in $file."
    [ -n "$results" ] || die "No Results table found in $file."
    open=$(printf '%s\n' "$results" | awk -F'\t' '$2 == "" { printf "%s ", $1 }')
    bad=$(printf '%s\n' "$results" | awk -F'\t' '$2 != "" && $2 !~ /^(pass|fail|accepted|n\/a)$/ { printf "%s ", $1 }')
    [ -z "$open" ] || die "QA incomplete: use case(s) $open have no result in the active Results table(s) of $file."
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
    before_q="$ARBITER_DIR/qa-$qround-before.txt"
    arbiter_py snapshot-questions "$QUESTIONS" > "$before_q"
    log "QA round $qround ($PLANNER_RUNNER/$PLANNER_MODEL): failed use cases ${fails:-none}; comments on ${comments:-none}"
    run_agent planner "$PLANNER_RUNNER" "$PLANNER_MODEL" "$RUN_DIR/logs/qa-$qround.log" \
        "Act as the Planner (AGENTS.md, $AUTOMATION_DOC section Planner, QA failures$STACK_AUTO_NOTE). QA file: $file. Failed use cases: ${fails:-none}. Use cases with comments: ${comments:-none}. Add the next Results table as '## Results, round $((qround + 1))'." \
        "$PLANNER_TOOLS" "$CLAUDE_AUTO_SETTINGS" \
        || die "Planner failed on the QA failures ($PLANNER_RUNNER error or usage limit). See $RUN_DIR/logs/qa-$qround.log"
    verify_changed_paths planner_reviewer || die "Planner modified files outside planning/. Inspect git status."
    git add -A && git commit -q -m "Add fix tasks after QA round $qround"
    echo "$qround" > "$RUN_DIR/qa-round"
    echo 0 > "$RUN_DIR/review-round"   # the review after these fixes is a fix round (see review)
    if [ "$(questions_sum)" != "$q" ]; then
        triage_questions "qa-$qround" "$before_q" ""
        case "$TRIAGE_STATUS" in
            resolved|answered)
                if [ "$QA_AUTO_RESUMED" -lt 1 ]; then
                    QA_AUTO_RESUMED=$((QA_AUTO_RESUMED + 1))
                    log "QA round $qround questions resolved; resuming QA planning"
                    qa_resume
                    return
                fi
                notify "QA questions resolved" "QA round $qround: specs updated. Run: scripts/run-plan.sh qa --resume" ;;
            *)
                notify "QA fix tasks have questions" "QA round $qround: run scripts/run-plan.sh answer, then scripts/run-plan.sh qa --resume" ;;
        esac
    else
        notify "Fix tasks ready" "QA round $qround: review $PENDING/ and the new Results table in $file for approval, then run: scripts/run-plan.sh execute"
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
    before_q="$ARBITER_DIR/qa-$qround-resume-before.txt"
    arbiter_py snapshot-questions "$QUESTIONS" > "$before_q"
    log "QA round $qround resumed ($PLANNER_RUNNER/$PLANNER_MODEL) after the design answers"
    run_agent planner "$PLANNER_RUNNER" "$PLANNER_MODEL" "$RUN_DIR/logs/qa-$qround-resume.log" \
        "Act as the Planner (AGENTS.md, $AUTOMATION_DOC section Planner, QA failures, Resume$STACK_AUTO_NOTE). QA file: $file. Resume QA round $qround." \
        "$PLANNER_TOOLS" "$CLAUDE_AUTO_SETTINGS" \
        || die "Planner failed on the QA resume ($PLANNER_RUNNER error or usage limit). See $RUN_DIR/logs/qa-$qround-resume.log"
    verify_changed_paths planner_reviewer || die "Planner modified files outside planning/. Inspect git status."
    git add -A && git commit -q -m "Add fix tasks after the answers to QA round $qround"
    if [ "$(questions_sum)" != "$q" ]; then
        triage_questions "qa-$qround-resume" "$before_q" ""
        case "$TRIAGE_STATUS" in
            resolved|answered)
                notify "QA questions resolved" "QA round $qround: specs updated. Run: scripts/run-plan.sh qa --resume" ;;
            *)
                notify "QA fix tasks have questions" "QA round $qround: run scripts/run-plan.sh answer, then scripts/run-plan.sh qa --resume" ;;
        esac
    else
        notify "Fix tasks ready" "QA round $qround: review $PENDING/ and the last Results table in $file for approval, then run: scripts/run-plan.sh execute"
    fi
}

# Resolves all open blocking questions (via Spec Arbiter) and accumulated wording notes.
answer() {
    [ -z "$(changed_paths)" ] || die "Working tree not clean. Commit or stash first."
    [ -f "$QUESTIONS" ] || die "Missing $QUESTIONS."

    blocking_count=$(arbiter_py list-questions "$QUESTIONS" --blocking | wc -l | tr -d ' ')
    wording_count=$(wording_questions_count)

    if [ "$blocking_count" = 0 ] && [ "$wording_count" = 0 ]; then
        echo "No open questions in $QUESTIONS."
        return 0
    fi

    if [ "$blocking_count" -gt 0 ]; then
        log "Answering $blocking_count blocking question(s) in $QUESTIONS"
        triage_questions "answer-$(date '+%H%M%S')" "" ""
        if [ "$TRIAGE_STATUS" = "quit" ]; then
            die "Stopped answering questions. Re-run: scripts/run-plan.sh answer"
        fi
    fi

    wording_count=$(wording_questions_count)
    if [ "$wording_count" -gt 0 ]; then
        if ! has_tty; then
            log "$wording_count wording-only spec note(s) remain in $QUESTIONS (run interactively to apply)."
        else
            printf '\n=== Wording-only spec notes (%s) ===\n\n' "$wording_count" > /dev/tty
            arbiter_py print-wording "$QUESTIONS" > /dev/tty
            while :; do
                printf '  [a] apply all wording edits to docs/spec/   [c] copy for Design Chat   [d] discuss inline (%s)   [s] leave for later\n> ' "$ARBITER_RUNNER" > /dev/tty
                read -r w_ans < /dev/tty || w_ans=s
                case "$w_ans" in
                    a|A)
                        if [ "$ARBITER_RUNNER" = "claude" ] && [ ! -f "$CLAUDE_SPEC_SETTINGS" ]; then
                            printf 'Missing %s — run: python3 %s/bin/sync.py\n' "$CLAUDE_SPEC_SETTINGS" "$HARNESS_REL_DIR" > /dev/tty
                            continue
                        fi
                        w_tag="wording-$(date '+%H%M%S')"
                        w_log="$RUN_DIR/logs/spec-apply-$w_tag.log"
                        w_snap="$ARBITER_DIR/$w_tag.snap.json"
                        arbiter_py snapshot-tree "$w_snap"
                        if run_agent spec_applier "$ARBITER_RUNNER" "$ARBITER_MODEL" "$w_log" \
                            "Act as the Spec Applier ($AUTOMATION_DOC, Spec Applier). The developer approved applying every 'Severity: wording' entry in $QUESTIONS. Apply each entry's Proposed wording to the target file it names (following ${HARNESS_REL_DIR}/core/docs/DOC-FORMAT.md for docs/spec/), and remove the applied wording entries from $QUESTIONS. Leave any blocking questions untouched. Do not make any unrelated edits." \
                            "Read,Grep,Glob,Write,Edit" "$CLAUDE_SPEC_SETTINGS"; then
                            if commit_approved_changes "$w_snap" "Apply wording notes"; then
                                log "Applied wording-only notes"
                            else
                                printf 'Warning: Spec Applier made no changes (see %s).\n' "$w_log" > /dev/tty
                            fi
                            break
                        else
                            printf 'Spec Applier failed (see %s). Choose another option.\n' "$w_log" > /dev/tty
                        fi
                        ;;
                    c|C)
                        w_brief="$ARBITER_DIR/wording-chat-brief.md"
                        arbiter_py build-chat-brief "$QUESTIONS" "" "$(current_base_commit)" --wording > "$w_brief"
                        if copy_to_clipboard < "$w_brief"; then
                            printf '\nCopied wording notes brief to clipboard (also saved to %s).\n' "$w_brief" > /dev/tty
                        else
                            printf '\n--- Copy this into your Design Chat ---\n' > /dev/tty
                            cat "$w_brief" > /dev/tty
                            printf '---------------------------------------\n' > /dev/tty
                        fi
                        printf 'Apply them in your Design Chat, then press Enter: ' > /dev/tty
                        read -r _ < /dev/tty || true
                        commit_spec_changes "Apply spec wording notes (design chat)"
                        break
                        ;;
                    d|D)
                        w_snap="$ARBITER_DIR/wording-discuss.snap.json"
                        arbiter_py snapshot-tree "$w_snap"
                        run_interactive_agent discuss "$ARBITER_RUNNER" "$ARBITER_MODEL" \
                            "Let's review and apply the 'Severity: wording' notes in $QUESTIONS to the target file(s) they name (following ${HARNESS_REL_DIR}/core/docs/DOC-FORMAT.md for docs/spec/), then remove the applied entries from $QUESTIONS." \
                            "$CLAUDE_SPEC_SETTINGS" || true
                        commit_approved_changes "$w_snap" "Apply wording notes (inline design)" || true
                        break
                        ;;
                    s|S)
                        log "Left wording-only spec notes for later"
                        break
                        ;;
                esac
            done
        fi
    fi

    rem_b=$(arbiter_py list-questions "$QUESTIONS" --blocking | wc -l | tr -d ' ')
    rem_w=$(wording_questions_count)
    left=$(ls "$PENDING"/*.md 2>/dev/null | wc -l | tr -d ' ')
    echo ""
    echo "Remaining in $QUESTIONS: $rem_b blocking, $rem_w wording."
    if [ "$rem_b" = 0 ] && [ "$left" -gt 0 ]; then
        echo "Next: scripts/run-plan.sh execute"
    fi
}

case "${1:-}" in
    plan)            shift; plan "$*" ;;
    execute)         execute ;;
    review)          shift; review "${1:-}" ;;
    signoff|approve) if [ "${2:-}" = "--resume" ]; then signoff_resume; else signoff; fi ;;
    qa)              if [ "${2:-}" = "--resume" ]; then qa_resume; else qa; fi ;;
    answer)          answer ;;
    *)               sed -n '2,15p' "$0"; exit 1 ;;
esac
