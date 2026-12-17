---
name: create-release
description: Drive the Submariner upstream release state machine (branch → shipyard → admiral → projects → installers → released). Monitors dependency PRs and CI, advances stages when ready. Use with /loop for hands-free operation.
version: 1.1.0
argument-hint: "<version> [--status] [--dry-run]"
user-invocable: true
allowed-tools: Bash, Read
---

# Create Release

Drives the Submariner upstream release through all 6 stages:
**branch → shipyard → admiral → projects → installers → released**

Each invocation checks the current state, monitors prerequisite PRs, and advances
to the next stage when ready. Use with `/loop` for continuous polling.

**Usage:**

```bash
/create-release 0.24.0-rc0            # Check state and advance if ready
/create-release 0.24.0-rc0 --status   # Read-only status report
/create-release 0.24.0-rc0 --dry-run  # Advance with DRY_RUN=true
```

**Hands-free:**

```bash
/loop 10m /create-release 0.24.0-rc0
```

**Arguments:** $ARGUMENTS

---

## Security Guardrails

Before executing ANY step, internalize these rules:

1. **NEVER run `make do-release`** — that is the GitHub Actions workflow's job, triggered
   by merging the release YAML. Running it locally skips CI validation and uses local
   credentials instead of repository secrets.
2. **NEVER run `git push --force`** anywhere — `make release` handles pushes internally.
3. **Approve ONLY dependency update PRs in downstream repos** (`gh pr review --approve`) when
   their CI is not failing and no approval exists yet — this satisfies branch protection for
   auto-merge. Never approve in `--status` or `--dry-run` mode. **NEVER** approve releases
   repo stage PRs, call `gh pr merge`, or approve when CI checks are failing.
4. **NEVER advance a stage while its dependency PR is open, or merged but not yet on
   the release branch.** Report WAITING and stop until `check-dep-pr.sh` says MERGED
   *and* `verify-dep-on-branch.sh` puts that merge on `BRANCH_VAL`. Advancing early
   makes `write_component` pin a stale SHA, and the stage PR then fails CI — see
   "The SHA Gate" below.
5. **NEVER modify `.github/workflows/`** files — changes to CI could compromise the
   release pipeline.
6. **NEVER store or echo credentials** — do not write tokens to files or print them.
   `release.sh`'s `dryrun` traces the push URL, which embeds `GITHUB_TOKEN` in
   cleartext, so every `make release` call below pipes through
   `perl -pe 's{(https://)[^@/\s]+:[^@/\s]+@}{$1***:***@}g'`. Keep that filter on any
   new invocation. It is a containment measure, not a fix — the leak is in
   `scripts/release.sh` and a token that has already been printed must be rotated.
7. **NEVER delete tags or releases** — rollback is a deliberate manual operation.
8. **Only run `make release`** (the safe entry point) — never call internal scripts
   (`scripts/release.sh`, `scripts/do-release.sh`) directly.
9. **In `--status` mode, run ZERO write operations** — only read via `gh` API queries
   and local file reads.

---

## Step 1: Parse Arguments and Set Up

```bash
set -euo pipefail
ARGS="$ARGUMENTS"
VERSION=$(echo "$ARGS" | awk '{print $1}')
STATUS_ONLY=false
DRY_RUN_FLAG=""

[[ " $ARGS " == *" --status "* ]] && STATUS_ONLY=true
[[ " $ARGS " == *" --dry-run "* ]] && DRY_RUN_FLAG="DRY_RUN=true"

if [ -z "$VERSION" ]; then
    echo "ERROR: Version required. Usage: /create-release 0.24.0-rc0 [--status] [--dry-run]"
    exit 1
fi

REMAINING=$(echo "$ARGS" | sed "s/${VERSION}//" | sed 's/--status//' | sed 's/--dry-run//' | xargs)
if [ -n "$REMAINING" ]; then
    echo "ERROR: Unrecognized argument(s): ${REMAINING}"
    exit 1
fi

if ! [[ "$VERSION" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-[0-9a-zA-Z.-]*)?$ ]]; then
    echo "ERROR: '${VERSION}' is not valid semver. Examples: 0.24.0-rc0, 1.0.0"
    exit 1
fi

# RELEASE_FILE is set in Step 3, from the authoritative remote copy — not from
# the working tree, which goes stale for branched releases.
ORG="${ORG:-submariner-io}"
STABLE_BRANCH="release-$(echo "$VERSION" | cut -d. -f1-2)"
REPO_ROOT=$(git rev-parse --show-toplevel)

# Only approve dep PRs in live mode (not --status or --dry-run)
APPROVE_FLAG=""
if [ "$STATUS_ONLY" = false ] && [ -z "$DRY_RUN_FLAG" ]; then
    APPROVE_FLAG="--approve"
fi

# Helper scripts live on devel branch; use worktree if on another branch.
# Never create a worktree in --status mode (git worktree add writes to .git/).
CURRENT_BRANCH=$(git branch --show-current)
SKILL_SCRIPTS_REL=".claude/skills/create-release/scripts"
if [ "$CURRENT_BRANCH" = "devel" ]; then
    SCRIPTS="${REPO_ROOT}/${SKILL_SCRIPTS_REL}"
else
    # Must differ from STATE_DIR below. Testing `-d` on a path that something
    # else also creates makes the worktree silently never materialise.
    WORKTREE_PATH="/tmp/releases-create-release-worktree"
    if [ ! -d "${WORKTREE_PATH}/.git" ]; then
        if [ "$STATUS_ONLY" = true ]; then
            echo "ERROR: Worktree not initialised. Run /create-release ${VERSION} once (without --status) to set up the worktree, then re-run with --status."
            exit 1
        fi
        # --detach is required: `git worktree add <path> devel` checks out the
        # *branch*, which then belongs to this worktree, and `git checkout devel`
        # in the main clone fails with "already used by worktree at ...". We only
        # need the files, so take a detached copy and leave the branch free.
        rm -rf "$WORKTREE_PATH"
        git worktree prune
        git worktree add --detach "$WORKTREE_PATH" devel 2>/dev/null || true
    fi
    SCRIPTS="${WORKTREE_PATH}/${SKILL_SCRIPTS_REL}"
fi

if [ ! -d "$SCRIPTS" ]; then
    echo "ERROR: Scripts directory not found at ${SCRIPTS}"
    exit 1
fi

echo "VERSION=${VERSION} STATUS_ONLY=${STATUS_ONLY} DRY_RUN=${DRY_RUN_FLAG:-none}"
echo "SCRIPTS=${SCRIPTS}"
```

