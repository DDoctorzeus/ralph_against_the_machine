# Ralph Against the Machine

> **Two agents enter. Git decides what survives.**

Ralph Against the Machine is a small Bash orchestrator for running **Codex** and **Claude Code** together as autonomous, fresh-context implementation workers.

Give it an implementation prompt and Ralph Against the Machine will:

1. Check that the required tooling and authentication are available.
2. Ask Codex to inspect the repository and turn the request into a dependency-aware implementation plan.
3. Show you the proposed tasks before anything starts changing code.
4. Spawn Codex and Claude workers in isolated Git worktrees.
5. Re-run each worker in a Ralph-style loop until its task reports completion or reaches the pass limit.
6. Integrate completed tasks into a dedicated branch in dependency order.
7. Ask Codex to independently validate the complete implementation.
8. Optionally cross-reference every task with the *other* provider.

In short: two AI coding agents, separate worktrees, one increasingly nervous Git repository.

## Why?

Codex and Claude Code are both useful autonomous coding agents, but they have separate subscriptions, separate context windows and somewhat different strengths.

Rather than choosing one, Ralph Against the Machine lets them work concurrently while keeping their changes isolated and giving the completed result an independent validation pass.

The goal is not to have two agents edit the same checkout simultaneously and hope for the best. Ralph Against the Machine uses Git worktrees, dependency-aware scheduling and serial integration so parallelism stays reasonably civilised.

## Requirements

Ralph Against the Machine expects the following commands to be available:

- Bash 4+
- `git`
- `jq`
- `codex`
- `claude`

Both Codex and Claude Code should already be authenticated with their respective accounts/subscriptions.

### macOS

macOS ships Bash 3.2, which is too old (no associative arrays, no `mapfile`). Install a current Bash via Homebrew and run the script with it explicitly:

```bash
brew install bash
$(brew --prefix)/bin/bash ./ratm.sh -f prompt.md
```

Everything else in the script sticks to POSIX/BSD-compatible shell and coreutils usage, so no other changes should be needed on macOS.

Ralph Against the Machine also checks that the installed Codex CLI supports the structured output and sandbox features it relies on, and that Claude Code supports non-interactive print mode.

## Usage

Pass a prompt directly:

```bash
./ratm.sh "Implement an audit logging system for all administrative operations"
```

Use a prompt file:

```bash
./ratm.sh -f implementation-prompt.md
```

Or pipe one in:

```bash
cat implementation-prompt.md | ./ratm.sh
```

Run Ralph Against the Machine from somewhere inside the Git repository you want it to modify.

## What happens

A typical run looks roughly like this:

```text
                         implementation prompt
                                  │
                                  ▼
                         ┌─────────────────┐
                         │  Codex planner  │
                         └────────┬────────┘
                                  │
                         dependency-aware tasks
                                  │
                 ┌────────────────┴────────────────┐
                 ▼                                 ▼
          ┌─────────────┐                   ┌─────────────┐
          │ Codex Ralph │                   │Claude Ralph │
          │  worktree   │                   │  worktree   │
          └──────┬──────┘                   └──────┬──────┘
                 │                                 │
                 └────────────────┬────────────────┘
                                  ▼
                         integration branch
                                  │
                        dependent task waves
                                  │
                                  ▼
                         ┌─────────────────┐
                         │ Codex validator │
                         └────────┬────────┘
                                  │
                           PASS / WARN / FAIL
                                  │
                                  ▼
                       optional cross-reference
                                  │
                   ┌──────────────┴──────────────┐
                   ▼                             ▼
             Codex work                    Claude work
             reviewed by                   reviewed by
               Claude                         Codex
```

## Planning

The initial Codex planning pass inspects the repository and produces structured tasks containing:

- A task ID such as `T01`
- A title
- An implementation description
- Acceptance criteria
- Dependencies on other tasks

Ralph Against the Machine favours cohesive implementation tasks rather than creating dozens of tiny tickets.

Tasks without dependencies can run in parallel. Tasks that depend on earlier work are held until their prerequisites have been integrated.

