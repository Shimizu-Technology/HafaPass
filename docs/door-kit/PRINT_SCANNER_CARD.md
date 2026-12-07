# Copa de Marianas 2027 — Door Scanner Card (1 Double-Sided Letter Sheet)

**Saturday, Jan 30, 2027 · UOG Calvo Field House** *(Print [PRINT_SCANNER_CARD.html](PRINT_SCANNER_CARD.html) double-sided on Letter paper — 1 copy per lane)*  
*Button names checked against the app code on Dec 7, 2026. Re-check on the real build before printing.*

---

## FRONT (Page 1) — Setup, Scanning & Re-entry Rule

### Contacts (fill in before doors open)

- **Door lead:** `[Door lead name / phone]` · **Backup lead:** `[Backup door lead / phone]`
- **HåfaPass on-call:** `[HåfaPass on-call]` · **Venue:** `[Venue contact]` · **Medical:** `[Medical]`

### Pre-Doors Check (finish 15–30 min before doors open)

1. Phone 100% charged + battery pack; brightness high; volume up; **Auto-Lock / Screen timeout = Never**.
2. Sign in on your own phone in Safari or Chrome → open **Scanner** *(page title says **Check-in**)* → pick **Copa de Marianas**.
3. Confirm **Online**, **Waiting to sync: 0**, and **Ticket list ready · N tickets** (future Guam expiry).
4. Tap **Sync now** once while online (15–30 min before doors open).
5. Tap **Start camera**, allow camera permission, leave **Sound** on, scan 1 test QR.

### What Every Scan Screen Means

| Color / Screen | What you do |
| --- | --- |
| **Green — Admitted** *(clears in ~1 s)* | Welcome **1 person** in. Stamp wrist/hand now *(Option B only)*. |
| **Blue — Exited** *(Option A only)* | Guest checked out; they can scan back in later. |
| **Amber — Check ticket / Already inside / Wait to re-enter** *(stays until tapped)* | **Hold guest.** Tap to dismiss, read the reason below the camera, send to **Door lead**. |
| **Amber — Can’t verify on this phone** *(stays until tapped)* | Ticket not on this phone’s list. It may be newer, or from another event or day: **offline, this phone can’t tell which.** **Do not admit yet, and don’t say it’s fake.** Try **Find an attendee**, else send to the **help table** (Manager Desk) or reconnect and rescan. |
| **Red — Do not admit / Invalid ticket / Re-entry limit reached** *(stays until tapped)* | **Do not admit.** Tap to dismiss, try **Find an attendee**, or send to **Door lead**. *(Red **Invalid ticket** shows only when the phone is online and has just re-checked the newest list. A wrong-event ticket scanned offline is amber.)* |
| **No working QR** | Scroll to **Find an attendee**, search name or `HP-T...`, confirm match, tap **Admit**. Works offline from the saved list. |

### Re-entry or Hand-Stamp Rule — CHOOSE ONE BEFORE EVENT DAY (do not mix)

> **Check the one box active today:**
>
> **[ ] Option A — Exit scan in HåfaPass**  
> Keep green **ENTRY** selected on incoming lanes. Use blue **EXIT** only at the exit lane. No hand stamps. If you see **Already inside**, the guest must scan out first or see the Door lead.
>
> **[ ] Option B — Hand stamp + Re-entry Off**  
> Scan QR once on first arrival, then stamp hand/wrist. Returning guests show their stamp at the marked re-entry lane (**do not re-scan QR**).

### Door lead tools

**Volunteers never override or undo.** Never act on a guest's word alone.

**Option B (Re-entry Off, the Copa default): there is no Lead override form and no re-entry block to override.** The Door lead's tools are:

- **Find an attendee**: search by name or `HP-T...`, check the match, tap **Admit**.
- **Recent admissions** → **Undo**: reverses a check-in made by mistake (Owner, Manager, Event manager or Box office login; Door scanner and Scanner lead volunteers don't see it). The row then says **Reversed**.
- **Door totals** → **Conflicts**: two phones admitted the same ticket offline. Note them for the closeout.
- Your own judgment: hold, ask for ID, or send to the help table.

**Option A (Exit scan):** when the Door lead is online, tap **Lead override**, pick **Admit (re-entry)** or **Clear inside status**, and type what you checked in **Reason for override**. **Flagged offline conflicts** (clear or override with a reason) also shows only under Option A. Both need an **Online** phone.

---

## BACK (Page 2) — Ticket List Refresh, Offline Mode, Backup List & Close

### Refreshing the Saved Ticket List

- **Automatic:** while **Online** with Check-in open, the phone refreshes about every 4 min. **List updated N min ago** shows under Online.
- **Also tap Sync now:** 15–30 min before doors · at division breaks · after a burst of walk-up sales/refunds · when the list age turns bold amber.
- **How:** Confirm **Online** → tap **Sync now**.
- **Is it current?** Check **Ticket list ready · N tickets**, future Guam expiry time, and **Waiting to sync: 0** *(exact version is inside **Device details**)*.

### If Wi-Fi or Cell Signal Drops (Offline Mode)

1. **Keep scanning** while the saved ticket list is valid. Scans stay saved on your phone (**Waiting to sync** rises).
2. **NEVER** sign out, switch accounts, clear browser data, or tap **Reset trusted device** while **Waiting to sync > 0**.
3. Send confusing duplicates to the **Door lead** (other offline phones cannot see your queued scans yet). Amber **Can’t verify on this phone** = not on your saved list: do not admit; send to the **help table**.
4. When **Online** returns, tap **Sync now** and wait for **Waiting to sync: 0**.
5. If your saved ticket list expires offline, pause the lane, leave the browser tab open, and switch to the Manager Desk backup list.

### Backup Attendee List (Only When Door Lead Calls It)

*Data safety: exported on the organizer's laptop only (never a personal phone); no photos, screenshots, or group-chat sharing; delete CSV from every device after the event.*

1. Look up guest by **Name** or **Order #** (`HP-...`) on the Manager Desk backup list.
2. Check **Status:** **`Valid`** *(or **`Paid`** in Orders view)* = admit. **`Checked in`**, **`Cancelled`**, **`Refunded`**, **`Partially refunded`**, or **`Transferred`** = **send to Door lead**.
3. Cross off the row with **time, gate, and your initials**. Log any unexported receipt on the **numbered paper exception log** with Door lead approval.
4. Once online, the Door lead checks off manually admitted tickets via **Find an attendee** so final counts match. Return all printed lists to the Door lead.

### End-of-Night Checklist

- [ ] Confirm **Online**, tap **Sync now**, wait until **Waiting to sync: 0**.
- [ ] Door lead checks **Door totals → Conflicts** and **Recent admissions** (and **Flagged offline conflicts** under Option A).
- [ ] Return printed lists and exception log to Door lead (organizer deletes backup CSVs).
- [ ] Wait for Door lead all-clear before signing out; plug phone and battery pack in to charge.

*Full phone guide with screenshots:* `docs/door-kit/VOLUNTEER_QUICK_GUIDE.md`