## Step 2: Verify Prerequisites

```bash
PREREQ_FLAGS=""
[ "$STATUS_ONLY" = true ] && PREREQ_FLAGS="--status-only"
[ -n "$DRY_RUN_FLAG" ] && PREREQ_FLAGS="$PREREQ_FLAGS --dry-run"
"$SCRIPTS/check-prereqs.sh" $PREREQ_FLAGS
```

## Step 3: Determine Current State

**Never read the stage from the local working tree.** The release YAML on `devel`
goes stale: once an `rc0` release creates the stable branch, every later stage PR
targets `release-X.Y`, so the `devel` copy stays at `status: branch` forever. GA and
z-release YAMLs never land on `devel` at all. `read-release-state.sh` resolves the
authoritative copy over the API.

It also writes the resolved YAML to `RELEASE_FILE`, so the component SHAs that
`verify-images.sh` greps come from the authoritative copy too:

`STATE_DIR` holds scratch state (resolved YAML, SHA checkpoints). It must **not** be
`WORKTREE_PATH` — see Step 1.

```bash
STATE_DIR="/tmp/releases-create-release-state"
mkdir -p "$STATE_DIR"
RELEASE_FILE="${STATE_DIR}/v${VERSION}.resolved.yaml"
rm -f "$RELEASE_FILE"

STATE_OUT=$("$SCRIPTS/read-release-state.sh" "$ORG" "$VERSION" "$RELEASE_FILE")
echo "$STATE_OUT"
STATUS=$(echo "$STATE_OUT" | sed -n 's/^STATUS=//p')
BRANCH_VAL=$(echo "$STATE_OUT" | sed -n 's/^BRANCH=//p')
echo "STATE: ${STATUS}  BRANCH: ${BRANCH_VAL}"
```

Check for in-flight PRs and recent workflow runs:

```bash
echo ""
echo "=== Open release PRs ==="
gh pr list --repo "${ORG}/releases" --label automated --state open \
    --json number,title,url,createdAt \
    --jq ".[] | select(.title | contains(\"${VERSION}\")) | \"\(.number) \(.title) \(.url)\""

echo ""
echo "=== Recent release workflow runs ==="
gh run list --repo "${ORG}/releases" --workflow "release.yml" --limit 10 \
    --json status,conclusion,createdAt,displayTitle \
    --jq ".[] | select(.displayTitle | contains(\"${VERSION}\")) | \"\(.status)/\(.conclusion // \"—\") \(.createdAt) \(.displayTitle)\""
```

After running the above, decide which state handler applies.

Set `BASE_BRANCH_ARG` for use in all `make release` calls — required for z-releases and RCs after the stable branch exists:

```bash
BASE_BRANCH_ARG=""
[ "$BRANCH_VAL" != "devel" ] && BASE_BRANCH_ARG="BASE_BRANCH=${BRANCH_VAL}"
```

**Checkout guard.** `release.sh`'s `sync_upstream` runs `git rebase upstream_releases/${BASE_BRANCH}`
on whatever branch is checked out. Advancing a branched release from a `devel` checkout
would rewrite local `devel` onto `release-X.Y`. Refuse to advance unless the checkout
matches — reading status is still safe:

