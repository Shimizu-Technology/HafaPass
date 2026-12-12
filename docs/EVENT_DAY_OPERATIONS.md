# HåfaPass Event-Day Operations

This is the operating contract for Phase 6 admissions and door sales. It explains what the software guarantees, what event staff must do, and which external approvals still block production card-present sales.

The organizer supplies the event-day scanners, door lead and cash-table staff. HåfaPass provides the software, a setup session, team training, a [volunteer door kit](door-kit/VOLUNTEER_QUICK_GUIDE.md) ([printable scanner](door-kit/PRINT_SCANNER_CARD.md) and [box-office](door-kit/PRINT_BOX_OFFICE_CARD.md) cards) and an on-call contact. See [organizer onboarding](ORGANIZER_ONBOARDING.md) before configuring an event.

## Safety invariants

1. A scanner is authorized for one user, one organization, and one event, with an explicit expiration no later than 72 hours or 12 hours after the event.
2. A manifest is immutable, versioned, valid for no more than 24 hours, and signed with RSA-PSS/SHA-256. Production boot must supply `ADMISSION_MANIFEST_PRIVATE_KEY_PEM`; an ephemeral development key is not production-safe.
3. The browser verifies the payload digest, key identity, signature, event, and expiration before saving a manifest in IndexedDB. A changed signing key is rejected until the device is deliberately reset online.
4. The service worker never caches ticket-detail or authenticated attendee APIs. The offline manifest contains only ticket ID/code, attendee display name, ticket type, admission state, and a one-way credential hash.
5. Every device action has a durable UUID and monotonically increasing sequence. Server admission history is append-only; an undo creates a separately authorized reversal.
6. The first reconciled valid admission wins. A later admission for the same ticket is a visible conflict, including scans made on different devices while offline.
7. Cancelled, transferred, unfulfilled, disputed/payment-blocked, rotated, or otherwise revoked tickets never become valid merely because an old device submits them later.
8. Cash and confirmed card-present sales use the same order-item, inventory-hold, ticket, payment, fee, and settlement ledger as online checkout. Door allocation is a cap inside central inventory, not a separate inventory counter.
9. A card ticket is issued only after a provider response exactly confirms `SUCCESS`, the requested amount, the external payment ID, and a `CLOSED` card transaction. A timeout or malformed/mismatched response is `result_unknown`, holds inventory for investigation, and must never be entered as cash or charged again under a new key.

## Architecture and data flow

```mermaid
flowchart LR
  A["Authorized staff browser"] -->|"TLS + Clerk + event scope"| B["Register scanner device"]
  B --> C["Signed, versioned manifest"]
  C --> D["Verify RSA-PSS and store in IndexedDB"]
  D --> E["QR or manual lookup"]
  E --> F["Immediate local decision"]
  F --> G["Durable device queue"]
  G -->|"Connectivity restored"| H["Idempotent reconciliation"]
  H --> I["Append-only admission actions"]
  I --> J["Live counts and conflicts"]
```

The offline path does not call the public ticket endpoint. It hashes the scanned credential and looks it up in a verified local manifest, so cached feedback remains independent of network latency. Server reconciliation is still authoritative and can reject a locally accepted scan after a refund, transfer, credential rotation, payment block, device revocation, staff-expiration, or cross-device race.

## Before doors open

The named event-day lead must complete these steps while every device is online:

