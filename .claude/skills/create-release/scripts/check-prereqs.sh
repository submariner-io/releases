#!/usr/bin/env bash
# check-prereqs.sh — Verify prerequisites for running the release skill.
# Usage: check-prereqs.sh [--status-only]
set -euo pipefail

STATUS_ONLY=false
DRY_RUN=false
for arg in "$@"; do
    [[ "$arg" == "--status-only" ]] && STATUS_ONLY=true
    [[ "$arg" == "--dry-run" ]] && DRY_RUN=true
done

ERRORS=()

# 1. Verify we are in the releases repo root
if [ ! -f releases/example.yaml ]; then
    ERRORS+=("Not in submariner-io/releases root. Run: cd ~/go/src/github.com/submariner-io/releases")
fi

# 2. Verify gh can actually reach the API (do NOT print the token).
#
# Grepping `gh auth status` for "Logged in" is not enough: an expired GITHUB_TOKEN
# in the environment takes precedence over a valid keyring login, so the status
# output still shows a logged-in account while every API call returns 401.
#
# Probe with the credential the *release* will use, not whichever one this shell
# happens to prefer. `gh` resolves GH_TOKEN ahead of GITHUB_TOKEN (see
# `gh help environment`), but Dapper forwards only GITHUB_TOKEN
# (Dockerfile.dapper DAPPER_ENV) and release.sh's `expect_env GITHUB_TOKEN`
# requires it. With a valid GH_TOKEN and an expired GITHUB_TOKEN, a naive probe
# reports OK here and the release then dies inside the container on
# `gh repo view`.
gh_probe() {
    if [ -n "${GITHUB_TOKEN:-}" ]; then
        env -u GH_TOKEN gh api repos/"${ORG:-submariner-io}"/releases --jq '.name'
    else
        gh api repos/"${ORG:-submariner-io}"/releases --jq '.name'
    fi
}

# Recovering the stored credential has to bypass GITHUB_TOKEN: with it set, a
# bare `gh auth token` hands the same expired value straight back. GH_TOKEN is
# deliberately left in place — when it is the only credential present it is the
# one worth copying, and unsetting it would send `gh` to a keyring login that
# may not exist, leaving GITHUB_TOKEN empty and the next run failing identically.
# shellcheck disable=SC2016  # literal text for the user to copy, not expanded here
TOKEN_HINT='export GITHUB_TOKEN=$(env -u GITHUB_TOKEN gh auth token --hostname github.com)'

# Only a rejected credential justifies the token hint. A 404 from a mistyped ORG,
# a missing scope, or no network all fail the probe too, and pointing those at a
# token refresh sends the user after the wrong problem — so report what gh said.
if ! PROBE_ERR=$(gh_probe 2>&1 >/dev/null); then
    if grep -qE '\(HTTP 401\)|Bad credentials' <<<"$PROBE_ERR"; then
        if [ -n "${GITHUB_TOKEN:-}" ]; then
            ERRORS+=("GITHUB_TOKEN is set but GitHub rejected it — it is likely expired. Run: ${TOKEN_HINT}")
        else
            ERRORS+=("GitHub rejected the stored credential. Run: gh auth login")
        fi
    else
        ERRORS+=("gh cannot reach the GitHub API: ${PROBE_ERR%%$'\n'*}")
    fi
else
    echo "gh auth: OK"
fi

# 3. Verify GITHUB_TOKEN is set (required by make release inside Dapper; not needed for --status or --dry-run)
if [ "$STATUS_ONLY" = false ] && [ "$DRY_RUN" = false ]; then
    if [ -z "${GITHUB_TOKEN:-}" ]; then
        ERRORS+=("GITHUB_TOKEN not set. Run: ${TOKEN_HINT}")
    else
        echo "GITHUB_TOKEN: set"
    fi
fi

# 4. Verify Docker is available (make release runs inside Dapper container)
if [ "$STATUS_ONLY" = false ] && [ "$DRY_RUN" = false ]; then
    if ! docker info >/dev/null 2>&1; then
        ERRORS+=("Docker not available. make release requires Docker (Dapper).")
    else
        echo "Docker: OK"
    fi
fi

# 5. Verify skopeo is available (used for quay.io image verification)
if ! command -v skopeo >/dev/null 2>&1; then
    ERRORS+=("skopeo not found. Install skopeo.")
fi

# 6. Verify jq is available (used for parsing GitHub API responses)
if ! command -v jq >/dev/null 2>&1; then
    ERRORS+=("jq not found. Install jq.")
fi

# 7. Verify yq is available (used to read release YAML)
if ! command -v yq >/dev/null 2>&1; then
    ERRORS+=("yq not found. Install yq.")
fi

if [ ${#ERRORS[@]} -gt 0 ]; then
    for ERR in "${ERRORS[@]}"; do
        echo "ERROR: $ERR"
    done
    exit 1
fi

echo "All prerequisites OK."
