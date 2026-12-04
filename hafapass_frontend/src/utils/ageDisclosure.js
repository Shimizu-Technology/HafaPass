// Helpers for rendering and submitting server-derived age disclosures.
// Never synthesize policy copy or override server disclosure versions client-side.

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
  if (!copy || !Array.isArray(entries) || entries.length === 0) return ''

  const ages = [...new Set(entries.map(entry => Number(entry.min_age)).filter(Boolean))]
  if (ages.length === 1 && ages[0] === 18) return copy.checkbox_label_18 || copy.checkbox_label_mixed || ''
  if (ages.length === 1 && ages[0] === 21) return copy.checkbox_label_21 || copy.checkbox_label_mixed || ''
  return copy.checkbox_label_mixed || copy.checkbox_label_21 || copy.checkbox_label_18 || ''
}
