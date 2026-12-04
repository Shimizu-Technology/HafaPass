// Helpers for rendering and submitting server-derived age disclosures.
// Never synthesize policy copy or override server disclosure versions client-side.

const VALID_MIN_AGES = new Set([18, 21])

function hasOwn(object, key) {
  return Boolean(object && Object.prototype.hasOwnProperty.call(object, key))
}

function isPlainObject(value) {
  return Boolean(value && typeof value === 'object' && !Array.isArray(value))
}

export function isNonEmptyAgeText(value) {
  return typeof value === 'string' && value.trim().length > 0
}

function isCanonicalId(value) {
  if (typeof value !== 'number' && typeof value !== 'string') return false
  const id = Number(value)
  return Number.isSafeInteger(id) && id > 0 && String(id) === String(value)
}

export function isValidAgeDisclosureEntry(entry) {
  if (!isPlainObject(entry)) return false
  const minAge = Number(entry.min_age)
  const ruleVersion = Number(entry.rule_version)
  return isCanonicalId(entry.selling_ticket_type_id)
    && isCanonicalId(entry.admission_event_id)
    && Number.isInteger(minAge) && VALID_MIN_AGES.has(minAge)
    && Number.isInteger(ruleVersion) && ruleVersion > 0
    && isNonEmptyAgeText(entry.disclosure_version)
    && isNonEmptyAgeText(entry.badge)
}

export function isValidModernAgeDisclosure(disclosure, entriesToCheck = null) {
  if (!isPlainObject(disclosure)) return false
  if (!Array.isArray(disclosure.entries)) return false
  if (!isNonEmptyAgeText(disclosure.disclosure_version)) return false
  if (typeof disclosure.no_refund_disclosed !== 'boolean') return false
  if (!disclosure.entries.every(isValidAgeDisclosureEntry)) return false

  // Public root modern disclosure object with entries: [] for all ages remains valid.
  if (disclosure.entries.length === 0) return true

  const copy = disclosure.copy
  if (!isPlainObject(copy)) return false
  if (hasOwn(copy, 'heading') && copy.heading !== undefined && !isNonEmptyAgeText(copy.heading)) return false
  if (!isNonEmptyAgeText(copy.photo_id_notice)) return false
  if (disclosure.no_refund_disclosed === true && !isNonEmptyAgeText(copy.no_refund_notice)) return false

  const entries = Array.isArray(entriesToCheck) && entriesToCheck.length > 0
    ? entriesToCheck
    : disclosure.entries
  const ages = [...new Set(entries.map(entry => Number(entry?.min_age)).filter(age => VALID_MIN_AGES.has(age)))]
  if (ages.length === 0) return false
  if (ages.includes(18) && !isNonEmptyAgeText(copy.checkbox_label_18)) return false
  if (ages.includes(21) && !isNonEmptyAgeText(copy.checkbox_label_21)) return false
  if (ages.length > 1 && !isNonEmptyAgeText(copy.checkbox_label_mixed)) return false
  return true
}

export function selectedAgeEntries(event, lineItems) {
  const entries = event?.age_disclosure?.entries
  if (!Array.isArray(entries) || entries.length === 0) return []
  if (!Array.isArray(lineItems) || lineItems.length === 0) return []

  const selectedIds = new Set(
    lineItems
      .filter(item => Number(item?.quantity) > 0 && item?.ticket_type_id != null)
      .map(item => String(item.ticket_type_id))
  )
  if (selectedIds.size === 0) return []

  const seen = new Map()
  entries.forEach(entry => {
    if (!entry || !selectedIds.has(String(entry.selling_ticket_type_id))) return
    const key = `${entry.selling_ticket_type_id}:${entry.admission_event_id}`
    if (!seen.has(key)) seen.set(key, entry)
  })

  return [...seen.values()].sort((a, b) => (
    Number(a.selling_ticket_type_id) - Number(b.selling_ticket_type_id)
    || Number(a.admission_event_id) - Number(b.admission_event_id)
  ))
}

export function ageScopeKey(entries) {
  if (!Array.isArray(entries) || entries.length === 0) return ''
  return entries.map(entry => [
    entry.selling_ticket_type_id,
    entry.admission_event_id,
    entry.min_age,
    entry.rule_version,
    entry.disclosure_version,
  ].join(':')).join('|')
}

export function buildAgeAcknowledgementPayload(entries) {
  if (!Array.isArray(entries) || entries.length === 0) return null
  return {
    confirmed: true,
    scope: entries.map(entry => ({
      selling_ticket_type_id: Number(entry.selling_ticket_type_id),
      admission_event_id: Number(entry.admission_event_id),
      min_age: Number(entry.min_age),
      rule_version: Number(entry.rule_version),
      disclosure_version: String(entry.disclosure_version),
    })),
  }
}

export function ageCheckboxLabel(disclosure, entries) {
  const copy = disclosure?.copy
  if (!isPlainObject(copy) || !Array.isArray(entries) || entries.length === 0) return ''

  const ages = [...new Set(entries.map(entry => Number(entry?.min_age)).filter(age => VALID_MIN_AGES.has(age)))]
  if (ages.length === 0) return ''
  if (ages.length === 1 && ages[0] === 18) {
    return isNonEmptyAgeText(copy.checkbox_label_18) ? copy.checkbox_label_18.trim() : ''
  }
  if (ages.length === 1 && ages[0] === 21) {
    return isNonEmptyAgeText(copy.checkbox_label_21) ? copy.checkbox_label_21.trim() : ''
  }
  return isNonEmptyAgeText(copy.checkbox_label_mixed) ? copy.checkbox_label_mixed.trim() : ''
}
