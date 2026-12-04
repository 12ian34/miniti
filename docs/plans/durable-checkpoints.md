# Reduce finalized transcript loss after an abrupt exit

Current release checkpoint, 2026-12-04: assigned to [3.12.0](../releases/3.12.0.md), after its first language/shortcut work. Implemented locally; focused disk/timer tests pass on Mac and iOS. Final lifecycle/hardware acceptance remains in the release checklist. Original package/stage IDs and acceptance remain below. The [current 3.12 contract](../releases/3.12.0.md#current-account-and-registry-contract) owns compatibility and activation; older release-stage labels below are historical inputs.

Status: local 3.12.0 implementation; not released. Reconciled 2026-10-27. Priority is in [the roadmap](../roadmap.md). This is a bounded deliverable, not an ongoing maintenance programme. Scope is selected; runtime evidence remains pending.

Not in 3.10.0 (Ian, 2026-11-15, decision S-1); confirmed for 3.11.0 by Ian on 2026-11-16, then moved to 3.12.0 by Ian later the same day when 3.11.0 was cut down to subscriptions, usage and lifecycle; not started. B4 moved with it, so the shared store fixture and schema step (E-5) still apply, in 3.12.0. Originally proposed for 3.10.0 as CK1 on 2026-11-11. It runs on the store B4 migrates, so it shares B4's released-store fixture and joins B4's schema step only if it ever needs a persistence change (E-5). Slices and acceptance: [3.10.0 checklist](../releases/3.10.0.md#ck1-durable-finalized-transcript-checkpoints-proposed).

## Scope

Original P0.4: measure and shorten the durable checkpoint interval for finalized transcript changes, targeting a coalesced 5–10 second experiment. Unfinalized interim speech remains best effort. No new backup/cloud product or save-queue rewrite.

## Implementation and tests

Measure save cost first. Keep per-meeting coalescing, off-main planning, revision fences, background leases and termination fail-open behavior. Never replace this with one global latest payload. T11 disk-backed journey tests and relevant T09 start/stop/handoff tests belong here. Reproduce forced termination, rapid handoff, resume, deletion during save, failed write and long transcripts with reload from disk, not an in-memory “relaunch”.

## State-machine acceptance criteria

Mapped on 2026-11-09 from the [Apple-app inventory](../research/implicit-state-machines-2026-11-08.md): R1–R4 (session, finalization, handoff and save queue), D1/D2 (commit failure and deletion), D3/D4 (delivery checkpoints) and P1 (termination/background leases). Use these boundaries to validate the checkpoint experiment within the existing save queue.

- Distinguish capture stopped, transcript durable, AI settled and delivery released. Hold final AI while starting another meeting; assert that the first transcript is durable and neither meeting's save payload or completion identity is replaced by the other.
- Interrupt rapid handoff/resume and coalesced writes, then reopen the actual disk store. Assert per-meeting revisions and finalized content against the measured checkpoint bound. A stale save after deletion must not resurrect the meeting.
- Inject a failed write before a checkpoint or delivery handoff. Assert the durable watermark does not advance, an in-process retry saves the latest valid revision, and reopening recovers the last successful checkpoint. No completion marker may advance ahead of the required durable save.
- Exercise termination/background completion against a held save and its deadline. Assert the lease/completion is released once and the resulting disk contents match the acknowledged checkpoint; keep physical OS termination evidence separate.

Extend existing meeting-journey, handoff and outbox coverage with disk-backed assertions. Preserve the valid overlap of a new recording with an older meeting's AI finalization. This work does not require a replacement session enum, save-queue rewrite or state-machine framework.

## Acceptance and rollback

Document the measured maximum finalized-content loss, write frequency, main-thread stalls and recovery behavior on both platforms. It must be materially below the present 60-second checkpoint boundary without resurrection or cross-meeting payload loss. Return to the old cadence if resource budgets regress; preserve the queue and persisted data. Hardware/OS termination evidence stays in the release record.


## Release contract

Record before/after evidence and run the affected backend checks and both Apple bundles for shared client changes. Update current reference docs and the per-platform release record. Preserve existing data and compatible old clients. Shared backend changes require Linux tracking. No deployment is authorized by this document. Close the whole stated scope when shipped; unrelated discoveries become separate roadmap items.


## Local implementation, 2026-12-04

The timer now checkpoints dirty finalized content every five seconds in common run-loop modes, using the existing per-meeting queue, fingerprint coalescing and retry/durability fences. A single committed transcript snapshot avoids repeated attribute reads while the context is clean; ordinary append diffs avoid indexing unchanged persisted models. External saves, unsaved changes and model/revision changes invalidate this optimization; edits and deletions retain the full path. Explicit lifecycle saves remain immediate. The [release checkpoint](../releases/3.12.0.md#ck1-durable-checkpoints-and-released-store-fixture) records measured cost, real SQLite reopen coverage and remaining OS/lifecycle gates. No schema change is needed for the timer. The shared fixture copies the released 3.11 stored declarations/initializers, preserving legacy content before adding LG2/SN1 evidence; B4 will extend the same fixture.
