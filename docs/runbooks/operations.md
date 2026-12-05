# Operations, diagnostics and support

Current alert delivery follows the 2026-12-05 policy below; dated evidence later in this file is historical. [Logging and monitoring](../plans/logging-and-monitoring.md) and [incident alert clarity](../plans/incident-alert-clarity.md) are delivered records; [operator emails](../plans/operator-alert-emails.md) records the earlier model-probe correction. Backend [runbook](../../../miniti-api/docs/agents/05-runbook.md) and [environment contract](../../../miniti-api/docs/agents/02-environment.md) own command/config details.

## Read health without triggering checks or mail

From `miniti-api`, use `node scripts/admin-stats.mjs summary`, `ops`, `deepgram`, `digest`, or `events` with the documented filters. The [admin-stats cookbook](../../../miniti-api/scripts/admin-stats-curl.md) is the read-only HTTP equivalent. Prefer stored state for inspection; refresh options run probes and can send alert/recovery mail. Do not print .env, cookies or tokens.

Auth: ADMIN_READ_TOKEN is read-only for GET admin routes. The script can instead use a session cookie obtained with the server-only admin secret. Mutations require a session and appropriate Origin; never give the bot the mutation secret. Token rotation takes effect on deployment. There is no requirement to build an admin MCP.

## What currently alerts

| Check | Schedule / rule |
|---|---|
| Deepgram | Hourly at :15. Read balance and make a real listen handshake with a granted token; close on 101 without audio. Low below configured balance threshold (default $25); provider refusal critical. Grant 200 alone does not prove listening works. |
| Ops | Hourly at :45. Client/server error counts, OpenAI, Resend, Neon, KV, Polar config, cron ages and spend. |
| Fleet client errors | At least 5 error-level events from at least 2 public-build devices in an hour; supplemented by the single-device evaluator below. Known test builds remain visible in diagnostics. |
| Single-device incidents | Immediate mail for lost transcripts, storage/sign-in failures, repeated failed starts, ongoing explained transcript gaps of 2+ minutes, and substantial gaps of 10+ minutes. Three public-build devices with hard recording failures in an hour retain the fleet alert. Routine recoveries, isolated failed starts, historical observations and shorter accumulated gaps go into the daily summary. Audio recovery cannot hide an unreported lost transcript. Counts are events, not failed meetings. |
| Server errors | At least 5 recorded 5xx/uncaught route errors in an hour. Content-free fixed details. |
| Providers | A synthetic OpenAI output-budget failure is unknown and goes in the daily summary, without outage escalation. Other explicit provider refusal is critical; rate limiting warns. Network/5xx is unknown; three consecutive hourly unknown checks warn. Repeated manual checks in one hour do not advance that streak. |
| Spend | Warn at 80%, critical at 100% of configured budgets; values are operational settings, not permanent product costs. |
| Daily operations summary | Normally 07:45 UTC, only with new observations or an outstanding probe-budget problem. Maximum 20 groups plus an omitted count and admin link; no old-history dump on first deployment. Failed sends retry a saved, identical packet. |
| Weekly business digest | Monday 07:00 UTC. Money, usage, provider/cron health, alerts and restore outcomes. A missing digest requires investigation; it is not an independent dead-man monitor. |

Provider/server warn/critical emails immediately on a check run; repeat critical every 6 hours, warning daily, one recovery. Spend repeats slower. There can be almost an hour before an incident is evaluated. Resend failure can prevent its own alert. The deployed public `/api/health/monitoring` exposes stale job/probe/mail evidence for external monitoring. UptimeRobot setup is user-reported in the release record; independently verify the monitor/contact before relying on coverage. HTTP 200 is not inbox proof.

