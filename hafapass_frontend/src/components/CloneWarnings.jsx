import { useTranslation } from 'react-i18next'

const warningKeys = {
  pass_nights_unlinked: 'eventClone.passNightsUnlinked',
  question_targets_missing: 'eventClone.questionTargetsMissing',
  catalog_unavailable: 'eventClone.catalogUnavailable',
  online_door_card_approval_required: 'eventClone.onlineDoorCardApprovalRequired',
  generated_codes_not_copied: 'eventClone.generatedCodesNotCopied',
}

export default function CloneWarnings({ warnings = [] }) {
  const known = warnings.filter(warning => Object.hasOwn(warningKeys, warning))
  const { t } = useTranslation()
  if (!known.length) return null

  return (
    <ul role="status" className="mb-4 space-y-2 rounded-xl border border-amber-300 bg-amber-50 p-4 text-sm text-amber-900">
      {known.map(warning => <li key={warning}>{t(warningKeys[warning])}</li>)}
    </ul>
  )
}
