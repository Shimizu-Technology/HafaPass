import { serviceDayString } from './reEntryRules'

export const AGE_RULE_FORMAT = 1
export const SCANNER_CLOCK_SKEW_LIMIT = 5 * 60_000

export function hasCurrentAgeRules(payload, knownRevision = 0) {
  return payload?.age_rule_format === AGE_RULE_FORMAT && Number.isSafeInteger(payload.age_rule_revision)
    && payload.age_rule_revision > 0 && payload.age_rule_revision >= knownRevision
}

export function offlineIdScope(ticket, payload, at) {
  const rule = ticket?.id_check
  if (![18, 21].includes(rule?.min_age) || rule.rule_version !== payload.age_rule_revision) return null
  const event = payload.event
  const day = at >= Date.parse(payload.generated_at) && at < Date.parse(event.service_day_ends_at)
    ? event.service_day : serviceDayString(at, event)
  return { credential_hash: ticket.credential_hash, min_age: rule.min_age, rule_version: rule.rule_version, service_day: day }
}

export function coversIdScope(coverage, scope) {
  return Boolean(scope && coverage && ['ok', 'legacy_verify'].includes(coverage.outcome)
    && coverage.credential_hash === scope.credential_hash && coverage.service_day === scope.service_day
    && coverage.min_age >= scope.min_age)
}

export function birthDateCutoff(scope) {
  if (!scope?.service_day || ![18, 21].includes(scope.min_age)) return ''
  const [year, month, day] = scope.service_day.split('-').map(Number)
  if (![year, month, day].every(Number.isInteger)) return ''
  const birthYear = year - scope.min_age
  const lastDay = new Date(Date.UTC(birthYear, month, 0)).getUTCDate()
  const cutoff = new Date(Date.UTC(birthYear, month - 1, Math.min(day, lastDay)))
  return new Intl.DateTimeFormat(undefined, {
    day: 'numeric', month: 'short', year: 'numeric', timeZone: 'UTC',
  }).format(cutoff)
}
