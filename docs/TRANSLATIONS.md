# Translations

HåfaPass is written in English and supports the following locale catalogs. Language rollout is configured per environment:

| Code | Language | Switcher label | Notes |
| --- | --- | --- | --- |
| `en` | English | English | Source language. Policies are authoritative in English. |
| `ko` | Korean | 한국어 | |
| `ja` | Japanese | 日本語 | |
| `zh-Hant` | Chinese (Traditional) | 繁體中文 | Detected from `zh-TW`, `zh-HK`, `zh-MO`, `zh-Hant`. |
| `zh` | Chinese (Simplified) | 简体中文 | Detected from `zh`, `zh-CN`, `zh-Hans`. |
| `pt` | Brazilian Portuguese | Português | Copa catalog is partial. Keep disabled until buyer flows pass. |
| `tl` | Filipino | Filipino | General Translation calls it `fil`; `customMapping` in `gt.config.json` maps it. |

CHamoru (`ch`) is planned with human translators (see the end of this document).
Its file `hafapass_frontend/src/locales/ch.json` is kept but not offered.

Translation uses [General Translation](https://generaltranslation.com) (GT) in
three places, all following the pattern used by Marianas Open:

1. **Interface text** (buttons, labels, page copy) — the `gt` CLI translates
   `hafapass_frontend/src/locales/en.json` into the other locale files.
2. **Buyer emails** — the same CLI run translates
   `hafapass_api/config/email_locales/en.yml`.
3. **Organizer-entered event text** — the API machine translates event titles,
   descriptions and ticket names after they are saved.

## Environment variables

| Name | Where | Used for |
| --- | --- | --- |
| `GT_API_KEY` | Trusted `.github/workflows/sync-translations.yml` secrets, Render API (`render.yaml`, `sync: false`) | Post-Copa catalog generation (`workflow_dispatch`) and API event-text translation jobs. Never used on Netlify deploys (`build:no-translate` is offline). |
| `GT_PROJECT_ID` | Same places as `GT_API_KEY` | Dedicated HåfaPass General Translation project ID. Provisioned post-Copa (T8). |
| `VITE_ENABLED_LOCALES` | Netlify build env | Comma list of buyer languages offered in the app (default `en`). Also drives Netlify's offline parity gate and `/release.json` `enabled_locales`. |
| `HAFAPASS_ENABLED_LOCALES` | Render `hafapass-staging-runtime` envVarGroup (`render.yaml`, default `en`) | Comma list of languages the API serves and validates on deploy (`bin/release-migrate`). Shared across Puma, embedded Solid Queue worker, and `bin/rails` tasks. |
| `HAFAPASS_LOCALE_PREVIEW_LOCALES` | Render `hafapass-staging-runtime` envVarGroup (`render.yaml`, default blank) | Comma list of operator-only rehearsal/preview locales while ordinary buyer ingress stays English. |
| `HAFAPASS_MACHINE_TRANSLATION` | Render `hafapass-staging-runtime` envVarGroup (`render.yaml`, default `false`) | `true` to send allowlisted/public organizer event text to GT and serve machine translations. Stays `false` pre-Copa. |
| `HAFAPASS_MACHINE_TRANSLATION_EVENT_IDS` | Render `hafapass-staging-runtime` envVarGroup (`render.yaml`, default blank) | Comma-separated positive integer event IDs for bounded machine-translation rehearsal. T4 reporting/gate contract aligned with T1 (`#338`)'s `GtTranslationService.event_allowed?` runtime enforcement (not enforced at runtime until T1 lands): blank reports `scope: "all"` (all eligible events); non-blank reports `scope: "allowlist"` with exact stripped tokens. Never exposed in public health; readable only via admin `rollout_status`. |
| `HAFAPASS_ROLLOUT_ID` | Render `hafapass-staging-runtime` envVarGroup (`render.yaml`, default blank) and Netlify build env (`HAFAPASS_ROLLOUT_ID` or `VITE_HAFAPASS_ROLLOUT_ID`) | Fresh opaque rollout step identifier set on each approved rollout change so restarted old deployments cannot masquerade as the new step. |
| `HAFAPASS_PARITY_ROLLOUT_LOCALES` | Optional CI / local parity verification env | Extra comma-separated locales to enforce under strict catalog parity before promoting them into `RELEASE_GATE_LOCALES`. |

> **Render Blueprint sync policy:** `render.yaml` declares the flags-off defaults in the `hafapass-staging-runtime` `envVarGroup` and keeps `GT_API_KEY`/`GT_PROJECT_ID` as `sync: false`. During T9 activation and subsequent rollout steps, commit rollout flag and `HAFAPASS_ROLLOUT_ID` changes to `render.yaml` (or ensure Render Blueprint auto-sync cannot overwrite dashboard edits) so a Blueprint sync never unexpectedly reverts an active rollout.

## Rollout gates (current state)

Until phase 2 extracts the remaining page copy, a buyer who picks 한국어 would
see translated navigation around English pages. So everything is off by
default:

- **Frontend:** only languages in `VITE_ENABLED_LOCALES` can be chosen or
  detected from the browser. A saved choice of a language that is not enabled
  becomes English. With one language the switcher is hidden. The organizer,
  admin and support workspace never shows the switcher, and its dates and
  amounts always use en-US formatting.
- **Browser translation:** `index.html` does not set `translate="no"` for now,
  so buyers can use Chrome or Safari page translation. Phase 2 can restore it
  once HåfaPass translates every page itself.
- **API:** languages outside `HAFAPASS_ENABLED_LOCALES` read as English.
  Organizer wording is served for enabled languages the organizer turned on.
  Nothing calls GT and no machine translation is served unless
  `HAFAPASS_MACHINE_TRANSLATION=true` and both GT variables are set.
- **Credit:** if GT answers out of credit or rate limited (HTTP 402/429 or a
  credit error), the record is marked `unavailable`, nothing retries, buyers see
  English and organizers see "paused" rather than a failure.

To turn a language on: set it in both `VITE_ENABLED_LOCALES` and
`HAFAPASS_ENABLED_LOCALES`; set `HAFAPASS_MACHINE_TRANSLATION=true` once the GT
account has credit, run `bin/rails translations:backfill`, and refresh
already-saved Apple/Google Wallet passes with
`bundle exec rails wallet:refresh_passes` (see **Turning on and rolling back languages** below).

Without the GT variables nothing is sent to GT: builds use the committed locale
files, event text stays English in every language, and the organizer page says
automatic translation is not set up.

## Privacy policy status

General Translation is a subprocessor **only once live catalog uploads (T8) or
runtime machine translation (T9) are enabled after Copa**. Before Copa, all
translation rollout flags stay off (`en` only, `HAFAPASS_MACHINE_TRANSLATION=false`,
blank preview/allowlist/rollout IDs), zero paid GT calls are executed, and no
catalog or event text is uploaded to General Translation.

When runtime machine translation is turned on after Copa, General Translation
receives only the English title, short description, and description of
**published, publicly visible** (or explicitly allowlisted) events and the names
and descriptions of their ticket types. Drafts, hidden (policy-held) events, and
live-money proof events are never sent, and buyer personal data (names, emails,
orders, tickets) is never sent. Interface and email source catalogs are checked
by an explicit payload-hygiene gate (`checkPayloadHygiene`) before any GT CLI
invocation to block secrets and non-placeholder email addresses.

**Status:** Privacy policy subprocessor disclosure (`privacy-scope`) naming
General Translation is still required and must be signed off before production
activation (T9).

## Project-level glossary and GT directives

Use a dedicated General Translation project owned by HåfaPass (not Marianas
Open). GT applies project-level instructions to every catalog and runtime call;
the initial prototype catalogs came from the Marianas Open project, which skewed
“event” toward “tournament” (대회, 大会, 赛事). Configure the dedicated HåfaPass
GT project with these directives before the first post-Copa upload:

- **Domain:** HåfaPass is a local event ticketing platform on Guam covering
  concerts, festivals, community gatherings, workshops, classes, and sports
  events — translate “event” generally, not as “tournament”.
- **Keep unchanged:** Brand names (`HåfaPass`, `Shimizu Technology`), CHamoru
  greetings and terms (`Håfa Adai`, `Guåhan`), Guam village names (e.g.
  `Hagåtña`, `Tumon`, `Tamuning`, `Dededo`, `Yigo`), venue names, street
  addresses, and organizer/person names.
- **Currency & time:** Prices are always in US dollars (`USD` / `$`), and event
  times default to Guam time (`ChST` / `Pacific/Guam`). Never convert currencies
  or invent time zones.
- **Disclosures & fees:** Distinguish the ticketing service fee from government
  taxes. Translate all-in pricing, refund deadlines, transfer rules, and age/ID
  requirements literally and accurately without softening obligations.
- **Placeholders & markup:** Preserve `{{placeholder}}`, `%{placeholder}`, `%@`,
  ICU syntax, link targets, and safe tag names exactly.

## Trusted catalog sync workflow and lock rebind

Catalog generation runs through one trusted workflow,
`.github/workflows/sync-translations.yml`, backed by
`hafapass_frontend/scripts/sync-translations.mjs` and
`hafapass_frontend/scripts/sync-translations-lib.mjs`:

- **Trigger and branch restriction:** `workflow_dispatch` only on
  `refs/heads/main` in `Shimizu-Technology/HafaPass` — never `pull_request`,
  `pull_request_target`, or feature branches, so `GT_API_KEY` and
  `GT_PROJECT_ID` are never exposed to fork PRs or unreviewed branches.
- **Least-privilege isolation:** Workflow-level permissions are `contents: read`
  and checkout uses `persist-credentials: false`. Dry runs (`dry_run=true`)
  never receive `GT_API_KEY` or `GT_PROJECT_ID` in the step environment. Live
  sync runs `npm ci` and `gt` inside the read-only `sync-catalogs` job, uploads
  the validated catalog diff patch, and delegates git push and PR creation to a
  separate `publish-pr` job (`contents: write`, `pull-requests: write`) that
  never sees GT credentials.
- **PR CI trigger behavior:** `publish-pr` uses optional secret
  `TRANSLATIONS_SYNC_TOKEN` (a fine-grained PAT or GitHub App token) when
  configured, falling back to `GITHUB_TOKEN`. Because PRs opened or updated
  with the default `GITHUB_TOKEN` do not automatically trigger GitHub Actions
  PR CI checks, an operator must close and reopen the PR to run required PR
  checks whenever `TRANSLATIONS_SYNC_TOKEN` is unset.
- **Safe defaults:** `dry_run` defaults to `true` (runs payload hygiene +
  offline parity checks with zero GT calls, zero writes, and no GT secrets) and
  `rebind_lock` defaults to `false`.
- **Execution flow (`dry_run=false`):**
  1. Validates every token in `locales` and `release_locales` upfront (unknown
     locale codes fail fast before invoking GT) and rejects `rebind_lock=true`
     on partial locale subsets.
  2. Runs `checkPayloadHygiene` across `en.json`, `en.metadata.json`,
     `en.yml`, `en.metadata.yml`, `ticket_documents.en.yml`, all existing
     translated target catalogs (because pinned `gt@2.16.4` enables
     `--save-local` by default), and `gt.config.json` (`tl` → `fil` mapping and
     all six target locales). Any secret, personal email, or metadata hygiene
     failure aborts before invoking GT.
  3. Snapshots `gt.config.json`, `gt-lock.json`,
     `hafapass_api/config/translation_catalog_manifest.json`, all target
     catalogs, and all English source files (`en.json`, `en.metadata.json`,
     `en.yml`, `en.metadata.yml`, `ticket_documents.en.yml`, and
     `receipt_dates.yml`), recording SHA-256 hashes of every English source file
     and non-requested target catalog.
  4. Runs `npx gt translate --omit-config-ids` (for non-rebind metered
     subset runs such as `ja` or `ko`, passes a temporary subset `--config`
     containing only the requested locales alongside `--locales <subset>` so
     `gt@2.16.4`'s config-union behavior cannot translate sibling locales).
  5. Verifies no English source file, `gt.config.json`, or non-requested target
     catalog was mutated or deleted, validates every generated frontend JSON
     file, Rails email YAML file, and `gt-lock.json` v2 schema with T3's strict
     parser (rejecting YAML aliases), updates
     `hafapass_api/config/translation_catalog_manifest.json` with current
     source/target SHA-256 hashes for the synced locales, and verifies
     `ticket_documents.*.yml` and manifest hashes for any requested
     `release_locales`.
  6. On any GT failure, timeout, English source mutation, rebind mismatch, or
     parity error, restores all snapshotted files atomically, redacts
     credentials from logs, records retry ownership (`@leonshimizu` / release
     lead) in `$GITHUB_STEP_SUMMARY`, and exits non-zero.
  7. On success, passes the validated catalog patch to `publish-pr`, which opens
     or updates one PR containing frontend JSON, `gt-lock.json`, and Rails email
     YAML from the exact same `main` revision.

### Post-Copa `gt-lock.json` rebind procedure (T8 only)

> **Do not run live rebind before Copa.** Pre-Copa testing uses local stubs and
> fixtures only (`hafapass_frontend/src/test/syncTranslations.test.js`). Live
> lock rebind uploads English source catalogs to the dedicated HåfaPass GT
> project and cannot be unsent.

Once Leon confirms funding, provisions scoped `GT_API_KEY` and `GT_PROJECT_ID`
for the dedicated HåfaPass GT project, and verifies payload hygiene:

1. Run `Sync Translations` from `main` with `dry_run=true`, `rebind_lock=true`,
   `locales=all` to confirm payload hygiene and command plan without touching
   GT. (`rebind_lock=true` requires `locales=all` — all six configured target
   locales — so `gt-lock.json` is never rewritten with a partial locale subset
   that fails full `validate()`.)
2. Run `Sync Translations` from `main` with `dry_run=false`, `rebind_lock=true`,
   `locales=all` to cleanly rebind `gt-lock.json` to the dedicated HåfaPass GT
   project. The script removes the old Marianas Open `gt-lock.json`, runs
   `npx gt translate --omit-config-ids --no-save-local --force`, and refuses the
   result unless the new `gt-lock.json` passes full six-locale v2 schema
   validation with a **new `branchId`** different from the prior lockfile.
3. For targeted follow-up or metered per-locale refreshes after the lockfile is
   bound (e.g. `ja`, then `ko`, then `zh`, `zh-Hant`, `tl`, `pt`), run with
   `rebind_lock=false` and `locales=<subset>` so the existing six-locale
   `gt-lock.json` stays intact.
4. Confirm incremental caching and override preservation with a second normal
   run (`rebind_lock=false`, `force=false`) after making a reviewed override;
   `gt translate` uses `--save-local` by default so hand-reviewed edits survive.

## Bootstrap-to-hard-gate transition and offline build parity

Both hosts build and deploy solely from committed, validated catalogs:

- **Netlify (`netlify.toml` and `hafapass_frontend/netlify.toml`):** runs
  `npm run build:no-translate`, which executes `npm run verify:translations`
  (`hafapass_frontend/scripts/verify-catalog-parity.mjs`) before `vite build`.
  It never calls General Translation and never mutates files on disk.
- **Render / Rails (`hafapass_api`):** CI runs
  `bundle exec rails translations:verify_parity`, and Render's
  `preDeployCommand` (`hafapass_api/bin/release-migrate`) runs
  `TranslationCatalogParity.verify!` before `db:migrate`. If an enabled release
  locale is missing or invalid in `config/email_locales/<locale>.yml` or
  `config/locales/ticket_documents.<locale>.yml`, the deploy aborts before
  migrating so Render keeps the last-good release.
- **Source-change staleness approval manifest:**
  `hafapass_api/config/translation_catalog_manifest.json` records SHA-256 hashes
  of English source files and target catalogs for each approved locale. During
  pre-Copa English-only bootstrap (`{"version": 1, "locales": {}}`), manifest
  hash enforcement is inactive. Once a locale is enabled, both Netlify
  (`verify-catalog-parity.mjs`) and Render (`TranslationCatalogParity`) require
  the manifest entry for that locale to match the current English sources and
  target catalogs — so an English wording edit (even with unchanged keys and
  placeholders) fails build/deploy until the locale is re-synced or explicitly
  re-approved offline after human review:
  ```bash
  cd hafapass_frontend
  node scripts/sync-translations.mjs --approve-locales=ja
  ```
  `--approve-locales=<list>` is 100% offline (zero GT calls, zero GT secrets):
  it runs payload hygiene and strict parity across frontend JSON, Rails email
  YAML, and `ticket_documents.<locale>.yml` before updating
  `hafapass_api/config/translation_catalog_manifest.json`.
- **Bootstrap vs. hard gate:** During pre-Copa bootstrap, `RELEASE_GATE_LOCALES`
  is `[]` in both `hafapass_frontend/scripts/translate-safe-lib.mjs` (and
  `parity.test.js`) and `hafapass_api/app/services/translation_catalog_parity.rb`
  (and `ticket_documents_parity_spec.rb`), and all target locales stay disabled.
  English-only `T5a`–`T7c` updates pass while disabled catalogs still pass parse
  integrity, root structure, and markup/link safety checks. Once a locale is
  enabled via `VITE_ENABLED_LOCALES` / `HAFAPASS_ENABLED_LOCALES` (or promoted
  into `RELEASE_GATE_LOCALES` in T8), every source change must ship with
  complete validated frontend JSON, Rails email YAML, and
  `ticket_documents.<locale>.yml` from the same commit or fail build/deploy.

## Cross-deployment revision and rollout-identity gate

Before flipping any translation rollout flag or promoting a locale, run
`scripts/verify-release-revisions.mjs` to prove Render and Netlify are serving
the exact same reviewed commit SHA, rollout IDs, locale posture, allowlist scope
and event IDs, and pinned Netlify deploy ID (required on every step unless
`--allow-unpinned-netlify-deploy` is explicitly passed):

- **Render public health (`GET /api/v1/health`):** adds only `enabled_locales`,
  `preview_locales`, `machine_translation`,
  `machine_translation_allowlist_count`, and `rollout_id` alongside existing
  `status`, `timestamp`, and `revision`. Never exposes event IDs, credentials,
  or malformed raw env values.
- **Render operator rollout status (`GET /api/v1/admin/translations/rollout_status`):**
  platform-admin authenticated (`401`/`403` otherwise,
  `Cache-Control: private, no-store`), returning `revision`, `enabled_locales`,
  `preview_locales`, `machine_translation`,
  `machine_translation_allowlist_scope` (`"all"` when blank, `"allowlist"` when
  non-blank), `machine_translation_allowlist_event_ids` (exact stripped
  non-blank tokens aligned with T1 `#338`'s `GtTranslationService.event_allowed?`
  runtime enforcement, which takes effect once T1 lands),
  `machine_translation_allowlist_count`,
  `machine_translation_allowlist_invalid_count`, and `rollout_id` from the
  serving process.
- **Netlify `/release.json` and HTML shell `<meta>` tags:** emits build-time
  `revision`, `enabled_locales`, `rollout_id`, and `deploy_id` (from Netlify's
  `DEPLOY_ID`) in `/release.json` and atomically embeds the exact same four
  non-secret values as `<meta name="hafapass-revision">`,
  `<meta name="hafapass-deploy-id">`, `<meta name="hafapass-rollout-id">`, and
  `<meta name="hafapass-enabled-locales">` in `index.html`.
  `verify-release-revisions.mjs` requires all four HTML `<meta>` tags to match
  both `/release.json` and the expected values (even when
  `--allow-unpinned-netlify-deploy` is used), catching any mixed mid-promotion
  deployment.
- **Aligning Netlify to the exact target SHA after backend-only merges:**
  `hafapass_frontend/scripts/netlify-ignore-build.sh` skips production Netlify
  builds (saving deploy credits) whenever `git diff $CACHED_COMMIT_REF $COMMIT_REF`
  has no frontend/Netlify changes. After one or more backend-only merges,
  Netlify's published `/release.json` will therefore lag `main` until rebuilt.
  Before running `verify-release-revisions.mjs` for any rollout flip or env-var
  change, bring Netlify onto the exact target SHA either by shipping a release
  commit that touches `hafapass_frontend/` or by triggering **"Clear cache and
  deploy site"** in Netlify (clearing the build cache makes `$CACHED_COMMIT_REF`
  match `$COMMIT_REF`, so `netlify-ignore-build.sh` exits `1` and runs the
  build; build hooks also bypass `ignore`, whereas plain cached UI "Deploy site"
  should be verified before relying on it). Instant rollbacks via Netlify
  **"Publish deploy"** switch to a prior deploy without running a build.

Example verification command:

```bash
printf 'Admin token: ' >&2; IFS= read -r -s HAFAPASS_ADMIN_TOKEN && echo >&2 && export HAFAPASS_ADMIN_TOKEN
node scripts/verify-release-revisions.mjs \
  --expected-sha="<candidate-git-sha>" \
  --expected-render-rollout-id="rollout-2027-02-01-step1" \
  --expected-netlify-rollout-id="rollout-2027-02-01-step0" \
  --expected-render-locales="en" \
  --expected-render-preview-locales="ja" \
  --expected-netlify-locales="en" \
  --expected-machine-translation="true" \
  --expected-allowlist-scope="allowlist" \
  --expected-allowlist-event-ids="101,202" \
  --expected-netlify-deploy-id="<pinned-reviewed-netlify-deploy-id>"
unset HAFAPASS_ADMIN_TOKEN
```

- **Bearer token handling:** `verify-release-revisions.mjs` reads the admin
  bearer token ONLY from `HAFAPASS_ADMIN_TOKEN` (no `--admin-token` CLI flag, so
  tokens never appear in process `argv`). Reading the token with a hidden
  `read -r -s` prompt and running `unset HAFAPASS_ADMIN_TOKEN` afterward also
  keeps the token out of shell history and the interactive shell environment.
  Clerk session tokens are short-lived (typically ~60 seconds); mint a fresh
  admin token immediately before running the command.
- **Allowlist scope:** `--expected-allowlist-scope` (or
  `EXPECTED_ALLOWLIST_SCOPE`) accepts `"all"` or `"allowlist"` (optional; when
  omitted, inferred as `"all"` when `--expected-allowlist-event-ids` is empty
  and `"allowlist"` when non-empty, and rejected if the explicit scope
  contradicts the event ID list).
- **Pinned Netlify deploy ID:** `--expected-netlify-deploy-id` (or
  `EXPECTED_NETLIFY_DEPLOY_ID`) is required on every step by default (not only
  Render-only steps) so an unapproved Netlify promotion cannot slip through.
  Pass `--allow-unpinned-netlify-deploy` only when deliberately skipping
  deploy-ID pinning (emits a visible warning).

Each approved rollout step assigns a fresh opaque `HAFAPASS_ROLLOUT_ID` in the
same Render env change (and Netlify build env when Netlify changes; remember to
commit `render.yaml` updates or prevent Blueprint auto-sync from overwriting
dashboard flips). The gate fails non-zero if either host is unreachable/failing,
either host lags on an older SHA, a live deployment has the expected SHA but
stale locale/flag config, a restarted old Render deployment keeps an old
`rollout_id`, the allowlist scope mismatches (`"all"` vs `"allowlist"`), invalid
allowlist tokens are present, the allowlist has the expected count but a
different event ID, or Netlify serves a different `deploy_id` than the pinned
reviewed deploy.

## Interface text (frontend)

Files, all in `hafapass_frontend/`:

- `src/locales/en.json` — the English source. Developers edit only this file.
- `src/locales/en.metadata.json` — optional per-key context for translators
  (for example, that the service fee is not a tax and that “event” includes
  sports alongside concerts, festivals, classes and community events). Add context for anything ambiguous.
- `src/locales/{ko,ja,zh-Hant,zh,tl}.json` — generated. Do not hand-edit except
  for corrections; the next CLI run uploads local edits and keeps them.
- `gt.config.json` — locales, the `tl` → `fil` mapping, and the files to
  translate (JSON and the API's email YAML).
- `gt-lock.json` — the CLI's record of what was translated. Commit it with the
  locale files.
- `scripts/translate-safe.mjs` (logic in `scripts/translate-safe-lib.mjs`) —
  runs `gt translate` when the credentials are present, with a 120-second
  timeout. Afterwards every generated JSON file must parse and keep each key's
  `{{placeholders}}`, and every email YAML file must keep the `emails:` root and
  the same `%{placeholders}`. On a failure, a timeout or invalid output, all
  translation files and `gt-lock.json` are restored to the committed versions
  and the build continues. It never fails the build and never ships
  unvalidated JSON.

Commands:

```bash
cd hafapass_frontend
npm run verify:translations # offline strict parity gate (zero GT calls, zero writes)
npm run build:no-translate  # verify:translations + vite build (used by Netlify & CI)
npm run translate           # translate changed keys locally (post-Copa, needs GT creds)
npm run translate -- --force # retranslate everything (post-Copa)
npm run build               # runs translate:safe first, then vite build
```

Netlify runs `npm run build:no-translate`, so deploys verify committed catalog
parity offline and never call General Translation, even if `GT_API_KEY` is set
on the site. Translations are generated deliberately via
`.github/workflows/sync-translations.yml`, reviewed, and committed; both hosts
deploy solely from committed, validated catalogs. Commit `gt-lock.json` with the
reviewed locale files so later sync runs, CI, and Rails email/document copy all
start from the same source revision.

Runtime (`src/i18n.js`): react-i18next with English bundled and the other
languages as separate chunks loaded on demand. Detection order is the saved
choice (`localStorage` key `i18nextLng`), then the browser languages, then
English, limited to enabled languages (see Rollout gates). Changing the
language updates `<html lang>`, and the home, event list and event pages reload
their event text in the new language (`src/hooks/useContentLanguage.js`).

Dates and money: `src/utils/eventTime.js` and `src/utils/money.js` format with
the active language through `Intl`, always in the event's own time zone
(default `Pacific/Guam`) and always in US dollars. `src/utils/locale.js` holds
the language list and the active-language state used by those helpers.

Every API request sends the active language as `Accept-Language`
(`src/api/client.js`). The API also accepts `?locale=`.

## Buyer emails (API)

Every buyer transactional email takes its copy from
`hafapass_api/config/email_locales/<locale>.yml`: order confirmation, ticket,
refund, event change, event update, ticket transfer, waitlist notification and
offer, waiver, ticket and event reminders, order recovery, guest list, event
alert confirmation, and the privacy request code and confirmation. Staff and
organizer emails (invitations, verification, payouts, fee notices), the box
office payment link (box office orders stay English) and organizer marketing
mail stay English-only with inline copy in `EmailService`.

- `en.yml` is the source; `en.metadata.yml` gives translators context.
- The files have no locale root key (`emails:` is the top level) so the `gt`
  CLI translates values without touching keys. `config/locales/emails.rb`
  loads them into Rails I18n by file name.
- A translated string that does not keep exactly the English `%{placeholders}`
  (or a list that changes length) is ignored, and English is used for it. A
  spec (`spec/services/email_localization_spec.rb`) also fails if a committed
  translation breaks a placeholder.
- Copy is plain text. `EmailService` escapes every value and inserts links
  itself, so translations cannot inject HTML.
- `EmailService#t` checks each string again when it renders: a translation that
  is missing, blank (including Unicode whitespace) or has different
  placeholders renders in English, so a partly translated language never shows
  "translation missing". `<html lang>` names the language the email was
  rendered in (`en` when the locale is disabled or not recorded).
- Venue times say "Guam time" (`emails.formats.guam_time`) in the email
  language; other zones show their abbreviation, such as EDT.
- Organizer and venue names, ticket names, order numbers, codes and links are
  never translated. An event update's message is sent exactly as the organizer
  wrote it; only the subject, heading, sender line and link around it follow
  the buyer's language.
- The standard age-policy notices (photo ID, no refund) use the email language;
  any other recorded notice is shown as stored.

The language comes from the record the email is about, captured when the buyer
created it:

| Record | Column | Set by |
| --- | --- | --- |
| `orders` | `locale` | Online checkout (`POST /orders`). Box office, cash and guest-list orders stay English. |
| `waitlist_entries` | `locale` | Joining a waitlist. |
| `ticket_transfers` | `locale` | The sender's language when starting a transfer. |

Emails without a single record of their own resolve the language like this,
and use English whenever no reliable buyer language exists:

| Email | Language |
| --- | --- |
| Order recovery (one order) | That order's `locale`. |
| Order recovery (several orders) | The `locale` every listed order shares; English if they differ, so one email never mixes languages. |
| Event reminder | The account's latest order (`completed`, `partially_refunded`, or `refunded`) for that event; English if there is none (accounts have no saved language). |
| Event update | The order's `locale` when the email goes to that order's buyer; English for other ticket holders. |
| Privacy request code and confirmation | The linked order's `locale` while the requester is still its buyer; English for account requests or after anonymization. |
| Guest list | English: organizer staff add guests, who never choose a language. |
| Event alert confirmation | English: alert sign-ups record no language. |

Background jobs never read request headers to pick a language. Non-email Rails
API error strings (`config/locales/en.yml` waiting-room admission message and
`config/locales/passes.en.yml` checkout/transfer error strings) remain outside
the email catalog and are mapped to buyer UI copy via structured frontend error
codes (`T5b`/`T6b`).

Existing rows were given `en`, so emails about earlier purchases are unchanged.
Event titles in these emails use the record's language too. Transfer emails
use the sender's recorded language and include English acceptance instructions
for recipients. A missing or disabled locale falls back to English. Deadlines (transfer and waitlist-offer expiry) include the time zone.

Issued tickets use the organizer's own ticket names everywhere (emails, PDFs,
My Tickets, the ticket page and door lists) so buyers and door staff see the
same words. Only the event page shows translated ticket names, with "Show
original".

There is no build step on Render: generate the email translations with
`npm run translate` in `hafapass_frontend` and commit the YAML files.

## Organizer event text (API)

Organizers write in English. When machine translation is on (see Rollout
gates), saving a published, publicly visible event or its ticket types queues
`TranslateRecordJob` (queue `low`) for the fields that changed. Publishing an
event queues every field of the event and its ticket types; drafts are never
sent:

| Model | Translated | Left as written |
| --- | --- | --- |
| `Event` | `title`, `short_description`, `description` | Venue name, address and village (proper nouns and directions must match maps and signs). |
| `TicketType` | `name`, `description` | |

How it works:

- `Translatable` (`app/models/concerns/translatable.rb`) records the changed
  fields before save and queues the job after commit. Without the switch and
  credentials it does nothing.
- `GtTranslationService` posts each field to
  `https://runtime2.gtx.dev/v2/translate`, one request per target locale, with
  context telling GT to keep names of people, venues, villages, brands and
  CHamoru words as written.
- Results are stored in the record's `translations` JSONB column as
  `{ field => { "_digest" => <hash of the English>, locale => text } }`, and
  `translation_status` can be `untranslated`, `pending`, `translated`, `withheld`,
  `failed` or `unavailable` (GT out of credit or rate limited).
- A translation is only shown while its digest matches the current English,
  so an edit never shows an outdated translation while the new one is made.
- The job works locale by locale and is idempotent: only locales missing a
  current translation are requested (unless forced); results merge into the
  existing translations, so a locale GT does not return keeps its previous
  good translation; and a result is discarded if the English changed again
  while it was in flight. GT errors retry 4 times with back-off, then mark the
  record `failed`, but never over a translation another job already completed.

Only publicly visible events with no active policy hold and their public ticket
types are eligible for runtime translation. Enqueue and each provider request
check `HAFAPASS_MACHINE_TRANSLATION_EVENT_IDS` against the event ID, including
for ticket types. Use a comma-separated list of event IDs to restrict dispatch.
A blank or unset list permits all otherwise eligible events. The job reloads
the record before each locale, skips fields whose English has changed, and
continues translating untouched fields.
Translation writes invalidate the public event cache after commit.

For Japanese rehearsal, an explicitly allowlisted event can use
`HAFAPASS_LOCALE_PREVIEW_LOCALES=ja` while `HAFAPASS_ENABLED_LOCALES=en`. With
machine translation enabled and configured, a platform admin can use their
verified bearer session on `GET /api/v1/events/:slug?locale=ja`. The response is
private and non-cacheable. Draft previews, proof reads and promo-code reads
are outside this path. Buyer locale negotiation and order, waitlist, transfer
and waiver language use the public locale switch. The preview locale list
defaults to empty.

Organizer titles and descriptions, including ticket descriptions and catalog
examples, must omit personal contact details, private links and access codes.
Use generic wording or a public venue name. Before dispatch, detected email
addresses, phone-like numbers, URLs and social handles cause the entire field
to be withheld and the original English to serve as fallback. A withheld
field stores only its English digest and a withholding marker. It contributes
no locale coverage. Once all other fields are finished, the record settles
as `withheld` without a provider retry. A clean edit gets a new digest and can
be translated normally. This pattern
check catches common accidental disclosures. Organizers must also omit
personal details that cannot be recognized from text alone. Runtime requests
carry only allowlisted event or ticket text and static context for that record
type. Recipient names, delivery links, QR codes, tokens and order data are
interpolated locally from templates. Catalog examples are outside runtime
organizer-field dispatch.

What buyers see (`GET /events`, `GET /events/:slug`), in this order of
precedence:

1. The organizer's own wording for that language (`localized_content`, for
   languages the organizer turned on under **Sales tools → Public languages**).
