#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# agent-loop.sh — shipyard autonomous delivery loop (minimal, P1).
#
# Loop engineering, not "let the model decide": THIS script owns control flow.
# Each iteration takes ONE issue through a bounded pipeline with a FRESH agent
# session per step, and the merge gate is HARD signals first, agent judgement
# second (docs/PLAN.md §9).
#
#   pick todo issue → worktree+branch → DEV (Sonnet) → commit/push/PR
#   → fresh REVIEW (Opus) waits for green CI → hard-gate + approve → squash-merge
#   → issue done. Failures re-inject as context (Ralph "pressure cooker").
#   Exhausted attempts/rounds → "blocked" + phone notification (escalation).
#
# STATUS MODEL (minimal): driven by issue labels
#   status:todo → status:in-progress → status:in-review → (merged, closed) | status:blocked
# Mirroring these to a GitHub Projects v2 Status column is wired in P3
# (project-setup.sh). The loop is intentionally board-agnostic for now.
#
# Prereqs on the host: git, gh (authenticated), jq, and Claude Code (`claude`).
# Run from a repo initialised by shipyard. Drive it from your phone via Happy:
#   ./.project/loop/agent-loop.sh
# ─────────────────────────────────────────────────────────────────────────────
set -euo pipefail

LOOP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(git rev-parse --show-toplevel)"
STATE="$REPO_ROOT/.project/state.json"

# shellcheck source=/dev/null
source "$LOOP_DIR/claude-invoke.sh"

# ── Config (overridable via env) ─────────────────────────────────────────────
: "${SHIPYARD_BASE:=develop}"                 # integration branch
: "${SHIPYARD_TODO_LABEL:=status:todo}"
: "${SHIPYARD_WIP_LABEL:=status:in-progress}"
: "${SHIPYARD_REVIEW_LABEL:=status:in-review}"
: "${SHIPYARD_BLOCKED_LABEL:=status:blocked}"

MAX_ITERS="$(jq -r '.loop.max_iterations_per_sprint // 50' "$STATE")"
MAX_ATTEMPTS="$(jq -r '.loop.max_attempts_per_issue // 3' "$STATE")"
MAX_REVIEW="$(jq -r '.loop.max_review_rounds // 3' "$STATE")"

# ── Notifications (Happy native first; hook a command via SHIPYARD_NOTIFY_CMD) ─
shipyard_notify() {
    local msg="$1"
    echo "🔔 $msg"
    [ -n "${SHIPYARD_NOTIFY_CMD:-}" ] && "${SHIPYARD_NOTIFY_CMD}" "$msg" 2>/dev/null || true
}
log() { echo "── $*"; }

# ── state.json helpers (best-effort, atomic) ─────────────────────────────────
_state_set() {   # _state_set <jq-expression>
    local tmp="$STATE.tmp.$$"
    jq "$1" "$STATE" >"$tmp" && mv "$tmp" "$STATE"
}
set_current_issue() { _state_set ".loop.current_issue=${1:-null} | .loop.status=\"running\""; }
bump_attempt() {     # returns the new attempt count on stdout
    local n="$1" cur
    cur="$(jq -r ".loop.attempts[\"$n\"] // 0" "$STATE")"
    cur=$((cur + 1))
    _state_set ".loop.attempts[\"$n\"]=$cur"
    echo "$cur"
}
mark_escalated() { _state_set ".loop.escalated_issues += [$1] | .loop.status=\"blocked\""; }

# ── Label / board helpers ────────────────────────────────────────────────────
set_status() {  # set_status <issue> <remove-label> <add-label>
    local n="$1" rm="$2" add="$3"
    gh issue edit "$n" --remove-label "$rm" --add-label "$add" >/dev/null 2>&1 || \
        gh issue edit "$n" --add-label "$add" >/dev/null 2>&1 || true
}

next_todo_issue() {  # echoes the next issue number, or empty
    gh issue list --state open --label "$SHIPYARD_TODO_LABEL" \
        --json number --jq 'sort_by(.number) | .[0].number // empty' 2>/dev/null
}

# ── Build a prompt file from a template + runtime context ────────────────────
render_prompt() {  # render_prompt <template> <context-file> → path to a temp prompt
    local tpl="$1" ctx="$2" out
    out="$(mktemp)"
    cat "$tpl" >"$out"
    printf '\n\n---\n# Contexte de la tâche\n\n' >>"$out"
    cat "$ctx" >>"$out"
    echo "$out"
}

