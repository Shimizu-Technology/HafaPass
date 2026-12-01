# HåfaPass Load Tests (k6)

This directory contains k6 load-rehearsal scripts for HåfaPass:

- `fd_championship_rush.js`: FD Alumni Championship rush rehearsal (cached public events browse + optional distribution link + free checkout saturation and/or paid hold creation + payment resume).
- `copa_scanners.js`: Door-scanner traffic for the Copa rush rehearsal (3–5 signed-in staff devices registering, fetching signed manifests, scanning buyer-issued tickets at a realistic 3–5 s door cadence, exercising duplicates, exit/re-entry, and periodic offline batch syncs, while refreshing Clerk dev session JWTs every 40 s).
- `gate_f_onsale.js`: Gate F general-admission on-sale and assigned-seat contention harness (see `docs/GATE_F_VALIDATION_EVIDENCE.md`).

## Safety Rails

**Enforced by `fd_championship_rush.js`, `copa_scanners.js`, and `gate_f_onsale.js`:**

1. **Explicit acknowledgement.** You must pass `ISOLATED_LOAD_TARGET_ACK=I_ACKNOWLEDGE_THIS_CREATES_TEST_ORDERS_IN_AN_ISOLATED_ENVIRONMENT`.
2. **`[LOAD TEST]` fixture guard.** Target event titles must start with `[LOAD TEST]`, be `published`, general admission (for GA checkout), and have no required registration questions or waivers.

**Enforced additionally by `fd_championship_rush.js` and `copa_scanners.js`:**

1. **Production host denylist.** Hard-refuses production hostnames (`*.hafapass.com`, `hafapass-api.onrender.com`, `*.shimizu-technology.com`, `hafapass.netlify.app`, plus `HAFAPASS_PRODUCTION_HOSTS`, after stripping any `userinfo@` prefix and trailing dot).
2. **Non-live, non-production config check.** Queries `/api/v1/config` and hard-refuses any API reporting `payment_mode == "live"` or `environment == "production"` (`copa_scanners.js` requires `environment == "staging"`).
3. **Strict failure & integrity gates.** `fd_championship_rush.js` accepts only genuine inventory-exhaustion `422`s and fails on any other `422`, `429`, or `5xx`. `copa_scanners.js` additionally refuses any `sk_live_` Clerk key and fails on any unexpected `4xx`, `5xx`, endpoint failure rate > 0, or double admission.

---

## Running `fd_championship_rush.js`

### Prerequisites

