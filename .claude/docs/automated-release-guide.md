# Automated Upstream Release Guide

How to run a Submariner upstream release using the release engineer agent
and the `/create-release` skill in Claude Code.

## Prerequisites

### Tools

Install these before your first release:

- **Docker** — `make release` runs inside a Dapper container
- **gh** — GitHub CLI for API queries and authentication
- **yq** — YAML parser (used to read release state)
- **skopeo** — container image inspection (used for final verification)

### Repository

```bash
cd ~/go/src/github.com/submariner-io/releases
git checkout devel
git pull
```

**Which branch to check out.** Only an `rc0` starts on `devel`. Once the stable
branch exists — and for every GA or z-release, which are created on it directly —
check out `release-X.Y` instead:

```bash
git checkout release-0.25 && git pull
```

This matters: `make release` rebases the *current* branch onto `BASE_BRANCH`, so
advancing a branched release from a `devel` checkout rewrites your local `devel`.
The skill refuses to advance when the two disagree.

### Authentication

```bash
gh auth login            # one-time setup
gh auth status           # verify you're logged in
```

## Step-by-Step Release

### 1. Export your GitHub token

```bash
export GITHUB_TOKEN=$(gh auth token)
```

This is required by `make release`, which runs inside Docker and needs the
token passed through.

### 2. Verify Docker is running

```bash
docker info >/dev/null && echo "Docker: OK"
```

### 3. Check pre-release readiness (optional)

```bash
/create-release 0.24.0-rc0 --status
```

This is read-only. It shows whether a release is already in progress, what
stage it's at, and whether there are any open dependency PRs.

### 4. Start the release

```bash
/loop 10m /create-release 0.24.0-rc0
```

This does two things:

1. On the first run, creates the release YAML and opens the initial PR
2. Every 10 minutes after that, checks the current stage and advances
   when all prerequisites for the next stage are met

### 5. Wait

The release runs itself from here. A typical release takes **20-24 hours**,
almost entirely CI wait time. You can close your laptop — just leave the
Claude Code session running.

What happens automatically at each stage:

Not every release visits all six stages — only an `rc0` passes through `branch`.
A `-m0`, GA or z-release starts at `shipyard`.

| Stage | What CI Does | What the Agent Does Next |
|---|---|---|
| branch | Creates `release-X.Y` branches in `releases` + all 8 projects | Verifies all 9 branches exist, advances to shipyard |
| shipyard | Tags Shipyard, creates Admiral dependency PR | Waits for Admiral PR to merge, advances to admiral |
| admiral | Tags Admiral, creates 3 project dependency PRs | Waits for all 3 to merge, advances to projects |
| projects | Tags 3 projects, creates Operator dependency PR | Waits for Operator PR to merge, advances to installers |
| installers | Tags Operator, creates subctl + charts PRs | Waits for both to merge, advances to released |
| released | Tags remaining repos, builds subctl, pushes images | Verifies all artifacts, reports completion |

### 6. Check status anytime

Open a separate terminal or Claude Code session:

```bash
/create-release 0.24.0-rc0 --status
```

### 7. Start downstream (after completion)

When the agent reports the release is complete:

```bash
cd ~/konflux/submariner-release-management
/bundle-image-update 0.24.0-rc0
```

## Dry Run

Test the process without creating real PRs or tags:

```bash
/create-release 0.24.0-rc0 --dry-run
```

This passes `DRY_RUN=true` to `make release`.

## Troubleshooting

### CI fails on a dependency PR

The agent reports which checks failed and provides log URLs. You need to:

1. Investigate the failure in the failing repo
2. Push a fix to the PR branch
3. The auto-merge picks up the fix, and the next poll continues the release

The agent does not retry or fix CI failures — it waits for you.

### `make release` fails

Common causes:

- **Git tree not clean** — commit or stash your changes, pull latest devel
- **Docker not running** — start Docker
- **Token expired** — re-export: `export GITHUB_TOKEN=$(gh auth token)`

The agent prints the error and waits. Fix the issue, and the next poll retries.

### Release stuck (no progress for hours)

Run `--status` to see what's waiting. Possible causes:

- A dependency PR is open but CI hasn't started (check GitHub Actions queue)
- The `do-release` GitHub Actions workflow failed (check the Actions tab)
- A repo's CI is flaky and needs a manual re-run
- **A dependency PR is green and approved but auto-merge never fired.** Seen on both
  installer dependency PRs during 0.26.0-rc1, each idle about two hours until merged
  by hand. The skill now calls this out explicitly; it always needs a human.
- **Nothing is polling.** By far the largest single cost in 0.26 — 13 h 40 m of one
  release was an unattended overnight window with every gate already satisfied.

## Recurring manual steps

These are known, expected, and not yet automated. Budget for them.

### The operator bundle is not regenerated at branch cut

`do-release.sh` never runs `make bundle`, so the OLM bundle manifests under
`bundle/manifests/` keep the previous release's version after a stable branch is cut.
The first `submariner-operator` dependency PR of every cycle therefore fails
**Bundle validation**, and someone has to regenerate the bundle and amend it into the
bot's commit. This cost 1 h 50 m on 0.26.0-rc0 and has recurred for several releases.

Regenerate inside Dapper from a clone with tags present — the Makefile hardcodes a
Linux `operator-sdk` binary, so a direct `make bundle LOCAL_BUILD=1` fails on macOS,
and a clone without tags produces the wrong version:

```bash
git fetch origin --tags
make bundle                      # runs in Dapper
git add bundle/manifests/        # only the manifests; CSV churn is timestamps/SHAs
```

Automating this in `create_stable_branch` is tracked separately — it is a change to
the production release pipeline, not to this tooling.

### Vulnerability Scanning is advisory, not a gate

It is red on essentially every dependency PR and is **not** a required check. Branch
protection does not enforce it, and PRs merge with it failing. Do not treat it as a
blocker; the skill now classifies required and advisory failures separately and names
them, rather than reporting a bare `WAITING`.

### Wrong version

If you started with the wrong version and no PRs have merged yet, close the
open PR on `submariner-io/releases`, delete the release YAML, and start over.

If PRs have already merged, you'll need to manually clean up tags and branches.
This is rare and requires careful manual intervention.

## What the Agent Will Never Do

These guardrails are enforced by the skill:

- Run `make do-release` (that's GitHub Actions' job)
- Force-push to any branch
- Approve releases-repo stage PRs or call `gh pr merge` (auto-merge handles final merges)
- Note: the skill **does** automatically approve downstream dependency PRs (cloud-prepare, lighthouse, etc.) in live mode when their CI passes — this satisfies branch-protection for auto-merge
- Modify CI workflows
- Store or print credentials
- Delete tags or releases
- Retry failed CI without human decision

## File Locations

| File | Purpose |
|---|---|
| `.claude/skills/create-release/SKILL.md` | The skill that drives the state machine |
| `.claude/agents/release-engineer.md` | Agent persona with full context and constraints |
| `releases/v{VERSION}.yaml` | Release state file (created and updated by `make release`) |
| `scripts/release.sh` | Creates/advances the release YAML and PR |
| `scripts/do-release.sh` | Tags repos, pushes images (runs in GitHub Actions only) |
| `scripts/validate.sh` | Validates release YAML before merge |