```bash
if [ "$BRANCH_VAL" != "devel" ] && [ "$CURRENT_BRANCH" != "$BRANCH_VAL" ] \
   && [ "$STATUS_ONLY" = false ]; then
    echo "ERROR: Release ${VERSION} is based on '${BRANCH_VAL}' but the checkout is on '${CURRENT_BRANCH}'."
    echo "       'make release' would rebase '${CURRENT_BRANCH}' onto '${BRANCH_VAL}'."
    echo "       Run: git checkout ${BRANCH_VAL} && git pull  (then re-run this skill)"
    exit 1
fi
```

**Upstream-sync guard.** Matching the branch *name* is not enough. `create_pr` pushes
local `HEAD`, so any commit on the checkout that upstream does not have is swept into the
release PR — and `sync_upstream`'s `git rebase` will either conflict or silently recreate
a commit upstream already rebased away. During 0.26 the checkout sat 1 ahead / 1 behind
upstream on five separate advances, each time with an identical tree: the stage commit had
been rebased on merge, leaving a local duplicate. Refuse to advance while ahead:

```bash
if [ "$STATUS_ONLY" = false ]; then
    git fetch upstream_releases "$BRANCH_VAL" --quiet
    AHEAD=$(git rev-list --count "upstream_releases/${BRANCH_VAL}..HEAD")
    if [ "$AHEAD" -gt 0 ]; then
        echo "ERROR: checkout is ${AHEAD} commit(s) ahead of upstream_releases/${BRANCH_VAL}."
        echo "       'make release' pushes local HEAD, so those commits would land in the release PR."
        if [ -z "$(git status --porcelain --untracked-files=no)" ] \
           && [ -z "$(git diff --stat HEAD "upstream_releases/${BRANCH_VAL}")" ]; then
            echo "       Trees are identical and nothing is modified locally — this is the"
            echo "       post-merge rebase duplicate. Safe to run:"
            echo "         git reset --hard upstream_releases/${BRANCH_VAL}"
        else
            echo "       The checkout has real local work. Inspect it before discarding:"
            echo "         git log upstream_releases/${BRANCH_VAL}..HEAD"
        fi
        exit 1
    fi
fi
```

Diagnosing the two cases separately matters: the duplicate is safe to discard, but real
local work is not, and the fix for one destroys the other.

---

## The SHA Gate (applies to every advance)

`make release` records each component at the branch HEAD it reads at that moment.
Two independent checks then re-validate that SHA *later*, when the stage PR runs CI:

- `.github/workflows/verify-component-shas.yml` — fails the PR if any added/updated
  component SHA no longer equals the branch HEAD.
- `scripts/validate.sh` → `validate_project_commits` — same check, inside `make validate`.

So advancing too early produces a stage PR that cannot pass CI. Before every advance:

1. `verify-dep-on-branch.sh` — the merged dependency PR's merge commit is on (or an
   ancestor of) the branch tip, so the SHA about to be recorded includes the bump.
2. `check-sha-stability.sh` — the branch HEAD is unchanged across two consecutive
   polls, so post-merge CI is no longer pushing commits.
3. `verify-pending-images.sh` — the `<branch>-<sha12>` images for the SHAs *about to
   be recorded* already exist on quay.io. The same push that moved the branch HEAD
   started those builds, so a SHA becomes pinnable 10–15 minutes before its images
   are pullable, and a stage PR created in that window fails E2E on a missing tag.
   Note this is a different question from `verify-images.sh`, which checks the
   *version*-tagged images of the stage already recorded.

Both gates apply on **all** release types, including `devel`-based milestone releases
— `verify-component-shas.yml` runs on every pull request regardless of base branch.

---

## The Open Stage-PR Gate (applies to every advance)

A stage advance is not complete when `make release` returns — it completes when the stage
PR merges and `do-release` writes the next status. Between those two points the state file
still reads the *previous* stage, so a poll tick re-enters the previous handler, finds its
dependency gates still satisfied, and calls `make release` again. `create_pr` pushes with
`-f` to the same `releasing-<version>` branch, so that second call **force-pushes over the
open stage PR** — discarding its review approvals and restarting its CI, or worse, retargeting
it at a newly-read set of component SHAs.

This gate existed only in the `branch` handler. During 0.26 the condition arose three times
from `shipyard` onward, each time against a stage PR that was open and already validated;
all three were declined by hand. Evaluate it once, before any handler runs:

```bash
OPEN_STAGE_PR=$(gh pr list --repo "${ORG}/releases" --label automated --state open \
    --json number,title,url \
    --jq ".[] | select(.title | contains(\"${VERSION}\")) | \"\(.number) \(.url)\"")

if [ -n "$OPEN_STAGE_PR" ] && [ "$STATUS_ONLY" = false ]; then
    echo "WAITING: a stage PR for ${VERSION} is already open — not advancing."
    echo "  ${OPEN_STAGE_PR}"
    echo "  'make release' force-pushes the release branch and would overwrite it."
    exit 0
fi
```

Every handler below assumes this has already run. Keep the check here rather than repeating
it per handler: the failure mode is identical in all of them, and a per-handler copy is what
let it go missing from five of the six in the first place.

---

## State Handlers

### not-started → Initiate Release

