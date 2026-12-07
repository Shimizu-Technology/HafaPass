import { useTranslation } from 'react-i18next'
import { normalizeLanguage } from '../utils/locale'

const NOTICE_KEYS = {
  policy: 'policy.englishGoverns',
  waiver: 'waivers.originalGoverns',
}

// Platform policies are authored in English; organizer waivers are shown in
// the organizer's original text (whose source language may vary). When the app
// is in another language, state plainly which version governs.
export default function PolicyLanguageNotice({ className = '', kind = 'policy' }) {
  const { t, i18n } = useTranslation()
  const active = i18n.language || i18n.resolvedLanguage || 'en'
  if (normalizeLanguage(active) === 'en') return null
  const key = NOTICE_KEYS[kind] || NOTICE_KEYS.policy
  return (
    <p
      role="note"
      className={`rounded-xl border border-neutral-200 bg-neutral-50 p-4 text-sm leading-6 text-neutral-700 ${className}`.trim()}
    >
      {t(key)}
    </p>
  )
}