# Hard gate on CI. Returns 0 only when every check has completed and passed.
# Crucially, it WAITS for checks to register on a brand-new PR (they don't appear
# instantly) instead of treating "no checks reported yet" as a failure — that race
# otherwise burns a wasted review/fix round. Times out to "not green" after ~5 min.
: "${SHIPYARD_CI_TIMEOUT:=300}"   # seconds
ci_is_green() {
    local pr="$1" waited=0 out rc
    while [ "$waited" -lt "$SHIPYARD_CI_TIMEOUT" ]; do
        out="$(gh pr checks "$pr" 2>&1)"; rc=$?
        if grep -qiE 'no checks reported|no checks found' <<<"$out"; then
            sleep 8; waited=$((waited + 8)); continue      # not registered yet → wait
        fi
        case "$rc" in
            0) return 0 ;;                                  # all checks passed
            8) sleep 8; waited=$((waited + 8)); continue ;; # pending → wait
            *) return 1 ;;                                  # a check failed
        esac
    done
    log "PR #$pr — CI gate timed out after ${SHIPYARD_CI_TIMEOUT}s"
    return 1
}

# ─────────────────────────────────────────────────────────────────────────────
# Process a single issue end to end. Returns 0 on merge, 1 on escalation/failure.
# ─────────────────────────────────────────────────────────────────────────────
process_issue() {
    local n="$1"
    local branch="feat/${n}"
    local wt="$REPO_ROOT/.worktrees/issue-${n}"

    set_current_issue "$n"
    local attempt; attempt="$(bump_attempt "$n")"
    if [ "$attempt" -gt "$MAX_ATTEMPTS" ]; then
        log "issue #$n exceeded max attempts ($MAX_ATTEMPTS) → escalate"
        set_status "$n" "$SHIPYARD_WIP_LABEL" "$SHIPYARD_BLOCKED_LABEL"
        mark_escalated "$n"
        shipyard_notify "🚧 Issue #$n bloquée (max tentatives) — besoin humain"
        return 1
    fi

    log "issue #$n — attempt $attempt/$MAX_ATTEMPTS"
    set_status "$n" "$SHIPYARD_TODO_LABEL" "$SHIPYARD_WIP_LABEL"

    # Fresh worktree off the latest base branch.
    git fetch --quiet origin "$SHIPYARD_BASE" || true
    rm -rf "$wt"
    git worktree remove --force "$wt" 2>/dev/null || true
    git worktree add -B "$branch" "$wt" "origin/$SHIPYARD_BASE" >/dev/null 2>&1 \
        || git worktree add -B "$branch" "$wt" >/dev/null

    # Issue context (goal + acceptance criteria live in the issue body).
    local ctx; ctx="$(mktemp)"
    gh issue view "$n" --json number,title,body,labels \
        --template '## Issue #{{.number}} — {{.title}}

{{.body}}

Labels: {{range .labels}}{{.name}} {{end}}' >"$ctx" 2>/dev/null || echo "Issue #$n" >"$ctx"

    # ── DEV step (Sonnet, fresh context) ─────────────────────────────────────
    local dev_prompt dev_out commit_msg
    dev_prompt="$(render_prompt "$LOOP_DIR/prompt-dev.md" "$ctx")"
    (
        cd "$wt"
        claude_invoke sonnet "$dev_prompt" >"$wt/.shipyard-dev.out"
    ) || { log "dev session failed for #$n"; return 1; }
    dev_out="$(cat "$wt/.shipyard-dev.out")"
    commit_msg="$(grep -m1 '^COMMIT:' <<<"$dev_out" | sed 's/^COMMIT:[[:space:]]*//')"
    [ -z "$commit_msg" ] && commit_msg="feat: address issue #$n"

    # Orchestrator owns git (deterministic). Nothing changed → escalate.
    ( cd "$wt"
      git add -A
      git diff --cached --quiet && exit 42
      git commit -q -m "$commit_msg" -m "Closes #$n"
      git push -q -u origin "$branch" --force-with-lease
    ) || { log "no changes / push failed for #$n → escalate"
           set_status "$n" "$SHIPYARD_WIP_LABEL" "$SHIPYARD_BLOCKED_LABEL"
           mark_escalated "$n"; shipyard_notify "🚧 Issue #$n : rien produit — besoin humain"; return 1; }

    # ── Open (or reuse) the PR against the integration branch ────────────────
    local pr
    pr="$(gh pr list --head "$branch" --json number --jq '.[0].number // empty' 2>/dev/null)"
    if [ -z "$pr" ]; then
        gh pr create --base "$SHIPYARD_BASE" --head "$branch" \
            --title "$commit_msg" --body "Automated by shipyard loop. Closes #$n." \
            >/dev/null 2>&1 || true
        pr="$(gh pr list --head "$branch" --json number --jq '.[0].number // empty' 2>/dev/null)"
    fi
    [ -z "$pr" ] && { log "could not open PR for #$n → escalate"
        set_status "$n" "$SHIPYARD_WIP_LABEL" "$SHIPYARD_BLOCKED_LABEL"
        mark_escalated "$n"; shipyard_notify "🚧 Issue #$n : PR non créée — besoin humain"; return 1; }
    set_status "$n" "$SHIPYARD_WIP_LABEL" "$SHIPYARD_REVIEW_LABEL"
    shipyard_notify "📤 PR #$pr ouverte pour l'issue #$n"

    # ── REVIEW loop: HARD gate (CI) first, agent judgement second ────────────
    local round=0 verdict review_out review_ctx review_prompt
    while [ "$round" -lt "$MAX_REVIEW" ]; do
        round=$((round + 1))

        # Hard gate: objective signals. Waits for checks to register + complete.
        if ! ci_is_green "$pr"; then
            log "PR #$pr — CI not green (round $round)"
            verdict="request-changes"
            review_out="La CI n'est pas verte. Corrige les échecs (tests, lint, Trivy)."
        else
            # Fresh reviewer session (Opus) — judges acceptance criteria only.
            review_ctx="$(mktemp)"
            { cat "$ctx"
              echo; echo "## Diff de la PR #$pr"; echo
              gh pr diff "$pr" 2>/dev/null | head -c 60000
            } >"$review_ctx"
            review_prompt="$(render_prompt "$LOOP_DIR/prompt-review.md" "$review_ctx")"
            review_out="$(claude_invoke opus "$review_prompt")" || { log "review failed #$pr"; break; }
            verdict="$(grep -m1 '^VERDICT:' <<<"$review_out" | sed 's/^VERDICT:[[:space:]]*//' | tr 'A-Z' 'a-z')"
        fi

        if [ "$verdict" = "approve" ]; then
            gh pr merge "$pr" --squash --delete-branch >/dev/null 2>&1 \
                || gh pr merge "$pr" --squash >/dev/null 2>&1 || {
                    log "merge failed for PR #$pr"; break; }
            git worktree remove --force "$wt" 2>/dev/null || true
            log "issue #$n merged via PR #$pr ✅"
            shipyard_notify "✅ Issue #$n mergée (PR #$pr)"
            return 0
        fi

        # request-changes → re-inject failures as context and fix (pressure cooker)
        log "PR #$pr — request-changes (round $round/$MAX_REVIEW), fixing"
        local fix_ctx fix_prompt
        fix_ctx="$(mktemp)"
        { cat "$ctx"; echo; echo "## Retour de review à corriger"; echo; echo "$review_out"; } >"$fix_ctx"
        fix_prompt="$(render_prompt "$LOOP_DIR/prompt-dev.md" "$fix_ctx")"
        ( cd "$wt"
          claude_invoke sonnet "$fix_prompt" >"$wt/.shipyard-fix.out"
          fixmsg="$(grep -m1 '^COMMIT:' "$wt/.shipyard-fix.out" 2>/dev/null | sed 's/^COMMIT:[[:space:]]*//')"
          git add -A
          git diff --cached --quiet || git commit -q -m "${fixmsg:-fix: address review on #$n}"
          git push -q origin "$branch" --force-with-lease
        ) || { log "fix push failed #$n"; break; }
    done

    # Review budget exhausted → escalate.
    set_status "$n" "$SHIPYARD_REVIEW_LABEL" "$SHIPYARD_BLOCKED_LABEL"
    mark_escalated "$n"
    shipyard_notify "🚧 PR #$pr non validée après $MAX_REVIEW tours — besoin humain"
    return 1
}

# ── Main loop ────────────────────────────────────────────────────────────────
main() {
    command -v gh   >/dev/null || { echo "gh not found" >&2; exit 1; }
    command -v jq   >/dev/null || { echo "jq not found" >&2; exit 1; }
    command -v claude >/dev/null || { echo "claude (Claude Code) not found" >&2; exit 1; }

    log "shipyard loop: base=$SHIPYARD_BASE max_iters=$MAX_ITERS"
    _state_set '.loop.status="running"'
    local iter=0 issue
    while [ "$iter" -lt "$MAX_ITERS" ]; do
        issue="$(next_todo_issue)"
        if [ -z "$issue" ]; then
            log "queue empty — nothing left in $SHIPYARD_TODO_LABEL"
            break
        fi
        iter=$((iter + 1))
        process_issue "$issue" || log "issue #$issue did not merge (see above)"
    done
    _state_set '.loop.status="idle" | .loop.current_issue=null'
    log "loop finished after $iter iteration(s)"
    shipyard_notify "🏁 Boucle terminée — $iter itération(s)"
}

main "$@"