1. Confirm the event is published, schedule/timezone are correct, door allocations are intentional, and scanner/box-office staff have effective memberships and event assignments.
2. Register each physical browser from the Admissions control page. Give devices distinct operational names such as North Door 1, North Door 2, and Manager Desk.
3. On each device, select the event and confirm: green Online state, an effective device, manifest version, expected ticket count, future manifest expiration, zero unexpected queued scans, and a successful Sync now.
4. Test one dedicated test ticket on every camera/browser combination. Native `BarcodeDetector` is used where supported; the bundled ZXing reader is the fallback. Verify manual credential entry and attendee lookup.
5. Download and print the emergency door list. Store it with the event lead, not in a public area.
6. If accepting cash, prepare the cash-control process and staff sign-off. If accepting cards at the door, check the switch that matches your payment path:
   - **Stripe online door card sales (`online_door_card_enabled`):** Enable **Online door card sales** for the event in **Admin → Events → Launch reviews**. Confirm `live_money_proof_candidate` is `false` and `GET /api/v1/organizer/events/:id` returns `online_door_card_enabled: true` (Box office shows **Pay on buyer’s phone** and **Enter card on this device**). This switch is independent of `HAFAPASS_LAUNCH_CAPABILITIES` (`door_card`).
   - **Bank of Hawaii Clover hardware reader (`door_card` launch capability):** Confirm `launch_capabilities.door_card` is enabled and the UI says the Bank of Hawaii Clover account is `verified` and `payment_ready`; otherwise Clover reader sales must remain disabled. **These Clover checks apply only when the door uses a Clover reader.** An event that takes cards only through Stripe (**Pay on buyer’s phone**, **Enter card on this device**) skips them: the **Card at Door** button stays greyed out and the Stripe switch above is the only card setting to check.
7. Confirm alerts reach the platform owner's phone: Admin → Monitoring & alerts shows Stripe webhooks healthy and Sentry configured, and the scanner and box-office alert rules in [Monitoring setup](MONITORING_SETUP.md) have been tested. A scanner or box-office alert on event day means switch to the offline manifest and emergency list first, then diagnose.
8. Run the three-device conflict drill below. Do not open doors if signatures, device authorization, queue sync, counts, or the fallback list fail.

### Restricted-door device check

For any 18+ or 21+ ticket at the door, use a fixture ticket to check **every device**
before opening, including phones running an outgoing or rollback scanner. While
online, tap **Sync now** and scan the fixture. Confirm the displayed age matches
the ticket's current rule and appears before any configured door alert. On the
updated scanner, check the birth-date cutoff, the separate waiver and ticket-type
instructions, and the clock warning. Use automatic date and time, then sync again
if the warning appears. Clear the fixture's check-in with an authorized Undo.

If a device cannot refresh or shows **Age rules not loaded · check ID manually**,
the door lead checks photo ID against the current rule and the event service date.
Keep that procedure in use until the device is current. A recorded denial keeps
the guest outside. On a later scan, review the prior denial and make a fresh
decision. Undo preserves the original action and removes it from reusable ID proof.

If the rule tightens during an open service day, refresh every device online.
For the rest of that service day, outgoing and rollback scanners handle re-entry
online or the door lead checks photo ID manually on every offline re-entry,
including on phones that have refreshed their list. A UI rollback must keep
the API and saved-scan handling for typed ID actions. The updated scanner shows
**Re-entry · check ID** when fresh proof is required and **Re-entry · check
wristband** when earlier proof still covers the current rule.

### Same-day age rule tightening

If an organizer tightens a type's age rule (e.g., 18+ → 21+) while doors are open:

1. **All online devices** must refresh their manifest before the next scan. The editor shows a warning to refresh every device.
2. **Outgoing re-entry** requires the door lead to check photo ID manually on every re-entry for the remainder of the service day, including attendees who were admitted before the change.
3. **Offline devices** that have already downloaded a manifest with the old rule will show "Age rules not loaded · check ID manually" after their next sync attempt. The door lead must check ID manually until the device obtains the updated manifest.
4. Holders of the affected ticket types receive an age-change notice email.

## Three-device offline drill

Use three separate devices or isolated browser profiles and a test event with representative tickets:

1. Download the same current manifest to all three devices, then disable Wi-Fi/cellular service.
2. Device A scans valid ticket 1. Device B scans valid ticket 2. Device C scans ticket 1 again. Each device must provide immediate local feedback and show a queued count.
3. On one device, test an invalid credential. Test manifest entries representing cancelled, transferred, payment-blocked, and already-admitted tickets. None may display a valid admission.
4. Reconnect Device B, then C, then A. Sync each device. Exactly one action for ticket 1 must be accepted; the other must appear as a conflict. Ticket 2 must be accepted.
5. Confirm dashboard totals, per-device last-sync times, recent actions, and append-only audit history. An authorized manager may queue an Undo; the original admission must remain recorded.
6. Confirm all local queues reach zero. Download a fresh manifest so all devices share the reconciled ticket state.

