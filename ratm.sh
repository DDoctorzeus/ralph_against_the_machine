#!/usr/bin/env bash
set -Eeuo pipefail

# Dual-provider Ralph-style implementation orchestrator.
#
# Flow:
#   1. Preflight git/jq/codex/claude and authentication.
#   2. Ask the orchestrator (Codex by default, see RALPH_ORCHESTRATOR) to turn
#      the user prompt into dependency-aware implementation tasks.
#   3. Print the task plan.
#   4. Run ready tasks in parallel git worktrees, alternating Codex and Claude.
#   5. Each worker gets fresh-context Ralph passes until it writes STATUS: DONE.
#      That claim is independently checked by the orchestrator before it is
#      believed (see RALPH_VERIFY_DONE below). A task that fails is handed to
#      the orchestrator to repair; if even that needs a human decision, the
#      run pauses on that task (see RALPH_TASK_REPAIR_ATTEMPTS below) without
#      blocking independent ones.
#   6. Cherry-pick completed task commits into a temporary integration branch.
#   7. Ask the orchestrator to validate the complete implementation. A FAIL verdict is
#      turned into rework tasks that go back through steps 4-7 (see
#      RALPH_VALIDATION_REWORK_CYCLES below).
#   8. Ask whether to cross-reference each task with the opposite provider.
#
# Required: bash 4+, git, jq, codex, claude
#
# Useful environment variables:
#   RALPH_MAX_WORKERS=2       Parallel workers per dependency wave.
#   RALPH_MAX_PASSES=2        Fresh-context passes per task.
#   RALPH_KEEP_WORKTREES=0    Keep temporary worktrees when set to 1.
#   RALPH_ALLOW_DIRTY=0       Allow starting from a dirty repository when set to 1.
#   RALPH_AUTO_YES=0          Skip the "start workers?" prompt when set to 1.
#   RALPH_RUN_ROOT            Parent directory for logs/task state/worktrees.
#                             Defaults to <repo>/.ralph, which is added to
#                             .gitignore automatically.
#   RALPH_AGENT_FAILOVER=1    Fail a task over to the other provider when its
#                             assigned agent reports a usage/credit/rate limit.
#                             Also covers every orchestrator pass, which
#                             fails over to the other provider on the same
#                             condition (see RALPH_ORCHESTRATOR). Set to 0
#                             to disable and fail immediately instead.
#   RALPH_SANDBOX_NETWORK=1   Allow network/local-socket access inside Codex's
#                             workspace-write sandbox (needed for `dotnet test`
#                             and similar tooling that binds a local socket).
#                             Set to 0 to keep Codex's default network-denied
#                             sandbox.
#   RALPH_STALL_LIMIT=2       Stop a task early if this many consecutive
#                             passes produce an identical code diff (the
#                             agent repeating itself rather than progressing),
#                             instead of burning the rest of RALPH_MAX_PASSES.
#   RALPH_RESUME              Path to a previous run directory to continue.
#                             Skips planning/confirmation, skips tasks already
#                             integrated, and retries anything else (pending,
#                             mid-flight, failed or paused for input at the
#                             time of interruption). A retried task starts
#                             at pass 1 with a fresh pass budget, but on top
#                             of the work its previous attempt left behind:
#                             unfinished worktrees are snapshotted when a
#                             run exits and restored on resume (falling back
#                             to a clean start if the snapshot no longer
#                             applies to the integration branch).
#   RALPH_WORKER_CODEX_MODEL          Model for Codex Ralph-loop worker passes.
#   RALPH_WORKER_CODEX_REASONING_EFFORT=low
#                                     Reasoning effort for Codex worker passes.
#   RALPH_WORKER_CLAUDE_MODEL=claude-haiku-4-5-20251001
#                                     Model for Claude Ralph-loop worker passes.
#   RALPH_WORKER_CLAUDE_EFFORT=low    Effort level for Claude worker passes.
#                             Workers default to a cheap/fast tier since they
#                             run a repetitive fresh-context implementation
#                             loop rather than anything needing deep judgement.
#   RALPH_ORCHESTRATOR=codex  Which provider is the orchestrator: codex or
#                             claude (also --orchestrator <provider>). It
#                             runs planning, DONE verification, task repair,
#                             human-answer finalize, integration conflict
#                             resolution and final validation. The other
#                             provider is its fallback when it hits a
#                             usage/credit limit (see RALPH_AGENT_FAILOVER).
#                             Workers still alternate between both providers
#                             regardless. Read on every invocation, so a
#                             resume may use a different orchestrator than
#                             the run started with.
#   RALPH_ORCHESTRATOR_CODEX_MODEL, RALPH_ORCHESTRATOR_CODEX_REASONING_EFFORT,
#   RALPH_ORCHESTRATOR_CLAUDE_MODEL, RALPH_ORCHESTRATOR_CLAUDE_EFFORT
#                             Same, but for the orchestrator's passes and
#                             cross-reference review. These default to the
#                             strongest tier: Claude model "fable" (the
#                             CLI's alias for its latest top model) at
#                             effort high, and Codex's configured model at
#                             reasoning effort high (Codex has no "latest
#                             best" alias to name). Set any of them to an
#                             empty string to use whatever that CLI is
#                             configured with instead.
#   RALPH_ORCHESTRATOR_CLAUDE_TOOLS
#                             Extra tools the Claude orchestrator may use,
#                             space or comma separated -- typically connector
#                             (MCP) tools so the planner can read the ticket
#                             or document a prompt refers to, e.g.
#                             "mcp__claude_ai_Atlassian_MCP__getJiraIssue".
#                             A bare server name ("mcp__claude_ai_Atlassian_MCP")
#                             allows every tool on that server, including
#                             ones that write, so prefer naming the read
#                             tools. The connector must already be signed in
#                             for Claude Code (/mcp). Applies to every Claude
#                             orchestrator pass; workers never get these, so
#                             the planner copies what they need into the
#                             tasks. Has no effect on Codex passes.
#   RALPH_TASK_REPAIR_ATTEMPTS=1
#                             When a task fails (exhausts its passes, stalls,
#                             or hits a hard CLI error), hand it to the
#                             stronger orchestrator-tier agent in the same
#                             worktree -- with the failure diagnosis and
#                             whatever progress already exists -- for this
#                             many attempts before giving up on it. Its job
#                             is narrower than the worker's: resolve the
#                             actual blocker, then hand back to a fresh
#                             cheap-tier worker pass (with a new
#                             RALPH_MAX_PASSES budget) to finish the routine
#                             remaining work -- not grind out the whole task
#                             itself. Set to 0 to disable and fail the task
#                             immediately instead.
#   RALPH_TASK_REPAIR_CYCLES=2
#                             If a hand-back worker pass still can't finish
#                             after being unblocked, the task goes back to
#                             the orchestrator for another repair round
#                             rather than being treated as terminal -- with
#                             the added context that it already unblocked
#                             this once and that didn't fully resolve it,
#                             which nudges it toward recognising a
#                             NEEDS_HUMAN_INPUT situation instead of just
#                             declaring UNBLOCKED again. Bounded by this many
#                             total repair+hand-back cycles before the task
#                             is reported and the run stops rather than
#                             retrying indefinitely.
#
#                             Repair can also decide a task needs an actual
#                             human decision (an unreachable/ambiguous/
#                             conflicting acceptance criterion, a scope or
#                             product tradeoff) rather than more engineering.
#                             When it does, the run pauses on that task --
#                             its question (and any orchestrator-proposed
#                             follow-up tasks) is written to
#                             <run_dir>/<id>.question.md -- while independent
#                             tasks keep going. Answer by writing
#                             <run_dir>/<id>.human-answer.md, then
#                             RALPH_RESUME=<run_dir> to continue: your answer
#                             is turned into either a finalized set of new
#                             tasks (shown for confirmation, same gate and
#                             RALPH_AUTO_YES behaviour as the initial plan,
#                             then wired as dependencies of the original
#                             task) or direct guidance folded into that
#                             task's next attempt.
#   RALPH_COMMIT_MESSAGES=1   Before committing a finished task, the
#                             orchestrator reads the task's diff and writes
#                             the commit message: "<TICKET>: <Title>", a
#                             blank line, then a detailed description. The
#                             ticket prefix is left off when there is none.
#                             0 skips that pass and uses the task title with
#                             its acceptance criteria as the description.
#   RALPH_TICKET              Ticket key for commit subjects (e.g. NSU-66).
#                             Defaults to the key the planner found in the
#                             request; set it to override, or for runs
#                             planned before the planner recorded one.
#   RALPH_VERIFY_DONE=1       Before a worker's STATUS: DONE is believed, the
#                             orchestrator-tier agent independently checks
#                             every acceptance criterion in that worktree
#                             (running the relevant tests/builds itself).
#                             Cheap-tier workers do claim DONE on work that
#                             is nowhere near it; a rejected claim is written
#                             back into .ralph-progress.md as STATUS: CONTINUE
#                             with the specific unmet criteria, so the next
#                             pass -- or orchestrator repair, once passes run
#                             out -- works from the real gap. Costs one
#                             orchestrator pass per DONE claim. Set to 0 to
#                             trust workers' DONE claims as-is.
#   RALPH_VALIDATION_REWORK_CYCLES=1
#                             When the final validation verdict is FAIL, turn
#                             the validator's issues into rework tasks (one
#                             per blamed task, ids V01, V02, ...), confirm
#                             them with you (same gate and RALPH_AUTO_YES
#                             behaviour as the initial plan), run them through
#                             the normal worker/verify/repair/human-input
#                             loop, then validate again -- up to this many
#                             times per invocation. Set to 0 to just report
#                             the FAIL verdict instead.
#
# Usage:
#   ./ratm.sh "Implement ..."
#   ./ratm.sh -f prompt.md
#   cat prompt.md | ./ratm.sh
#   ./ratm.sh --resume .ralph/ralph-myrepo-20260101-120000-1234
#   ./ratm.sh --orchestrator claude -f prompt.md

MAX_WORKERS="${RALPH_MAX_WORKERS:-2}"
MAX_PASSES="${RALPH_MAX_PASSES:-2}"
KEEP_WORKTREES="${RALPH_KEEP_WORKTREES:-0}"
ALLOW_DIRTY="${RALPH_ALLOW_DIRTY:-0}"
AUTO_YES="${RALPH_AUTO_YES:-0}"
# Left empty (rather than defaulted here) because the default lives inside
# the target repo and REPO_ROOT isn't known until after preflight, below.
RUN_ROOT="${RALPH_RUN_ROOT:-}"
AGENT_FAILOVER="${RALPH_AGENT_FAILOVER:-1}"
SANDBOX_NETWORK="${RALPH_SANDBOX_NETWORK:-1}"
STALL_LIMIT="${RALPH_STALL_LIMIT:-2}"
RESUME_RUN_DIR="${RALPH_RESUME:-}"
TASK_REPAIR_ATTEMPTS="${RALPH_TASK_REPAIR_ATTEMPTS:-1}"
TASK_REPAIR_CYCLES="${RALPH_TASK_REPAIR_CYCLES:-2}"
VERIFY_DONE="${RALPH_VERIFY_DONE:-1}"
COMMIT_MESSAGES="${RALPH_COMMIT_MESSAGES:-1}"
TICKET_OVERRIDE="${RALPH_TICKET:-}"
VALIDATION_REWORK_CYCLES="${RALPH_VALIDATION_REWORK_CYCLES:-1}"

# Ralph-loop worker passes default to a cheap/fast tier (a repetitive,
# fresh-context implementation loop doesn't need deep judgement).
# Orchestration passes (planning/validation/repair/verification/conflict-
# resolution/cross-reference) default to the strongest tier at high effort.
# Both ends are independently overridable.
WORKER_CODEX_MODEL="${RALPH_WORKER_CODEX_MODEL:-}"
WORKER_CODEX_REASONING_EFFORT="${RALPH_WORKER_CODEX_REASONING_EFFORT:-low}"
WORKER_CLAUDE_MODEL="${RALPH_WORKER_CLAUDE_MODEL:-claude-haiku-4-5-20251001}"
WORKER_CLAUDE_EFFORT="${RALPH_WORKER_CLAUDE_EFFORT:-low}"
ORCHESTRATOR="${RALPH_ORCHESTRATOR:-codex}"
# "-" rather than ":-" so that an explicitly empty value is respected: it
# means "use whatever the CLI is configured with", not "use the default".
ORCH_CODEX_MODEL="${RALPH_ORCHESTRATOR_CODEX_MODEL-}"
ORCH_CODEX_REASONING_EFFORT="${RALPH_ORCHESTRATOR_CODEX_REASONING_EFFORT-high}"
ORCH_CLAUDE_MODEL="${RALPH_ORCHESTRATOR_CLAUDE_MODEL-fable}"
ORCH_CLAUDE_EFFORT="${RALPH_ORCHESTRATOR_CLAUDE_EFFORT-high}"
# Split on spaces/commas into an array of extra allowed tool names.
ORCH_CLAUDE_TOOLS=()
read -r -a ORCH_CLAUDE_TOOLS <<< "$(printf '%s' "${RALPH_ORCHESTRATOR_CLAUDE_TOOLS:-}" | tr ',\n' '  ')" || true

PROMPT_FILE=""
USER_PROMPT=""

usage() {
    cat <<'USAGE'
Usage:
  ratm.sh "implementation prompt"
  ratm.sh -f prompt.md
  cat prompt.md | ratm.sh
  ratm.sh --resume <run_dir>
  ratm.sh --orchestrator codex|claude ...

Environment:
  RALPH_MAX_WORKERS=2
  RALPH_MAX_PASSES=2
  RALPH_KEEP_WORKTREES=0
  RALPH_ALLOW_DIRTY=0
  RALPH_AUTO_YES=0
  RALPH_RUN_ROOT=<repo>/.ralph
  RALPH_AGENT_FAILOVER=1
  RALPH_SANDBOX_NETWORK=1
  RALPH_STALL_LIMIT=2
  RALPH_RESUME=<run_dir>
  RALPH_WORKER_CODEX_MODEL=
  RALPH_WORKER_CODEX_REASONING_EFFORT=low
  RALPH_WORKER_CLAUDE_MODEL=claude-haiku-4-5-20251001
  RALPH_WORKER_CLAUDE_EFFORT=low
  RALPH_ORCHESTRATOR=codex
  RALPH_ORCHESTRATOR_CODEX_MODEL=
  RALPH_ORCHESTRATOR_CODEX_REASONING_EFFORT=high
  RALPH_ORCHESTRATOR_CLAUDE_MODEL=fable
  RALPH_ORCHESTRATOR_CLAUDE_EFFORT=high
  RALPH_ORCHESTRATOR_CLAUDE_TOOLS=
  RALPH_TASK_REPAIR_ATTEMPTS=1
  RALPH_TASK_REPAIR_CYCLES=2
  RALPH_VERIFY_DONE=1
  RALPH_COMMIT_MESSAGES=1
  RALPH_TICKET=<key from the request>
  RALPH_VALIDATION_REWORK_CYCLES=1
USAGE
}

# Colour-coded logging helpers used throughout the script.
log()  { printf '\033[1;34m[ralph]\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m[ ok ]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[warn]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[fail]\033[0m %s\n' "$*" >&2; exit 1; }
# Like die(), but for the "orchestrator needs a human decision" pause: this
# isn't a failure (nothing errored, other runnable work already finished),
# so it gets its own visually distinct tag instead of the alarming red
# [fail] one. Still a non-zero exit for scripting purposes.
pause_for_input() { printf '\033[1;36m[input]\033[0m %s\n' "$*" >&2; exit 1; }

require_cmd() {
    command -v "$1" >/dev/null 2>&1 || die "Required command not found: $1"
}

is_positive_int() {
    [[ "$1" =~ ^[1-9][0-9]*$ ]]
}

# If $path already exists, copies it to the next available "$path.bak-N"
# before it gets overwritten, and logs where the backup went. Used for the
# human-input escalation artifacts (question/proposed-tasks/answer), which
# can otherwise be silently overwritten across multiple escalation rounds
# for the same task, losing the earlier question or answer with no record.
backup_if_exists() {
    local path="$1"
    [[ -f "$path" ]] || return 0

    local dir base n=1
    dir="$(dirname "$path")"
    base="$(basename "$path")"
    while [[ -f "$dir/$base.bak-$n" ]]; do
        ((n+=1))
    done
    cp "$path" "$dir/$base.bak-$n"
    log "Backed up $path to $dir/$base.bak-$n"
}

# Portable stand-in for GNU `realpath -m` (canonicalize, allow missing
# components), which isn't available on macOS/BSD. Only the parent directory
# needs to already exist; the final path component itself may not.
abspath() {
    local path="$1" dir base
    if [[ -d "$path" ]]; then
        (cd "$path" && pwd)
        return
    fi
    dir="$(dirname "$path")"
    base="$(basename "$path")"
    mkdir -p "$dir"
    printf '%s/%s\n' "$(cd "$dir" && pwd)" "$base"
}

