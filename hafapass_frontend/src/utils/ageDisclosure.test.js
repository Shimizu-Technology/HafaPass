import { describe, expect, it } from 'vitest'
import {
  ageCheckboxLabel,
  ageScopeKey,
  buildAgeAcknowledgementPayload,
  isValidModernAgeDisclosure,
  selectedAgeEntries,
} from './ageDisclosure'

describe('ageDisclosure helpers', () => {
  const event = {
    age_disclosure: {
      disclosure_version: 'age-photo-id-v1',
      no_refund_disclosed: false,
      copy: {
        heading: 'Age requirement & photo ID',
        photo_id_notice: 'Valid government-issued photo ID is required at the door.',
        no_refund_notice: null,
        checkbox_label_18: 'Confirm 18+ baseline',
        checkbox_label_21: 'Confirm 21+ baseline',
        checkbox_label_mixed: 'Confirm mixed baseline',
      },
      entries: [
        {
          selling_ticket_type_id: 20,
          selling_ticket_type_name: 'VIP Pass',
          admission_event_id: 202,
          admission_event_title: 'Night 2',
          is_pass_night: true,
          min_age: 21,
          rule_version: 2,
          timezone: 'Pacific/Guam',
          disclosure_version: 'age-photo-id-v1',
          no_refund_disclosed: false,
          badge: '21+ · photo ID required',
        },
        {
          selling_ticket_type_id: 10,
          selling_ticket_type_name: 'GA Ticket',
          admission_event_id: 100,
          admission_event_title: 'Main Event',
          is_pass_night: false,
          min_age: 18,
          rule_version: 1,
          timezone: 'Pacific/Guam',
          disclosure_version: 'age-photo-id-v1',
          no_refund_disclosed: false,
          badge: '18+ · photo ID required',
        },
        {
          selling_ticket_type_id: 20,
          selling_ticket_type_name: 'VIP Pass',
          admission_event_id: 202,
          admission_event_title: 'Night 2',
          is_pass_night: true,
          min_age: 21,
          rule_version: 2,
          timezone: 'Pacific/Guam',
          disclosure_version: 'age-photo-id-v1',
          no_refund_disclosed: false,
          badge: '21+ · photo ID required',
        },
      ],
    },
  }

  it('filters to selected ticket types, deduplicates, and sorts canonically', () => {
    const entries = selectedAgeEntries(event, [
      { ticket_type_id: 20, quantity: 1 },
      { ticket_type_id: 10, quantity: 2 },
    ])

    expect(entries.map(e => [e.selling_ticket_type_id, e.admission_event_id])).toEqual([
      [10, 100],
      [20, 202],
    ])
    expect(ageCheckboxLabel(event.age_disclosure, entries)).toBe('Confirm mixed baseline')
    expect(buildAgeAcknowledgementPayload(entries)).toEqual({
      confirmed: true,
      scope: [
        {
          selling_ticket_type_id: 10,
          admission_event_id: 100,
          min_age: 18,
          rule_version: 1,
          disclosure_version: 'age-photo-id-v1',
        },
        {
          selling_ticket_type_id: 20,
          admission_event_id: 202,
          min_age: 21,
          rule_version: 2,
          disclosure_version: 'age-photo-id-v1',
        },
      ],
    })
  })

  it('rejects IDs that coerce to a different ticket key while preserving canonical IDs', () => {
    const entry = event.age_disclosure.entries[0]
    for (const sellingId of ['020', '2e1', [20], true, Number.MAX_SAFE_INTEGER + 1]) {
      expect(isValidModernAgeDisclosure({
        ...event.age_disclosure, entries: [{ ...entry, selling_ticket_type_id: sellingId }],
      })).toBe(false)
    }
    for (const sellingId of [20, '20']) {
      const disclosure = { ...event.age_disclosure, entries: [{ ...entry, selling_ticket_type_id: sellingId }] }
      expect(isValidModernAgeDisclosure(disclosure)).toBe(true)
      expect(selectedAgeEntries({ age_disclosure: disclosure }, [{ ticket_type_id: 20, quantity: 1 }])).toHaveLength(1)
    }
  })

  it('rejects noncanonical ages and rule revisions before checkout accepts a disclosure', () => {
    const entry = event.age_disclosure.entries[0]
    const validate = changes => isValidModernAgeDisclosure({
      ...event.age_disclosure, entries: [{ ...entry, ...changes }],
    })
    for (const ruleVersion of [true, '02', '2e0', Number.MAX_SAFE_INTEGER + 1]) {
      expect(validate({ rule_version: ruleVersion })).toBe(false)
    }
    for (const minAge of ['021', '2.1e1', [21]]) {
      expect(validate({ min_age: minAge })).toBe(false)
    }
    expect(validate({ min_age: 21, rule_version: 2 })).toBe(true)
    expect(validate({ min_age: '21', rule_version: '2' })).toBe(true)
  })

  it('returns empty list for catalog-only or unselected tickets and changes scope key on revision drift', () => {
    expect(selectedAgeEntries(event, [])).toEqual([])
    expect(selectedAgeEntries(event, [{ ticket_type_id: 999, quantity: 1 }])).toEqual([])
    expect(buildAgeAcknowledgementPayload([])).toBeNull()

    const single = selectedAgeEntries(event, [{ ticket_type_id: 20, quantity: 1 }])
    expect(ageCheckboxLabel(event.age_disclosure, single)).toBe('Confirm 21+ baseline')
    const key1 = ageScopeKey(single)
    const key2 = ageScopeKey([{ ...single[0], disclosure_version: 'age-no-refund-v1' }])
    expect(key1).not.toBe(key2)
  })

  it('validates modern age disclosure copy strictly and never falls back on blank or wrong-type checkbox labels', () => {
    expect(isValidModernAgeDisclosure(event.age_disclosure)).toBe(true)
    expect(isValidModernAgeDisclosure({
      disclosure_version: 'age-photo-id-v1',
      no_refund_disclosed: false,
      copy: null,
      entries: [],
    })).toBe(true)

    expect(isValidModernAgeDisclosure(null)).toBe(false)
    expect(isValidModernAgeDisclosure({ ...event.age_disclosure, copy: {} })).toBe(false)
    expect(isValidModernAgeDisclosure({
      ...event.age_disclosure,
      copy: { ...event.age_disclosure.copy, checkbox_label_21: '   ' },
    })).toBe(false)
    expect(isValidModernAgeDisclosure({
      ...event.age_disclosure,
      copy: { ...event.age_disclosure.copy, checkbox_label_18: 42 },
    })).toBe(false)
    expect(isValidModernAgeDisclosure({
      ...event.age_disclosure,
      copy: { ...event.age_disclosure.copy, checkbox_label_mixed: '' },
    })).toBe(false)
    expect(isValidModernAgeDisclosure({
      ...event.age_disclosure,
      no_refund_disclosed: true,
      copy: { ...event.age_disclosure.copy, no_refund_notice: null },
    })).toBe(false)

    const only21 = selectedAgeEntries(event, [{ ticket_type_id: 20, quantity: 1 }])
    expect(ageCheckboxLabel({
      ...event.age_disclosure,
      copy: { ...event.age_disclosure.copy, checkbox_label_21: '   ' },
    }, only21)).toBe('')
    expect(ageCheckboxLabel({
      ...event.age_disclosure,
      copy: { ...event.age_disclosure.copy, checkbox_label_21: 123 },
    }, only21)).toBe('')
  })
})