Automated coverage exercises signed manifests, duplicate reconciliation, revoked credentials, authorization boundaries, and queue recovery. The isolated scale fixture and local HTTP measurements are engineering evidence; they do not establish physical ingress or Render/Neon/venue capacity. Agree on realistic gate volume and latency targets, then measure the complete journey on the intended phones and venue network before a pilot.

## Live door operation

- Keep the Admissions control page open and watch Online/Offline, queued count, manifest expiration, server-confirmed check-ins, eligible unadmitted tickets, issued unadmitted tickets, conflicts, rejected actions, and device last-sync. These totals are not occupancy or saleable inventory; disconnected gates have not yet contributed their queued entries.
- A green local result means the signed cached data permitted admission. If offline, it is explicitly provisional until reconciliation.
- An amber duplicate means the ticket was already queued/admitted on that device or the server found a prior admission. Escalate to the manager; do not wave the attendee through twice.
- A red result must not be overridden by changing the payment method or sharing another ticket. Use attendee lookup, order support, or the printed list under the event's documented exception policy.
- Manual attendee lookup returns no buyer email. It may admit only a ticket present and valid in the signed manifest.
- An online scanner makes a bounded fresh-list attempt for an unfamiliar QR before calling it invalid. If verification or connectivity fails, inspect that message and use **Sync now** after recovery. Repeated invalid scans do not trigger unlimited downloads. Quiet successful scans use the sync acknowledgement without downloading the whole list each time.
- Each result flashes the whole screen: green "Admitted" clears itself in under a second; red "Do not admit" and amber "Check ticket" stay until tapped, and the camera does not check another ticket until then. The reason stays in the result panel under the camera. A ticket the guest keeps holding in front of the camera after its result is ignored until it has been out of view for about five seconds; type the code under **Enter a ticket QR code** to check it again sooner. An online scan stays neutral ("Waiting for server confirmation") until the server answers, then flashes. Undo results never flash.
- The scanner plays a high tone for admit and two low beeps for a refusal or warning. Audio starts with the **Start camera** tap; use the **Sound** button to mute a device (the choice is remembered on that device). Rehearse with the venue noise and the phone's volume up; Android also vibrates.
- While the camera runs, the scanner asks the browser to keep the screen on. If the browser can't, the page says so; set Auto-Lock (iPhone) or Screen timeout (Android) to Never for the shift.
- Keep devices charged and sync before moving a device to another door. Never share one registered browser profile between staff accounts.

## Re-entry & offline exit scans

Use the scanner release checklist when changing the door client or API. [Scanner ID evidence rollout](SCANNER_ID_EVIDENCE_ROLLOUT.md)

Re-entry is **Off** by default so single-entry events see no extra door controls. When an organizer enables **Exit scan (in & out)** or **Cool-down (no exit staff)** on an event:

- **Service-day rollover**: Late-night events that cross midnight (for example 8:00 PM–2:00 AM) stay on one service day across midnight instead of resetting at 12:00 AM. Multi-day events roll over at 5:00 AM in the event's time zone so being inside on Day 1 never blocks Day 2 entry.
- **Per-day cutoff time**: A configured re-entry cutoff applies to each service day in the event's time zone. First-time arrivals are still admitted after the cutoff; only re-entries are blocked.
- **Offline exit scans**: An exit scanned on an **offline** device is queued on that phone and **keeps the ticket marked "inside" on the server (and at other gates) until the exit device reconnects and syncs**. Tell exit-lane volunteers to keep signal or sync regularly. If a guest exits at an offline lane and tries to re-enter at another gate before that exit syncs, the entry gate will show **Already inside**; a **Scanner lead** (or Owner / Manager / Box office) can verify the guest and use **Lead override** with a required reason, which is written to the audit log.
- **Offline conflicts**: If two offline gates admit the same ticket, sync resolves by earliest `occurred_at` (with server tiebreak) and flags the ticket for a Scanner lead to review and clear or override.
- **Admitted credentials (tickets inside)**: Live and peak occupancy counts track admitted tickets currently inside rather than verified unique people, so one person admitted on two separate tickets counts twice.
- **Do not turn re-entry Off mid-event** while guests are outside: guests who scanned out will no longer be able to scan back in.