Before workers are spawned, the complete plan is displayed and Ralph Against the Machine asks:

```text
Spawn Codex/Claude workers for this plan? [Y/n]
```

Set `RALPH_AUTO_YES=1` to skip this prompt.

## Worker assignment

Ready tasks are alternated between Codex and Claude:

```text
T01  codex   Implement API endpoints
T02  claude  Add database persistence
T03  codex   Implement frontend integration
T04  claude  Add reporting UI
```

The default concurrency is two workers, so independent Codex and Claude tasks can execute simultaneously.

Each task runs in its own Git worktree and branch, starting from the current integration state.

## The Ralph loop

Workers do not retain one giant conversational context indefinitely.

Each task has two temporary files:

```text
.ralph-task.md
.ralph-progress.md
```

`.ralph-task.md` contains the assigned implementation task and acceptance criteria.

`.ralph-progress.md` records what the previous pass accomplished and what remains.

A worker is repeatedly invoked with fresh context until it writes:

```text
STATUS: DONE
SUMMARY: <implementation summary>
TESTS: <tests/checks performed>
REMAINING: none
```

If work remains it instead writes:

```text
STATUS: CONTINUE
SUMMARY: <what was completed>
TESTS: <tests/checks performed>
REMAINING: <specific next actions>
```

By default each task gets a maximum of two passes.

### Verifying a `STATUS: DONE` claim

```bash
RALPH_VERIFY_DONE=0 ./ratm.sh -f prompt.md
```

Default:

```text
RALPH_VERIFY_DONE=1
```

A worker saying `STATUS: DONE` is not taken on trust. Workers default to the cheapest tier, and a cheap model will sometimes declare a task finished when it is nowhere near it — one real run integrated an "enforce 80% coverage" task as done at roughly 14% coverage, which also meant the task never reached orchestrator repair or a human at all.

So before a `DONE` claim is believed, the orchestrator-tier agent (Codex, with the usual credit-limit failover to Claude) checks every acceptance criterion in that worktree itself, running the relevant builds and tests rather than reading the worker's summary of them. If the claim holds, the task is committed and integrated as normal. If it doesn't, `.ralph-progress.md` is rewritten to `STATUS: CONTINUE` listing exactly which criteria are unmet and the evidence, and the task carries on like any unfinished one: the next pass works from the real gap, and once passes run out it goes to [orchestrator repair](#orchestrator-repair) with that same list as its diagnosis.

This costs one orchestrator pass per `DONE` claim. Each check is logged to `logs/<id>-verify.log`. If the check itself can't run (both providers unavailable, or an unusable answer), the claim is accepted with a warning rather than blocking the run — the final validation still follows. A `DONE` reported by the orchestrator during repair is not re-checked.

### Commit messages

```bash
RALPH_TICKET=NSU-66 ./ratm.sh -f prompt.md     # override the ticket key
RALPH_COMMIT_MESSAGES=0 ./ratm.sh -f prompt.md # skip the message pass
```

Defaults:

```text
RALPH_COMMIT_MESSAGES=1
RALPH_TICKET=<the key the planner found in the request>
```

Each finished task is committed with a message in this shape:

```text
NSU-66: Upgrade to Next.js 16.4.6 and React 19

Next.js 14 is end of life. Move the site to Next.js 16.4.6 and React 19.

- next, @next/third-parties 16.4.6; react and react-dom ^19.3.1
- Rename src/middleware.ts to src/proxy.ts (the Next 16 name)
- ...
```

The planner records the ticket key the request refers to (for example from a Jira link) in `tasks.json`; with no ticket the subject is just the title. Just before committing, the orchestrator reads the task's staged diff and writes the title and description; its log is `logs/<id>-commit-message.log`. If that pass fails, or `RALPH_COMMIT_MESSAGES=0`, the task's own title is used with its acceptance criteria as the description, so committing never waits on it. Runs planned before the ticket was recorded get no prefix unless `RALPH_TICKET` is set when resuming.

These commits skip the repository's git hooks (`--no-verify`), so commitlint rules such as an allowed type list do not block them.

### When a task fails

If a task exhausts its passes, stalls, or a pass hits a hard CLI error, Ralph Against the Machine prints a per-task diagnosis before stopping the run — no need to go spelunking through a multi-megabyte combined log to find out why:

```text
T05 (claude) -- full transcript: .ralph/.../logs/T05-claude.log
  Worker's last reported message (.ralph/.../logs/T05-claude-pass-4.json):
    ## Summary
    Current Status: 58/89 tests passing (65% pass rate)
    Main Blocking Issues (in priority order):
    1. Multi-Scope Test Data Persistence (~15 tests blocked)
    ...
```

This prefers the worker's own last reported message (for Claude, pulled out of the pass's JSON output rather than the raw blob) since that's usually the clearest diagnosis of what's actually blocking it. If no pass ever completed (e.g. a usage-limit error on the very first pass), it falls back to tailing the raw transcript instead. It also points at the full log to open for deeper digging, and — since the log is named after whichever agent a task *started* with — resolves the correct file even if `RALPH_AGENT_FAILOVER` switched agents mid-task.

