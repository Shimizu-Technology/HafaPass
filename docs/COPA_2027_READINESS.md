# Copa de Marianas 2027 launch readiness and release checklist

The Marianas Sports Jiu-Jitsu Federation plans to sell spectator tickets for Saturday, January 30, 2027 at UOG Calvo Field House. Target on-sale date is Monday, January 4, Guam time. Athletes register through ASJJF. The organizer provides the door scanners and cash-table staff. HåfaPass provides the software, a setup session, a [volunteer door kit and printable role cards](door-kit/VOLUNTEER_QUICK_GUIDE.md), a full rehearsal and an on-call contact.

This page is the checklist for getting Copa from here to the door. Sections 1–6 are the steps, in the order they come up. The rush test history and older release evidence are at the end.

| Date (Guam) | What has to be true | Owner | Status |
|---|---|---|---|
| December 8 | Steve has answered the on-sale questions (section 1) | Leon | Open |
| December 23 | Live-money proof passed on the release candidate (section 2). Monitoring set up (section 6) | Leon | Open |
| December 28 | Go/no-go rehearsal: rush plan tested (sections 1 and 3), door drill passed (section 4), release candidate recorded | Leon, Steve's volunteers | Open |
| January 4 | Copa on sale. Verify paid sales, prices and organizer setup before sharing the event URL | Leon, Steve | Planned |
| January 30 | Event day | Steve's team, Leon on call | Planned |

Leon decided on December 1 not to freeze releases in January. Still, deploy only outside an on-sale and outside door hours (section 5).

## 1. Waiting room: decide from Steve's numbers