## Recovering a retained offline journal

Sync queues before retiring access whenever possible. If staff or their device was already revoked, preserve the original browser/profile and journal; do not clear site data or admit those guests again.

1. The original account can use **Export saved scans for event …** to download its retained journal. Share it privately with the event manager. Export does not clear the source queue and is not proof that the server accepted it.
2. A current manager with scanning, staff-management, and attendee-management permissions opens **Manager: recover an offline journal** on that event. Independently compare entries with the physical gate log and staff handover. Client timestamps alone cannot prove entry.
3. Choose the original file, enter an explicit ISO-8601 window with timezone (Guam is `+10:00`), describe the evidence, and attest to the review. The end is exclusive. The window must be within the last 48 hours and at most 24 hours long. The supported file contains 1–500 admissions and is at most 2 MB; online scans and Undo requests need separate investigation.
4. Select **Recover reviewed admissions**. The server requires the known device's original downloaded manifest and lease, effective historical staff authority, pre-revocation times, and current ticket eligibility. Re-granting staff access does not fill an earlier authorization gap. Missing or contradictory history, unsupported changes, or unusable legacy lease evidence can require manual investigation; never invent replacement IDs or times.
5. Save the recovery receipt and investigate each conflict or rejection. An uncertain response is retried with the same original actions. The source journal stays retained, and recovery does not restore the revoked device or staff permission.

After normal sync returns an individual rejection, the scanner retains a notice
until staff acknowledge it. Managers can see the rejected action in **Recent
admissions**. Ask a manager to verify the ticket and physical door record before
recording entry with a currently authorized scanner. A rejected action already
has a final server receipt. Importing it through journal recovery cannot turn
that same action into an admission. Retained, unsynced journals can still use
the review workflow above.

Compatibility notes for historical and live authority boundaries:

- **Legacy ownership-transfer recovery limit**: Manager journal recovery replays `organization.ownership_transferred` audits against v1 manifest download snapshots (including legacy-format transfer audits that omitted `role`/`status`/`expires_at`), and replays enriched transfer audits on snapshot-less legacy downloads. However, if a legacy manifest download without a v1 `scan_authority` snapshot is followed by a legacy pre-enrichment `organization.ownership_transferred` audit for the incoming owner, reverse replay cannot prove the incoming owner's pre-transfer role; recovery fails closed and requires manual investigation.
- **Live scans and the rollout cutoff.** Online preview uses the server clock. Sync treats an online action within 60 seconds of server receipt as live and checks its manifest, lease, and grant at receipt. Offline actions and older online actions use their recorded time and must also clear the rollout cutoff. The scheduler, backfill, or first valid scanner sync sets the cutoff once to initialization time plus `HAFAPASS_SCAN_ACCESS_ROLLOUT_GRACE_SECONDS` (15 minutes by default). Deploy outside door hours. On Sidekiq, complete an online test sync after deploy and allow the full grace period before doors open. For offline admissions recorded before the cutoff, export the original journal before attempting normal sync and have a manager review and recover it. The backfill fills missing dates on currently effective rows from existing record timestamps without touching `updated_at`.
- **Continuity after volunteer access is restored.** An organization stamps `suspension_lifted_at` when it returns from suspended or archived to active. With the verification gate enabled, an organizer profile stamps it when moving from unverified, pending, rejected, or suspended to verified. With the gate disabled, it stamps on any transition out of suspended. An event stamps it when moving from archived or cancelled to draft, published, postponed, or completed. The event floor is saved with the lifecycle change after acquiring the organization and event locks. A volunteer scan must clear the latest of those three floors and the redemption's start. Event sales pauses, organizer seating sales pauses, and both policy-hold scopes preserve volunteer admission, so lifting them leaves the floor as it was.

Revoking a logical device ID does not sign out a physical phone. For a lost phone or stolen login, also revoke its Clerk session and remove every applicable organization membership or event assignment. A person who still has scanning authority can register another device ID. If a lost device cannot export its journal, retain the incident and physical gate evidence; do not claim the entries were recovered.