```bash
if [ "$STATUS_ONLY" = true ]; then
    echo "STATUS: Release not yet initiated. Run without --status to create."
    exit 0
fi

# An already-open initiating PR is caught by the Open Stage-PR Gate above.
echo ">>> Initiating release v${VERSION}..."
make release VERSION="${VERSION}" $BASE_BRANCH_ARG $DRY_RUN_FLAG 2>&1 \
    | perl -pe 's{(https://)[^@/\s]+:[^@/\s]+@}{$1***:***@}g'
echo ">>> Initial release PR created. Waiting for CI + merge."
```

### branch → Wait for Branch Creation, Then Advance

`release_branch` in `do-release.sh` branches the `releases` repo itself as well as the
8 projects, and the next stage PR targets `releases@release-X.Y` — so all 9 must exist.

```bash
BRANCH_COUNT=0
BRANCH_TOTAL=9
for REPO in releases shipyard admiral submariner lighthouse cloud-prepare submariner-operator subctl submariner-charts; do
    if gh api "repos/${ORG}/${REPO}/branches/${STABLE_BRANCH}" --jq '.name' >/dev/null 2>&1; then
        echo "  ${REPO}: ${STABLE_BRANCH} exists"
        BRANCH_COUNT=$((BRANCH_COUNT + 1))
    else
        echo "  ${REPO}: ${STABLE_BRANCH} NOT FOUND"
    fi
done
echo "Branches: ${BRANCH_COUNT}/${BRANCH_TOTAL}"

if [ "$BRANCH_COUNT" -lt "$BRANCH_TOTAL" ]; then
    echo "WAITING: Not all branches created yet."
    exit 0
fi

# An open stage PR is caught by the Open Stage-PR Gate above.
if [ "$STATUS_ONLY" = true ]; then
    echo "STATUS: All branches exist. Run without --status to advance to shipyard."
else
    # advance_to_shipyard records shipyard@${BRANCH_VAL} HEAD; adjust_shipyard
    # just pushed to that branch, so let it settle first.
    if ! "$SCRIPTS/check-sha-stability.sh" "$ORG" "$BRANCH_VAL" shipyard; then
        exit 0
    fi
    # The shipyard base image for the SHA about to be pinned. On rc0 this build
    # takes ~1 h and the stage PR cannot pass before it lands.
    "$SCRIPTS/verify-pending-images.sh" "$ORG" "$BRANCH_VAL" shipyard || exit 0
    echo ">>> All branches created. Advancing to shipyard..."
    make release VERSION="${VERSION}" $BASE_BRANCH_ARG $DRY_RUN_FLAG 2>&1 \
    | perl -pe 's{(https://)[^@/\s]+:[^@/\s]+@}{$1***:***@}g'
fi
```

### shipyard → Wait for Admiral Dependency PR, Then Advance

```bash
# Check shipyard release
echo "--- Shipyard release ---"
SHIPYARD_RELEASE_OK=false
if REL_INFO=$(gh release view "v${VERSION}" --repo "${ORG}/shipyard" \
    --json tagName,publishedAt --jq '"\(.tagName) published \(.publishedAt)"' 2>/dev/null); then
    echo "$REL_INFO"; SHIPYARD_RELEASE_OK=true
else
    echo "NOT YET RELEASED"
fi

# Check admiral dep PR
echo ""
echo "--- Admiral dependency PR ---"
ADMIRAL_PR_URL=$("$SCRIPTS/find-dep-pr.sh" "$ORG" "$VERSION" "$BRANCH_VAL" "shipyard" "admiral")
READY=false
if "$SCRIPTS/check-dep-pr.sh" "$ORG" "admiral" "$VERSION" "$BRANCH_VAL" "${ADMIRAL_PR_URL:-"-"}" $APPROVE_FLAG; then
    # check-dep-pr.sh runs its own fallback search, so it can report MERGED while
    # our URL is still empty — find-dep-pr.sh's primary query has no `|| true`
    # under pipefail, so one transient gh failure returns nothing. Re-resolve
    # first: verify-dep-on-branch.sh hard-errors on "-" and the stage would
    # stall with no advance and no explanation. Same pattern in every stage.
    [ -z "${ADMIRAL_PR_URL:-}" ] && \
        ADMIRAL_PR_URL=$("$SCRIPTS/find-dep-pr.sh" "$ORG" "$VERSION" "$BRANCH_VAL" "shipyard" "admiral")
    if "$SCRIPTS/verify-dep-on-branch.sh" "$ORG" admiral "$BRANCH_VAL" "${ADMIRAL_PR_URL:-"-"}"; then
        READY=true
    fi
fi

# Advance when ready
if [ "$READY" = true ] && [ "$STATUS_ONLY" = true ]; then
    echo "STATUS: Admiral dep PR merged and on ${BRANCH_VAL}. Run without --status to advance."
elif [ "$READY" = true ]; then
    if [ "$SHIPYARD_RELEASE_OK" = false ]; then
        echo "WAITING: Shipyard GitHub release not yet published."; exit 0
    fi
    # advance_to_admiral records admiral@${BRANCH_VAL} HEAD. See "The SHA Gate" above.
    "$SCRIPTS/check-sha-stability.sh" "$ORG" "$BRANCH_VAL" admiral || exit 0
    "$SCRIPTS/verify-pending-images.sh" "$ORG" "$BRANCH_VAL" admiral || exit 0
    if "$SCRIPTS/verify-images.sh" "$ORG" "$VERSION" "shipyard"; then
        echo ">>> Images verified. Advancing to admiral..."
        make release VERSION="${VERSION}" $BASE_BRANCH_ARG $DRY_RUN_FLAG 2>&1 \
    | perl -pe 's{(https://)[^@/\s]+:[^@/\s]+@}{$1***:***@}g'
    else
        echo "WAITING: Shipyard images not yet on quay.io."
    fi
else
    echo "WAITING: Admiral dep PR is not merged onto ${BRANCH_VAL} — do NOT advance to admiral."
fi
```

