#!/usr/bin/env bash
# Distribute the two per-repository secrets the PR checks need.
#
# On the GitHub Free plan organization secrets are not readable by private
# repositories, so both secrets have to exist on every enrolled repo. This
# script is the one place that happens — for initial setup and for rotation.
#
#   LLM_ROUTER_KEY      API key for the LiteLLM router in front of OpenRouter.
#   ORG_CONFIG_SSH_KEY  Private half of the read-only deploy key on
#                       datamunger-ai/.github, used to fetch the central
#                       PR-Agent config and review skills.
#
# Sources (a secret whose source is absent is left untouched, so you can rotate
# one without touching the other):
#
#   export LLM_ROUTER_KEY='sk-...'
#   export ORG_CONFIG_SSH_KEY_FILE=~/.ssh/datamunger_orgcfg_ed25519
#
# Or store them once in the macOS Keychain and pass nothing at all (-U overwrites
# an existing entry, which is what a rotation needs):
#
#   security add-generic-password -a "$USER" -s datamunger-llm-router-key -U -w
#   security add-generic-password -a "$USER" -s datamunger-orgcfg-ssh-key -U -w "$(cat <keyfile>)"
#
# The router key is the same credential the stark-tech-space rollout uses — one
# LiteLLM router serves both orgs — so `stark-llm-router-key` is accepted as a
# fallback and nothing has to be stored twice. The deploy key is NOT shared: it is
# scoped to a single repository, so this org has its own.
#
# Or avoid holding them locally entirely: run the "Distribute repo secrets"
# workflow in this repository, which keeps the values in one place. See README 3c.
#
# Usage:
#   ./scripts/set-secrets.sh --dry-run --all-enrolled
#   ./scripts/set-secrets.sh --all-enrolled
#   ./scripts/set-secrets.sh sentinel_device minions_agent
#
# On GitHub Team or above, delete this script: one organization secret scoped to
# the enrolled repositories replaces the whole thing, and rotation becomes a
# single edit instead of N.

set -euo pipefail

ORG="datamunger-ai"
DRY_RUN=false
ALL_ENROLLED=false
LIMIT=300
REPOS=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run)      DRY_RUN=true; shift ;;
    --all-enrolled) ALL_ENROLLED=true; shift ;;
    --limit)        LIMIT="$2"; shift 2 ;;
    -*)             echo "unknown flag: $1" >&2; exit 2 ;;
    *)              REPOS+=("$1"); shift ;;
  esac
done

