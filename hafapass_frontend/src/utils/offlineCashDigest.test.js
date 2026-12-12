import { describe, expect, it } from 'vitest'
import { canonicalRecordLine, normalizeOccurredAt, pureSha256Hex, sha256Hex } from './offlineCashDigest'

// Shared fixed vector: the identical payload and hex digest are asserted in
// hafapass_api/spec/services/commerce/offline_cash/handoff_spec.rb.
const PACK = { id: 15 }
const RECORD = {
  key: 'box-office-aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa',
  occurred_at: '2026-12-02T01:30:00.123Z',
  tendered_cents: 2000, change_cents: 300,
  line_items: [{ ticket_type_id: 31, quantity: 1, unit_price_cents: 1700 }],
}
const UUID = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
const CANONICAL = '15|aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa|2026-12-02T01:30:00.123Z|2000|300|31:1'
const VECTOR_DIGEST = '8959cfaf39ea0ed139ffd865076f71ef9c4eff01f706e4f4d8d3fcb7de18c41e'

describe('offline cash seal digest', () => {
  it('builds the canonical line with a millisecond UTC timestamp', () => {
    expect(canonicalRecordLine(PACK, RECORD, UUID)).toBe(CANONICAL)
  })

  it('normalizes offsets, microseconds and an upper-case uuid to the same line', () => {
    expect(normalizeOccurredAt('2026-12-02T11:30:00.123+10:00')).toBe('2026-12-02T01:30:00.123Z')
    const variant = { ...RECORD, occurred_at: '2026-12-02T01:30:00.123456Z' }
    expect(canonicalRecordLine(PACK, variant, UUID.toUpperCase())).toBe(CANONICAL)
  })

  it('hashes the fixed vector to the exact digest the server expects', async () => {
    expect(await sha256Hex(CANONICAL)).toBe(VECTOR_DIGEST)
    expect(pureSha256Hex(CANONICAL)).toBe(VECTOR_DIGEST)
  })

  it('pure SHA-256 matches the RFC 6234 vectors', () => {
    expect(pureSha256Hex('abc')).toBe('ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad')
    expect(pureSha256Hex('')).toBe('e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855')
    expect(pureSha256Hex('abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq'))
      .toBe('248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1')
  })
})