### admiral → Wait for 3 Project Dependency PRs, Then Advance

```bash
# Check admiral release
echo "--- Admiral release ---"
ADMIRAL_RELEASE_OK=false
if REL_INFO=$(gh release view "v${VERSION}" --repo "${ORG}/admiral" \
    --json tagName,publishedAt --jq '"\(.tagName) published \(.publishedAt)"' 2>/dev/null); then
    echo "$REL_INFO"; ADMIRAL_RELEASE_OK=true
else
    echo "NOT YET RELEASED"
fi

# Check dep PRs for cloud-prepare, lighthouse, submariner
PROJECTS_READY=0
PROJECTS_TOTAL=3
for REPO in cloud-prepare lighthouse submariner; do
    echo ""
    echo "--- ${REPO} dependency PR ---"
    PR_URL=$("$SCRIPTS/find-dep-pr.sh" "$ORG" "$VERSION" "$BRANCH_VAL" "admiral" "$REPO")
    # Merged is not enough — the merge must also be on the branch tip's history,
    # since advance_to_projects records that branch HEAD. See "The SHA Gate".
    if "$SCRIPTS/check-dep-pr.sh" "$ORG" "$REPO" "$VERSION" "$BRANCH_VAL" "${PR_URL:-"-"}" $APPROVE_FLAG; then
        [ -z "${PR_URL:-}" ] && \
            PR_URL=$("$SCRIPTS/find-dep-pr.sh" "$ORG" "$VERSION" "$BRANCH_VAL" "admiral" "$REPO")
        if "$SCRIPTS/verify-dep-on-branch.sh" "$ORG" "$REPO" "$BRANCH_VAL" "${PR_URL:-"-"}"; then
            PROJECTS_READY=$((PROJECTS_READY + 1))
        fi
    fi
done
echo ""
echo "Project dependency PRs ready on ${BRANCH_VAL}: ${PROJECTS_READY}/${PROJECTS_TOTAL}"

# Advance when all 3 merged
if [ "$PROJECTS_READY" -eq "$PROJECTS_TOTAL" ] && [ "$STATUS_ONLY" = true ]; then
    echo "STATUS: All project dep PRs merged and on ${BRANCH_VAL}. Run without --status to advance."
elif [ "$PROJECTS_READY" -eq "$PROJECTS_TOTAL" ]; then
    if [ "$ADMIRAL_RELEASE_OK" = false ]; then
        echo "WAITING: Admiral GitHub release not yet published."; exit 0
    fi

    "$SCRIPTS/check-sha-stability.sh" "$ORG" "$BRANCH_VAL" cloud-prepare lighthouse submariner || exit 0

    # 0.26.0-rc1 PR #1584 failed here: E2E pulled submariner-route-agent at the
    # pinned SHA 68 s before that image published.
    "$SCRIPTS/verify-pending-images.sh" "$ORG" "$BRANCH_VAL" cloud-prepare lighthouse submariner || exit 0

    echo ">>> All project dependency PRs merged. Advancing to projects..."
    make release VERSION="${VERSION}" $BASE_BRANCH_ARG $DRY_RUN_FLAG 2>&1 \
    | perl -pe 's{(https://)[^@/\s]+:[^@/\s]+@}{$1***:***@}g'
else
    echo "WAITING: Not all project dep PRs are merged onto ${BRANCH_VAL} — do NOT advance to projects."
fi
```

### projects → Wait for Operator Dependency PR, Then Advance

