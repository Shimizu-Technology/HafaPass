# HåfaPass Operations Runbook

This runbook covers the Phase 1 production foundation. It is an operational contract, not proof that paid-ticketing launch requirements in the [Ticketing Platform Blueprint](TICKETING_PLATFORM_BLUEPRINT.md) are complete.

## Service topology

The initial $7 Render service selects `HAFAPASS_RUNTIME=embedded`: one Puma process with three request threads, Solid Queue 1.7.0's native async supervisor, one job thread, dispatcher and scheduler. PostgreSQL owns durable jobs, recurring work, recovery journals and rate limits. Redis and separate worker/clock services are not required for this profile. Set `DB_POOL=10`; the shared pool must cover the web threads and queue management threads. See [Single-service runtime](SINGLE_SERVICE_RUNTIME.md) for recovery guarantees, measured limits and the later separate-worker cutover.

`HAFAPASS_RUNTIME=solid_queue` runs the same durable PostgreSQL queue with a separate `bundle exec bin/jobs` service. `HAFAPASS_RUNTIME=sidekiq` retains the existing separate Sidekiq, Redis and singleton commerce-clock services. Never run both scheduling authorities, and drain the old queue before changing queue adapters. The future Sidekiq manifest is not part of the initial hosting approval.

Use `bin/render-build.sh` to install dependencies and `bin/release-migrate` once as the web service release/pre-deploy command. Supply a direct `DATABASE_MIGRATION_URL` for Rails PostgreSQL migration advisory locks; application processes retain the pooled application URL. The release wrapper binds database path, endpoint host and port, allowing only Neon's matching `-pooler`/direct hostname difference. A dedicated migration role may differ from the application role. Builds and process startup do not migrate.

The Singapore deployment, secret references, release owner and acceptance sequence are in [Hosted backend deployment](RENDER_DEPLOYMENT_CONTRACT.md). Both runtime profiles expire holds every minute and recover pending Stripe fee evidence every five minutes. SQL profiles also recover eligible persisted domain work every minute. Production never falls back to an in-memory or inline queue.

## Probes and expected behavior

| Probe | Purpose | Healthy response | Load-balancer use |
|---|---|---|---|
| `GET /up` | Dependency-free boot liveness | HTTP 200 | Render platform health path |
| `GET /api/v1/health` | Application liveness | HTTP 200, `{"status":"ok"}` | Operator verification |
| `GET /api/v1/readiness` | Database, queue, worker, commerce clock, redacted configuration, provider, and operational state | HTTP 200 with `status: ready` | Separately monitored dependency diagnostics; never the frequent platform probe |

Readiness returns the same 200/503 to everyone, but the public body is only `{"status": ..., "timestamp": ...}`. The full check detail needs an `X-Readiness-Token` header that matches the `READINESS_TOKEN` environment variable. With the variable unset, detail is unavailable and nothing else changes. Generate a long random value, store it in the password manager, and send it only from operator tools:

```bash
curl -s -H "X-Readiness-Token: $READINESS_TOKEN" https://hafapass-api.onrender.com/api/v1/readiness
```

The detail also reports the database `statement_timeout`, `idle_in_transaction_session_timeout` and Postgres major version (informational, never part of the verdict), and `request_ip_source`, which shows which header supplied the request IP (see "Client IP and rate limits").

In production, readiness requires:

- a working database connection;
- a working durable queue;
- current-release worker and scheduling actors;
- for SQL profiles, recent successful expiry/recovery/fee ticks and no overdue holds or jobs beyond the readiness bounds;
- for Sidekiq, a successful Redis ping, registered worker and singleton clock lease; and
- a complete redacted production configuration contract.

Provider checks return booleans only. They intentionally never return credentials. Production configuration and provider-policy controls are required readiness checks. Resend and the policy register need current approvals (one administrator may submit and approve); live payment mode additionally requires Stripe approval. Redacted configuration presence does not prove actual provider behavior. Staging requires its isolated safety configuration and the selected durable runtime. Simulation remains the default; controlled provider rehearsal requires its explicit allowlists and test-mode configuration.

## Required production configuration

Core runtime:

- `DATABASE_URL`
- `HAFAPASS_RUNTIME`, `RAILS_MAX_THREADS`, `DB_POOL`; `REDIS_URL` only for Sidekiq
- `CLERK_SECRET_KEY`, `CLERK_PUBLISHABLE_KEY`, and explicit production `CLERK_AUTHORIZED_PARTIES` matching the trusted HTTPS frontend origins (independent of CORS)
- `ALLOWED_ORIGINS`
- `FRONTEND_URL`
- `PUBLIC_WEB_URL`
- `PUBLIC_API_URL` (exact HTTPS API origin; application Host authorization)
- `SECRET_KEY_BASE` (persistent release-independent application secret)
- `DATABASE_MIGRATION_URL` (direct release-only connection; never the pooled host)
- `SENTRY_DSN`
- Render's authoritative `RENDER_GIT_COMMIT`, or `GIT_SHA`/`COMMIT_REF` on other platforms, containing the full commit digest for shared readiness, approval, job metadata and Sentry release correlation

### PARTNER_STATS_LINK_SECRET

Purpose-bound HMAC key for partner stats sharing links (p1.15). **Required at boot in production** — a missing value raises `PartnerStatsLink::MissingSecretError`, which the lookup and organizer endpoints catch and return as HTTP 503. Dev and test environments derive a key automatically from `Rails.application.key_generator` and do not need this variable.

Provisioning:

```bash
openssl rand -base64 32
```

Set the value in the Render dashboard under **Environment > Secret Files / Env Vars** for the `hafapass-api` service. The key must be at least 32 bytes of entropy (the base64 output above satisfies this).

**Key rotation:** The model reads the active version from `PARTNER_STATS_LINK_SECRET_VERSION` (integer, defaults to 1) and the secret from `PARTNER_STATS_LINK_SECRET_V<N>` (or `PARTNER_STATS_LINK_SECRET` for version 1). When rotating:

1. Generate a new 32-byte secret: `openssl rand -base64 32`.
2. Set `PARTNER_STATS_LINK_SECRET_V2` to the new secret **and** set `PARTNER_STATS_LINK_SECRET_VERSION=2` before or at deploy. New links will be signed with V2.
3. Keep all previous version secrets configured; removing `PARTNER_STATS_LINK_SECRET` (V1) or `PARTNER_STATS_LINK_SECRET_V<N>` makes active links using that version unrevealable.
4. After all old links expire (90 days after the event ends), old version vars may be removed.

Provider-specific configuration remains documented in the root README. Put secrets in the deployment platform's encrypted environment store. Never put values in source, CI YAML, command output, screenshots, or support tickets. The exact Gate C contract and evidence procedure are in [Gate C Production Environment](GATE_C_PRODUCTION_ENVIRONMENT.md).

## Monitoring and alert rules

Backend and frontend errors are reported to Sentry when their DSNs are configured. The backend attaches environment, release, request ID, job ID/class/queue, and authenticated internal user ID. The frontend attaches environment, release, route context supplied by the SDK, and authenticated Clerk user ID. Neither side enables default PII or deliberately captures request bodies, payment data, email addresses, or tokens.

Create these alerts in the production monitoring project before a pilot:

| Alert | Trigger | Initial response |
|---|---|---|
| Readiness unavailable | 2 consecutive 503 responses or 2 minutes unavailable | Check database, selected queue actors, successful ticks and oldest due jobs |
| Web error spike | 5 unhandled server errors in 5 minutes | Inspect release and request IDs; roll back if release-correlated |
| Worker exception | Any new background-job issue; page after 5 events in 10 minutes | Inspect job class/ID, dependency status, retries, and dead set |
| Worker missing | readiness reports `no_active_process` for 2 minutes | Restart the owning service and confirm current-release actors and progress |
| Payment/webhook error | Any new payment/webhook issue; page after 3 in 5 minutes | Stop risky deploys, preserve provider event IDs, reconcile before retrying |
| Frontend crash spike | 10 affected sessions in 10 minutes | Inspect browser/release pattern and activate recovery/private preview if needed |

`OperationalAlertJob` runs every 5 minutes (`config/recurring.yml`). A signal above zero sends one Sentry message, level error, with the fingerprint `operational-alert/<signal>`, so each signal stays one Sentry issue. It alerts when the count rose since the previous check, and otherwise repeats at most every 6 hours while the count stays above zero; a count that falls to zero and comes back alerts at once. The last count and alert time are kept per signal in the `runtime_alert_states` table, so deploys and restarts don't re-alert.

