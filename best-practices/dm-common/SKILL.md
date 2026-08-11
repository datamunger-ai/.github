---
name: dm-common
description: Cross-stack review rules for all datamunger-ai services — authorization, concurrency, secrets, error messages, migrations. Apply to every PR regardless of language.
---

# Cross-stack review rules

These are language-independent defect classes, distilled from the recurring findings
recorded during the sibling `stark-tech-space` rollout. They are chosen because
dedicated CI tools cannot see them: secret scanning, SAST and dependency scanning
already run as blocking jobs, so do not repeat their work.

## Authorization

Pattern: **every new or moved endpoint carries an explicit auth check.**

Flag when a route handler is added, or an existing handler is moved/renamed, and
no authentication or capability check is present on it while its siblings in the
same file or module have one. An admin/internal endpoint with no guard must never
merge.

Flag when a shared guard helper is extracted into a library and one of its former
call sites is not updated to call it. This is the highest-value finding on a
refactor PR: the guard still exists, the tests still pass, and one path is now
unprotected.

```
// before: both endpoints inline the same check
// after:  check extracted to lib/guard.ts
//         endpoint A imports and calls it
//         endpoint B silently no longer checks   <-- report this
```

## Read–modify–write without a lock

Pattern: **any "SELECT, decide, UPDATE" sequence on shared state needs row locking.**

Flag a query whose result is compared against a status/enum/counter and then
written back, when the SELECT does not take a row lock. Applies to state machine
transitions, version numbers, counters, and quota decrements.

Confirm by looking for the comparison (`status ==`, `.visibility ==`, `count +=`)
and checking whether the preceding read is locked.

## Pagination that lies

Pattern: **a list endpoint or list UI that caps rows must expose the cap.**

Flag a query with a hardcoded `limit`/`take` and no offset/cursor and no total
count returned. Flag a picker or dropdown populated from one page of a paginated
list — the user cannot select anything past that page, and nothing in the UI says so.

## Error messages leaking internals

Pattern: **user-facing error text names no internal resource.**

Flag error strings that surface environment variable names, cloud resource IDs,
internal service names, table names, or stack details to an API response, a UI
toast, or a chat reply. Machine-readable `error_code` plus a human-friendly
`error_message` is the required shape.

```
# wrong
{"error_message": "Vertex AI Search Engine ID not configured"}
# right
{"error_code": "CONFIG_MISSING", "error_message": "Service is not enabled yet; contact an administrator."}
```

## Credentials written to disk

Pattern: **a credential file written at runtime is created with mode 0600.**

Flag any code that writes a service-account key, token, or private key to a temp
path without restricting permissions. Prefer pointing at a path via environment
variable over writing the material at all.

## Migrations

Pattern: **a schema change and the code that depends on it ship together, and the
migration is reversible or explicitly documented as not.**

Flag a model/entity change with no corresponding migration file in the same PR.
Flag a migration that drops or renames a column in the same deploy as code that
still reads it — that is a two-deploy change, not one.

Flag a new non-nullable column with no default on a populated table.

## Cross-process identity

Pattern: **anything shared across processes uses a stable hash.**

Flag use of a language-level `hash()` (Python's is randomized per process) for
advisory locks, shard keys, or cache keys that must agree across workers. Use
`sha256` or an explicit stable encoding.

## Two paths updating one piece of state

Pattern: **if a background job and a request-time path can both update the same
record, they update it identically.**

Flag when one path writes an audit row, sends a notification, or sets a field that
the other path omits. Which path happened to fire then determines data integrity.