```bash
# Check project releases
echo "--- Project releases ---"
PROJECTS_RELEASE_OK=true
for REPO in cloud-prepare lighthouse submariner; do
    if PROJ_REL=$(gh release view "v${VERSION}" --repo "${ORG}/${REPO}" \
        --json tagName --jq "\"${REPO}: \(.tagName)\"" 2>/dev/null); then
        echo "$PROJ_REL"
    else
        echo "${REPO}: NOT YET RELEASED"; PROJECTS_RELEASE_OK=false
    fi
done

# Check operator dep PR
echo ""
echo "--- Operator dependency PR ---"
OPERATOR_PR_URL=$("$SCRIPTS/find-dep-pr.sh" "$ORG" "$VERSION" "$BRANCH_VAL" "projects" "submariner-operator")
READY=false
if "$SCRIPTS/check-dep-pr.sh" "$ORG" "submariner-operator" "$VERSION" "$BRANCH_VAL" "${OPERATOR_PR_URL:-"-"}" $APPROVE_FLAG; then
    [ -z "${OPERATOR_PR_URL:-}" ] && \
        OPERATOR_PR_URL=$("$SCRIPTS/find-dep-pr.sh" "$ORG" "$VERSION" "$BRANCH_VAL" "projects" "submariner-operator")
    if "$SCRIPTS/verify-dep-on-branch.sh" "$ORG" submariner-operator "$BRANCH_VAL" "${OPERATOR_PR_URL:-"-"}"; then
        READY=true
    fi
fi

# Advance: verify project releases published + images ready
if [ "$READY" = true ] && [ "$STATUS_ONLY" = true ]; then
    echo "STATUS: Operator dep PR merged and on ${BRANCH_VAL}. Run without --status to advance."
elif [ "$READY" = true ]; then
    if [ "$PROJECTS_RELEASE_OK" = false ]; then
        echo "WAITING: One or more project GitHub releases not yet published."; exit 0
    fi
    # advance_to_installers records submariner-operator@${BRANCH_VAL} HEAD.
    "$SCRIPTS/check-sha-stability.sh" "$ORG" "$BRANCH_VAL" submariner-operator || exit 0
    # Show release image workflow status
    echo "--- Release Image workflows ---"
    IMAGE_TAG="${VERSION#v}"
    for REPO in cloud-prepare lighthouse submariner; do
        RUN=$(gh run list --repo "${ORG}/${REPO}" --event push --limit 20 \
            --json status,conclusion,headBranch,displayTitle \
            --jq ".[] | select(.headBranch == \"v${IMAGE_TAG}\")" \
            2>/dev/null | jq -s '.[0]' 2>/dev/null || true)
        if [ -z "$RUN" ] || [ "$RUN" = "null" ]; then
            echo "  ${REPO}: release workflow not yet triggered"
        else
            echo "  ${REPO}: $(echo "$RUN" | jq -r '"\(.displayTitle // "release"): \(.status)/\(.conclusion // "—")"' 2>/dev/null || echo "unknown")"
        fi
    done
    "$SCRIPTS/verify-pending-images.sh" "$ORG" "$BRANCH_VAL" submariner-operator || exit 0
    if "$SCRIPTS/verify-images.sh" "$ORG" "$VERSION" "projects" "$RELEASE_FILE"; then
        echo ">>> Images verified. Advancing to installers..."
        make release VERSION="${VERSION}" $BASE_BRANCH_ARG $DRY_RUN_FLAG 2>&1 \
    | perl -pe 's{(https://)[^@/\s]+:[^@/\s]+@}{$1***:***@}g'
    else
        echo "WAITING: Project images not yet on quay.io."
    fi
else
    echo "WAITING: Operator dep PR is not merged onto ${BRANCH_VAL} — do NOT advance to installers."
fi
```

### installers → Wait for Subctl + Charts Dependency PRs, Then Advance