# When the run root lives inside the target repository (the default,
# <repo>/.ralph), make sure it's excluded from version control so run
# artefacts (logs, task/plan state, worktrees) never get accidentally
# committed. A no-op if the run root is outside the repo, or already ignored.
ensure_run_root_gitignored() {
    local run_root="$1"
    local repo_root="$2"

    case "$run_root" in
        "$repo_root"/*) ;;
        *) return 0 ;;
    esac

    local rel="${run_root#"$repo_root"/}"
    local pattern="/${rel}/"
    local gitignore="$repo_root/.gitignore"

    touch "$gitignore"
    grep -qxF "$pattern" "$gitignore" && return 0

    if [[ -s "$gitignore" ]] && [[ "$(tail -c1 "$gitignore")" != $'\n' ]]; then
        printf '\n' >> "$gitignore"
    fi
    printf '%s\n' "$pattern" >> "$gitignore"
    log "Added $pattern to .gitignore for Ralph run artefacts. This is an uncommitted change to $gitignore -- commit it when convenient."
}

# Parse CLI args: -f/--file <path>, -h/--help, a bare prompt string, or
# nothing (in which case the prompt is read from stdin below).
while (($#)); do
    case "$1" in
        -f|--file)
            (($# >= 2)) || die "$1 requires a file"
            PROMPT_FILE="$2"
            shift 2
            ;;
        -r|--resume)
            (($# >= 2)) || die "$1 requires a run directory"
            RESUME_RUN_DIR="$2"
            shift 2
            ;;
        -o|--orchestrator)
            (($# >= 2)) || die "$1 requires codex or claude"
            ORCHESTRATOR="$2"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        --)
            shift
            USER_PROMPT="$*"
            break
            ;;
        -*)
            die "Unknown option: $1"
            ;;
        *)
            USER_PROMPT="$*"
            break
            ;;
    esac
done

if [[ -n "$PROMPT_FILE" ]]; then
    [[ -r "$PROMPT_FILE" ]] || die "Cannot read prompt file: $PROMPT_FILE"
    USER_PROMPT="$(cat "$PROMPT_FILE")"
elif [[ -z "$USER_PROMPT" && -z "$RESUME_RUN_DIR" && ! -t 0 ]]; then
    USER_PROMPT="$(cat)"
fi

if [[ -z "$RESUME_RUN_DIR" ]]; then
    [[ -n "${USER_PROMPT//[[:space:]]/}" ]] || {
        usage
        die "No implementation prompt supplied"
    }
fi

is_positive_int "$MAX_WORKERS" || die "RALPH_MAX_WORKERS must be a positive integer"
is_positive_int "$MAX_PASSES" || die "RALPH_MAX_PASSES must be a positive integer"
[[ "$AGENT_FAILOVER" == "0" || "$AGENT_FAILOVER" == "1" ]] || die "RALPH_AGENT_FAILOVER must be 0 or 1"
[[ "$SANDBOX_NETWORK" == "0" || "$SANDBOX_NETWORK" == "1" ]] || die "RALPH_SANDBOX_NETWORK must be 0 or 1"
is_positive_int "$STALL_LIMIT" || die "RALPH_STALL_LIMIT must be a positive integer"
[[ "$TASK_REPAIR_ATTEMPTS" =~ ^[0-9]+$ ]] || die "RALPH_TASK_REPAIR_ATTEMPTS must be a non-negative integer"
is_positive_int "$TASK_REPAIR_CYCLES" || die "RALPH_TASK_REPAIR_CYCLES must be a positive integer"
[[ "$ORCHESTRATOR" == "codex" || "$ORCHESTRATOR" == "claude" ]] || die "RALPH_ORCHESTRATOR/--orchestrator must be codex or claude"
[[ "$VERIFY_DONE" == "0" || "$VERIFY_DONE" == "1" ]] || die "RALPH_VERIFY_DONE must be 0 or 1"
[[ "$COMMIT_MESSAGES" == "0" || "$COMMIT_MESSAGES" == "1" ]] || die "RALPH_COMMIT_MESSAGES must be 0 or 1"
[[ -z "$TICKET_OVERRIDE" || "$TICKET_OVERRIDE" =~ ^[A-Z][A-Z0-9]*-[0-9]+$ ]] || die "RALPH_TICKET must look like ABC-123"
[[ "$VALIDATION_REWORK_CYCLES" =~ ^[0-9]+$ ]] || die "RALPH_VALIDATION_REWORK_CYCLES must be a non-negative integer"
[[ "${BASH_VERSINFO[0]}" -ge 4 ]] || die "Bash 4+ is required"
if ((${#ORCH_CLAUDE_TOOLS[@]} > 0)) && [[ "$ORCHESTRATOR" != "claude" ]]; then
    warn "RALPH_ORCHESTRATOR_CLAUDE_TOOLS is set but the orchestrator is $ORCHESTRATOR: Codex passes cannot use those tools. Use RALPH_ORCHESTRATOR=claude if the planner needs them."
fi

for cmd in git jq codex claude; do
    require_cmd "$cmd"
done

# Everything below assumes the repo root as the working directory and derives
# a unique, filesystem-safe run directory from the repo name, timestamp and PID.
REPO_ROOT="$(git rev-parse --show-toplevel 2>/dev/null)" || die "Run this from inside a git repository"
cd "$REPO_ROOT"

# Cache --help output so both the feature checks below and codex_exec()'s
# flag detection (further down) can grep it without re-invoking the CLIs.
CODEX_HELP="$(codex --help 2>&1 || true)"
CODEX_EXEC_HELP="$(codex exec --help 2>&1 || true)"
CLAUDE_HELP="$(claude --help 2>&1 || true)"

[[ "$CODEX_EXEC_HELP" == *"--output-schema"* ]] || die "Codex CLI is too old: codex exec lacks --output-schema"
[[ "$CODEX_EXEC_HELP" == *"--output-last-message"* || "$CODEX_EXEC_HELP" == *"-o,"* ]] || die "Codex CLI is too old: codex exec lacks --output-last-message/-o"
[[ "$CODEX_EXEC_HELP" == *"--sandbox"* ]] || die "Codex CLI is too old: codex exec lacks --sandbox"
[[ "$CLAUDE_HELP" == *"--print"* || "$CLAUDE_HELP" == *"-p"* ]] || die "Claude Code CLI lacks non-interactive print mode"

if [[ -n "$RESUME_RUN_DIR" ]]; then
    # Resuming: reuse everything about the previous run (run dir, base
    # commit, integration branch, original prompt) rather than deriving a
    # fresh run directory/branch from the repo's current state.
    RUN_DIR="$(abspath "$RESUME_RUN_DIR")"
    [[ -d "$RUN_DIR" ]] || die "Resume target does not exist: $RUN_DIR"

    RUN_META="$RUN_DIR/run-meta.json"
    [[ -f "$RUN_META" ]] || die "Resume target has no run-meta.json: $RUN_DIR (only runs that reached worker execution can be resumed)"
    [[ -f "$RUN_DIR/tasks.json" ]] || die "Resume target is missing tasks.json: $RUN_DIR"

    META_REPO_ROOT="$(jq -r '.repo_root' "$RUN_META")"
    [[ "$META_REPO_ROOT" == "$REPO_ROOT" ]] || die "Resume target belongs to a different repository: $META_REPO_ROOT"

    BASE_COMMIT="$(jq -r '.base_commit' "$RUN_META")"
    RUN_ID="$(jq -r '.run_id' "$RUN_META")"
    USER_PROMPT="$(jq -r '.user_prompt' "$RUN_META")"
    INTEGRATION_BRANCH="$(jq -r '.integration_branch' "$RUN_META")"

    git rev-parse --verify -q "$INTEGRATION_BRANCH" >/dev/null 2>&1 \
        || die "Integration branch $INTEGRATION_BRANCH no longer exists; cannot resume"
else
    # Default run root lives inside the repo (so a run's logs/task state/
    # worktrees are easy to find) and is normalised to an absolute path so the
    # containment check in ensure_run_root_gitignored() works reliably.
    RUN_ROOT="$(abspath "${RUN_ROOT:-$REPO_ROOT/.ralph}")"

    BASE_COMMIT="$(git rev-parse HEAD)"
    REPO_NAME="$(basename "$REPO_ROOT" | tr -cs 'A-Za-z0-9._-' '-')"
    RUN_ID="$(date +%Y%m%d-%H%M%S)-$$"

    # Checked before touching anything on disk (including .gitignore, below) so
    # this check reflects the repo's pristine state rather than our own bootstrap.
    if [[ "$ALLOW_DIRTY" != "1" ]] && [[ -n "$(git status --porcelain)" ]]; then
        die "Repository is dirty. Commit/stash first or set RALPH_ALLOW_DIRTY=1 (workers always start from HEAD)."
    fi

    # Only touches .gitignore when the run root is the in-repo default; a custom
    # RALPH_RUN_ROOT outside the repo is left alone. Safe to call on every run:
    # it's a no-op once the ignore pattern is already present.
    ensure_run_root_gitignored "$RUN_ROOT" "$REPO_ROOT"

    RUN_DIR="$RUN_ROOT/ralph-${REPO_NAME}-${RUN_ID}"
    INTEGRATION_BRANCH="ralph/$RUN_ID"
fi

WORKTREE_DIR="$RUN_DIR/worktrees"
LOG_DIR="$RUN_DIR/logs"
TASK_DIR="$RUN_DIR/tasks"
REVIEW_DIR="$RUN_DIR/reviews"
mkdir -p "$WORKTREE_DIR" "$LOG_DIR" "$TASK_DIR" "$REVIEW_DIR"

PLAN_SCHEMA="$RUN_DIR/plan.schema.json"
PLAN_JSON="$RUN_DIR/tasks.json"
PLAN_PROMPT="$RUN_DIR/plan.prompt.md"
VALIDATION_SCHEMA="$RUN_DIR/validation.schema.json"
VALIDATION_JSON="$RUN_DIR/validation.json"
VALIDATION_PROMPT="$RUN_DIR/validation.prompt.md"
ASSIGNMENTS="$RUN_DIR/assignments.tsv"
[[ -f "$ASSIGNMENTS" ]] || : > "$ASSIGNMENTS"

RUN_META="${RUN_META:-$RUN_DIR/run-meta.json}"
INTEGRATION_WT="$WORKTREE_DIR/integration"

log "Preflight"
printf '  git:    %s\n' "$(git --version)"
printf '  jq:     %s\n' "$(jq --version)"
printf '  codex:  %s\n' "$(codex --version 2>&1 | head -n1)"
printf '  claude: %s\n' "$(claude --version 2>&1 | head -n1)"

CODEX_LOGIN="$(codex login status 2>&1 || true)"
if grep -qiE 'not logged|logged out|unauthenticated' <<<"$CODEX_LOGIN"; then
    die "Codex is not authenticated: $CODEX_LOGIN"
fi
ok "Codex auth: ${CODEX_LOGIN//$'\n'/ }"

if claude auth status --json >"$RUN_DIR/claude-auth.json" 2>/dev/null; then
    if jq -e 'if has("loggedIn") then .loggedIn == true elif has("logged_in") then .logged_in == true else true end' \
        "$RUN_DIR/claude-auth.json" >/dev/null 2>&1; then
        CLAUDE_SUB="$(jq -r '.subscriptionType // .subscription_type // "authenticated"' "$RUN_DIR/claude-auth.json" 2>/dev/null || echo authenticated)"
        ok "Claude auth: $CLAUDE_SUB"
    else
        die "Claude Code reports that it is not authenticated"
    fi
else
    warn "Could not query 'claude auth status --json'; authentication will be verified by the first Claude worker."
fi

# Run one non-interactive Codex pass reading its prompt from stdin.
# sandbox: read-only|workspace-write, cwd: directory codex operates in,
# prompt_file: piped in as the instruction, output_file: final message dest,
# schema_file: optional JSON schema forcing structured output.
codex_exec() {
    local sandbox="$1"
    local cwd="$2"
    local prompt_file="$3"
    local output_file="$4"
    local schema_file="${5:-}"
    local model="${6:-}"
    local reasoning_effort="${7:-}"
    local -a cmd=(codex)

    # Current Codex puts --ask-for-approval at the top level rather than after
    # 'exec'. Detect it so the wrapper also works across older/newer releases.
    if [[ "$CODEX_HELP" == *"--ask-for-approval"* ]]; then
        cmd+=(--ask-for-approval never)
    fi

    cmd+=(exec --sandbox "$sandbox")

    # Codex's workspace-write sandbox denies local sockets by default, which
    # breaks tooling that binds one even for same-machine use (e.g. VSTest's
    # test-host protocol under `dotnet test`). Opt-in via RALPH_SANDBOX_NETWORK
    # since it also grants outbound network access, not just loopback.
    if [[ "$sandbox" == "workspace-write" && "$SANDBOX_NETWORK" == "1" ]]; then
        cmd+=(-c sandbox_workspace_write.network_access=true)
    fi

    [[ -n "$model" ]] && cmd+=(-m "$model")
    # Not a dedicated CLI flag; model_reasoning_effort is a config override
    # like sandbox_workspace_write.network_access above. An unquoted word
    # like "low" isn't valid TOML, so it falls back to Codex's documented
    # literal-string behaviour rather than needing to be quoted here.
    [[ -n "$reasoning_effort" ]] && cmd+=(-c "model_reasoning_effort=$reasoning_effort")

    if [[ "$CODEX_EXEC_HELP" == *"--ephemeral"* ]]; then
        cmd+=(--ephemeral)
    fi

    if [[ "$CODEX_EXEC_HELP" == *"--cwd"* || "$CODEX_EXEC_HELP" == *"-C,"* ]]; then
        cmd+=(-C "$cwd")
    fi

    cmd+=(--output-last-message "$output_file")

    if [[ -n "$schema_file" ]]; then
        cmd+=(--output-schema "$schema_file")
    fi

    cmd+=(-)

    if [[ "$CODEX_EXEC_HELP" == *"--cwd"* || "$CODEX_EXEC_HELP" == *"-C,"* ]]; then
        "${cmd[@]}" < "$prompt_file"
    else
        (cd "$cwd" && "${cmd[@]}" < "$prompt_file")
    fi
}

# Run one non-interactive Claude Code pass in acceptEdits mode, restricted to
# a fixed tool set (no --dangerously-skip-permissions).
claude_worker_exec() {
    local cwd="$1"
    local prompt_file="$2"
    local log_file="$3"
    local model="${4:-}"
    local effort="${5:-}"
    local -a extra_flags=()

    [[ -n "$model" ]] && extra_flags+=(--model "$model")
    [[ -n "$effort" ]] && extra_flags+=(--effort "$effort")

    # Explicit tool allow-list keeps print mode non-interactive without using
    # --dangerously-skip-permissions.
    (
        cd "$cwd"
        claude -p "$(cat "$prompt_file")" \
            --output-format json \
            --permission-mode acceptEdits \
            --allowedTools Read Write Edit Glob Grep Bash \
            "${extra_flags[@]}"
    ) > "$log_file" 2>&1
}

# Loose heuristic for spotting a provider usage/credit/rate-limit error in a
# worker's captured output, used to trigger RALPH_AGENT_FAILOVER. Deliberately
# broad since Codex and Claude Code do not share a common error format.
is_credit_limit_error() {
    grep -qiE \
        'usage limit|spend(ing)? limit|rate.?limit|too many requests|quota exceeded|insufficient[ _]quota|insufficient credit|out of credits|credit limit|billing hard limit|exceeded your current quota|usage cap|upgrade your plan|\b429\b' \
        "$1" 2>/dev/null
}

# Claude's side of an orchestrator pass (see orch_exec()): used directly
# when Claude is the orchestrator, and as the fallback when a Codex
# orchestrator hits a usage/credit limit. Claude's CLI has no --output-schema equivalent, so the
# schema is appended to the prompt as an instruction instead and the
# response is trusted to be JSON; a stray markdown code fence (models add
# these despite being told not to) is stripped before validating it parses.
# Optional args: scratch_prefix names this call's intermediate files (must be
# unique per caller when calls can overlap, as parallel DONE verifications
# do), cwd is where Claude runs, and mode "work" swaps the read-only plan
# permission mode for the worker tool set so the pass can run tests/builds.
plan_with_claude() {
    local prompt_file="$1"
    local schema_file="$2"
    local output_file="$3"
    local log_file="$4"
    local scratch_prefix="${5:-$RUN_DIR/plan}"
    local cwd="${6:-$REPO_ROOT}"
    local mode="${7:-plan}"
    local claude_prompt="$scratch_prefix.claude-prompt.md"
    local claude_json="$scratch_prefix.claude-raw.json"
    local -a claude_orch_flags=()
    local -a claude_mode_flags=(--permission-mode plan)

    [[ "$mode" == "work" ]] && claude_mode_flags=(--permission-mode acceptEdits --allowedTools Read Write Edit Glob Grep Bash)
    # Extra orchestrator-only tools (RALPH_ORCHESTRATOR_CLAUDE_TOOLS), e.g. a
    # ticket connector. In plan mode there is no allow-list yet, so start one.
    if ((${#ORCH_CLAUDE_TOOLS[@]} > 0)); then
        [[ "$mode" == "work" ]] || claude_mode_flags+=(--allowedTools)
        claude_mode_flags+=("${ORCH_CLAUDE_TOOLS[@]}")
    fi

    [[ -n "$ORCH_CLAUDE_MODEL" ]] && claude_orch_flags+=(--model "$ORCH_CLAUDE_MODEL")
    [[ -n "$ORCH_CLAUDE_EFFORT" ]] && claude_orch_flags+=(--effort "$ORCH_CLAUDE_EFFORT")

    {
        cat "$prompt_file"
        if [[ -n "$schema_file" ]]; then
            printf '\n\nReturn ONLY a single JSON object matching this JSON schema exactly. No markdown code fences, no commentary, no surrounding text -- the response must be valid JSON on its own.\n\n'
            cat "$schema_file"
        fi
    } > "$claude_prompt"

    if ! (
        cd "$cwd"
        claude -p "$(cat "$claude_prompt")" \
            --output-format json \
            "${claude_mode_flags[@]}" \
            "${claude_orch_flags[@]}"
    ) > "$claude_json" 2>&1; then
        cat "$claude_json" >> "$log_file"
        return 1
    fi
    cat "$claude_json" >> "$log_file"

    # No schema: a free-text pass (repair, conflict resolution) whose final
    # message is the output, exactly like Codex's --output-last-message.
    if [[ -z "$schema_file" ]]; then
        jq -r '.result // empty' "$claude_json" > "$output_file" 2>/dev/null || true
        return 0
    fi

    jq -r '.result' "$claude_json" 2>/dev/null | sed -e '/^```/d' > "$output_file"
    jq -e . "$output_file" >/dev/null 2>&1
}

# Runs one orchestrator pass on a single named provider. mode is "read"
# (inspect only: Codex read-only sandbox / Claude plan mode) or "work" (may
# run builds and tests and edit files: Codex workspace-write / Claude with
# the worker tool set). schema_file may be empty for a free-text pass.
# Output goes to output_file either way; everything else is appended to
# log_file.
orch_run_provider() {
    local provider="$1" mode="$2" cwd="$3" prompt_file="$4" output_file="$5"
    local schema_file="$6" log_file="$7" scratch_prefix="$8"
    local sandbox="read-only" claude_mode="plan"

    if [[ "$mode" == "work" ]]; then
        sandbox="workspace-write"
        claude_mode="work"
    fi

    if [[ "$provider" == "codex" ]]; then
        codex_exec "$sandbox" "$cwd" "$prompt_file" "$output_file" "$schema_file" \
            "$ORCH_CODEX_MODEL" "$ORCH_CODEX_REASONING_EFFORT" >>"$log_file" 2>&1
    else
        plan_with_claude "$prompt_file" "$schema_file" "$output_file" "$log_file" \
            "$scratch_prefix" "$cwd" "$claude_mode"
    fi
}

# Every orchestrator pass goes through here: run it on the selected
# orchestrator (RALPH_ORCHESTRATOR), and if that provider reports a
# usage/credit limit, once more on the other one (RALPH_AGENT_FAILOVER).
# log_file is truncated first so the limit check only ever sees this call's
# output. scratch_prefix names Claude's intermediate files and must be
# unique per caller, since DONE verifications overlap. Sets ORCH_LAST_AGENT
# to the provider that actually produced the result.
ORCH_LAST_AGENT=""
orch_exec() {
    local mode="$1" cwd="$2" prompt_file="$3" output_file="$4"
    local schema_file="$5" log_file="$6" scratch_prefix="$7"
    local fallback="claude"

    [[ "$ORCHESTRATOR" == "claude" ]] && fallback="codex"

    : > "$log_file"
    rm -f "$output_file"
    ORCH_LAST_AGENT="$ORCHESTRATOR"
    if orch_run_provider "$ORCHESTRATOR" "$mode" "$cwd" "$prompt_file" "$output_file" "$schema_file" "$log_file" "$scratch_prefix"; then
        return 0
    fi

    if [[ "$AGENT_FAILOVER" == "1" ]] && is_credit_limit_error "$log_file"; then
        warn "Orchestrator ($ORCHESTRATOR) appears to have hit a usage/credit limit; failing over to $fallback for this pass"
        printf '\n===== ORCHESTRATOR FAILOVER: %s -> %s =====\n' "$ORCHESTRATOR" "$fallback" >> "$log_file"
        rm -f "$output_file"
        ORCH_LAST_AGENT="$fallback"
        orch_run_provider "$fallback" "$mode" "$cwd" "$prompt_file" "$output_file" "$schema_file" "$log_file" "$scratch_prefix"
        return
    fi
    return 1
}

# Fingerprint of a worktree's actual code changes since its base commit, used
# by run_task_worker() to detect a stalled task (a worker repeating itself
# pass after pass instead of making progress). `add -A -N` (intent-to-add) is
# non-destructive: it lets untracked files show up in the diff without
# staging their content, so newly-created files count too, not just edits to
# already-tracked ones. The two Ralph control files are excluded since their
# wording changes every pass regardless of whether any code changed.
worktree_diff_fingerprint() {
    local wt="$1"
    git -C "$wt" add -A -N >/dev/null 2>&1 || true
    git -C "$wt" diff HEAD -- . ':(exclude).ralph-task.md' ':(exclude).ralph-progress.md' 2>/dev/null | cksum
}

# Where an unfinished task's work-in-progress snapshot lives. A private ref
# namespace rather than a branch: it keeps the snapshot commit alive without
# cluttering `git branch`, and survives the task branch being deleted.
task_wip_ref() {
    printf 'refs/ralph-wip/%s/%s\n' "$RUN_ID" "$1"
}

# Snapshots one unfinished task worktree -- uncommitted changes, untracked
# files and the Ralph control files (.ralph-progress.md is the context a
# retry most needs) -- as a commit held by task_wip_ref(), so the worktree
# can be removed without losing the work. A failed task used to be retried
# from an empty worktree on resume, throwing away everything the worker and
# any orchestrator repair had done (a real run lost a repaired task this
# way; the cheap worker then redid it in two passes and declared it done).
# Best-effort: any failure here just means that task restarts clean.
snapshot_task_wip() {
    local id="$1"
    local wt="$WORKTREE_DIR/$id"

    git -C "$wt" rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 0

    git -C "$wt" add -A >/dev/null 2>&1 || return 0
    if ! git -C "$wt" diff --cached --quiet 2>/dev/null; then
        git -C "$wt" \
            -c user.name='Ralph Orchestrator' \
            -c user.email='ralph@localhost' \
            commit -q --no-verify -m "ralph($id): work-in-progress snapshot" >/dev/null 2>&1 || return 0
    fi

    # Nothing beyond the integration branch means nothing worth restoring.
    [[ "$(git -C "$wt" rev-list --count "$INTEGRATION_BRANCH..HEAD" 2>/dev/null || echo 0)" -gt 0 ]] || return 0

    git -C "$REPO_ROOT" update-ref "$(task_wip_ref "$id")" "$(git -C "$wt" rev-parse HEAD)" >/dev/null 2>&1 || return 0
    log "$id: unfinished work saved; resuming this run continues from it"
}

# Counterpart to snapshot_task_wip(): replays a previous attempt's snapshot
# into this task's freshly created worktree, uncommitted, so the worker
# carries on from it and the task still ends up as the single commit
# integrate_task() cherry-picks. The integration branch may have moved on
# since the snapshot was taken (other tasks integrated, follow-up tasks
# added); if the snapshot no longer applies cleanly the worktree is reset
# and the task simply starts clean, as it always used to.
restore_task_wip() {
    local id="$1"
    local wt="$2"
    local ref snap base progress="$wt/.ralph-progress.md"

    ref="$(task_wip_ref "$id")"
    snap="$(git -C "$REPO_ROOT" rev-parse -q --verify "$ref^{commit}" 2>/dev/null)" || return 0
    base="$(git -C "$REPO_ROOT" merge-base "$snap" "$INTEGRATION_BRANCH" 2>/dev/null)" || return 0

    if ! git -C "$wt" \
        -c user.name='Ralph Orchestrator' \
        -c user.email='ralph@localhost' \
        cherry-pick --no-commit --allow-empty "$base..$snap" >/dev/null 2>&1; then
        git -C "$wt" cherry-pick --abort >/dev/null 2>&1 || true
        git -C "$wt" reset -q --hard HEAD >/dev/null 2>&1 || true
        git -C "$wt" clean -fdq >/dev/null 2>&1 || true
        warn "$id: saved work from the previous attempt no longer applies to the integration branch; starting this task clean"
        return 0
    fi

    # A proposal file belongs to the escalation that wrote it (already copied
    # to the run directory), not to the task's implementation.
    rm -f "$wt/.ralph-proposed-tasks.json"

    # A task paused on a question comes back with that question as its
    # progress file. It has been answered by now (the answer is folded into
    # .ralph-task.md), so say so rather than leave the worker reading a
    # status that tells it to stop.
    if [[ -f "$progress" ]] && grep -qx 'STATUS: NEEDS_HUMAN_INPUT' "$progress"; then
        sed -i.bak 's/^STATUS: NEEDS_HUMAN_INPUT$/STATUS: CONTINUE/' "$progress" && rm -f "$progress.bak"
        printf 'REMAINING: The question above was put to a human and has been answered -- follow the guidance section in .ralph-task.md, then finish the task.\n' >> "$progress"
    fi

    log "$id: continuing from the work its previous attempt left behind"
}

# Registered as an EXIT trap so worker/integration worktrees are always torn
# down (unless RALPH_KEEP_WORKTREES=1), even on error, early die() or an
# interrupt. Before that, every task worktree that never got integrated is
# snapshotted (see snapshot_task_wip()) so a resume can pick it back up.
cleanup_worktrees() {
    local wt_id
    if [[ -d "$WORKTREE_DIR" && -n "${INTEGRATION_BRANCH:-}" ]]; then
        while IFS= read -r -d '' wt; do
            wt_id="$(basename "$wt")"
            [[ "$wt_id" == "integration" ]] && continue
            [[ -f "$TASK_DIR/$wt_id.integrated-commit" ]] && continue
            snapshot_task_wip "$wt_id" || true
        done < <(find "$WORKTREE_DIR" -mindepth 1 -maxdepth 1 -type d -print0 2>/dev/null || true)
    fi

    [[ "$KEEP_WORKTREES" == "1" ]] && return 0

    if [[ -d "$WORKTREE_DIR" ]]; then
        while IFS= read -r -d '' wt; do
            git -C "$REPO_ROOT" worktree remove --force "$wt" >/dev/null 2>&1 || true
        done < <(find "$WORKTREE_DIR" -mindepth 1 -maxdepth 1 -type d -print0 2>/dev/null || true)
    fi
    git -C "$REPO_ROOT" worktree prune >/dev/null 2>&1 || true
}

# Set once the run has got to the end with a PASS or WARN verdict; any other
# exit leaves something a resume would pick up.
RUN_COMPLETE=0
RATM_SCRIPT="$(abspath "${BASH_SOURCE[0]}")"

# Printed on every exit (error, die(), pause for input, Ctrl-C, SIGTERM,
# SIGHUP -- bash runs the EXIT trap for all of them; only SIGKILL skips it)
# once the run is resumable, i.e. run-meta.json exists. RALPH_* settings are
# read fresh on resume rather than stored, so the ones in effect now are
# carried into the command, plus the orchestrator in case it came from -o.
announce_resume() {
    local name q q_id
    local -a env_parts=()

    [[ "$RUN_COMPLETE" == "1" ]] && return 0
    [[ -n "${RUN_DIR:-}" && -f "${RUN_META:-}" ]] || return 0

    while IFS= read -r name; do
        [[ "$name" == "RALPH_RESUME" || "$name" == "RALPH_ORCHESTRATOR" ]] && continue
        env_parts+=("$name=$(printf '%q' "${!name}")")
    done < <(compgen -e | grep '^RALPH_' | sort || true)
    env_parts+=("RALPH_ORCHESTRATOR=$(printf '%q' "$ORCHESTRATOR")")

    {
        printf '\n\033[1;36m[resume]\033[0m This run has not finished. To continue it from where it stopped:\n\n'
        printf '  cd %q\n' "$REPO_ROOT"
        printf '  %s \\\n' "${env_parts[@]}"
        printf '    %q --resume %q\n\n' "$RATM_SCRIPT" "$RUN_DIR"
        printf '  Integrated work is kept, and unfinished tasks restart on their saved work.\n'
        for q in "$RUN_DIR"/*.question.md; do
            [[ -f "$q" ]] || continue
            q_id="$(basename "$q" .question.md)"
            [[ -f "$RUN_DIR/$q_id.human-answer.md" ]] && continue
            printf '  %s is waiting for your answer: read %s, write %s/%s.human-answer.md.\n' \
                "$q_id" "$q" "$RUN_DIR" "$q_id"
        done
    } >&2
}

# Kills a process and all its descendants, children first, so a worker's
# codex/claude CLI goes down with the subshell that started it.
kill_tree() {
    local child
    for child in $(pgrep -P "$1" 2>/dev/null || true); do
        kill_tree "$child"
    done
    kill -TERM "$1" 2>/dev/null || true
}

# On an early exit (die, Ctrl-C, SIGTERM, SIGHUP) worker passes may still be
# running in the background. Without this they carry on as orphans: spending
# tokens and writing into worktrees that cleanup is about to snapshot and
# remove. Stopped first so the snapshots are of work that is no longer moving.
stop_background_workers() {
    local pid
    for pid in $(jobs -p 2>/dev/null || true); do
        kill_tree "$pid"
    done
}

on_exit() {
    stop_background_workers
    cleanup_worktrees
    announce_resume || true
}
trap on_exit EXIT

if [[ -z "$RESUME_RUN_DIR" ]]; then
    # JSON schema forced onto the planning pass output: a project summary plus
    # a dependency-aware list of implementation tasks (id, title, description,
    # acceptance criteria, dependency task IDs).
    cat > "$PLAN_SCHEMA" <<'JSON'
{
  "$schema": "https://json-schema.org/draft/2020-12/schema",
  "type": "object",
  "additionalProperties": false,
  "properties": {
    "project_summary": { "type": "string", "minLength": 1 },
    "ticket": { "type": "string" },
    "tasks": {
      "type": "array",
      "minItems": 1,
      "maxItems": 12,
      "items": {
        "type": "object",
        "additionalProperties": false,
        "properties": {
          "id": { "type": "string", "pattern": "^T[0-9]{2}$" },
          "title": { "type": "string", "minLength": 1 },
          "description": { "type": "string", "minLength": 1 },
          "acceptance_criteria": {
            "type": "array",
            "minItems": 1,
            "items": { "type": "string", "minLength": 1 }
          },
          "dependencies": {
            "type": "array",
            "items": { "type": "string", "pattern": "^T[0-9]{2}$" }
          }
        },
        "required": ["id", "title", "description", "acceptance_criteria", "dependencies"]
      }
    }
  },
  "required": ["project_summary", "ticket", "tasks"]
}
JSON

    cat > "$PLAN_PROMPT" <<EOF
You are the planning/orchestration pass for an autonomous implementation run.

Repository: $REPO_ROOT
Base commit: $BASE_COMMIT

User implementation request:

---
$USER_PROMPT
---

Inspect the repository thoroughly enough to produce the implementation plan.
Return ONLY data matching the supplied JSON schema.

Planning rules:
1. Produce implementation tasks, not research-only or management tasks.
2. Prefer 2-8 cohesive tasks. Do not fragment trivial edits into many tickets.
3. Each task must be independently understandable by a fresh coding agent.
4. Add explicit acceptance criteria that can be checked from code/tests.
5. Add dependencies only where a task genuinely requires another task's code.
6. Tasks with no dependency relationship should minimise overlapping files so they can run in parallel worktrees.
7. Order task IDs approximately in implementation order: T01, T02, ...
8. Do not include git merge/cherry-pick/release tasks; the orchestrator handles integration.
9. Do not assign agents. The orchestrator balances Codex and Claude.
10. Include test changes in the task that owns the behaviour where practical rather than creating a separate test-only task.
11. If the request refers to something outside the repository (a ticket, an issue key, a document, a link), read it with the tools you have before planning. Workers cannot open it: copy every requirement, constraint and acceptance detail a worker needs into the task descriptions and acceptance criteria, and name the source (e.g. the ticket key) in project_summary.
12. If the request depends on such a reference and you cannot read it, do not guess at its contents. Return a single placeholder task and start project_summary with the exact text "UNREADABLE REFERENCE:" followed by what you could not read and why.
13. Set "ticket" to the issue key the request is about (for example NSU-66, taken from a Jira link or a key in the request), or to an empty string if there is none. It prefixes the commit messages.
EOF

    # Ask the orchestrator (read-only: it must not modify the repo while
    # planning) to inspect the repository and turn the user prompt into
    # structured tasks.
    log "Generating implementation tasks with $ORCHESTRATOR"
    if ! orch_exec read "$REPO_ROOT" "$PLAN_PROMPT" "$PLAN_JSON" "$PLAN_SCHEMA" "$LOG_DIR/planner.log" "$RUN_DIR/plan"; then
        cat "$LOG_DIR/planner.log" >&2
        die "Planning pass failed (orchestrator: $ORCHESTRATOR, last tried: $ORCH_LAST_AGENT)"
    fi
    PLANNER_AGENT="$ORCH_LAST_AGENT"
    ok "Plan generated by $PLANNER_AGENT"

    # Sanity-check the planner's output before trusting it to drive scheduling:
    # well-formed JSON, at least one task, no duplicate/unknown/self-referential
    # dependency IDs.
    jq -e '.project_summary | type == "string"' "$PLAN_JSON" >/dev/null || die "Planner returned invalid JSON"

    # Planning rule 12: the request leaned on a ticket/document the planner
    # could not open. Stop here rather than run workers on a guessed plan.
    if jq -e '.project_summary | startswith("UNREADABLE REFERENCE:")' "$PLAN_JSON" >/dev/null; then
        printf '%s\n' "$(jq -r '.project_summary' "$PLAN_JSON")" >&2
        die "The planner could not read something the request depends on. If it is a ticket or document behind a connector, sign that connector in for Claude Code (/mcp), allow its read tools with RALPH_ORCHESTRATOR_CLAUDE_TOOLS and use RALPH_ORCHESTRATOR=claude -- or put the details in the prompt."
    fi
    jq -e '.tasks | type == "array" and length > 0' "$PLAN_JSON" >/dev/null || die "Planner returned no tasks"

    DUP_IDS="$(jq -r '[.tasks[].id] | group_by(.)[] | select(length > 1) | .[0]' "$PLAN_JSON")"
    [[ -z "$DUP_IDS" ]] || die "Planner returned duplicate task IDs: $DUP_IDS"

    UNKNOWN_DEPS="$(jq -r '
      [.tasks[].id] as $ids |
      [.tasks[] | .id as $id | .dependencies[]? | select((. as $d | $ids | index($d)) == null) | "\($id)->\(.)"] |
      .[]?
    ' "$PLAN_JSON")"
    [[ -z "$UNKNOWN_DEPS" ]] || die "Planner returned unknown dependencies: $UNKNOWN_DEPS"

    SELF_DEPS="$(jq -r '.tasks[] | .id as $id | .dependencies[]? | select(. == $id) | $id' "$PLAN_JSON")"
    [[ -z "$SELF_DEPS" ]] || die "Planner returned self-dependent tasks: $SELF_DEPS"

    printf '\n\033[1mImplementation plan\033[0m\n'
    printf '%s\n\n' "$(jq -r '.project_summary' "$PLAN_JSON")"
    jq -r '
      .tasks[] |
      "\(.id)  \(.title)" +
      "\n    Depends: " + (if (.dependencies | length) == 0 then "none" else (.dependencies | join(", ")) end) +
      "\n    \(.description)" +
      "\n" + (.acceptance_criteria | map("      - " + .) | join("\n")) + "\n"
    ' "$PLAN_JSON"

    if [[ "$AUTO_YES" != "1" ]]; then
        read -r -p "Spawn Codex/Claude workers for this plan? [Y/n] " answer
        case "${answer:-y}" in
            y|Y|yes|YES) ;;
            *) die "Cancelled before worker execution. Plan retained at $PLAN_JSON" ;;
        esac
    fi

    git branch "$INTEGRATION_BRANCH" "$BASE_COMMIT"
    git worktree add -q "$INTEGRATION_WT" "$INTEGRATION_BRANCH"
    ok "Integration branch: $INTEGRATION_BRANCH"

    # Written now (rather than at RUN_DIR creation) since a run only becomes
    # resumable once the integration branch exists to resume onto.
    jq -n \
        --arg repo_root "$REPO_ROOT" \
        --arg base_commit "$BASE_COMMIT" \
        --arg run_id "$RUN_ID" \
        --arg integration_branch "$INTEGRATION_BRANCH" \
        --arg user_prompt "$USER_PROMPT" \
        '{repo_root: $repo_root, base_commit: $base_commit, run_id: $run_id, integration_branch: $integration_branch, user_prompt: $user_prompt}' \
        > "$RUN_META"
else
    # Resuming: the integration branch already carries every previously
    # integrated task's commits, so just re-attach a fresh worktree to its
    # current tip rather than recreating the branch.
    log "Resuming run $RUN_ID from $RUN_DIR"
    ok "Integration branch: $INTEGRATION_BRANCH"
    git worktree prune >/dev/null 2>&1 || true
    git worktree remove --force "$INTEGRATION_WT" >/dev/null 2>&1 || true
    rm -rf "$INTEGRATION_WT"
    git worktree add -q "$INTEGRATION_WT" "$INTEGRATION_BRANCH"
fi

declare -A STATUS
declare -A AGENT
declare -A WORKER_COMMIT
declare -A INTEGRATED_COMMIT
declare -A WORKTREE_PATH
declare -A TASK_BRANCH

mapfile -t TASK_IDS < <(jq -r '.tasks[].id' "$PLAN_JSON")
for id in "${TASK_IDS[@]}"; do
    STATUS["$id"]="pending"
done

AGENT_COUNTER=0

# Persists STATUS/AGENT/commit state for every task to $RUN_DIR/state.json so
# an interrupted run can be continued with RALPH_RESUME/--resume without
# re-running already-integrated tasks. Task-level granularity only: a task
# interrupted mid-flight is retried from pass 1 next time, not resumed
# mid-pass (though on top of its snapshotted work; see snapshot_task_wip()).
save_state() {
    local id
    {
        for id in "${TASK_IDS[@]}"; do
            jq -n \
                --arg id "$id" \
                --arg status "${STATUS[$id]:-pending}" \
                --arg agent "${AGENT[$id]:-}" \
                --arg worker_commit "${WORKER_COMMIT[$id]:-}" \
                --arg integrated_commit "${INTEGRATED_COMMIT[$id]:-}" \
                '{($id): {status: $status, agent: $agent, worker_commit: $worker_commit, integrated_commit: $integrated_commit}}'
        done
    } | jq -s 'add // {}' > "$RUN_DIR/state.json.tmp"
    printf '%s\n' "$AGENT_COUNTER" > "$RUN_DIR/agent-counter.txt"
    mv "$RUN_DIR/state.json.tmp" "$RUN_DIR/state.json"
}

# Restores STATUS/AGENT/commit state from a previous run's state.json.
# "done" (integrated) tasks are preserved as-is. "needs_input" is also
# preserved rather than reset to pending -- it's not a failure, it's a
# task deliberately paused on a human decision; resetting it would just
# silently discard the question and re-run the whole thing from scratch.
# Resolving it (if $id.human-answer.md has since appeared) happens later,
# right before the wave loop starts. Every other status at the time of
# interruption (pending/running/implemented/failed) is left at the
# "pending" default set above and retried.
load_state() {
    local state_file="$RUN_DIR/state.json"
    [[ -f "$state_file" ]] || die "Resume target has no state.json: $RUN_DIR"

    local id status agent worker_commit integrated_commit
    while IFS=$'\t' read -r id status agent worker_commit integrated_commit; do
        [[ -z "$id" ]] && continue
        case "$status" in
            done)
                STATUS["$id"]="done"
                AGENT["$id"]="$agent"
                WORKER_COMMIT["$id"]="$worker_commit"
                INTEGRATED_COMMIT["$id"]="$integrated_commit"
                ;;
            needs_input)
                STATUS["$id"]="needs_input"
                AGENT["$id"]="$agent"
                ;;
        esac
    done < <(jq -r 'to_entries[] | [.key, .value.status, .value.agent, .value.worker_commit, .value.integrated_commit] | @tsv' "$state_file")

    [[ -f "$RUN_DIR/agent-counter.txt" ]] && AGENT_COUNTER="$(cat "$RUN_DIR/agent-counter.txt")"
}

if [[ -n "$RESUME_RUN_DIR" ]]; then
    load_state

    DONE_COUNT=0
    for id in "${TASK_IDS[@]}"; do
        [[ "${STATUS[$id]}" == "done" ]] && ((DONE_COUNT+=1))
    done
    log "Resumed state: $DONE_COUNT/${#TASK_IDS[@]} tasks already integrated"

    # Anything not done may have left a worktree/branch behind from the
    # interrupted attempt; clear it so this run can recreate it. The work
    # itself isn't lost with it: it was snapshotted when that attempt exited
    # and is restored when the task is next dispatched (restore_task_wip()).
    for id in "${TASK_IDS[@]}"; do
        [[ "${STATUS[$id]}" == "done" ]] && continue
        stale_safe_id="$(printf '%s' "$id" | tr -cs 'A-Za-z0-9._-' '-')"
        git worktree remove --force "$WORKTREE_DIR/$stale_safe_id" >/dev/null 2>&1 || true
        rm -rf "${WORKTREE_DIR:?}/$stale_safe_id"
        git branch -D "${INTEGRATION_BRANCH}-${stale_safe_id}" >/dev/null 2>&1 || true
    done
fi

save_state

make_task_file() {
    local id="$1"
    jq --arg id "$id" '.tasks[] | select(.id == $id)' "$PLAN_JSON" > "$TASK_DIR/$id.json"
}

# Independent acceptance check on a worker's STATUS: DONE claim, run by the
# orchestrator tier in the worker's own worktree before that claim is
# believed (see RALPH_VERIFY_DONE). Workers are deliberately the cheapest
# tier and will sometimes declare DONE on work that is nowhere near it (a
# real run integrated a "complete" 80%-coverage pipeline task at ~14%
# coverage this way, so the task never reached orchestrator repair or a
# human at all). Schema-forced like the planner; workspace-write rather
# than read-only because checking a criterion usually means running the
# build/tests, which write artefacts.
#
# Returns 0 if the claim stands. Returns 1 if it was rejected, after
# rewriting .ralph-progress.md to STATUS: CONTINUE with the specific unmet
# criteria -- which is exactly what the next worker pass, and repair_task()
# once passes run out, read as "what's left"/"what got the worker stuck".
# Fails open (returns 0, with a warning) if the check itself can't run or
# returns something unusable: an unverified DONE is no worse than the
# behaviour without this check, and the final validation pass still follows.
verify_done_claim() {
    local id="$1"
    local wt="$2"
    local task_log="$3"
    local task_json="$TASK_DIR/$id.json"
    local progress="$wt/.ralph-progress.md"
    local verify_prompt="$TASK_DIR/$id.verify-prompt.md"
    local verify_schema="$TASK_DIR/$id.verify-schema.json"
    local verify_result="$TASK_DIR/$id.verify-result.json"
    local verify_log="$LOG_DIR/$id-verify.log"
    local attempt_log="$LOG_DIR/$id-verify.last.log"
    local claim verdict

    [[ "$VERIFY_DONE" == "1" ]] || return 0

    claim="$(cat "$progress" 2>/dev/null || true)"

    # A human's answer to an escalation can override the original acceptance
    # criteria (e.g. "pin 3.1.12 instead of 3.2.x"). The worker and repair
    # prompts already carry it; without it here the verifier would hold the
    # worker to the superseded criterion and reject every DONE claim.
    local guidance_section=""
    if [[ -f "$TASK_DIR/$id.human-guidance.md" ]]; then
        guidance_section="## Guidance from a human, in response to a question the orchestrator raised

This guidance takes precedence over the task description and acceptance criteria above wherever they conflict: judge the criteria as amended by it.

$(cat "$TASK_DIR/$id.human-guidance.md")

"
    fi

    # Every property is listed in "required": Codex's structured output
    # rejects a schema with optional properties outright.
    cat > "$verify_schema" <<'JSON'
{
  "$schema": "https://json-schema.org/draft/2020-12/schema",
  "type": "object",
  "additionalProperties": false,
  "properties": {
    "verdict": { "type": "string", "enum": ["MET", "NOT_MET"] },
    "summary": { "type": "string", "minLength": 1 },
    "checks_run": { "type": "array", "items": { "type": "string" } },
    "unmet": { "type": "array", "items": { "type": "string" } }
  },
  "required": ["verdict", "summary", "checks_run", "unmet"]
}
JSON

    cat > "$verify_prompt" <<EOF
You are the orchestrator's independent acceptance check for a Ralph-loop task. A worker has just claimed the task is complete (STATUS: DONE). Workers are a cheap model tier and sometimes claim completion without actually meeting the acceptance criteria, so do not take anything in the claim on trust.

$(jq -r '"## Task: " + .title + "\n\n" + .description + "\n\n## Acceptance criteria\n" + (.acceptance_criteria | map("- " + .) | join("\n"))' "$task_json")

## Original implementation request

$USER_PROMPT

${guidance_section}## The worker's completion claim

$claim

## What to do

The worker's changes are uncommitted in this worktree: inspect git status and the diff against HEAD, then check every acceptance criterion against the actual code.
Where a criterion is measurable (tests pass, a build succeeds, a coverage or other threshold is reached, a script runs cleanly), run the relevant command yourself and use its real result rather than the worker's reported one. Keep to checks relevant to this task.
Do not fix, modify or commit anything -- this is verification only. Build and test artefacts created by the commands you run are fine.

Verdict rules:
- MET: every acceptance criterion is genuinely satisfied.
- NOT_MET: anything else. List each unmet criterion in "unmet", specifically and with the evidence (command and result, or file) so a fresh worker pass knows exactly what remains. Leave "unmet" empty only for MET.

Return ONLY data matching the supplied JSON schema.
EOF

    orch_exec work "$wt" "$verify_prompt" "$verify_result" "$verify_schema" "$attempt_log" "$TASK_DIR/$id.verify" || true
    cat "$attempt_log" >> "$verify_log" 2>/dev/null || true

    verdict="$(jq -r '.verdict // empty' "$verify_result" 2>/dev/null || true)"
    case "$verdict" in
        MET)
            printf '\n===== DONE VERIFIED by the orchestrator: %s =====\n' "$(jq -r '.summary' "$verify_result")" >> "$task_log"
            return 0
            ;;
        NOT_MET)
            ;;
        *)
            warn "$id: could not verify the worker's STATUS: DONE claim (see $verify_log); accepting it unverified"
            printf '\n===== DONE VERIFICATION UNAVAILABLE: claim accepted unverified =====\n' >> "$task_log"
            return 0
            ;;
    esac

    # The rejected claim is quoted with a "> " prefix so its own
    # "STATUS: DONE" line can never satisfy the exact-line match callers use.
    {
        printf 'STATUS: CONTINUE\n'
        printf "SUMMARY: A previous pass claimed STATUS: DONE, but the orchestrator's independent acceptance check rejected it: %s\n" "$(jq -r '.summary' "$verify_result")"
        printf 'TESTS: run by the acceptance check, not by the worker:\n'
        jq -r '.checks_run[]? | "- " + .' "$verify_result"
        printf 'REMAINING: each unmet acceptance criterion below must actually be satisfied, and proven by running the relevant command, before STATUS: DONE is claimed again. If one genuinely cannot be met, say exactly why here instead of claiming DONE.\n'
        jq -r '.unmet[]? | "- " + .' "$verify_result"
        printf '\nREJECTED CLAIM (for reference only):\n'
        printf '%s\n' "$claim" | sed 's/^/> /'
    } > "$progress"

    printf '\n===== DONE CLAIM REJECTED by the orchestrator =====\n' >> "$task_log"
    cat "$progress" >> "$task_log"
    return 1
}

# Run the fresh-context Ralph loop for one task: write .ralph-task.md and an
# initial .ralph-progress.md into the worker's worktree, then repeatedly
# invoke the assigned agent (codex or claude) until it writes
# "STATUS: DONE" to .ralph-progress.md -- and that claim survives
# verify_done_claim() -- or MAX_PASSES is exhausted.
# On success, commits the worktree changes and records the commit hash for
# integrate_task() to cherry-pick later. Returns 1 on a worker execution
# failure, 2 if passes were exhausted without STATUS: DONE.
run_task_worker() {
    local id="$1"
    local agent="$2"
    local wt="$3"
    local branch="$4"
    local task_json="$TASK_DIR/$id.json"
    local title
    local progress="$wt/.ralph-progress.md"
    local task_md="$wt/.ralph-task.md"
    local worker_prompt="$TASK_DIR/$id.worker-prompt.md"
    local task_log="$LOG_DIR/$id-$agent.log"

    title="$(jq -r '.title' "$task_json")"

    cat > "$task_md" <<EOF
# Ralph task $id: $title

$(jq -r '"## Description\n\n" + .description + "\n\n## Acceptance criteria\n" + (.acceptance_criteria | map("- " + .) | join("\n"))' "$task_json")

## Original implementation request

$USER_PROMPT
EOF

    # If a human answered an orchestrator escalation for this task (see
    # finalize_human_input()), fold that guidance in so this pass sees
    # exactly what changed, not just the original description.
    if [[ -f "$TASK_DIR/$id.human-guidance.md" ]]; then
        {
            printf '\n## Guidance from a human, in response to a question the orchestrator raised\n\n'
            cat "$TASK_DIR/$id.human-guidance.md"
        } >> "$task_md"
    fi

    # Only seed the placeholder if there's no progress file yet. On a normal
    # first dispatch there never is (fresh worktree), but after orchestrator
    # repair hands a task back (see repair_task()) this worktree/progress
    # file already carries real notes on what was fixed and what's left --
    # overwriting them here would destroy exactly the context repair paid to
    # produce.
    if [[ ! -f "$progress" ]]; then
        cat > "$progress" <<'PROGRESS'
STATUS: CONTINUE
SUMMARY: No work completed yet.
TESTS: Not run yet.
REMAINING: Inspect the task and repository, then implement it.
PROGRESS
    fi

    cat > "$worker_prompt" <<'WORKER'
You are an autonomous implementation worker in a Ralph-style fresh-context loop.

Start by reading .ralph-task.md and .ralph-progress.md in the current worktree, then inspect the repository and git diff/status.

Rules:
- Implement only the assigned task and its acceptance criteria.
- Continue existing work from prior passes rather than restarting it.
- Work only inside this git worktree.
- Do not commit, push, merge, rebase or modify git remotes. The orchestrator owns integration.
- Follow the repository's existing instructions and conventions.
- Run the most relevant tests, linters, type checks or builds available for the changed area.
- Do not weaken/remove tests merely to make a run pass.
- Avoid unrelated refactors.

At the END of every pass, overwrite .ralph-progress.md in this exact shape:

STATUS: DONE
SUMMARY: <brief summary of implementation>
TESTS: <commands run and results>
REMAINING: none

Use STATUS: DONE only if every acceptance criterion is implemented and the task is genuinely ready to integrate.
A STATUS: DONE claim is independently checked against every acceptance criterion (the checker runs the tests/builds itself); a claim that doesn't hold is rejected and the pass is wasted. If a criterion is not met yet, or you cannot meet it, do not claim DONE -- say exactly what is missing or blocking under REMAINING.
If work remains, instead use:

STATUS: CONTINUE
SUMMARY: <what this pass completed>
TESTS: <commands run and results>
REMAINING: <specific next actions>

Do not merely describe code changes: make the changes in the worktree.
WORKER

    # Append rather than truncate when this log already has content: after
    # orchestrator repair hands a task back (see the wave loop's UNBLOCKED
    # handling), run_task_worker() is invoked again for the same id/agent,
    # and truncating here would erase the very transcript that led to
    # repair in the first place, right before describe_task_failure() might
    # need it again.
    if [[ -s "$task_log" ]]; then
        printf '\n===== ORCHESTRATOR HAND-BACK: fresh %d-pass budget =====\n' "$MAX_PASSES" >> "$task_log"
    else
        : > "$task_log"
    fi

    # failed_over tracks whether this task has already been redirected to the
    # other provider, so a task can fail over at most once (never ping-pongs
    # back and forth) even if RALPH_AGENT_FAILOVER is enabled.
    local pass=1
    local pass_out
    local failed_over=0
    # Tracks consecutive passes whose code diff is byte-identical to the
    # previous pass, so a task that's stopped making progress (e.g. stuck on
    # an environment limitation it can't work around) gives up before
    # burning the rest of its pass budget on repeats of the same pass.
    local prev_fingerprint=""
    local stall_count=0
    local fingerprint
    while ((pass <= MAX_PASSES)); do
        printf '\n===== PASS %d/%d (%s) =====\n' "$pass" "$MAX_PASSES" "$agent" >> "$task_log"

        if [[ "$agent" == "codex" ]]; then
            pass_out="$LOG_DIR/$id-codex-pass-$pass.txt"
            if ! codex_exec workspace-write "$wt" "$worker_prompt" "$pass_out" "" \
                "$WORKER_CODEX_MODEL" "$WORKER_CODEX_REASONING_EFFORT" \
                >>"$task_log" 2>&1; then
                if [[ "$AGENT_FAILOVER" == "1" ]] && ((! failed_over)) && is_credit_limit_error "$task_log"; then
                    warn "$id Codex appears to have hit a usage/credit limit; failing over to Claude"
                    agent="claude"
                    failed_over=1
                    printf '%s\n' "$agent" > "$TASK_DIR/$id.final-agent"
                    continue
                fi
                warn "$id Codex pass $pass failed; see $task_log"
                return 1
            fi
            cat "$pass_out" >> "$task_log" 2>/dev/null || true
        else
            pass_out="$LOG_DIR/$id-claude-pass-$pass.json"
            if ! claude_worker_exec "$wt" "$worker_prompt" "$pass_out" \
                "$WORKER_CLAUDE_MODEL" "$WORKER_CLAUDE_EFFORT"; then
                cat "$pass_out" >> "$task_log" 2>/dev/null || true
                if [[ "$AGENT_FAILOVER" == "1" ]] && ((! failed_over)) && is_credit_limit_error "$task_log"; then
                    warn "$id Claude appears to have hit a usage/credit limit; failing over to Codex"
                    agent="codex"
                    failed_over=1
                    printf '%s\n' "$agent" > "$TASK_DIR/$id.final-agent"
                    continue
                fi
                warn "$id Claude pass $pass failed; see $task_log"
                return 1
            fi
            cat "$pass_out" >> "$task_log" 2>/dev/null || true
        fi

        if grep -qx 'STATUS: DONE' "$progress"; then
            if verify_done_claim "$id" "$wt" "$task_log"; then
                break
            fi
            # Rejected: .ralph-progress.md now says STATUS: CONTINUE with the
            # unmet criteria, so this falls through like any unfinished pass.
            warn "$id $agent claimed STATUS: DONE on pass $pass but the orchestrator's acceptance check rejected it (see $LOG_DIR/$id-verify.log)"
        fi

        fingerprint="$(worktree_diff_fingerprint "$wt")"
        if [[ -n "$fingerprint" && "$fingerprint" == "$prev_fingerprint" ]]; then
            ((stall_count+=1))
        else
            stall_count=0
        fi
        prev_fingerprint="$fingerprint"

        if ((stall_count >= STALL_LIMIT)); then
            warn "$id stalled: $((stall_count+1)) consecutive passes produced no code changes; stopping early instead of exhausting $MAX_PASSES passes (see $task_log)"
            return 2
        fi

        ((pass+=1))
    done

    if ! grep -qx 'STATUS: DONE' "$progress"; then
        warn "$id exhausted $MAX_PASSES passes without a verified STATUS: DONE (see $task_log)"
        return 2
    fi

    rm -f "$task_md" "$progress"

    commit_task_work "$id" "$wt" "$task_log" || return 1
    return 0
}

# Ticket key for commit subjects: RALPH_TICKET, else what the planner
# recorded in tasks.json (plans from before the "ticket" field have none).
run_ticket() {
    local t="$TICKET_OVERRIDE"
    [[ -n "$t" ]] || t="$(jq -r '.ticket // ""' "$PLAN_JSON" 2>/dev/null || true)"
    [[ "$t" =~ ^[A-Z][A-Z0-9]*-[0-9]+$ ]] && printf '%s' "$t"
    return 0
}

# Writes the commit message for a task's staged changes to $3:
#   <TICKET>: <Title>      (just "<Title>" when the run has no ticket)
#   <blank line>
#   <detailed description>
# The orchestrator writes title and description from the staged diff
# (RALPH_COMMIT_MESSAGES=1); if that is off or the pass fails, the task's
# own title and acceptance criteria are used instead, so committing never
# depends on this pass.
write_commit_message() {
    local id="$1" wt="$2" msg_file="$3"
    local task_json="$TASK_DIR/$id.json"
    local prompt="$TASK_DIR/$id.commit-message-prompt.md"
    local schema="$TASK_DIR/$id.commit-message-schema.json"
    local result="$TASK_DIR/$id.commit-message-result.json"
    local log_file="$LOG_DIR/$id-commit-message.log"
    local ticket title body

    ticket="$(run_ticket)"
    title="$(jq -r '.title' "$task_json")"
    body="$(jq -r '.acceptance_criteria | map("- " + .) | join("\n")' "$task_json")"

    if [[ "$COMMIT_MESSAGES" == "1" ]]; then
        cat > "$schema" <<'JSON'
{
  "$schema": "https://json-schema.org/draft/2020-12/schema",
  "type": "object",
  "additionalProperties": false,
  "properties": {
    "title": { "type": "string", "minLength": 1 },
    "body": { "type": "string", "minLength": 1 }
  },
  "required": ["title", "body"]
}
JSON
        {
            cat <<EOF
Write the git commit message for the change below. Do not run commands or modify anything: everything you need is in this prompt.

## The task this change implements

$(jq -r '"### " + .title + "\n\n" + .description' "$task_json")

## Files changed (git diff --cached --stat)

$(git -C "$wt" diff --cached --stat=120 2>/dev/null || true)

## The change (lockfiles omitted; truncated if very large)

$( { git -C "$wt" diff --cached -- . ':(exclude)*.lock' ':(exclude)*-lock.json' ':(exclude)*-lock.yaml' ':(exclude)*.lockb' ':(exclude)packages.lock.json' 2>/dev/null || true; } | head -c 60000)

## Message rules

- "title": one line, imperative mood, at most 72 characters, no trailing full stop, saying what the change does (for example "Upgrade to Next.js 16 and React 19"). Do not include a ticket key, task id or type prefix; the orchestrator adds the ticket key.
- "body": a detailed description for a reviewer. Start with one or two sentences on why the change was made, then a "- " bullet list of the concrete changes (packages and versions, files or behaviour changed, tests added). Wrap lines at 72 characters. Describe only what is in the diff.
- Never include secret values, tokens or credentials; names only.
- Do not mention Ralph, the orchestrator, workers, AI or task ids.

Return ONLY data matching the supplied JSON schema.
EOF
        } > "$prompt"

        if orch_exec read "$wt" "$prompt" "$result" "$schema" "$log_file" "$TASK_DIR/$id.commit-message" &&
            jq -e '(.title | type == "string" and length > 0) and (.body | type == "string" and length > 0)' "$result" >/dev/null 2>&1; then
            title="$(jq -r '.title' "$result")"
            body="$(jq -r '.body' "$result")"
        else
            warn "$id: could not get a commit message from the orchestrator; using the task title (see $log_file)"
        fi
    fi

    # One line, and no ticket prefix of its own (it is added just below).
    title="$(printf '%s' "$title" | tr '\n\r' '  ' | sed -E 's/[[:space:]]+/ /g; s/^ //; s/ $//; s/^[A-Z][A-Z0-9]*-[0-9]+: *//')"
    [[ -n "$title" ]] || title="Task $id"
    [[ -n "$body" ]] || body="(no description)"
    [[ -n "$ticket" ]] && title="$ticket: $title"
    printf '%s\n\n%s\n' "$title" "$body" > "$msg_file"
}