### Orchestrator repair

```bash
RALPH_TASK_REPAIR_ATTEMPTS=0 ./ratm.sh -f prompt.md
```

Default:

```text
RALPH_TASK_REPAIR_ATTEMPTS=1
```

Before giving up on a failed task, Ralph Against the Machine hands it to the stronger orchestrator-tier agent (Codex by default, same credit-limit failover to Claude as elsewhere) directly in the *same* worktree the worker left behind — carrying over whatever uncommitted progress exists, plus the exact failure diagnosis from `.ralph-progress.md` — rather than writing the whole task off.

The orchestrator's job here is deliberately narrower than the worker's: resolve the actual blocker, then get out of the way — not grind out the rest of the task itself. The repair prompt asks for one of four outcomes:

- **`STATUS: DONE`** — it finished the whole task anyway. Committed exactly like a normal worker pass and integrated in the same run.
- **`STATUS: UNBLOCKED`** — the blocker is genuinely resolved (comprehensively — if it was a pattern repeated across multiple files, fixed everywhere it was blocking progress, not just one instance) but real implementation work remains. The task is handed back to a **fresh cheap-tier worker pass** from the same provider the task already had, in the same worktree, with a **new `RALPH_MAX_PASSES` budget** — the orchestrator doesn't attempt the remaining acceptance criteria itself.
- **`STATUS: NEEDS_HUMAN_INPUT`** — this genuinely isn't something more engineering can resolve: an unreachable, ambiguous or conflicting acceptance criterion, a scope or product tradeoff, missing access it has no way to obtain. See [Escalating to a human](#escalating-to-a-human) below.
- **`STATUS: CONTINUE`** — still stuck. Retried up to `RALPH_TASK_REPAIR_ATTEMPTS` before giving up.