2. The current machine translation.
3. The English original.

Responses include `content_locale`, `machine_translated`, and
`original_content` (the English title and descriptions; ticket types have
`original_name` and `original_description`) so the page can show
“Translated automatically · Show original”. The frontend pieces for that are
`src/hooks/useTranslatedContent.js` and
`src/components/MachineTranslationNotice.jsx`. Responses vary by
`Accept-Language`.

Retranslation and backfill:

- Organizers: **Translate again** in Sales tools → Public languages
  (`POST /api/v1/organizer/events/:id/retranslate`, needs edit-content
  permission).
- Platform admins: `POST /api/v1/admin/events/:id/retranslate`.
- Both retranslate the event and its ticket types. They are refused for drafts,
  for 5 minutes after the last request, and while a request is still pending
  (up to 30 minutes), returning HTTP 429 `recently_requested`.
- The organizer page polls the status every 5 seconds while a translation is
  pending. Organizer wording remembers which English it was written for and is
  marked "English changed since you wrote this" when that English is edited.
- `bin/rails translations:backfill` inspects eligible public events and ticket
  types across all `translation_status` values (including `translated`) for
  missing target-locale coverage, stale English digests, `failed`/`unavailable`
  rows, and stuck `pending` rows while leaving fresh in-flight `pending` jobs
  alone. Supports `LOCALES=ja` (or comma-separated target locales; defaults to
  non-English `HAFAPASS_ENABLED_LOCALES` and allows configured
  `HAFAPASS_LOCALE_PREVIEW_LOCALES` for allowlisted events), `EVENT_IDS=1,2`
  (applied to both events and their ticket types, reporting any skipped
  requested event IDs with their reason such as `not_found`,
  `ineligible_status`, `outside_allowlist`, `fresh_pending`, `already_complete`,
  or `limit_reached`), `LIMIT=N` (eligible incomplete event units counted after
  eligibility and coverage filtering, including ticket-only gaps under
  already-complete events), and `DRY_RUN=true` (offline zero-request, zero-write
  estimate of eligible events inspected, incomplete event units, records,
  missing `(locale, field)` pairs, withheld contact-details fields, and
  per-`(locale, field)` source text token volume excluding JSON/context
  overhead; blank `DRY_RUN=` is rejected so an unset shell variable cannot
  trigger a live run).
  - Offline pre-Copa dry runs work under default `en`-only flags by passing
    explicit target locales (`DRY_RUN=true LOCALES=ja bin/rails translations:backfill`,
    which prints a note that `ja` is not currently enabled/previewed), or by
    enabling target locales in the command environment
    (`HAFAPASS_ENABLED_LOCALES=en,ja DRY_RUN=true bin/rails translations:backfill`).
  - Live bounded-locale runs print `covered [<locales>] (status: untranslated;
    other target locales pending)` when requested locales succeed while other
    enabled target locales remain pending, and `translated` or `withheld` once a
    record is globally resolved. Live runs stop immediately on the first
    out-of-credit or rate-limit answer (persisting any earlier completed locales
    before aborting). `bin/rails translations:status` counts records by status.