# Commits a finished task's worktree as the task's worker commit, with the
# message from write_commit_message().
# --no-verify: these are Ralph's internal commits on a throwaway task branch,
# so the repo's own hooks (husky/commitlint/lint-staged, which can reject
# the "TICKET: Title" message and can fail on worktree tooling) must not
# block them; they only reach the ralph/<run_id> integration branch, which a
# human reviews before merging. The callers run in `if`/`||` context where set -e is off, so a
# failed commit is checked explicitly: otherwise HEAD would still be the base
# commit and an empty change would be recorded and integrated as success.
commit_task_work() {
    local id="$1" wt="$2" log_file="$3"
    local before after err msg_file="$TASK_DIR/$id.commit-message.txt"
    before="$(git -C "$wt" rev-parse HEAD)"
    err="$(mktemp)"
    if ! git -C "$wt" add -A 2>"$err"; then
        { printf '\n===== COMMIT FAILED for %s =====\n' "$id"; cat "$err"; } >> "$log_file" 2>/dev/null || true
        warn "$id: staging the finished work failed: $(head -n 3 "$err" | tr '\n' ' ')(see $log_file)"
        rm -f "$err"
        return 1
    fi
    write_commit_message "$id" "$wt" "$msg_file"
    if ! git -C "$wt" \
            -c user.name='Ralph Orchestrator' \
            -c user.email='ralph@localhost' \
            commit --no-verify --allow-empty --cleanup=whitespace -F "$msg_file" >/dev/null 2>>"$err"; then
        { printf '\n===== COMMIT FAILED for %s =====\n' "$id"; cat "$err"; } >> "$log_file" 2>/dev/null || true
        warn "$id: committing the finished work failed: $(head -n 3 "$err" | tr '\n' ' ')(see $log_file)"
        rm -f "$err"
        return 1
    fi
    rm -f "$err"
    after="$(git -C "$wt" rev-parse HEAD)"
    if [[ "$after" == "$before" ]]; then
        warn "$id: git commit reported success but HEAD did not move; not recording a worker commit"
        return 1
    fi
    printf '%s\n' "$after" > "$TASK_DIR/$id.worker-commit"
}

