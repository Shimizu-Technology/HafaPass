import { readFileSync } from 'node:fs'
import { resolve } from 'node:path'
import { expect, it } from 'vitest'
import en from '../locales/en.json'

it('has localized guidance for every scanner denial code', () => {
  const readApi = path => readFileSync(resolve(import.meta.dirname, '../../../hafapass_api/app', path), 'utf8')
  const reconciler = readApi('services/admissions/reconciler.rb')
  const ticket = readApi('models/ticket.rb').split('def admission_block_reason')[1].split('def admission_allowed?')[0]
  const codes = [
    ...reconciler.matchAll(/reason_code: "([a-z_]+)"|return "([a-z_]+)"|return \[nil, (?:nil|entry|ticket), "([a-z_]+)"\]|return \[ticket, entry, "([a-z_]+)"\]/g),
    ...ticket.matchAll(/return "([a-z_]+)"/g),
  ].map(match => match.slice(1).find(Boolean))
  // The server accepts the ID denial as a recorded door action.
  const accepted = new Set(['admitted', 'exited', 're_entered', 'admission_reversed', 'id_denied'])
  const denials = [...new Set(codes)].filter(code => !accepted.has(code))
  expect(denials).toContain('device_authorization_expired')
  expect(denials).toContain('pass_container')
  for (const code of denials) {
    expect(en.scannerRejected.reasons[code], code).toMatch(/^[A-Z].+\.$/)
  }
})