Polar config trims/validates known malformed UUID-shaped env input, reads subscriptions with an organization filter and uses a narrow unknown-key validation probe; never activates a license. Product ID shape is checked, not ownership or successful activation. The success wording now distinguishes organization-filter acceptance from product-ID format validation. Restore outcomes supply actual restore evidence: any provider_config in 7 days makes the check critical after successful probe reads; three provider_unavailable outcomes warn. A green check is not an end-to-end purchase/restore test.

## Investigating a user who says “listening, nothing happens”

1. Identify app version/build, OS, device and time range from support details or existing diagnostics. Do not infer account ownership from a name/IP.
2. Inspect stored provider health and client events together. Separate mic/source failure, no converted PCM, pre-connect refusal, connected-but-no-transcript and auth/grant failure. A successful `/api/session` does not prove the client reached Deepgram.
3. Read warnings as well as errors and retain the event timestamp/version. Repeated recoveries are evidence of degradation, not necessarily successful recording. Ordinary silence is not transcript failure.
4. If no events exist, inspect diagnostic choice, queue/auth connectivity and retention coverage. The client may be unable to report because the credential or network is the failure. Ask for the local diagnostic export when needed; no reports does not mean healthy.
5. Match the actual release and recording route to known fixes. 3.4.0 fixed failed-mic coupling; 3.5.0 added generation-fenced initial Deepgram completion and timeout handling. Local 3.7.0 adds bounded drain, coordinated retries and separate connection/transcript recovery evidence. Do not promise the release fixes every silent recording.

The global event list is capped at 2,000, per-device at 300. It is not a guaranteed seven-day archive. O2 shipped in 3.5.0: a durable single-flush queue preserves arrivals across awaits, stable event IDs deduplicate lost-response retries, detailed events/dedupe expire after 30 days and aggregates after 90. Capacity, older clients and missing reports still prevent a complete denominator; counts are observations, not exact incident totals. Share Diagnostics choice and content-free fields remain mandatory; no raw ring-log upload, transcript, audio, email, device name or unrestricted error description.

## Outstanding operator checks

Vercel failed-deploy/domain notifications, bot read-token usage and a rotation drill need recorded verification. Deepgram auto-recharge was deliberately deferred by Ian, not accidentally omitted. UptimeRobot setup/mail QA was reported by Ian for 3.5.0; independent configuration, alert-contact and inbox evidence is not recorded. Use synthetic provider inputs; never activate a license or send a test alert without appropriate explicit authorization.

Historical deployment/config evidence: [ops](../archive/ops-alerting-plan.md), [admin access](../archive/admin-stats-access-plan.md). Preserve timestamps; do not treat their old green results as current health.

## Monitoring deployment evidence

O1–O6 and `/api/health/monitoring` are deployed. Ian reported UptimeRobot setup and grouped QA in the [3.5.0 release record](../releases/3.5.0.md). Earlier browser inspection found no monitor before that report; it is historical, not current configuration evidence. Preserve the distinction between user-reported setup, independently observed configuration, provider mail acceptance and inbox delivery. Do not recreate or send a test alert merely to read health.

## Alert drill-down and age

Incident emails now link to `/admin?device_id=<UUID>#client-diagnostics` through dashboard login (backend `2458ddb`). Old API links redirect for HTML browser navigation; API reads retain authentication and JSON responses. Filtering matches both uppercase legacy and lowercase canonical IDs.

The 2026-10-30 11:45 run sent four recording alerts based on 2026-10-29 events on 3.4.0, not four new failures at send time. Shipped 3.4.0 does not emit the strong `recording_recovered` event; later legacy healthy/reconnect events do not prove transcript recovery. Distinguish evidence age, receipt delay and current failure. The [delivered alert-clarity plan](../plans/incident-alert-clarity.md) records the deployed distinction between recent failures, historical evidence and unconfirmed recovery; repeats need new failure evidence.

For stale cloud counts or early webhooks, use [sync/delivery investigation](../plans/sync-and-delivery-reliability.md): check actual remote presence and event type/revision before interpreting a recent "Last synced" timestamp or a receiver's cloud lookup as proof of successful completion.