# Called when integrate_task()'s cherry-pick hits a conflict. Asks the orchestrator to
# resolve it directly in the (disposable) integration worktree, then
# continues the cherry-pick if the conflict markers are gone.
resolve_cherry_pick_conflict() {
    local id="$1"
    local source_commit="$2"
    local prompt="$TASK_DIR/$id.conflict-prompt.md"
    local out="$LOG_DIR/$id-conflict-resolution.txt"

    cat > "$prompt" <<EOF
A cherry-pick for task $id ($source_commit) has conflicts in this disposable integration worktree.

Resolve the current git conflict while preserving the intended behaviour of both the already-integrated work and task $id.
Inspect the conflict, the task plan at $PLAN_JSON and relevant surrounding code.
Do not abort the cherry-pick, commit, push, merge or rebase.
Resolve files only and run focused checks where practical.
EOF

    warn "$id cherry-pick conflicted; asking the orchestrator ($ORCHESTRATOR) to resolve the integration conflict"
    if ! orch_exec work "$INTEGRATION_WT" "$prompt" "$out" "" "$LOG_DIR/$id-conflict-resolution.log" "$TASK_DIR/$id.conflict"; then
        return 1
    fi

    if git -C "$INTEGRATION_WT" diff --name-only --diff-filter=U | grep -q .; then
        return 1
    fi

    git -C "$INTEGRATION_WT" add -A
    GIT_EDITOR=true git -C "$INTEGRATION_WT" \
        -c user.name='Ralph Orchestrator' \
        -c user.email='ralph@localhost' \
        cherry-pick --continue >/dev/null
}

