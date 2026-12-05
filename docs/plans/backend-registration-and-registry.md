# Atomic registration and a paginated device registry

Current release checkpoint, 2026-12-04: assigned to [3.12.0](../releases/3.12.0.md), after its first language/shortcut work. Implementation started locally; Fable accepted atomic registration. Fable accepted aggregate/index source-write integration. Registry operator/cursor findings are corrected locally. Admin consumers now use bounded pages and separate cached summaries; focused review and hosted rollout evidence remain. Original package/stage IDs and acceptance remain below. The [current 3.12 contract](../releases/3.12.0.md#current-account-and-registry-contract) owns compatibility and activation; older release-stage labels below are historical inputs.

Status: selected for 3.12.0; registration and aggregate/index writers implemented locally, not deployed. Reconciled 2026-10-27. Priority is in [the roadmap](../roadmap.md). This is a bounded deliverable, not an ongoing maintenance programme. Scope is selected; runtime evidence remains pending.

Not in 3.10.0 (Ian, 2026-11-15, decision S-1); confirmed for 3.11.0 by Ian on 2026-11-16, then moved to 3.12.0 by Ian later the same day; implementation began on 2026-12-04. Its prerequisite, the canonical device writer (AO1), ships first in 3.11.0. Original proposal, 2026-11-11: after the canonical writer and seven evidenced stable days after the actual account-ownership switch, admission in `observe` only. The current release contract replaces the old S5 label; implementation/tests can precede activation. Slices: [3.10.0 checklist](../releases/3.10.0.md#rg1-atomic-registration-and-registry-proposed-post-s5).

## Scope and prerequisites

Own the remaining original P0.1 phase 2: centralized atomic device creation/admission and bounded admin registry/index reads. Admin auth is already shipped. This does not own B0 record adoption or B2 session finalization. Prefer implementation after the account-ownership canonical writer is established; integrate with its adoption script rather than creating a competing writer. If abuse makes admission urgent earlier, explicitly revise the dependency and all writer contracts first.

The older phase below is retained as a design input. An existing UUID is not proof of an authorized returning installation. Preserve current create limits for revoked/unauthenticated requests; any existing-device retry exemption must prove the existing authenticated/idempotent operation. Do not reintroduce the revoked-device exemption removed in 4b41878.

##### Phase 2 — Centralize atomic registration and build the device registry

Create one validated Redis Lua registration primitive through the currently available `kv.eval`. It must atomically:

1. Return an existing device without consuming a new-device allowance, or claim a new registration.
2. Increment/check the admission bucket.
3. Create the device hash.
4. Add the device to `devices:registry`, scored by creation time.
5. Update daily registration and active-device metrics.

Validate every input and existing Redis value type before mutation.

**Admission:**

- Prefer Vercel's `x-vercel-forwarded-for`; another proxy can overwrite `x-forwarded-for`.
- Normalize IPv4/IPv6 deliberately and evaluate IPv6 `/64` bucketing during observation.
- Store only an HMAC of normalized IP using a server-only rate-limit salt.
- Keep thresholds configurable. Start `observe`, then `enforce` only after reviewing NAT, carrier, IPv6 rotation, missing headers, and App Review traffic.
- Retries for one device never consume another allowance; concurrent attempts produce one record and registry member.
- `/api/version` and lightweight endpoints cannot create managed devices outside this primitive.

**Registry/read model:**

- Paginate `devices:registry`; never load every device into one response.
- Maintain `devices:pro`, active Polar subscription IDs, and active Apple transaction IDs as explicit indices.
- Maintain current-cycle/lifetime minutes, registration count, Pro count, and other dashboard aggregates in the same writes that update their sources.
- Fetch Polar/Apple detail only for the visible page unless reading a separately cached summary.
- Use stable cursors and bounded page sizes.

**Backfill/cutover:**

1. Idempotently SCAN existing `device:*` hashes into indices/counters.
2. Dual-write while admin still reads the legacy path.
3. Shadow-read and compare counts, sampled IDs, Pro membership, and totals.
4. Repair drift until clean.
5. Switch behind `DEVICE_REGISTRY_READ_MODE=registry`.
6. Retain an explicit repair command, never `KEYS` as normal fallback.

**Tests:** Existing/new/concurrent/retry/over-limit/shared-IP/IPv6/missing-IP cases; every creation-capable route; idempotent repair; cursor pagination without gaps/duplicates; counter updates across resets, admin corrections, entitlements, and creation.

**Rollback:** Restore legacy reads while keeping dual writes; return admission to `observe` without losing registrations. Reference: [Vercel request IP headers](https://vercel.com/docs/headers/request-headers).

## Acceptance and rollout

Concurrent creates yield one record/index membership and appropriate budget charges; ineligible/spoofed/revoked IDs do not bypass admission. Validate every Lua input/type before mutation. Reconcile legacy records by SCAN in a bounded backfill, shadow reads and then paginated cutover. No ordinary admin path should use KEYS after cutover. Test against real isolated Redis, interrupted backfills, old header spellings, proxy/IP normalization, NAT and IPv6. Require measured limiter/cardinality headroom.

Rollback retains canonical writes and durable registry data; turn reads back only to a reviewed bounded compatible path. Never undo B0 by recreating uppercase records. Do not bundle a Redis-client or runtime migration.


## Release contract

Record before/after evidence and run the affected backend checks and both Apple bundles for shared client changes. Update current reference docs and the per-platform release record. Preserve existing data and compatible old clients. Shared backend changes require Linux tracking. No deployment is authorized by this document. Close the whole stated scope when shipped; unrelated discoveries become separate roadmap items.


Local implementation checkpoint, 2026-12-05: one validated Lua primitive now creates device hashes through both usage and version-touch paths, maintaining the initial sorted registry member and daily registration/activity together. Returning records do not consume another observation allowance; all existing auth/enrollment attempt gates remain. Observation defaults off and stores only the existing server-salted network HMAC, with IPv6 /64 and mapped-IP normalization. No enforcement is exposed. Atomic source writers now maintain aggregates and Pro/provider/identity indices; the registry remains incomplete until bounded backfill/repair/compare and paginated reads land; admin reads stay unchanged. Exact tests, review and remaining rollout gates live in the release checklist.

Registry spelling decision (2026-12-05): members retain the actual stored key spelling. Reference-counted lowercase identity indices keep distinct-installation counts separate from record counts. Canonical adoption removes the twin contribution and retains the earlier known creation score. Re-creation updates the score and counts another registration event; repair must remove stale members. Existing canonical routing remains authoritative. No read cutover is included in the writer unit.


Operator/cursor checkpoint (2026-12-05, local): bounded SCAN checkpoints retain overflow and safely replay lost responses; independent shadow comparison and derived-only reset are implemented. Readiness requires fresh clean comparison, known creation dates, canonical setup, public Apple attestation and seven actual account-mode days. Registry pages use a creation watermark with exact-ID ties, reset/re-score invalidation and a 100-ID limit. The bounded SCAN rollback fingerprints inventory changes. Admin consumers are now wired locally for focused review; hosted validation and activation remain gates. The backend runbook owns commands and precision tolerance.
