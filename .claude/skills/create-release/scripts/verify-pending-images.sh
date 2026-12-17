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
        if skopeo inspect --raw "docker://quay.io/submariner/${IMAGE}:${TAG}" >/dev/null 2>&1; then
            echo "  OK  quay.io/submariner/${IMAGE}:${TAG}"
        else
            echo "  MISSING  quay.io/submariner/${IMAGE}:${TAG}"
            ALL_OK=false
        fi
    done
done

if [ "$ALL_OK" = false ]; then
    echo "WAITING: images for the pending SHAs are still building."
    echo "  Advancing now would create a stage PR whose E2E cannot pass."
    exit 1
fi
