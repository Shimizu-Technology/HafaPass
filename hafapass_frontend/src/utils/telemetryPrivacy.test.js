import { describe, expect, it } from 'vitest'
import { monitoringPath, scrubTelemetry } from './telemetryPrivacy'

describe('telemetry privacy', () => {
  it('redacts signed Rails ticket paths, even when they are not UUIDs', () => {
    const credential = 'eyJfcmFpbHMiOnsibWVzc2FnZSI6Ik1UST0ifX0--signed-secret'
    expect(monitoringPath(`/tickets/${credential}?order=42&guest_token=bearer`)).toBe('/tickets/:id')
    expect(monitoringPath(`/orders/42/tickets/7/rotate_scan`)).toBe('/orders/:id/tickets/:id/rotate_scan')
  })

  it('scrubs request headers, breadcrumbs, and transactions before they leave the browser', () => {
    const event = { request: { url: 'https://app.invalid/tickets/signed-ticket?guest_token=secret', headers: { Authorization: 'Bearer secret', Cookie: 'session=secret' } }, breadcrumbs: [{ data: { from: '/ticket-transfers/accept?token=secret', to: '/tickets/signed-ticket' } }], transaction: '/tickets/signed-ticket', extra: { buyer_email: 'buyer@private.invalid' } }
    const serialized = JSON.stringify(scrubTelemetry(event))
    expect(serialized).not.toContain('secret')
    expect(serialized).not.toContain('signed-ticket')
    expect(serialized).not.toContain('buyer@private.invalid')
  })

  it('redacts TIN and tax fields without over-redacting keys that merely contain "tin"', () => {
    const scrubbed = scrubTelemetry({ tin: '123456789', tin_last_four: '6789', tinValue: '123456789', organizerTin: '123456789', tinLastFour: '6789', TIN: '123456789', taxpayer_id: '1', tax_information: { tin: 'x' }, destination: '/events/1', setting: 'on', meeting: 'yes', string: 'plain' })
    expect(scrubbed.tin).toBe('[redacted]')
    expect(scrubbed.tin_last_four).toBe('[redacted]')
    expect(scrubbed.tinValue).toBe('[redacted]')
    expect(scrubbed.organizerTin).toBe('[redacted]')
    expect(scrubbed.tinLastFour).toBe('[redacted]')
    expect(scrubbed.TIN).toBe('[redacted]')
    expect(scrubbed.taxpayer_id).toBe('[redacted]')
    expect(scrubbed.tax_information).toBe('[redacted]')
    expect(scrubbed.destination).toBe('/events/1')
    expect(scrubbed.setting).toBe('on')
    expect(scrubbed.meeting).toBe('yes')
    expect(scrubbed.string).toBe('plain')
  })

  it('scrubs auth redirect destinations, scanner invite tokens, and waiver sign-later tokens from telemetry payloads', () => {
    const secret = 'scanner-secret-token-xyz'
    const waiverSecret = 'waiver-secret-token-abc'
    const scrubbed = scrubTelemetry({
      returnTo: `/scanner-invites/join#token=${secret}`,
      redirect_url: `/scanner-invites/join/?token=${secret}`,
      message: `Redirected from /scanner-invites/join#token=${secret} and /waivers/sign#token=${waiverSecret}`,
      url: `https://hafapass.app/waivers/sign#token=${waiverSecret}`,
    })
    const serialized = JSON.stringify(scrubbed)
    expect(serialized).not.toContain(secret)
    expect(serialized).not.toContain(waiverSecret)
    expect(scrubbed.returnTo).toBe('[redacted]')
    expect(scrubbed.redirect_url).toBe('[redacted]')
    expect(scrubbed.url).toBe('https://hafapass.app/waivers/sign')
  })
})