# Cherry-pick a completed task's commit onto the shared integration branch,
# falling back to orchestrator conflict resolution on failure.
integrate_task() {
    local id="$1"
    local commit="$2"

    # --allow-empty is required here: run_task_worker() commits with
    # --allow-empty too, since some tasks (e.g. ones that only touch files
    # outside the repo) legitimately produce no repo diff.
    if ! git -C "$INTEGRATION_WT" cherry-pick --allow-empty "$commit" >/dev/null 2>"$LOG_DIR/$id-cherry-pick.err"; then
        if ! resolve_cherry_pick_conflict "$id" "$commit"; then
            git -C "$INTEGRATION_WT" cherry-pick --abort >/dev/null 2>&1 || true
            return 1
        fi
    fi

    git -C "$INTEGRATION_WT" rev-parse HEAD > "$TASK_DIR/$id.integrated-commit"
}

# Prints a compact, per-task diagnosis for a failed worker so "one or more
# workers failed" doesn't send you spelunking through a multi-megabyte
# combined log to find out why. Prefers the worker's own last pass output
# (its own plain-language diagnosis of what's blocking it -- for Claude that
# means pulling .result out of the pass's JSON rather than dumping the raw
# blob) over the full transcript, falling back to tailing the transcript
# only when no pass ever completed (e.g. a hard CLI error, such as a usage
# limit, on the very first pass). Must run before die() tears down
# worktrees via the cleanup_worktrees EXIT trap, since .ralph-progress.md
# only exists inside the (disposable) worktree.
describe_task_failure() {
    local id="$1"
    local agent="${AGENT[$id]}"
    local wt="${WORKTREE_PATH[$id]:-}"
    local progress="$wt/.ralph-progress.md"
    local task_log last_pass

    # The combined log is named after whichever agent run_task_worker
    # started with, which can differ from AGENT[$id] (the FINAL agent) after
    # a RALPH_AGENT_FAILOVER mid-task switch -- try both possible names
    # rather than assuming the current agent's file is the right one.
    if [[ -f "$LOG_DIR/$id-codex.log" ]]; then
        task_log="$LOG_DIR/$id-codex.log"
    else
        task_log="$LOG_DIR/$id-claude.log"
    fi

    printf '\n\033[1m%s\033[0m (%s) -- full transcript: %s\n' "$id" "$agent" "$task_log"

    # By modification time, not filename version: pass numbering restarts at
    # 1 on every fresh run_task_worker() invocation (original dispatch, then
    # again on an orchestrator hand-back), so a higher-numbered file left
    # over from an earlier attempt under a larger RALPH_MAX_PASSES can still
    # be sitting in this same long-lived run directory -- sorting by name
    # would silently pick that stale file over the real latest one.
    # `|| true`: with no pass file at all (the very case the fallback below
    # exists for) ls fails, and under pipefail + set -e that would abort the
    # whole script silently in the middle of the failure report.
    last_pass="$(ls -t "$LOG_DIR/$id-$agent-pass-"* 2>/dev/null | head -n1 || true)"
    if [[ -n "$last_pass" ]]; then
        printf "  Worker's last reported message (%s):\n" "$last_pass"
        if [[ "$last_pass" == *.json ]]; then
            jq -r '.result // "(no result field in pass output)"' "$last_pass" 2>/dev/null | sed 's/^/    /'
        else
            sed 's/^/    /' "$last_pass"
        fi
    else
        printf '  No pass completed -- last 12 lines of %s:\n' "$task_log"
        tail -n 12 "$task_log" 2>/dev/null | sed 's/^/    /'
    fi

    if [[ -n "$wt" && -f "$progress" ]]; then
        printf '  .ralph-progress.md at time of failure (the worktree is removed once this run exits; its contents are saved for a resume):\n'
        sed 's/^/    /' "$progress"
    fi
}

