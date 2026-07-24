#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# claude-invoke.sh — single choke point for every Claude Code call in the loop.
#
# Why one wrapper: it is the ONLY place that knows how the agent is authenticated
# and rate-limited. The quota back-off lives here; adding an API-key fallback for
# true 24/7 later is a one-function change (decision #6 of docs/PLAN.md).
#
# Usage (sourced by agent-loop.sh):
#   out="$(claude_invoke <model> <prompt-file> [--json])"
#
#   <model>        haiku | sonnet | opus   (mapped to full ids below)
#   <prompt-file>  path to a file whose contents become the prompt
#   --json         ask Claude Code for JSON output (parsed by the caller)
#
# On a usage/rate-limit hit the call does NOT fail the loop: it checkpoints
# .project/state.json (status=paused, resume_after) and sleeps until the window
# is expected to reset, then retries. Everything else is a hard error.
# ─────────────────────────────────────────────────────────────────────────────

# Map friendly tier names to what `claude --model` accepts. We use the short
# aliases on purpose: they are stable across Claude Code versions, unlike pinned
# model ids. Sonnet does the bulk (quota endurance), Opus reviews, Haiku the
# mechanical steps. Override a tier with SHIPYARD_MODEL_<TIER> (raw id or alias).
_shipyard_model_id() {
    case "$1" in
        haiku)  echo "${SHIPYARD_MODEL_HAIKU:-haiku}" ;;
        sonnet) echo "${SHIPYARD_MODEL_SONNET:-sonnet}" ;;
        opus)   echo "${SHIPYARD_MODEL_OPUS:-opus}" ;;
        *)      echo "$1" ;;   # allow passing a raw id through
    esac
}

# Seconds to wait when a rate-limit is hit and we cannot parse a reset time.
# Max windows roll ~5h; we probe more often in case the window already reset.
: "${SHIPYARD_BACKOFF_SECONDS:=1800}"

# How many times to retry a single call across back-off windows before giving up.
: "${SHIPYARD_MAX_BACKOFFS:=8}"

# Detect a usage/rate-limit condition from Claude Code output.
_shipyard_is_rate_limited() {
    grep -qiE 'rate.?limit|usage limit|quota|too many requests|resets? at|429' <<<"$1"
}

# Persist a checkpoint into state.json (best-effort; never aborts the loop).
_shipyard_checkpoint_paused() {
    local reason="$1" resume_after="$2"
    [ -f "$STATE" ] || return 0
    local tmp="$STATE.tmp.$$"
    jq --arg r "$reason" --arg t "$resume_after" \
       '.loop.status="paused" | .loop.paused_reason=$r | .loop.resume_after=$t' \
       "$STATE" >"$tmp" 2>/dev/null && mv "$tmp" "$STATE" || rm -f "$tmp"
}

_shipyard_checkpoint_running() {
    [ -f "$STATE" ] || return 0
    local tmp="$STATE.tmp.$$"
    jq '.loop.status="running" | .loop.paused_reason=null | .loop.resume_after=null' \
       "$STATE" >"$tmp" 2>/dev/null && mv "$tmp" "$STATE" || rm -f "$tmp"
}

# claude_invoke <model> <prompt-file> [--json]
# Echoes Claude's response on stdout. Returns non-zero only on a hard failure.
claude_invoke() {
    local tier="$1" prompt_file="$2" json="${3:-}"
    local model; model="$(_shipyard_model_id "$tier")"

    # Headless autonomy needs a non-interactive permission posture: a `-p` run
    # cannot answer prompts, so a restrictive mode would stall the dev step (it
    # must edit files AND run tests). Default to acceptEdits; the loop on a
    # sandboxed/throwaway target sets SHIPYARD_PERMISSION_MODE=bypassPermissions.
    # Hardening (allowlist + container) is tracked in docs/PLAN.md §9.8.
    local -a args=(-p --model "$model" --permission-mode "${SHIPYARD_PERMISSION_MODE:-acceptEdits}")
    [ "$json" = "--json" ] && args+=(--output-format json)

    local attempt=0 out rc
    while :; do
        # --- the actual call ---------------------------------------------------
        set +e
        out="$(claude "${args[@]}" <"$prompt_file" 2>&1)"
        rc=$?
        set -e

        if [ "$rc" -eq 0 ]; then
            _shipyard_checkpoint_running
            printf '%s' "$out"
            return 0
        fi

        # --- rate-limit path: back off instead of failing ---------------------
        if _shipyard_is_rate_limited "$out"; then
            attempt=$((attempt + 1))
            if [ "$attempt" -gt "$SHIPYARD_MAX_BACKOFFS" ]; then
                echo "claude-invoke: still rate-limited after $SHIPYARD_MAX_BACKOFFS back-offs; giving up" >&2
                return 3
            fi
            local resume_at
            resume_at="$(date -d "@$(( $(date +%s) + SHIPYARD_BACKOFF_SECONDS ))" +%FT%T 2>/dev/null || echo "unknown")"
            _shipyard_checkpoint_paused "rate_limit" "$resume_at"
            shipyard_notify "⏸️ Quota atteint — pause, reprise vers ${resume_at}" 2>/dev/null || true
            echo "claude-invoke: rate-limited, sleeping ${SHIPYARD_BACKOFF_SECONDS}s (attempt ${attempt}/${SHIPYARD_MAX_BACKOFFS})" >&2
            sleep "$SHIPYARD_BACKOFF_SECONDS"
            continue
        fi

        # --- any other error is hard ------------------------------------------
        echo "claude-invoke: hard failure (rc=$rc):" >&2
        printf '%s\n' "$out" >&2
        return "$rc"
    done
}
