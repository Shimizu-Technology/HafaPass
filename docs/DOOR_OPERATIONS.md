# Door operations for door-heavy events

For events that sell most tickets at the door. Copa de Marianas at the UOG Calvo Field House sells about 80% at the door. Read this with [EVENT_DAY_OPERATIONS.md](EVENT_DAY_OPERATIONS.md) and the [volunteer door guide](VOLUNTEER_DOOR_GUIDE.md).

## Phones per role

| Role | Phone setup | What they do |
| --- | --- | --- |
| Cash seller | Box office, location **Door**, **Sell and admit now** on | Takes cash, sells and admits in one step. A $0 under-5 ticket needs no payment step. |
| Card seller | Box office, card link (buyer's phone) or keyed card | Sends a Stripe payment link as a QR on the buyer's phone, or keys the card. Tickets issue when the payment completes. |
| Scanner | Door Scanner, assigned as Door scanner | Scans pre-sold and online tickets, and pass admissions. |
| Line helper | Printed **Buy here** sign, or the sign on a phone screen | Points people in line to buy on their own phone, then join the scan line. |

Give each seller their own login. The drawer report, "Undo last sale" and the end-of-night summary all go by seller.

Throughput per phone (sales per minute, scans per minute) and how many of each role a gate needs: **TBD**. Fill in from the door drill.

## Ticket types for adult, child, under-5, 1-day and 2-day

- **Adult and Child:** two ticket types with their own prices.
- **Under 5:** a $0 ticket type. It sells and admits at the box office with no payment step and counts as a ticket in the drawer report and the summary.
- **Door-only prices:** set the ticket type's visibility to **Hidden**. Box office staff can sell hidden types without a code; buyers online can't see or buy them. To let people in line buy a door price on their own phone, create an access code for that type and choose it on the **Buy here** sign (Door kit). The sign lists only active access codes that aren't single-use batches.
- **1-day tickets:** a ticket type on each day's event.
- **2-day pass:** a multi-night pass ticket type on its own pass event that includes both days. A day event can't sell the pass, so the door sells it from the pass event's box office. **Sell and admit now** admits tonight's admission (every admission on a family pass) when the sale happens during an included night's door window and the seller can scan that night. Day 2's admission stays unused and scans on day 2. If tonight's night or the pass needs a signed waiver that isn't signed yet, or the ticket type uses door verification, the toggle stays off: sell the pass, then scan it to verify at the door.

## When the signal drops

- **Scanners keep working offline** for up to 24 hours on the list they last downloaded, and sync when they reconnect.
- **Cash sales offline:** prepare the cash phone for offline sales before doors open, and end its offline shift after syncing. Read the setup box below first: offline cash covers only some tickets.
- Card links and keyed cards need a connection. Point card buyers to the **Buy here** sign when their own phone has signal.

### Offline cash setup (read before event day)

Full steps are in [Offline cash at the box office](BOX_OFFICE_OFFLINE_CASH.md). The limits that catch people out:

| Rule | What it means at the door |
| --- | --- |
| **Fixed-price general admission only** | Not for passes, assigned seating, tiered (quantity) prices or ticket types that use door verification. The type must be on sale, and a type with a door allocation can't go above what's left of it. Sell those online. |
| **A named hold first** | An Owner, Manager or Event manager creates a **Box office** hold for the location and each ticket type the phone will sell (**Ticket types**, **Holds**, **Create hold**). With no hold, **Prepare this device** says to ask your event manager to set one. The location must also have **Admits at door** on, and the event must be published. |
| **Prepare while online, inside the 48-hour window** | The seller needs box office and scanner access for the event. A pack opens when the door admission window opens (or right away if that has passed) and ends when the window closes or 48 hours after the download, whichever is first. A pack can't be prepared if the door window opens more than 48 hours away. So prepare each phone at the venue on event day, shortly before doors. A pack prepared earlier can expire before the night is over. |
| **Prepare each phone yourself** | In Box office, pick the location, tap **Prepare this device**, enter the quantities and tap **Download allotment**. Phones draw from the same location hold, so each download leaves less for the others. Up to 100 tickets per sale. |
| **No undo for offline sales** | **Undo last sale** doesn't work on a sale recorded offline, or after **End offline shift**. A refund needs an Owner or Finance login, once the sale has synced. Check the order before you sell. |
| **The waiver gap** | Online, **Sell and admit now** stays off for a ticket that needs a waiver that isn't signed yet: you sell, then scan the ticket to check the waiver at the door. An offline sale doesn't make that check, so the buyer is admitted without the waiver being verified. If a required waiver covers the ticket type, don't sell it from an offline pack. Send those buyers to a phone with signal. |
| **Keep the phone and account** | Same browser, same signed-in seller. Clearing site data erases the saved sales. Reconnect, tap **Sync saved sales** and wait for zero unsynced sales, then tap **End offline shift** before handing over the drawer. |

## Fixing a mistake at the box office

**Undo last sale** (Box office, in the **Last cash sale** panel above **Recent sales**; it shows for 5 minutes after your sale, and you confirm with **Yes, undo sale**) voids the seller's own most recent cash sale for 5 minutes, for example a wrong ticket type or count. It reverses the sale's admission, returns the tickets to sale and records the cash handed back in the drawer report. It isn't available after a ticket from the sale has been scanned again, after any refund, for an older sale, for a sale recorded offline, once the seller's event assignment was removed, expired or changed after the sale, or after the seller ended their offline shift at that location. Then an **Owner or Finance** login refunds the sale under **Refunds**. Managers, Event managers and Box office staff can't issue refunds, so name that login and its phone number before doors open. Send any sale with a pass to that login for refund.

Only the phone whose undo went through says **Hand back $X**. If the phone loses signal while undoing, it keeps the sale on screen with **Check**. If **Check** (or a second tap) says the sale was already undone, by whom and when, confirm the cash was handed back before giving any more. An offline device that later uploads a sale that was undone puts it on its attention list instead of counting it.

## End-of-night closeout

1. Each seller counts their drawer against **Cash** by seller in the **Drawer report** (bottom of Box office), or **Cash expected** by seller in the end-of-night summary.
2. Count each location's cash against **Cash expected by location**.
3. Open **End-of-night summary** (event → Reports). Check that it says it matches the drawer report and payout statement. If it doesn't, stop and contact HåfaPass support before closing out.
4. Print it or download the CSV for the organizer's records. It shows tickets by channel and type, check-ins, refunds and undone sales, the money the organizer already holds (door cash and card sales on their own terminal), and the online and link card money HåfaPass holds until the payout.
