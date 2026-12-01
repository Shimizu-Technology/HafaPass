# Hosted rush test results: Nov 30, 2026

First hosted load test of HåfaPass, on an isolated copy. Every earlier number came from a laptop or the Mac mini. Run by Claude (lead agent) for Leon, evening of Nov 30 Guam (10:55–12:20 UTC).

## What was tested

| Item | Value |
| --- | --- |
| Code | Production's exact API commit `a0b25ffe` plus inert rush-test scripts (branch `load/rush-copy-a0b25ffe`, `465db02a`). `git diff a0b25ffe..465db02a -- hafapass_api ':!hafapass_api/script/rush_test' ':!hafapass_api/spec'` is empty |
| Render | `hafapass-rush-copy`, Singapore. Standard (1 CPU / 2 GB) for the first runs, then 2c-4g (2 CPU / 4 GB) |
| Puma | `HAFAPASS_RUNTIME=embedded`, `WEB_CONCURRENCY=2`, `RAILS_MAX_THREADS=5`, `DB_POOL=11` (two Stripe runs at 10 threads / pool 16) |
| Neon | New empty project `hafapass-rush-copy`, Singapore, Postgres 17, autoscaling 1–8 CU, scale-to-zero off. Production is 0.25–8 CU |
| Redis | Own Render Key Value (Rack::Attack counters, as in production) |
| Rate limits | Production's code defaults for the shared-address run; raised on the copy only for the capacity runs |
| Payments | `simulate` for capacity runs; Stripe **test mode** (real PaymentIntents) for the paid runs |
| Traffic | k6 2.4.0 from Leon's MacBook in Guam (one public address), so results include Guam→Singapore latency |
| Scanners | 5 Clerk-dev scanner staff running `load_tests/copa_scanners.js` (PR #255, round-1 version) during the gate runs |

Render→Neon round trip, pooled: `SELECT 1` p50 1.05 ms, p95 1.38 ms. That puts locked time per sale at about 83–97 ms and a 200-ticket sell-out at about 17–19 s.

## Results

Latency is p50 / p95 in ms, measured by k6 from Guam.

| Run | Shape | Plan | Orders OK | Sold out | 429 | 5xx/net | Listing | Free order | Paid order | Verdict |
| --- | --- | --- | ---: | ---: | ---: | ---: | --- | --- | --- | --- |
| smoke-1 | ramp to 2/s each, 35 s | Standard | 120 | 0 | 0 | 0 | 113 / 190 | 391 / 698 | 429 / 669 | PASS |
| nat-1 | ramp to 4/s each (8/s), production limits, one address | Standard | 400 | 1 | **267** | 0 | 142 / 2,514 | 437 / 2,616 | 562 / 4,867 | FAIL (throttled) |
| gate-1 | same ramp, limits raised, + 5 scanners | Standard | 641 | 0 | 0 | **36** | 2,526 / 7,313 | 2,712 / 7,964 | 4,802 / 9,572 | FAIL (CPU at 100%) |
| **gate-2** | same ramp, + 5 scanners | **2c-4g** | 668 | 0 | 0 | 0 | 121 / **209** | 448 / **906** | 455 / **779** | **PASS** |
| burst-1 | 600 buyers at once, 200 free tickets | 2c-4g | 200 | 369 | 0 | 36 | 1,596 / 11,261 | 18,855 / 26,249 | – | stress (expected miss) |
| stripe-2 | paid ramp to 8/s, Stripe test | 2c-4g | 654 | 0 | 0 | 0 | – | – | 3,089 / 5,457 | FAIL (latency) |
| stripe-3 | same, 10 threads / pool 16 | 2c-4g | 654 | 0 | 0 | 0 | – | – | 3,017 / 5,035 | FAIL (latency) |
| **stripe-4** | paid ramp to 5/s, Stripe test | 2c-4g | 414 | 0 | 0 | 0 | – | – | 663 / **776** | **PASS** |
| soak-1 | 30 min, 2/s free + 2/s paid, Stripe test | 2c-4g | 7,020 | 0 | 0 | 0 | 230 / **494** | 390 / 540 | 700 / 890 | orders PASS, listing over |

Integrity: the consistency check passed after every run. That means no oversell (sold + live holds never exceeded capacity), ticket counters matched tickets, every completed order had tickets, no failed jobs, the queue drained, there was one supervisor in worker 0, and **zero double admissions**, even while CPU was saturated (gate-1) and during the 600-buyer burst. In burst-1 exactly 200 of 200 tickets sold.

Scanners on 2c-4g (gate-2): 67 admits, 49 duplicates blocked, 20 exits, 18 re-entries, 20 offline batches (60 actions), 0 failures. Scan p95 891 ms, sync p95 1,339 ms, manifest p95 1,149 ms.

## Findings

1. **Standard (1 CPU) can't carry the sales-open load.** At about 8 buyers/s browsing and checking out, CPU hit 1.0 and every p95 went to 7–10 s with Render 502s. On 2c-4g the same load passed every target with CPU peaking at 1.21 of 2.0. **Use 2c-4g for on-sale and event week**, not the Standard row in `docs/SINGLE_SERVICE_RUNTIME.md`.
2. **Production's rate limits block buyers who share an address.** Production sets no `RACK_ATTACK_*` or hold-cap overrides, so the code defaults apply: **200 orders/min per address** (`RACK_ATTACK_ORDERS_PER_IP_1M`, not the 500 the earlier runbook assumed) and **60 tickets on hold per address per event** (`HAFAPASS_MAX_HELD_TICKETS_PER_IP`). From one address at 8 orders/s, 267 orders got 429. Many Guam mobile users and anyone on venue or office Wi-Fi share an address. Decide the on-sale values before Jan 4 (`render.tournament.yaml` uses 500 and 250) and re-test them.
3. **The per-event lock sets the paid-checkout ceiling at about 5–8 checkouts/s per event.** With real Stripe test calls, 5/s passed (p95 776 ms) and 8/s did not (p95 5.0–5.5 s, no errors). Doubling threads didn't help, and CPU stayed under half. Server-side, a paid `create` spent p50 734 ms and `payment_resume` p50 1,214 ms of database time, which points to waiting on the event lock rather than Stripe (Stripe calls from Singapore measured 253–304 ms). It's worth checking whether `payment_resume` needs the event lock at all.
4. **A 600-at-once burst works but is slow.** It sold exactly 200 with clean sold-out responses, but checkout p95 was 26 s and 36 requests errored or timed out. That matches PR #232's analysis. If the Copa link goes out as one post at one time, plan admission control or a waiting room (PR #232 option c), or release tickets in waves.
5. **Readiness takes about 4 minutes after each deploy** (commerce clock waits for the scheduler's first tick). Render's health check uses `/up`, so traffic isn't blocked, but avoid deploys during on-sale and don't treat a 503 readiness right after a deploy as an outage.
6. **Abandoned paid checkouts clear at about 65 a minute.** Every unpaid k6 checkout expires after 10 minutes. `ExpireInventoryHoldsJob` gets a 45 s budget per minute and makes Stripe calls per order (check, then cancel the PaymentIntent), so it cleared about 65 orders/min. During the soak, 120/min were abandoned and the backlog grew to about 2,390. Expired holds stop counting against inventory at `expires_at` (`InventoryHold.current` was 0), so buyers were never blocked. But readiness reports `overdue_inventory` (503) and unpaid PaymentIntents stay open until the job catches up. Real abandonment is lower than k6's 100%. Still, anything above about 1 abandoned checkout/s sustained will build a backlog. Consider a larger budget, parallel expiry, or a dedicated worker for event week.
7. **Listing slows during sustained sales.** In the 30-minute soak, listing p95 rose to 494 ms (target 300) while order latency stayed flat and CPU sat at about 0.55 of 2.0. One likely cause is that each sale bumps the public event cache, so listings are mostly uncached while orders flow. This is a hypothesis to confirm before changing anything. Memory rose from 747 to 868 MB over the soak, which is fine on 4 GB but worth watching on a longer run.
8. **Scanner tooling:** the round-1 script counted network errors as "5xx" (131 reported vs 9 real 502s on gate-1) and has measurement gaps found in review. Fixes are in PR #255 rounds 2–3. Door integrity itself held: the database showed zero double admissions in every run.

## Not covered tonight

- Traffic from several real networks (Grafana Cloud k6 or other locations). Everything came from one address, so "limits raised" stood in for spread-out buyers.
- Re-testing the proposed on-sale rate-limit values.
- A hosted rerun with the round-3 scanner script (merged in PR #255). It was skipped because readiness stayed 503 while the abandoned-order backlog drained (finding 6). Physical devices and venue Wi-Fi are still for the Dec 28 door drill.
- Email/PDF delivery (simulated on the copy), real Stripe webhooks (placeholder secret; no payments were confirmed).

## Teardown

Done the same night (12:20–12:25 UTC). Deleted: Render service `hafapass-rush-copy` and Key Value `hafapass-rush-copy-kv`; Neon project `hafapass-rush-copy`; the 15 synthetic Clerk dev scanner users (and their DB access); temporary branch `load/rush-copy-a0b25ffe`; the local worktrees and the Neon CLI login. No Stripe webhook endpoint was created. Thousands of test-mode PaymentIntents remain in Stripe's sandbox; they're harmless. Production (`hafapass-api`, revision `a0b25ffe`) was never touched and stayed healthy throughout.

Costs were prorated by the second: Render Standard, then 2c-4g, for about 1.5 hours; Key Value 256 MB for about 1.5 hours; Neon compute 1–8 CU for about 1.5 hours. Expect a few dollars in total.

The door-scanner tooling (`load_tests/copa_scanners.js`, seed and teardown scripts, and network-vs-5xx error separation in both k6 scripts) merged in PR #255 (`01efc8e1`) after an independent Codex Sol review and re-check. The remaining CodeRabbit minors are listed on the PR as follow-ups.
