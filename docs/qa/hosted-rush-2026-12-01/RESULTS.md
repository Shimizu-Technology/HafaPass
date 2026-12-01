# Hosted rush test results: Dec 1, 2026

Second hosted load test of HåfaPass, on a fresh isolated copy of `main`. It checks the fixes for the Nov 30 findings (PRs #258–#260). For the first time, traffic came from several networks, and the proposed on-sale rate limits were on. Run by Claude (lead agent) for Leon, evening of Dec 1 Guam (08:36–11:45 UTC).

## What was tested

| Item | Value |
| --- | --- |
| Code | `main` at `9b9a3d4d` (PRs #258 listing cache, #259 event-lock contention and parallel expiry, #260 expiry grace). The verify runs used PR #263 (`a1ece66e`, then the merged head `d5061020`) |
| Render | `hafapass-rush-copy2`, Singapore, 2c-4g (2 CPU / 4 GB), Docker, `autoDeploy` off |
| Puma | `HAFAPASS_RUNTIME=embedded`, `WEB_CONCURRENCY=2`, `RAILS_MAX_THREADS=5`, `DB_POOL=11`, the same as Nov 30 |
| Neon | New project `hafapass-rush-copy-2`, Singapore, Postgres 17, autoscaling 1–8 CU, scale-to-zero off |
| Redis | Own Render Key Value (Rack::Attack counters) |
| Rate limits | The proposed on-sale values: 500 orders/min, 250 held tickets, 3,000 requests per 5 min, 600 landing and funnel, 120 payment resumes, all per address. Raised for the Stripe, burst and soak runs (see below) |
| Payments | `simulate` for the capacity runs; Stripe **test mode** (real PaymentIntents) for `stripe-*`, `soak-1` and `verify-*` |
| Traffic | k6 2.4.0 from Leon's MacBook in Guam, plus 4 GitHub-hosted runners in the US through the new `Distributed rush rehearsal` workflow (PR #257): 5 public addresses. Latency labelled "Guam" is from the laptop; runner latency includes the US→Singapore round trip |
| Scanners | 5 Clerk-dev scanner staff on the round-3 `load_tests/copa_scanners.js` (PR #255) during the gate runs |

Render→Neon round trip, pooled: about 1 ms per statement (`hafapass_api/script/rush_test/neon_rtt.rb`), the same as Nov 30.

The soak, Stripe and burst runs simulate buyers who abandon their checkout, and k6 abandons every paid checkout. So for those runs the copy's per-address held-ticket cap was raised to 2,000, the payment-resume limit to 300/min and the 5-minute request cap to 10,000. The proposed limits themselves were on for the gate runs and were never hit (0 throttled responses).

## Results

Latency is p50 / p95 in ms, from Guam unless marked US. The 5xx/net column counts failed requests, across the listing, event page and order steps, not buyers.

| Run | Shape | Orders OK | Sold out | 429 | 5xx/net | Listing | Free order | Paid order | Verdict |
| --- | --- | ---: | ---: | ---: | ---: | --- | --- | --- | --- |
| smoke-1 | ramp to 2/s free + 2/s paid, laptop | 158 | 0 | 0 | 0 | 121 / 202 | 380 / 538 | 422 / 539 | PASS |
| gate-1 | 4 runners + laptop, 5/s per event (10/s), + 5 scanners | 1,240 | 0 | 0 | 0 | 403 / 1,634 | 1,091 / 2,316 | 1,233 / 2,745 | FAIL (latency) |
| gate-2 | laptop, 4/s per event (Nov 30's gate shape), + 5 scanners | 665 | 0 | 0 | 3 | 323 / 16,082 | 1,105 / 3,930 | 694 / 16,262 | FAIL (stall) |
| **gate-3** | laptop, 4/s per event, no scanners | 668 | 0 | 0 | 0 | 118 / **195** | 372 / **538** | 414 / **713** | **PASS** |
| **gate-2b** | laptop, 4/s per event, + 5 scanners (repeat) | 669 | 0 | 0 | 0 | 121 / 223 | 464 / 887 | 440 / 1,154 | **PASS** (one spike) |
| gate-4 | 4 runners + laptop, 5/s per event, no scanners | ~1,000 | 0 | 0 | **~460** | 3,641 / 11,294 | 3,603 / 11,432 | 5,634 / 12,258 | FAIL (collapse) |
| stripe-1 | paid, Stripe test, 4 runners at 1/s | 248 | 0 | 0 | 0 | – | – | – | invalid (see finding 6) |
| **stripe-2** | paid, Stripe test, 3 runners + laptop, 4/s | 496 | 0 | 0 | 0 | – | – | 700 / **854** (resume 504 / 685) | **PASS** |
| burst-1 | 1 runner only (3 started late), 150 at once | 150 | 0 | 0 | 0 | – | 12,554 / 23,481 US | – | partial |
| burst-2 | 600 at once (4 × 150), 200 free tickets | 200 | 333 | 0 | **122** requests (67 buyers) | up to 21,584 p50 US | 12,497–17,431 / 22,060–25,073 US | – | stress (expected miss) |
| **soak-1** | 30 min, 2/s free + 2/s paid, Stripe test, laptop | 7,438 | 0 | 0 | 0 | 134 / **230** | 400 / 677 | 701 / 1,077 (resume 506 / 749) | **PASS** |
| verify-2 | 12 min, 2/s paid, Stripe test, PR #263 first head | 1,494 | 0 | 0 | 0 | – | – | resumed 1,494 | PASS (memory flat) |
| verify-3 | 6 min, 2/s paid, Stripe test, PR #263 final head | 759 | 0 | 0 | 0 | – | – | resumed 759 | PASS (memory flat, 0 rejected calls) |

Integrity: the consistency check passed mid-test (events 1–10) and at the end (all 26 events): no oversell, ticket counters matched tickets, every completed order had tickets, no overdue holds, no failed jobs, the queue drained, one supervisor in worker 0, no open reconciliation exceptions, and **zero double admissions** (275 admits). The final state was 8,451 completed orders and 6,972 expired, with every hold consumed or expired. That held through the collapses in gate-1, gate-2 and gate-4 and through the 600-buyer burst.

Scanners (5 staff): every gate run had zero double admissions, zero unexpected scan outcomes and zero scanner errors. gate-1 had 105 admits, 55 duplicates blocked, 27 exits, 25 re-entries and 25 offline batches. Scanner p95 rose with buyer load: in gate-2 it was scan 3,868 ms, sync 4,249 ms and offline sync 9,030 ms; in gate-2b it was 945, 1,462 and 1,935 ms.

## Findings

1. **One event takes about 4–5 checkouts a second. Above that, the whole server stalls, not just that event.** A checkout runs 78 statements (free) or 88 (paid) while holding the per-event lock. On Render each statement costs about 2 ms, roughly 1 ms of Neon round trip plus Rails, so each sale holds the lock about 170 ms. Measured: an uncontended order takes 274 ms server-side (210 ms of it database). 4/s per event is at the edge, not a safe operating point: it passed without scanners (gate-3), and with scanners it passed once (gate-2b) and stalled once (gate-2). At 5/s per event the queue grows without limit; both runs failed (gate-1, gate-4): waiting checkouts occupy all 10 Puma threads, so listings for every event wait in Render's proxy (p50 3.6 s, about 460 errors). Nov 30's "8/s" runs were 4/s per event, which is why they passed. The burst shows the same thing: 200 orders took 1.5 s each, one after another, and 122 requests across the listing, event page and order steps got proxy errors without reaching Rails; 67 of the 600 buyers never got to place an order. Ticket counts stayed exact in every run. Options:
   - Bound the wait. Give the event lock a short `lock_timeout` (2–3 s) and answer "busy, retrying" (503 + `Retry-After`), so the frontend retries with the same `checkout_key`. This is a mitigation, not isolation. A checkout stuck behind the lock gives its thread back after a few seconds instead of holding it, which shortens the pile-up. But sustained demand above the ceiling can still fill every thread, so listings and other events can still wait. Keeping capacity free for them needs admission control as well (below).
   - Shrink the locked section. For a free ticket, about half the locked statements are completion work (ticket, audit logs, funnel event, email record, lines 42–78 of the probe). Several reads are repeated or could happen before the lock is taken.
   - Admission control: cap the checkouts one event can have in flight, so threads stay free for listings and other events. Or a waiting room (PR #232 option c), or release in waves, if the Copa link goes out as one post.
   Which of these Copa needs depends on Steve's numbers: tickets per event, and how the link goes out.
2. **Five addresses at the proposed limits: no throttling.** The gate runs, which used the proposed limits (gate-1 and gate-4 from 5 addresses, gate-2/2b/3 from one at 480 orders/min), had no 429s. The Stripe, burst and soak runs used raised limits, so they say nothing about the proposed values. The proposed values (500 orders/min, 250 held tickets per address) aren't what limits a sale. Finding 1 is.
3. **Memory regression from #259, fixed in #263.** #259 started a new thread for every parallel Stripe call. Memory then climbed whenever expiry ran: 688 MB → 1,910 MB in the first 11 minutes of expiry, and 1,876 → 3,023 MB across the soak (Nov 30: 747 → 868 MB). It stayed flat while orders flowed with no expiries. PR #263 (merged as `6c8b7d2c`) runs the calls on a reused 16-thread pool that never queues (an unstartable call is left for the next run) and sets `MALLOC_ARENA_MAX=2`. On the copy, memory stayed flat at 683–685 MB through 8 minutes of expiring about 120 checkouts a minute, where the old code climbed 45–110 MB a minute. The final head expired 759 checkouts with memory at 662–670 MB, 0 rejected calls and 0 expiry errors. Codex Sol reviewed it over three rounds (an unbounded-queue hang, a fallback that could hold the job worker for about 90 s, and a concurrent-ruby idle-worker race, all fixed). **Production still runs `a0b25ffe`**: #258–#260 and #263 are on `main`, waiting for a release.
4. **Expiry keeps up (#259/#260 work).** With 120 abandoned checkouts a minute, the backlog of orders past `expires_at` held steady at about 150, about a minute's worth including the 17 s grace. On Nov 30 it grew to 2,390. Every soak order expired within minutes of the run ending.
5. **Listing cache fix confirmed (#258).** Soak listing p95 was 230 ms (Nov 30: 494). Server-side listing time stayed at 2–7 ms through every run, including the collapses.
6. **Stripe idempotency keys aren't unique across environments.** Keys are `stripe:payment:order:<order id>`. Nov 30's copy used the same Stripe test account and also started order IDs at 1, so this copy's orders reused those keys within Stripe's 24-hour window. Half the stripe-1 checkouts failed with "Keys for idempotent requests can only be used with the same parameters", and their expiry cancels failed the same way (they went to the follow-up retries). Production is the only database on the live account, so this matters there only if order IDs ever repeat (a restore). It matters for any test environment that shares the test account. The PaymentIntent cancel keys (`cancel:payment:<payment id>`) have the same problem. Fix: give new keys an environment or deployment prefix. Work-around used: the copy's order and payment sequences were moved to 50,000,000.
7. **Scanners on the same event push it over the edge sooner.** The manifest build holds the event lock while it loads every ticket, builds the canonical JSON twice and signs it (up to 1.9 s in gate-2). Scans and syncs take the organization row (`FOR NO KEY UPDATE`) and then the event lock. With buyers at 4/s that was enough to tip gate-2 into a 40 s stall, while gate-2b, the same shape repeated, held. The real scanner app refreshes the manifest whenever it sees an unknown ticket (at most every 5 s per device, 12/min per user), so walk-up sales at the door trigger it. Door integrity held throughout.
8. **Operational notes.**
   - GitHub-hosted runners started 90–163 s after the shared start time three times. The workflow's guard refused them, as designed. Use a start time at least 10–12 minutes out.
   - Readiness returned 503 for a few minutes after each deploy (Nov 30 finding 5, unchanged). The rush preflight blocks load until it's 200.
   - Render's HTTP latency metrics aren't available on the Hobby workspace plan. Server-side timing came from request logs.

## Not covered

- Waiting-room or lock-timeout behaviour (finding 1). Nothing is built yet.
- Physical scanner devices and venue Wi-Fi (Dec 28 door drill).
- Email/PDF delivery (simulated), real Stripe webhooks (placeholder secret).

## Teardown

Done the same night (11:30–11:45 UTC):

- **Deleted:** Render service `hafapass-rush-copy2` and Key Value `hafapass-rush-copy2-kv`; Neon project `hafapass-rush-copy-2`; the 10 synthetic Clerk dev scanner users and their database access (a second teardown run found none left); the Neon CLI login; the local worktrees; and the merged PR #263 branch.
- **Never created:** a Stripe webhook endpoint.
- **Left behind:** Stripe test-mode PaymentIntents in the sandbox, which are harmless.
- **Production** (`hafapass-api`, `a0b25ffe`) was never touched.

Costs, prorated: Render 2c-4g and a 256 MB Key Value for about 4.5 hours, Neon 1–8 CU for about 4.5 hours, and 6 GitHub Actions workflow runs. Expect a few dollars.

The probe that counted statements under the event lock was a throwaway spec (not committed). It counted 19 statements before the lock, 78 (free) or 88 (paid) under it, and 34 after commit.