## Active model probes, 2026-11-01

Both managed Luna groups are now enabled. The hourly OpenAI check probes GPT-5 mini, GPT-5.4 mini and Luna once each; central insights routing adds Luna only while either opt-in is enabled. Luna uses reasoning none, previous models keep low reasoning, and all probes use tiny synthetic inputs with `store: false`. Read `checks.openai.data.models` and its `checked_at` before claiming fresh per-model evidence. HTTP success proves access, not transcript accuracy. No customer text is used. The [3.6.0 activation record](../releases/3.6.0.md#both-luna-groups-activated-and-verified-2026-11-01) separates live API smoke results from later hourly observations.


## Local model-probe and email update, 3.7.0

Not deployed. The retirement update probes Luna none and pinned GPT-5.4 mini low only. Routing determines each model's current tasks and fallback roles: `configuration_fallback` is true only if it serves no current task and has fallback routes. A primary GPT-5.4 mini specialist route is not labelled fallback-only. Emails retain bounded provider rejection detail and separate observed probe failure from possible customer impact. See [operator emails](../plans/operator-alert-emails.md) and the [release record](../releases/3.7.0.md).

## Local recording usage support, 3.7.0

Prepared locally; backend acceptance must deploy before the reporting client. Use the existing authenticated read-only admin usage/chart/CSV views to compare UTC day, engine and collection start. Local minutes do not consume Deepgram allowance. Keep global totals separate from installation-filtered totals: older clients, expired/offline reports, crash tails, and removed installation breakdowns can prevent reconciliation. Do not reconstruct missing duration from meeting content or optional diagnostics.

Removal uses existing authenticated installation revocation or account deletion, not manual counter subtraction. Revocation removes local per-installation lifetime/daily breakdowns and the latest hardware snapshot; deleting the account also removes its local account aggregate. Global duration totals remain, dedup receipts expire after 35 days, and existing billing/audit and activity policies are unchanged. The removal operation preserves membership until local cleanup succeeds, allowing server-side retry after a storage error; do not report complete cleanup from a failed API response. A revoked/moved installation cannot append or replay local usage under its old owner because ingestion rechecks ownership atomically. This runbook records behavior only; no customer account has been revoked or deleted for testing.

## Alert-noise correction, 2026-12-05

Backend `9d32993` implements the approved scoped correction. The send-history audit found ten OpenAI probe output-budget failures and ten subsequent recovery notices. The synthetic request now allows 512 completion tokens; both managed models returned HTTP 200 and `ok` in direct synthetic checks. This does not claim that every customer request is healthy. No test alert was sent.

The backend [operator email policy](../../../miniti-api/docs/agents/05-runbook.md#operator-email-policy-2026-12-05) owns the exact delivery rules. Known Mac 3.12 test builds 168–170 and Apple versions/builds newer than public release metadata are labelled separately and digest-only; absent build metadata does not suppress urgent delivery. Daily summaries supplement the unchanged weekly business digest. The normal hourly runner picks up the new policy; deployment does not force a check or send mail.

Validation: 1,298 Vitest tests passed (five existing skips), 71 Node tests passed, and test types, lint and production build passed. Coverage includes urgent lost transcripts after later audio recovery, repeated starts, daily grouping, lost-response retries with frozen content, and test-build exclusion from public-fleet alerts. No app update, account/registry deployment or production migration is included. Vercel production deployment `dpl_F1jCTXhc7KRhHB2qSq3jzFTuoT1x` is Ready and aliased to `api.miniti.app` (14:52 UTC). The public monitoring endpoint returned `ok`; a stored-state read showed all checks healthy and zero server errors in 24 hours, with no refresh or email. That state was from 14:45, before this deployment; the next normal hourly run establishes the new policy baseline, so daily-summary production delivery is not yet observed. The primary backend checkout retains its separate unshipped work; its merge passed the 125 focused policy tests.
