#!/usr/bin/env bash
# Compare this repo against the canonical stark-tech-space/.github copy.
#
# The two repos hold the same workflow logic under two org identities. A reusable
# workflow in a private repo is only callable from its own organization, so
# datamunger-ai cannot `uses:` the stark copy and the duplication is unavoidable.
# What is avoidable is silent drift: a fix made upstream that never lands here.
#
# This script does NOT auto-merge. Every shared file here has at least one
# deliberate local divergence (the ruleset detector, the skills set, the Keychain
# fallback), so a blind overwrite would quietly revert them. Instead it fetches
# upstream, applies the identity rewrite, and shows what changed — then you decide
# per file.
#
# Usage:
#   ./scripts/sync-from-stark.sh                       # report drift against upstream v1
#   ./scripts/sync-from-stark.sh --ref main            # compare against a different ref
#   ./scripts/sync-from-stark.sh --apply .github/workflows/reusable-pr-checks.yml
#   ./scripts/sync-from-stark.sh --apply-all           # take upstream for every shared file
#
# Requires: gh (or git with access to the upstream repo). Run from the repo root.

set -euo pipefail

UPSTREAM="stark-tech-space/.github"
REF="v1"
APPLY=()
APPLY_ALL=false

# Files that exist in both repos and are expected to stay logically in step.
# best-practices/ is deliberately NOT here: this org ships a different skill set,
# so upstream's directory listing is not a target to converge on. README.md is not
# here either — it documents two different orgs.
SHARED=(
  ".github/workflows/reusable-pr-checks.yml"
  ".github/workflows/distribute-secrets.yml"
  "pr-agent/org.pr_agent.toml"
  "workflow-templates/pr-checks.yml"
  "workflow-templates/pr-checks.properties.json"
  "scripts/enroll.sh"
  "scripts/set-secrets.sh"
)

while [[ $# -gt 0 ]]; do
  case "$1" in
    --ref)       REF="$2"; shift 2 ;;
    --upstream)  UPSTREAM="$2"; shift 2 ;;
    --apply)     APPLY+=("$2"); shift 2 ;;
    --apply-all) APPLY_ALL=true; shift ;;
    -*)          echo "unknown flag: $1" >&2; exit 2 ;;
    *)           echo "unexpected argument: $1" >&2; exit 2 ;;
  esac
done

[[ -d .github/workflows ]] || { echo "run this from the repo root" >&2; exit 2; }

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

echo "Fetching $UPSTREAM@$REF ..." >&2
git clone --quiet --depth 1 --branch "$REF" \
  "https://github.com/$UPSTREAM.git" "$work/upstream" 2>/dev/null \
  || { echo "could not clone $UPSTREAM@$REF — check access and that the ref exists" >&2; exit 1; }

# The identity rewrite, in one place. Keep this in step with what the initial port
# did; anything missing here shows up as spurious drift on every run.
rewrite() {
  sed -e 's|stark-tech-space|datamunger-ai|g' \
      -e 's|stark-pr-checks|dm-pr-checks|g' \
      -e 's|stark_orgcfg_ed25519|datamunger_orgcfg_ed25519|g' \
      -e 's|stark-orgcfg-ssh-key|datamunger-orgcfg-ssh-key|g' \
      -e 's|stark-llm-router-key|datamunger-llm-router-key|g' "$1"
}

should_apply() {
  $APPLY_ALL && return 0
  local f="$1"
  for a in ${APPLY[@]+"${APPLY[@]}"}; do
    [[ "$a" == "$f" ]] && return 0
  done
  return 1
}

clean=() diverged=() missing=()

for f in "${SHARED[@]}"; do
  up="$work/upstream/$f"
  if [[ ! -f "$up" ]]; then
    missing+=("$f (gone upstream)")
    continue
  fi
  if [[ ! -f "$f" ]]; then
    missing+=("$f (missing here)")
    continue
  fi
  rewrite "$up" > "$work/rewritten"
  if diff -q "$work/rewritten" "$f" >/dev/null; then
    clean+=("$f")
    continue
  fi
  diverged+=("$f")
  echo
  echo "════ $f ════"
  # upstream-rewritten on the left, local on the right: '>' lines are this repo's
  # local divergence, '<' lines are what upstream has that we do not.
  diff -u --label "upstream@$REF (rewritten)" --label "local" "$work/rewritten" "$f" || true
  if should_apply "$f"; then
    cp "$work/rewritten" "$f"
    echo "APPLIED upstream version to $f"
  fi
done

echo
echo "── summary ──"
printf 'in step   : %s\n' "${#clean[@]}"
for f in ${clean[@]+"${clean[@]}"}; do printf '            %s\n' "$f"; done
printf 'diverged  : %s\n' "${#diverged[@]}"
for f in ${diverged[@]+"${diverged[@]}"}; do printf '            %s\n' "$f"; done
if [[ ${#missing[@]} -gt 0 ]]; then
  printf 'unpaired  : %s\n' "${#missing[@]}"
  for f in ${missing[@]+"${missing[@]}"}; do printf '            %s\n' "$f"; done
fi

if [[ ${#diverged[@]} -gt 0 ]] && ! $APPLY_ALL && [[ ${#APPLY[@]} -eq 0 ]]; then
  echo
  echo "Nothing was written. Divergence here is expected — read each diff and decide."
  echo "To take upstream for one file:  $0 --apply <path>"
fi

# Remind about the tag, because editing a file here changes nothing for callers.
echo
echo "Callers pin @v1. After merging a change, move the tag:"
echo "  git tag -f v1 && git push -f origin v1"