# When a task fails (exhausted its Ralph loop, stalled, or hit a hard CLI
# error), hands it to the stronger orchestrator-tier agent directly in the
# SAME worktree the worker left behind -- carrying over whatever uncommitted
# progress plus the exact blocker described in .ralph-progress.md -- rather
# than writing the whole task off. Runs on the selected orchestrator, with the same
# credit-limit failover to the other provider used elsewhere
# (RALPH_AGENT_FAILOVER), for up to RALPH_TASK_REPAIR_ATTEMPTS attempts.
# `cycle` (default 1) is which repair+hand-back round this is for this task
# (see the caller's RALPH_TASK_REPAIR_CYCLES loop) -- passed through so the
# prompt can recognise "I already unblocked this once and the follow-up
# worker pass still didn't finish" as a signal to prefer
# STATUS: NEEDS_HUMAN_INPUT over declaring it UNBLOCKED again.
#
# The orchestrator's job here is narrower than the worker's: resolve the
# actual blocker (comprehensively -- not just one instance of a pattern
# that's still blocking the rest), not grind out the remaining acceptance
# criteria itself. So there are four possible outcomes, not two:
#   STATUS: DONE              -- it finished the whole task anyway. Commits
#                                 exactly like a normal worker pass; caller
#                                 integrates it. Returns 0.
#   STATUS: UNBLOCKED         -- the blocker is genuinely resolved but real
#                                 implementation work remains. Left
#                                 uncommitted, on purpose, for a fresh
#                                 cheap-tier worker pass to pick up next.
#                                 Returns 2.
#   STATUS: NEEDS_HUMAN_INPUT -- this isn't something more engineering can
#                                 resolve (an unreachable/ambiguous/
#                                 conflicting acceptance criterion, a scope
#                                 or product tradeoff, missing access it
#                                 can't obtain itself). Question (and
#                                 optionally a proposed task breakdown, see
#                                 below) copied to $RUN_DIR before the
#                                 worktree is cleaned up. Returns 3 -- the
#                                 run pauses on this task (see the
#                                 RALPH_TASK_REPAIR_ATTEMPTS docs above) but
#                                 keeps making progress on independent ones.
#   STATUS: CONTINUE          -- still stuck; retried up to
#                                 RALPH_TASK_REPAIR_ATTEMPTS before giving up.
#                                 Returns 1 once exhausted -- the task is then
#                                 genuinely failed and must be reported, not
#                                 silently retried forever.
repair_task() {
    local id="$1"
    local cycle="${2:-1}"
    local wt="${WORKTREE_PATH[$id]:-}"
    local task_json="$TASK_DIR/$id.json"
    local progress="$wt/.ralph-progress.md"
    local task_md="$wt/.ralph-task.md"
    local repair_prompt="$TASK_DIR/$id.repair-prompt.md"
    local repair_log="$LOG_DIR/$id-repair.log"
    local attempt_log="$LOG_DIR/$id-repair.last.log"
    local title agent attempt repair_out repeat_cycle_note human_guidance_note

    [[ -n "$wt" && -d "$wt" ]] || return 1

    title="$(jq -r '.title' "$task_json")"

    repeat_cycle_note=""
    if ((cycle > 1)); then
        repeat_cycle_note="

## This is repeat visit #$cycle to this task

You (or another orchestrator pass) already decided this was UNBLOCKED once, handed it to a fresh worker pass with a new pass budget, and that worker pass still didn't finish -- it's reporting the same kind of gap again below, not a new technical blocker. That's a strong signal this isn't actually a one-off blocker you can keep patching: lean towards STATUS: NEEDS_HUMAN_INPUT this time unless you can point to a genuinely new, specific, fixable blocker (not just \"needs more work\")."
    fi

    # A human may already have answered an earlier escalation of this task
    # (see finalize_human_input()). Without it here the orchestrator would be
    # deciding blind and could simply ask the same question again.
    human_guidance_note=""
    if [[ -f "$TASK_DIR/$id.human-guidance.md" ]]; then
        human_guidance_note="
## Guidance a human already gave on this task

$(cat "$TASK_DIR/$id.human-guidance.md")

Treat this as decided: do not ask the same question again."
    fi

    cat > "$repair_prompt" <<EOF
You are the orchestrator, stepping in on a Ralph-loop task that a worker got stuck on.

$(jq -r '"## Task: " + .title + "\n\n" + .description + "\n\n## Acceptance criteria\n" + (.acceptance_criteria | map("- " + .) | join("\n"))' "$task_json")

## Original implementation request

$USER_PROMPT

## What's already there

This worktree already contains the worker's (uncommitted) progress so far -- inspect it and the git diff/status before doing anything. Do not discard existing work unless it's actually wrong.

## What got the worker stuck

$(cat "$progress" 2>/dev/null || echo "(no .ralph-progress.md found)")
$repeat_cycle_note
$human_guidance_note

Rules:
- Diagnose and fix the actual blocker described above.
- If the blocker is a pattern repeated across multiple files or tests (e.g. a mocking approach, an API misuse), fix it comprehensively everywhere it currently blocks progress. Do not stop after patching a single occurrence and call it unblocked while the same wall still blocks the rest.
- Once the blocker is genuinely resolved, stop there -- do not go on to implement the remaining acceptance criteria yourself. Your job is to make the remaining work routine for a follow-up pass, not to do that work.
- Do not commit, push, merge, rebase or modify git remotes. The orchestrator (this script) owns integration.
- If -- and only if -- this genuinely cannot be resolved through more engineering (an acceptance criterion that's unreachable or contradicts another, a scope/product tradeoff, missing access/credentials you have no way to obtain), stop and ask a human rather than guessing or quietly lowering the bar. Do not use this for ordinary technical difficulty; that's still your job to solve or leave as STATUS: CONTINUE.

At the END, overwrite .ralph-progress.md in exactly ONE of these four shapes:

STATUS: DONE
SUMMARY: <brief summary of implementation>
TESTS: <commands run and results>
REMAINING: none

Use STATUS: DONE only if every acceptance criterion is implemented and the task is genuinely ready to integrate.

STATUS: UNBLOCKED
SUMMARY: <the blocker you fixed, and how you confirmed it is actually fixed -- not just no longer failing on the first occurrence>
TESTS: <commands run and results>
REMAINING: <the routine work still needed now that the blocker is resolved>

Use STATUS: UNBLOCKED once the actual blocker is resolved but real implementation work still remains -- a fresh worker pass will continue from here next.

STATUS: NEEDS_HUMAN_INPUT
SUMMARY: <what's been tried and confirmed, and exactly why it cannot proceed without a decision>
QUESTION: <the specific question(s) a human needs to answer>
OPTIONS: <the realistic options as you see them, with a recommendation if you have one>

Use STATUS: NEEDS_HUMAN_INPUT only for a genuine decision, per the rule above. When you use it, you may ALSO write a file named .ralph-proposed-tasks.json in this worktree: a JSON array of candidate follow-up tasks for a human to review, in this exact shape: [{"id": "H01", "title": "...", "description": "...", "acceptance_criteria": ["..."], "dependencies": []}]. Task ids must start with "H" followed by digits and must not repeat. Only propose tasks if you have a genuinely useful concrete breakdown in mind; it's fine to ask the question with no proposal.

STATUS: CONTINUE
SUMMARY: <what this pass completed>
TESTS: <commands run and results>
REMAINING: <specific next actions, including what's actually blocking>

Use STATUS: CONTINUE only if you have NOT resolved the blocker yet and it doesn't call for STATUS: NEEDS_HUMAN_INPUT either.
EOF

    : > "$repair_log"
    attempt=1
    while ((attempt <= TASK_REPAIR_ATTEMPTS)); do
        printf '\n===== REPAIR ATTEMPT %d/%d (%s) =====\n' "$attempt" "$TASK_REPAIR_ATTEMPTS" "$ORCHESTRATOR" >> "$repair_log"

        repair_out="$LOG_DIR/$id-repair-attempt-$attempt.txt"
        if ! orch_exec work "$wt" "$repair_prompt" "$repair_out" "" "$attempt_log" "$TASK_DIR/$id.repair"; then
            cat "$attempt_log" >> "$repair_log" 2>/dev/null || true
            warn "$id repair attempt $attempt ($ORCH_LAST_AGENT) failed to run; see $repair_log"
            ((attempt+=1))
            continue
        fi
        cat "$attempt_log" >> "$repair_log" 2>/dev/null || true
        cat "$repair_out" >> "$repair_log" 2>/dev/null || true
        agent="$ORCH_LAST_AGENT"

        # repair_task runs synchronously (not backgrounded like
        # run_task_worker), so updating AGENT[$id] directly below is safe and
        # keeps assignments.tsv/cross-reference attribution accurate.
        if grep -qx 'STATUS: DONE' "$progress"; then
            rm -f "$task_md" "$progress"
            commit_task_work "$id" "$wt" "$repair_log" || return 1
            AGENT["$id"]="$agent"
            return 0
        elif grep -qx 'STATUS: UNBLOCKED' "$progress"; then
            # Deliberately left uncommitted and progress.md left as-is (not
            # reset) -- run_task_worker() only seeds the placeholder when no
            # progress file exists yet, so the hand-back worker's first pass
            # reads exactly what the orchestrator fixed and what's left.
            # AGENT[$id] is deliberately NOT switched to the repairing
            # provider here: the hand-back goes to the provider the task
            # already had, keeping the Codex/Claude split the scheduler
            # chose instead of drifting every repaired task onto Codex.
            return 2
        elif grep -qx 'STATUS: NEEDS_HUMAN_INPUT' "$progress"; then
            # The worktree is disposable (removed by cleanup_worktrees on
            # exit), so copy the question -- and any proposed task
            # breakdown -- into $RUN_DIR where it'll actually survive for a
            # human to read and, eventually, RALPH_RESUME past. If this task
            # was already escalated once before (e.g. retried and got stuck
            # again on something different), back up the previous question/
            # proposal first rather than silently losing it.
            backup_if_exists "$RUN_DIR/$id.question.md"
            cp "$progress" "$RUN_DIR/$id.question.md"
            if [[ -f "$wt/.ralph-proposed-tasks.json" ]] && jq -e 'type == "array"' "$wt/.ralph-proposed-tasks.json" >/dev/null 2>&1; then
                backup_if_exists "$RUN_DIR/$id.proposed-tasks.json"
                cp "$wt/.ralph-proposed-tasks.json" "$RUN_DIR/$id.proposed-tasks.json"
            fi
            AGENT["$id"]="$agent"
            return 3
        fi

        ((attempt+=1))
    done

    return 1
}

# Prints a compact diagnosis of why orchestrator repair itself couldn't
# resolve a task, mirroring describe_task_failure() but pointed at the
# repair attempt(s) instead of the original worker pass(es) -- so a task
# that fails even after repair is reported just as clearly as one that never
# reached repair at all, per the "report back and exit" requirement below.
describe_repair_failure() {
    local id="$1"
    local repair_log="$LOG_DIR/$id-repair.log"
    local last_attempt

    printf '\n\033[1m%s\033[0m -- orchestrator could not resolve it either; full repair transcript: %s\n' "$id" "$repair_log"

    # See describe_task_failure()'s matching comment: by modification time,
    # not filename version, since repair can also be re-entered across
    # resumes and a stale higher-numbered attempt file could otherwise win.
    last_attempt="$(ls -t "$LOG_DIR/$id-repair-"*"attempt-"* 2>/dev/null | head -n1 || true)"
    if [[ -n "$last_attempt" ]]; then
        printf "  Orchestrator's last reported message (%s):\n" "$last_attempt"
        if [[ "$last_attempt" == *.json ]]; then
            jq -r '.result // "(no result field in pass output)"' "$last_attempt" 2>/dev/null | sed 's/^/    /'
        else
            sed 's/^/    /' "$last_attempt"
        fi
    fi
}

# Task-scheduling helpers driving the dependency-wave loop below: is every
# task done, how many are still pending, and is a given task's dependency
# list fully satisfied (i.e. ready to run this wave).
all_done() {
    local id
    for id in "${TASK_IDS[@]}"; do
        [[ "${STATUS[$id]}" == "done" ]] || return 1
    done
    return 0
}

pending_count() {
    local n=0 id
    for id in "${TASK_IDS[@]}"; do
        [[ "${STATUS[$id]}" == "pending" ]] && ((n+=1))
    done
    printf '%d\n' "$n"
}

task_ready() {
    local id="$1"
    local dep
    while IFS= read -r dep; do
        [[ -z "$dep" ]] && continue
        [[ "${STATUS[$dep]:-missing}" == "done" ]] || return 1
    done < <(jq -r --arg id "$id" '.tasks[] | select(.id == $id) | .dependencies[]?' "$PLAN_JSON")
    return 0
}

# Runs one orchestrator-tier pass turning a human's free-text answer (plus
# the original question and any proposed tasks) into ONE final, structured
# decision: either a finalized task breakdown to merge into the live plan,
# or direct guidance for $id to continue with on its next attempt. Schema-
# forced and read-only (like the planner), not "write your own output file",
# so there's no risk of the decision pass touching the actual repository
# while it's just deciding. Fails over to the other provider on a credit limit via
# orch_exec(), like every other orchestrator pass. Writes
# $TASK_DIR/$id.finalize-result.json; returns 1 if neither the orchestrator nor its
# Claude fallback produce a usable decision.
finalize_human_input() {
    local id="$1"
    local task_json="$TASK_DIR/$id.json"
    local question_file="$RUN_DIR/$id.question.md"
    local answer_file="$RUN_DIR/$id.human-answer.md"
    local proposed_file="$RUN_DIR/$id.proposed-tasks.json"
    local finalize_prompt="$TASK_DIR/$id.finalize-prompt.md"
    local finalize_schema="$TASK_DIR/$id.finalize-schema.json"
    local finalize_result="$TASK_DIR/$id.finalize-result.json"
    local finalize_log="$LOG_DIR/$id-finalize.log"

    # Every property is listed in "required": Codex's structured output
    # rejects a schema with optional properties outright (HTTP 400,
    # invalid_json_schema), so the unused one is returned empty instead.
    cat > "$finalize_schema" <<'JSON'
{
  "$schema": "https://json-schema.org/draft/2020-12/schema",
  "type": "object",
  "additionalProperties": false,
  "properties": {
    "decision": { "type": "string", "enum": ["new_tasks", "guidance"] },
    "final_tasks": {
      "type": "array",
      "items": {
        "type": "object",
        "additionalProperties": false,
        "properties": {
          "id": { "type": "string", "pattern": "^H[0-9]{2,}$" },
          "title": { "type": "string", "minLength": 1 },
          "description": { "type": "string", "minLength": 1 },
          "acceptance_criteria": {
            "type": "array",
            "minItems": 1,
            "items": { "type": "string", "minLength": 1 }
          },
          "dependencies": {
            "type": "array",
            "items": { "type": "string" }
          }
        },
        "required": ["id", "title", "description", "acceptance_criteria", "dependencies"]
      }
    },
    "guidance": { "type": "string" }
  },
  "required": ["decision", "final_tasks", "guidance"]
}
JSON

    cat > "$finalize_prompt" <<EOF
A worker got stuck on a Ralph-loop task and the orchestrator escalated it to a human. The human has now answered. Turn that into a final, actionable decision. Do not implement anything yourself -- this is a planning decision, not an implementation pass.

$(jq -r '"## Task: " + .title + "\n\n" + .description + "\n\n## Acceptance criteria\n" + (.acceptance_criteria | map("- " + .) | join("\n"))' "$task_json")

## The question that was asked

$(cat "$question_file" 2>/dev/null)

$(if [[ -f "$proposed_file" ]]; then printf '## The follow-up tasks proposed alongside it\n\n%s\n' "$(cat "$proposed_file")"; fi)

## The human's answer

$(cat "$answer_file" 2>/dev/null)

Decide exactly one of:
- "new_tasks": the answer means new follow-up tasks should be created (accepting the proposal above as-is, a modified version, or a different breakdown entirely). Put them in "final_tasks" and set "guidance" to an empty string. Task ids must start with "H" followed by at least two digits, must not repeat, and must not collide with any existing task id ($(jq -r '[.tasks[].id] | join(", ")' "$PLAN_JSON")). A new task may depend on other new tasks or on existing tasks, but never on $id itself: $id is retried automatically once every new task is done.
- "guidance": the answer means task $id itself should simply continue with new direction and no new tasks are needed. Put it in "guidance" and set "final_tasks" to an empty array. Make the guidance concrete enough that a fresh worker picking up the task next knows exactly what changed.

Return ONLY data matching the supplied JSON schema.
EOF

    if ! orch_exec read "$REPO_ROOT" "$finalize_prompt" "$finalize_result" "$finalize_schema" "$finalize_log" "$TASK_DIR/$id.finalize"; then
        warn "$id: orchestrator finalize pass failed; see $finalize_log"
        return 1
    fi

    jq -e '.decision' "$finalize_result" >/dev/null 2>&1
}

# Merges a validated array of new tasks into the live plan: appended to
# PLAN_JSON's .tasks, appended to TASK_IDS with STATUS=pending, and wired as
# a dependency of the task that raised the escalation so it's retried once
# they're all done. Caller has already confirmed this with the human.
# origin_id may be empty (validation rework tasks belong to no paused task),
# in which case nothing is rewired or reset.
merge_new_tasks() {
    local origin_id="$1"
    local new_tasks_file="$2"
    local new_id

    jq --arg id "$origin_id" --slurpfile new "$new_tasks_file" '
        .tasks += $new[0]
        | .tasks |= map(if .id == $id then .dependencies += [$new[0][].id] else . end)
    ' "$PLAN_JSON" > "$PLAN_JSON.tmp" && mv "$PLAN_JSON.tmp" "$PLAN_JSON"

    while IFS= read -r new_id; do
        [[ -z "$new_id" ]] && continue
        TASK_IDS+=("$new_id")
        STATUS["$new_id"]="pending"
    done < <(jq -r '.[].id' "$new_tasks_file")

    [[ -z "$origin_id" ]] || STATUS["$origin_id"]="pending"
}

# Called once a human's answer has actually been turned into a decision:
# archives $id.human-answer.md to the next .bak-N and removes the original.
# Removing it matters -- if the task is escalated again later with a NEW
# question, an answer file still sitting there would be consumed on the next
# resume as if it answered that new question.
consume_human_answer() {
    local id="$1"
    backup_if_exists "$RUN_DIR/$id.human-answer.md"
    rm -f "$RUN_DIR/$id.human-answer.md"
}

# Resolve any "needs_input" task whose $id.human-answer.md has appeared
# since it was paused -- turning it into either merged follow-up tasks (new
# tasks flow through the exact same confirmation gate as the initial plan,
# honouring RALPH_AUTO_YES) or direct guidance folded into a retry. A task
# with no answer yet is left alone: still "needs_input", so task_ready()
# never selects it and independent work keeps moving regardless.
if [[ -n "$RESUME_RUN_DIR" ]]; then
    for id in "${TASK_IDS[@]}"; do
        [[ "${STATUS[$id]}" == "needs_input" ]] || continue
        [[ -f "$RUN_DIR/$id.human-answer.md" ]] || continue

        log "Resolving human input for $id"
        if ! finalize_human_input "$id"; then
            warn "$id: could not turn your answer into a decision; it remains awaiting input"
            continue
        fi

        FINALIZE_DECISION="$(jq -r '.decision' "$TASK_DIR/$id.finalize-result.json")"
        case "$FINALIZE_DECISION" in
            new_tasks)
                if ! jq -e '.final_tasks | type == "array" and length > 0' "$TASK_DIR/$id.finalize-result.json" >/dev/null 2>&1; then
                    warn "$id: finalize pass said new_tasks but produced none; it remains awaiting input"
                    continue
                fi
                jq '.final_tasks' "$TASK_DIR/$id.finalize-result.json" > "$TASK_DIR/$id.final-tasks.json"

                mapfile -t NEW_IDS < <(jq -r '.[].id' "$TASK_DIR/$id.final-tasks.json")
                mapfile -t EXISTING_IDS < <(jq -r '.tasks[].id' "$PLAN_JSON")
                COLLISION=0
                for new_id in "${NEW_IDS[@]}"; do
                    for existing_id in "${EXISTING_IDS[@]}"; do
                        [[ "$new_id" == "$existing_id" ]] && COLLISION=1
                    done
                done
                if ((COLLISION)); then
                    warn "$id: proposed task id(s) collide with existing tasks; it remains awaiting input"
                    continue
                fi

                # The Claude fallback isn't schema-forced, and neither
                # provider is stopped from inventing a dependency, so check
                # the shape here: a task depending on an unknown id (or on
                # $id itself, which waits on these very tasks) could never
                # become ready and would deadlock the run.
                if ! jq -e 'all(.[]; (.id | type == "string" and test("^H[0-9]+$")) and (.title | type == "string") and (.description | type == "string") and (.acceptance_criteria | type == "array") and (.dependencies | type == "array"))' \
                    "$TASK_DIR/$id.final-tasks.json" >/dev/null 2>&1; then
                    warn "$id: finalize pass produced malformed follow-up tasks (see $TASK_DIR/$id.final-tasks.json); it remains awaiting input"
                    continue
                fi
                BAD_NEW_TASKS="$(jq -r --arg origin "$id" --slurpfile plan "$PLAN_JSON" '
                    ([$plan[0].tasks[].id] + [.[].id]) as $known
                    | ([.[].id] | group_by(.)[] | select(length > 1) | "duplicate id \(.[0])"),
                      (.[] | .id as $tid | .dependencies[]
                        | select(. == $origin or . == $tid or ((. as $d | $known | index($d)) == null))
                        | "\($tid) depends on \(.)")
                ' "$TASK_DIR/$id.final-tasks.json")"
                if [[ -n "$BAD_NEW_TASKS" ]]; then
                    warn "$id: follow-up tasks are not schedulable (${BAD_NEW_TASKS//$'\n'/; }); it remains awaiting input"
                    continue
                fi

                printf '\n\033[1mFollow-up tasks for %s\033[0m\n' "$id"
                jq -r '
                  .[] |
                  "\(.id)  \(.title)" +
                  "\n    Depends: " + (if (.dependencies | length) == 0 then "none" else (.dependencies | join(", ")) end) +
                  "\n    \(.description)" +
                  "\n" + (.acceptance_criteria | map("      - " + .) | join("\n")) + "\n"
                ' "$TASK_DIR/$id.final-tasks.json"

                if [[ "$AUTO_YES" != "1" ]]; then
                    read -r -p "Spawn workers for these new tasks? [Y/n] " answer || answer="n"
                    case "${answer:-y}" in
                        y|Y|yes|YES) ;;
                        *) log "Declined -- $id remains awaiting input"; continue ;;
                    esac
                fi

                merge_new_tasks "$id" "$TASK_DIR/$id.final-tasks.json"
                # $id is retried once the new tasks are done; give that retry
                # (and any later repair pass) the decision it was waiting on.
                {
                    printf 'This task was escalated to a human, and follow-up tasks %s were created from their answer. Those are integrated before this attempt starts, so build on them.\n\n' "${NEW_IDS[*]}"
                    printf 'The question that was asked:\n\n'
                    cat "$RUN_DIR/$id.question.md" 2>/dev/null || true
                    printf '\nThe answer:\n\n'
                    cat "$RUN_DIR/$id.human-answer.md"
                } > "$TASK_DIR/$id.human-guidance.md"
                consume_human_answer "$id"
                ok "$id: merged ${#NEW_IDS[@]} new task(s), reset to pending"
                ;;
            guidance)
                if ! jq -e '.guidance | type == "string" and length > 0' "$TASK_DIR/$id.finalize-result.json" >/dev/null 2>&1; then
                    warn "$id: finalize pass said guidance but produced none; it remains awaiting input"
                    continue
                fi
                jq -r '.guidance' "$TASK_DIR/$id.finalize-result.json" > "$TASK_DIR/$id.human-guidance.md"
                consume_human_answer "$id"
                STATUS["$id"]="pending"
                ok "$id: resuming with your guidance folded in"
                ;;
            *)
                warn "$id: finalize pass returned an unrecognized decision; it remains awaiting input"
                ;;
        esac
    done
    save_state
