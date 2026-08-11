#!/usr/bin/env bash
# Bulk-enroll repositories into the org PR checks.
#
# This exists because datamunger-ai is on the GitHub Free plan, where
# organization rulesets (and therefore "required workflows", which would enroll
# every repo automatically) are not available. This script is the manual
# equivalent: it opens one PR per repo adding the caller workflow.
#
# Usage:
#   ./scripts/enroll.sh --dry-run                 # list what would happen
#   ./scripts/enroll.sh repo-a repo-b             # enroll specific repos
#   ./scripts/enroll.sh --all --limit 20          # enroll the 20 most recent repos
#
# Requires: gh, jq. Run from the repo root.

set -euo pipefail

ORG="datamunger-ai"
REF="v1"                      # tag of datamunger-ai/.github to pin callers to
BRANCH="ci/enroll-pr-checks"
DRY_RUN=false
ALL=false
LIMIT=200
RUNS_ON=""                    # e.g. self-hosted; empty leaves the workflow default
REPOS=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY_RUN=true; shift ;;
    --all)     ALL=true; shift ;;
    --limit)   LIMIT="$2"; shift 2 ;;
    --ref)     REF="$2"; shift 2 ;;
    --runs-on) RUNS_ON="$2"; shift 2 ;;
    -*)        echo "unknown flag: $1" >&2; exit 2 ;;
    *)         REPOS+=("$1"); shift ;;
  esac
done

if $ALL; then
  # while-read rather than mapfile: macOS ships bash 3.2, which has no mapfile.
  while IFS= read -r r; do
    [[ -n "$r" ]] && REPOS+=("$r")
  done < <(gh repo list "$ORG" --limit "$LIMIT" --no-archived --json name -q '.[].name')
fi

if [[ ${#REPOS[@]} -eq 0 ]]; then
  echo "No repos given. Pass names, or --all." >&2
  exit 2
fi

# Pick Semgrep rulesets from what the repo actually contains. A wrong ruleset id
# fails the whole scan, so only ids verified to resolve are ever emitted — each of
# the ids below returns 200 from https://semgrep.dev/c/p/<id>, the endpoint Semgrep
# itself fetches. `p/express` and `p/prisma` return 404 and must never be added.
#
# The tests are additive rather than an if/elif chain: this org has repos that are
# Python and TypeScript at once (sentinel_device ships a `proto-ts` client next to a
# `pyproject.toml`), and the first-match-wins version silently dropped the second
# language's rules.
#
# No `p/nestjs` branch: nothing in datamunger-ai is NestJS. Add it back if that
# changes — the id is real.
detect_rulesets() {
  local repo="$1" out='p/default p/owasp-top-ten p/secrets'
  local files pkg
  files=$(gh api "repos/$ORG/$repo/contents" -q '.[].name' 2>/dev/null || true)
  if grep -q '^package\.json$' <<<"$files"; then
    out="$out p/typescript p/javascript"
    pkg=$(gh api "repos/$ORG/$repo/contents/package.json" -q '.content' 2>/dev/null \
          | base64 -d 2>/dev/null || true)
    # Catches the Vite apps and the Tauri front-ends alike; both list react directly.
    grep -q '"react"' <<<"$pkg" && out="$out p/react"
  fi
  if grep -qE '^(pyproject\.toml|requirements\.txt|setup\.py)$' <<<"$files"; then
    out="$out p/python"
  fi
  if grep -q '^Cargo\.toml$' <<<"$files"; then
    out="$out p/rust"
  fi
  echo "$out"
}

workflow_body() {
  local runs_on_line=""
  if [[ -n "$RUNS_ON" ]]; then
    runs_on_line="
      runs_on: '$RUNS_ON'"
  fi
  cat <<YAML
name: PR Checks

on:
  pull_request:
    types: [opened, synchronize, reopened, ready_for_review]

# A called workflow can only narrow the caller's GITHUB_TOKEN, never widen it.
# These are the union of what the reusable workflow's jobs ask for. Dropping any
# of them produces a startup_failure before a single job runs.
permissions:
  contents: read
  pull-requests: write
  issues: write
  security-events: write
  actions: read

jobs:
  checks:
    uses: $ORG/.github/.github/workflows/reusable-pr-checks.yml@$REF
    with:$runs_on_line
      semgrep_rulesets: '$1'
      # Reporting only for the first week. Flip to true once the existing
      # backlog of findings has been triaged.
      block_on_sast: false
      block_on_deps: false
    secrets:
      # On the Free plan organization secrets are NOT readable by private
      # repositories, so this must be a repository secret on each repo:
      #   gh secret set LLM_ROUTER_KEY --repo $ORG/<repo> --body '<key>'
      LLM_ROUTER_KEY: \${{ secrets.LLM_ROUTER_KEY }}
      # Read-only deploy key for datamunger-ai/.github. Without it the LLM review
      # step is skipped, because the default GITHUB_TOKEN cannot read another
      # private repo and the central tuning lives there.
      ORG_CONFIG_SSH_KEY: \${{ secrets.ORG_CONFIG_SSH_KEY }}
YAML
}

for repo in "${REPOS[@]}"; do
  if gh api "repos/$ORG/$repo/contents/.github/workflows/pr-checks.yml" >/dev/null 2>&1; then
    echo "skip  $repo (already enrolled)"
    continue
  fi
  rulesets=$(detect_rulesets "$repo")
  if $DRY_RUN; then
    echo "would  $repo  ->  $rulesets"
    continue
  fi

  tmp=$(mktemp -d)
  gh repo clone "$ORG/$repo" "$tmp/$repo" -- --depth 1 --quiet
  (
    cd "$tmp/$repo"
    default_branch=$(gh repo view "$ORG/$repo" --json defaultBranchRef -q '.defaultBranchRef.name')
    git checkout -q -b "$BRANCH"
    mkdir -p .github/workflows
    workflow_body "$rulesets" > .github/workflows/pr-checks.yml
    git add .github/workflows/pr-checks.yml
    git commit -q -m "ci: enroll in org PR checks

Adds secret scanning, SAST and dependency scanning, plus an advisory LLM
review. Blocking is off for the first week; see $ORG/.github for what each
job gates on and why."
    git push -q -u origin "$BRANCH"
    gh pr create --base "$default_branch" --head "$BRANCH" \
      --title "ci: enroll in org PR checks" \
      --body "Adds the org-wide PR checks (secrets / SAST / dependencies / advisory LLM review).

Semgrep rulesets selected for this repo: \`$rulesets\`

\`block_on_sast\` and \`block_on_deps\` are **false** for now, so nothing here can
fail a build yet — this PR only starts the reporting. See $ORG/.github for the
gating policy and how to flip them on.

Before merging, make sure both repository secrets exist. Organization secrets are
not readable by private repos on the Free plan, so they have to live on this repo:

\`\`\`
./scripts/set-secrets.sh $repo
\`\`\`

Without \`ORG_CONFIG_SSH_KEY\` the deterministic scans still run; only the advisory
LLM review skips." \
      >/dev/null
    echo "PR    $repo  ->  $rulesets"
  )
  rm -rf "$tmp"
done
