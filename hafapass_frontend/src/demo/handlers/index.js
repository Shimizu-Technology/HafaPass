// Demo handler registry. The adapter tries these in order BEFORE its built-in
// buyer routes; the first one that returns something other than `undefined`
// answers the request. To add a feature, create `./<feature>.js` exporting
// `handle(ctx)` and add ONE import + ONE list entry below (see ../README.md).
import * as boxOfficeCard from './box-office-card'
import * as boxOfficePrint from './box-office-print'
import * as doorKit from './door-kit'
import * as monitoring from './monitoring'
import * as cpaExport from './cpa-export'
import * as reEntry from './re-entry'
import * as emailCampaigns from './email-campaigns'
import * as baseline from './baseline'
import * as payouts from './payouts'

export const DEMO_HANDLERS = [
  boxOfficeCard,
  boxOfficePrint,
  doorKit,
  monitoring,
  payouts,
  cpaExport,
  reEntry,
  emailCampaigns,
  baseline,
]
