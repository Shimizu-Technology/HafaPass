import { useTranslation } from 'react-i18next'
import { Link } from 'react-router-dom'
import PublicMessage from './PublicMessage'

// Only show after a successful, unfiltered inventory check. A failed request
// or an empty search result does not establish that the marketplace is empty.
// The email signup is the band under these pages (offersEventAlerts).
export function EmptyInventoryActions() {
  const { t } = useTranslation()
  return <>
    <Link to="/host" className="btn-primary">{t('nav.hostEvent')}</Link>
    <Link to="/orders/recover" className="pp-link">{t('pass.home.findTicket')}</Link>
  </>
}

export default function EmptyInventory({ actions = true }) {
  const { t } = useTranslation()
  return <PublicMessage title={t('public.noEventsNow')} actions={actions ? <EmptyInventoryActions /> : null}>{t('public.noEventsHelp')}</PublicMessage>
}