## PDFs

Ticket and door-list PDFs embed Noto Sans plus Noto Sans JP, KR, TC and SC and
Noto Emoji (`hafapass_api/app/assets/fonts/tickets`, SIL Open Font License; see
the README there). `PdfFonts` loads only the fallback fonts the text needs and
puts the font for the text's language first. A ticket PDF still refuses
characters no bundled font has (the download and email paths fall back to a
notice); the emergency door list always prints and shows them as `?`.

## Copa document and email coverage

Ticket PDF and Apple/Google Wallet labels use the purchase language when enabled. Japanese,
Korean and Brazilian Portuguese use `config/locales/ticket_documents.*.yml`.
Organizer-entered proper names and the QR stay unchanged. Other languages fall
back to the English document labels. Portuguese API support and the core
confirmation, ticket, receipt, refund and transfer email catalog are in place.
The buyer switch recognizes Brazilian Portuguese. Core event, pricing,
checkout and payment strings have draft translations in all three languages.
Some event details, checkout errors and downstream buyer screens still fall
back to English. Keep the rollout settings off until the complete buyer flow
is tested in each language. The Portuguese catalog is hand-maintained until
a full General Translation run is approved.

For native-speaker review, prioritize the all-in fee and seller disclosures,
refund timing and payment-method language, transfer sign-in and expiry,
rehearsal/admission labels, and wallet states for a replaced, suspended or
cancelled ticket. Review Brazilian Portuguese wording for a Guam audience and
preserve USD and Guam time. Re-test PDF glyphs and wallet presentation on
devices with the actual providers after text review.

