# Account integration connections and explicit routing

Current release checkpoint, 2026-12-04: selected for [3.12.0](../releases/3.12.0.md), implementation in progress locally; the release checklist owns tested slices and remaining gates. The [current account contract](../releases/3.12.0.md#current-account-and-registry-contract) supersedes all old S-stage, capability and compatible-version assumptions. B0–B3 is the shipped simple ownership design, with its separate production switch still pending. Original package IDs and the data/behavior contract below remain; do not build from the rejected cutover plan. The release checklist owns order and evidence.

## Deliverable and boundary

B5: account-owned Google/Attio/Twenty connections, explicit selection where ambiguous, compatible adoption and real disconnect. No automatic CRM workflow expansion.

## Prerequisites and decisions

B0–B3 complete. Preserve existing device connections and OAuth state in flight. A phone using CRM Y must not silently use another device’s CRM X.

Use the current release's explicit connection readiness and old-client transition gate. Shipped 3.11 copy says meetings/connections stay with the device; it is not consent to new routing. Present one fresh review on compatible clients before the changed transition. Preserve proven same-account repair. B5 backend work does not depend on B4 backend work, but both join the same review and release acceptance.

## Account ownership behavior

- Google Calendar, Attio and Twenty authorizations belong to the miniti account. Signing in on another supported device makes those connections available without another provider login, unless the provider requires reauthorization. Adding a recovery method to a guest account keeps its existing account ID and connections; mandatory email is not introduced.
- Signing out, removing a device or moving it from A to B leaves A's connections with A. The departed device loses access to A's tokens, cached calendar/CRM results and queued connection operations. B must never adopt A's legacy tokens merely because they share the same installation ID. Other devices on A continue using A's connections.
- Connection ownership and device preferences are distinct: calendar selection, recording automation and automatic CRM sending keep their explicit settings. Availability on another device does not turn on automatic recording or sending. Existing per-device connection choices survive migration; ask when multiple eligible connections make the destination ambiguous. An explicit `none` stays disconnected on that device and must not fall through to the sole-connection default.
- Distinguish **stop using on this device** from **disconnect from this account**. The first clears local routing/use; the second removes the shared connection, explains that other devices will lose access, and revokes upstream where supported. Account deletion removes its connections; ordinary sign-out does not.

Migration boundary: before activation, connections follow the device under the released 3.11 contract. During the activation pause take a fresh verified live-membership snapshot, backfill every eligible legacy token and its route, compare and only then enable account ownership. A device that moved A→B before the snapshot adopts its connection to B; afterwards leaving B leaves the connection with B. No membership/unresolved ownership means reconnect. The pause must also fence/drain legacy OAuth, refresh, connect/disconnect and deletion writers; account-change serialization alone is insufficient. An old OAuth callback after the boundary must restart when ownership cannot be proven. New OAuth state captures the initiating account and credential generation.

After activation, every read/refresh/send/disconnect rechecks current account authorization and connection revision. Status adoption is an idempotent repair against the retained activation snapshot only, not an alternative live owner-inference path. The 30-day legacy-key TTL is cleanup, never authority. Reused-ID create, remote revoke, credential replacement and late callbacks cannot attach former-account credentials to a new membership. Test pre-activation A→B (adopt B), post-activation A→B (retain A), both UUID spellings, missing live membership, lost responses and concurrent refresh/callback during the pause.

## Implementation contract

### B5: integrations as account connections (miniti-api, clients)

**Today:** `{provider}:token:{deviceId}`, no account view, no TTL, no Attio or Twenty disconnect.

**Proposed authoritative record:** `conn:{accountId}:{provider}:{connectionId}` hash (tokens, upstream identity label, `connectedByDevice`, `connectedAt`, `scope`), index `conn:{accountId}:{provider}`. Each installation keeps a routing choice per provider: `auth:installation:{id}.routing.{provider} = connectionId | legacy (pending repair only) | none`, written by the client when the person chooses, by migration otherwise. Device-side `@AppStorage` keeps auto-export and routing preferences, never tokens.

**Resolution order on every status, search and send:** (1) explicit `connection_id` in the request; (2) the installation's stored routing; (3) if the account has exactly one connection for the provider **and** the installation has no legacy token, that one; (4) otherwise `409 connection_required` with the list, and the client asks. After activation `legacy` is only a pending-repair marker, never permission to use a device-keyed token. Resolve it to an account connection against the retained activation snapshot and current owner, or require reconnection; do not fall through to another sole connection. During the paused backfill, the Mac-X / phone-Y choices become explicit account-connection routes, so neither silently pre-empts the other.

Every explicit ID, stored route and snapshot-based repair is authorized against the current account before returning status/data, refreshing tokens or dispatching work. The same rule covers calendar list/event reads. A stored `none` terminates resolution without default selection. Sign-out/account change clears account-scoped caches and fences held responses; queued sends retain their original account/connection and cannot be rerouted by destination defaults.

**Migration:** the paused backfill uses the verified snapshot owner, with an atomic owner/revision-checked adoption. No existing connection: create and set that installation's route. Same verified upstream identity: deduplicate safely without overwriting a newer token revision. Different or temporarily unverified upstream identity: create a separate connection and preserve its token and installation route; deduplicate only after proof, never drop a working token merely because the provider identity lookup is unavailable. Distinguish this from unverified miniti account ownership, which cannot be adopted. A provider outage during backfill leaves Mac-X and phone-Y independently routed and usable when the provider recovers. An installation already on another account cannot select a repaired source connection. Retain the snapshot/adoption receipt for retry; unresolved rows are explicitly unavailable and require reconnect. Rename adopted legacy keys with the existing 30-day cleanup TTL only after comparison succeeds.

**Lifecycle:** disconnect routes for all three providers remove the connection, set every installation routing that pointed to it to explicit `none`, and revoke upstream where the API offers it (Google yes; Twenty/Attio only if a documented endpoint is verified during the provider adapter slice; otherwise disconnect locally and explain provider-side revocation separately). Rotation, revoke and transfer leave account connections alone; a transferred installation keeps its routing only if the destination account holds that connection, else `none`. Account deletion removes them.

**Tests:** old Apple and Linux Google disconnect calls remove the shared account connection and invalidate a second device's route/cache without silently selecting another connection; resolution order including the Mac-X / phone-Y scenario (phone keeps Y); adopt when empty; wrap when different; shared use from a second device after an explicit choice; `connection_required`; disconnect clears routing; legacy TTL; transfer resets routing to the destination's connections; account deletion cleanup.

## State-machine acceptance criteria

Mapped on 2026-11-09 from the [Apple-app inventory](../research/implicit-state-machines-2026-11-08.md): V1 (OAuth, search and manual CRM send), A1 (calendar connection evidence) and D3/D4 (completion and durable delivery). These refine B5 and the roadmap's remaining T16 coverage; shipped sync/webhook behavior remains owned by the [sync/delivery plan](sync-and-delivery-reliability.md).

- Hold OAuth/status/search/send responses across adoption, account transfer and disconnect. Assert that a late response cannot restore a disconnected connection, overwrite the current selection or silently route the phone's CRM Y to the Mac's CRM X. Distinguish unresolved/failed status from confirmed disconnection.
- Capture the intended account and connection for queued and in-flight sends. Test transfer or disconnect before dispatch and during a request: retain attribution, never silently reroute, and document whether an already-authorized remote request may finish.
- Cover note-success/task-failure and lost-response retries under an explicit duplicate-prevention contract before changing connection ownership. Assert which remote operation is retried and which successful operation is preserved.
- Preserve the distinction between completion staged, durably handed off, released for sending and remotely acknowledged. Re-run relevant first-completion/outbox regressions so an ownership change cannot release an incomplete payload or make a local marker claim remote success.

Record these results with the OAuth and partial-send tests required by T16. A unified export engine or new automatic CRM workflow is outside this deliverable.

## Design-system follow-through

Use the shared primitives from [UI consistency/accessibility, order 3d](ui-consistency-and-accessibility.md). The [design audit](../research/design-system-audit-2026-11-09.md) assigns this plan delivery-status presentation from D16, applicable connection/Playbook/delivery Settings sections from D17 and changed-control focus checks from D13. Share connection validity/status, probe result wording and retry/discard presentation. Keep iOS URL keyboards, native navigation and platform-specific providers, and leave routing/authorization in the existing B5 and outbox owners. Playbook section reuse does not expand B5 into a new server-owned Playbook connection model.

Acceptance: unresolved, connected, disconnected, queued, partially sent and failed states are distinguishable; large text and keyboard/VoiceOver reach the appropriate actions; note-success/task-failure retry preserves the successful send. Preserve native provider capability differences and Mac-only private mode. Unrelated speaker/model settings and recording banners stay deferred. Record closed audit findings here and in the shared disposition register.

## Acceptance and delivery

Test lower/uppercase legacy adoption, concurrent adoption, token refresh, explicit/installation/sole-connection/ask order, account changes, disconnection and old clients. Record admin adoption counts and Linux routing parity.

Also test sign in on a second device without a new OAuth grant; guest recovery-method addition; A-to-B transfer before the first adoption/status call; OAuth callback after transfer; old-account calendar/CRM cache invalidation; explicit `none` with one available connection; same-upstream concurrent adoption; disconnect racing token refresh; device removal leaving other devices connected; and account-wide disconnect leaving every client unable to use stale routes. Automatic recording/sending preferences must remain unchanged. Define compatible old-client handling of `connection_required` before enabling adoption for them.

Run affected backend checks and both Apple bundles when shared client code changes. Record actual device, old-client and storage evidence in the release record; a skipped check is unverified. Deploy additive backend support before its client readers. Preserve existing account IDs, data, credentials and unrelated work. Record Linux compatibility/tracking for every shared change. No push, deploy or release is authorized by this plan.

Close this plan only when its complete stated scope has delivery evidence. Independent discoveries get a new roadmap item; release blockers are recorded as explicit scope amendments before implementation.

Rollback: retain owner-enforcing resolution after adoption; never restore device-owned fallback to a moved installation. Disable new transitions and preserve adopted tokens/selection metadata while fixing forward. [History](../archive/enrollment-identity-plan.md).


Apple local implementation checkpoint (2026-12-05): shared account selectors, transition counts, account/routing response fences, calendar cache invalidation and durable CRM destinations are implemented. First-load identity is a baseline, not a change: preparation notes survive relaunch and same-account repair. Persisted selection snapshots provide offline destination identity only; a fresh account-owned list authorizes dispatch. Missing lists remain unknown and retry, while loaded none or a mismatched destination refuses sending. Managed completion with no known destination retains its account-bound completion marker until evidence arrives; unknown BYOK destinations retain the manual-review behavior. A transient waiting flag avoids scanning History on ordinary connection polls. Controls remain gated by backend policy; automation preferences stay unchanged. A request already admitted to a provider may complete before a concurrent route change is observed; the client discards its stale response and stops automatic retries on `connection_changed`, because the remote outcome is unknown. Connection-service errors after starting the write request also stop automatic retry because the result may be unknown; preflight/search availability errors still retry. Existing network-loss and partial-task retry semantics remain unchanged. The release checklist owns focused tests, native journeys, review and open hosted/device evidence; this is not activation acceptance.