```bash
# Check operator release
echo "--- Operator release ---"
OPERATOR_RELEASE_OK=false
if REL_INFO=$(gh release view "v${VERSION}" --repo "${ORG}/submariner-operator" \
    --json tagName,publishedAt --jq '"\(.tagName) published \(.publishedAt)"' 2>/dev/null); then
    echo "$REL_INFO"; OPERATOR_RELEASE_OK=true
else
    echo "NOT YET RELEASED"
fi

# Check dep PRs for subctl, submariner-charts
INST_READY=0
INST_TOTAL=2
for REPO in subctl submariner-charts; do
    echo ""
    echo "--- ${REPO} dependency PR ---"
    PR_URL=$("$SCRIPTS/find-dep-pr.sh" "$ORG" "$VERSION" "$BRANCH_VAL" "installers" "$REPO")
    if "$SCRIPTS/check-dep-pr.sh" "$ORG" "$REPO" "$VERSION" "$BRANCH_VAL" "${PR_URL:-"-"}" $APPROVE_FLAG; then
        [ -z "${PR_URL:-}" ] && \
            PR_URL=$("$SCRIPTS/find-dep-pr.sh" "$ORG" "$VERSION" "$BRANCH_VAL" "installers" "$REPO")
        if "$SCRIPTS/verify-dep-on-branch.sh" "$ORG" "$REPO" "$BRANCH_VAL" "${PR_URL:-"-"}"; then
            INST_READY=$((INST_READY + 1))
        fi
    fi
done
echo ""
echo "Installer dependency PRs ready on ${BRANCH_VAL}: ${INST_READY}/${INST_TOTAL}"

# Advance: verify operator release published + images ready
if [ "$INST_READY" -eq "$INST_TOTAL" ] && [ "$STATUS_ONLY" = true ]; then
    echo "STATUS: Installer dep PRs merged and on ${BRANCH_VAL}. Run without --status to advance."
elif [ "$INST_READY" -eq "$INST_TOTAL" ]; then
    if [ "$OPERATOR_RELEASE_OK" = false ]; then
        echo "WAITING: Operator GitHub release not yet published."; exit 0
    fi
    # advance_to_released records subctl + submariner-charts @${BRANCH_VAL} HEAD.
    "$SCRIPTS/check-sha-stability.sh" "$ORG" "$BRANCH_VAL" subctl submariner-charts || exit 0
    echo "--- Release Image workflows ---"
    IMAGE_TAG="${VERSION#v}"
    for REPO in submariner-operator subctl; do
        RUN=$(gh run list --repo "${ORG}/${REPO}" --event push --limit 20 \
            --json status,conclusion,headBranch,displayTitle \
            --jq ".[] | select(.headBranch == \"v${IMAGE_TAG}\")" \
            2>/dev/null | jq -s '.[0]' 2>/dev/null || true)
        if [ -z "$RUN" ] || [ "$RUN" = "null" ]; then
            echo "  ${REPO}: release workflow not yet triggered"
        else
            echo "  ${REPO}: $(echo "$RUN" | jq -r '"\(.displayTitle // "release"): \(.status)/\(.conclusion // "—")"' 2>/dev/null || echo "unknown")"
        fi
    done
    "$SCRIPTS/verify-pending-images.sh" "$ORG" "$BRANCH_VAL" subctl submariner-charts || exit 0
    if "$SCRIPTS/verify-images.sh" "$ORG" "$VERSION" "installers" "$RELEASE_FILE"; then
        echo ">>> Images verified. Advancing to released..."
        make release VERSION="${VERSION}" $BASE_BRANCH_ARG $DRY_RUN_FLAG 2>&1 \
    | perl -pe 's{(https://)[^@/\s]+:[^@/\s]+@}{$1***:***@}g'
    else
        echo "WAITING: Installer images not yet on quay.io."
    fi
else
    echo "WAITING: Not all installer dep PRs are merged onto ${BRANCH_VAL} — do NOT advance to released."
fi
```

### released → Verify Final Artifacts

The `released` stage: `do-release.sh` cross-compiles subctl, creates the final GitHub
release with binaries, and tags all remaining projects.

```bash
echo "=== Final Release Verification ==="

# GitHub release on releases repo (includes subctl binaries)
echo "--- GitHub Release (releases repo) ---"
RELEASES_RELEASE=$(gh release view "v${VERSION}" --repo "${ORG}/releases" \
    --json tagName,publishedAt,assets 2>/dev/null || true)
if [ -z "$RELEASES_RELEASE" ]; then
    echo "NOT FOUND — do-release may still be running"
    RELEASE_OK=false
else
    echo "$RELEASES_RELEASE" | jq '{tag: .tagName, published: .publishedAt, assets: [.assets[].name]}'
    RELEASE_OK=true
    BINARIES_OK=true
    # Assets are named subctl-v<version>-<os>-<arch>.tar.{gz,xz} — e.g.
    # subctl-v0.25.0-linux-amd64.tar.gz — so match on the platform suffix,
    # not on a "subctl-<os>" prefix, which never occurs.
    echo "--- subctl binary assets ---"
    for PLATFORM in linux-amd64 linux-arm64 linux-arm linux-ppc64le linux-s390x \
                    darwin-amd64 darwin-arm64 windows-amd64; do
        if echo "$RELEASES_RELEASE" \
            | jq -e --arg p "subctl-v${VERSION}-${PLATFORM}" \
                '.assets[] | select(.name | startswith($p))' >/dev/null 2>&1; then
            echo "  OK  ${PLATFORM}"
        else
            echo "  MISSING  subctl-v${VERSION}-${PLATFORM}.tar.*"; BINARIES_OK=false
        fi
    done
    if echo "$RELEASES_RELEASE" | jq -e '.assets[] | select(.name == "subctl-checksums.txt")' >/dev/null 2>&1; then
        echo "  OK  subctl-checksums.txt"
    else
        echo "  MISSING  subctl-checksums.txt"; BINARIES_OK=false
    fi
fi

# All 8 projects should be tagged
echo ""
echo "--- Project Tags ---"
TAG_COUNT=0
TAG_TOTAL=8
for REPO in shipyard admiral cloud-prepare lighthouse submariner submariner-operator subctl submariner-charts; do
    if gh release view "v${VERSION}" --repo "${ORG}/${REPO}" --json tagName --jq '.tagName' >/dev/null 2>&1; then
        echo "  OK  ${REPO}"; TAG_COUNT=$((TAG_COUNT + 1))
    else
        echo "  --  ${REPO}: not tagged"
    fi
done
echo "Tags: ${TAG_COUNT}/${TAG_TOTAL}"

# Container images and release workflows
echo ""
echo "--- Container Images (quay.io) ---"
IMAGE_TAG="${VERSION#v}"
echo "--- Release Image workflows ---"
for REPO in submariner lighthouse submariner-operator subctl; do
    RUN=$(gh run list --repo "${ORG}/${REPO}" --event push --limit 20 \
        --json status,conclusion,headBranch,displayTitle \
        --jq ".[] | select(.headBranch == \"v${IMAGE_TAG}\")" \
        2>/dev/null | jq -s '.[0]' 2>/dev/null || true)
    if [ -z "$RUN" ] || [ "$RUN" = "null" ]; then
        echo "  ${REPO}: release workflow not found for v${IMAGE_TAG}"
    else
        echo "  ${REPO}: $(echo "$RUN" | jq -r '"\(.displayTitle // "release"): \(.status)/\(.conclusion // "—")"' 2>/dev/null || echo "unknown")"
    fi
done

"$SCRIPTS/verify-images.sh" "$ORG" "$VERSION" "released" || IMAGES_COMPLETE=false

# Post-release workflow (krew index update)
echo ""
echo "--- Post-Release Workflow ---"
POST_RELEASE_OK=false
POST_RUN=$(gh run list --repo "${ORG}/releases" --workflow "post-release.yml" --limit 5 \
    --json status,conclusion,createdAt,displayTitle \
    --jq ".[] | select(.displayTitle | contains(\"${VERSION}\"))" 2>/dev/null | head -1 || true)
# post-release.yml fires on `release: published` for every release, pre-release or
# not; its krew-index step is then skipped unless the tag is the *latest* release
# (`if: github.ref_name == env.LATEST_TAG`). So a pre-release run still reports
# success — absence of a run only matters for a GA release.
if [ -z "$POST_RUN" ]; then
    if echo "$VERSION" | grep -qE '\-(rc|m)'; then
        echo "No post-release workflow run found for pre-release ${VERSION} (krew update not required)"
        POST_RELEASE_OK=true
    else
        echo "WAITING: Post-release workflow not yet triggered for stable release ${VERSION}"
    fi
else
    POST_STATUS=$(echo "$POST_RUN" | jq -r '"\(.status)/\(.conclusion // "—") \(.createdAt)"' 2>/dev/null || echo "unknown")
    echo "$POST_STATUS"
    if echo "$POST_RUN" | jq -e '.conclusion == "success"' >/dev/null 2>&1; then
        POST_RELEASE_OK=true
    elif echo "$POST_RUN" | jq -e '.status == "completed"' >/dev/null 2>&1; then
        echo "WARN: Post-release workflow completed but did not succeed — check manually"
    else
        echo "WAITING: Post-release workflow still running"
    fi
fi
```