The checkout waiting room is built and merged (#268, #273) and is **off by default**. Turn it on only if Steve's numbers call for it.

**Why it might be needed.** The December 1 hosted test found that one event takes about **4 checkouts per second** before checkouts queue on the event lock ([results](qa/hosted-rush-2026-12-01/RESULTS.md)). Since #266, a buyer who hits that limit gets an automatic retry ("Busy — holding your place") instead of stalling the server. Past about 4 per second, though, buyers wait longer and some may give up. The waiting room admits buyers at a set rate (start at 3 per second) so checkout stays under the limit.

**Ask Steve (task O3):**
1. How many tickets will be sold online?
2. Will they all go on sale at one moment, or in releases?
3. How many go to Deal Depot or another outlet? (Use a named box-office hold for that share; see [Reserve a retail allotment for Deal Depot](EVENT_DAY_OPERATIONS.md#reserve-a-retail-allotment-for-deal-depot).)

**Decide:**

| Steve's answer | Do this |
|---|---|
| Hundreds of buyers likely waiting at one release moment | Turn the waiting room on for that release at 3 admissions per second. Complete section 3 first. |
| A smaller online share, or sales spread over the day | Leave the room off. Bounded lock wait and retry (#266) cover short spikes. |
| Not sure, or the answer comes late | Stagger the release: several ticket types ("Release 1", "Release 2"…) with sales windows a few hours apart. Get the room ready anyway (section 3) so it's an option on the day. |

Write the decision and its reason here before December 28:

- On-sale lead (decides on rate changes or turning the room off during the sale): ___
- Decision: ___ · Reason: ___ · Date: ___

## 2. Live-money proof (task O1)

**Goal:** prove on the exact release Copa will use that a real buyer on a real phone can pay, get a ticket and get in, and that the refund, statement and bank transfer all line up to the cent. Do it by December 23, after the release candidate is deployed. If a later deploy changes checkout, payments, refunds or payouts, repeat the affected steps.

This is separate from the optional [Gate H record](GATE_H_LIVE_MONEY_PROOF.md). Gate H uses an admin-only proof event limited to one ticket, which can't cover two payment methods and a partial refund. You can still file Gate H as well if you want that record.

### Before you start

- [ ] Record the live revisions: `https://hafapass-api.onrender.com/api/v1/health` (`revision`) and `https://hafapass.shimizu-technology.com/release.json`. Both should be the release candidate.
- [ ] Stripe (live mode) → Settings → Payment methods: Apple Pay and Google Pay are on, and `hafapass.shimizu-technology.com` is a verified payment method domain. Without the domain, Apple Pay doesn't appear in Safari.
- [ ] A verified test organizer you control (for example "Shimizu Technology – test") with a **bank transfer** payout destination at an account you can check, and its W-9 on file. Payouts need both.
- [ ] Create a test event under that organizer: title "Staff test — not a public event", today's date, ends within a few hours. One general-admission ticket type at **$1.00** (about $2.05 all-in with the 5% + $1 fee), quantity 5. To keep strangers from buying, make the ticket type **Hidden** and create an access code for it (Promo codes → Access code). The event page is public while the event is published, so keep that window short.
- [ ] Two phones: an iPhone with a card in Apple Wallet and an Android phone with Google Pay. A third phone for scanning.
- [ ] A private place for evidence (not this repository): the restricted folder used for finance records.

### Steps

1. **Card purchase on a phone.** On the iPhone, open the event with the access code link (`/events/<slug>?code=<CODE>`). Buy **2 tickets** by typing a real card number. Note the order number and the time.
2. **Apple Pay or Google Pay.** On the Android phone, buy **1 ticket** with Google Pay. If you have time, repeat with Apple Pay on the iPhone. Note each order number.
3. **Email and PDF.** For each order, check the confirmation email arrived. Open the attached ticket PDF and the receipt link on the order page. Add one ticket to Apple Wallet or Google Wallet.
4. **Stripe matches.** In Stripe (live) → Payments, find each payment. The amount equals the order total in HåfaPass. Note the payment IDs (`pi_…`) and Stripe's fee.
5. **Scan.** On the third phone, open Check-in for the event (sign in as staff or join through a volunteer scanner link). Scan one ticket from the card order: it must show green. Scan it again: it must show as already admitted.
6. **Partial refund.** In the organizer dashboard → the event → **Refunds**, refund the **other** ticket from the card order (selected tickets). Wait for "Refund confirmed by the payment provider". Check that the buyer email arrived and Stripe shows the refund (`re_…`) for about $2.05. Scan the refunded ticket: it must **not** admit.
7. **Close the event.** After the event's end time, the event completes. Check the event's **Finances** statement: gross sales, HåfaPass fees, Stripe processing, the refund and the net payable. Every number must match Stripe to the cent.
8. **Statement and payout.** Follow [Bank-transfer payouts](BANK_TRANSFER_PAYOUTS.md): post the reserve hold (about 10%, or record that you skipped it for a test of this size), finalize the statement, and request the payout in **Admin → Payouts**.
9. **Bank transfer.** Send the net amount from Shimizu's bank to the test organizer's account. When it arrives, record the payout as **Paid** with the bank reference and confirmation time. The payout, the statement and the bank receipt must show the same cents.
10. **Clean up.** Archive the test event once its money is closed. Turn the access code off.

### Evidence to record

Keep the full evidence in the restricted folder, never in Git: no card numbers, full bank numbers or buyer details. Copy this summary into the table below.

- API and frontend revisions, the date, and who ran it.
- Phones, OS versions and browsers, and which payment method each used.
- Order numbers, Stripe payment and refund IDs, and the amounts in cents.
- Email received (time), PDF opened, wallet pass added: yes or no.
- Scan results: green, duplicate, refunded ticket refused.
- Statement version, payable amount, payout ID, bank reference (last 4 only) and arrival date.
- Anything that surprised you or took more than a minute to figure out.

| Date | Revisions (API / web) | Card | Wallet | Email + PDF | Scan | Partial refund | Statement = Stripe | Bank transfer | By |
|---|---|---|---|---|---|---|---|---|---|
| _not yet run_ | | | | | | | | | |

## 3. Before turning the waiting room on

Do these only if section 1 says to use the room. The full procedure is in [Checkout waiting room](WAITING_ROOM_RUNBOOK.md).

- [ ] Hosted benchmark on staging with about 20,000 queued entries and an abandoned head of the line, and record the results.
- [ ] Hosted rehearsal on real iOS and Android phones, including the 429 countdown on phones that share a carrier IP, and a phone locked for two minutes and then for longer than the return grace.
- [ ] On-sale lead named (section 1).
- [ ] Environment variables set and the API restarted before the sale: `HAFAPASS_WAITING_ROOM_LIVE_ENTRIES_PER_IP`, `RACK_ATTACK_WAITING_ROOM_JOINS_PER_IP_10M`, `HAFAPASS_WAITING_ROOM_RETURN_GRACE_SECONDS`. A change needs a restart, so don't change them mid-sale.
- [ ] Return grace matched to when the room opens: open the room about 30 minutes before tickets go on sale, or raise the grace.
- [ ] Every box-office seller is **assigned to the event**. Organization membership alone doesn't get them past the room.
- [ ] Render's pre-deploy migrate step confirmed. API and frontend releases live and verified before the room is switched on. Don't toggle the room during a deploy, and don't run payouts during an on-sale.
- [ ] The buyer wording for the waiting room is in the approved policies (policy batch 2, item 1).

## 4. Door drill at Calvo Field House (task O7)

Run it by December 28 on the release candidate, at the venue, on **3 or more real phones on the venue's own signal**. Use a rehearsal event with a $0 ticket type and a $1 cash ticket type, under the test organizer, or on staging if it's up. Steve's volunteers should hold the phones; Leon or the lead runs the script. The volunteer steps are in the [door kit](door-kit/VOLUNTEER_QUICK_GUIDE.md).

**Setup**
- [ ] Volunteers join with the **Volunteer scanner link** (Dashboard → Event → Event team) on their own phones. Each lands on Check-in for the right event and sees no box-office or money screens.
- [ ] The box-office phones pick their sales location (Door, Deal Depot) and have a Deal Depot hold set up if Steve wants one.
- [ ] Every phone shows a fresh ticket list ("List updated N min ago") and the expected ticket count.
- [ ] Print the emergency door list and the paper exception log.

**Scanning**
- [ ] Valid ticket → green. The same ticket again → already admitted. A refunded or cancelled ticket → red.
- [ ] **Offline gate:** put one phone in airplane mode. Scan valid tickets, then scan one ticket on both the offline phone and an online phone. Reconnect: exactly one admission is accepted and the other shows as a conflict.
- [ ] **Not on this phone yet:** with one phone offline, sell a ticket at the cash table and scan it on the offline phone. It must show **amber**, not red. Find the guest with **Find an attendee**. After reconnecting, the same ticket scans green.
- [ ] The chosen re-entry rule (exit scan or hand stamp) works as briefed.

**Cash table**
- [ ] **Walk-up:** sell with quick tender ($20, $50, exact) and check that the change due is right. With **Sell and admit now** on at the Door location, the walk-up counts in the live headcount without a scan.
- [ ] **Lost connection mid-sale:** start a cash sale, cut the box-office phone's connection right after tapping **Process sale**, then reconnect. Open **Recent sales** on a different staff phone and confirm the sale exists exactly once. There must be no duplicate sale.
- [ ] A Deal Depot sale draws down the Deal Depot hold.
- [ ] **Drawer report** by seller and by location matches the cash counted.

**Close out**
- [ ] Every phone syncs to an empty queue. The dashboard totals match the scans and sales.
- [ ] Revoke the volunteer link, or let it expire with the event.

**Record:** phones (model, OS, browser), network (venue Wi-Fi or carrier), each step's result, every failure and its fix, and the time a typical scan took. Do not open Copa doors on a phone or step that failed.

| Date | Phones | Network | Failures | Result | By |
|---|---|---|---|---|---|
| _not yet run_ | | | | | |

## 5. Deploy steps

The full rules are in [Operations runbook → Deploy order](OPERATIONS_RUNBOOK.md#deploy-order) and [Rolling back a release](OPERATIONS_RUNBOOK.md#rolling-back-a-release). For Copa:

1. **Pick the time.** Not during an on-sale, not during door hours, and not while a waiting room is on. Migrations that add columns take short table locks, and the readiness warm-up (step 8) takes several minutes.
2. **Record what's live.** `GET https://hafapass-api.onrender.com/api/v1/health` (`revision`) and `https://hafapass.shimizu-technology.com/release.json`.
3. **Know what's shipping.** List the merged PRs and migrations between the live revision and the release commit: `git log --oneline <live>..<release>` and `git diff --stat <live>..<release> -- hafapass_api/db/migrate`.
4. **Frontend timing.** Netlify publishes only the `release` branch. Move it (`git push origin <release-sha>:refs/heads/release`, fast-forward only) once the API in step 6 is deployed and verified, as the deploy order explains.
5. **Move the release pointer.** `git push origin <release-sha>:refs/heads/hafapass-staging` (fast-forward only).
6. **Deploy the API** on Render (`hafapass-api` → Manual deploy of that commit, or the Render API with `{"commitId": "<release-sha>"}`). The pre-deploy command `bin/release-migrate` runs migrations first. Watch it succeed.
7. **Check the API.** `/up` returns 200, and `/api/v1/health` reports the new `revision`.
8. **Wait out the readiness warm-up.** `/api/v1/readiness` returns **503 for up to about 7 minutes after a deploy. That is normal.** Readiness waits until every recurring task has run once under the new revision (the Stripe fee recovery runs about every 5 minutes). Don't call a deploy unhealthy, or roll back, before 7 minutes have passed. The uptime monitor may alert during this window (section 6).
9. **Publish the frontend** if frontend inputs changed: `git push origin <release-sha>:refs/heads/release` (fast-forward only). Confirm `/release.json` shows the release.
10. **Smoke test:** open a public event and start checkout (no need to pay), the organizer dashboard, Check-in and Box office. Check Admin → Monitoring & alerts (Stripe webhooks healthy) and Admin → Operations (no new failed webhooks or jobs).
11. **Record** the release SHA, Render deploy ID, deploy time and the time readiness turned 200.

**A policy text release** (batch 1 or batch 2) also turns checkout off until Leon re-approves the policies in Admin → Integrations & policies. Do that in the same quiet window, right after readiness turns 200. Organizers must then accept the new Organizer Agreement before they publish another event. See [Policy review register](POLICY_REVIEW_REGISTER.md).

## 6. Monitoring (task O8)

Set these up by December 23 and record the owner and date in [Operations runbook → External alert and uptime setup](OPERATIONS_RUNBOOK.md#external-alert-and-uptime-setup).

- [ ] **Uptime on readiness.** Monitor `https://hafapass-api.onrender.com/api/v1/readiness` and alert when the body lacks `"status":"ready"`. Readiness is 503 for up to about 7 minutes after every deploy, so either pause the monitor while deploying or require failures spanning more than 8 minutes (for example, 3 failed checks at 5-minute intervals). Don't put the readiness token in a third-party monitor.
- [ ] **Uptime on the site:** `https://hafapass.shimizu-technology.com/`.
- [ ] **Sentry rules** W1–W4, O1–O4, A1–A4, S1, N1 and D1, created and tested as in [Monitoring setup](MONITORING_SETUP.md#setup-checklist-for-leon), routed to Leon's phone and a backup contact. Run the drill.
- [ ] **Neon restore drill.** Confirm the plan keeps at least 7 days of point-in-time restore. Restore a branch from a few minutes ago, check the newest orders, payments and audit rows, then delete the branch. Record the result in [the restore drill table](OPERATIONS_RUNBOOK.md#database-settings-backups-and-restore-drill).
- [ ] **Stripe early fraud warnings.** The live webhook endpoint lists `radar.early_fraud_warning.created` and `radar.early_fraud_warning.updated`, along with the `charge.dispute.*` events ([Production cutover](PRODUCTION_CUTOVER.md) has the full list). A warning opens a reconciliation exception, which alerts through rule O2.
- [ ] **Stripe dispute emails** reach the person who answers disputes (see [Payment disputes](OPERATIONS_RUNBOOK.md#payment-disputes-chargebacks)). HåfaPass records a new dispute but doesn't page anyone about it.
- [ ] **Render** deploy-failure and service-health notifications go to the same people.

## Rush rehearsal and temporary compute

Use an isolated staging service with a distinct origin, its own Neon database, test credentials and `[LOAD TEST]` fixtures. The first candidate to measure is Render **2 CPU / 4 GB (`2c-4g`, formerly Pro)** in Singapore, with `HAFAPASS_RUNTIME=embedded`, `RAILS_MAX_THREADS=8`, `DB_POOL=15` and one Puma process. That pool satisfies the runtime's eight request threads plus six reserved connections minimum. `WEB_CONCURRENCY` now sets the Puma process count (default 1); docs/SINGLE_SERVICE_RUNTIME.md lists the event-week settings for two or more processes with one embedded queue supervisor. Use it only if profiling supports the topology and staging proves the handoff, pool budget and recovery. [Render compute plans](https://render.com/docs/compute-plans)

- Run shared-NAT and distributed buyer traffic with **600 concurrent buyers** reading the listing and event page and submitting checkout, with **3–5 signed-in scanners** independently syncing on the same fixture. Use real Stripe test-mode hold creation and an additional bounded saturation fixture small enough to sell out. The FD harness is a starting point. It measures a different workload and has no scanner actors. Drive scanner traffic alongside it, and tag event-detail latency separately from listing latency. Ensure each scenario starts with fresh fixture inventory.
- Pass thresholds are listing p95 below 300 ms, order p95 below 1.5 s, zero oversell, deadlocks, unexpected 429s or 5xx. Check paid holds, successful ticket issuance, expired inventory returned within the expiry job window, scanner queue drain and final server-confirmed counts. Hold at least one test across a short network interruption.
- Record application SQL time, Puma queue time and CPU/RSS, Stripe latency, Neon connection use, waits for event and pass-row locks, shared-IP throttle bucket writes, and oldest queue age. Start with production rate limits. If the shared-NAT rehearsal hits them, measure the actual one-minute request and held-ticket totals before selecting ceilings. Keep per-buyer controls and reconcile inventory after every run.
- Historical FD local runs at 200 VUs reported roughly 4–6 seconds checkout p95. The shared-NAT run without 429s recorded 3.73 seconds for orders and 4.46 seconds for listing. It measured pass contention and established zero oversells for its own fixture.
- A new Mac mini loopback run on the `a23cfa95` code used 600 shared-IP VUs, one request sequence per buyer, eight Puma threads, a 15-connection pool, PostgreSQL-backed rate counters and an order IP ceiling of 650/min for the run. The Rails test cache was disabled. The p95 results were 2,412 ms for listing, 2,728 ms for event detail and 7,076 ms for free orders. Both required timing thresholds failed. The 200-ticket fixture issued exactly 200 tickets, with 400 recognized sold-out responses, zero 429s and zero 5xx. Hosted latency, paid holds and scanner traffic remain unverified.
- **First hosted run, Nov 30** ([results](qa/hosted-rush-2026-11-30/RESULTS.md)), on an isolated copy of production's `a0b25ffe` in Singapore. On Render Standard, an 8-buyers/s ramp maxed out the CPU (p95 7–10 s). On **2c-4g** the same ramp with 5 scanners passed every target (listing p95 209 ms, orders p95 under 0.91 s, 0 errors, 0 double admissions). With Stripe test calls, paid checkout passed at 5/s and missed at 8/s because of the per-event lock. A 600-at-once burst sold exactly 200 of 200 with checkout p95 26 s. Production's default per-address limits (200 orders/min, 60 held tickets) throttled one-address traffic. The December 28 gate stays open: decide on-sale limits and admission control, re-test them, and rerun with distributed traffic and real devices.
- **Second hosted run, Dec 1** ([results](qa/hosted-rush-2026-12-01/RESULTS.md)), on a fresh copy of `main` (`9b9a3d4d`). The gate runs, from 5 addresses at the proposed on-sale limits, had no 429s; the Stripe, burst and soak runs used raised limits. The Nov 30 fixes held: soak listing p95 230 ms (was 494) and an expiry backlog steady near 150 (was 2,390). It found a per-event ceiling: **4 checkouts/s per event is at the edge** (it passed without scanners; with scanners it passed once and stalled once), and both 5/s runs failed. Past the ceiling the whole server stalls (p50 3.6 s, about 460 errors), because each sale holds the event lock for about 80 statements. It also found a memory regression from #259, fixed and verified in #263. The 600-at-once burst sold exactly 200 of 200, with 122 proxy-error requests (67 buyers never placed an order). Integrity held in every run.
- **Since Dec 1:** the bounded lock wait with automatic retry and a shorter locked section (#266), the waiting room (#268, #273) and the box-office rush fixes (#269) are merged and live. The plan's P0-1 acceptance run (8 buyers/s offered from several addresses with 5 scanners: zero oversell, no server-wide stall, listing p95 under 300 ms, checkout p95 under 1.5 s for admitted buyers) has **not been recorded yet**. Run it on the release candidate before December 28, with the room on if section 1 says to use it.
- Leon can switch to the **staging-proven** plan and environment on January 3 for January 4–10 on-sale week and January 24 for January 25–31 event week. Restore the baseline after each window when traffic and jobs have drained. Confirm readiness, scanner sync and queue activity after each change.

## Remaining operator work

- **Leon:** Ask Steve the section 1 questions. Run the live-money proof (section 2), the door drill (section 4) and the monitoring setup (section 6). Approve each batched release. Name the person who answers disputes ([Payment disputes](OPERATIONS_RUNBOOK.md#payment-disputes-chargebacks)). Make the two go/no-go calls.
- **Leon and CPA:** Review [the Copa policy draft](POLICY_REVIEW_REGISTER.md#copa-draft-for-leon-and-the-cpa), the fee-only BPT treatment and one [monthly BPT CSV](TAX_OPERATIONS.md#monthly-guam-bpt-detail-for-the-cpa) reconciled to Stripe and the payout ledger. Sign off before approving a replacement register. Keep checkout all-in with no Guam BPT line. See [11 GCA Chapter 26](https://col.guamcourts.gov/sites/default/files/11gc026_Q.pdf).
- **Leon and finance:** Confirm the approved bank destination and assign someone to reconcile the initial transfer within 2–3 business days after the event. Record a reserve of about 10% for chargebacks and reconcile its remaining release 30 days after the event. Use a check only for an approved exception.
- **Organizer and CPA:** Confirm whether event receipts qualify for Guam BPT exemption. If claiming it, provide the DRT exemption certificate and, where applicable, proof that the organizer filed the Specific Event Exemption Application at least 20 working days before the event. [Guam DRT Specific Event Exemption Application](https://www.govguamdocs.com/revtax/docs/SPECIFICEVENTAPPLICATION.pdf).
- **Steve and Auntie Carm:** Confirm organizer account and its legal owner, give payout and tax details through the secure workflow, agree to the organizer agreement's data-ownership clause and refund policy, and confirm spectator ages, prices, capacity, comps, cash locations and re-entry. Agree on an event lead and roster, then rehearse with their own phones and the venue network. Create the real event only after the launch details are approved.
- **Release team:** Record the final merged SHA, staging smoke results, rush acceptance results, localized buyer journey and native speaker review, and passed payout and physical door acceptance before calling Copa ready.

## Earlier release evidence (November baseline)

Kept for history. Re-record both revisions and the evidence on the actual Copa release.

- Baseline reviewed: main `a23cfa95351fa4ba266fd67114928f09388a803e` (PR #217). GitHub reports all six engineering checks passed on that commit. Branch protection also requires CodeRabbit on the PR.
- Production probes returned API `05a81ddb2c62566a5188f39c0b0aafb8ea7c1026` (health and readiness both 200) and frontend `3c348b061aca3578c5ca8efaad7cec987a7c672f`. The Render deploy branch `hafapass-staging` was at the live API SHA. It is the production release pointer.
- On isolated local PostgreSQL, loaded the deployed API schema from `05a81ddb` and successfully migrated through `20261123210100` using `a23cfa95`. The Render deployment contract and health specs passed (17 examples).
- The six migrations add event series, multi-night passes, attendee questions and scanner settings. The series default change affects new series. The scoped-question migration widens the question-kind check constraint and installs separate partial unique indexes for legacy order responses and per-ticket responses before dropping the old unique index. Existing rows retain order-level behavior. Exercise old API writes against the migrated schema on staging, then smoke the new API and frontend. Keep new question kinds, per-ticket questions, and passes unused until the rollback window closes, or plan to fix forward for affected events. Old code does not understand all data the new features can write.
- Hosted staging smoke and rollback are pending. Use a separate service and Neon database in Stripe test mode. On the final candidate, cover listing, capped mixed free/paid checkout, hold expiry, ticket delivery/PDF, online/offline scanner sync, organizer statement, and test refund. Verify pre-existing order-level registration responses and door admissions survive upgrade. Rehearse the old API before and after migration. Capture the exact SHA and evidence with [Release Candidate Operations](RELEASE_CANDIDATE_OPERATIONS.md).
- Before production went live on these features, the release order was: Netlify publish lock, fast-forward `hafapass-staging`, Render deploy with `bin/release-migrate`, Netlify publish of the same commit, then unlock. Section 5 is the current version of those steps. If rollback is needed, re-publish the last-good Netlify deploy first, then roll back Render to the last-good API if implicated. Keep the migrated schema. Never replay a payment or reverse database migrations as part of a normal code rollback.
