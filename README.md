# datamunger-ai/.github

Org-wide PR checks. Push this directory to a repository named **`.github`** under
the `datamunger-ai` organization.

```
.github/workflows/reusable-pr-checks.yml   the callable workflow
.github/workflows/distribute-secrets.yml   fan the two repo secrets out from here
workflow-templates/pr-checks.yml           starter workflow shown in the Actions UI
pr-agent/org.pr_agent.toml                 central PR-Agent tuning (no secrets)
best-practices/*/SKILL.md                  review guidance injected into LLM prompts
scripts/enroll.sh                          open one enrollment PR per repo
scripts/set-secrets.sh                     distribute/rotate the secrets from a laptop
scripts/sync-from-stark.sh                 pull upstream changes from the stark copy
```

## Relationship to `stark-tech-space/.github`

This is a **sibling copy**, not a fork of a shared source. `stark-tech-space/.github`
is the canonical one — the workflow logic was developed and debugged there — and this
repo is the same content with the org identity swapped.

The duplication is forced, not chosen: a reusable workflow in a **private** repository
is callable only from repositories in the *same* organization, so `datamunger-ai` repos
cannot `uses:` the stark copy. The alternative was making the stark repo public.

What differs on purpose:

| | stark | here |
| --- | --- | --- |
| deploy key | on `stark-tech-space/.github` | its own, on this repo — a deploy key is scoped to one repository and cannot be shared |
| router key | `stark-llm-router-key` | same credential; one LiteLLM router serves both orgs, so `set-secrets.sh` falls back to the stark Keychain entry |
| sticky comment marker | `<!-- stark-pr-checks -->` | `<!-- dm-pr-checks -->` |
| `best-practices/` | cross-stack + FastAPI/SQLAlchemy + NestJS/Prisma | cross-stack only — see *best-practices/* below |
| `detect_rulesets` | NestJS detection, first-match-wins | React + Rust detection, accumulates |
| Actions minutes | its own 2,000/month | its own 2,000/month — the pools are not shared |

`scripts/sync-from-stark.sh` pulls the shared files across and rewrites the identity,
showing a diff before it writes anything. Run it after a change lands upstream.

## What it does, and what it is allowed to decide

| Job | Tool | Gate |
| --- | --- | --- |
| `secrets` | TruffleHog, PR diff only | **blocking** on verified or unverifiable secrets |
| `sast` | Semgrep CE, diff-aware | **blocking** on `ERROR` severity only |
| `deps` | OSV-Scanner | **blocking** when a fix is available |
| `llm-review` | PR-Agent on free OpenRouter models | **advisory**, `continue-on-error` |

The division is deliberate. Deterministic tools are exhaustive within their rule
set and produce no false confidence, so they gate. The LLM covers the class those
tools structurally cannot see — a missing authorization check, a guard that was
extracted but not re-called, a state transition without a lock — and is wrong often
enough that it must never gate.

**Do not add `llm-review` to branch protection's required checks.**

## Setup

### 1. Push this as `datamunger-ai/.github`

```bash
gh repo create datamunger-ai/.github --private --source . --push
git tag v1 && git push origin v1
```

Callers pin `@v1`. Move the tag to roll out a change to every repo at once; that is
the point of the setup, and also its main risk — see *Rollout* below.

### 2. Allow other private repos to call it

Reusable workflows in a **private** repo are not callable by default.

`datamunger-ai/.github` → Settings → Actions → General → **Access** →
*Accessible from repositories in the 'datamunger-ai' organization* → Save.

Without this, every caller fails with a workflow-not-found error.

### 2b. Check the org-level Actions policies

Org → Settings → Actions → General:

- **Workflow permissions** — if this is set to *Read repository contents and
  packages permissions*, it is a **cap, not a default**. An explicit
  `permissions: pull-requests: write` in a job cannot escalate past it, and the
  LLM review will run but silently fail to post its comment. Either set the org
  default to permissive, or override it per repo on the enrolled repos.
- **Allowed actions** — if the policy is *Allow select actions*, every third-party
  action here must be allowlisted:
  `actions/*`, `github/codeql-action/*`, `trufflesecurity/trufflehog@*`,
  `google/osv-scanner-action@*`, `The-PR-Agent/pr-agent@*`.
- **Require actions to be pinned to a full-length commit SHA** — safe to enable.
  Every `uses:` in this repo is already SHA-pinned with the tag in a trailing
  comment.

Nothing here needs *Allow GitHub Actions to create and approve pull requests* —
this workflow never opens or approves a PR.

### 3. Add the router key as a **repository** secret

> **Not an organization secret.** `datamunger-ai` is on the GitHub Free plan,
> where *"organization-level secrets and variables are not accessible by private
> repositories"*. An org secret would resolve to an empty string in every private
> repo and PR-Agent would fail to authenticate. Use a repo secret on each enrolled
> repository instead:

```bash
gh secret set LLM_ROUTER_KEY --repo datamunger-ai/<repo> --body '<router-key>'
```

`scripts/enroll.sh` prints this command in each enrollment PR body as a reminder.

On GitHub Team or above, switch to a single organization secret scoped to the
enrolled repositories — it is one place to rotate instead of N.

### 3b. Give enrolled repos read access to this one

> **Blocked in this org right now.** `datamunger-ai` sets
> `deploy_keys_enabled_for_repositories = false`, an organization-wide policy, so
> `POST /repos/datamunger-ai/.github/keys` answers
> `422 "Deploy keys are disabled for this repository"`. There is no per-repository
> override — the setting exists only at org level.
>
> Consequence: the deterministic jobs (`secrets`, `sast`, `deps`) are fully live, and
> `llm-review` logs `ORG_CONFIG_SSH_KEY is not set ... skipping` and does nothing. That
> is the designed degradation, not a failure — no job goes red.
>
> The keypair is already generated (`~/.ssh/datamunger_orgcfg_ed25519`, fingerprint
> `SHA256:r+TP7uO0L+Ltcdpg0iNvy/HLqrJDMkS1eHEAcEMdC5M`) and its private half is stored
> in the Keychain as `datamunger-orgcfg-ssh-key` and as a secret on this repository.
>
> It is deliberately **not** on the enrolled repos. The gate step tests only whether
> the secret is non-empty, so a private key whose public half is unregistered turns the
> designed skip into `git@github.com: Permission denied (publickey)` — a red
> `llm-review` on every PR, hidden from the overall result by `continue-on-error` but
> visible in the checks list. An absent secret is the state that degrades quietly.
>
> So once an owner (`skylinezum`) ticks *Organization settings → Repository → Deploy
> keys → allow*, it takes two commands:
>
> ```bash
> gh api -X POST repos/datamunger-ai/.github/keys \
>   -f title='pr-checks config read-only (deploy key)' \
>   -f key="$(cat ~/.ssh/datamunger_orgcfg_ed25519.pub)" -F read_only=true
> ./scripts/set-secrets.sh --all-enrolled     # distributes the private half
> ```
>
> If that policy is not going to change, the alternative that needs no credential at
> all is making this repository public — a public repo is cloned by the caller's own
> `GITHUB_TOKEN`, so `ORG_CONFIG_SSH_KEY` disappears from the caller workflow. That
> publishes the workflow logic and review prompts; there are no secrets in them.


The LLM review job reads its configuration and review skills from this repository.
A job's own `GITHUB_TOKEN` is scoped to the repository that triggered it and cannot
clone another private repo — the checkout fails with `Repository not found`.

The credential is a **read-only deploy key on this repository**, not a PAT: it is
scoped to exactly one repo, cannot write, is not tied to anyone's user account, and
unlike a fine-grained PAT it can be created through the API (there is no REST
endpoint that mints PATs).

Create it once:

```bash
ssh-keygen -t ed25519 -N '' -C 'org-pr-checks-config-readonly' -f /tmp/orgcfg_key
gh api -X POST repos/datamunger-ai/.github/keys \
  -f title='pr-checks config read-only (deploy key)' \
  -f key="$(cat /tmp/orgcfg_key.pub)" -F read_only=true
```

Then distribute the private half to each enrolled repo:

```bash
gh secret set ORG_CONFIG_SSH_KEY --repo datamunger-ai/<repo> \
  --body "$(cat /tmp/orgcfg_key)"
```

Keep the private key somewhere durable (a password manager) — you need it for every
future enrollment. To revoke, delete the deploy key on this repository; every
consumer loses access at once.

Without this secret the LLM review job runs, logs a notice and skips. That is
deliberate: PR-Agent with stock settings would post the "no issues found" comments
this whole setup exists to suppress, so no config means no review.

### 3c. Distributing both secrets

Every enrolled repository needs **both** `LLM_ROUTER_KEY` and `ORG_CONFIG_SSH_KEY`,
because organization secrets are unreadable from private repos on the Free plan.

There are two ways to do it. Both keep the values in one place; they differ in where
that place is.

#### From this repository (no local copy of anything)

Both values are already stored as secrets **on this repository**. Add one more —
`SECRETS_ADMIN_TOKEN`, a fine-grained PAT with *Secrets: Read and write* on the
repositories being enrolled — and then distribution is a button:

*Actions → Distribute repo secrets → Run workflow* → target `all-enrolled`, leave
`dry_run` checked to see the list first.

The PAT is the one piece that still needs the web UI; GitHub exposes no API that
mints PATs. The job's own `GITHUB_TOKEN` is scoped to this repository and cannot
write another repository's secrets, which is why the token is unavoidable.

Note what is *not* possible: a local script cannot read these values back out of
this repository. Actions secrets are write-only — `GET /repos/{owner}/{repo}/actions/secrets/{name}`
returns `{name, created_at, updated_at}` and no value. Inside a workflow run they
are materialised as env, which is why the distribution lives in a workflow.

#### From a laptop

`scripts/set-secrets.sh` does the same thing locally. It reads the values from the
macOS Keychain, so nothing has to be exported per run:

```bash
security add-generic-password -a "$USER" -s datamunger-llm-router-key -w
security add-generic-password -a "$USER" -s datamunger-orgcfg-ssh-key -w < ~/.ssh/datamunger_orgcfg_ed25519
```

Environment variables still win when set, for CI or one-off overrides:

```bash
export LLM_ROUTER_KEY='sk-...'
export ORG_CONFIG_SSH_KEY_FILE=~/.ssh/datamunger_orgcfg_ed25519

./scripts/set-secrets.sh --dry-run --all-enrolled   # see what it would touch
./scripts/set-secrets.sh --all-enrolled             # do it
./scripts/set-secrets.sh sentinel_device minions_app   # or name repos explicitly
```

`--all-enrolled` derives the repo list from which repositories actually contain
`.github/workflows/pr-checks.yml`, so a repo somebody else enrolled still gets its
secrets. It checks the org's repos concurrently; expect ~30s.

Exporting only one of the two variables rotates only that secret, which is what you
want when the router key changes but the deploy key has not.

On GitHub Team or above, delete this script: one organization secret scoped to the
enrolled repositories replaces it, and rotation becomes a single edit instead of N.

### 4. Enroll repos

`datamunger-ai` is on the Free plan, so organization rulesets — and with them
the "require workflows to pass before merging" rule that would enroll every repo
automatically — are unavailable. Enrollment is therefore explicit: each repo needs
its own caller workflow. `scripts/enroll.sh` opens that PR for you and picks the
Semgrep rulesets from what the repo actually contains:

```bash
./scripts/enroll.sh --dry-run --all      # see the plan
./scripts/enroll.sh sentinel_device      # enroll specific repos
```

To do it by hand instead:

Copy `workflow-templates/pr-checks.yml` to the product repo as
`.github/workflows/pr-checks.yml`, adjusting `semgrep_rulesets` for its stack:

- Vite / Tauri React → `p/default p/owasp-top-ten p/secrets p/typescript p/javascript p/react`
- Python → `p/default p/owasp-top-ten p/secrets p/python`
- Rust → `p/default p/owasp-top-ten p/secrets p/rust`

A repo can be more than one of these — `sentinel_device` ships a `proto-ts` client
next to its `pyproject.toml` — and `detect_rulesets` in `enroll.sh` accumulates
rather than first-match-wins for that reason.

Verified to resolve (200 from `https://semgrep.dev/c/p/<id>`, the endpoint Semgrep
itself fetches): `p/default`, `p/owasp-top-ten`, `p/cwe-top-25`, `p/secrets`,
`p/typescript`, `p/javascript`, `p/nodejs`, `p/react`, `p/nestjs`, `p/python`,
`p/rust`. **`p/express` and `p/prisma` return 404** — Semgrep fails the whole run on
an unknown config, so check a new id with that URL before adding it.

Because `workflow-templates/` is present, the same file also appears under
*Actions → New workflow* in every repo in the org, so enrolling can be done from
the UI instead.

## Enforcement: what the Free plan cannot do

Blocking a merge requires branch protection or a ruleset. Both are unavailable on
private repositories on the Free plan — the API answers:

```
GET /repos/datamunger-ai/sentinel_web/branches/dev/protection
403  "Upgrade to GitHub Pro or make this repository public to enable this feature."
GET /repos/datamunger-ai/sentinel_web/rulesets
403  (same)
```

So until the org moves to Team or above, a failing `secrets` job shows a red ✗ on
the PR but nothing stops someone clicking merge. Enforcement is social.

Once on Team, add required status checks via an **organization ruleset** targeting
all repos. The check names come from the caller job id plus the called job id:

```
checks / secrets
checks / sast
checks / deps
```

Do **not** add `checks / llm-review`.

One caveat that bites here: a job skipped by an `if:` condition reports success and
does not block, but a workflow that never runs at all (path filters, branch
filters) leaves its required check pending forever and blocks the PR. That is why
this workflow has no `paths:` filter on the caller — do not add one to a job you
have made required.

## Actions minutes are the real constraint

The Free plan includes 2,000 Actions minutes per month for private repositories,
org-wide. Billing sums minutes across parallel jobs, so one PR through these four
jobs costs roughly 6–15 minutes. That is on the order of 150–300 PRs a month for
the whole organization. This org has 16 private repos, 8 of them enrolled, so the
budget is comfortable — but note that `stark-tech-space` has its own separate 2,000
minutes; the two orgs do not share a pool.

Treat `runs_on: self-hosted` as the default, not an optimization:

```yaml
    with:
      runs_on: self-hosted
```

Self-hosted runner minutes are free on every plan.

## Rollout

Start with `block_on_sast: false` and `block_on_deps: false` for the first week on
each repo. Existing codebases have a backlog; you want to see the volume before it
starts blocking merges. Semgrep is diff-aware (`--baseline-commit`) so it only
reports what the PR introduces, but OSV reports the whole dependency tree.

```yaml
    with:
      block_on_sast: false
      block_on_deps: false
```

Then flip them per repo once the backlog is drained.

## Why SARIF upload is off

`upload_sarif` defaults to `false`. Uploading to the Security tab on a **private**
repo requires GitHub Code Security ($30 per active committer per month; Secret
Protection is a separate $19). Without it the upload step fails.

Findings therefore go to the **job summary** (rendered per run) and to build
**artifacts** (`semgrep-results`, `osv-results`, 14-day retention). If the org ever
buys Code Security, set `upload_sarif: true` and the Security tab lights up with no
other change.

## Notes on tool choice

**TruffleHog over Gitleaks.** `gitleaks/gitleaks-action` requires a licence key for
organization accounts (free, but it is a signup and a secret to manage). TruffleHog
has no such requirement, and its `--results=verified` actively calls the provider
API to confirm a credential is live, which keeps the blocking gate's false-positive
rate low enough to actually leave on.

If you prefer Gitleaks, note that only the *Action* is licence-gated — the
`gitleaks` binary itself is MIT and can be downloaded and run in a `run:` step with
no key.

**Semgrep CE, not `semgrep ci`.** `semgrep ci` requires `SEMGREP_APP_TOKEN` and
ignores `--config`, because rules come from Semgrep's hosted policy. `semgrep scan
--config=... --baseline-commit=...` gives the same diff-aware behaviour with no
account, no token, and `--metrics=off`.

**OSV over `npm audit` / `pip-audit`.** One tool covers both ecosystems, and the
lockfile-based scan matches what actually ships.

**Pinning.** Every `uses:` is pinned to a full commit SHA, with the human-readable
tag in a trailing comment. Tags are mutable; a compromised or retagged action would
otherwise run with this workflow's permissions in every repo in the org.

`The-PR-Agent/pr-agent` is pinned to the `v0.41.0` commit. Note that its
`action.yaml` is a Docker action whose image reference is the *rolling*
`pragent/pr-agent:github_action` tag, so the SHA pins the action definition but not
the image contents. The features this setup depends on — `[skills]`,
`config.extra_config_url`, the `[openrouter]` section — are all present in v0.41.0.

**Worth adding later:** `zizmor` for GitHub Actions workflow security. This repo is
about to hold workflow definitions used org-wide, which makes it a supply-chain
target in its own right.

## The LLM lane

`pr-agent/org.pr_agent.toml` is the single place where PR-Agent behaviour is tuned.
It is loaded through `CONFIG__EXTRA_CONFIG_URL`, which accepts a bare local path,
so the workflow checks this repo out to `.orgconfig` and points at it. A product
repo can still override one key with its own `.pr_agent.toml` — repo settings merge
*after* the org config.

Two things in it are load-bearing and should not be "cleaned up":

- `publish_output_no_suggestions = false` — when nothing is found, nothing is
  posted. An absent comment reads as *no signal*. A green comment reads as
  *reviewed and approved*, which a free 30B-class model has not earned.
- The doubled `openrouter/openrouter/` model prefix — LiteLLM strips one before the
  request leaves; the router only resolves ids that still carry it.

`[best_practices]` in PR-Agent is **not** the mechanism for review guidance: in this
fork `relevant_best_practices` is hardcoded to `""` and no prompt references it. The
live channels are `[skills]` (used here) and `config.repo_context_files`
(`AGENTS.md` per repo, on by default).

### best-practices/

Each subdirectory is an agent skill: a `SKILL.md` with `name` + `description`
frontmatter. All discovered skills are injected with their descriptions and the model
selects by relevance, so a Rust repo is not harmed by a Python-specific skill also
being loaded.

**Only `dm-common` ships here** (~1.1k tokens against the 8k budget). The stark copy
also carries `stark-python-fastapi` and `stark-nestjs-prisma`; neither stack exists in
this org — `sentinel_device` is uvicorn + connect-python + surrealdb with no
SQLAlchemy, the front-ends are Vite/Tauri React, `llm-local-proxy` is Rust — and
shipping them would spend prompt budget inviting findings about libraries that are not
in the repo.

The gap is real: the TypeScript and Rust repos currently get cross-stack rules only.
Write a stack skill here when there is a backlog of recurring findings to distil from.
Writing one up front produces generic advice the model already knows, which is worse
than nothing because it crowds out the specific rules.

Keep each skill under ~150 lines. Long files stop being read carefully and drift
toward generic advice the model already knows.
