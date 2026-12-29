import { useTranslation } from 'react-i18next'

/** How many people are going, and only when the organizer shows it. */
export default function WhosGoing({ attendeeCount, showAttendees }) {
  const { t } = useTranslation()
  if (!showAttendees || !(attendeeCount > 0)) return null
  return <p className="mt-3 text-base font-semibold">{t('buyer.WhosGoing.peopleGoing', { count: attendeeCount })}</p>
}
