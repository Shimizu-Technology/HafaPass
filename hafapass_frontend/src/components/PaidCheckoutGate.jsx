import { useEffect } from 'react'
import { useTranslation } from 'react-i18next'
import { useAccountRole } from '../utils/workspace'

function AdminOnly({ children, onBlocked }) {
  const role = useAccountRole()
  const { t } = useTranslation()
  useEffect(() => {
    onBlocked?.(role !== 'admin')
    return () => onBlocked?.(false)
  }, [onBlocked, role])
  if (role === 'admin') return children
  return <div role="status" className="mt-5 rounded-xl border border-amber-200 bg-amber-50 p-4 text-sm text-amber-950">
    <p className="font-semibold">{t('eventDetail.paidSalesOpenSoon')}</p>
    <p className="mt-1">{t('eventDetail.paidSalesOpenSoonDetail')}</p>
  </div>
}

// While production payments are in Stripe test mode (`/config`
// paid_checkout_admin_only) only platform admins may start a paid checkout;
// the API refuses everyone else. `active` is that flag for a paid selection.
// The role comes from the navbar's account lookup, so admins unlock as soon
// as it loads. Free selections pass `active={false}` and stay open. `onBlocked`
// tells a page with other ways into checkout whether this one is shut.
export default function PaidCheckoutGate({ active, onBlocked, children }) {
  return active ? <AdminOnly onBlocked={onBlocked}>{children}</AdminOnly> : children
}
