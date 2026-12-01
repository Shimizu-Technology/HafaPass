import { afterEach, describe, expect, it, vi } from 'vitest'
import {
  calculateTender,
  findLocationEntry,
  normalizeLocationEntries,
  normalizeLocations,
  parseDollarInput,
  readStoredLocation,
  writeStoredLocation,
} from './cashTender'

describe('cashTender utilities', () => {
  afterEach(() => {
    window.localStorage.clear()
    vi.restoreAllMocks()
  })

  describe('parseDollarInput', () => {
    it('parses whole dollars, decimals, leading dollar sign and cents without float drift', () => {
      expect(parseDollarInput('')).toBeNull()
      expect(parseDollarInput('   ')).toBeNull()
      expect(parseDollarInput('20')).toBe(2000)
      expect(parseDollarInput('$50')).toBe(5000)
      expect(parseDollarInput('19.99')).toBe(1999)
      expect(parseDollarInput('$17.5')).toBe(1750)
      expect(parseDollarInput('.50')).toBe(50)
      expect(parseDollarInput('0')).toBe(0)
      expect(parseDollarInput('0.00')).toBe(0)
    })

    it('rejects negative, malformed, or >2 decimal inputs', () => {
      expect(parseDollarInput('-20')).toBeNaN()
      expect(parseDollarInput('abc')).toBeNaN()
      expect(parseDollarInput('12.345')).toBeNaN()
      expect(parseDollarInput('.')).toBeNaN()
      expect(parseDollarInput('$')).toBeNaN()
    })
  })

  describe('calculateTender', () => {
    it('returns none when tendered is unset', () => {
      expect(calculateTender({ totalCents: 1700, tenderedCents: null })).toEqual({
        totalCents: 1700,
        tenderedCents: null,
        changeDueCents: 0,
        amountShortCents: 0,
        status: 'none',
      })
    })

    it('computes exact, change due, and amount short accurately', () => {
      expect(calculateTender({ totalCents: 1700, tenderedCents: 1700 })).toMatchObject({
        status: 'exact',
        changeDueCents: 0,
        amountShortCents: 0,
      })

      expect(calculateTender({ totalCents: 1700, tenderedCents: 2000 })).toMatchObject({
        status: 'change',
        changeDueCents: 300,
        amountShortCents: 0,
      })

      expect(calculateTender({ totalCents: 2900, tenderedCents: 2000 })).toMatchObject({
        status: 'short',
        changeDueCents: 0,
        amountShortCents: 900,
      })
    })
  })

  describe('location persistence', () => {
    it('remembers a valid location per device and falls back safely when removed or storage throws', () => {
      const key = 'hafapass:test-location'
      writeStoredLocation(key, 'Deal Depot')
      expect(readStoredLocation(key, ['Door', 'Deal Depot'])).toBe('Deal Depot')
      expect(readStoredLocation(key, ['Door', 'Main Gate'])).toBe('Door')

      vi.spyOn(Storage.prototype, 'getItem').mockImplementation(() => { throw new Error('blocked') })
      vi.spyOn(Storage.prototype, 'setItem').mockImplementation(() => { throw new Error('blocked') })
      expect(() => writeStoredLocation(key, 'Door')).not.toThrow()
      expect(readStoredLocation(key, ['Main Gate', 'Door'])).toBe('Main Gate')
    })

    it('normalizes location lists with admits_at_door defaulting true only for Door', () => {
      expect(normalizeLocations([' Door ', 'Deal Depot', 'door', ''])).toEqual(['Door', 'Deal Depot'])
      expect(normalizeLocations([])).toEqual(['Door'])
      expect(normalizeLocations(null)).toEqual(['Door'])
      expect(normalizeLocationEntries(['Door', 'Deal Depot'])).toEqual([
        { name: 'Door', admits_at_door: true },
        { name: 'Deal Depot', admits_at_door: false },
      ])
      expect(normalizeLocationEntries([
        { name: 'Door', admits_at_door: true },
        { name: 'Main Gate', admits_at_door: true },
        { name: 'Deal Depot', admits_at_door: false },
      ])).toEqual([
        { name: 'Door', admits_at_door: true },
        { name: 'Main Gate', admits_at_door: true },
        { name: 'Deal Depot', admits_at_door: false },
      ])
      expect(findLocationEntry(['Door', 'Deal Depot'], 'deal depot')).toEqual({
        name: 'Deal Depot',
        admits_at_door: false,
      })
    })
  })
})
