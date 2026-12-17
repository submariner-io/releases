#!/usr/bin/env bash
# check-sha-stability.sh — Gate on branch HEAD stability before recording SHAs.
#
# Usage: check-sha-stability.sh <org> <branch> <repo>...
#
# `make release` records each component at the branch HEAD it sees. The
# `verify-component-shas` workflow (.github/workflows/verify-component-shas.yml)
# then re-checks, on every stage PR, that each recorded SHA still equals branch
# HEAD — and scripts/validate.sh's validate_project_commits does the same.
# If post-merge CI pushes another commit between `make release` and that check,
# the stage PR fails. Gate on a settled HEAD to avoid it.
#
# Queries the current HEAD SHA of each repo's <branch>, then compares against
# a checkpoint saved on the previous call. Exits 0 only when the SHAs match
# the checkpoint (stable across two consecutive polls), removing the checkpoint
# on success. On the first call (no checkpoint), saves a new checkpoint and
# exits 1. Callers should retry on the next poll interval.
#
# Checkpoint file: ${STATE_DIR}/sha-checkpoint-<branch>-<repos>.env
# Keyed by repo set as well as branch, so consecutive stages (which watch
# different repos) do not invalidate each other's checkpoints.
#
# STATE_DIR must not be the helper-script worktree path — see SKILL.md Step 1.
#
# Short-circuit: the two-poll rule exists to catch post-merge CI still pushing.
# When every tip is already older than STABLE_AFTER_MINUTES and no workflow run
# is in flight on the branch, there is nothing left to wait for, and insisting on
# a second poll just burns a full poll interval. It also removes a confusing
# artifact — the checkpoint is consumed on success, so calling this twice in one
# tick used to re-checkpoint and report WAITING on a SHA that had not moved.
#
# Exit codes: 0=stable (proceed), 1=waiting
set -euo pipefail

ORG="$1"
BRANCH="$2"
shift 2
REPOS=("$@")

CHECKPOINT_DIR="${STATE_DIR:-/tmp/releases-create-release-state}"
STABLE_AFTER_MINUTES="${STABLE_AFTER_MINUTES:-30}"
REPO_KEY=$(IFS=-; echo "${REPOS[*]}")
SHA_CHECKPOINT="${CHECKPOINT_DIR}/sha-checkpoint-${BRANCH}-${REPO_KEY}.env"
mkdir -p "$CHECKPOINT_DIR"

NOW=$(date -u +%s)

# Portable ISO-8601 -> epoch (BSD date needs -j -f, GNU date needs -d).
to_epoch() {
    date -u -d "$1" +%s 2>/dev/null || date -u -j -f "%Y-%m-%dT%H:%M:%SZ" "$1" +%s 2>/dev/null
}

CURRENT_SHAS=""
SETTLED=true
for REPO in "${REPOS[@]}"; do
    SHA=$(gh api "repos/${ORG}/${REPO}/commits/${BRANCH}" --jq '.sha' 2>/dev/null || echo "unknown")
    CURRENT_SHAS="${CURRENT_SHAS}${REPO}=${SHA}\n"

    [ "$SHA" = "unknown" ] && { SETTLED=false; continue; }

    COMMITTED=$(gh api "repos/${ORG}/${REPO}/commits/${BRANCH}" \
        --jq '.commit.committer.date' 2>/dev/null || echo "")
    EPOCH=$([ -n "$COMMITTED" ] && to_epoch "$COMMITTED" || echo "")
    if [ -z "$EPOCH" ]; then
        SETTLED=false
        continue
    fi

    AGE_MIN=$(( (NOW - EPOCH) / 60 ))
    if [ "$AGE_MIN" -lt "$STABLE_AFTER_MINUTES" ]; then
        SETTLED=false
        continue
    fi

    # An old tip is not enough on its own — a long-running job can still push.
    IN_FLIGHT=$(gh run list --repo "${ORG}/${REPO}" --branch "${BRANCH}" \
        --limit 20 --json status \
        --jq '[.[] | select(.status != "completed")] | length' 2>/dev/null || echo "unknown")
    if [ "$IN_FLIGHT" != "0" ]; then
        SETTLED=false
    fi
done

if [ "$SETTLED" = true ]; then
    echo "Branch SHAs settled (${BRANCH}): all tips older than ${STABLE_AFTER_MINUTES}m, no runs in flight."
    printf '%b' "$CURRENT_SHAS" | sed 's/^/  /'
    rm -f "$SHA_CHECKPOINT"
    exit 0
fi

if [ -f "$SHA_CHECKPOINT" ]; then
    PREV_SHAS=$(cat "$SHA_CHECKPOINT")
    if [ "$PREV_SHAS" = "$(printf '%b' "$CURRENT_SHAS")" ]; then
        echo "Branch SHAs stable across two polls (${BRANCH}):"
        printf '%b' "$CURRENT_SHAS" | sed 's/^/  /'
        rm -f "$SHA_CHECKPOINT"
        exit 0
    else
        echo "WAITING: Branch SHAs changed since last poll — post-merge CI still running."
        printf '%b' "$CURRENT_SHAS" | sed 's/^/  /'
        printf '%b' "$CURRENT_SHAS" > "$SHA_CHECKPOINT"
        exit 1
    fi
else
    echo "WAITING: Saving SHA checkpoint for ${BRANCH} — will advance if stable next poll."
    printf '%b' "$CURRENT_SHAS" | sed 's/^/  /'
    printf '%b' "$CURRENT_SHAS" > "$SHA_CHECKPOINT"
    exit 1
fi
