# datamunger-ai/.github

Org-wide PR checks. Push this directory to a repository named **`.github`** under
the `datamunger-ai` organization.

```
.github/workflows/org-pr-checks.yml        the org-wide entry point the ruleset injects
.github/workflows/reusable-pr-checks.yml   the callable workflow it wraps
.github/workflows/distribute-secrets.yml   obsolete: per-repo secret fan-out (pre-Team)
workflow-templates/pr-checks.yml           obsolete: starter workflow from the per-repo era
pr-agent/org.pr_agent.toml                 central PR-Agent tuning (no secrets)
best-practices/*/SKILL.md                  review guidance injected into LLM prompts
scripts/enroll.sh                          obsolete: opened one enrollment PR per repo
scripts/set-secrets.sh                     obsolete: distributed secrets from a laptop
scripts/sync-from-stark.sh                 pull upstream changes from the stark copy
```

## Relationship to `stark-tech-space/.github`

This is a **sibling copy**, not a fork of a shared source. `stark-tech-space/.github`
is the canonical one — the workflow logic was developed and debugged there — and this
repo is the same content with the org identity swapped.

The duplication *was* forced: a reusable workflow in a **private** repository is
callable only from repositories in the same organization, so `datamunger-ai` repos could
not `uses:` the stark copy.

That constraint no longer applies here. This repo went public on 13 Aug 2026, and a
public reusable workflow is callable from anywhere. The two copies now stay separate by
choice rather than necessity — they differ in identity, review guidance and rulesets,
and `sync-from-stark.sh` is what keeps the shared parts aligned. If stark ever goes
public too, one copy could serve both.

What differs on purpose:

