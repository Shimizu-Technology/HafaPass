import { useTranslation } from 'react-i18next'
import { Link } from 'react-router-dom'
import EventAlertsSignup from './EventAlertsSignup'
import PublicMessage from './PublicMessage'

// Only show after a successful, unfiltered inventory check. A failed request
// or an empty search result does not establish that the marketplace is empty.
export default function EmptyInventory() {
  const { t } = useTranslation()
  return <div className="pb-14">
    <PublicMessage title={t('public.noEventsNow')} actions={<>
      <Link to="/host" className="btn-primary">{t('nav.hostEvent')}</Link>
      <Link to="/orders/recover" className="pp-link">{t('pass.home.findTicket')}</Link>
    </>}>{t('public.noEventsHelp')}</PublicMessage>
    <div className="border-t border-perforation pt-10"><EventAlertsSignup source="home" /></div>
  </div>
}
