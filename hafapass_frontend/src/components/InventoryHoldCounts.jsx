import { useTranslation } from 'react-i18next'

export default function InventoryHoldCounts({ hold }) {
  const { t } = useTranslation()
  const counts = [
    ['held', hold.quantity],
    ['issued', hold.issued_quantity],
    ['returned', hold.returned_quantity ?? 0],
    ['netIssued', hold.net_issued_quantity ?? hold.issued_quantity],
    ['released', hold.released_quantity],
    ['remaining', hold.remaining_quantity],
  ]
  return (
    <>
      <dl className="grid grid-cols-2 gap-x-4 gap-y-2 text-sm sm:grid-cols-3">
        {counts.map(([label, quantity]) => (
          <div key={label}>
            <dt className="text-neutral-600">{t(`inventoryHolds.${label}`)}</dt>
            <dd className="font-semibold tabular-nums">{quantity}</dd>
          </div>
        ))}
      </dl>
      {hold.guest_quantity > 0 && <p className="mt-2 text-sm text-neutral-600">
        {t('inventoryHolds.assignedGuests', { count: hold.guest_quantity })}
      </p>}
      {hold.offline_reserved_quantity > 0 && <p className="mt-2 text-sm text-neutral-600">
        {t('offlineCash.reserved', { count: hold.offline_reserved_quantity })}
      </p>}
      {hold.pending_quantity > 0 && <p className="mt-2 text-sm text-neutral-600">
        {t('inventoryHolds.pendingPayments', { count: hold.pending_quantity })}
      </p>}
    </>
  )
}