| | stark | here |
| --- | --- | --- |
| config access | read-only deploy key on `stark-tech-space/.github` | none needed — this repo is public, so the caller's own `GITHUB_TOKEN` clones it |
| router key | per-repo secret from `stark-llm-router-key` | one **org** secret, `visibility: private`; same credential, one LiteLLM router serves both orgs |
| enrollment | one caller workflow per repo, via `enroll.sh` | none — an org ruleset injects `org-pr-checks.yml` everywhere |
| sticky comment marker | `<!-- stark-pr-checks -->` | `<!-- dm-pr-checks -->` |
| `best-practices/` | cross-stack + FastAPI/SQLAlchemy + NestJS/Prisma | cross-stack only — see *best-practices/* below |
| `detect_rulesets` | NestJS detection, first-match-wins | React + Rust detection, accumulates |
| plan | Free | Team |
| Actions minutes | its own 2,000/month | its own 3,000/month — the pools are not shared |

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

### 3. Add the router key as an **organization** secret

`datamunger-ai` is on GitHub Team, where organization secrets *are* readable by
private repositories. One secret, one place to rotate:

```bash
gh secret set LLM_ROUTER_KEY --org datamunger-ai --visibility private --body '<router-key>'
```

`--visibility private` covers every private repo in the org, including ones created
later. The nine per-repo copies this replaced were deleted on 13 Aug 2026.

> **Historical note.** Until the org moved to Team this had to be a repository secret
> on each enrolled repo, because organization secrets are not readable by private
> repositories on GitHub **Free** — an org secret resolved to an empty string and
> PR-Agent failed to authenticate. `scripts/set-secrets.sh` and the
> `distribute-secrets.yml` workflow exist for that world. Neither is needed now.

### 3b. Reading this repository from a product repo

The LLM review job reads its pr-agent tuning and review skills from here. A job's own
`GITHUB_TOKEN` is scoped to the repository that triggered it, so while this repo was
private the checkout failed with `Repository not found` and needed a credential.

**This repository has been public since 13 Aug 2026**, so no credential is involved:
`actions/checkout` clones it with the caller's own token. What is published is the
workflow logic and the review prompts; there are no secrets in them, and the full
history was scanned for private keys and tokens before the switch.

> **Why not the deploy key.** That was the original design and it never once worked.
> `datamunger-ai` sets `deploy_keys_enabled_for_repositories = false` at org level with
> no per-repository override, so `POST /repos/datamunger-ai/.github/keys` answered
> `422 "Deploy keys are disabled for this repository"`. The keypair was generated
> (`~/.ssh/datamunger_orgcfg_ed25519`) but its public half could never be registered,
> so `llm-review` gated on an absent `ORG_CONFIG_SSH_KEY` and skipped on **every PR in
> every repo** from enrollment until 13 Aug — while reporting `success`, because each
> step after the gate was skipped and the job itself is `continue-on-error`. A green
> check that never ran is worse than a red one. Making this repo public removed the
> credential from the design entirely; the gate now tests `LLM_ROUTER_KEY`, which is
> what actually decides whether a review can run.
>
> `ORG_CONFIG_SSH_KEY` is still declared as a `workflow_call` secret so that any caller
> still passing it does not error. It is ignored.

### 4. Enrollment: there isn't one

Nothing is copied into product repos. The organization ruleset **`org PR checks
required`** injects `.github/workflows/org-pr-checks.yml@v1` from this repository into
every repo in the org — including repos that do not exist yet. A new repository is
covered the moment it is created, with no step for anyone to forget.

`org-pr-checks.yml` is a thin `on: pull_request` wrapper around
`reusable-pr-checks.yml`. Both files are needed because the ruleset's `workflows` rule
only accepts workflows triggered by `pull_request`, `pull_request_target` or
`merge_queue`, and a `workflow_call` workflow has none of those.

Because the wrapper is org-wide, its `semgrep_rulesets` are the **union** of the
languages in the org rather than a per-repo selection:

```
p/default p/owasp-top-ten p/secrets p/typescript p/javascript p/python p/rust
```

That costs almost nothing. Semgrep rules are language-tagged, so `p/python` simply
matches nothing in a Rust repo. Adding a language means editing one line here instead
of opening a PR against every repo.

Verified to resolve (200 from `https://semgrep.dev/c/p/<id>`, the endpoint Semgrep
itself fetches): `p/default`, `p/owasp-top-ten`, `p/cwe-top-25`, `p/secrets`,
`p/typescript`, `p/javascript`, `p/nodejs`, `p/react`, `p/nestjs`, `p/python`,
`p/rust`. **`p/express` and `p/prisma` return 404** — Semgrep fails the whole run on
an unknown config, so check a new id with that URL before adding it.

> `scripts/enroll.sh` and `workflow-templates/pr-checks.yml` are from the per-repo era.
> Thirteen enrollment PRs were closed unmerged on 13 Aug and the two repos that had
> already merged a local caller had it removed, so that no PR runs the same five jobs
> twice.

## Adding a rule to a live org: trigger the backlog

A required workflow is satisfied only by a run that **exists**. Every pull request
opened *before* the rule was created has no such run and no reason to produce one, so
each one sits permanently blocked on a check that will never arrive.

This is the same failure the caveat below describes, reached by a different route, and
it fired the day the rule went in: 21 open Dependabot PRs, all created about half an
hour before the ruleset, all instantly unmergeable.

The fix is to make each open PR emit a fresh `pull_request` event:

```bash
# Dependabot PRs — force-pushes the branch, fires `synchronize`
gh pr comment <n> --repo datamunger-ai/<repo> --body '@dependabot recreate'

# human PRs — fires `reopened`
gh pr close <n> --repo datamunger-ai/<repo> && gh pr reopen <n> --repo datamunger-ai/<repo>
```

Do **not** close/reopen a Dependabot PR to do this. A human closing a Dependabot PR is
a signal to stop offering that version; `recreate` is the same trigger without the
dismissal.

## Enforcement

Both rules live as **organization rulesets**, so they apply to every repository and to
repositories created later:

| ruleset | rules | bypass |
|---|---|---|
| `default branch baseline` | `pull_request` (1 approval, stale reviews dismissed, threads resolved), `non_fast_forward`, `deletion` | OrganizationAdmin |
| `org PR checks required` | `workflows` &rarr; `org-pr-checks.yml@v1` | OrganizationAdmin |

The workflow rule is a hard gate, not a warning. An owner-level write to a default
branch is refused with:

```
Repository rule violations found
Required workflow 'Org PR Checks' is not satisfied
```

Keep the `OrganizationAdmin` bypass on **both**. Without it on the workflow rule, a bad
`v1` tag or an Actions outage freezes merges across the whole org with no escape hatch
— not even for the PR that would fix the workflow.

What can actually fail the run is narrower than the rule suggests:

| job | fails the run? |
|---|---|
| `secrets` | **always** — no input disables it. A verified live credential in a diff stops the merge for everyone. |
| `sast` | only when `block_on_sast: true`. Currently `false`. |
| `deps` | only when `block_on_deps: true`. Currently `false`. |
| `llm-review` | never. `continue-on-error`, and it must never be a required check. |

Adding `checks / secrets`, `checks / sast` and `checks / deps` as **required status
checks** is a separate, more brittle mechanism and is deliberately not used. One caveat
bites there: a job skipped by an `if:` condition reports success and does not block, but
a workflow that never runs at all (path filters, branch filters) leaves its required
check pending forever and blocks the PR. That is why the wrapper has no `paths:` filter
— do not add one to a job you have made required.

## Actions minutes are the real constraint

The Team plan includes 3,000 Actions minutes per month for private repositories,
org-wide. Billing sums minutes across parallel jobs, so one PR through these four jobs
costs roughly 6–15 minutes — on the order of 200–500 PRs a month for the whole
organization.

Note what changed with org-wide injection: this used to cover 8 enrolled repos out of
16 and was described as comfortable. It now covers **all 19**, plus every repo created
from here on. Watch the number. `stark-tech-space` has its own separate pool; the two
orgs do not share.

Treat `runs_on: self-hosted` as the default, not an optimization:

```yaml
    with:
      runs_on: self-hosted
```

Self-hosted runner minutes are free on every plan.

## Rollout

`block_on_sast` and `block_on_deps` are both `false`. Existing codebases have a
backlog and you want to see its volume before it starts blocking merges. Semgrep is
diff-aware (`--baseline-commit`) so it only reports what the PR introduces, but OSV
reports the whole dependency tree.

Once that backlog is triaged, flip both in `org-pr-checks.yml` — one edit, every repo,
rather than nineteen PRs.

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
