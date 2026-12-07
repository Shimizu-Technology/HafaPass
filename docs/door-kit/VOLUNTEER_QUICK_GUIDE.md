# Copa de Marianas 2027 — Volunteer Door Kit

**Saturday, January 30, 2027 · UOG Calvo Field House (Mangilao)**  
**Spectator tickets:** Child **$12** · Adult **$17** · **Under 5 free** *(Child / Under 5 age: ask the Door lead, don't guess.)*

> **Notice:** **Screenshots are from the Nov 24 builds — refresh before printing.** *(See [Screenshot Sources](#screenshot-sources-and-deeper-runbooks) for which build each screen comes from.)* Sections for **Undo last sale**, offline cash, the **Buy here** sign, the **Drawer report** and the **End-of-night summary** have no screenshots yet. Their button names were checked against the app code on Dec 7, 2026.  
> **Demo data · all names fictional.** Screenshots come from fictional preview events (*Isla Demo Open 2027 (demo)*, *Tumon Bay Acoustic Sessions (demo)*, and *FD Alumni Basketball (demo)*). Prices, counts, emails, and attendee names shown on screen are not real.

## Jump to your role

- [Escalation Contacts](#escalation-contacts)
- [Pre-Doors Checklist](#pre-doors-checklist)
- [Role 1: Door Scanner (Phone Guide)](#role-1-door-scanner)
- [Re-entry or Hand-Stamp Rule — Choose One Before Event Day](#re-entry-or-hand-stamp-rule-choose-one-before-event-day)
- [Role 2: Box Office (Cash & Card Sales)](#role-2-box-office)
- [Refreshing the Saved Ticket List](#refreshing-the-saved-ticket-list)
- [Backup Attendee List & Paper Fallback](#backup-attendee-list-and-paper-fallback)
- [End-of-Night Checklist](#end-of-night-checklist)
- [Print-Friendly One-Sheet Role Cards](#print-friendly-role-cards)
- [Screenshot Sources & Deeper Runbooks](#screenshot-sources-and-deeper-runbooks)

---

## Escalation Contacts

Fill in before doors open. Keep attendee details off public chats.

| Role | Name & Phone | When to call |
| --- | --- | --- |
| **Door lead** | `[Door lead name / phone]` | Duplicate scans, re-entry overrides, age questions, refunds/transfers (refunds need an **Owner or Finance** login), cash questions, paper fallback |
| **Backup lead** | `[Backup door lead / phone]` | When the Door lead is busy at another gate |
| **HåfaPass on-call** | `[HåfaPass on-call]` | App outage, sync stuck, expired ticket list, card payment stuck waiting for confirmation |
| **Venue contact** | `[Venue contact]` | UOG Calvo Field House doors, power, Wi-Fi, crowd flow, parking |
| **Medical / Security** | `[Medical]` | Any injury, fainting, heat, or safety incident (call 911 first for emergencies) |

---

## Pre-Doors Checklist

*Takes about 10 minutes. Finish **15–30 minutes before doors open**.*

- [ ] **Charge your phone:** 100% charged with a battery pack or cable ready.
- [ ] **Turn up screen and sound:** High brightness and volume up so you hear scan beeps.
- [ ] **Keep the screen awake:** Set iPhone **Auto-Lock** or Android **Screen timeout** to **Never** for your shift.
- [ ] **Sign in on your own phone:** Scan the **Volunteer scanner QR code** at the door briefing (or tap the volunteer scanner link in Safari on iPhone / Chrome on Android), sign in or create an account with Google or email, and you will land directly on **Check-in** for Copa de Marianas. Never share one login between volunteers. Your scanner access is for this event only and ends automatically after the event.
- [ ] **Check your scanner:** Open **Scanner** (the screen title says **Check-in**), choose **Copa de Marianas**, and check that you see **Online**, **Waiting to sync: 0**, and **Ticket list ready · N tickets** with a future Guam expiry time.
- [ ] **Download the latest list:** Tap **Sync now** once while online (15–30 minutes before doors open).
- [ ] **Run one test scan:** Tap **Start camera**, allow camera permission, scan one test QR, and try typing a code under **Enter a ticket QR code**.
- [ ] **Confirm today's re-entry rule:** Make sure everyone knows whether today is **Option A (Exit scan)** or **Option B (Hand stamp)**.
- [ ] **Check the box office:** Count the starting cash float with the Door lead, check small bills, confirm whether pay-by-card options are turned on, and check printer paper/battery if printing tickets.
- [ ] **Offline cash and the sign:** If the Door lead says offline cash is on today, tap **Prepare this device** on each cash phone while online ([how](#if-the-signal-drops-offline-cash)). Print the **Buy here** sign or have it ready on a phone ([how](#the-buy-here-sign)).
- [ ] **Name the refund login:** Write the **Owner or Finance** person (and phone) who can issue refunds under **Escalation Contacts**. A Manager, Event manager or Box office login can't.
- [ ] **Check the Manager Desk backup:** Confirm the backup attendee CSV (on the organizer's laptop) and printed door list plus numbered exception log are ready and kept private.

---

## Role 1: Door Scanner

### Step 1: Open Check-in and start the camera

1. Scan the organizer's **Volunteer scanner QR code** (or tap your volunteer scanner link) in Safari or Chrome and sign in with **your own** Google or email account. You will land straight on **Check-in** with **Copa de Marianas** selected. *(If you were invited by email instead, accept your email invite and open **Scanner** from the menu.)*
2. Under **Event to scan**, confirm **Copa de Marianas** is selected.
3. Confirm you see **Online**, **List updated just now** (under Online), **Waiting to sync: 0**, and **Ticket list ready · N tickets**.
4. Tap **Start camera** and allow camera access.
5. Leave **Sound** turned on.

![Check-in screen in single-entry mode showing Online, Waiting to sync 0, Sync now, Ticket list ready, Start camera, and Sound. Demo data, all names fictional.](img/01-scanner-ready-390.png)  
*Ready to scan on the Check-in screen (single-entry mode). Demo data · all names fictional.*

### Step 2: Scan a ticket and read the color

Point the camera at the guest's QR code (phone screen, screenshot, or printed ticket). The whole screen flashes with the result:

| Color | What it means | What you do |
| --- | --- | --- |
| **Green — Admitted** | Valid ticket. Clears in about 1 second. | Welcome **one person** in. Stamp their wrist/hand now *(Option B only)*. |
| **Blue — Exited** | Guest scanned out *(Option A only)*. Clears in about 1 second. | Let them step out. They can scan back in later. |
| **Amber — Check ticket** | Already scanned, already inside, or waiting to re-enter. Stays until tapped. | **Do not wave them in.** Tap to dismiss, read the reason under the camera, and send them to the **Door lead**. |
| **Amber — Can’t verify on this phone** | The QR is not on this phone’s saved ticket list, and the phone could not get a newer list (offline or weak signal). The ticket may have been bought after your list was updated, **or it may be for another event or day: offline, the phone can’t tell which.** Stays until tapped. | **Do not admit yet, and do not tell the guest the ticket is fake.** Send them to the **help table** (Manager Desk), or reconnect and scan again. |
| **Red — Do not admit** | **Invalid ticket**: the phone was online, re-checked the newest list just now, and the QR still isn't on it (this includes a ticket for another event or day). Also cancelled, refunded, transferred, re-entry limit reached, or **Old ticket code** (a screenshot of a code the buyer has since replaced). Stays until tapped. | **Do not admit.** Tap to dismiss, read the reason, try **Find an attendee**, or send them to the **Door lead**. |

#### Green: Admitted

![Green full-screen Admitted overlay showing ticket tier and fictional attendee name Linnea Ostrova. Demo data, all names fictional.](img/02-scanner-admitted-390.png)  
*Valid admission. Demo data · all names fictional.*

#### Amber: Already used (single-entry mode)

![Amber full-screen Check ticket overlay with Tap to continue prompt. Demo data, all names fictional.](img/03-scanner-already-used-390.png)  
*Already scanned in single-entry mode. Tap to dismiss, read the reason under the camera, and send the guest to the Door lead. Demo data · all names fictional.*

#### Red: Invalid ticket (not found, wrong event / day), or cancelled

![Red full-screen Do not admit overlay with Tap to continue prompt. Demo data, all names fictional.](img/04-scanner-invalid-not-found-390.png)  
*QR not in this event's ticket list (including wrong day/event, after a fresh online check), or cancelled/refunded. Tap to dismiss and try **Find an attendee** or ask the Door lead. Demo data · all names fictional.*

#### Amber: Can’t verify on this phone

Each phone keeps a saved copy of the ticket list. A ticket bought after your phone last updated that list is not on it, and an offline phone cannot check it. Instead of red, the phone shows amber **Can’t verify on this phone** with how old your list is (for example **List updated 12 min ago**).

1. **Do not admit yet.** The ticket may be real, so do not tell the guest it is invalid.
2. Tap to dismiss, then try **Find an attendee** by the guest's name. If they are on your saved list, admit from there.
3. If they are not on the list, send them to the **help table** (Manager Desk). The Door lead can check the ticket on a connected device or the backup list.
4. If your phone gets signal again, scan the ticket again. The phone downloads the newest list first, and a ticket that is still not on it shows red.

#### Ticket for the wrong event or day (red online, amber offline)

A QR from another event or day is simply not on this event's list. What you see depends on whether the phone can check a fresh list:

| Phone state | What the scanner shows | What you do |
| --- | --- | --- |
| **Online** | **Checking the latest ticket list** (hold the guest), then red **Invalid ticket**: *This QR code is not in the verified ticket list for this event.* | **Do not admit.** Check the date and event on their ticket. Try **Find an attendee**, or send them to the **Door lead**. |
| **Offline** or weak signal (the fresh check can't finish) | Amber **Can’t verify on this phone**. The phone can't tell a wrong-event ticket from one bought after your list updated. | **Do not admit yet**, and don't say it's fake. Send them to the **help table**, or reconnect and rescan. |
| **Online, but the list check is paused** (another unknown code was checked in the last 5 seconds or so, or the last check failed) | Amber **Ticket not verified yet**: *Ticket-list refresh is paused briefly. Wait a few seconds and retry, or use Sync now. Do not admit until verified.* | Wait a few seconds, **scan again**, or tap **Sync now**. Don't admit until it shows green or red. |

Amber and red both mean **don't admit**. Only the red **Invalid ticket** is a firm answer, and only after a fresh online check.

#### Offline mode (weak gym signal)

If Wi-Fi or cell service drops, keep scanning. Your phone checks the saved ticket list and holds each scan in **Waiting to sync** until signal returns. Tickets bought after your list was last updated show amber **Can’t verify on this phone** (see above).

![Check-in screen in Offline mode showing Waiting to sync 1 and amber notices to keep scans on this device and sync when connected. Demo data, all names fictional.](img/05-scanner-offline-390.png)  
*Offline mode with 1 scan saved on the phone. Do **not** sign out or clear browser data; tap **Sync now** once Online returns. Demo data · all names fictional.*

#### Guest has no working QR? Use Find an attendee

1. Tap **Find attendee** (or scroll down to **Find an attendee**).
2. Type the guest's name or ticket number (`HP-T...`).
3. Tap **Search**. *(Email addresses stay hidden for privacy.)*
4. Match the name and ticket type, then tap **Admit**.

Search also works **offline**: the phone searches names and ticket numbers in its saved ticket list and says **Results from this phone’s saved ticket list** with the list's age. Each result shows the ticket type and status (for example **Valid** or **Cancelled**), and **Admit** follows the same rules as a scan. If nobody matches, the guest may have bought after your list was updated: send them to the **help table**.

![Find an attendee lookup showing search for Avery returning Avery Lindqvist HP-T9500 Adult Spectator with Admit button and Door totals below. Demo data, all names fictional.](img/11-scanner-lookup-390.png)  
*Attendee search by name or ticket number (online shown; offline searches the saved list). Demo data · all names fictional.*

---

### Step 3: Re-entry scanning (only if Option A — Exit scan — is turned on)

#### Using the ENTRY / EXIT switch

When Exit scan is on, you see big **ENTRY** and **EXIT** buttons plus the live **Tickets inside** count (admitted tickets, so one person holding two tickets counts twice):

1. **Incoming lanes:** Keep green **ENTRY** selected.
2. **Exit lane:** Tap blue **EXIT** before scanning guests who are stepping out.

![Check-in screen in Exit scan mode showing big green ENTRY and EXIT buttons above Start camera and Inside now 394 counter below. Demo data, all names fictional.](img/06-scanner-reentry-switch-390.png)  
*Exit-scan mode with **ENTRY / EXIT** switch and live **Tickets inside** count. Demo data · all names fictional.*

- **Already inside (blocks shared screenshots):** If someone scans a ticket at **ENTRY** that is still marked inside, the phone flashes amber **Already inside** with the time and gate of the earlier scan. Have them scan out at the Exit lane first, or send them to the **Door lead**.

![Amber Already inside overlay reading Already inside scanned in at 10:40 PM at Gate 1 for fictional guest Bram Okafor. Demo data, all names fictional.](img/07-scanner-reentry-already-inside-390.png)  
*Warning when an already-inside ticket is scanned at ENTRY. Demo data · all names fictional.*

- **Scanning a guest out:** Switch to **EXIT** and scan their QR. A blue **Exited** flash confirms they are checked out and lowers **Tickets inside** by 1. *(Scanning a ticket that isn't inside shows **Not inside**.)*

![Blue full-screen Exited overlay showing Youth Spectator Ages 5 to 17 and fictional guest Bram Okafor. Demo data, all names fictional.](img/08-scanner-reentry-exit-390.png)  
*Confirmed exit scan. Demo data · all names fictional.*

- **If the organizer uses Cool-down instead of Exit scan:** There is no Exit switch. Re-scanning too soon shows amber **Wait to re-enter** with the minutes left.

![Amber Wait to re-enter overlay reading Scanned 2 min ago wait 13 min for fictional guest Greer Halvorsen. Demo data, all names fictional.](img/09-scanner-reentry-cooldown-390.png)  
*Wait warning when Cool-down mode is active. Demo data · all names fictional.*

### Step 4: Door lead tools (Door lead only)

**Volunteers never override or undo.** Never act on a guest's word alone: the Door lead checks the ticket or guest first, and what they type is saved permanently in the event log.

#### Option B (Re-entry Off, the Copa default): no Lead override

With Re-entry **Off** there is no re-entry block, so **the Lead override form never appears**, and neither does the **Flagged offline conflicts** panel. The Door lead's tools are:

1. **Find an attendee:** scroll to **Find an attendee**, search the name or `HP-T...`, check the match and tap **Admit**. This also works offline from the saved list.
2. **Recent admissions → Undo:** scroll down to **Recent admissions**, find the guest's row and tap **Undo** to reverse a check-in made by mistake. The button then reads **Reversed**. Only an **Owner, Manager, Event manager or Box office** login sees this section. **Door scanner** and **Scanner lead** logins don't. If the phone is offline the undo waits in **Waiting to sync**: don't scan that ticket again until it has synced.
3. **Door totals → Conflicts:** counts tickets that two phones admitted offline. Note them for the closeout; the Door lead reviews who was admitted under **Recent admissions**.
4. **Judgment:** hold the guest, check ID, or send them to the help table. A wristband is the only re-entry check under Option B, so the lead decides.

#### Option A (Exit scan or Cool-down): Lead override and flagged conflicts

If the organizer picked Option A, these appear for **Owner, Manager, Event manager, Box office and Scanner lead** logins:

- If you see **Re-entry limit reached**, **Already inside**, or **Re-entry closed**, send the guest to the **Door lead**.
- Overrides require an **Online** connection.

1. Tap to dismiss the red or amber overlay.
2. Under the camera, tap **Lead override**.
3. Pick **Admit (re-entry)** or **Clear inside status**.
4. Type what you checked in **Reason for override** (required).
5. Tap **Confirm override & Admit** (or **Confirm override & Clear**).

**Flagged offline conflicts** lists tickets that two gates admitted while offline. Review each one and clear it or override it with a reason (online only).

![Red Re-entry limit reached panel for fictional guest Calla Yorke with expanded Scanner lead override audited form showing Admit re-entry, Clear inside status, and required reason field. Demo data, all names fictional.](img/10-scanner-reentry-cap-override-390.png)  
*Re-entry limit reached with the Door lead override form open (Option A only). Note: the grey placeholder inside the box ("e.g., Verified wristband…") is only a sample format — record what you actually checked, and do not quote it to guests. Demo data · all names fictional.*

*(Organizer note: In HåfaPass, the **Lead override** button and **Flagged offline conflicts** appear only when online, **re-entry is on**, and the signed-in account has Owner, Manager, Box office, or event-assigned Event manager or Scanner lead permissions.)*

---

## Re-entry or Hand-Stamp Rule — CHOOSE ONE BEFORE EVENT DAY

> ### **Choose one before event day — do not mix**
> The organizer chooses **Option A** or **Option B** before doors open and briefs every gate volunteer.
>
> #### **Option A — Exit scan in HåfaPass**
> - **Event setting:** Re-entry policy set to **Exit scan (in & out)**.
> - **Staff needed:** Entry scanner(s) + a staffed Exit scanner at the exit door.
> - **First arrival:** Scan QR on **ENTRY** → green **Admitted**. No ink stamp needed.
> - **Leaving:** Guest scans QR on **EXIT** → blue **Exited**.
> - **Coming back:** Guest scans QR on **ENTRY** → green **Re-entered**.
> - **Stops shared screenshots:** Scanning a ticket that is still inside triggers **Already inside**.
> - **Live count:** **Tickets inside** updates automatically.
>
> #### **Option B — Hand stamp + Re-entry Off**
> - **Event setting:** Re-entry policy left on **Off (single entry)**.
> - **Staff needed:** Entry scanner(s) + a volunteer checking stamps at a marked re-entry lane.
> - **First arrival:** Scan QR → green **Admitted** → stamp the guest's wrist/hand.
> - **Leaving:** Guest walks out with their stamp (no scan).
> - **Coming back:** Volunteer checks the approved event stamp at the re-entry lane. **Do not re-scan the QR** — it stays checked in.
> - **Stops shared screenshots:** Visual stamp check only.
> - **Live count:** Use a hand clicker if you need an inside count.

**Organizer note (only if there are no exit staff):** If you cannot staff an exit door and do not want hand stamps, you can set Re-entry policy to **Cool-down (no exit staff)** (entry-only scanning with a wait timer, e.g., 15 minutes, between scans). **Never switch Re-entry from Exit scan to Off during the event** — guests who already stepped out would be blocked from returning.

---

## Role 2: Box Office

Open **Dashboard → Copa de Marianas → Box office**.

### Step 1: Pick ticket tiers (Adult, Child, and Under 5 Free)

Copa spectator prices:
- **Adult Spectator:** **$17**
- **Child / Youth Spectator:** **$12**
- **Child Under 5:** **$0.00 (Free)** — **always tap `+` to issue a free Under-5 QR ticket** so arena capacity and door counts stay accurate.
- **Child / Under 5 age: ask the Door lead, don't guess.**

*(Demo screenshots below show fictional preview prices `$15 / $10 / $0`.)*

1. Tap **`+`** or **`−`** beside each ticket type to match the buyer's group.
2. Optional: type **Buyer name** and **Buyer email** (helpful if you plan to email tickets or a payment link).

![Box office ticket picker on phone showing Adult Spectator 1, Youth Spectator 1, and Child Under 5 $0.00 1 selected. Demo data, all names fictional.](img/12-box-office-tiers-390.png)  
*Selecting Adult, Child/Youth, and free `$0.00` Child Under 5 tickets. Demo data · all names fictional.*

### Payment methods at Copa

> **Card at Door is OFF — use Cash or the two pay-by-card options below.**  
> The greyed-out **Card at Door** button is for a separate card reader that is not active for Copa. Do not try to use it, and **never** record a card payment by hand or as Cash.

---

### Step 2A: Cash sale (Quick tender, Sell & admit, Show QR / Print / Email)

1. **Pick your sales location** at the top of Box office (for example, **Door** or **Deal Depot**). Your phone remembers it for the rest of your shift.
2. Make sure **Cash** is selected under **Payment method**.
3. **Take and count the buyer's cash**, then enter the amount under **Cash tendered** (`Exact`, `$20`, `$50`, `$100`, or **Custom amount**) to see **Change due** (or **Amount short**) in large print — no mental math. *(Keep the buyer's bills in view on the counter until the sale confirms.)*
4. Leave **Sell and admit now** turned **ON** at admitting door tables during event hours for single-night walk-ups so their tickets are checked in right away and they do not need to stop at a scanner lane. *(It turns OFF automatically at off-site presale outlets like Deal Depot, before doors open, for multi-night passes, and for tickets that require door verification — those tickets stay issued for scanning at entry. Turn it OFF manually if someone at the door is buying tickets for a friend arriving later.)*
5. Tap **Process sale · $XX.XX (N tickets)** and **wait for the green `Sale complete!` confirmation card to appear on screen before giving change and handing over tickets or a wristband.** If the sale fails (for example, tickets sold out or the price changed), **return the buyer's cash** before starting over.
6. Put the buyer's cash in the cash box, give their change, and finish entry: when **Sell and admit now** was ON, the green card shows the **Admitted** badge — wave the walk-up group straight in (or stamp their wrist if using Option B hand stamps). When **Sell and admit now** was OFF, give the buyer every issued QR ticket before they leave. Use one of the options below. You can also use these options if an admitted buyer asks for a copy:
   - **Show QR:** Opens a full-screen QR for each ticket (`Ticket 1 of N`) so the buyer can take a photo. Tap **Next ticket** for multi-ticket orders.
   - **Print tickets:** Prints **one QR ticket per page** from the browser.
   - **Email tickets:** Type or confirm the buyer's email and tap **Send tickets**. *(Adding an email to a walk-in order that has none requires the original seller or a Door lead/manager; any box-office volunteer can reopen a receipt, show QR, print, or resend to an email already on the order.)*

> **Signal dropped or tab closed mid-sale? How a second staffer recovers it:**
> - **Same phone/tab:** Tap **Check server status** on the amber banner (or **Retry saved sale**). An unresolved Clover sale stays locked and shows a warning. Keep the saved sale and ask the Door lead to verify the terminal before taking another payment. An unresolved Stripe sale can reopen its saved checkout for the original seller or a manager.
> - **Tab closed or shift handoff to another volunteer:** Any authorized Box office volunteer (or Door lead) can open **Recent sales** on their own phone to see the newest door orders (with seller, location, and status; owners/managers also see other sellers' amounts) and tap **Open receipt** to show QR, print, or resend an existing email. If you noted the `box-office-…` reference key from an interrupted screen, enter it under **Recover a lost sale** and tap **Check sale** to confirm its server state before ringing up another order. If it says **Check payment status — don't charge again**, ask the original seller or Door lead/manager to verify the Stripe or terminal status before charging again.

![Green Sale complete card showing order reference, $25.00 total, and Show QR, Print tickets, and Email tickets buttons. Demo data, all names fictional.](img/13-box-office-cash-complete-390.png)  
*Completed cash sale with **Show QR**, **Print tickets**, and **Email tickets**. Demo data · all names fictional.*

![Full-screen Show QR dialog displaying Ticket 1 of 3, event date, UOG Calvo Field House, Adult Spectator, large QR code, order reference, and Previous/Next ticket buttons. Demo data, all names fictional.](img/14-box-office-show-qr-390.png)  
***Show QR** full-screen view for buyers to photograph at the table. Demo data · all names fictional.*

![Green Sale complete card showing Ticket email queued for player@example.invalid. Demo data, all names fictional.](img/15-box-office-email-tickets-390.png)  
***Email tickets** confirmation after queueing delivery. Demo data · all names fictional.*

---

### Step 2B: Pay by card (only when enabled for Copa)

1. Select the tickets and check the total shown under **Payment method** (it includes the online service fee).
2. Choose how the buyer will pay:
   - **Pay on buyer’s phone** *(default for card sales — buyer scans a QR and pays on their own phone).*
   - **Enter card on this device** *(**Door lead only / last resort** when the buyer cannot pay on their own phone. Never write down a card number or repeat it aloud.)*
3. Tap **Prepare Stripe checkout**. This holds the tickets for **35 minutes**.

![Box office Payment method section showing Cash, disabled Card at Door, selected Pay on buyer's phone, Enter card on this device, all-in service fee quote, and Prepare Stripe checkout button. Demo data, all names fictional.](img/16-box-office-card-methods-390.png)  
*Choosing **Pay on buyer’s phone** or **Enter card on this device** (greyed-out **Card at Door** is off). Demo data · all names fictional.*

#### Pay on buyer’s phone (QR)

1. Show the **Scan to pay** QR to the buyer so they can scan it with their phone camera.
2. If you typed their email, you can tap **Email payment link**.
3. Wait for the status to update (or tap **Check payment status**).
4. If the buyer decides not to buy before paying, tap **Cancel sale** so the tickets go back on sale right away.

![Waiting for payment card for Pay on buyer's phone showing Scan to pay QR code, reservation expiry time, Email payment link, Check payment status, and Cancel sale buttons. Demo data, all names fictional.](img/17-box-office-card-phone-qr-390.png)  
***Pay on buyer’s phone** waiting screen with payment QR. Demo data · all names fictional.*

#### Enter card on this device (Door lead only / last resort)

1. Tap **Open Stripe checkout** to open Stripe's payment page.
2. Enter the card details quietly — **never write down the card number or read it aloud**.
3. Return to the HåfaPass tab and wait for **Paid — tickets ready** before handing over tickets.

![Waiting for payment card for Enter card on this device showing Open Stripe checkout button, reservation expiry, Check payment status, and Cancel sale. Demo data, all names fictional.](img/18-box-office-card-keyed-390.png)  
***Enter card on this device** waiting screen (Door lead only / last resort). Demo data · all names fictional.*

#### Lost tab or buyer stepped aside? Use "Open card checkouts"

1. Tap **Open card checkouts** near the top of Box office.
2. Find the buyer's pending (`Waiting for payment…`) or paid (`Paid — tickets ready`) order.
3. Tap **Show payment QR**, **Open checkout**, or **Show tickets** to reopen that exact sale.
4. **Never ring up a second sale while an open checkout is pending.**

![Open card checkouts recovery list showing a Waiting for payment order with Show payment QR and a Paid tickets ready order with Show tickets. Demo data, all names fictional.](img/19-box-office-open-checkouts-390.png)  
***Open card checkouts** recovery list. Demo data · all names fictional.*

#### If you see "Paid — waiting for confirmation"

Stripe received the payment, and HåfaPass is finishing the tickets.

1. **Tell the buyer:** *"Your payment went through; your tickets will appear in a moment."*
2. **STOP — do NOT charge the card again and do NOT ring it up as Cash.**
3. Wait a few seconds and tap **Check payment status** until it says **Paid — tickets ready**.
4. Only hand over tickets once **Paid — tickets ready** shows the QR code(s).
5. If it stays stuck for about 2 minutes *(suggested threshold — confirm with HåfaPass on-call)*, call the **Door lead** or **HåfaPass on-call** with the order reference (`HP-...`).

![Paid waiting for confirmation card reading Stripe received the payment. Wait for confirmation before handing over tickets. Do not charge again. with Check payment status button. Demo data, all names fictional.](img/20-box-office-card-confirming-390.png)  
***Paid — waiting for confirmation** screen. Never double-charge. Demo data · all names fictional.*

#### Paid — tickets ready

1. Show the buyer's ticket QR (use **Previous ticket** / **Next ticket** for multiple tickets).
2. Tap **Email tickets** if an email was entered.
3. Tap **Start next sale** (or **Back to box office**).

![Paid tickets ready screen showing Email tickets button, ticket QR code, Ticket 1 of 1, and Back to box office button. Demo data, all names fictional.](img/21-box-office-card-paid-390.png)  
***Paid — tickets ready** with scannable ticket QR. Demo data · all names fictional.*

#### Checking your totals (Door sales summary)

Scroll to **Door sales summary** in Box office to see running totals for **Cash**, **Card** *(reader — should be `$0.00` unless the Door lead says otherwise)*, **Phone checkout**, and **Staff-keyed checkout**.

#### Drawer report (your cash by seller)

*(No screenshot yet. Checked against the app code on Dec 7, 2026.)*

At the very bottom of Box office, tap **Drawer report** to open it. A seller sees their own sales. An Owner, Manager or Finance login sees every seller and location.

- **Cash** is cash sales only, minus anything handed back by **Undo last sale** or a refund (the **refunded** note shows how much). It does **not** include your starting float, so count your cash, subtract your float by hand, and compare.
- **By seller** and **By location** tables show **Orders**, **Tickets**, **Cash**, **Card** and **Total**. Use **Shift start** / **Shift end** and **Apply shift filter** for one shift. Times use the event's time zone.
- **Download CSV** saves the report. **Refresh** reloads it.
- A warning that a device **may have unsynced cash** means an offline phone hasn't synced or ended its shift yet. Reconnect it, **Sync saved sales**, then **End offline shift** before counting.

![Door sales summary card listing Total orders, Total tickets, Cash, Card, Phone checkout, Staff-keyed checkout, and Total revenue. Demo data, all names fictional.](img/22-box-office-summary-390.png)  
***Door sales summary** by payment method. Demo data · all names fictional.*

### Step 3: Wrong tickets? Undo last sale

*(No screenshot yet. Checked against the app code on Dec 7, 2026.)*

Use this only for a mistake you notice right away, such as the wrong ticket type or count.

1. In Box office, find the **Last cash sale** panel above **Recent sales**. It shows your sale's reference, tickets, total and **Undo available for M:SS**.
2. Tap **Undo last sale**, then **Yes, undo sale**. (**Keep sale** cancels.)
3. When the screen says **Sale HP-… undone. Hand back $X.**, hand back **exactly that amount**. Don't hand cash back before you see that message.
4. If the phone loses signal while undoing, it says it couldn't confirm. Tap **Check HP-…** and read the answer before handing back any cash.
5. If the screen says the sale was **already undone** by someone, confirm the cash was handed back before giving any more.

**Undo only works for:** your own most recent cash sale, within **5 minutes**, before anyone scans its tickets. It does **not** work for passes, a sale recorded offline, a sale that already has a refund, or any sale once you have tapped **End offline shift** at that location.

**For anything else you can't refund.** Send the buyer to the **Door lead**. A refund needs an **Owner or Finance** login (a Manager, Event manager or Box office login can't issue one), so the Door lead needs that person's phone number.

### If the signal drops: offline cash

*(No screenshot yet. Checked against the app code on Dec 7, 2026.)*

Offline cash lets a cash phone keep selling and admitting without signal. **The Door lead decides whether it is on today.** It covers **fixed-price general admission only** (no passes, assigned seating, tiered prices or door-verification tickets), only for a location with a named **Box office** hold, and there is **no undo** for an offline sale.

**Before doors open (online):**

1. Sign in as yourself, open Box office and pick your location (for example **Door**).
2. Tap **Prepare this device**, enter how many tickets of each type this phone may sell, and tap **Download allotment**. If it says to ask your event manager to set a named box office hold for this location, tell the Door lead.
3. Prepare on event day, at the venue. A prepared pack ends when the door window closes or 48 hours after you download it, whichever is first.

**While offline:**

1. The page switches to **Offline mode · Cash only. Card payments require a connection.** If your browser still shows a connection but the API can't be reached, tap **Use offline cash**.
2. Tap **+** for each ticket, take and count the cash, pick the tender, then tap **Sell and admit**.
3. Wait for the confirmation with the change due, then admit the group. The sale already admitted them, so they don't need a scan.
4. Don't sign out, switch accounts or clear browser data. The sales are saved only on this phone.
5. If a sale shows **A saved sale needs confirmation**, reconnect and check its status before taking another payment.

**Back online:**

1. Tap **Sync saved sales** and wait until it shows **0 unsynced sales**.
2. Tap **End offline shift** to return unused tickets. Do this **before** handing over the drawer.
3. A sale under **Needs attention** (a sale the server refused) blocks ending the shift. Download it with **Download sales needing attention**, tell the Door lead and record it by hand, then confirm **Recorded by hand** on that phone.

**The waiver gap:** online, **Sell and admit now** stays off for tickets that need a waiver that isn't signed yet. Offline sales skip that check. If a required waiver covers the ticket, don't sell it offline: ask the Door lead.

### The Buy here sign

*(No screenshot yet. Checked against the app code on Dec 7, 2026.)*

A line helper uses the sign to move people who have a phone and signal into buying for themselves.

1. The Door lead (or any Owner, Manager, Event manager or Box office login) opens **Dashboard → Copa de Marianas → Door kit** (sidebar, under **Event day**).
2. If some tickets are door-only prices, pick the access code under **Access code on the sign**. Only people who manage promo codes can add a code. The default **No code: public prices only** shows public prices.
3. Tap **Print sign** for paper, or **Show on this phone** to hold the full-screen sign.
4. The sign says **Buy here**: *Pay with card on your phone, show your ticket at the door.* People scan the QR with the phone camera, buy, then join the scan line.
5. If the page says tickets aren't on sale online right now, the sign won't work yet. Tell the Door lead.

---

## Refreshing the Saved Ticket List

Each scanner phone saves a signed copy of the ticket list *(also called the offline manifest)* in its browser so your lane keeps working if gym Wi-Fi or cell signal drops.

While the phone is **Online** and the Check-in screen is open, it updates the saved list by itself about every 4 minutes, and right after it reconnects. It never swaps the list in the middle of a scan. The age shows under **Online / Offline mode** at the top: **List updated 3 min ago**. If the age turns bold amber (more than about 10 minutes), the phone has not been able to refresh; tap **Sync now** or move to better signal.

### When to refresh

Automatic refresh covers most of the night. Still tap **Sync now**:

1. **15–30 minutes before doors open** (every scanner phone).
2. **At division breaks** (for example, before afternoon divisions and before finals).
3. **After a burst of walk-up sales, comps, or refunds** so new and cancelled tickets reach every lane right away.
4. **Whenever the list age shows bold amber** at the top of the screen.

### How to refresh

1. Check that the top-left badge says **Online**.
2. Tap **Sync now**. This uploads any saved offline scans and downloads the newest ticket list.

### How to tell your ticket list is current

- **List updated … min ago** under **Online** is a few minutes or less.
- **Ticket list ready · N tickets** shows above the camera, with **`Access expires [date/time] · Pacific/Guam`** in the future.
- **Waiting to sync** is **0**.
- To check the exact version number, scroll down and tap **Device details** → look for **`Saved ticket list · version N · M tickets`**.

### What to do if the network drops (Offline mode)

1. **Keep the scanner open and keep scanning** while the saved ticket list is unexpired.
2. Watch **Waiting to sync** go up — those scans are saved on your phone until it syncs.
3. **Do not** sign out, switch accounts, clear browser history/site data, or tap **Reset trusted device** while **Waiting to sync** is above `0`.
4. **Send confusing duplicates to the Door lead** — other offline phones cannot see your queued scans yet.
5. **Amber “Can’t verify on this phone”** means the ticket is not on your saved list. Do not admit; try **Find an attendee**, then send the guest to the **help table**.
6. As soon as **Online** comes back, tap **Sync now** and wait for **Waiting to sync** to reach **0**.
7. If the saved ticket list expires while offline, pause that lane, leave the browser tab open so saved scans are not lost, and switch to the **Backup Attendee List** at the Manager Desk.

---

## Backup Attendee List and Paper Fallback

### Organizer: Export before doors open

Do this **15–30 minutes before doors open** (and again at midday break if needed).

**Data safety rules (required):**
- Export on the **organizer's laptop** — **not** on a personal volunteer phone.
- **No photos, no screenshots, and no sharing the attendee list in group chats.**
- **Delete the CSV file from every device after the event** once final counts are checked.

**Exact steps on the organizer's laptop:**
1. Open **Dashboard → Copa de Marianas**.
2. In the left sidebar under **Attendees**, click **Attendee list**.
3. Click **Export this list**.
4. Keep **Name**, **Order #**, **Ticket type**, **Status**, and **Check-in time** checked. *(Uncheck **Email** and **Phone** before handing any printout to a lane, or keep the full list strictly at the Manager Desk.)*
5. Click **Download CSV** and save it on the Manager Desk laptop.
6. Also click **Print door list** on the same screen (or tap the download icon in **Door totals** on Check-in) for a printable PDF door list.
7. Keep a blank **numbered paper exception log** (`#`, `Time`, `Gate`, `Name`, `Order #`, `Tier`, `Reason`, `Initials`) at the Manager Desk.

![Organizer Event Overview desktop screen highlighting the left sidebar navigation to Attendee list, Door Scanner, Box office, and Reports, plus live Inside now 394 headcount. Demo data, all names fictional.](img/23-organizer-overview-1280.png)  
*Organizer Event Overview showing **Attendee list**, **Door Scanner**, **Box office**, and live **Tickets inside**. Demo data · all names fictional.*

#### Organizer setup & attendance report (desktop)

- **Set Re-entry policy before doors open:** **Edit event → Settings → Re-entry policy**.
- **Download live or final attendance CSV:** **Reports → Attendance & Door Pace → Download CSV**.

![Organizer Edit event desktop screen showing Re-entry policy options Off single entry, Exit scan in and out, and Cool-down no exit staff. Demo data, all names fictional.](img/24-organizer-reentry-settings-1280.png)  
*Organizer **Re-entry policy** settings. Choose before doors open. Demo data · all names fictional.*

![Organizer Reports Attendance and Door Pace desktop screen showing Download CSV, Expected 520, Checked in 418, and Re-entry and Headcount metrics with Entries, Exits, Re-entries, Overrides, and Peak headcount. Demo data, all names fictional.](img/25-organizer-attendance-report-1280.png)  
*Organizer **Attendance & Door Pace** and **Re-entry & Tickets Inside** report with **Download CSV**. Demo data · all names fictional.*

### Volunteers: Using the backup list if scanners fail

Use the backup list only when the **Door lead** calls it:

1. Search the list by **Name** or **Order #** (`HP-...`).
2. Check the **Status** column:
   - **`Valid`** *(or **`Paid`** if exported in Orders view)* → OK to admit.
   - **`Checked in`**, **`Cancelled`**, **`Refunded`**, **`Partially refunded`**, or **`Transferred`** → **Do not admit**; send the guest to the **Door lead**.
3. Cross off or highlight the row and write the **time, gate, and your initials**.
4. If a guest bought right after export and shows a valid receipt, write them on the **numbered paper exception log** with the Door lead's OK.
5. **Check off paper entries online later:** Once scanners are back online, the Door lead checks in each manually admitted ticket through **Find an attendee** so final counts match. Keep all paper logs until that is done.
6. **Return and delete:** Hand all printed lists back to the Door lead at close, and delete the backup CSV from every laptop/device after final counts are checked.

---

## End-of-Night Checklist

Finish **before** volunteers sign out or leave:

- [ ] **Sync every scanner to zero:** On every door phone, confirm **Online**, tap **Sync now**, and check **Waiting to sync: 0**. Do **not** clear browser data or sign out until it says `0`.
- [ ] **Review conflicts and overrides:** Door lead checks **Door totals → Conflicts** and **Recent admissions** on Check-in (plus **Flagged offline conflicts** under Option A) and **Reports → Attendance & Door Pace**.
- [ ] **Check open card checkouts:** On every box-office device, tap **Open card checkouts** and confirm nothing is stuck in `Waiting for payment…` or `Paid — waiting for confirmation`.
- [ ] **End offline shifts:** On every cash phone that used offline cash, **Sync saved sales** to zero, then **End offline shift**.
- [ ] **Count cash with two people:** Count physical cash minus the starting float *(the app doesn't record a float, so subtract it by hand)*. Compare it to **Cash** in each seller's **Drawer report** row.
- [ ] **Open the End-of-night summary:** The Door lead opens the event sidebar → **Reports** → **End-of-night summary** (an Owner, Manager or Finance login shows the amounts; a Box office login shows counts only). It must say it **matches the drawer report and payout statement**. If it says the numbers **do not match**, **stop**, don't close out, and call HåfaPass on-call. Tap **Print** or **Download CSV** for the organizer's records. **Cash expected** by seller and by location is what each drawer is counted against.
- [ ] **Match Box Office totals by method:** Open **Box office → Door sales summary** and write down:
  - **Cash:** `$________` *(must match net counted cash; note any difference)*
  - **Card (reader):** `$________` *(should be **$0** unless the Door lead says otherwise)*
  - **Phone checkout:** `$________`
  - **Staff-keyed checkout:** `$________`
  - **Total revenue:** `$________`
- [ ] **Finish paper entries & destroy/delete lists:** Check off any paper admissions online, collect all printed attendee lists and the exception log, and delete backup CSV files from every device.
- [ ] **Sign out and charge:** After the Door lead gives the all-clear, sign out of shared devices and plug all phones, printers, and battery packs in to charge.

---

## Print-Friendly Role Cards

Print **one double-sided Letter sheet per lane** (open the `.html` card in Chrome or Safari and print double-sided on Letter paper — verified at exactly 2 pages each):

- **Door Scanner Card:** [Print-ready HTML (2 pages Letter)](PRINT_SCANNER_CARD.html) · [Markdown version](PRINT_SCANNER_CARD.md)
- **Box Office Card:** [Print-ready HTML (2 pages Letter)](PRINT_BOX_OFFICE_CARD.html) · [Markdown version](PRINT_BOX_OFFICE_CARD.md)

---

## Screenshot Sources and Deeper Runbooks

*Screens from the Nov 24 builds (PRs #236, #240, #242) — refresh before printing.*

| Image(s) | Screen | Source PR / Branch |
| --- | --- | --- |
| `01`–`05`, `11` | Check-in ready (single-entry), Admitted, Check ticket, Do not admit, Offline mode, Find an attendee | PR #237 (`feat/demo-staff-foundation`) + PR #242 (`feat/re-entry`) |
| `06`–`10` | Exit-scan ENTRY/EXIT switch, Already inside, Exited, Cool-down wait, Cap reached + Lead override | PR #242 (`feat/re-entry`) |
| `12`–`15` | Box office tiers (Adult/Youth/Under-5 free), Cash complete, Show QR, Email tickets | PR #236 (`feat/box-office-print-tickets`, on `main`) + PR #237 |
| `16`–`22` | Payment methods + fee quote, Pay on buyer’s phone QR, Enter card on this device, Open card checkouts, Paid — waiting for confirmation, Paid — tickets ready, Door sales summary | PR #240 (`feat/box-office-card-links`) |
| `23`–`25` | Organizer Event Overview (sidebar + Tickets inside), Re-entry policy settings, Attendance & Door Pace report | PR #237 + PR #242 (`feat/re-entry`) |

### Deeper Runbooks

- [Event-Day Operations](../EVENT_DAY_OPERATIONS.md) — Scanner safety rules, 3-device offline drill, offline journal recovery, and outage playbook
- [Copa de Marianas 2027 Readiness](../COPA_2027_READINESS.md) — Launch gates, release/rollback, and organizer action items
- [Organizer Onboarding](../ORGANIZER_ONBOARDING.md) — Event setup, spectator tiers, retail cash outlets, and payout schedule
- [Role Matrix](../ROLE_MATRIX.md) — Exact permissions for Owner, Manager, Box office, Scanner lead, and Door scanner
- [FD Alumni Tournament 2027 Operations Runbook](../FD_TOURNEY_2027_OPERATIONS_RUNBOOK.md) — Timed 3-phone physical rehearsal script and Go/No-Go scorecard