Scanner routes have separate bounded budgets for verified users and shared public IPs. Other dashboard traffic still uses the generic API budget. Rehearse all gates behind the actual venue NAT/proxy, including invalid credentials and reconnect bursts; a local middleware test does not establish that network's capacity.

## Door sales

Cash sales complete immediately and create a `door_cash` payment in the central ledger.

- **Sales location:** Before starting a shift, pick your location at the top of Box office (configured per event under Edit event → Box office sales locations, defaulting to `Door` with `Admits at door` enabled; added locations such as `Deal Depot` default to `Admits at door` OFF). The browser remembers your location on that device and stamps it on every cash and card door order.
- **Quick tender & taking cash:** Confirm the cart total, **take and count the buyer's cash**, and enter the tender using Quick tender (`Exact`, `$20`, `$50`, `$100`, or Custom amount) to check **Change due** (or **Amount short**). Tap **Process sale** and wait for the green **Sale complete!** confirmation/receipt before giving change and tickets or wristbands. If the sale fails, return the buyer's cash.
- **Sell and admit now:** Defaults ON only at admitting locations (such as `Door`) during the server-enforced admission window (from `doors_open_at`, or 4 hours before `starts_at` if unset, until `ends_at`, or 12 hours after `starts_at` when `ends_at` is unset — events longer than 12 hours must set an explicit end time so `Sell and admit now` stays open) for non-verification tickets. A multi-night pass admits only tonight's included night (all of its admissions for a family pass) when sold during that night's door window; future nights stay issued for their own doors. Off-site presale outlets (such as `Deal Depot`), sales before doors open, passes sold outside any included night's door window, tickets with a required waiver that isn't signed yet, and `door_check_mode: verify` tickets keep the toggle OFF so tickets stay `issued` for door scanning; the server refuses `admit_now: true` outside those rules with a clear message.
- **Shift handoff & lost-response recovery:** Any staff member with Box office permission for the event (Owner, Manager, Event manager, or Box office assignment) can open **Recent sales** to reopen, show QR, print, or resend an existing email on a recent door order's receipt — not only the original seller (per `docs/ROLE_MATRIX.md`, ordinary sellers see other sellers' recent sales and receipts without dollar amounts while owners/managers/finance see all amounts; setting a buyer/holder email on another seller's walk-in order that has no email yet is restricted to the original seller or roles with management permission). If a phone closes or loses signal mid-sale, tap **Check server status** on the pending sale banner (or enter the `box-office-…` reference key under **Recover a lost sale**). Recovery returns an explicit state (`completed`, `pending_payment`, `outcome_unknown`, `failed`, or `not_found`) plus the filtered receipt only: an active Stripe reservation awaiting payment returns `pending_payment`. An in-progress sale, a Clover sale whose terminal outcome is unconfirmed, or a released Stripe reservation whose provider outcome is unconfirmed returns `outcome_unknown`. Unresolved card sales keep their saved key and stay locked. Staff without access to the Stripe checkout should ask a manager to verify it before collecting another payment.
- **Drawer reconciliation:** Use **Drawer report** (in Box office or Event finances) with optional shift start/end timestamps interpreted in the event's named time zone (e.g., `Pacific/Guam`) over `[start, end)` so adjacent shifts never double-count boundary sales. Owners, managers, and finance see all sellers and locations; box-office sellers see their own drawer. The payout statement reads the settlement calculator and drawer report in one `REPEATABLE READ` snapshot and reconciles organizer-retained cash proceeds separately from buyer-net drawer cash and card collections.

### Two independent door-card controls

Do not conflate the two card flags:

| Control | Scope & where it lives | What it enables | Independence rule |
|---|---|---|---|
| `online_door_card_enabled` | Per-event boolean toggled in **Admin → Events → Launch reviews** (`PATCH /api/v1/admin/events/:id`) | Stripe Checkout without a reader: **Pay on buyer’s phone** (`door_card_link`) and **Enter card on this device** (`door_card_keyed`). Used for Copa door card sales and the **O1 Stripe door-card test**. | Independent of `HAFAPASS_LAUNCH_CAPABILITIES`. Works when `launch_capabilities.door_card` is `false`. Blocked when `live_money_proof_candidate` is `true`. |
| `door_card` | Deployment launch capability in `HAFAPASS_LAUNCH_CAPABILITIES` (exposed at `GET /api/v1/config` as `launch_capabilities.door_card`) | Bank of Hawaii **Clover** hardware card-reader path (`payment_method: "door_card"`, provider `boh_clover`, **Card at Door** button). | Independent of `online_door_card_enabled`. Keep `door_card` off until Clover merchant, terminal, and certification gates are complete; turning it off does not disable Stripe online door card sales. |

### Clover hardware card-reader sales (`door_card`)

Clover card-present sales use `payment_method: "door_card"` (gated by `launch_capabilities.door_card`) plus the verified `boh_clover` provider. The browser creates one idempotency key per sale and preserves it when the provider result is unknown. If the screen says “Do not charge the card again,” staff must:

1. Keep the order ID and terminal receipt/status.
2. Retry only from the same sale screen/idempotency key, or stop and escalate.
3. Compare HåfaPass, Clover, and the physical terminal before resolving the reconciliation case.
4. Never enter a compensating cash sale, create a second card request, or issue a ticket manually.

Bank of Hawaii markets Clover merchant services and Clover Station/Mini for businesses in Guam, making it the confirmed local provider path. Clover's REST Pay Display cloud connection is the hosted HåfaPass integration target; a local device-IP connection is not marked payment-ready by this deployment. Production still requires a signed merchant agreement, approved Clover app/REST Pay access, a provisioned device, OAuth/access credentials, provider sandbox certification, and a successful low-value live transaction. Sources: [Bank of Hawaii Clover merchant services](https://www.boh.com/business/merchant-services/clover), [Clover Station](https://www.boh.com/business/merchant-services/clover/station), [Clover Mini](https://www.boh.com/business/merchant-services/clover/mini), [Clover REST Pay introduction](https://docs.clover.com/dev/docs/rest-pay-intro), [Clover REST Pay payment flows](https://docs.clover.com/dev/docs/rest-pay-payment-flows), [Clover cloud connection request](https://docs.clover.com/dev/docs/build-a-cloud-connection-request).