## Policies

Policy text is English and authoritative. When the app is in another language,
policy pages say that the English version governs
(`PolicyLanguageNotice`). Translated policy summaries are out of scope for now.

## Adding a language

1. Add the code to `LANGUAGES` in `hafapass_frontend/src/utils/locale.js`
   (native label, English name, `Intl` and `html` tags) and teach
   `normalizeLanguage` any browser tags that should map to it.
2. Add it to `locales` in `hafapass_frontend/gt.config.json` (plus a
   `customMapping` entry if GT uses a different code).
3. Add it to `AppLocale::SUPPORTED` (and `normalize`) in
   `hafapass_api/app/services/app_locale.rb` and to
   `config.i18n.available_locales` in `hafapass_api/config/application.rb`.
4. Run `npm run translate`, review the new files, and commit them with
   `gt-lock.json`.
5. Run `bin/rails translations:backfill` so existing events get the new
   language.
6. Turn it on for buyers by adding it to `VITE_ENABLED_LOCALES` (Netlify) and
   `HAFAPASS_ENABLED_LOCALES` (Render).

## CHamoru plan

CHamoru should be translated by people, not machine translation. The plan:

1. Recruit CHamoru translators and reviewers (for example through the
   Kumisión i Fino' CHamoru) and agree on terms for ticketing words.
2. Translate `en.json` into `ch.json` and `en.yml` into
   `config/email_locales/ch.yml` by hand, keeping keys and placeholders.
3. Add `ch` to the frontend `LANGUAGES` list (and `normalizeLanguage`), to
   `AppLocale::SUPPORTED` and `AppLocale.normalize`, and to
   `config.i18n.available_locales`. Keep it out of `gt.config.json` and change
   `AppLocale::TRANSLATION_TARGETS` to exclude it explicitly (it is currently
   derived from `SUPPORTED`), so neither the CLI nor the translation job
   overwrites human work.
4. Organizers can already enter their own CHamoru wording for events that had
   it enabled; that content stays valid and is shown once `ch` is offered.

## Turning on and rolling back languages

### Activation

After translation credit is restored:

- Set `VITE_ENABLED_LOCALES` and `HAFAPASS_ENABLED_LOCALES` to the same language list.
- Set `HAFAPASS_MACHINE_TRANSLATION=true` on the API and worker.
- In `hafapass_frontend`, run `npm run translate -- --force`, review the generated files, and commit them with `gt-lock.json`.
- In `hafapass_api`, dry-run and execute the organizer-text backfill (defaults to non-English `HAFAPASS_ENABLED_LOCALES`, or scope with `LOCALES=ja`, `EVENT_IDS=1,2`, `LIMIT=N`):
  ```bash
  cd hafapass_api
  DRY_RUN=true LOCALES=ja bin/rails translations:backfill
  LOCALES=ja bin/rails translations:backfill
  ```
- Refresh already-saved Apple and Google Wallet passes (toggling `HAFAPASS_ENABLED_LOCALES` or `HAFAPASS_MACHINE_TRANSLATION` changes the effective labels/titles rendered for existing passes without touching event rows):
  ```bash
  cd hafapass_api
  DRY_RUN=true bundle exec rails wallet:refresh_passes
  bundle exec rails wallet:refresh_passes
  ```
  You can optionally narrow the fan-out with positive integer `EVENT_IDS=1,2` and/or supported non-English `LOCALES=ja,ko` (blank or invalid values for `DRY_RUN`, `EVENT_IDS`, or `LOCALES` abort without enqueuing jobs).
- Spot-check discovery, event details, checkout, ticket recovery, confirmation, wallet passes, and ticket transfers in each language on desktop and mobile.

### Rollback

When disabling a locale in `VITE_ENABLED_LOCALES` / `HAFAPASS_ENABLED_LOCALES` or turning off `HAFAPASS_MACHINE_TRANSLATION=false`:

- Update the environment flags with a fresh `HAFAPASS_ROLLOUT_ID`, deploy both hosts, and confirm both hosts match via `scripts/verify-release-revisions.mjs`.
- Refresh already-saved Apple and Google Wallet passes so passes issued before the rollback revert to English labels/titles (or organizer-entered wording):
  ```bash
  cd hafapass_api
  DRY_RUN=true bundle exec rails wallet:refresh_passes
  bundle exec rails wallet:refresh_passes
  # Or scope to specific rolled-back locales / events:
  # LOCALES=ja EVENT_IDS=1,2 bundle exec rails wallet:refresh_passes
  ```