| Signal | Counts | First response |
|---|---|---|
| `exhausted_message_deliveries` | Failed deliveries with 5+ attempts that failed in the last 24 h | Check Resend status, then use **Resend failed messages** in the support console (below) |
| `failed_payment_webhooks` | Stripe webhook events in `failed` status | Admin → Operations; reconcile against Stripe before any replay |
| `stripe_webhook_failures` | Stripe receipts that failed in the last 15 minutes or hung in `processing` for over 10 minutes, once there are 3 or more | First three actions in [Incident response](INCIDENT_RESPONSE.md#monitoring-alerts-what-they-mean-and-the-first-three-actions) |
| `stripe_unverified_deliveries` | 3+ deliveries in 15 minutes were rejected for a bad signature (or no signing secret configured) **and** no verified receipt for 30 minutes while payments were started or paid payments lack their success webhook. Rejections alone only produce an `info` note | Same list. Wrong or rotated signing secret |
| `stripe_webhooks_silent` | A payment recorded as paid has no success webhook after 30 minutes, **or** 10+ payments started in 30 minutes with no webhook at all. Live mode in production | Same list. Never fires because nobody is buying |
| `open_reconciliation_exceptions` | Open reconciliation exceptions | Finance review; never close with a database edit |
| `undispatched_event_notices` | Event notice outbox rows 45 minutes past their scheduled dispatch (after automatic recovery), or out of automatic recoveries | Inspect the dispatch job and worker logs. After correcting the failure, retry the failed execution if automatic recovery exhausted its three attempts. |
| `failed_background_jobs` | Solid Queue failed executions in the last hour | Inspect the job class and error before retrying |

The three Stripe webhook signals behave a little differently: they repeat hourly instead of every six hours, do not re-alert when more evidence arrives during the same incident, and send one `info` message when the count returns to zero: `recovered` (the cause was put right after the incident opened) or `quiet` (the evidence only aged out, or cleared before it could be paged; unresolved rows may remain), with separate fingerprints. A new incident after a closed one pages again (a 10-minute storm guard defers only an immediate re-open). Thresholds are environment variables; see [Monitoring setup](MONITORING_SETUP.md).

The same line is written to the log as `{"event":"operational_alert",...}`, so it is visible without Sentry.

After a Resend outage, the support console's **Resend failed messages** button (or `POST /api/v1/support/message_deliveries/bulk_resend` with `status=failed` and optional `failed_after`, `failed_before`, `event_id`) queues up to 500 failed messages per request, oldest first. It skips messages the provider already accepted, messages past the safe replay window, messages already queued for a replay in the last 15 minutes (`message_deliveries.replay_requested_at`, also set by a single **Retry delivery**), and addresses that bounced or complained, and reports how many it skipped for each reason. Each queued message writes a `message_delivery.replayed` audit entry. One request examines at most 2,000 candidates; `remaining` counts the eligible messages it did not reach. If the response says more remain, run it again: the next run takes the next batch, never the messages just queued. If the request times out or the response is lost, the outcome is unknown: check the delivery list and the `message_delivery.replayed` audit entries before running it again. A message whose replay failed again becomes eligible 15 minutes after it was queued.

### External alert and uptime setup

These live outside the code. Record the owner and date here once each is done.

1. Sentry (backend project): create the rules in [Monitoring setup](MONITORING_SETUP.md#3-sentry-alert-rules) (they supersede the one-per-fingerprint idea), routed to Leon's phone and a backup contact, and test each one with the labelled test alert.
2. Uptime monitor on `https://hafapass-api.onrender.com/api/v1/readiness`, every 1–5 minutes, alerting when the response lacks the keyword `"status":"ready"` twice in a row. The public body is enough; don't put the readiness token in a third-party monitor.
3. Uptime monitor on the frontend root, `https://hafapass.shimizu-technology.com/`.
4. Render: deploy-failed and service-health notifications for `hafapass-api`, to the same people.

Route routine alerts to the engineering operations channel. Route payment, webhook, and sustained checkout alerts to the on-call owner immediately. Phase 7 must record the actual owners and escalation contacts before pilot launch.

## Incident triage

1. Confirm scope with `/up`, `/api/v1/health` and `/api/v1/readiness`; record timestamps, HTTP status, release, and request IDs.
2. Check the latest deploy and configuration change without printing secret values.
3. Check PostgreSQL connectivity and saturation.
4. For SQL profiles inspect queue failures, oldest due/claimed work and runtime progress. For Sidekiq check Redis connectivity, memory and eviction.
5. Confirm the selected worker and scheduler are current and inspect failed work before replay.
6. Check Sentry by release, request ID, job ID, or provider event ID.
7. For payment or webhook uncertainty, do not manually replay until current persisted state and provider state have been compared. Duplicate effects are more dangerous than a delayed reconciliation.
8. Roll back only the implicated release/configuration. Verify both probes and a representative user flow after recovery.
9. Write a short incident record with impact, timeline, cause, correction, and prevention.

## Worker recovery

After restoring the database/queue or restarting its owning service:

1. Confirm readiness shows `job_queue.status: connected`, `worker.status: active`, and a positive process count.
2. Review persisted failures and provider uncertainty before deleting or replaying anything. SQL recovery retries only its explicit safe interrupted-job allowlist; exhausted or ambiguous financial work needs operator reconciliation.
3. Replay only jobs whose operation is known to be idempotent.
4. Reconcile email/payment side effects against their provider before retrying ambiguous jobs.
5. Watch the worker exception alert and queue latency until the backlog is cleared.

### Privacy confirmation cleanup

When the failed-background-job alert fires, inspect failed executions for `PrivacyRequestConfirmationCleanupJob`. Use the internal request and queue job IDs to inspect the pending cleanup and confirm the job arguments match the request. After correcting the failure, such as restoring audit writes, check the request's current legal hold and delivery lease before retrying the exact failed Solid Queue execution with `SolidQueue::FailedExecution#retry` in the affected runtime. Verify the request status, confirmation redaction, and audit afterward. An interruption during S3 or Clerk deletion can leave a manual follow-up when the handoff lease expires. Check the external system for the actual result before repeating the operation, and record that outcome in the case.

### Guest privacy challenge lock timeout

Guest privacy challenge creation, activation, and verification acquire the global retention advisory lock with a bounded wait controlled by `HAFAPASS_GUEST_CHALLENGE_LOCK_TIMEOUT_MS` (default `2000` ms, valid range `1..15000`), inside a single 19-second per-request deadline shared with Resend HTTP I/O. If background retention work holds the retention lock past the wait budget, the endpoint rolls back and returns a retryable `503 Service Unavailable` (`retryable: true`, `Retry-After: 60` on create, `Retry-After: 5` on verify). On create, a pre-send timeout blocks the request without calling Resend; a post-acceptance activation timeout leaves the code inactive without replaying the email and prompts the guest to request a new code. On verify, attempts are not incremented and the guest can retry the same code once the lock clears.

## Refund recovery

- In **Refund issues**, retry a failed local refund only after checking the earlier provider attempt. A selected-ticket retry retains its selection: pending blocks those tickets, and success releases only their eligible inventory once. A provider timeout is an unknown result, not permission to submit a second return.
- **External refund needs verification** offers **Check Stripe status**. This retrieves operations using the payment's recorded account and environment; an aggregate returned amount alone never fabricates a refund. Historical failed/cancelled external observations reserve no money and do not appear as retryable local requests. Contradictory terminal outcomes, identity collisions, or incomplete provider evidence remain finance-review cases.
- A capture after order expiry/cancellation must not issue tickets or reclaim released capacity. Review the captured charge, return it through the authorized provider/refund process, and verify the recorded return and repeated callback handling. Do not close the exception with a direct database edit or compensate by issuing tickets.
- Keep the original operation identifiers, provider evidence, and independent finance holds until the ledger reconciles. A cleared refund queue alone does not prove that a check was issued, a provider returned money, or settlement is complete.

### Refunding a card order as an administrator

Use **Admin → Orders**, expand the order, then **Refund this order**. This is the path behind the "Contact HåfaPass support" message organizers see once an event has paid out, and behind the support link transfer recipients see after an event change.

- **Everything left** cancels every unscanned ticket, including transferred ones. **Selected tickets** refunds each ticket's value and cancels only those. **A set amount** leaves tickets valid.
- The money always goes to the original buyer's card, and only the buyer gets the refund email. If you refund a transferred ticket, tell its current holder yourself.
- A note is required and is stored in the audit log (`order.admin_refund_requested`).
- After a payout, HåfaPass's Stripe balance pays the refund. Any amount above the organizer's balance shows as a negative balance on their Finances page. The Organizer Agreement lets you deduct it from future payouts or invoice it. Nothing invoices automatically: if they have no upcoming event, send the invoice yourself.
- If a refund comes back unconfirmed, open it again and choose **Check this refund**. That replays the same request and can't refund twice. Don't refund the same order in the Stripe Dashboard while it's unconfirmed.
- Door-cash and other non-Stripe orders aren't refunded here. The organizer records those returns.

## Payment disputes (chargebacks)

A dispute is a buyer asking their bank to reverse a card payment. Stripe takes the money back straight away and charges a dispute fee. We get it back only if we answer with evidence before Stripe's deadline and the bank agrees.

### Who answers, and how fast

- **Dispute owner:** ___ (Leon names this person, task O6). **Backup:** ___. Until both are named, Leon answers.
- The owner must get Stripe's dispute emails: in Stripe, check their user's email notification settings for disputes. HåfaPass records each dispute (Admin → Disputes) but doesn't page anyone when one opens.
- **Acknowledge within 1 business day.** Find the order and tell the organizer, because the disputed amount comes off their payout.
- **Submit evidence within 5 business days**, and always at least 2 days before the "Respond by" date Stripe shows on the dispute. Deadlines vary by card network, so read the date on each one instead of assuming.
- Stripe accepts **one submission** per dispute. Gather everything first.

### What HåfaPass does on its own

Stripe's `charge.dispute.*` webhooks drive all of this. Every change is in the audit log (`dispute.opened`, `dispute.updated`, `dispute.won`, `dispute.lost`).

- **While the dispute is open:**
  - The tickets on the order are suspended. Scanners refuse them ("Payment dispute under review"), the ticket page says so, and wallet passes update.
  - Event-change emails skip the order, except a cancellation notice.
  - An organizer can't refund selected tickets on the order ("Contact support about the payment dispute before continuing"). Stripe also refuses refunds on a disputed charge.
  - An event-cancellation refund for the order waits and resumes when the dispute closes.
- **Payouts while it's open:**
  - The disputed amount is taken out of the organizer's available payout balance.
  - The event's statement can't be finalized ("Resolve pending refunds and open disputes").
  - The reserve can't be held or released, and the event can't be archived.
  - A payout that was already sent stays sent. A later loss can leave a negative balance.
- **Won:** the tickets work again, and the holds lift once nothing else is open.
- **Lost:**
  - The order's tickets are cancelled.
  - The lost amount is posted against the organizer's balance from the dispute ledger. Never add a manual `dispute_loss` adjustment as well ([Settlement and payout operations](SETTLEMENT_AND_PAYOUT_OPERATIONS.md)).
  - Whether Stripe's dispute fee is passed to the organizer follows the Organizer Agreement. If it is, post it only as a documented balance adjustment.
- **Late win after a loss:** Stripe sometimes returns the money later. HåfaPass records it as a loss reversal (`dispute.loss_reversed`).
- **After any outcome:** the payment's Stripe fees go to finance review, and the event's statement must be finalized again before anything is paid.

**Early fraud warnings come first.** Stripe Radar sometimes warns about a stolen card before any dispute. HåfaPass opens an `early_fraud_warning` reconciliation exception, which alerts through the open-reconciliation-exceptions rule.
1. Open the order in **Admin → Orders**.
2. If the tickets haven't been used, use the fraud refund: it refunds the remaining balance with reason "fraudulent" and cancels the unadmitted tickets.

Refunding first usually avoids the dispute and its fee. Once a dispute opens, you can no longer refund separately.

### Evidence HåfaPass has

| Evidence | Where to find it |
|---|---|
| The order: buyer name and email, what was bought, amounts, time | Admin → Orders (search by order number, email or name) |
| The terms the buyer accepted: Buyer Terms version, digest and time | The order record (`buyer_terms_version`, `buyer_terms_accepted_at`) and the audit entry `order.agreement_accepted` |
| Receipt PDF | The order's receipt download |
| Emails sent (confirmation with tickets, refund notices, event changes) and their delivery status | Support → Message deliveries for the order |
| Admission: when each ticket was scanned, on which named device, by which staff member or volunteer, and the result | The event's Attendees page (check-in time), the audit log (`ticket.checked_in`), and the append-only admission records (`admission_actions`). Ask the lead for an export of a ticket's history if the screens don't show enough. |
| Transfers: who received the ticket, and that they accepted with a verified email | The order's tickets and the audit log |
| What the buyer saw: event page, date, venue, refund policy, and any change notices sent | The event page, the event's change history, and the policy version on the order |
| Box-office sales: seller, location, time, tender | The box-office receipt and Drawer report |

HåfaPass stores only a keyed hash of the checkout IP address (`checkout_ip_digest`), not the address itself, so it can't be shown as evidence. Stripe's own payment record shows the card checks (CVC, postal code, 3D Secure); mention them in the cover note.

### Answering a dispute in Stripe

1. **Open it.** Stripe Dashboard (live mode) → Payments → Disputes → the dispute. Note the reason, the amount, the **Respond by** date and the payment ID (`pi_…`).
2. **Find the order.** Admin → Disputes, search by the Stripe dispute ID (`du_…`). Open the order from there or from Admin → Orders.
3. **Decide whether to fight it.**
   - **Counter it** when the ticket was scanned at the door, or the event happened as advertised and the buyer held a valid ticket and never asked for a refund.
   - **Accept it** when the payment looks truly unauthorized and the ticket wasn't used, or when the buyer was owed a refund anyway (for example, a cancelled event). Accepting loses the amount and the fee but ends the work.
   - Check the organizer's refund policy on the event page before deciding.
4. **Gather the evidence** from the table above:
   - screenshots or PDFs of the order, the receipt, the confirmation email's delivery status, the admission record with time and gate, and the event page with its refund policy;
   - the Buyer Terms version the buyer accepted.
   Remove other buyers' details from anything you upload.
5. **Submit it.** In Stripe, choose **Counter dispute** and pick the reason that matches. Fill in the product description: "Event ticket for <event>, <date>, <venue>. Delivered by email as a QR code; one ticket admits one person once." Then upload the evidence. Write a short cover note that walks through the timeline: purchase, email delivered, ticket scanned at <gate> at <time> by <staff>, no refund request. **Submit once.**
6. **Record it in HåfaPass.** Add a support note on the order: the dispute ID, the decision, the date submitted and the evidence sent. Tell the organizer what you did.
7. **Wait for the outcome.** The bank's decision usually takes weeks to a few months. The result arrives by webhook and HåfaPass applies it (see above). Finalize the event's statement again before paying the organizer.

## Deploy order

Both halves deploy by hand. Render runs the API from `hafapass-staging`, and Netlify publishes the frontend from `release` (since Dec 21, 2026). A merge to `main` publishes nothing. Every merge waits for the gate and CI to pass.

To publish the frontend: `git push origin <commit>:refs/heads/release` (fast-forward only, never force). Netlify builds that commit, or skips the build when no frontend input changed (`hafapass_frontend/scripts/netlify-ignore-build.sh`). Confirm the live `/release.json` revision afterwards. Each production deploy costs 15 credits from the team pool that every Shimizu site shares, so batch frontend changes into one release and never loop releases. Only the lead or the named merge owner releases. The daily `Scheduled checks` run flags frontend changes on `main` that have not been released.

To deploy the API: fast-forward `hafapass-staging` to the release commit (`git push origin <commit>:hafapass-staging`, fast-forward only), then deploy `hafapass-api` on Render. The pre-deploy command runs `bin/release-migrate`. Confirm the exact `revision` from `GET /api/v1/health` and complete [deployment verification](#deployment-verification) before advancing the release.

- **API-only or frontend-only release:** merge, then deploy and verify the API if it changed, or move `release` if the frontend changed.
- **Frontend depends on new API:** merge, deploy and verify the API, then move `release` to the same commit. No Netlify lock is needed.

Make API changes expand-then-contract so either order is survivable: add new fields, endpoints and columns in one release and keep the old ones working; switch the frontend; remove the old ones in a later release. A migration must work with the code that is already running, because the old release keeps serving while the pre-deploy migration runs. `strong_migrations` checks every migration added after `20261024310000` and sets `lock_timeout` 10 s and `statement_timeout` 1 h for migrations.

### Render embedded worker handoff

During [Render's zero-downtime deploy](https://render.com/docs/deploys#zero-downtime-deploys), the incoming and outgoing embedded workers can consume jobs from the same Solid Queue database. The worker that completes a job records progress for its own revision. A retiring worker can therefore complete a startup job enqueued by the incoming instance while the incoming revision still lacks fresh progress. Render can start routing traffic after `/up` passes while `/api/v1/readiness` returns 503.

1. Before starting, record the target SHA and the live deploy ID, SHA, instance ID, runtime profile, and approved switch state. Use [Retrieve service](https://api-docs.render.com/reference/retrieve-service) to verify `maxShutdownDelaySeconds` is the 120 seconds specified in `render.yaml`. If the value is missing or differs, resolve it through the service's Blueprint or [Update service](https://api-docs.render.com/reference/update-service) before deploying. Render's [30-second default](https://render.com/docs/deploys#setting-a-shutdown-delay) is shorter than the 35-second Solid Queue timeout. Confirm access to instance-filtered logs, [Metrics → Network Metrics → Total Requests](https://render.com/docs/service-metrics#http-requests) by HTTP status, Sentry, and Admin → Operations. Rehearse the cutover and rollback against the actual recurring schedule in isolation. Defer when paid checkouts, required jobs, or expiries are still in flight.
2. For a flags-off release, check the service and all linked environment groups before and after deploying. Verify that the policy switches have no nonempty `HAFAPASS_ALLOWLIST_*` or `HAFAPASS_POLICY_REVISION_*` settings. Record setting names and whether values are set. Also confirm that anonymous `GET /api/v1/config` reports all affected switches off and the expected legacy launch capabilities.
   - After preflight, if the last good build needs `READINESS_TOKEN`, use Render's [Save only](https://render.com/docs/configure-environment-variables#setting-environment-variables) and [deploy that exact live SHA](https://render.com/docs/deploys#deploying-a-specific-commit). The linked branch may be ahead, and a [historical rollback](https://render.com/docs/rollbacks#whats-rolled-back) restores the selected deployment's service environment. Apply steps 3–6 to the token-only rollout. Record the new deploy ID as the rollback target only after its own instance completes the required jobs through the next fee cycle and the handoff passes. If this rollout fails, use the previous recorded deploy for recovery and hold the candidate.
   - On the live rollback target, verify protected detail with the valid token and confirm the anonymous and wrong-token responses contain only status and timestamp. Complete these checks before starting the candidate or, for a token-only rollout, before recording the new rollback target.
3. Run one deploy or rollback at a time. Record the successful pre-deploy migration result, Render deploy ID, and UTC time when Render marks the target live. Confirm `/up` and the exact revision from `GET /api/v1/health`. Match the new instance ID to that deploy and SHA using the `Started Supervisor(async)` line and its `application_revision` in [Render's logs](https://render.com/docs/logging#logs-for-an-individual-deploy-or-job). Keep `/up` as the platform probe and `/api/v1/readiness` as the release gate.
4. Wait on a readiness 503 only when protected detail shows database, queue, worker, configuration, and provider policy controls ready, with no migration warning. The commerce clock must show active dispatcher and scheduler processes, recurring tasks configured, no overdue inventory, and only recent execution progress missing. Use instance-filtered logs to confirm that the outgoing worker completed startup or recurring work for the incoming revision. Compare service-wide 5xx counts with the readiness probe times, request paths and statuses in Rails application logs, and Sentry. [Render request logs and path filters](https://render.com/docs/logging#http-request-logs) depend on workspace plan. Account for expected readiness 503s individually and treat unexplained 5xx or required job errors as release failures.
5. Query only the outgoing instance, from before the target went live through the old instance's exit. Inspect the full interval around SIGTERM because Solid Queue 1.7.0 can release a job at the start of shutdown and still emit both graceful supervisor messages after a timeout.
   - Match `Supervisor terminated gracefully` and `Shutdown Supervisor(async)` by supervisor `process_id`. Match both `Shutdown Worker` lines to the latter by `runtime_instance` and `application_revision`. Require one worker each for `default,emails,low` and `marketing`, both below 35,000 ms. Require the four shutdown `Release claimed jobs` summaries from the two workers' deregistration and shutdown, all with `size: 0`. Check the whole interval for individual `Release claimed job` messages and any job completions after supervisor shutdown.
   - Keep the release gate closed on missing evidence, released claims, worker timeout, forced stop, or late completions. Use [Render's instance listing](https://api-docs.render.com/reference/list-instances) to corroborate exit. Investigate released and pruned executions using the logs, the corresponding Solid Queue job records, and Admin → Operations. Claimed, ready, or failed rows can disappear when a job is picked up or retried. Reconcile interrupted commerce work before proceeding.
   - After drain, record job IDs and successful completion times on the target instance for `ExpireInventoryHoldsJob`, `ExpireSeatHoldsJob`, `RuntimeRecoveryJob`, and `SweepPendingStripeFeesJob`. Require readiness 200 through the next scheduled five-minute fee cycle and a successful target-instance fee run on that cycle. Readiness can credit task history from an older instance of the same SHA, so verify each completion in the instance logs.
6. Stop for migration or boot failure, wrong revision or switch state, required task errors, stalled work, or new buyer-facing errors. In the overlap case, stop if required work remains unprocessed for five minutes, readiness stays red after all four jobs succeed, or 15 minutes pass after the live timestamp without proving drain and verifying the fee cycle. Check Admin → Operations for new reconciliation exceptions and check for unresolved payment activity after the handoff. If the rollout fails, use the recorded rollback and repeat the checks for its new instance. If rollback fails, continue incident triage before starting another deploy.

### Sponsor packages release (PR #316, option B)

The Sponsors frontend calls new organizer routes on the API. The lead owns this release. The single PR can ship with option B when the lead can hold Netlify publishing through API readiness.

1. Before merging, record the currently published frontend revision and lock production auto publishing in Netlify. Confirm the lock and the live `/release.json` revision. Keep `HAFAPASS_SPONSOR_PACKAGE_LINKING_ENABLED` off.
2. After merging, fast-forward `hafapass-staging` to the merge SHA with `git push origin <commit>:hafapass-staging` and deploy that revision on Render. Pre-deploy creates the sponsor tables in `20261204050000`, adds the nullable allocation link and unvalidated foreign key in `20261204050050`, creates the partial index concurrently in `20261204050100`, then validates the foreign key in `20261204050200`. Confirm `/api/v1/health` reports that full revision and `/api/v1/readiness` returns 200 with the current release's executor and scheduler healthy. Keep the prior frontend live if any check fails.
3. Match the ready Netlify production deploy to the merged commit and publish that deploy. Check the live `/release.json` and an authorized organizer's Sponsors page against the ready API, then unlock auto publishing. Coordinate the window so a newer unverified build cannot publish at unlock.

`20261204050000` takes its foreign key locks without waiting. `20261204050050` takes the allocation table lock without waiting. If traffic holds a conflicting lock, retry the pre-deploy after that traffic clears. Application rollback keeps the schema. For a separately authorized schema reversal before linking, take a Neon branch snapshot, drain API and scheduled work, and confirm there are no sponsor records to preserve. Run the reviewed down steps in reverse order as a one-off job.

**Staging evidence pending.** Use synthetic fixtures and record the frontend, API and scheduled executor revisions, viewport, and persisted counters before and after each action. Rehearse the p1.16 portion of Phase 1 journey 5 at 390 px and 1280 px with an organizer who has `manage_inventory`. Check standalone and series packages, eligible linking, open/extend/close/reopen, and refusal of generic linked hold and guest edits. The series fixture has two published selling nights, two held tickets per night, one named reservation on A and two on B. At cutoff expect one released on A and zero on B. Reduce B's assignment by one, confirm one public resale, then retry the target reduction and confirm B's released counter stays at one. Redeem A's named ticket after cutoff and confirm one issued and one released on A. Public claims and the scanner's sponsor marker complete journey 5 in later slices.

On a separate staging fixture, verify that an open package keeps its last linked line, early release returns only unassigned stock, and reopening makes only unreleased stock available. After cutoff, cancel a full unredeemed assignment and verify that exactly its quantity becomes available to sell. Retry the cancellation and confirm the released counter stays the same.

**Linked-state rollback rehearsal pending.** Prepare a second copy of the series fixture on the candidate build before cutoff, plus an eligible unlinked hold and draft package to test the disabled switch. Record the package, line, allocation and guest entry IDs. With the series rows already linked, switch off new linking in staging and roll the API and scheduled executor back to the proposed linked-aware revision with the expanded schema in place. Confirm the active revisions and that linking the eligible hold is refused. Let the rollback executor perform the due sweep and record its execution time and the new stock report. Check exact issued, released and reserved counts, refusal of generic linked writes, late named redemption, post-cutoff reduction, and immediate public resale as above. Keep production linking off until the lead has evidence from both staged journeys and every serving and rollback build supports existing links. After the first linked write, roll back application builds with the expanded schema in place.

### Commission accounting rollback floor (p1.14, #302)

The p1.14 migrations `20261204041000` through `20261204041400` install the rate snapshot on `referral_attributions`, the dispute reversal and reversal credit kinds on `promoter_commission_entries`, the `promoter_commission_sale_effects` identity journal, the `promoter_commission_adjustments` journal, and the v2 database guard (`promoter_commission_entries_v2_guard`). The guard refuses an unauthorized kind-3 or kind-4 write for every writer, old or new.

**Accounting rollback floor.** The floor starts at deploy. `OrderCreator#record_referral!` writes `commission_bps_snapshot` unconditionally on every new attribution the moment the p1.14 code is live, and `OrderLifecycle#record_promoter_commission!` earns at the snapshot immediately afterwards. There is no feature flag between deploy and first snapshot; deploy the migrations and the compatible code to every refund, dispute and held-release writer **before** the p1.14 service code reaches production. Pause the old financial writers during cutover if processes roll separately. From deploy onward (which is the first moment any snapshot can land), every rollback target must retain the p1.14 shared calculator (`Commerce::CommissionReversal`), the sale-effect identity keys, the v2 guard (`promoter_commission_entries_v2_guard`) and the matching reports (`PartnerLinks::CommissionSummary`, `PartnerLinks::ReportService`). A rollback for another track must not restore the legacy per-writer calculator or the v1 trigger; a safely rolled-back application retains the expanded schema, and only a separately authorized schema reversal (with the Neon branch snapshot, drained API/scheduled workers, and confirmed zero snapshot/effect/credit rows) may run the reviewed down migrations in reverse order as one-off jobs.

**Cutover drain — no overlapping outgoing writers.** The outgoing code's `RefundCreator`, `OrderLifecycle#record_promoter_commission!` and `SaleEffectHold.release!` apply the current promoter rate rather than the sale-time snapshot, so running them concurrently with the new v2 writers would book inconsistent commission. `Commerce::OrderCreator` is included in the quiet window as well: an unsnapshotted referral landing post-migration would earn at whatever rate the outgoing (unaware) build read, and `20261204041000` takes an `ACCESS EXCLUSIVE` on `referral_attributions` while live checkout still holds the `orders → referral_attributions` lock-order from `OrderCreator#record_referral!` — pausing checkout for the migration window avoids both. Render's single-service runtime `HAFAPASS_RUNTIME=embedded` runs one web/worker process; a `HAFAPASS_RUNTIME=solid_queue` or `sidekiq` profile adds a separate worker. To cut over without overlap:

1. Pick an off-peak window (lowest checkout and refund traffic). Before the release migration runs, pause both the checkout path (set the public checkout toggle or `launch_capabilities` block) AND the high-traffic refund paths (matching toggle or operator-triggered `refund_reconciliation.action_attempted` quiet period). Confirm no `commerce.order_created`, `refund.created`, `dispute.*` or `never_fulfilled_capture.sale_effects_released` audits are landing in the last 60 seconds via Admin → Operations.
2. Submit the pre-deploy migration (`bin/release-migrate`). This blocks until migration `20261204041000` lands; schema remains readable throughout.
3. For `embedded`: once the new web instance is marked live and `/api/v1/readiness` reports `status: ready`, Render's `maxShutdownDelaySeconds` (120 s) lets the outgoing instance finish its in-flight refund/dispute jobs before SIGKILL; wait until its Solid Queue dashboard shows an empty `commerce` queue before cutting. For `solid_queue`/`sidekiq`: stop *dispatching* new jobs to the outgoing worker, wait for `Admin → Operations → Queues` to show zero pending/in-flight on the outgoing worker, THEN scale that worker service to zero (never wait for drain after scaling to zero — a scaled-down worker can't finish its jobs). Then deploy and start the new worker service with the v2 code.
4. Release the checkout and refund pauses only after confirming EVERY running process reports the new deploy's `RENDER_GIT_COMMIT`. **`/api/v1/readiness` does NOT carry an application revision** (`Operations::EmbeddedReadiness` counts only the current revision's rows and returns `status/timestamp`, so a readiness 200 alone is not proof of revision). Verify in two steps instead:
   - **Web instances:** `GET /api/v1/health` returns `revision: <sha>`. Check every live web instance's health response reports the expected `RENDER_GIT_COMMIT` (downcased). Render's deploy log also prints each Puma process's `application_revision=<sha>` line on startup.
   - **Worker processes (`embedded` / `solid_queue`):** query `SolidQueue::Process` rows: each row's `metadata["application_revision"]` is written by `Operations::SolidQueueProcessMetadata` on supervisor/worker startup. Every `embedded` and `solid_queue` process row must match the new SHA before releasing the pauses.
   - **Worker processes (`sidekiq`):** for `HAFAPASS_RUNTIME=sidekiq`, verify via Render's deploy log that the new Sidekiq worker instance AND the commerce clock instance are both running at the target `RENDER_GIT_COMMIT`, and that the outgoing instances have exited, before releasing the pauses. `SolidQueue::Process` rows are absent in Sidekiq mode; Render instance status is the only source of truth.

The overlapping period between (2) and (3) is bounded by `maxShutdownDelaySeconds` plus migration time; no refund, dispute or new referral can run on both revisions at once because (a) the outgoing writers are paused at (1), (b) Solid Queue's `job_concurrency_control` guarantees at most one worker owns a job, and (c) checkout is paused so no new `referral_attributions` land. Verify the window by cross-checking `/api/v1/health → revision` on every web instance AND `SolidQueue::Process` `metadata["application_revision"]` on every worker — never rely on `/api/v1/readiness` returning 200 as proof of revision. Then release the pauses.

### Sponsor deadline reminders release (p1.18, #307)

`SendSponsorDeadlineRemindersJob` runs hourly from `config/recurring.yml`. It does nothing unless `HAFAPASS_SPONSOR_DEADLINE_REMINDERS_ENABLED` is exactly `true`. Keep it unset in production until Leon approves the switch. It is independent of `HAFAPASS_SPONSOR_PACKAGE_LINKING_ENABLED` and of the `sponsor_public_claims` policy switch, and the email never contains a claim link.

1. Pre-deploy runs four migrations. `20261204050600` adds `sponsor_packages.reminder_24h_sent_at`, a nullable `message_deliveries.sponsor_package_id` with an unvalidated foreign key, and the widened subject check `message_deliveries_subject_present_sponsor_package`, also unvalidated. `20261204050700` builds the due-package index and the delivery index concurrently and repairs an invalid index on retry. `20261204050800` validates the foreign key and the new check. `20261204050900` drops the old `message_deliveries_subject_present_email_base` check. The first and last take a short `message_deliveries` table lock within the release lock timeout; retry the pre-deploy after traffic clears if it times out.
2. Deploy web and every worker, then confirm `/api/v1/readiness` reports the release. With the switch off, the hourly log line is `[SponsorDeadlineReminders] skipped=true reason=disabled`.
3. To enable on staging, set the switch on the scheduled worker and the delivery worker. A package is due when it is open, unreminded, its deadline is within 24 hours, it was created at least 24 hours before that deadline, and its sponsor has a contact email. One run stamps the package, journals one `sponsor_deadline_reminder` delivery and a `sponsor_package.deadline_reminder_queued` audit in one transaction, then enqueues the send. Each reminder carries a selling `event_id`: the standalone event, or the series package's earliest linked selling event by start time and then ID.
4. Extending the deadline clears the stamp. The new deadline gets its own reminder under a new key. A queued reminder for the old deadline is cancelled at dispatch, as is any reminder whose package closed, passed its deadline or changed contact. Turning the switch off cancels reminders that have not been sent yet; it does not pause them.

Rollback: every reminder row has an `event_id`, so the prior build's model and old subject check accept it. The prior build cannot render the template; a reminder still queued there fails without sending. Turn the switch off before rolling back. `20261204050900` down restores and validates the old check only when every delivery has a legacy subject, under an exclusive table lock. Drain delivery writers first. Reminder content follows the 30-day delivery content purge.

**Staging evidence pending.** Record the API and worker revisions. Use a standalone package and a two-night series package with the later night linked first, both due within 24 hours and with synthetic sponsor contacts. Run the job twice and confirm one delivery per package, the series `event_id` on the earlier night, and the stamp. Extend one deadline and confirm the old queued reminder is cancelled and a second run journals the new deadline once.

### Named sponsor comps release (`p1.17`, `#305`)

Organizers issue named, allocation-backed comps from a linked sponsor hold on the Sponsors page. Each recipient gets their own $0 order, tickets, sign-later waiver links and confirmation email. The sponsor `face_value_cents` snapshot on `order_items` and `tickets` stays out of settlement, payout, CPA and finance totals. New issuance requires `HAFAPASS_SPONSOR_PACKAGE_LINKING_ENABLED=true` and an open package before its deadline. `sponsor_public_claims` stays off; this slice does not use it. A completed request key still replays after the switch goes off. Reports count sponsor comps in the "Comp / guest list" channel (`guest_list`) with guest-list comps, never as online sales. Comp attempt keys are an HMAC derived from `SECRET_KEY_BASE`; rotating it turns an in-flight retry into a new request, so rotate only when no comp issue is being retried.

1. Deploy the API first. Pre-deploy runs `20261204050300`, which adds the nullable columns and unvalidated checks after taking `order_items` and `tickets` with `NOWAIT`, then `20261204050400`, which validates both checks. If live checkout holds a conflicting lock, the first migration fails fast; retry pre-deploy after that traffic clears. Confirm `/api/v1/health` reports the merged revision and `/api/v1/readiness` returns 200.
2. Publish the frontend after the API. A frontend published first is still safe: the issue form appears only when the package report includes `comp_issuance_enabled: true`, and the old API never sends it.
3. Rehearse on staging with a synthetic package: issue two recipients from one hold (one sharing a mailbox), replay the same request, and confirm one order per recipient, the issued counter, one `sponsor_package.comps_issued` audit, one confirmation per order and per-recipient waiver links. Exercise a 21+ event and check the order page, ticket PDF and email show `21+ · photo ID required`.

Rollback keeps the schema. Once a comp order exists, roll the API back only to a build that keeps the p1.16 linked-hold guards; rows with `face_value_cents` stay readable by older builds because the column is nullable and unused by them. For a separately authorized schema reversal before any comp exists, drain API and workers, take a Neon branch snapshot and run `20261204050400` then `20261204050300` down as a one-off job.

### Same-slot comp correction release (`p1.17c`, `#306`)

Authorized staff can replace an unadmitted sponsor comp in the same allocation slot without reopening inventory or touching sold/capacity counters. The original tree is cancelled with `comp_corrected`, its credentials and links are revoked, and a fresh order is created for the replacement recipient through the same `CompContext` path as issuance. Only `corrected_quantity` is bumped. The correction is allowed after cutoff.

1. Deploy the API first. Pre-deploy runs `20261204050500` (adds `corrected_quantity` to `inventory_allocations` and creates the `sponsor_comp_corrections` journal table with NOWAIT locks on `sponsor_packages, inventory_allocations, tickets, users`), `20261204050520` (concurrent partial index on allocation-backed cancelled tickets), and `20261204050540` (validates the new check constraint and foreign keys). If a conflicting lock is held, the first migration fails fast; retry after that traffic clears.
2. Publish the frontend after the API. The correction form appears only when a comp ticket is selected on the Sponsors page.
3. Rehearse on staging: issue a four-unit hold, correct one recipient, replay the same key, then try a conflicting payload. Verify `issued: 4`, `released: 0`, `net issued: 4`, `remaining: 0`, one correction row, and no new return in reports.

Rollback keeps the schema. Correction rows reference tickets, so roll back only to a build that keeps the p1.17 linked-hold guards and the correction model. For a separately authorized schema reversal before any correction exists, drain API and workers, then run all three migrations down.

### Private participant CSV preview release (`a1.01`, `#320` / `#323`)

The Participant import workspace calls new organizer API routes under `/api/v1/organizer/events/:event_id/roster_import_previews`. Ship API-first (option A split PRs, or option B with Netlify auto-publishing locked through API readiness):

1. Keep both `ROSTER_IMPORT_INTAKE_ENABLED` and `ROSTER_IMPORT_PURGE_ENABLED` **off** in production/staging (each requires a separate explicit approval before activation). `ROSTER_ALIAS_HMAC_SECRET` is not required at boot while intake is off.
2. Before merging a combined PR, record the live `/release.json` revision and lock Netlify auto-publishing. Deploy the merged commit to Render first; pre-deploy runs `20261204120000` (`CreateRosterImportPreviews`), which acquires parent FK locks in `docs/LOCKING.md` Rank 0 → 1 → 2 order (`users, organizations, events`) using `NOWAIT` so conflicting live checkout/admission traffic finishes cleanly before retrying pre-deploy. Confirm `/api/v1/health` reports the merged revision and `/api/v1/readiness` returns 200.
3. Publish the matching Netlify deploy, verify `/release.json` and the organizer workspace against the ready API (confirming intake remains visibly disabled while `ROSTER_IMPORT_INTAKE_ENABLED` is off), then unlock Netlify auto-publishing.

**Pre-intake rollback vs. rollback floor after first intake:**
- Before any live roster intake, application rollback keeps the expanded schema; if the lead separately authorizes a schema reversal with zero roster records present, drain API and scheduled worker traffic first and run `20261204120000` `down` (which also takes `users, organizations, events` in Rank 0 → 1 → 2 `ACCESS EXCLUSIVE MODE NOWAIT`).
- **Rollback floor after first intake:** keep migration `20261204120000` applied. Use a rehearsed API and worker build that preserves staged data, restrictive draft deletion, exact case-bound erasure, and compatible cleanup and restore code. Start with intake and roster purge off. Verify the web instance can still reap its local spool and use the original encryption and roster HMAC keys. The reviewed predecessor `e24b2a37` is below this floor because it permitted erasure by email inference and can miss web spools in the separate worker profile.

### Restore private roster staging before resuming jobs

1. Before live intake, rehearse the procedure on synthetic data and approve the actual backup/PITR and snapshot retention, access and final aging dates. Document where the protected erasure evidence will live independently of the database being restored. Keep that evidence through the last usable backup that could contain the erased rows.
2. Stop writes and drain the authoritative API, schedulers and workers before taking the final evidence cut. Record the source lineage, backup point and time through which it accepted writes. On the authoritative database, export the complete opaque ledger with `RosterImports::RestoreReconciliation.export_evidence`. Preserve that output with previous verified exports covering the backup age. Deduplicate identical operation IDs and stop on a missing chunk, conflicting copy, or gap in source coverage. Record operation counts and a checksum in the protected restore record. If the source is lost, require an independently preserved export that covers its final committed erasures. Keep private access and jobs closed when coverage cannot be verified.
3. Restore into a disconnected, same-lineage database. Verify the host, database name, restore point, deployed revision and key continuity. Keep all API traffic, queue dispatchers, schedulers, issuance, mail and provider access stopped. Start with `ROSTER_IMPORT_INTAKE_ENABLED=false` and `ROSTER_IMPORT_PURGE_ENABLED=false`. Reconcile authoritative legal holds placed or released since the backup. For every deletion `PrivacyRequest` referenced by the erasure evidence manifest, compare the restored row against its authoritative verified state rather than merely checking that the row exists (a backup can contain an earlier unverified submission whose `verified_at` is blank). Before importing or updating any `PrivacyRequest` row, recover and verify all foreign-key parent dependencies it references — including the original `orders` row (`privacy_requests.order_id`) and any `users` rows (`user_id`, `verified_by_id`, `executed_by_id`); stop if any parent dependency cannot be verified, and never substitute a different order ID or clear the original hold selector. Restore any missing verified state (including `verified_at`) and complete, un-scrubbed hold selectors (`user_id`, `order_id`, `verified_emails`, `requester_email`); if the authoritative `PrivacyRequest` was subsequently scrubbed by `PrivacyRequestProcessor` (`verified_emails` cleared and `requester_email` replaced with a `@privacy.invalid` placeholder), stop unless independently preserved, verified pre-scrub selector evidence is available under the protected restore procedure (never add raw email addresses to the opaque audit payload). Before accepting any writes from normal jobs, advance the restored sequences for every restored parent and child table — organizations, events, orders, users, roster previews, roster rows, and privacy requests — to at least their authoritative high-water marks so restored data cannot reuse an ID in the evidence. Record the verified sequence positions.
4. Verify the protected JSON manifest against the separately recorded checksum and count. On the verified restored database only, load that same manifest with `JSON.parse(File.read(ENV.fetch("ROSTER_RESTORE_EVIDENCE_FILE")))`. Pass it to `RosterImports::RestoreReconciliation.replay!(evidence, expected_database: database_name)` (passing `verified_hold_selectors:` from the protected restore record only for any verified deletion case whose stored `verified_emails`/`requester_email` were already scrubbed). The operation removes exact restored rows, invalidates affected previews and validates both outcomes. It is safe to rerun against the same isolated database. Missing, unverified, or selector-scrubbed privacy requests (without independently verified hold selectors) referenced by active restored rows/previews, scope mismatches, unresolved holds and incomplete evidence stop the procedure — keep these replay guards in place. Keep the original manifest and the replay results in the protected record.
5. With intake and all normal jobs still stopped, obtain the separate purge approval and set `ROSTER_IMPORT_PURGE_ENABLED=true` on the isolated runner only. Run `RosterImports::RestoreReconciliation.drain_and_verify!(evidence, expected_database: database_name)` with the same manifest. It follows every cursor synchronously, runs a fresh dry scan to confirm zero eligible previews and revalidates the erasure outcomes. Record the batch count and retained hold deferrals. Resolve or explicitly account for all deferrals and repeat validation at cutover if more previews have expired.
6. The operator records the verified source coverage, restore target, evidence checksum, sequence positions, drain results, remaining held data and private-read checks. Obtain release authorization before restarting normal jobs or reopening private access. Keep intake and destructive roster purge off in the resumed runtime until their separate activation approvals. Delete temporary restore copies and temporary evidence transfers on schedule.

## Rolling back a release

Roll back when an error spike, failed readiness or broken buyer or door flow lines up with a release. Write down the bad and last-good revisions first: `GET /api/v1/health` (`revision`) and `/release.json`.

1. **Frontend (Netlify).** Deploys → open the last good published deploy → **Publish deploy**. Netlify then locks auto publishing. Confirm `/release.json` shows the old revision. After the fix merges on `main`, fast-forward `release` to the fix (`git push origin <fix-sha>:refs/heads/release`), publish the new deploy, and **unlock auto publishing**, or later `release` pushes silently won't go live.
2. **API (Render).** `hafapass-api` → Events → the last good deploy → **Rollback**, or start a deploy of a specific commit (Render API `POST /v1/services/<service id>/deploys` with `{"commitId": "<sha>"}`). Confirm the health `revision` and readiness 200. Also complete [the embedded worker handoff check](#render-embedded-worker-handoff) when using that profile.
3. **Migrations are never reversed by a rollback.** Expand-then-contract keeps the old code compatible with the new schema. If a migration itself is the problem, take a Neon branch snapshot first, then run only its reviewed down step as a one-off job.
4. **Keep the branches honest.** After a rollback, `hafapass-staging` (and `release`, if the frontend rolled back) still points at the bad commit, and a casual "deploy latest commit" would ship it again. Fix forward on `main`, then fast-forward `hafapass-staging` and/or `release` to the fix and deploy.
5. **Reconcile the window.** Check Admin → Operations for failed or exhausted deliveries and reconciliation exceptions created while the bad release was live, and check Sentry for the release.

The daily `Scheduled checks` workflow (`.github/workflows/scheduled-checks.yml`) fails when the live API or frontend no longer matches `main`, or readiness isn't 200. A failure after a rollback is expected until the fix is deployed.

## Audit log TRUNCATE guard

Migration `20261102000000` adds the statement-level `audit_logs_no_truncate` trigger, which rejects `TRUNCATE audit_logs` unless the transaction has set `SET LOCAL hafapass.audit_truncate = 'on'` (details in [Audit integrity](AUDIT_INTEGRITY.md)). Consequences:

- Locally, `bin/rails db:truncate_all`, `db:seed:replant` and any tool that truncates every table fail on `audit_logs`. Use `db:reset` or `db:schema:load` (which drop and recreate tables) for a fresh local database instead.
- Rolling back past `20261102000000` drops the trigger and its function. Rolling back a later migration keeps the trigger in place.
- The synthetic-data purge (`hafapass:purge_synthetic_data`) is the only application path that opts in, inside its own transaction.

## Frontend asset caching

Netlify serves `/assets/*` with `Cache-Control: public, max-age=31536000, immutable`, because Vite fingerprints every file there. The rule matches by path, so a request for a missing hash (for example, an old tab asking for a chunk from a previous deploy) may also get the immutable header on its 404 or SPA fallback response, and a browser or CDN can cache that miss. We accept this: a missing hash never becomes valid later, because new builds use new names, and the app's chunk-load recovery reloads the page to pick up the current asset names.

## Deployment verification

Every release must pass `./scripts/gate.sh` and CI before merge. After deployment:

1. Verify `/up`, `/api/v1/health` (its `revision` should be the new commit) and `/api/v1/readiness`. Configure Render's platform health path as `/up`; it never probes dependencies. Production HTTPS/HSTS and exact API Host authorization apply to application paths. Only `/up` bypasses SSL redirect and Host enforcement for the platform probe. For Render's embedded profile, complete the [worker handoff check](#render-embedded-worker-handoff) before advancing.
2. Verify the reported release in Sentry.
3. Trigger a controlled non-sensitive test exception in the monitoring environment, then remove/disable the trigger.
4. Verify actual selected-runtime progress and perform one safe queued test job.
5. Verify the public marketplace and private-preview recovery behavior from a browser.

## Client IP and rate limits

Rack::Attack keys its IP throttles on Rack's `req.ip`. Render's proxy reaches the app from a private address, so Rack skips it and uses the last untrusted `X-Forwarded-For` entry. If a CDN edge sits in that chain, `req.ip` would be the edge rather than the visitor, and one busy edge would share a single throttle bucket. Each process logs one `rack_attack_client_ip_source` line after boot with the source (`x_forwarded_for` or `remote_addr`), the number of forwarded hops, and whether `CF-Connecting-IP` and `True-Client-IP` match `req.ip`. It never logs an address. The token-protected readiness detail shows the same fields for your own request. If either header reports `differs`, the throttles are keyed on an edge address: fix the trusted-proxy setup before relying on per-IP limits.

Provider webhook deliveries (`POST /webhooks/stripe`, `POST /webhooks/resend`) don't use the 300-per-5-minute visitor budget; they have 600 per minute per address. Other methods on those paths count as ordinary visitor traffic. Ticket pages (`GET /api/v1/tickets/:credential`) are limited to 60 per minute per ticket under a 600-per-minute address ceiling, so a door crowd on one venue Wi-Fi can open passes.

## Database settings, backups and restore drill

Set these on the Neon application role once (Neon SQL editor, connected to the production database as the owner). Don't put them in `database.yml`: the pooler runs in transaction mode.

```sql
ALTER ROLE <application_role> SET statement_timeout = '30s';
ALTER ROLE <application_role> SET idle_in_transaction_session_timeout = '60s';
```

New connections pick them up; confirm with the readiness detail (`checks.database.statement_timeout`). Release migrations use their own connection settings from strong_migrations, so they aren't cut off at 30 s.

Backups: confirm the Neon project is on a paid plan with point-in-time restore of at least 7 days. Run the restore drill before the first event and then quarterly:

1. In Neon, create a branch from production at a timestamp a few minutes in the past.
2. Connect to the branch (never to production) and check row counts and the newest `orders`, `payments` and `audit_logs` rows against what you expect for that time.
3. Note how long the restore took and anything that surprised you.
4. Delete the branch.
5. Record the result here.

| Date | Restore point | Duration | Checked | Result | By |
|---|---|---|---|---|---|
| _not yet run_ | | | | | |

## TIN encryption key custody

`ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY`, `ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY` and `ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT` encrypt organizer W-9/TIN data. Production refuses to boot without them, and losing them makes the stored TINs unreadable, including in any restored backup.

- Primary copy: Render environment for `hafapass-api`.
- Escrow copy: _password manager item: (location to be recorded)_.
- Second custodian: _(name to be recorded)_.

Never write the values in a repository, ticket, chat, screenshot or this document. Don't rotate them by editing the Render values; rotation needs a planned re-encryption release.

## Production names that still say "staging"

Production went live on infrastructure first created for staging, and the names were kept to avoid a risky migration:

- Render deploys the branch `hafapass-staging` (fast-forwarded from `main`).
- The Neon database is named `hafapass_staging`.
- The Render environment group is `hafapass-staging-runtime`.
- The S3 bucket is `hafapass-staging-assets-20261010-01a11d81`.

All of these are production. `RAILS_ENV` is `production`. Don't rename them as cleanup; a rename needs its own planned change.

## Known Phase 1 boundaries

- SQL readiness proves bounded runtime progress; it does not prove the full correctness of payments or ticket delivery.
- Job-level capture and retries do not make non-idempotent commerce operations safe by themselves.
- Monitoring alert policies must be created in the selected external Sentry account and deployment monitor.
- Backup restore drills, transaction reconciliation, payment state machines, immutable ledger behavior, and offline event-day admissions are delivered and validated in later phases.

## Event-day operations

Signed offline admissions, device reconciliation, emergency door lists, door inventory, cash sales, and the guarded BOH/Clover card-present path are operated through [Event-Day Operations](EVENT_DAY_OPERATIONS.md). Treat an unknown terminal result like an unknown webhook result: preserve provider identifiers and the original idempotency key, do not duplicate the side effect, and reconcile before issuing inventory.

## Offline cash pack stop and handoff

After p1.07, every offline cash pack needs an explicit stop-and-handoff before an age rule can tighten on any event whose ticket types are inside a signed pack. The handoff is initiated by the seller's authenticated device with its purpose-bound pack token:

1. **Disable local sales** on the device and freeze the pending journal.
2. **POST the sealed journal digest** (SHA-256 over the canonical queued-record list, or the explicit empty-journal digest) and the bounded UUID/digest list through the handoff endpoint. The server writes `offline_cash_packs.handoff_confirmed_at` and keeps the digest for later replay matching.
3. **Resubmitting the same digest** returns the original acknowledgement without releasing stock again, so a lost response is safe to retry.

A manager void alone does **not** satisfy the handshake. After a void the cashier must still confirm the stop through the same endpoint; the released reservations do not come back. A pack whose `expires_at` has passed also clears the fence. The organizer screen refuses a tightening edit with `offline_cash_pack_blocking` and lists the pack IDs still unconfirmed and unexpired.

Uploads received after cutoff are classified per line:

- **Eligible** — the trusted bounds (server issue/open time as the lower bound, the receipt or sealed handoff instant as the upper bound) sit wholly inside a proven all-ages segment of the pair's rule timeline. That covers a sale before a known tightening, a sale after a relaxation (`0→18→0`), and an event with no cutoff history that is all-ages today. An event that is restricted today and has no history is never eligible: it reads as ambiguous until the backfill or evidence exists.
- **Post-cutoff** — a server lower bound at or after the tightening instant proves the sale was taken under the new rule; the journal routes to manager reconciliation with no automatic admission.
- **Ambiguous** — neither bound proves a side (including any sale under a `preexisting_unknown` baseline without historical evidence); route to manager reconciliation.

Reconciliation staff admit with ordinary current ID rules. A mixed-cart journal with any post-cutoff or ambiguous line sends the whole tender to reconciliation.

### Age rule cutoff baseline backfill

p1.07 ships with `AgeRuleCutoffsBackfillJob`, a bounded resumable job that
stamps the `preexisting_unknown` baseline on every restricted event + selling
pass pair that existed before the cutover. Until the job finishes a
restricted event, the Classifier's read-time fallback routes v1 uploads to
`:ambiguous` so no sale auto-admits without proof.

Run it at cutover (per organization), passing any known historical evidence
if you have audit entries for prior tightenings:

```ruby
AgeRuleCutoffsBackfillJob.perform_later(
  organization_id: organization.id,
  batch_size: 25,
  historical_evidence: { "<admission_event_id>:<selling_ticket_type_id>" => {
    "effective_at" => "2026-08-17T04:00:00Z",
    "previous_min_age" => 0
  } }
)
```

The job re-enqueues itself in bounded batches until no more events remain
above the cursor. A partial final batch stops cleanly without a trailing
empty enqueue. Evidence rows without a valid `previous_min_age` are
skipped (the pair falls back to `preexisting_unknown`).

## Pilot readiness

Communications, support, provider outage, incident, weather, refund, rollback, backup/restore, alert, accessibility, and device/browser pilot procedures are in [Pilot Readiness and Incident Runbook](PILOT_READINESS_RUNBOOK.md). The operative policies and later professional-review items are tracked in [Policy and Professional Review Register](POLICY_REVIEW_REGISTER.md). Other pending external payment and provider evidence remains a release gate, not an engineering test failure to waive.

Durable email attempts bind their payload and idempotency key to a nonsecret fingerprint of the effective Resend credential, endpoint, and provider configuration revision. Reconcile uncertain sends before changing those settings. Changed contexts and legacy attempted rows with no saved context fail closed; approving a new provider configuration does not authorize replaying old uncertain sends.

## Checkout network caps and client IP

Public checkout limits how many tickets one network can hold or take free per event. Guam carrier NAT and venue Wi-Fi put many real buyers behind one address, so both caps start loose or off and every denial is logged for tuning.

- **Client address.** `ClientIp` reads `CF-Connecting-IP`, then `True-Client-IP`, then Rails `remote_ip`, ignoring malformed values. Rack::Attack IP throttles and the checkout caps both use it. IPv6 clients are grouped by their /64 prefix. Orders store only an HMAC of the network (`orders.checkout_ip_digest`), never the address.
- **`HAFAPASS_MAX_HELD_TICKETS_PER_IP`** (default `60`): the most tickets one network may hold in live, unexpired checkouts for one event. Expired or released holds do not count. Set `0` to turn it off.
- **`HAFAPASS_MAX_FREE_TICKETS_PER_IP`** (default `0`, off): when set to a positive number, the most free tickets one network may receive for one event in a rolling one-hour window.
- **Tuning.** A denial writes a `checkout_network_cap_denied` warning log line with the cap name, limit, current count, requested quantity, event ID and a digest prefix. Sentry gets a "Checkout network cap denied a buyer" warning at most once per cap and event every 10 minutes per process. Review those before lowering a cap. Invalid or negative values fall back to the default. Changing either variable needs a redeploy or restart.
- One buyer (email, or signed-in account) may have only one live unpaid checkout per event, whatever the network.

Hold expiry (`ExpireInventoryHoldsJob`, every minute) checks Stripe before releasing an order with a payment, with a 5-second limit per check. After 45 seconds of work in one run it leaves the remaining orders for the next run and logs `order_expiry_budget_exhausted`. Holds stop counting against inventory when they expire whether or not the job has reached them yet.

A released order's PaymentIntent cancel that failed (a Stripe 429 or timeout) or never ran is retried by `ProviderCancelFollowUpJob`, which `ExpireInventoryHoldsJob` runs first in every run, in its own 10-second slice, so an expiry backlog never delays it. It isn't scheduled separately, so there is still one every-minute job on the default queue. It runs at most `PROVIDER_CANCEL_FOLLOW_UP_CONCURRENCY` payments at once (default and maximum 4, about 15 Stripe requests a second); lower it for test-mode load runs, where Stripe allows about 25 requests a second in total. A run that stops at its budget logs `provider_cancel_follow_up_budget_exhausted`; the rest run next minute.

## Launch alert rules and morning brief

Configure these rules on the production Sentry projects. Verify routing using
a controlled staging failure before the launch. Assign the HåfaPass on-call
operator to each rule.

| Rule | Condition | Action |
| --- | --- | --- |
| Stripe webhook processing failure | API issue event with `integration=stripe_webhook` and `operation=webhook_processing` | Notify on the first error, then at most once per issue every 15 minutes. Check the live Stripe event destination's failed delivery attempts and Admin → Operations. Compare Stripe's event with the local receipt before replay. |
| Checkout and admissions errors | API and frontend production error issue first seen or regressed, or five events on an issue in five minutes | Notify on-call. Check the revision, readiness, impact on checkout/scan and pending payment or offline queues. |
| Readiness and job backlog | Two failed readiness probes, or oldest due production commerce job exceeds 5 minutes | Page on-call through the uptime and job monitoring channels. Verify the worker/scheduler and queue recovery before replay. |

A signature rejection happens before webhook processing and returns HTTP 400.
Use the Stripe event destination's failed deliveries view and the API access
logs to investigate those, as well as requests that never reached Rails.
[Stripe delivery troubleshooting](https://docs.stripe.com/webhooks#fix-http-status-codes)
and [Sentry issue alert rules](https://docs.sentry.io/api/monitors/create-an-alert-for-an-organization/).

The morning brief reads the daily sales and health summary from
`GET /api/v1/ops/summary` with a dedicated token, using
`scripts/fetch_ops_summary.py`; see [Monitoring setup](MONITORING_SETUP.md#6-the-daily-summary-for-the-morning-brief).
A trusted operator with access to the deployed
application shell can still run `bin/rails hafapass:daily_summary` from
`hafapass_api` using its normal runtime environment. Read the final JSON line.
It contains the release SHA, readiness verdict, previous full Guam day's
live Stripe order count and gross USD cents at capture, and current failed
Stripe webhook receipt count across modes. Gross captures include buyer fees
and exclude test, simulation, proof-event and cash activity. Refunds and
payouts are tracked in the ledger. The command returns aggregates and exposes
no public endpoint, buyer information or provider references.