Square is not a production alternative for this integration unless its contractual territory changes: its US payment terms limit service to the 50 states and District of Columbia, excluding Guam. Source: [Square Payment Terms](https://squareup.com/us/en/legal/general/payment).

Required production configuration:

- `ADMISSION_MANIFEST_PRIVATE_KEY_PEM`: stable RSA private key in encrypted secret storage.
- `CLOVER_REST_PAY_BASE_URL`: approved Clover REST Pay `/connect` base URL. Production code requires HTTPS on a Clover domain.
- `CLOVER_REST_PAY_ACCESS_TOKEN_ORGANIZATION_<id>`: encrypted OAuth/access token scoped to that HåfaPass organization (for example, organization 42 uses `CLOVER_REST_PAY_ACCESS_TOKEN_ORGANIZATION_42`). A global shared merchant token is intentionally unsupported. Never store the token in a card-present account row or return it to a browser.
- One admin-reviewed `CardPresentAccount` with Guam merchant approval evidence, merchant ID, device ID, and POS ID.

### Stripe Checkout without a reader (`online_door_card_enabled`)

An admin can enable **Online door card sales** (`online_door_card_enabled`) for an event under **Admin → Events → Launch reviews**. This per-event switch is separate from the `door_card` Clover launch capability (`launch_capabilities.door_card` stays `false` in general-admission deployments without affecting Stripe door card sales). Staff can choose **Pay on buyer’s phone** (`door_card_link`) to show a checkout QR, or **Enter card on this device** (`door_card_keyed`) to open a Stripe-hosted card form. To offer a payment link by email, enter the buyer’s email before preparing their phone checkout. Enter card details only in the Stripe-hosted form. Both methods use normal HåfaPass online service fees and the existing Stripe processing cost allocation. Staff-keyed cards have greater fraud risk than card-present payments. Stripe publishes an extra fee for manually entered cards where applicable. Radar and issuer authentication stay active. [Stripe pricing](https://stripe.com/pricing)

**`live_money_proof_candidate` rule and O1 Stripe door-card test verification:**

- Events flagged `live_money_proof_candidate: true` (the hidden Gate H `[LIVE MONEY TEST]` single-ticket, ≤ $5 proof event) cannot use online door card sales. The API rejects enabling `online_door_card_enabled` on a proof candidate (and rejects marking an event with `online_door_card_enabled: true` as a proof candidate), and both organizer and admin event payloads report `online_door_card_enabled: false` whenever `live_money_proof_candidate?` is `true`.
- Live organizer events (such as Copa) cannot accidentally become proof candidates: `live_money_proof_candidate` defaults to `false`, can only be changed by a platform admin while the event is still an order-free `draft`, and publishing a proof candidate is blocked unless it satisfies the single-ticket ≤ $5 `[LIVE MONEY TEST]` rules.
- When running the **O1 Stripe door-card test** (or preparing Copa), **do not flag the event as a hidden proof candidate**. Use a normal published event (`live_money_proof_candidate: false`), enable **Online door card sales** under **Admin → Events → Launch reviews**, and confirm `GET /api/v1/organizer/events/:id` returns `"online_door_card_enabled": true` and `"live_money_proof_candidate": false` before testing **Pay on buyer’s phone** and **Enter card on this device** in Box office.

A sale reserves the cart for 35 minutes, including any assigned seats and pass-night capacity. The same reservation counts against online and door inventory. Stripe Checkout requires at least 30 minutes for a configured session expiry. Cancel abandoned sales promptly to release inventory early. The sale resumes on reload in the same browser tab and organization. Use **Open card checkouts** to recover a lost tab or show or email a recent paid receipt. Sellers see their own sales and event managers and owners can assist across sellers. If payment is uncertain or the reservation expires, choose **Check payment status**. If you see **Paid — waiting for confirmation**, wait for the signed confirmation and keep the original sale open. A matching hosted checkout can also bring you back to the original sale before opening another Stripe Session. Only **Paid — tickets ready** confirms that the signed Stripe payment reached HåfaPass and it issued tickets. A decline can be retried on the same Checkout Session. A delayed confirmation for an expired general-admission reservation issues tickets if the original tier, door allocation and event or pass-night capacity still have room. If that inventory is gone, the event has ended or the purchased pass has no remaining nights, the checkout was cancelled, or a reserved seat has been released, the existing automatic refund and reconciliation path keeps the buyer whole. [Stripe Checkout expiry](https://docs.stripe.com/api/checkout/sessions/create) [Stripe cancellation](https://docs.stripe.com/api/checkout/sessions/expire)

Before enabling an event, confirm the correct Stripe account and mode are configured for HåfaPass. Add `checkout.session.expired` to the existing Stripe webhook in test mode and in the production mode intended for the event. Keep the current PaymentIntent, refund, dispute, and Radar events enabled. Verify the Checkout payment page and refunds with test-mode fixtures before enabling a live event. The two new reporting methods are **Phone checkout** and **Staff-keyed checkout**. Their payments settle through Stripe. Only cash retained by the organizer is subtracted from platform payout custody.

## Outage and fallback decisions

| Condition | Door action |
|---|---|
| API/network unavailable, valid unexpired manifest | Continue local scanning; monitor queue and reconnect deliberately. |
| Manifest expired or signature/key validation fails | Stop electronic admission; reconnect. Use the printed list only under the event lead's exception log. |
| Device authorization expired/revoked | Stop using that registration. Preserve queued scans; use the bounded manager journal-recovery procedure when its evidence qualifies. Recovery does not restore scanning permission. |
| Queue will not sync | Preserve the browser/profile, stop clearing site data, record device/event/time, and escalate. Other devices may continue. |
| Repeated conflicts | Check device sync/order, isolate the affected lane, and use attendee lookup or manager desk. |
| Clover result unknown | Do not retry with a new key and do not issue tickets. Reconcile provider and HåfaPass records. |
| Clover unavailable before a sale | Accept approved cash only, or stop door sales. Never label an unconfirmed transaction as card. |
| All electronics unavailable | Use the timestamped printed list and a numbered paper exception log; back-enter/reconcile admissions after recovery without rewriting history. |

## Closeout and data retention

1. Reconnect every scanner, sync until each queue is zero, and download the final dashboard/door totals.
2. Resolve conflicts, rejections, unknown card results, cash variance, and open reconciliation exceptions before settlement finalization.
3. Revoke devices that will not be reused. Do not clear browser storage until the server proves its queue was received.
4. Preserve append-only admission and payment audit records under the current retention and legal-hold policy. Confirm each queue was received or its retained recovery evidence was reviewed before any cleanup. **Reset trusted device** requires online access and an empty queue; it is not a way to discard unresolved scans. Record any retained original journal, receipt, incident, and cleanup owner. A lost device requires immediate session and applicable grant revocation as described above.
5. Record any printed-list exceptions, device failures, network outage, card ambiguity, and attendee-impacting decision in the incident log.

## Release checklist

Record the actual physical rehearsal and its named operator. The [Gate G evidence form](GATE_G_EVENT_DAY_REHEARSAL_EVIDENCE.md) can hold that record when used by the current launch plan; optional historical forms do not establish readiness. Automated coverage does not satisfy the physical rehearsal, and application policy records do not establish independent provider permission.

- [ ] Stable signing key configured, backed up, and rotation procedure tested.
- [ ] Three real devices pass the offline drill with the production candidate.
- [ ] Agreed realistic volume and latency targets pass through the complete gate journey on the intended devices and pilot network.
- [ ] Named event lead, technical escalation owner, spare devices/batteries, and venue-network fallback assigned.
- [ ] Emergency list printed immediately before doors and handled as restricted attendee data.
- [ ] Cash handling/variance procedure approved.
- [ ] **Only if the door uses a Clover reader:** BOH/Clover merchant, app, device, OAuth, sandbox certification, and live transaction gates complete. Otherwise leave the Clover `door_card` capability disabled and skip this item; Stripe pay-link and keyed card sales (**Pay on buyer’s phone**, **Enter card on this device**) use the separate per-event `online_door_card_enabled` switch, checked in step 6 of **Before doors open**.
- [ ] Reconciliation queue is empty before settlement closeout.


## Reserve a retail allotment for Deal Depot

1. In the event editor, add Deal Depot as a box office sales location. Leave admission at that location off for a retail counter that sells tickets before customers arrive at the venue.
2. Open Ticket types, then Holds. Choose **Create hold**, select the general-admission ticket type, choose **Box office**, and select **Deal Depot** as the location. Enter the number of tickets to set aside. A hold with no location is shared by every box office.
3. In Box office, select Deal Depot and check the remaining held count. Sales at Deal Depot use that location's hold first, then any shared box office hold, then inventory available for general sale. Online checkout uses general inventory only.
4. Use **Release tickets** to put unused inventory back on sale. An optional auto-release time uses the event's time zone and is checked every minute. Pending payments and tickets assigned to guests stay reserved. If a pending payment expires later, the next sweep releases those tickets from a due hold. Releases also trigger the usual waitlist notifications.

The existing door allocation setting caps total box office sales and pending sales for the ticket type across all locations. It still applies to sales from holds. Leave it blank if you want a location hold to set aside inventory without imposing an additional sales cap.

Before renaming or removing a sales location, move its active holds to another location or release their unused tickets. Pending payments and guest assignments must settle before a hold can be fully released. Use **Delete hold** for a hold with no issued tickets, checkout draws, or guest list entries. Deletion returns its remaining inventory to general sale and is recorded in the activity log.

If a refund, cancellation, or voided comp releases an issued ticket, it goes back to general sale. An admitted ticket kept in inventory after a refund still counts as issued.

The event analytics Holds section shows each hold's total, issued, returned, net issued, released, and remaining quantities. Net issued is the issued count minus returns. The Sales by Price Window CSV adds a row per hold for organizers who manage inventory. In the attendee sales CSV, select the hold columns to include these summaries. The rows show current hold balances outside the order status and payment-channel filters. The series report counts held admission spots on each affected event, including the nights covered by a held pass.
