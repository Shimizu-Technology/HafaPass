# Scanner ID evidence rollout

Use a single merge for #294 and keep the outgoing scanner published until the compatible API is serving. The new scanner asks for a full list until it has valid age markers. The outgoing API cannot supply those markers, so each background poll and each manual ID lookup that needs a fresh list can rebuild under the event lock, including at all-ages doors.

## Lead checklist

Run the same sequence on staging first, outside door hours. Use synthetic fixtures and record the outgoing, candidate, API, worker and rollback revisions in the release ledger.

1. Confirm the staging scenarios below and prepare the compatible frontend rollback build before production. In production Netlify, open **Deploys → Lock to stop auto publishing** before merging. Record the currently published `/release.json` revision. [Deploy order](OPERATIONS_RUNBOOK.md#deploy-order)
2. Merge the single PR with publishing locked. Deploy the merged revision to the API and workers using the existing Render runbook and `bin/release-migrate`. Confirm `GET /api/v1/health` reports the exact merge SHA and `GET /api/v1/readiness` returns 200. Confirm the worker revision, all eight migrations and the four validated prompt foreign keys. Verify the published frontend still reports the outgoing revision.
3. With publishing still locked, rehearse an outgoing online age confirmation and its idempotent sync on the compatible API. Confirm a signed schema-2 list with age markers, a `legacy_verify` action, and one occupancy change. Confirm that the release floor supports typed `admit` and `id_denied` ingestion, replay, occupancy acknowledgement and journal recovery.
4. Publish the Netlify deploy for the verified merge SHA. Check `/release.json` and the running API revision again. Use both a fresh browser and a warm saved-list browser. Verify that a missing marker causes one full refresh, then confirm an unchanged background poll uses `known_digest` and current age markers and returns `unchanged: true`. Run the same check on all-ages and restricted events. Exercise the manual ticket-number lookup and verify that steady polling has returned to the background reuse path.
5. Unlock auto publishing after the revision and door checks pass. If a check fails, keep publishing locked while selecting the compatible rollback release.

## Staging fixtures and expected results

The lead owns the pinned outgoing browser against Rails staging, 390 px and 1280 px browser acceptance, and the two authorized phones. Local PostgreSQL request tests and the outgoing React fixture exercise the wire and receipt contracts with synthetic data. The React fixture uses mocked transport.

| Fixture | Actions and expected result |
| --- | --- |
| All-ages event and separate restricted event, each with an empty browser and a warm pre-upgrade signed list | With the candidate scanner and API, the first full refresh installs `age_rule_format: 1` and the same revision on the envelope and restricted ticket rule. The next warm poll reuses the digest. Offline with a missing or known-stale marker, the device shows the manual ID procedure. Check that changing accounts in the same tab drops the previous clock and revision observations. |
| Restricted 18+ event in Guam, exit scan enabled, four fresh credentials for the typed UI | Phone A submits one ID OK and one denial online. Phone B submits one ID OK and one denial offline, then reconnects. Expect two `ok`, two `denied`, no missing or legacy results, and two guests inside. Replay a batch with the same UUIDs and check that counts stay fixed. Exit and re-enter with a wristband, then tighten 18+ to 21+ on staging and expect fresh ID. Repeat with a later service day and one Undo. |
| Pinned outgoing browser on the same restricted staging event, using fresh credentials | First admit at 18+, then exit, tighten to 21+, and re-enter. Each confirmation sends one `POST /scan` and one `POST /sync` with `confirmed: true`. Even if a missing clock sample leaves the phone five seconds slow and staff confirm two seconds after preview, expect `legacy_verify` and one occupancy transition. Also cover a prior offline admission missing ID, an expired/reissued prompt, a wrong device/credential/revision/day, and a separate all-ages waiver-only confirmation. An otherwise admissible delayed or offline confirmation without applicable proof yields `id_check_not_recorded`. An unchanged 21+ wristband re-entry from a digest-free offline journal adds no missing count. After a same-day tightening, the door lead checks ID manually on every outgoing offline re-entry. |
| Blocked restricted re-entry as scanner lead | Open **Lead override** after dismissing the scan result. Tighten the rule after preview. The stale submission receives 422, the form shows the new cutoff and clears its checkbox, and admission waits for explicit confirmation of the refreshed rule. |
| Typed offline denial and later checked admission on one ticket, held on the same browser profile | Switch to the rollback build without clearing site data. Export the journal and check both UUIDs, signed manifest digest, ID tuple and outcomes. Sync, confirm both receipts, one increment to occupancy, a retained denial, and an empty queue. Resubmit the original batch and check the same receipts and counts. With an expired device, run the reviewed-journal recovery case using the original file and reviewed window. |

The outgoing protocol carries the device, credential, manifest version, confirmation flag and client timestamp. It has no prompt identifier. The compatible API requires a matching outstanding prompt, server receipt during its lifetime, and the existing 60-second live window. A replacement also keeps its predecessor's closing time. If the submitted timestamp could still be from the previous prompt under the existing fast-clock tolerance, the action records missing evidence and leaves the replacement unconsumed. Typed clients send their checked scope explicitly.

## Rollback floor

After the first typed action is queued, retain the expanded schema and the compatible API and worker support. The frontend rollback build must still send typed queue actions, apply acknowledgements to pending and confirmed occupancy, preserve denial history, and export evidence without changing the original actions. Keep age-derived verify fields for outgoing door flows. The unmodified outgoing bundle is suitable for pre-typed staging checks only.

For a legacy-UI rehearsal, use the pinned outgoing frontend with the compatible `admissionStore.js`, `admissionJournal.js`, and `JournalRecovery.jsx` from the integrated revision. The outgoing scanner already forwards queued action fields and applies server receipts through the store. Rehearse this build against the candidate API before using it as a rollback artifact. Use a distinct frontend build revision in the release ledger.

Normal release rollback keeps the migrated schema. An exceptional schema down/up requires the lead's approval, a database snapshot, the outgoing code, all API and worker admission writers quiesced for the entire sequence, and verification that there are no issued prompts, populated ID outcomes or typed submission receipts. The first down step and the destructive expansion down step acquire both table locks with `NOWAIT` and refuse if there is evidence. If any typed action exists on a device, preserve its queue and keep compatible ingestion even when the database is still empty.

## Repeatable React rehearsal

From the repo root, use a temporary archive so the outgoing scanner code stays pinned. The first Vitest run exercises first admission and re-entry. The second overlays only the compatible journal implementation and also exercises denial, export and occupancy acknowledgement.

```sh
outgoing_sha=a9548f19a4b7c874a980ff010f7591e30d81cb23
scanner_archive=$(mktemp -d)
git archive "$outgoing_sha" hafapass_frontend | tar -x -C "$scanner_archive"
scanner_source="$scanner_archive/hafapass_frontend"
scanner_fixture=src/pages/dashboard/ScannerPage.outgoingCompatibility
cp "hafapass_frontend/$scanner_fixture.fixture.jsx" "$scanner_source/$scanner_fixture.test.jsx"
(
  cd "$scanner_source"
  npm ci --no-audit --no-fund
  VITE_APP_REVISION="$outgoing_sha" npm exec -- vitest run "$scanner_fixture.test.jsx"
)
for scanner_asset in src/utils/admissionStore.js src/utils/admissionJournal.js src/components/admissions/JournalRecovery.jsx; do
  cp "hafapass_frontend/$scanner_asset" "$scanner_source/$scanner_asset"
done
(
  cd "$scanner_source"
  VITE_P106_ROLLBACK=1 VITE_APP_REVISION="$outgoing_sha" npm exec -- vitest run "$scanner_fixture.test.jsx"
)
```

## Focused local verification

The PostgreSQL race uses the outgoing pass transfer's event row lock, ticket write and subsequent manifest generation update. It checks the blocking backend and relation locks before resuming the transfer. The original inline DDL deadlocks. The separated FK install and the transfer both commit. The rollback test refuses to proceed with an in-flight action write and again after its proof commits.

The schema comparison uses an isolated PostgreSQL 16.11 test database loaded from the pinned base and a second isolated database loaded from the candidate schema. Before each Rails database task, the test runner printed and checked `Rails.env`, host `127.0.0.1`, port `5432` and the exact `hafapass_p106_rework_6e5e2cad_*_test` target through `ActiveRecord::Base.connection_db_config`. The commands were `db:schema:load`, `db:migrate`, `db:schema:dump` and `STEP=8 db:rollback`. The downgrade dump was compared with the pinned base using `cmp`. The rebuilt and freshly loaded schema dumps were compared with the candidate `db/schema.rb`.

From `hafapass_api` with `RAILS_ENV=test` and the verified upgrade database URL:

```sh
bundle exec rspec spec/migrations/door_id_prompt_foreign_keys_spec.rb \
  spec/requests/api/v1/organizer/scanner_age_evidence_spec.rb \
  spec/requests/api/v1/organizer/scanner_manifest_refresh_spec.rb \
  spec/requests/api/v1/organizer/scanner_locking_spec.rb \
  spec/requests/api/v1/organizer/re_entry_spec.rb \
  spec/jobs/runtime_retention_job_spec.rb spec/services/retention_deletion_paths_spec.rb
git diff --relative --name-only --diff-filter=ACMRT -z e71d585d -- '*.rb' | xargs -0 bundle exec rubocop --force-exclusion
```

On the verified fresh database:

```sh
bundle exec rspec spec/requests/api/v1/organizer/scanner_age_evidence_spec.rb \
  spec/jobs/runtime_retention_job_spec.rb spec/services/retention_deletion_paths_spec.rb
```

From `hafapass_frontend`:

```sh
npm exec -- vitest run src/pages/dashboard/ScannerPage.test.jsx \
  src/pages/dashboard/ScannerPage.reEntry.test.jsx src/pages/dashboard/ScannerPage.offlineClarity.test.jsx \
  src/pages/dashboard/ScannerPage.feedback.test.jsx src/utils/admissionStore.test.js \
  src/utils/admissionJournal.test.js src/test/scannerRejectionReasons.test.js
npm exec -- eslint src/pages/dashboard/ScannerPage.jsx src/pages/dashboard/ScannerPage.reEntry.test.jsx \
  src/pages/dashboard/ScannerPage.offlineClarity.test.jsx src/pages/dashboard/ScannerPage.outgoingCompatibility.fixture.jsx \
  src/components/admissions/ReEntryLeadOverride.jsx src/utils/admissionStore.js
```
