import { describe, it, expect } from 'vitest'
import {
  normalizeRosterCell,
  parseCsvText,
  suggestColumnMapping,
  extractDistinctStatusValues,
} from './rosterCsvMapper'

describe('rosterCsvMapper', () => {
  it('preserves a leading comma-only logical record as the header row to match Rails CSV', () => {
    const csv = ',\nFull Name,Email\nAlice Cruz,alice@example.test\n'
    const parsed = parseCsvText(csv)

    expect(parsed.columnCount).toBe(2)
    expect(parsed.headers).toEqual(['', ''])
    expect(parsed.dataRows).toEqual([
      ['Full Name', 'Email'],
      ['Alice Cruz', 'alice@example.test'],
    ])
  })

  it('rejects a leading empty line as missing headers to match Rails CSV', () => {
    const csv = '\nFull Name,Email\nAlice Cruz,alice@example.test\n'
    const parsed = parseCsvText(csv)

    expect(parsed).toEqual({ headers: [], dataRows: [], columnCount: 0, exceededMaxColumns: false, exceededMaxRows: false })
  })

  it('skips ASCII-blank data rows after the header but preserves non-ASCII whitespace rows like Rails String#strip', () => {
    const csv = 'Full Name,Email\n,\n   ,\t \n\u00A0,\nAlice Cruz,alice@example.test\n'
    const parsed = parseCsvText(csv)

    expect(parsed.headers).toEqual(['Full Name', 'Email'])
    expect(parsed.dataRows).toEqual([
      ['\u00A0', ''],
      ['Alice Cruz', 'alice@example.test'],
    ])
  })

  it('normalizes status values with the same ASCII whitespace rules as Rails String#strip', () => {
    const csv = '\uFEFFFull Name,Status\nAlice, Confirmed \nBob,Confirmed\u00A0\nCara,   \nDave,Confirmed\u3000\n'
    const parsed = parseCsvText(csv)
    const mapping = suggestColumnMapping(parsed.headers)

    expect(mapping.full_name_column).toBe('0')
    expect(mapping.status_column).toBe('1')

    const statuses = extractDistinctStatusValues(parsed.dataRows, mapping.status_column)
    expect(statuses).toHaveLength(3)
    expect(statuses).toEqual(expect.arrayContaining([
      { value: 'Confirmed', count: 1 },
      { value: 'Confirmed\u00A0', count: 1 },
      { value: 'Confirmed\u3000', count: 1 },
    ]))
    expect(normalizeRosterCell('  Confirmed\u00A0 ')).toBe('Confirmed\u00A0')
    expect(normalizeRosterCell(' \t Confirmed \r\n ')).toBe('Confirmed')
  })

  it('normalizes hyphenated alias candidates so E-Mail, E-Mail Address, and Email headers all match', () => {
    expect(suggestColumnMapping(['Full Name', 'E-Mail']).email_column).toBe('1')
    expect(suggestColumnMapping(['Full Name', 'E-Mail Address']).email_column).toBe('1')
    expect(suggestColumnMapping(['Full Name', 'Email']).email_column).toBe('1')
  })

  it('stops parsing immediately at the 61st field even on an otherwise blank data record', () => {
    const wideBlankLine = ','.repeat(10_000)
    const csv = `Full Name,Email\nAlice Cruz,alice@example.test\n${wideBlankLine}\n`
    const parsed = parseCsvText(csv)

    expect(parsed.exceededMaxColumns).toBe(true)
    expect(parsed.columnCount).toBe(61)
    expect(parsed.dataRows).toEqual([])
  })

  it('skips empty data records streaming without retaining them while keeping valid data rows', () => {
    const csv = `Full Name,Email\nAlice Cruz,alice@example.test\n${'\n'.repeat(20_000)}Bob Lee,bob@example.test\n`
    const parsed = parseCsvText(csv)

    expect(parsed.exceededMaxColumns).toBe(false)
    expect(parsed.headers).toEqual(['Full Name', 'Email'])
    expect(parsed.dataRows).toEqual([
      ['Alice Cruz', 'alice@example.test'],
      ['Bob Lee', 'bob@example.test'],
    ])
    expect(parsed.exceededMaxRows).toBe(false)
  })

  it('stops collecting rows at maxDataRows + 1 nonblank records while still skipping blank lines', () => {
    const exactCsv = [
      'Full Name,Email',
      'Row 1,r1@example.test',
      '   ,  ',
      'Row 2,r2@example.test',
      '',
      'Row 3,r3@example.test',
    ].join('\n')
    const exactParsed = parseCsvText(exactCsv, { maxDataRows: 3 })
    expect(exactParsed.exceededMaxRows).toBe(false)
    expect(exactParsed.dataRows).toHaveLength(3)

    const overflowCsv = [
      'Full Name,Email',
      'Row 1,r1@example.test',
      '   ',
      'Row 2,r2@example.test',
      'Row 3,r3@example.test',
      'Row 4,r4@example.test',
      'Row 5,r5@example.test',
    ].join('\n')
    const overflowParsed = parseCsvText(overflowCsv, { maxDataRows: 3 })
    expect(overflowParsed.exceededMaxRows).toBe(true)
    expect(overflowParsed.dataRows).toEqual([])
    expect(overflowParsed.headers).toEqual(['Full Name', 'Email'])
  })
})
