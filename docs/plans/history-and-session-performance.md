# Large-history responsiveness and sustained-session budgets

Current release checkpoint, 2026-12-04: assigned to [3.12.0](../releases/3.12.0.md), after its first language/shortcut work. HP1 History search is implemented locally; focused tests and measurements are recorded in the release checklist. Sustained-session and final native acceptance remain open. Original package/stage IDs and acceptance remain below. The [current 3.12 contract](../releases/3.12.0.md#current-account-and-registry-contract) owns compatibility and activation; older release-stage labels below are historical inputs.

Status: HP1 partially implemented locally for 3.12.0; not released. Reconciled 2026-10-27. Priority is in [the roadmap](../roadmap.md). This is a bounded deliverable, not an ongoing maintenance programme. Scope is selected; runtime evidence remains pending.

Proposed split on 2026-11-11 (decision S-2): HP1, budgets, History search snapshot, long-session baseline and measured fixes, for 3.10.0; HP2, the design-system consolidation below, stays later. Update 2026-11-15 (Ian): the split stands, HP1 is not in 3.10.0 and was confirmed for 3.11.0 (Ian, 2026-11-16) and moved to 3.12.0 by Ian later the same day; not started. Slices: [3.10.0 checklist](../releases/3.10.0.md#hp1-history-and-long-session-budgets-proposed).

## Scope

Original P0.7, P1.1 and P1.5; T15 performance evidence and relevant T09/T11/T12 journeys. Establish a 60+ minute recording baseline on Mac/iPhone and make History search/grouping and Coaching responsive on 10/100/1,000-meeting fixtures. Existing query grammar is shipped; do not redesign it or introduce semantic search.

## Implementation and tests

Measure CPU, memory slope, main-thread stalls, save-plan/apply/commit, view invalidation, battery/thermal behavior and scrolling. Debounce queries, compute a single immutable result snapshot per query/revision off the main actor, and replace repeated membership scans with sets where measured. Preserve rankings, snippets, quoted/field/date query semantics, pins, deletion, accessibility and search-focus navigation.

Coaching retains exact aggregate data, six independent metric scales, numeric sequence ticks and missing-data semantics. Downsample rendered points only if measured, preserving accessible/hover values. Exercise long transcripts, insights, live panes, resizing, recovery and hundreds of saved meetings. Record a repeatable benchmark procedure and hardware/toolchain, not a bare percentage.

## Design-system follow-through

Selected mapping, 2026-11-09: the [design audit](../research/design-system-audit-2026-11-09.md) and [order 3d disposition register](ui-consistency-and-accessibility.md#audit-ownership-register) assign this plan the broader D11 insight/card/content consolidation, D12 metric-help model and adaptive presentation, D14 single scroll ownership and D15 shared insight rails. Include notes-editor/section-header reuse, Coaching metric/filler presentation and the saved-review portion of D16 where these surfaces change. D13 keyboard checks apply to the changed controls. Immediate text metrics, contrast, tab parity, help hit targets and the temporary action-checkbox correction belong to 3d and are not deferred here.

Share content between live/saved meetings and Mac/iOS while keeping each screen's navigation, scroll container, pane sizing, save timing and selection owner. Use existing speaker presentations where semantics match; preserve grouped Others details, resolved-self identity, all six metric meanings, chart domains and missing-data handling. Reuse existing card, sidebar and help primitives, with deliberate platform density/presentation variants. Keep native iOS sheets and Mac popovers where appropriate.

Before extraction, record representative live/history results and performance on the same fixtures. Acceptance requires equal content/order/metrics, preserved transcript selection/correction and copy/export, one vertical scroll owner per insight screen, stable section/tab selection on updates, reachable keyboard/VoiceOver actions and no large-text clipping. Compare view invalidation, full-document work and scroll/measurement costs before and after; extraction alone is not evidence of a performance improvement. Validate smaller early extractions in the feature that ships them and update this scope to avoid duplicate work. Do not create a generic screen engine or mix persistence/AI-operation redesign into this package.

## Acceptance and rollback

Set explicit measured budgets before optimization; demonstrate stable resource behavior and responsive interaction with unchanged results. Retain the prior result engine as a reversible implementation until parity passes; no persisted index migration without its own compatibility design. Keep hardware limits explicit.


## Release contract

Record before/after evidence and run the affected backend checks and both Apple bundles for shared client changes. Update current reference docs and the per-platform release record. Preserve existing data and compatible old clients. Shared backend changes require Linux tracking. No deployment is authorized by this document. Close the whole stated scope when shipped; unrelated discoveries become separate roadmap items.


## Local History search, 2026-12-04

Mac sidebar/History and iOS History use a shared per-surface result store. Queries debounce; model values are copied in bounded batches, and matching/ranking runs on immutable Sendable values off the main actor. A revision key invalidates changed content; superseded queries cannot publish. Deleted IDs are filtered before mapping results back to current models. Title/person/date-only queries avoid transcript loading; transcript search uses the existing revision cache. iOS grouping uses ID sets instead of repeated membership scans. No persisted index or query grammar change. HP2 extraction remains deferred.

The [release checklist](../releases/3.12.0.md#hp1-history-search-snapshot) owns measurements and runtime limitations. The existing search acceptance suite preserves scores/snippets/filter semantics; the added asynchronous tests cover cancellation, edits, deletion, lazy transcript loading and store consistency. The async/sync consistency fixture shares a matcher; the retained pre-change tests and mechanical diff review support released-behavior parity. Pending queries and single-result deletion retain truthful display states. This is a main-thread responsiveness change, not a claim of lower total CPU or completion of long-session thermal/battery acceptance.