- Install [k6](https://k6.io/docs/get-started/installation/) (`brew install k6`).
- Deploy the candidate revision to an isolated staging API with the tournament topology env vars (`RACK_ATTACK_*`, `HAFAPASS_MAX_HELD_TICKETS_PER_IP=250`, `HAFAPASS_RUNTIME=solid_queue` + worker if rehearsing peak topology).
- Seed `[LOAD TEST]` fixtures on staging:
  - A published free-ticket event (e.g., 100–150 ticket cap to exercise both `201` creates and clean `422` sold-out rejections).
  - Optionally, a published paid-ticket event (in `test` or `simulate` payment mode) for `paid_holds`.
  - Optionally, a public `EventSeries` membership and a `DistributionLink` code.

### Scenario 1: `free_saturation` (Default — 150–200 VUs, Guam CGNAT Shared NAT)

Simulates the full championship-rush funnel:
1. `GET /api/v1/events?organizer=<ORG_SLUG>&series=<SERIES_SLUG>&include_sold_out=true`
2. Optional `GET /api/v1/distribution_links/<DIST_CODE>` (when `DIST_CODE` is set)
3. `GET /api/v1/events/<EVENT_SLUG>`
4. `POST /api/v1/orders` (free pass / ticket; unique buyer email per VU)

```bash
ISOLATED_LOAD_TARGET_ACK=I_ACKNOWLEDGE_THIS_CREATES_TEST_ORDERS_IN_AN_ISOLATED_ENVIRONMENT \
SCENARIO=free_saturation \
BASE_URL=https://hafapass-staging-load.example.invalid \
ORG_SLUG=fd-alumni-staging \
SERIES_SLUG=fd-tourney-2026-load \
DIST_CODE=FDLOAD26 \
EVENT_SLUG=load-test-fd-championship-free \
TICKET_TYPE_ID=123 \
FREE_VUS=150 \
FREE_ITERATIONS=1 \
SHARED_NAT=true \
SUMMARY_OUT=fd-rush-free-summary.json \
k6 run load_tests/fd_championship_rush.js
```

To simulate distributed IPs against a staging environment configured to honor `X-Forwarded-For`:

```bash
SHARED_NAT=false DISTRIBUTED_IP_HEADERS=true k6 run load_tests/fd_championship_rush.js
```

### Scenario 2: `paid_holds` (30–50 VUs, Stripe `test` or `simulate` Mode)

Measures `InventoryHold` + `CheckoutAttempt` / test PaymentIntent creation and `POST /api/v1/orders/:id/payment_resume` latency before June 10:

```bash
ISOLATED_LOAD_TARGET_ACK=I_ACKNOWLEDGE_THIS_CREATES_TEST_ORDERS_IN_AN_ISOLATED_ENVIRONMENT \
SCENARIO=paid_holds \
BASE_URL=https://hafapass-staging-load.example.invalid \
PAID_EVENT_SLUG=load-test-fd-championship-paid \
PAID_TICKET_TYPE_ID=456 \
PAID_VUS=40 \
PAID_ITERATIONS=1 \
SHARED_NAT=true \
SUMMARY_OUT=fd-rush-paid-summary.json \
k6 run load_tests/fd_championship_rush.js
```

### Combined Run (`SCENARIO=both`)

Runs `free_saturation` and `paid_holds` together in one rehearsal (staggered by 5s):

```bash
ISOLATED_LOAD_TARGET_ACK=I_ACKNOWLEDGE_THIS_CREATES_TEST_ORDERS_IN_AN_ISOLATED_ENVIRONMENT \
SCENARIO=both \
BASE_URL=https://hafapass-staging-load.example.invalid \
ORG_SLUG=fd-alumni-staging \
SERIES_SLUG=fd-tourney-2026-load \
EVENT_SLUG=load-test-fd-championship-free \
TICKET_TYPE_ID=123 \
PAID_EVENT_SLUG=load-test-fd-championship-paid \
PAID_TICKET_TYPE_ID=456 \
FREE_VUS=150 \
PAID_VUS=40 \
k6 run load_tests/fd_championship_rush.js
```

### Arrival profile: `PROFILE=burst` (default) or `ramp`

`SCENARIO` chooses what each buyer does; `PROFILE` chooses how buyers arrive.

- `burst` (default, the behaviour above): every VU starts at once and runs one pass.
- `ramp`: new buyers arrive per second (k6 `ramping-arrival-rate`), climbing to `RAMP_PEAK_RATE` (default 100 per second) over `RAMP_UP` (30s), holding for `RAMP_HOLD` (30s) and falling over `RAMP_DOWN` (10s). `RAMP_PREALLOCATED_VUS` (100) and `RAMP_MAX_VUS` (600) bound the VU pool. With `SCENARIO=both` the paid ramp starts 5 s after the free one. **From one IP the defaults (peak 100/s, 70 s, about 5,000 orders) trip the per-IP throttles** (`RACK_ATTACK_ORDERS_PER_IP_1M`, `RACK_ATTACK_REQ_PER_IP_5M`): size the ramp to stay under them (`RAMP_PEAK_RATE=8 RAMP_UP=30s RAMP_HOLD=60s` at the tournament values) or raise the throttles on the isolated copy only. See the runbook.

Extra guards: `HAFAPASS_RUSH_TARGET=<host>` must equal the `BASE_URL` host when set (`scripts/rush_test/run_k6.sh` always sets it), and `HAFAPASS_PRODUCTION_HOSTS=a.example,b.example` adds hosts to refuse. The denylist now also covers `*.shimizu-technology.com` and `hafapass.netlify.app`. Offline self-check: `node scripts/rush_test/check_k6_script.mjs`. The hosted Saturday run is in [docs/SATURDAY_2026-11-28_RUNBOOK.md](../docs/SATURDAY_2026-11-28_RUNBOOK.md).

### Distributed traffic from GitHub runners

Render's proxy overwrites client addresses, so one laptop can only rehearse buyers who share an address. The **Distributed rush rehearsal** workflow (`.github/workflows/distributed-rush.yml`, run manually from the Actions tab) runs this script from four GitHub-hosted runners at once, so the API should see four more addresses. Each runner logs the address an outside service sees; confirm the count in the API logs. Run k6 from a laptop at the same moment for a fifth address, for example a shared-address slice at production limits.

- Before k6 starts, every runner checks the inputs and requires `GET <base_url>/api/v1/config` to answer HTTP 200 directly, with no redirect, and to report `environment: staging` and `payment_mode` `simulate` or `test`. k6 runs with redirects off (`K6_MAX_REDIRECTS=0`) and repeats that strict check itself when it starts (`REQUIRE_STAGING_TARGET=true`), so no request can be sent on to another host and a target that changed while the runners waited is refused. `base_url` is the bare origin, without `/api/v1`.
- `load_per_runner` applies **per runner and per scenario**: peak buyers per second for `ramp`, VUs for `burst`. With `scenario=both`, each runner runs a free ramp and a paid ramp at that rate, the paid one 5 s later. Four runners at `2` therefore peak at 8 free + 8 paid = **16 buyers/s**. Use `1` for 8/s in total.
- Every runner must complete at least one order of each enabled type, or its thresholds fail. Size each fixture for the whole run (four runners' orders plus the laptop's) unless you are deliberately testing sell-out. A sell-out run fails the runners that arrive after the last ticket, even when every refusal is a clean sold-out response.
- Fixtures are `EVENT_SLUG:TICKET_TYPE_ID`. `ramp` is `RAMP_UP/RAMP_HOLD/RAMP_DOWN`, such as `60s/60s/10s`. Malformed values fail the run instead of falling back to defaults.
- `start_at`, an absolute UTC time like `2026-12-02T10:00:00Z` at most 15 minutes ahead, lines the runners up, since GitHub starts them a few seconds apart. Relative times such as `10 minutes` are refused because each runner would count from its own start. A runner that starts more than 30 s after `start_at` fails rather than adding a late burst. Re-run it on its own if you still want its traffic.
- Each runner uploads `summary-runner-N.json`, and a missing summary fails the job. Add the counts together, but judge latency runner by runner. The runners share the thresholds, yet their latency includes the US → Singapore round trip (roughly 170–250 ms, depending on the runner region), which Guam buyers don't have.
- Inputs and logs are public in this repository. Use a temporary copy URL that you delete after the run, and never put secrets in the inputs.

### Pass/Fail Thresholds

- `http_req_failed`: `0%` (`422` on `POST /api/v1/orders` is inspected by body; only genuine inventory-exhaustion responses are accepted)
- `rush_unexpected_422`: `0` (any non-inventory `422` such as `price_changed`, `NETWORK_HOLD_LIMIT`, `NETWORK_FREE_LIMIT`, `ACTIVE_CHECKOUT_EXISTS`, or terms mismatch fails the run)
- `rush_free_order_success`: `> 0` (when `free_saturation` runs)
- `rush_paid_hold_success`: `> 0` (when `paid_holds` runs)
- `rush_throttled_429`: `0`
- `rush_server_errors_5xx`: `0` (HTTP 500–599)
- `rush_network_errors`: `0` (HTTP status `0` timeouts/resets/connection failures, tagged with `error_code`)
- `rush_events_index_latency`: `p(95) <= 300ms`
- `rush_free_order_latency` / `rush_paid_hold_latency`: `p(95) <= 1500ms`

### Local production-mode benchmark (same machine, before/after comparisons)

Local numbers compare code revisions; they are not hosted capacity. Run the API with `RAILS_ENV=staging` (production settings, `StageSafety` checks) against a throwaway local database whose name contains `bench` or `load` and `staging` (for example `hafapass_rush_bench_staging`), with simulated payments:

1. Initialize the empty isolated database from the checkout’s committed schema with `bin/rails db:create db:schema:load`, then run `bin/rails runner ../load_tests/local_rush_fixture.rb`. It prints the `EVENT_SLUG`/`TICKET_TYPE_ID` pairs for a 200-ticket single event and a 200-pass two-night bundle. Recreate the database before every run: the PostgreSQL throttle counters and sold inventory persist.
2. Start Puma with the topology under test, for example `WEB_CONCURRENCY=2 RAILS_MAX_THREADS=5 DB_POOL=11 HAFAPASS_RUNTIME=embedded PORT=3101 bundle exec puma -C config/puma.rb`. On macOS, cluster mode also needs `OBJC_DISABLE_INITIALIZE_FORK_SAFETY=YES PGGSSENCMODE=disable`. Raise `RACK_ATTACK_ORDERS_PER_IP_1M` (650 covers 600 buyers on one address).
3. Run plain HTTP with `FORWARDED_PROTO=https`, which marks requests the way Render's TLS proxy does (staging forces SSL):

```bash
ISOLATED_LOAD_TARGET_ACK=I_ACKNOWLEDGE_THIS_CREATES_TEST_ORDERS_IN_AN_ISOLATED_ENVIRONMENT \
SCENARIO=free_saturation BASE_URL=http://localhost:3101 FORWARDED_PROTO=https \
EVENT_SLUG=load-test-copa-rush-single TICKET_TYPE_ID=1 FREE_VUS=600 FREE_ITERATIONS=1 SHARED_NAT=true \
k6 run load_tests/fd_championship_rush.js
```

For an 8-buyer/s single-event comparison with a 200-ticket cap, add `PROFILE=ramp RAMP_PEAK_RATE=8 RAMP_UP=1s RAMP_HOLD=32s RAMP_DOWN=1s RETRY_CHECKOUT_BUSY=true`. This option sends a stable key with each free cart and retries only `503 checkout_busy` on that same payload. The summary counts busy responses and how many affected buyers eventually obtained a completed order or a sold-out response. Free-order percentiles in this mode include retry delays. Other failures retain the existing thresholds.

To exercise the waiting room at the same arrival rate, enable it at three admissions per second on a fresh isolated free-booking fixture and add `REHEARSE_WAITING_ROOM=true RAMP_PREALLOCATED_VUS=300`. Buyers join and poll with stable identities before they place orders. The summary separates time in the queue from order latency. The ramp allows a three-minute drain after the last arrival. Verify the final ticket count and the largest admission batch in PostgreSQL.

Each virtual buyer requests the listing, the event page and an order with no pause between them, so all 600 orders arrive within about a second. That is harsher than a real sales open.

---

## Running `copa_scanners.js` (Door Scanners Alongside the Buyer Rush)

`copa_scanners.js` is a standalone k6 script meant to run concurrently alongside `fd_championship_rush.js` (in a second terminal or background job). Keeping it separate composes better than embedding scanners inside `fd_championship_rush.js` because:

- Buyer bursts finish in 5–15 seconds, while door scanners run continuously (60–180+ seconds) to register devices before the burst, refresh manifests as buyer orders complete, exercise Clerk's ~40 s JWT refresh, run duplicates + exit/re-entry, and flush offline batches.
- Distributed rehearsals run buyers from 2–3 networks while 3–5 door scanners stay in one venue-like client process.
- Buyer-only runs never need `CLERK_SECRET_KEY`, and k6 exit statuses / `http_req_failed` stay clearly separated per role.

### 1. Seed scanner staff and Clerk dev sessions (isolated copy shell)

`seed_fixture.rb` enables `re_entry_mode: "exit_scan"` by default so exit and re-entry work on every seeded `[LOAD TEST]` event. Next, run `seed_scanners.rb` in the isolated copy shell (`hafapass_api/`):

```bash
HAFAPASS_RUSH_TARGET=<host> RUSH_EVENT_IDS=<ids> SCANNER_COUNT=5 \
  bin/rails runner script/rush_test/seed_scanners.rb
```

It verifies `RushTest::Guard` (staging, `*rush*staging*` DB, matching target, no real data, no live keys), creates `SCANNER_COUNT` synthetic users (`load-scanner-<tag>-<i>+clerk_test@example.com`) and active sessions in the Clerk **development** instance (`sk_test_...` only), grants `:scanner` organization membership and event staff assignments on the seeded `[LOAD TEST]` events, and prints `k6_env` (`ORGANIZATION_ID`, `SCANNER_EVENT_SLUG`, `SCANNER_SESSIONS`, `SCANNER_VUS`) plus `teardown_env` (`CLERK_USER_IDS`).

### 2. Run door scanners alongside the buyer rush (laptop)

Start scanners right before (or alongside) `scripts/rush_test/run_k6.sh`:

```bash
export HAFAPASS_RUSH_TARGET=<host>
export ISOLATED_LOAD_TARGET_ACK=I_ACKNOWLEDGE_THIS_CREATES_TEST_ORDERS_IN_AN_ISOLATED_ENVIRONMENT
export CLERK_SECRET_KEY=sk_test_...          # Clerk dev instance secret key; sk_live_ is refused
export ORGANIZATION_ID=...                   # from seed_scanners.rb
export SCANNER_EVENT_SLUG=...                # [LOAD TEST] event slug where buyers create orders
export SCANNER_SESSIONS=sess_1,sess_2,...    # comma-separated Clerk session IDs
export SCANNER_VUS=5                         # default: count of SCANNER_SESSIONS (or 5)
export SCANNER_DURATION=90s                  # default: 90s
export RUN_LABEL=copa-1
scripts/rush_test/run_scanners.sh
```

Optional tuning env vars: `SCAN_INTERVAL_MIN_S` (`3`), `SCAN_INTERVAL_MAX_S` (`5`), `TOKEN_REFRESH_SECONDS` (`40`, Clerk session JWTs expire in ~60 s), `MANIFEST_REFRESH_SECONDS` (`15`, clamped `>= 6` to stay under the `12/min` per-user manifest limit), `OFFLINE_BATCH_SIZE` (`3`), `EXPECT_RE_ENTRY` (`true`; set `false` only for `re_entry_mode=off` fixtures), `CLERK_USER_IDS` (fallback if `SCANNER_SESSIONS` is omitted — `setup()` creates sessions via `POST /v1/sessions`), `FORWARDED_PROTO=https` (local staging Puma only).

### 3. Collect combined verdict & tear down Clerk test users

Pass `--scanners` and `--scanner-times` to `collect_results.py`:

```bash
python3 scripts/rush_test/collect_results.py \
  --k6 rush-results/copa-1.summary.json --times rush-results/copa-1.times.json \
  --scanners rush-results/copa-1.scanners.summary.json --scanner-times rush-results/copa-1.scanners.times.json \
  --consistency consistency.json
```

Delete the synthetic Clerk users after the rehearsal (either from the Render shell or directly from your laptop):

```bash
# Render shell (also revokes DB memberships, assignments and scanner devices):
HAFAPASS_RUSH_TARGET=<host> CLERK_USER_IDS=user_1,user_2,... \
  bin/rails runner script/rush_test/teardown_scanners.rb

# Or from your laptop (deletes only users carrying load-scanner-*+clerk_test@example.com + hafapass_rush_test metadata):
CLERK_SECRET_KEY=sk_test_... CLERK_USER_IDS=user_1,user_2,... \
  python3 scripts/rush_test/teardown_clerk_scanners.py
```

### Scanner Metrics & Thresholds

- Latency Trends (ms): `scanner_register_latency`, `scanner_manifest_latency`, `scanner_scan_latency`, `scanner_sync_latency`, `scanner_offline_sync_latency`, `scanner_token_mint_latency`.
- Failure Rates: `scanner_register_failed`, `scanner_manifest_failed`, `scanner_scan_failed`, `scanner_sync_failed`, `scanner_token_mint_failed` (all `rate==0`).
- Integrity & HTTP thresholds: `http_req_failed == 0`, `scanner_unexpected_4xx == 0`, `scanner_throttled_429 == 0`, `scanner_server_errors_5xx == 0` (HTTP 500–599), `scanner_network_errors == 0` (status `0`, tagged with `error_code`), `scanner_double_admissions == 0`, `scanner_unexpected_scan_outcomes == 0`, `scanner_unexpected_sync_outcomes == 0`, plus non-zero manifests, admissions, blocked duplicates, offline batches (completed and flushed within a single iteration), and (when `EXPECT_RE_ENTRY=true`) exits and re-entries. `consistency_check.rb` also verifies zero consecutive accepted admissions without an intervening exit or reversal in PostgreSQL.

---

## Telemetry Checks During & Immediately After the Run

### 1. Render Metrics (`hafapass-api` & `hafapass-worker`)
- Confirm zero OOM restarts, memory stays comfortably below container ceiling (2 GB on `standard` / 512 MB on `starter`).
- Confirm CPU and request queue time remain bounded during the burst.
- Check API logs for `[Rack::Attack] Throttled` (should be zero) and `checkout_network_cap_denied` (confirm `HAFAPASS_MAX_HELD_TICKETS_PER_IP` matched expected shared-NAT concurrency).

### 2. Neon PostgreSQL Metrics
- Peak active connections must stay below the configured connection limit (with `WEB_CONCURRENCY=2`, `DB_POOL=15` + worker `DB_POOL=10`, max pool footprint is 40).
- Check slow query logs / lock wait time on `events` row locks during `POST /api/v1/orders`.
- Verify zero oversells and clean hold reconciliation:

```sql
-- 1. Zero oversells: sold tickets must never exceed quantity_available
SELECT id, event_id, name, quantity_available, quantity_sold
FROM ticket_types
WHERE id IN (<FREE_TICKET_TYPE_ID>, <PAID_TICKET_TYPE_ID>);

-- 2. Reconcile active/expired inventory holds after the 10-minute hold TTL elapses
SELECT status, COUNT(*) AS hold_rows, COALESCE(SUM(quantity), 0) AS total_qty
FROM inventory_holds
WHERE event_id IN (<FREE_EVENT_ID>, <PAID_EVENT_ID>)
GROUP BY status;

-- 3. Verify Solid Queue job backlog drains to zero with no failed executions
SELECT COUNT(*) AS failed_jobs FROM solid_queue_failed_executions;
SELECT COUNT(*) AS ready_jobs FROM solid_queue_ready_executions;
```

---

## Cleanup After Staging Rehearsal

1. Wait 10+ minutes after `paid_holds` to verify `ExpireInventoryHoldsJob` expires all unpaid holds and releases inventory back to `available_quantity`.
2. Archive or purge the `[LOAD TEST]` fixtures and synthetic orders (`load-*@example.invalid`) in the isolated staging database using the approved staging purge process (never run synthetic purge against production).
3. Save the `SUMMARY_OUT` JSON artifact (contains only aggregate counts and latency percentiles — zero PII or credentials) for the pre-June-10 readiness review.

---

## Local Waiting Room Position & Retirement Benchmark

`load_tests/waiting_room_position_bench.rb` reproduces the PostgreSQL waiting-room benchmarks against a throwaway local `*_test` database (never run against staging or production):

1. **Deep active queue (default 20,000 entries):** verifies `Index Only Scan` on `checkout_waiting_room_fifo` for multi-depth frontier computation (`1,000 / 2,500 / 5,000 / 10,000`), measures head vs deep poll latency and SQL count, and checks PostgreSQL HOT update percentage for `last_seen_at` heartbeats.
2. **Abandoned head block (default 5,000 abandoned entries at the head of a 20,000-entry queue):** measures issuer pass time (`issue_under_lock!`) while draining the abandoned head block and full `Queue.sweep_stale_entries!` run time.

```bash
createdb -h localhost -U postgres hafapass_waiting_room_bench_test
cd hafapass_api
DATABASE_URL=postgres://postgres@localhost:5432/hafapass_waiting_room_bench_test \
  RAILS_ENV=test bundle exec rails db:schema:load
DATABASE_URL=postgres://postgres@localhost:5432/hafapass_waiting_room_bench_test \
  RAILS_ENV=test bundle exec rails runner ../load_tests/waiting_room_position_bench.rb
dropdb -h localhost -U postgres hafapass_waiting_room_bench_test
```

This local benchmark checks query plans and DB execution time; the hosted staging rehearsal in `docs/WAITING_ROOM_RUNBOOK.md` remains a required pre-on-sale step.