If all 8 tags exist, GitHub release is published, images are OK, binaries present, and post-release succeeded (or absent for RCs):

```
Release v${VERSION} COMPLETE.

(If any image showed NOT FOUND or post-release failed, do NOT start downstream.)

Downstream next steps:
  cd ~/konflux/submariner-release-management
  /bundle-image-update ${VERSION}
```

If do-release is still running, report waiting.

---

## Error Handling

When a dependency PR has failing CI, report the failure but do NOT attempt to fix it.

When `make release` fails, print the error, do NOT retry, suggest checking `git status`.

When `do-release` GitHub Actions fails:
```bash
FAILED_RUN=$(gh run list --repo "${ORG}/releases" --workflow "release.yml" \
    --status failure --limit 1 --json databaseId --jq '.[0].databaseId')
if [ -n "$FAILED_RUN" ]; then
    echo "FAILED workflow run:"
    gh run view --repo "${ORG}/releases" "$FAILED_RUN" --log-failed 2>/dev/null | tail -30
fi
```

---

## Notes

- `make release` runs inside a Dapper container (Docker required)
- `do-release.sh` is idempotent: it skips already-tagged repos
- Auto-merge is enabled on all release PRs; dependency PRs are labeled `automated`
- CI typically takes 20-40 minutes per repo; full release takes 20-24 hours
- A 10-minute `/loop` interval stays under GitHub API rate limits (~72 calls/hr vs 5000/hr)
- Transient errors: skill reports and waits, next `/loop` tick retries. Persistent failures (CI blocked, do-release failed): human intervention required.
- Helper scripts loaded from `devel` branch via worktree at
  `/tmp/releases-create-release-worktree/` — the stable branches do not carry `.claude/`.
  Scratch state (resolved YAML, SHA checkpoints) goes in
  `/tmp/releases-create-release-state/`; the two paths must stay distinct
- Not every release passes through all 6 stages. `create_initial` in `scripts/release.sh`
  only writes `status: branch` for an `rc0`; every other version (`-m0`, GA, z-release)
  starts at `shipyard`. GA and z-release YAMLs are created directly on `release-X.Y`.
- Stage names and repo groupings come from `scripts/lib/utils`: `PROJECTS_PROJECTS`
  (cloud-prepare, lighthouse, submariner) → `projects`, `INSTALLER_PROJECTS`
  (submariner-operator) → `installers`, `RELEASED_PROJECTS` (subctl, submariner-charts)
  → `released`. Re-check that file if a stage's repo list looks wrong.