fi

# Main scheduling loop: each iteration is one "wave" that runs every
# currently-ready task (up to MAX_WORKERS in parallel) in its own worktree,
# waits for all of them, then integrates and marks them done before the next
# wave picks up newly-unblocked tasks.
# Wrapped in a function because it runs more than once per invocation: again
# after each batch of validation rework tasks is queued (see the main loop at
# the bottom). Returns once every task is done; pauses or dies otherwise.
WAVE=0
run_waves() {
    while ! all_done; do
        ((WAVE+=1))
        READY=()

        for id in "${TASK_IDS[@]}"; do
            if [[ "${STATUS[$id]}" == "pending" ]] && task_ready "$id"; then
                READY+=("$id")
            fi
        done

        if ((${#READY[@]} == 0)); then
            NEEDS_INPUT_IDS=()
            for id in "${TASK_IDS[@]}"; do
                [[ "${STATUS[$id]}" == "needs_input" ]] && NEEDS_INPUT_IDS+=("$id")
            done
            if ((${#NEEDS_INPUT_IDS[@]} > 0)); then
                printf '\n\033[1mAwaiting your input\033[0m\n'
                for id in "${NEEDS_INPUT_IDS[@]}"; do
                    printf '  %-4s see %s\n' "$id" "$RUN_DIR/$id.question.md"
                    [[ -f "$RUN_DIR/$id.proposed-tasks.json" ]] && printf '       proposed follow-up tasks: %s\n' "$RUN_DIR/$id.proposed-tasks.json"
                done
                pause_for_input "Task(s) ${NEEDS_INPUT_IDS[*]} need your input before this run can continue (nothing failed -- everything else runnable has already been done). Answer in $RUN_DIR/<id>.human-answer.md for each, then RALPH_RESUME=$RUN_DIR to continue."
            fi
            die "No runnable task remains but $(pending_count) tasks are pending. Dependency cycle or failed prerequisite."
        fi

        BATCH=("${READY[@]:0:MAX_WORKERS}")
        printf '\n\033[1mWave %d\033[0m\n' "$WAVE"

        declare -A ID_TO_PID=()

        for id in "${BATCH[@]}"; do
            make_task_file "$id"

            # Alternate agents across the run so ready tasks are balanced
            # between Codex and Claude rather than one provider doing everything.
            if ((AGENT_COUNTER % 2 == 0)); then
                agent="codex"
            else
                agent="claude"
            fi
            ((AGENT_COUNTER+=1))

            safe_id="$(printf '%s' "$id" | tr -cs 'A-Za-z0-9._-' '-')"
            branch="${INTEGRATION_BRANCH}-${safe_id}"
            wt="$WORKTREE_DIR/$safe_id"

            AGENT["$id"]="$agent"
            TASK_BRANCH["$id"]="$branch"
            WORKTREE_PATH["$id"]="$wt"
            STATUS["$id"]="running"

            git worktree add -q -b "$branch" "$wt" "$INTEGRATION_BRANCH"
            restore_task_wip "$id" "$wt"

            printf '  %-4s %-6s %s\n' "$id" "$agent" "$(jq -r '.title' "$TASK_DIR/$id.json")"

            # Launch the worker in the background so this wave's tasks run
            # concurrently; PIDs are collected below so we can wait on each.
            run_task_worker "$id" "$agent" "$wt" "$branch" &
            ID_TO_PID["$id"]=$!
        done
        save_state

        FAILED=0
        for id in "${BATCH[@]}"; do
            pid="${ID_TO_PID[$id]}"
            result=0
            wait "$pid" || result=$?

            # run_task_worker runs in a background subshell, so a mid-task
            # failover (agent switched due to a credit/usage limit) can't update
            # this parent shell's AGENT array directly; it's relayed via a file.
            if [[ -f "$TASK_DIR/$id.final-agent" ]]; then
                AGENT["$id"]="$(cat "$TASK_DIR/$id.final-agent")"
            fi

            if ((result == 0)); then
                STATUS["$id"]="implemented"
                ok "$id ${AGENT[$id]} worker completed"
            else
                STATUS["$id"]="failed"
                FAILED=1
                warn "$id ${AGENT[$id]} worker failed"
            fi
        done
        save_state

        if ((FAILED)); then
            printf '\n\033[1mFailure details\033[0m\n'
            for id in "${BATCH[@]}"; do
                [[ "${STATUS[$id]}" == "failed" ]] && describe_task_failure "$id"
            done

            if ((TASK_REPAIR_ATTEMPTS > 0)); then
                printf '\n\033[1mOrchestrator repair\033[0m\n'
                for id in "${BATCH[@]}"; do
                    [[ "${STATUS[$id]}" == "failed" ]] || continue

                    # A failed hand-back (the worker still couldn't finish even
                    # after the orchestrator unblocked it) goes back to the
                    # orchestrator for another look rather than being treated as
                    # terminal -- with richer context each time (see repair_task's
                    # cycle>1 nudge), that's often exactly the signal it needs to
                    # recognise a NEEDS_HUMAN_INPUT situation instead of
                    # declaring UNBLOCKED again and looping on the same gap.
                    # Bounded by RALPH_TASK_REPAIR_CYCLES so it can't loop forever.
                    REPAIR_CYCLE=1
                    while ((REPAIR_CYCLE <= TASK_REPAIR_CYCLES)); do
                        printf '  %-4s attempting repair (cycle %d/%d, up to %d attempt(s))...\n' \
                            "$id" "$REPAIR_CYCLE" "$TASK_REPAIR_CYCLES" "$TASK_REPAIR_ATTEMPTS"

                        REPAIR_RESULT=0
                        repair_task "$id" "$REPAIR_CYCLE" || REPAIR_RESULT=$?

                        if ((REPAIR_RESULT == 0)); then
                            STATUS["$id"]="implemented"
                            ok "$id repaired by the orchestrator"
                            break
                        elif ((REPAIR_RESULT == 2)); then
                            # UNBLOCKED: the orchestrator resolved the actual
                            # blocker but deliberately left the remaining
                            # (now-routine) work for a fresh cheap-tier worker
                            # pass, in the same worktree, with a new
                            # RALPH_MAX_PASSES budget -- rather than grinding it
                            # out itself.
                            ok "$id unblocked by the orchestrator; handing back to a fresh ${AGENT[$id]} worker pass"
                            rm -f "$TASK_DIR/$id.final-agent"
                            if run_task_worker "$id" "${AGENT[$id]}" "${WORKTREE_PATH[$id]}" "${TASK_BRANCH[$id]}"; then
                                [[ -f "$TASK_DIR/$id.final-agent" ]] && AGENT["$id"]="$(cat "$TASK_DIR/$id.final-agent")"
                                STATUS["$id"]="implemented"
                                ok "$id ${AGENT[$id]} worker completed after orchestrator hand-back"
                                break
                            fi
                            [[ -f "$TASK_DIR/$id.final-agent" ]] && AGENT["$id"]="$(cat "$TASK_DIR/$id.final-agent")"
                            warn "$id ${AGENT[$id]} worker failed again even after orchestrator hand-back"
                            describe_task_failure "$id"
                            STATUS["$id"]="failed"
                        elif ((REPAIR_RESULT == 3)); then
                            # NEEDS_HUMAN_INPUT: not a failure -- deliberately left
                            # pending your decision rather than either giving up or
                            # guessing. task_ready()/all_done() never select a
                            # "needs_input" task, so independent work in this and
                            # later waves keeps moving; the run only stops once
                            # nothing else is left to schedule (see the
                            # "Awaiting your input" check above).
                            STATUS["$id"]="needs_input"
                            printf '\n\033[1;36m[input]\033[0m %s needs your input -- see %s\n' "$id" "$RUN_DIR/$id.question.md"
                            cat "$RUN_DIR/$id.question.md" | sed 's/^/    /'
                            if [[ -f "$RUN_DIR/$id.proposed-tasks.json" ]]; then
                                printf '  Proposed follow-up tasks (%s):\n' "$RUN_DIR/$id.proposed-tasks.json"
                                jq -r '.[] | "    - \(.id): \(.title)"' "$RUN_DIR/$id.proposed-tasks.json" 2>/dev/null
                            fi
                            break
                        else
                            # Exhausted RALPH_TASK_REPAIR_ATTEMPTS this cycle
                            # without resolving it at all.
                            warn "$id could not be repaired by the orchestrator (cycle $REPAIR_CYCLE/$TASK_REPAIR_CYCLES)"
                            describe_repair_failure "$id"
                            STATUS["$id"]="failed"
                        fi

                        ((REPAIR_CYCLE+=1))
                    done
                    # Falls out of the loop still "failed" only once
                    # RALPH_TASK_REPAIR_CYCLES is exhausted -- report clearly and
                    # let this fall through to the die() below rather than
                    # retrying indefinitely.
                done
                save_state
            fi
        fi

        # Serial integration is intentional: all tasks in this wave started from the
        # same integration HEAD, so independent results are cherry-picked one by one.
        # Skips anything still "failed" (unrepaired) -- integrate everything that IS
        # ready rather than throwing away already-good sibling work in this wave.
        for id in "${BATCH[@]}"; do
            [[ "${STATUS[$id]}" == "implemented" ]] || continue

            commit="$(cat "$TASK_DIR/$id.worker-commit")"
            WORKER_COMMIT["$id"]="$commit"

            if ! integrate_task "$id" "$commit"; then
                STATUS["$id"]="failed"
                die "Could not integrate $id. See $LOG_DIR/$id-cherry-pick.err"
            fi

            integrated="$(cat "$TASK_DIR/$id.integrated-commit")"
            INTEGRATED_COMMIT["$id"]="$integrated"
            STATUS["$id"]="done"
            git update-ref -d "$(task_wip_ref "$id")" >/dev/null 2>&1 || true
            printf '%s\t%s\t%s\t%s\n' "$id" "${AGENT[$id]}" "$commit" "$integrated" >> "$ASSIGNMENTS"
            ok "$id integrated as ${integrated:0:12}"

            if [[ "$KEEP_WORKTREES" != "1" ]]; then
                git worktree remove --force "${WORKTREE_PATH[$id]}" >/dev/null 2>&1 || true
                git branch -D "${TASK_BRANCH[$id]}" >/dev/null 2>&1 || true
            fi
        done
        save_state

        STILL_FAILED_IDS=()
        for id in "${BATCH[@]}"; do
            [[ "${STATUS[$id]}" == "failed" ]] && STILL_FAILED_IDS+=("$id")
        done
        if ((${#STILL_FAILED_IDS[@]} > 0)); then
            REPAIR_SUFFIX=""
            ((TASK_REPAIR_ATTEMPTS > 0)) && REPAIR_SUFFIX=" even after orchestrator repair"
            die "Task(s) ${STILL_FAILED_IDS[*]} failed${REPAIR_SUFFIX}. Logs and worktrees are under $RUN_DIR. Fix the underlying issue, then RALPH_RESUME=$RUN_DIR to retry the failed/unfinished tasks without redoing what already integrated."
        fi
    done
}

# JSON schema forced onto the final validation pass: a PASS/WARN/FAIL
# verdict, a summary, the checks it ran, and any issues found.
cat > "$VALIDATION_SCHEMA" <<'JSON'
{
  "$schema": "https://json-schema.org/draft/2020-12/schema",
  "type": "object",
  "additionalProperties": false,
  "properties": {
    "verdict": { "type": "string", "enum": ["PASS", "WARN", "FAIL"] },
    "summary": { "type": "string", "minLength": 1 },
    "tests_run": {
      "type": "array",
      "items": { "type": "string" }
    },
    "issues": {
      "type": "array",
      "items": {
        "type": "object",
        "additionalProperties": false,
        "properties": {
          "severity": { "type": "string", "enum": ["critical", "high", "medium", "low"] },
          "task_id": { "type": ["string", "null"] },
          "description": { "type": "string" },
          "suggested_fix": { "type": "string" }
        },
        "required": ["severity", "task_id", "description", "suggested_fix"]
      }
    }
  },
  "required": ["verdict", "summary", "tests_run", "issues"]
}
JSON

cat > "$VALIDATION_PROMPT" <<EOF
You are the final independent validator for an autonomous implementation.

Base commit: $BASE_COMMIT
Integration branch: $INTEGRATION_BRANCH
Task plan: $PLAN_JSON

Original request:
---
$USER_PROMPT
---

Review the COMPLETE change from $BASE_COMMIT..HEAD against the original request and every task acceptance criterion.
Inspect the actual repository and diff. Run relevant tests, linters, builds and type checks where practical.
Do not intentionally change the implementation. This is a validation pass, not an implementation pass.

Verdict rules:
- PASS: implementation satisfies the request with no material issues found.
- WARN: broadly correct but there are non-blocking concerns worth human attention.
- FAIL: acceptance criteria are unmet, tests materially fail or there is a significant correctness/regression issue.

Return only data matching the supplied JSON schema.
EOF

# Independent whole-repo validation pass, run in workspace-write mode so
# the orchestrator can execute tests/builds (but is not meant to change the implementation).
# Sets VERDICT. Runs again after each validation rework cycle, so the previous
# cycle's validation.json is backed up rather than overwritten.
run_validation() {
    backup_if_exists "$VALIDATION_JSON"
    rm -f "$VALIDATION_JSON"

    printf '\n\033[1mValidation (%s)\033[0m\n' "$ORCHESTRATOR"
    if ! orch_exec work "$INTEGRATION_WT" "$VALIDATION_PROMPT" "$VALIDATION_JSON" "$VALIDATION_SCHEMA" "$LOG_DIR/validator.log" "$RUN_DIR/validation"; then
        cat "$LOG_DIR/validator.log" >&2
        die "Validation pass failed (orchestrator: $ORCHESTRATOR, last tried: $ORCH_LAST_AGENT)"
    fi

    # Validation can use workspace-write so builds/tests can create artifacts. Throw
    # away anything the validator itself changed in this disposable worktree.
    git -C "$INTEGRATION_WT" reset --hard HEAD >/dev/null
    git -C "$INTEGRATION_WT" clean -fd >/dev/null

    jq -e '.verdict and .summary and .issues' "$VALIDATION_JSON" >/dev/null || die "Validator returned invalid JSON"

    VERDICT="$(jq -r '.verdict' "$VALIDATION_JSON")"
    printf 'Verdict: %s\n' "$VERDICT"
    printf '%s\n' "$(jq -r '.summary' "$VALIDATION_JSON")"

    if [[ "$(jq '.tests_run | length' "$VALIDATION_JSON")" -gt 0 ]]; then
        printf '\nTests/checks:\n'
        jq -r '.tests_run[] | "  - " + .' "$VALIDATION_JSON"
    fi

    if [[ "$(jq '.issues | length' "$VALIDATION_JSON")" -gt 0 ]]; then
        printf '\nIssues:\n'
        jq -r '.issues[] | "  [\(.severity)] " + (if .task_id then "\(.task_id): " else "" end) + .description + "\n      Fix: " + .suggested_fix' "$VALIDATION_JSON"
    fi
}

# Turns a FAIL verdict's issues into rework tasks and merges them into the
# live plan, so a failed validation feeds back into the worker/verify/
# repair/human-input loop instead of being a dead end (previously the run
# just printed the verdict and stopped, and resuming it could only
# re-validate, since every task was already "done"). Deterministic -- no
# extra agent pass: one task per blamed task id (issues with no/unknown task
# id share one general task, which runs after the others), carrying the
# validator's findings plus the blamed task's original acceptance criteria,
# and keeping the blamed tasks' dependency order. Ids continue V01, V02, ...
# Low-severity issues alone don't justify a rework task and are left in the
# report. Returns 1 if there is nothing to queue or the human declines.
queue_validation_rework() {
    local rework_file="$RUN_DIR/validation-rework.json"
    local next_n count answer

    next_n="$(jq -r '[.tasks[].id | select(test("^V[0-9]+$")) | ltrimstr("V") | tonumber] | (max // 0) + 1' "$PLAN_JSON")"

    backup_if_exists "$rework_file"
    jq -n --slurpfile plan "$PLAN_JSON" --slurpfile val "$VALIDATION_JSON" --argjson start "$next_n" '
        ($plan[0].tasks | map({key: .id, value: .}) | from_entries) as $by_id
        | $val[0].summary as $summary
        | [ $val[0].issues[]
            | select(.severity != "low")
            | .task_id = (if (.task_id != null and $by_id[.task_id] != null) then .task_id else "" end) ]
        | group_by(.task_id)
        | (map(select(.[0].task_id != "")) + map(select(.[0].task_id == ""))) as $groups
        | ([ range(0; $groups | length) as $i
             | { key: $groups[$i][0].task_id,
                 value: ("V" + (($start + $i) | tostring | if length < 2 then "0" + . else . end)) } ]
           | from_entries) as $vid
        | [ $groups[]
            | . as $g
            | $g[0].task_id as $tid
            | $by_id[$tid] as $orig
            | { id: $vid[$tid],
                title: (if $tid == "" then "Resolve final validation findings"
                        else "Rework \($tid): resolve final validation findings" end),
                description: (
                    "The final validation pass over the complete integrated implementation returned FAIL. "
                    + (if $tid == "" then "This task resolves the findings that were not attributed to a single task"
                       else "This task resolves the findings attributed to task \($tid) (\($orig.title))" end)
                    + ", working on top of everything already integrated. Fix the actual problems; do not weaken tests, thresholds or checks to make a finding disappear."
                    + "\n\nValidator summary: " + $summary
                    + "\n\nFindings to resolve:\n"
                    + ([ $g[] | "- [\(.severity)] \(.description)\n  Suggested fix: \(.suggested_fix)" ] | join("\n"))
                    + (if $orig then "\n\nOriginal description of \($tid), for context:\n" + $orig.description else "" end)
                ),
                acceptance_criteria: (
                    [ $g[] | "Validation finding is resolved: " + .description ]
                    + (if $orig then [ $orig.acceptance_criteria[] | "Still holds on the integrated code (from \($tid)): " + . ] else [] end)
                ),
                dependencies: (
                    if $tid == "" then [ $vid | to_entries[] | select(.key != "") | .value ]
                    else [ $orig.dependencies[]? | $vid[.] // empty ] end
                )
              } ]
    ' > "$rework_file"

    count="$(jq 'length' "$rework_file")"
    if ((count == 0)); then
        log "Validation failed without any medium-or-higher issue to turn into a rework task"
        return 1
    fi

    printf '\n\033[1mRework tasks from the failed validation\033[0m\n'
    jq -r '
      .[] |
      "\(.id)  \(.title)" +
      "\n    Depends: " + (if (.dependencies | length) == 0 then "none" else (.dependencies | join(", ")) end) +
      "\n" + (.acceptance_criteria | map("      - " + .) | join("\n")) + "\n"
    ' "$rework_file"

    if [[ "$AUTO_YES" != "1" ]]; then
        read -r -p "Validation failed. Spawn workers for these $count rework task(s)? [Y/n] " answer || answer="n"
        case "${answer:-y}" in
            y|Y|yes|YES) ;;
            *) log "Declined -- no rework queued"; return 1 ;;
        esac
    fi

    merge_new_tasks "" "$rework_file"
    save_state
    ok "Queued $count rework task(s) from the failed validation"
}

# Main loop: run every task, validate the result, and on a FAIL verdict feed
# the validator's findings back in as rework tasks and go round again, up to
# RALPH_VALIDATION_REWORK_CYCLES times per invocation (so resuming a run
# that ended on FAIL gets a fresh allowance).
VALIDATION_CYCLE=0
while true; do
    run_waves
    run_validation

    [[ "$VERDICT" == "FAIL" ]] || break
    ((VALIDATION_CYCLE < VALIDATION_REWORK_CYCLES)) || break
    ((VALIDATION_CYCLE+=1))
    printf '\n\033[1mValidation rework (cycle %d/%d)\033[0m\n' "$VALIDATION_CYCLE" "$VALIDATION_REWORK_CYCLES"
    queue_validation_rework || break
done

# Optional second-opinion review: hand each integrated task's diff to the
# *other* provider (the one that didn't implement it) and save its review.
cross_reference_task() {
    local id="$1"
    local author="$2"
    local commit="$3"
    local review_file="$REVIEW_DIR/$id.md"
    local input_file="$REVIEW_DIR/$id.input.md"
    local task_json="$TASK_DIR/$id.json"

    {
        printf '# Task\n\n'
        cat "$task_json"
        printf '\n\n# Integrated commit\n\n%s\n\n# Patch\n\n' "$commit"
        git -C "$INTEGRATION_WT" show --format=fuller --find-renames "$commit"
    } > "$input_file"

    if [[ "$author" == "codex" ]]; then
        local json_out="$REVIEW_DIR/$id.claude.json"
        local -a claude_orch_flags=()
        [[ -n "$ORCH_CLAUDE_MODEL" ]] && claude_orch_flags+=(--model "$ORCH_CLAUDE_MODEL")
        [[ -n "$ORCH_CLAUDE_EFFORT" ]] && claude_orch_flags+=(--effort "$ORCH_CLAUDE_EFFORT")
        if cat "$input_file" | (
            cd "$INTEGRATION_WT"
            claude -p \
                "Act as an independent code reviewer. Review the supplied task and patch for correctness, regressions, missed acceptance criteria and test gaps. Be concise but specific. Do not modify files." \
                --output-format json \
                --permission-mode plan \
                "${claude_orch_flags[@]}"
        ) > "$json_out" 2>&1; then
            jq -r '.result // .' "$json_out" > "$review_file" 2>/dev/null || cp "$json_out" "$review_file"
        else
            cp "$json_out" "$review_file"
            return 1
        fi
    else
        local prompt="$REVIEW_DIR/$id.codex-prompt.md"
        cat > "$prompt" <<EOF
Act as an independent code reviewer for task $id, implemented by Claude.
Review integrated commit $commit against $task_json and the surrounding repository.
Look for correctness problems, regressions, missed acceptance criteria, architectural problems and test gaps.
Do not modify files. Give a concise, specific review and explicitly say when no material issue is found.
EOF
        codex_exec read-only "$INTEGRATION_WT" "$prompt" "$review_file" "" \
            "$ORCH_CODEX_MODEL" "$ORCH_CODEX_REASONING_EFFORT" \
            >"$REVIEW_DIR/$id.codex.log" 2>&1
    fi
}

printf '\n'
read -r -p "Cross-reference each task with the opposite provider? [y/N] " CROSS || CROSS="n"
case "${CROSS:-n}" in
    y|Y|yes|YES)
        printf '\n\033[1mCross-reference reviews\033[0m\n'
        CROSS_REPORT="$RUN_DIR/cross-reference.md"
        : > "$CROSS_REPORT"

        while IFS=$'\t' read -r id author worker_commit integrated_commit; do
            if [[ "$author" == "codex" ]]; then reviewer="claude"; else reviewer="codex"; fi
            printf '  %-4s %-6s -> %-6s ... ' "$id" "$author" "$reviewer"
            if cross_reference_task "$id" "$author" "$integrated_commit"; then
                printf 'done\n'
            else
                printf 'failed\n'
            fi

            {
                printf '## %s (%s -> %s)\n\n' "$id" "$author" "$reviewer"
                cat "$REVIEW_DIR/$id.md" 2>/dev/null || printf 'Review failed.\n'
                printf '\n\n'
            } >> "$CROSS_REPORT"
        done < "$ASSIGNMENTS"

        printf '\nCross-reference report: %s\n' "$CROSS_REPORT"
        ;;
    *)
        log "Cross-reference skipped"
        ;;
esac

[[ "$VERDICT" == "FAIL" ]] || RUN_COMPLETE=1

printf '\n\033[1mRun complete\033[0m\n'
printf '  Base:        %s\n' "$BASE_COMMIT"
printf '  Branch:      %s\n' "$INTEGRATION_BRANCH"
printf '  Validation:  %s\n' "$VALIDATION_JSON"
printf '  State/logs:  %s\n' "$RUN_DIR"

if [[ "$VERDICT" == "FAIL" ]]; then
    warn "Validation verdict is FAIL. The integration branch is retained for inspection/rework. RALPH_RESUME=$RUN_DIR validates again and, while it still fails, offers another round of rework tasks."
elif [[ "$VERDICT" == "WARN" ]]; then
    warn "Validation verdict is WARN. Review the reported concerns before merging."
else
    ok "Validation passed"
fi
