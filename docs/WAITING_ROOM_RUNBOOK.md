# Checkout waiting room

## Before the on-sale

- **On-sale lead:** ___ (decision owner and primary contact for rate changes and disabling the room).
- Use the waiting room when many buyers are expected at once, such as a Copa ticket drop. A platform admin can turn it on under **Admin → Events → Checkout waiting room**. Enable it before tickets go on sale so buyers can line up ahead of opening.
- Decide the return grace vs when the room opens: open the room ~30 min before the on-sale or raise `HAFAPASS_WAITING_ROOM_RETURN_GRACE_SECONDS` so early arrivals who lock their phones do not lose their place before tickets go on sale.
- Start Copa at **3 admissions per second**. Verify the environment settings before enabling the room:
  - `HAFAPASS_WAITING_ROOM_LIVE_ENTRIES_PER_IP` — default **1,000** live entries per network per room.
  - `RACK_ATTACK_WAITING_ROOM_JOINS_PER_IP_10M` — default **3,000** join requests per IP per 10 minutes. The extra join capacity covers retries and churn behind shared carrier IPs.
  - `HAFAPASS_WAITING_ROOM_RETURN_GRACE_SECONDS` — default **900** seconds (15 minutes; minimum 60 seconds). Absent buyers who return within this window keep their FIFO place; entries unseen past this window are retired automatically and must rejoin.
- Changing any `HAFAPASS_WAITING_ROOM_*` or `RACK_ATTACK_WAITING_ROOM_*` environment variable requires an **API restart or redeploy** to take effect. Set and verify them ahead of the on-sale rather than redeploying mid-sale. Changing the admission rate in **Admin → Events → Checkout waiting room** takes effect immediately with no restart.
- Box-office sellers must be **assigned to the event** to bypass the waiting room — organization membership alone does not bypass it. Confirm every seller has an active event assignment before enabling the room.
- Confirm Render's pre-deploy migrate step runs before new code boots so waiting-room schema changes are applied before the new API starts. Deploy the frontend before enabling the room. Keep the room off until the API and frontend releases are live and verified. Don’t toggle the room during a deploy or run payouts during an on-sale.

## During the on-sale

- In the event’s waiting-room dialog, watch **Waiting**, **Admitted**, and **Completed**. Waiting counts buyers seen in the past minute. Admitted includes buyers with a current admission or a pending checkout, and Completed counts finished orders tied to admissions. Abandoned entries unseen past `HAFAPASS_WAITING_ROOM_RETURN_GRACE_SECONDS` are retired automatically so they do not block active buyers’ counts or issuance.
- Watch the API logs for HTTP 429s, `waiting_room_network_limit`, and `[Rack::Attack] Throttled`. Group the limit events by `limit` to distinguish live-entry caps, join throttles, and status-poll throttles. Check checkout latency, 5xx error rate, and `checkout_busy` responses before adjusting the admission rate. Settings changes appear in the audit log as `event.checkout_waiting_room_updated`.
- If checkout comes under pressure, step the admission rate down in stages (for example **3/s → 2/s → 1/s**) and watch the error rate, checkout latency, and `checkout_busy` responses after each step.
- Before turning the room off mid-sale, step the rate conservatively if there is any checkout pressure (for example **3/s → 2/s → 1/s**, watching the error rate) and let **Waiting** drain while checkout is healthy. Turning the room off opens checkout to everyone at once. In the dialog, clear **Turn on the waiting room** and save. Buyers leave the queue on their next successful status check and return to checkout or ticket selection. Existing orders and valid holds continue on their usual timers. Turning the room back on starts a new line.

## Hosted rehearsal (pre-on-sale step)

Local PostgreSQL benchmarks (`load_tests/waiting_room_position_bench.rb`) validate query plans, HOT updates, issuer pass time, and stale-entry sweep time, but they do not replace the hosted run. Complete the hosted rehearsal on staging as a **required pre-on-sale step** before enabling the waiting room for a live event:

- [ ] Run the hosted staging load/rehearsal check on Render + Neon (real network latency, PgBouncer pooler, Cloudflare IP forwarding, and live worker concurrency) and record the results before the on-sale.

- [ ] From an IPv4 connection on the public Cloudflare path, confirm the production `rack_attack_client_ip_source` log reports `cf_connecting_ip: "matches"`. Use the request’s source detail on the token-protected readiness endpoint if the process already logged its first request.
- [ ] On real iOS and Android devices, lock the screen for two minutes and return. Confirm the page checks immediately and restores the same place relative to buyers still waiting. Repeat after the 15-minute default grace window and confirm the page explains how to rejoin.
- [ ] Queue several phones that share a carrier IP. Confirm they can join and refresh, and that a 429 shows the network-limit message with a countdown and automatic retry.
- [ ] Have an event-assigned box-office seller reserve and sell a seat with the room on. Confirm an ordinary buyer (and an unassigned organization member) still needs admission.
