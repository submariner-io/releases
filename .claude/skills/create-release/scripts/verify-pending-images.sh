#!/usr/bin/env bash
# verify-pending-images.sh — Verify quay.io images exist for the SHAs an advance
# is ABOUT to record, not the ones already in the release file.
#
# Usage: verify-pending-images.sh <org> <branch> <repo>...
#
# `make release` pins each component at the branch HEAD it reads at that moment,
# and the resulting stage PR's E2E immediately pulls images tagged
# <branch>-<sha12> for those components. The push that moved the branch HEAD also
# started those image builds, so for the first ~10-15 minutes after a dependency
# PR merges the SHA is pinnable but its images do not exist yet. The stage PR is
# then created into a guaranteed failure:
#
#   failed to resolve reference "quay.io/submariner/submariner-route-agent:\
#   release-0.26-cf89d0bec403": not found
#
# verify-images.sh cannot catch this: for an RC or GA it checks the *version*
# tag (0.26.0-rc1) of the *previous* stage's components, which says nothing about
# the SHA-tagged images the next stage PR will need.
#
# Call this with the repos the pending advance will pin:
#   branch     -> shipyard
#   shipyard   -> admiral
#   admiral    -> cloud-prepare lighthouse submariner
#   projects   -> submariner-operator
#   installers -> subctl submariner-charts
#
# Repos that publish no image (admiral, cloud-prepare, submariner-charts) are
# reported as such and do not affect the exit code.
#
# Exit codes: 0=all present (safe to advance), 1=one or more missing
set -euo pipefail

if [ "$#" -lt 3 ]; then
    echo "Usage: verify-pending-images.sh <org> <branch> <repo>..." >&2
    exit 2
fi

ORG="$1"
BRANCH="$2"
shift 2

# Images published by each repo's Release Images workflow.
images_for() {
    case "$1" in
        shipyard)            echo "shipyard-dapper-base" ;;
        submariner)          echo "submariner-gateway submariner-route-agent submariner-globalnet" ;;
        lighthouse)          echo "lighthouse-agent lighthouse-coredns" ;;
        submariner-operator) echo "submariner-operator" ;;
        subctl)              echo "subctl" ;;
        # admiral, cloud-prepare and submariner-charts publish no container image.
        *)                   echo "" ;;
    esac
}

ALL_OK=true

# Digest of an image reference.
#
# Must use `--raw`: plain `skopeo inspect` resolves a platform-specific instance
# out of the multi-arch index and dies on a macOS host with
#   no image found in image index for architecture "arm64" ... OS "darwin"
# `--raw` returns the index unchanged, and hashing those bytes gives the index
# digest — which is what we want to compare, and is platform-independent.
digest_of() {
    local raw
    raw=$(skopeo inspect --raw "$1" 2>/dev/null) || return 1
    [ -n "$raw" ] || return 1
    if command -v sha256sum >/dev/null 2>&1; then
        printf '%s' "$raw" | sha256sum | awk '{print $1}'
    else
        printf '%s' "$raw" | shasum -a 256 | awk '{print $1}'
    fi
}

for REPO in "$@"; do
    IMAGES=$(images_for "$REPO")
    if [ -z "$IMAGES" ]; then
        echo "  --  ${REPO}: publishes no image, nothing to verify"
        continue
    fi

    if ! SHA=$(gh api "repos/${ORG}/${REPO}/commits/${BRANCH}" --jq '.sha' 2>/dev/null); then
        echo "  ??  ${REPO}: could not read ${BRANCH} HEAD — treating as not ready"
        ALL_OK=false
        continue
    fi

    TAG="${BRANCH}-${SHA:0:12}"
    for IMAGE in $IMAGES; do
        if ! PINNED_DIGEST=$(digest_of "docker://quay.io/submariner/${IMAGE}:${TAG}"); then
            echo "  MISSING  quay.io/submariner/${IMAGE}:${TAG}"
            ALL_OK=false
            continue
        fi
        echo "  OK  quay.io/submariner/${IMAGE}:${TAG}"

        # The releases-repo E2E preloads PRELOAD_IMAGES at
        # DEFAULT_IMAGE_VERSION=$(BASE_BRANCH) (releases Makefile), i.e. the
        # *floating* <branch> tag. That tag always exists, so its staleness is
        # invisible: if it still points at the pre-bump commit, the stage PR's
        # E2E runs against an image without the dependency bump the stage
        # delivers, passes, and proves nothing. Require it to resolve to the
        # same digest as the pinned SHA tag.
        # Retry once: a single registry blip should not stall the release, but
        # an unreadable floating tag must not pass the gate either. Treating
        # "could not check" as "fresh" would admit a stage PR whose E2E then
        # resolves an older floating tag — exactly what this gate exists to stop.
        FLOATING_DIGEST=$(digest_of "docker://quay.io/submariner/${IMAGE}:${BRANCH}" || echo "")
        if [ -z "$FLOATING_DIGEST" ]; then
            sleep 5
            FLOATING_DIGEST=$(digest_of "docker://quay.io/submariner/${IMAGE}:${BRANCH}" || echo "")
        fi
        if [ -z "$FLOATING_DIGEST" ]; then
            echo "      UNREADABLE  floating tag :${BRANCH} — cannot confirm E2E will use the pinned build"
            ALL_OK=false
        elif [ "$FLOATING_DIGEST" != "$PINNED_DIGEST" ]; then
            echo "      STALE  :${BRANCH} still points elsewhere (${FLOATING_DIGEST:0:16}…)"
            echo "             E2E preloads this tag; it has not been repointed yet."
            ALL_OK=false
        fi
    done
done

if [ "$ALL_OK" = false ]; then
    echo "WAITING: images for the pending SHAs are still building."
    echo "  Advancing now would create a stage PR whose E2E cannot pass."
    exit 1
fi