# Fall back to the macOS Keychain so the values do not have to be exported into a
# shell (and its history) on every run. Store them once with:
#
#   security add-generic-password -a "$USER" -s datamunger-llm-router-key -U -w
#   security add-generic-password -a "$USER" -s datamunger-orgcfg-ssh-key -U -w "$(cat ~/.ssh/datamunger_orgcfg_ed25519)"
#
# Explicit environment variables always win, so CI and one-off overrides still work.
keychain() {
  command -v security >/dev/null 2>&1 || return 1
  local raw
  raw=$(security find-generic-password -a "$USER" -s "$1" -w 2>/dev/null) || return 1
  # `security -w` prints the value as HEX whenever it is not plain printable ASCII,
  # and a multi-line value never is — so an SSH private key comes back as 800-odd
  # hex digits, not a key. Distributing that silently installs an unusable secret
  # that only fails much later, inside a CI checkout. Decode it back.
  #
  # Gated on the decoded text actually being a private key rather than on "looks
  # like hex", so a router key that happens to be all hex characters is passed
  # through untouched.
  if [[ "$raw" =~ ^[0-9a-fA-F]+$ ]] && (( ${#raw} % 2 == 0 )); then
    local decoded
    decoded=$(printf '%s' "$raw" | xxd -r -p 2>/dev/null || true)
    if [[ "$decoded" == *"PRIVATE KEY"* ]]; then
      printf '%s\n' "$decoded"
      return 0
    fi
  fi
  printf '%s\n' "$raw"
}

# One LiteLLM router fronts both orgs, so the stark entry holds the same value.
# Prefer this org's own entry, then fall back, so a future per-org key can be
# introduced by just adding the datamunger entry.
: "${LLM_ROUTER_KEY:=$(keychain datamunger-llm-router-key || keychain stark-llm-router-key || true)}"
if [[ -z "${ORG_CONFIG_SSH_KEY:-}" && -z "${ORG_CONFIG_SSH_KEY_FILE:-}" ]]; then
  ORG_CONFIG_SSH_KEY="$(keychain datamunger-orgcfg-ssh-key || true)"
fi
if [[ -n "${ORG_CONFIG_SSH_KEY_FILE:-}" ]]; then
  ORG_CONFIG_SSH_KEY="$(cat "$ORG_CONFIG_SSH_KEY_FILE" 2>/dev/null || true)"
fi

KEY_SET=false
SSH_SET=false
[[ -n "${LLM_ROUTER_KEY:-}" ]] && KEY_SET=true
[[ -n "${ORG_CONFIG_SSH_KEY:-}" ]] && SSH_SET=true

if ! $KEY_SET && ! $SSH_SET; then
  cat >&2 <<'MSG'
Neither source is set, so there is nothing to distribute.

  export LLM_ROUTER_KEY='sk-...'
  export ORG_CONFIG_SSH_KEY_FILE=/path/to/deploy_key

or store them once in the macOS Keychain (see the header), or run the
"Distribute repo secrets" workflow in this repository instead.

The deploy key's private half is not recoverable from GitHub — keep it in a
password manager. To mint a new one, see README.md section 3b.
MSG
  exit 2
fi

if [[ -n "${ORG_CONFIG_SSH_KEY_FILE:-}" && ! -r "$ORG_CONFIG_SSH_KEY_FILE" ]]; then
  echo "ORG_CONFIG_SSH_KEY_FILE is not readable: $ORG_CONFIG_SSH_KEY_FILE" >&2
  exit 2
fi

if $ALL_ENROLLED; then
  # Enrolled == has the caller workflow. Deriving the list rather than taking it
  # on faith means a repo enrolled by someone else still gets its secrets.
  #
  # Look on the integration branches too, not just the default one. The default
  # branch is not uniform here — sentinel_device is on `master`, everything else on
  # `main` — and sentinel_web carries a long-lived `dev` branch, so a
  # default-branch-only probe under-reports. A rotation that silently skips a repo
  # leaves it authenticating with a revoked key. Any single hit is enough; the
  # secret is repository-wide, not per branch.
  #
  # One API call per repo per ref, run concurrently. This org is small (~16 repos),
  # so it is fast either way; the concurrency is kept so the script does not need
  # rewriting as the org grows.
  echo "Finding enrolled repos across the org..." >&2
  # Pass the repo name as an argument rather than through `xargs -I{}`: BSD xargs
  # caps replacement expansion at 255 bytes (-S) and rejects this probe with
  # "command line cannot be assembled, too long".
  export ORG
  while IFS= read -r r; do
    [[ -n "$r" ]] && REPOS+=("$r")
  done < <(
    gh repo list "$ORG" --limit "$LIMIT" --no-archived --json name -q '.[].name' \
    | xargs -P 16 -n 1 bash -c '
        repo="$1"
        p="repos/$ORG/$repo/contents/.github/workflows/pr-checks.yml"
        for ref in "" "?ref=dev" "?ref=main" "?ref=master" "?ref=prod"; do
          if gh api "$p$ref" >/dev/null 2>&1; then echo "$repo"; exit 0; fi
        done' _ \
    | sort -u
  )
fi

if [[ ${#REPOS[@]} -eq 0 ]]; then
  echo "No repos matched. Pass names, or --all-enrolled." >&2
  exit 2
fi

echo "Distributing to ${#REPOS[@]} repo(s): LLM_ROUTER_KEY=$KEY_SET ORG_CONFIG_SSH_KEY=$SSH_SET"

for repo in "${REPOS[@]}"; do
  if $DRY_RUN; then
    echo "would set on $repo"
    continue
  fi
  if $KEY_SET; then
    gh secret set LLM_ROUTER_KEY --repo "$ORG/$repo" --body "$LLM_ROUTER_KEY"
  fi
  if $SSH_SET; then
    gh secret set ORG_CONFIG_SSH_KEY --repo "$ORG/$repo" --body "$ORG_CONFIG_SSH_KEY"
  fi
  echo "set  $repo"
done
