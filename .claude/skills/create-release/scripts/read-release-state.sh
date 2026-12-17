#!/usr/bin/env bash
# read-release-state.sh — Resolve the authoritative status/branch of a release.
#
# The local working tree is NOT a reliable source for release state:
#
#   * For a release that branches (`rc0`), the YAML is created on devel with
#     `status: branch`. Once the stable branch exists, every later stage PR
#     targets release-X.Y, so the devel copy stays frozen at `branch` forever.
#     (See releases/v0.25.0-rc0.yaml on devel: still `branch`, while
#     release-0.25 has it at `projects`.)
#   * For a GA or z-release, the YAML is created directly on release-X.Y and
#     never appears on devel at all.
#
# So we resolve against the remote: prefer the stable branch when it carries
# the file, otherwise devel, and only fall back to the working tree if the API
# is unreachable.
#
# Usage: read-release-state.sh <org> <version> [yaml_out_path]
# Output (KEY=value lines, safe to grep):
#   STATUS=not-started|branch|shipyard|admiral|projects|installers|released
#   BRANCH=<base branch that stage PRs target>
#   SOURCE=<ref the state was read from>
#   YAML=<yaml_out_path>   (only when yaml_out_path is given and state was found)
#
# When yaml_out_path is given, the resolved YAML is written there so callers
# (e.g. verify-images.sh, which greps component SHAs) read the authoritative
# copy rather than whatever happens to be in the working tree.
set -euo pipefail

ORG="$1"
VERSION="$2"
YAML_OUT="${3:-}"
FILE="releases/v${VERSION}.yaml"
STABLE_BRANCH="release-$(echo "$VERSION" | cut -d. -f1-2)"

# Only emit a body on HTTP success — on an error gh writes the response body to
# stdout too, which would otherwise be parsed as if it were the release YAML.
#
# Crucially, distinguish "the file is not on this ref" from "the read failed".
# Collapsing both to empty makes a transient API error indistinguishable from a
# genuinely absent YAML, and the caller then reports not-started for a release
# that is actually mid-flight. `make release` would sync, find the existing
# YAML and *advance* it — skipping every dependency and readiness gate this
# skill exists to enforce.
#
# Returns: 0 = found (body on stdout), 1 = genuinely absent, 2 = read failed.
fetch_yaml() {
    local ref="$1" out err
    err=$(mktemp)
    if out=$(gh api -H "Accept: application/vnd.github.raw" \
        "repos/${ORG}/releases/contents/${FILE}?ref=${ref}" 2>"$err"); then
        rm -f "$err"
        printf '%s' "$out"
        return 0
    fi
    if grep -qiE 'HTTP 404|Not Found|No commit found for the ref' "$err"; then
        rm -f "$err"
        return 1
    fi
    echo "ERROR: could not read ${FILE}@${ref}: $(tr '\n' ' ' <"$err" | cut -c1-200)" >&2
    rm -f "$err"
    return 2
}

# Wrapper so `set -e` does not abort on the non-zero returns above.
try_fetch() {
    set +e
    FETCHED=$(fetch_yaml "$1")
    FETCH_RC=$?
    set -e
}

YAML=""
SOURCE=""

# The stable branch, when it has the file, is always at least as advanced as devel.
try_fetch "$STABLE_BRANCH"
if [ "$FETCH_RC" -eq 2 ]; then
    echo "ERROR: aborting — cannot determine release state for v${VERSION}." >&2
    echo "       Reporting not-started on an unreadable ref would make the caller" >&2
    echo "       re-initiate a release that may already be in flight." >&2
    exit 1
elif [ "$FETCH_RC" -eq 0 ] && [ -n "$FETCHED" ]; then
    YAML="$FETCHED"
    SOURCE="$STABLE_BRANCH"
else
    try_fetch devel
    if [ "$FETCH_RC" -eq 2 ]; then
        echo "ERROR: aborting — cannot determine release state for v${VERSION}." >&2
        echo "       Reporting not-started on an unreadable ref would make the caller" >&2
        echo "       re-initiate a release that may already be in flight." >&2
        exit 1
    elif [ "$FETCH_RC" -eq 0 ] && [ -n "$FETCHED" ]; then
        YAML="$FETCHED"
        SOURCE="devel"
    fi
fi

# Only trust the working tree if the API gave us nothing at all — it may be
# offline, or the token may be missing.
if [ -z "$YAML" ] && [ -f "$FILE" ]; then
    if gh api "repos/${ORG}/releases" --jq '.name' >/dev/null 2>&1; then
        # API is reachable and the file genuinely does not exist on either ref:
        # a stale local file means an aborted `make release`. Say so.
        echo "WARN: ${FILE} exists locally but on neither devel nor ${STABLE_BRANCH}" >&2
        echo "WARN: treating the release as not-started — check for an uncommitted/aborted make release" >&2
    else
        YAML=$(cat "$FILE")
        SOURCE="local working tree (GitHub API unreachable)"
    fi
fi

if [ -z "$YAML" ]; then
    echo "STATUS=not-started"
    echo "BRANCH=devel"
    echo "SOURCE=none"
    exit 0
fi

STATUS=$(printf '%s\n' "$YAML" | yq -r '.status // ""')
BRANCH=$(printf '%s\n' "$YAML" | yq -r '.branch // "devel"')

if [ -z "$STATUS" ] || [ "$STATUS" = "null" ]; then
    echo "ERROR: ${FILE} on ${SOURCE} has no 'status' field" >&2
    exit 1
fi
[ -n "$BRANCH" ] && [ "$BRANCH" != "null" ] || BRANCH=devel

echo "STATUS=${STATUS}"
echo "BRANCH=${BRANCH}"
echo "SOURCE=${SOURCE}"
if [ -n "$YAML_OUT" ]; then
    printf '%s\n' "$YAML" > "$YAML_OUT"
    echo "YAML=${YAML_OUT}"
fi
printf '%s\n' "$YAML" | sed 's/^/  | /' >&2