A hand-back worker pass that still can't finish doesn't immediately end the run either — it goes back to the orchestrator for another repair round (`RALPH_TASK_REPAIR_CYCLES`, default `2`), now telling it explicitly that it already declared this unblocked once and the follow-up pass still didn't resolve it. That's usually exactly the signal it needs to recognise a `NEEDS_HUMAN_INPUT` situation instead of declaring `UNBLOCKED` again and looping on the same gap (e.g. an 80% coverage target that a single blocker fix was never going to close). Only once `RALPH_TASK_REPAIR_CYCLES` is exhausted does Ralph Against the Machine report a fresh diagnosis (same format as [When a task fails](#when-a-task-fails), pointed at whichever attempt actually failed) and stop the run — genuinely unresolvable problems are surfaced to you, not silently churned on forever.

Sibling tasks in the same wave that succeeded, were repaired, or were unblocked-and-completed are integrated regardless of whether every task in the wave was fixable; only genuinely still-failed tasks stop the run, and by then everything else is already safely integrated.

Set `RALPH_TASK_REPAIR_ATTEMPTS` to `0` to disable repair entirely and fail a task immediately on the old behaviour instead.

### Escalating to a human

When repair reports `STATUS: NEEDS_HUMAN_INPUT`, Ralph Against the Machine doesn't fail the run or guess — it pauses on that task while independent tasks keep going (a paused task is never selected by the scheduler, so it can't block unrelated work; the run only actually stops once nothing else is left to schedule). You'll see a distinct `[input]` tag rather than a red failure, and:

```text
<run_dir>/<id>.question.md            # the orchestrator's question, summary and options
<run_dir>/<id>.proposed-tasks.json    # optional: a candidate task breakdown, if it drafted one
```

Answer by writing your response — approve the proposal, redirect it, add constraints, whatever — into `<run_dir>/<id>.human-answer.md` as plain text, then resume as normal:

```bash
RALPH_RESUME=<run_dir> ./ratm.sh
```

On resume, one orchestrator-tier pass turns your answer into exactly one of:

- **New follow-up tasks** — a finalized breakdown (your answer may accept, adjust, or replace the original proposal) is printed and put through **the same confirmation gate as the initial plan** (`Spawn workers for these new tasks? [Y/n]`, honouring `RALPH_AUTO_YES`). If approved, the new tasks are merged into the live plan, wired as dependencies of the original task, and scheduled through the normal wave loop — the original task automatically becomes ready again once they're done.
- **Direct guidance** — no new tasks needed; your decision is folded into the task's description for its next attempt.

Either way, your decision travels with the task: it is added to the task description for the retry, and shown to the orchestrator if the task ever reaches repair again, so the same question isn't asked twice.

If you resume before answering, Ralph Against the Machine notices immediately and re-pauses without spending anything on another attempt.

Nothing here is ever silently overwritten: before writing a new `<id>.question.md`/`<id>.proposed-tasks.json` (a task escalating again after a further attempt) the existing file is backed up to `<file>.bak-1`, `.bak-2`, and so on, with a log line noting where it went. Once your answer has been turned into a decision, `<id>.human-answer.md` is moved to the next `.bak-N` as well, so a later, different question on the same task waits for a new answer instead of reusing the old one.

## Dependency waves

Ralph Against the Machine does not simply launch every task from the original `HEAD`.

For example, given:

```text
T01  API
T02  database changes
T03  frontend integration     depends on T01
```

Ralph Against the Machine can run `T01` and `T02` concurrently:

```text
                         base HEAD
                        /         \
                       /           \
               T01 / Codex     T02 / Claude
                       \           /
                        \         /
                      integration branch
                              │
                              ▼
                         T03 worker
```

`T03` therefore starts with the already-integrated prerequisite implementation rather than an obsolete copy of the repository.

## Integration

Completed worker changes are committed automatically and cherry-picked onto a dedicated integration branch:

```text
ralph/<run-id>
```

Tasks from the same dependency wave are integrated serially.

If supposedly independent tasks still collide during cherry-pick, Ralph Against the Machine asks Codex to resolve the conflict while preserving both implementations.

The original branch is not modified by the run.

## Independent validation

Once every task has been integrated, Codex receives the original request, generated task plan and complete repository diff.

It inspects the implementation and can run relevant tests, builds, linters and type checks.

Validation returns one of:

- `PASS` - the implementation satisfies the request with no material issue found.
- `WARN` - the implementation is broadly correct but has concerns worth reviewing.
- `FAIL` - acceptance criteria are unmet, important checks fail or a significant correctness/regression issue was found.

Validation output is stored as structured JSON in the run directory.

A failed validation does **not** destroy the implementation. The integration branch is retained for inspection or further work.

### Rework after a failed validation

```bash
RALPH_VALIDATION_REWORK_CYCLES=0 ./ratm.sh -f prompt.md
```

Default:

```text
RALPH_VALIDATION_REWORK_CYCLES=1
```

A `FAIL` verdict is not the end of the run. The validator's issues are turned into rework tasks — one per task it blamed (`V01`, `V02`, ...), plus one general task for issues it didn't pin on a single task. Each carries the validator's findings and suggested fixes along with the blamed task's original acceptance criteria, and they keep the blamed tasks' dependency order. Issues marked `low` don't get a rework task on their own; they stay in the report.

The rework tasks are printed and put through the same confirmation gate as the initial plan (`Spawn workers for these N rework task(s)? [Y/n]`, honouring `RALPH_AUTO_YES`). Once approved they run through the normal loop on top of everything already integrated — cheap worker, `DONE` verification, orchestrator repair, and a pause for your input if a finding turns out to need a decision — and then validation runs again. Each earlier `validation.json` is kept as `validation.json.bak-N`.

The limit is per invocation: after the configured number of rework rounds the run reports the verdict as before. Resuming a run that ended on `FAIL` validates again and, if it still fails, offers a fresh round. Set `RALPH_VALIDATION_REWORK_CYCLES=0` to only report the verdict.

## Cross-reference mode

After validation Ralph Against the Machine asks:

```text
Cross-reference each task with the opposite provider? [y/N]
```

If enabled:

```text
Codex implementation  -> Claude review
Claude implementation -> Codex review
```

Each reviewer checks for:

- Correctness problems
- Regressions
- Missed acceptance criteria
- Architectural concerns
- Test gaps

The reviews are collected into:

```text
cross-reference.md
```

This is intentionally separate from the Codex whole-project validation. The validator looks at the final implementation globally, while cross-reference mode gives each task an independent second opinion from the other model.

## Configuration

Ralph Against the Machine is configured through environment variables.

### Parallel workers

```bash
RALPH_MAX_WORKERS=4 ./ratm.sh -f prompt.md
```

Default:

```text
RALPH_MAX_WORKERS=2
```

This controls the maximum number of tasks run concurrently in each dependency wave.

### Ralph passes

```bash
RALPH_MAX_PASSES=6 ./ratm.sh -f prompt.md
```

Default:

```text
RALPH_MAX_PASSES=2
```

This limits the number of fresh-context passes a worker can use before the task is considered failed. Kept low by default since a task that isn't converging is usually better served by escalating (orchestrator repair, `--resume` with a stronger worker model/effort) than by burning many more identical-tier passes — see [Orchestrator repair](#orchestrator-repair) and [Resuming an interrupted run](#resuming-an-interrupted-run).

### Sandbox network access

```bash
RALPH_SANDBOX_NETWORK=0 ./ratm.sh -f prompt.md
```

Default:

```text
RALPH_SANDBOX_NETWORK=1
```

Codex's `workspace-write` sandbox denies socket creation by default, including loopback sockets — which breaks tooling that binds a local socket even for same-machine use, such as `dotnet test`'s VSTest test-host protocol. With the default `RALPH_SANDBOX_NETWORK=1`, Codex worker/validation/conflict-resolution passes are run with `-c sandbox_workspace_write.network_access=true` so that tooling works. Set this to `0` to keep Codex's default network-denied sandbox (note this also blocks genuine outbound network access, not just loopback).

### Stalled-task detection

```bash
RALPH_STALL_LIMIT=3 ./ratm.sh -f prompt.md
```

Default:

```text
RALPH_STALL_LIMIT=2
```

After each pass that doesn't report `STATUS: DONE`, Ralph Against the Machine fingerprints the worktree's actual code diff (ignoring `.ralph-task.md`/`.ralph-progress.md`, whose wording changes every pass regardless). If this fingerprint is identical across `RALPH_STALL_LIMIT` consecutive passes, the worker has stopped making progress — usually because it's stuck on something it can't code its way around, such as an environment limitation — and the task is failed immediately instead of burning the rest of `RALPH_MAX_PASSES` repeating the same pass.

### Agent failover on credit/usage limits

```bash
RALPH_AGENT_FAILOVER=0 ./ratm.sh -f prompt.md
```

Default:

```text
RALPH_AGENT_FAILOVER=1
```

When a worker pass fails and its output looks like a provider usage, rate or credit limit (e.g. "usage limit", "quota exceeded", "rate limit", HTTP 429), Ralph Against the Machine redirects the task to the *other* provider and continues the Ralph loop there instead of failing the task outright.

Each task can fail over at most once, so a task never bounces back and forth between providers. Set this to `0` to disable failover and fail the task immediately instead.

The same check covers the Codex planning pass: if it looks like Codex hit a usage/credit/rate limit before ever producing a plan, Ralph Against the Machine asks Claude to plan instead, appending the plan JSON schema to the planning prompt as an instruction (Claude's CLI has no `--output-schema` equivalent) rather than failing the run outright.

### Choosing the orchestrator

```bash
./ratm.sh --orchestrator claude -f prompt.md
RALPH_ORCHESTRATOR=claude ./ratm.sh -f prompt.md
```

Default:

```text
RALPH_ORCHESTRATOR=codex
```

The orchestrator is the provider that does the thinking around the workers: planning, checking `STATUS: DONE` claims, repairing stuck tasks, turning your answers into decisions, resolving integration conflicts and the final validation. Wherever this README says Codex plans or validates, read "the orchestrator" — Codex is only the default.

Set it to `claude` to have Claude do all of that instead. The other provider becomes the fallback: if the orchestrator reports a usage or credit limit, that one pass is run on the other provider (see [Agent failover](#agent-failover-on-creditusage-limits)). Workers are unaffected and still alternate between Codex and Claude.

The setting is read on every invocation rather than stored with the run, so you can resume a run with a different orchestrator than it started with — useful when one provider has run out of quota. Both CLIs are still required either way.

### Letting the orchestrator read a ticket

```bash
RALPH_ORCHESTRATOR=claude \
RALPH_ORCHESTRATOR_CLAUDE_TOOLS="mcp__claude_ai_Atlassian_MCP__getJiraIssue" \
./ratm.sh "Do the work described in ticket NSU-45"
```

Default:

```text
RALPH_ORCHESTRATOR_CLAUDE_TOOLS=        (no extra tools)
```

By default the orchestrator only has file tools, so a prompt that points at a ticket or an external document gives it nothing to read. `RALPH_ORCHESTRATOR_CLAUDE_TOOLS` is a space- or comma-separated list of extra tools the **Claude** orchestrator may use — normally the read tools of a connector (MCP server) you have already signed in for Claude Code with `/mcp`.

The planner is told to read whatever the request refers to and to copy every requirement a worker needs into the tasks. Workers never get these tools, and don't need them.

- Name the specific read tools rather than a whole server. A bare server name such as `mcp__claude_ai_Atlassian_MCP` allows every tool on it, including ones that edit tickets.
- If the planner cannot read something the request depends on, it says so and the run stops before any worker starts, rather than planning from a guess.
- Codex passes cannot use these tools. With `RALPH_ORCHESTRATOR=codex` the setting only takes effect on a pass that fails over to Claude, and a warning says so.

### Worker vs orchestrator model/effort

```bash
RALPH_WORKER_CODEX_MODEL=gpt-5-mini \
RALPH_WORKER_CLAUDE_MODEL=claude-haiku-4-5-20251001 \
./ratm.sh -f prompt.md
```

Default:

```text
RALPH_WORKER_CODEX_MODEL=                        (whatever the codex CLI has configured)
RALPH_WORKER_CODEX_REASONING_EFFORT=low
RALPH_WORKER_CLAUDE_MODEL=claude-haiku-4-5-20251001
RALPH_WORKER_CLAUDE_EFFORT=low
RALPH_ORCHESTRATOR_CODEX_MODEL=                  (whatever the codex CLI has configured)
RALPH_ORCHESTRATOR_CODEX_REASONING_EFFORT=high
RALPH_ORCHESTRATOR_CLAUDE_MODEL=fable            (claude's alias for its latest top model)
RALPH_ORCHESTRATOR_CLAUDE_EFFORT=high
```

The orchestrator defaults to the strongest tier at high effort. For Claude that is the `fable` alias, which follows the latest model of that family. Codex has no equivalent alias, so its model is left to whatever the Codex CLI is configured with and only the reasoning effort is raised. To fall back to a CLI's own configuration for any orchestrator setting, set it to an empty string, for example `RALPH_ORCHESTRATOR_CLAUDE_MODEL= ./ratm.sh ...`.

The Ralph-loop worker passes (the actual implementation loop for each task) are a repetitive, fresh-context execution loop rather than something that needs deep judgement, so they default to a cheap/fast tier. Orchestration passes — planning, final validation, cherry-pick conflict resolution and cross-reference review — default to the strongest tier at high effort, since those benefit from a stronger model.

Both ends are overridable independently: turn workers down further, turn the orchestrator up, or both, without one implying the other. `RALPH_WORKER_CODEX_MODEL`/`RALPH_ORCHESTRATOR_CODEX_MODEL` map to Codex's `-m/--model`; the `*_REASONING_EFFORT`/`*_EFFORT` variants map to Codex's `model_reasoning_effort` config override and Claude's `--effort` flag respectively.

### Keep worktrees

```bash
RALPH_KEEP_WORKTREES=1 ./ratm.sh -f prompt.md
```

By default temporary worker worktrees are removed after successful integration.

Set this to `1` when debugging or when you want to inspect exactly what each agent saw.

### Allow a dirty starting repository

```bash
RALPH_ALLOW_DIRTY=1 ./ratm.sh -f prompt.md
```

By default Ralph Against the Machine refuses to start if the repository contains uncommitted changes.

When dirty mode is enabled, workers still start from the committed `HEAD`; your existing uncommitted changes are not automatically included in their worktrees.

### Skip the worker confirmation

```bash
RALPH_AUTO_YES=1 ./ratm.sh -f prompt.md
```

This skips the confirmation after task planning and immediately launches the workers.

### Run state location

```bash
RALPH_RUN_ROOT="$HOME/.local/state/ralph-against-the-machine" ./ratm.sh -f prompt.md
```

Default:

```text
RALPH_RUN_ROOT=<repo>/.ralph
```

Each invocation creates its own run directory beneath this location, so successive runs accumulate side by side rather than overwriting one another.

When the run root is the in-repo default (or otherwise resolves to somewhere inside the repository), Ralph Against the Machine automatically adds an ignore pattern for it to the repo's `.gitignore` the first time it runs, so run artefacts (logs, task state, worktrees) are never accidentally committed. This is a one-time, uncommitted change to `.gitignore` — commit it when convenient. Point `RALPH_RUN_ROOT` somewhere outside the repository (e.g. `$HOME/.local/state/...`) if you'd rather not touch `.gitignore` at all.

### Resuming an interrupted run

```bash
RALPH_RESUME=.ralph/ralph-myrepo-20260101-120000-1234 ./ratm.sh
./ratm.sh --resume .ralph/ralph-myrepo-20260101-120000-1234
```

If the script is killed, the terminal is closed, or the machine restarts partway through a run, point `RALPH_RESUME` (or `--resume`) at that run's directory (printed at the top of its output, and named `ralph-<repo>-<timestamp>-<pid>`) to continue it. No prompt is required — resuming re-plans nothing and skips the worker confirmation.

You rarely need to work the command out yourself. Whenever a run that has reached worker execution exits without finishing (an error, a pause for input, a `FAIL` verdict, Ctrl-C, `kill`, or the terminal closing), it ends by printing the exact command to continue it:

```text
[resume] This run has not finished. To continue it from where it stopped:

  cd /home/me/Projects/myrepo
  RALPH_ALLOW_DIRTY=1 \
  RALPH_ORCHESTRATOR=claude \
    /home/me/ralph_against_the_machine/ratm.sh --resume /home/me/Projects/myrepo/.ralph/ralph-myrepo-20260101-120000-1234

  Integrated work is kept, and unfinished tasks restart on their saved work.
  T02 is waiting for your answer: read .../T02.question.md, write .../T02.human-answer.md.
```

`RALPH_*` settings are read fresh on every invocation rather than stored with the run, so the command carries the ones that were in effect (and the orchestrator, even if it was chosen with `-o`); change any of them before running it, for example to give workers a stronger model. Only `kill -9` skips the message. Worker passes still running at that moment are stopped with the run, so they don't carry on spending tokens in worktrees that are about to be removed.

On resume, Ralph Against the Machine:

- Reuses the original task plan, base commit and integration branch rather than starting over.
- Skips every task that was already integrated onto the integration branch.
- Retries everything else — pending, still-running, failed or paused tasks at the moment of interruption — including tasks that failed outright, so resuming also doubles as a retry mechanism once you've fixed whatever caused the failure.
- Continues each retried task from the work its previous attempt left behind, rather than from an empty worktree.

When a run exits for any reason (finished, failed, paused for input, interrupted), every task worktree that was never integrated is snapshotted first — uncommitted changes, new files and `.ralph-progress.md` — into a private ref, `refs/ralph-wip/<run_id>/<task>`. These don't show up in `git branch`. On resume the snapshot is replayed, uncommitted, into the task's new worktree, so the worker (or orchestrator repair) picks up where the last attempt stopped and the task still lands as a single commit. The ref is deleted once the task is integrated.

The integration branch may have moved since the snapshot was taken. If the saved work no longer applies cleanly, that task is started clean instead and a warning says so.

This is still task-level resume: a retried task restarts at pass 1 with a fresh pass budget rather than continuing the exact pass that was interrupted.

## Run artefacts

A run directory contains the generated planning, logging and review state, including files such as:

```text
tasks.json
run-meta.json             # repo/branch/prompt metadata, enables --resume
state.json                # per-task status/agent/commits, enables --resume
validation.json           # earlier rounds kept as validation.json.bak-N
validation-rework.json    # rework tasks generated from a FAIL verdict
<id>.question.md          # when a task is paused for your input
assignments.tsv
logs/
tasks/
reviews/
cross-reference.md        # when cross-reference mode is used
worktrees/                # while active, or when explicitly retained
```

The exact run directory is printed when execution completes.

## Example

```bash
RALPH_MAX_WORKERS=4 \
RALPH_MAX_PASSES=6 \
RALPH_RUN_ROOT="$HOME/.local/state/ralph-against-the-machine" \
./ratm.sh -f implementation-prompt.md
```

Ralph Against the Machine will first show the generated task plan. Once approved, it executes all currently runnable tasks up to the configured concurrency limit, integrates them, advances through dependent task waves and finally validates the complete result.

## Safety rails

Ralph Against the Machine deliberately keeps a few boundaries around the agents:

- Workers operate inside isolated Git worktrees.
- Workers are instructed not to commit, merge, rebase, push or modify remotes.
- The orchestrator owns all commits and integration.
- Claude workers receive an explicit tool allow-list rather than unrestricted permission bypassing.
- Codex runs through its sandboxed non-interactive execution mode.
- A dirty repository is rejected by default.
- The original branch is left untouched.
- A worker's `STATUS: DONE` is checked independently by the orchestrator before the task is integrated.
- Final validation is independent of the individual implementation passes.
- A failed validation feeds back in as rework tasks you confirm, rather than ending the run.

It is still an autonomous coding system. Review the resulting branch before merging it into anything important. Ralph Against the Machine can provide two opinions; unfortunately neither agent can be held responsible at the stand-up.

## Project status

Experimental, useful and probably a poor substitute for hiring two more developers.

On the other hand, neither Codex nor Claude has yet complained about being assigned a Jira ticket at 4:57 PM.

## Name

**Ralph Against the Machine** is named for the Ralph-style iterative agent loop at the heart of the worker model, rebelling against the tedium of manual implementation by pitting two independent, autonomous providers against the same task.

Or, less formally: because apparently one autonomous coding agent was not enough.
