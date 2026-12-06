# Registration classification rollout

[Issue #346](https://github.com/Shimizu-Technology/HafaPass/issues/346) adds organizer setup, stable event IDs, and a durable inventory freeze. Team entries stay out of the existing ticket purchase and door paths.

## Expand and rehearse with classification off

1. Verify the candidate against the approved main base. On a disposable PostgreSQL copy, apply HP-M01A through HP-M02B in version order. The event and ticket-type expansions take separate transactions. The unique event ID index builds concurrently. Separate migrations validate the event and type checks. Inventory reconciliation is independent of DDL.
2. With classification off, exercise the outgoing release and the candidate against the expanded schema. Cover ordinary checkout and already-held replay, pre-checkout stock writers, expiry/return, and issued inventory. Confirm that old inserts get their original behavior from the column defaults and that candidate reservations record stock evidence in the inventory transaction. For bearer seat holds, verify both the event and ticket-type stamps and the retained event seat audit under the Rank 2 event lock.
3. During the mixed-release interval keep `HAFAPASS_REGISTRATION_STAMPERS_DRAINED_AT` unset and the classification policy switch off. Outgoing releases can write stock without stamps. Before opening classification, verify that every outgoing web process, worker, job runner and retry path that can reserve stock has drained. Include old unsynced offline packs and retained holds when reconciling historical stock.
4. Before running the backfill after drain, review existing events with a registration series role. Assigning an ID marks an eligible legacy role as classified, so the event becomes doorless even with the editing switch off. Rows with a doors-open time, a multi-night pass, or mixed series roles remain on legacy behavior for operator review. Reconcile through the highest event ID that existed at drain. The command prints each committed event ID. Resume with the last ID printed. Repeating a batch preserves assigned IDs and stock stamps. Keep the classification switch off while this runs.

```sh
bin/rails registration_classification:backfill AFTER_EVENT_ID=0 BATCH_SIZE=100
```

A pre-drain row with no usable evidence is ambiguous. Review the authoritative inventory records, including retained exports or journals, before confirming zero historical reservations. The live database's lack of rows is insufficient because old reservations may have expired or been purged. Record the evidence reference for the event or the specific type after the verified drain time is available to the process. If the history cannot be verified, leave classification locked for that row.

An existing included-night link lets reconciliation use the selling pass type's stock stamp, sold count, and surviving inventory audits even if the reservation rows were purged. On candidate builds, allowed pass-link removals atomically stamp the included night with its earliest stock timestamp before deleting the link. When a link was already removed by an outgoing build before drain, parent stock evidence alone cannot establish which nights were included. Review those nights using the same pre-drain evidence procedure.

```sh
bin/rails registration_classification:record_unused EVENT_ID=<event-id> EVIDENCE_REFERENCE=<review-id>
bin/rails registration_classification:record_unused EVENT_ID=<event-id> TICKET_TYPE_ID=<type-id> EVIDENCE_REFERENCE=<review-id>
```

Before a separately approved rollout, boot every candidate process with the same verified RFC 3339 drain timestamp, using at most six fractional digits. A timestamp later than process boot cannot become valid by waiting. The organizer-scoped `registration_classification` policy must also allow the organization. The timestamp establishes which new rows could only have been written by compatible reservers. A different cutoff requires a new attestation for any row older than that cutoff. The privileged task records a system audit scoped to the event and organization. Its evidence reference is available only in platform audit history.

## Stop and rollback

While classification remains off and no new classification writes have been accepted, an outgoing binary can run against the expanded schema. If it resumes inventory writes, clear the recorded drain state and repeat the drain and reconciliation before reopening classification. If the concurrent index run is interrupted, the migration can retry an invalid index.

Once classification writes have been accepted, disable new edits with the classification switch and keep the expansion and a compatible binary in service. An outgoing binary treats team products as ordinary tickets and cannot enforce the historical stock freeze. Keep assigned IDs and stock markers through incident recovery. Any rollback that loses those guards needs its own compatibility decision.

Phase 2 merges require Phase 1 acceptance and the standing release gates. Checkout-touching merges must respect the Copa checkout window.

Before release, exercise the original organizer UI scenarios for standalone classification, series membership, team-entry setup with dated prices, bulk clone, and stock-frozen edit refusals. Rehearse the outgoing-writer drain and stock reconciliation in staging before allowing classification edits.
