#!/usr/bin/env bash
# check-dep-pr.sh — Check state of a dependency PR and optionally approve it.
#
# Usage: check-dep-pr.sh <org> <repo> <version> <branch_val> <pr_url_or_empty> [--approve]
#
# If pr_url is empty or "-", does a fallback search itself.
# Outputs status lines for the user to see.
# Exit codes: 0=merged, 1=open/waiting, 2=not_found
set -euo pipefail

ORG="$1"
REPO="$2"
VERSION="$3"
BRANCH_VAL="$4"
PR_URL="${5:-}"
APPROVE=false
[[ "${6:-}" == "--approve" ]] && APPROVE=true

# Treat "-" as empty
[[ "$PR_URL" == "-" ]] && PR_URL=""

# If no URL provided, do a fallback search
if [ -z "$PR_URL" ]; then
    PR_URL=$(gh pr list --repo "${ORG}/${REPO}" \
        --base "${BRANCH_VAL}" --label automated --state open \
        --json url,title \
        --jq ".[] | select(.title == \"Update Submariner dependencies to v${VERSION}\") | .url" \
        2>/dev/null | head -1 || true)
    if [ -z "$PR_URL" ]; then
        PR_URL=$(gh pr list --repo "${ORG}/${REPO}" \
            --base "${BRANCH_VAL}" --label automated --state merged \
            --limit 20 --json url,title \
            --jq ".[] | select(.title == \"Update Submariner dependencies to v${VERSION}\") | .url" \
            2>/dev/null | head -1 || true)
    fi
fi

if [ -z "$PR_URL" ]; then
    echo "NOT YET CREATED (do-release may still be running)"
    exit 2
fi

PR_STATE=$(gh pr view "$PR_URL" --json state --jq '.state' 2>/dev/null || echo "UNKNOWN")

if [ "$PR_STATE" = "MERGED" ]; then
    echo "MERGED: $PR_URL"
    exit 0
elif [ "$PR_STATE" = "OPEN" ]; then
    echo "OPEN: $PR_URL"

    # `gh pr checks` exits non-zero when ANY check is failing and 8 when some are
    # still pending, while still printing a perfectly good table. Capturing it
    # with `if ! CI=$(...)` therefore conflates "command failed" with "a check is
    # red" — which, since every 0.26 dependency PR carried a red advisory
    # Vulnerability Scanning, silently suppressed approval on all of them. Always
    # capture with `|| true` and judge emptiness, never the exit code.
    #
    # `--required` is the authoritative view: branch protection decides what is
    # required, and the default output carries no marker we can grep for.
    ALL_CHECKS=$(gh pr checks "$PR_URL" 2>/dev/null || true)
    REQUIRED_CHECKS=$(gh pr checks "$PR_URL" --required 2>/dev/null || true)
    REQUIRED_FAILING=$(printf '%s\n' "$REQUIRED_CHECKS" | awk -F'\t' '$2=="fail"' || true)
    REQUIRED_PENDING=$(printf '%s\n' "$REQUIRED_CHECKS" | awk -F'\t' '$2=="pending"' || true)
    ADVISORY_FAILING=$(printf '%s\n' "$ALL_CHECKS" | awk -F'\t' '$2=="fail" {print $1}' \
        | grep -vxF -f <(printf '%s\n' "$REQUIRED_CHECKS" | awk -F'\t' '{print $1}') 2>/dev/null || true)

    # Approve only when requested
    if [ "$APPROVE" = true ]; then
        PR_HEAD=$(gh pr view "$PR_URL" --json headRefName --jq '.headRefName' 2>/dev/null || echo "")
        if [ -z "$PR_HEAD" ] || [[ "$PR_HEAD" != "update-dependencies-${BRANCH_VAL}" ]]; then
            echo "WARN: PR head '${PR_HEAD}' != 'update-dependencies-${BRANCH_VAL}' — skipping approval"
        elif [ -z "$ALL_CHECKS" ]; then
            echo "WARN: No CI checks readable for ${PR_URL} — skipping approval"
        elif [ -z "$REQUIRED_CHECKS" ]; then
            # Absence here is ambiguous: the --required query may simply have
            # failed. Never read "no required checks returned" as "no required
            # checks failing" — that would approve on no CI evidence at all.
            echo "WARN: required-check status unavailable for ${PR_URL} — skipping approval"
        elif [ -n "$REQUIRED_FAILING" ]; then
            echo "  Required CI check(s) failing — not approving:"
            printf '%s\n' "$REQUIRED_FAILING" | awk -F'\t' '{print "    " $1}'
        elif [ -n "$REQUIRED_PENDING" ]; then
            # An approval is durable; a pending check is not. Approving now
            # records a review that outlives a check which may yet go red.
            echo "  Required CI check(s) still running — not approving yet:"
            printf '%s\n' "$REQUIRED_PENDING" | awk -F'\t' '{print "    " $1}'
        elif ! APPROVED=$(gh pr view "$PR_URL" --json reviews \
                --jq '[.reviews[] | select(.state=="APPROVED")] | length' 2>/dev/null); then
            echo "WARN: Could not read approval state for ${PR_URL} — skipping approval"
        elif [ "${APPROVED}" -eq 0 ]; then
            APPROVE_ERR=$(gh pr review "$PR_URL" --approve \
                --body "Approved by automated release process" 2>&1) \
                || echo "WARN: Approval failed for ${PR_URL}: ${APPROVE_ERR}"
        fi
    fi

    # Always say *why* this PR is not merged yet — a bare WAITING led to reading
    # an advisory check as a hard gate for four and a half hours during 0.26.
    if [ -n "$REQUIRED_FAILING" ]; then
        echo "  WAITING on required: $(printf '%s\n' "$REQUIRED_FAILING" \
            | awk -F'\t' '{printf "%s ", $1}')"
    fi
    if [ -n "$ADVISORY_FAILING" ]; then
        echo "  Advisory failures (do NOT block merge): $(printf '%s' "$ADVISORY_FAILING" | tr '\n' ' ')"
    fi
    PENDING=$(printf '%s\n' "$ALL_CHECKS" | awk -F'\t' '$2=="pending"' | wc -l | xargs)
    [ "${PENDING:-0}" -gt 0 ] && echo "  ${PENDING} check(s) still running"

    # Green and approved but still open: auto-merge is armed but has not fired.
    # Both installer dependency PRs sat like this for ~2 h during 0.26.0-rc1
    # before someone merged them by hand.
    # Only claim this when required-check status was actually readable — saying
    # "green and approved" off an unavailable query would send the human
    # investigating auto-merge down the wrong path.
    if [ -n "$REQUIRED_CHECKS" ] && [ -z "$REQUIRED_FAILING" ] \
       && [ -z "$REQUIRED_PENDING" ] && [ "${PENDING:-0}" -eq 0 ]; then
        REVIEWED=$(gh pr view "$PR_URL" --json reviews \
            --jq '[.reviews[] | select(.state=="APPROVED")] | length' 2>/dev/null || echo 0)
        if [ "${REVIEWED:-0}" -gt 0 ]; then
            echo "  NOTE: required checks green and approved, yet still open —"
            echo "        auto-merge may not be firing; this needs a human."
        fi
    fi

    exit 1
else
    echo "WARN: Unexpected PR state '${PR_STATE}' for ${PR_URL} — check manually, not approving"
    exit 1
fi
