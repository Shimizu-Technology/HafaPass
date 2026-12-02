# Offline cash at the box office

## Prepare each door device

1. Set up a sales location with **Sell and admit now** enabled. In the event's
   inventory, create a named **Box office** hold for that location and ticket
   type. Make a hold for each eligible ticket type. Staff preparing a device
   can claim up to the remaining quantity for their selected location.
2. Sign in on the device as the cashier assigned to the event. In **Box office**,
   select the location, choose **Prepare this device**, enter the quantities and
   download the allotment. Repeat for each device. Their packs share the location
   hold, so each download reduces what other devices and online sellers can draw.
3. Open the box-office page before the shift. A pack works from the door
   admission window until its close, for at most 48 hours after issue.
   Offline cash supports fixed-price general admission. Assigned seating,
   passes, tiered prices and tickets requiring door verification use online
   checkout. Walk-up sell-and-admit has the existing waiver gap.

## Sell, sync and hand off the drawer

- The page switches to offline cash when the browser loses connectivity.
  **Use offline cash** also works when the browser reports a connection but
  the API is unreachable. Card sales require a connection.
- Use quick tender, then tap **Sell and admit**. Admit the buyer after the
  screen confirms the sale and shows change. The device keeps the sale and
  remaining allotment in its browser journal. Keep the same browser profile
  and staff account. Clearing site data discards the local journal. The installed app can reopen
  box office offline using the saved staff binding and pack. Reconnect and
  reload to sign in and sync.
- If an online cash sell-and-admit times out, use the offline recovery action
  for that same cash payment if its cart fits the pack at the same price. If it
  cannot be saved against the pack, use online recovery before taking a second
  payment.
- On reconnect, the device uploads saved sales in order. **Sync saved sales**
  retries the queue. Buyers who want an email receipt can request one once the
  synced sale appears in **Recent sales**.
- The drawer report warns about any device with an unclosed pack, because an
  offline queue's exact size is only visible on that device. Reconnect each
  device, check that its unsynced count is zero, and choose **End offline shift**
  before handing off cash. Ending the shift returns unused allotment to the
  location hold. Expiry stops new offline sales and preserves the reservation
  until the device confirms its journal.
- A permanent server refusal moves to **Needs attention** so younger sales can
  sync. Export the flagged journal and record those sales by hand. Then confirm
  **Recorded by hand** for each entry on the original device. Unresolved entries
  count toward pending cash and block shift close. When the server confirms
  that a pack is voided or closed, the device archives its resolved entries
  and synced sales once the journal is clear. The cashier can then prepare a
  new pack.
- Owners, managers and assigned event managers can void an open pack from
  the drawer with a reason after losing a device or reconciling an attention
  list. Void releases the unused reservation. A device can still sync its
  valid sales after void, and those sales are flagged for review. A still-offline
  device can sell until expiry. A device that receives a void acknowledgement
  can upload its journal and stops accepting cash against that pack.
- Avoid releasing or reducing a hold until all its packs are closed. An
  accepted sale still syncs if a manual change removed its reservation. Review
  any over-allotment flag in the drawer report and the activity log.

Removing an event assignment or revoking staff access prevents the next pack
download. A device already offline can continue until its signed pack expires.
The original signed-in seller can upload an in-window sale after expiry or
access revocation. Keep the pack and journal on the original device until sync
completes. If a sale syncs after cancellation, review its drawer flag and
reconcile any cash refund after the cancellation run.

Run the additive migrations and update the API before publishing the frontend,
so every running checkout can see the offline reservation fences.
