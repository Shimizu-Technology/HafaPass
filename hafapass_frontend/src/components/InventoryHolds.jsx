import { Link } from 'react-router-dom'
import { useRef, useState } from 'react'
import { useTranslation } from 'react-i18next'
import apiClient from '../api/client'
import { formatEventDateTime, toEventLocalInput } from '../utils/eventTime'
import Dialog from './Dialog'
import InventoryHoldCounts from './InventoryHoldCounts'

const purposes = ['sponsor', 'team', 'host_class', 'comps', 'box_office', 'other']

export default function InventoryHolds({ event, ticketTypes, beginRequest, onRefresh }) {
  const { t } = useTranslation()
  const [editor, setEditor] = useState(null)
  const [notice, setNotice] = useState('')
  const holds = event.inventory_allocations || []
  const locations = event.box_office_locations || []
  const typeName = id => ticketTypes.find(type => type.id === id)?.name

  return (
    <section className="mt-8 border-t border-neutral-200 pt-6" aria-labelledby="inventory-holds-title">
      <div className="flex flex-wrap items-start justify-between gap-3">
        <div>
          <h3 id="inventory-holds-title" className="text-lg font-semibold">{t('inventoryHolds.title')}</h3>
          <p className="mt-1 text-sm text-neutral-600">{t('inventoryHolds.description')}</p>
        </div>
        <button type="button" className="btn-primary min-h-11" disabled={!ticketTypes.length}
          onClick={() => setEditor({ action: 'create' })}>{t('inventoryHolds.create')}</button>
      </div>
      {notice && <p role="status" className="mt-3 text-sm text-emerald-800">{notice}</p>}
      {!holds.length && <p className="mt-4 text-sm text-neutral-600">{t('inventoryHolds.empty')}</p>}
      <ul className="mt-4 space-y-3">
        {holds.map(hold => (
          <li key={hold.id} className="rounded-xl border border-neutral-200 bg-white p-4">
            <h4 className="break-words font-semibold">{hold.name}</h4>
            <p className="mb-3 break-words text-sm text-neutral-600">
              {[typeName(hold.ticket_type_id), t(`inventoryHolds.purposes.${hold.purpose}`), hold.sales_location].filter(Boolean).join(' · ')}
            </p>
            <InventoryHoldCounts hold={hold} />
            {hold.auto_release_at && <p className="mt-2 text-sm text-neutral-600">
              {t('inventoryHolds.releaseScheduled', { date: formatEventDateTime(hold.auto_release_at, event.timezone) })}
            </p>}
            <div className="mt-3 flex flex-wrap gap-2">
              {hold.sponsor_package_id && <Link className="btn-secondary text-sm"
                to={`/dashboard/sponsors?package=${hold.sponsor_package_id}`}>Manage sponsor hold</Link>}
              {!hold.sponsor_package_id && ['edit', 'release', 'issue', ...(hold.deletable ? ['delete'] : [])].map(action => (
                <button key={action} type="button" className="btn-secondary min-h-11"
                  disabled={(action === 'release' && (hold.manually_releasable_quantity ?? hold.remaining_quantity) <= 0)
                    || (action === 'issue' && hold.remaining_quantity <= 0)}
                  onClick={() => setEditor({ action, hold })}>{t(`inventoryHolds.${action}`)}</button>
              ))}
            </div>
          </li>
        ))}
      </ul>
      {editor && <HoldEditor {...editor} event={event} ticketTypes={ticketTypes} locations={locations}
        beginRequest={beginRequest} onClose={() => setEditor(null)}
        onSaved={async () => {
          await onRefresh()
          setEditor(null)
          setNotice(t(`inventoryHolds.saved.${editor.action}`))
        }} />}
    </section>
  )
}

function HoldEditor({ action, hold, event, ticketTypes, locations, beginRequest, onClose, onSaved }) {
  const { t } = useTranslation()
  const editing = action === 'edit' || action === 'create'
  const configuredLocation = hold?.sales_location && locations.find(location =>
    location.name.toLowerCase() === hold.sales_location.toLowerCase())
  const [draft, setDraft] = useState(() => ({
    name: hold?.name ?? '',
    purpose: hold?.purpose ?? 'sponsor',
    ticket_type_id: hold?.ticket_type_id ?? ticketTypes[0]?.id,
    quantity: (action === 'release' ? (hold?.remaining_quantity || hold?.manually_releasable_quantity) : hold?.quantity) ?? 1,
    sales_location: configuredLocation?.name ?? hold?.sales_location ?? '',
    auto_release_at: toEventLocalInput(hold?.auto_release_at, event.timezone) || '',
  }))
  const [guest, setGuest] = useState({ guest_name: '', guest_email: '' })
  const [error, setError] = useState('')
  const [busy, setBusy] = useState(false)
  const submitting = useRef(false)
  const idempotencyKey = useRef(null)

  const field = key => ({ value: draft[key], onChange: e => setDraft(previous => ({ ...previous, [key]: e.target.value })) })
  const base = `/organizer/events/${event.id}/inventory_allocations`
  const path = hold ? `${base}/${hold.id}` : base

  const submit = async event => {
    event.preventDefault()
    if (submitting.current) return
    const request = beginRequest()
    if (!request) return
    submitting.current = true
    setBusy(true)
    setError('')
    try {
      if (editing) {
        const payload = { ...draft, sales_location: draft.purpose === 'box_office' ? draft.sales_location : '' }
        if (hold) await apiClient.patch(path, payload, request.config)
        else await apiClient.post(path, payload, request.config)
      } else if (action === 'release') {
        await apiClient.post(`${path}/release`, { quantity: draft.quantity }, request.config)
      } else if (action === 'delete') {
        await apiClient.delete(path, request.config)
      } else {
        idempotencyKey.current ||= crypto.randomUUID()
        await apiClient.post(`${path}/issue_comp`, guest, {
          ...request.config,
          headers: { ...request.config.headers, 'Idempotency-Key': idempotencyKey.current },
        })
      }
      if (request.current()) await onSaved()
    } catch (error) {
      if (request.current()) {
        setError(error.response?.data?.error || t('inventoryHolds.error'))
        if (error.response?.status === 422) idempotencyKey.current = null
      }
    } finally {
      submitting.current = false
      if (request.current()) setBusy(false)
      request.release()
    }
  }

  return (
    <Dialog labelledBy="inventory-hold-editor-title" onClose={onClose} busy={busy} className="max-w-lg">
      <h4 id="inventory-hold-editor-title" className="text-lg font-semibold">{t(`inventoryHolds.${action}`)}</h4>
      {error && <p role="alert" className="mt-3 text-sm text-red-800">{error}</p>}
      <form onSubmit={submit} className="mt-4">
        <fieldset disabled={busy} className="min-w-0 space-y-3">
          {editing && <>
            <label className="block text-sm font-medium">
              {t('inventoryHolds.name')}
              <input className="input mt-1 w-full !text-base" required maxLength={120} {...field('name')} />
            </label>
            {action === 'create' && <label className="block text-sm font-medium">
              {t('inventoryHolds.ticketType')}
              <select className="input mt-1 w-full !text-base" {...field('ticket_type_id')}>
                {ticketTypes.map(type => <option key={type.id} value={type.id}>{type.name}</option>)}
              </select>
            </label>}
            <label className="block text-sm font-medium">
              {t('inventoryHolds.purpose')}
              <select className="input mt-1 w-full !text-base" {...field('purpose')}>
                {purposes.map(purpose => <option key={purpose} value={purpose}>{t(`inventoryHolds.purposes.${purpose}`)}</option>)}
              </select>
            </label>
            {draft.purpose === 'box_office' && <label className="block text-sm font-medium">
              {t('inventoryHolds.location')}
              <select className="input mt-1 w-full !text-base" {...field('sales_location')}>
                <option value="">{t('inventoryHolds.anyLocation')}</option>
                {hold?.sales_location && !configuredLocation &&
                  <option value={hold.sales_location}>{t('inventoryHolds.removedLocation', { location: hold.sales_location })}</option>}
                {locations.map(location => <option key={location.name} value={location.name}>{location.name}</option>)}
              </select>
            </label>}
            <label className="block text-sm font-medium">
              {t('inventoryHolds.autoRelease', { timezone: event.timezone })}
              <input type="datetime-local" className="input mt-1 w-full !text-base" {...field('auto_release_at')} />
            </label>
          </>}
          {(editing || action === 'release') && <label className="block text-sm font-medium">
            {t(action === 'release' ? 'inventoryHolds.releaseQuantity' : 'inventoryHolds.quantity')}
            <input type="number" min="1" step="1" max={action === 'release' ? (hold.manually_releasable_quantity ?? hold.remaining_quantity) : undefined}
              className="input mt-1 w-full !text-base" required {...field('quantity')} />
          </label>}
          {action === 'release' && Number(draft.quantity) > hold.remaining_quantity && (
            <p role="status" className="rounded-lg bg-amber-50 p-3 text-sm text-amber-950">{t('offlineCash.releaseWarning')}</p>
          )}
          {action === 'delete' && <p className="text-sm text-neutral-600">
            {t('inventoryHolds.deleteDescription', { name: hold.name })}
          </p>}
          {action === 'issue' && <>
            <p className="text-sm text-neutral-600">{t('inventoryHolds.issueDescription')}</p>
            <label className="block text-sm font-medium">
              {t('inventoryHolds.attendeeName')}
              <input className="input mt-1 w-full !text-base" required autoComplete="off" value={guest.guest_name}
                onChange={e => setGuest({ ...guest, guest_name: e.target.value })} />
            </label>
            <label className="block text-sm font-medium">
              {t('inventoryHolds.attendeeEmail')}
              <input type="email" className="input mt-1 w-full !text-base" required autoComplete="off" value={guest.guest_email}
                onChange={e => setGuest({ ...guest, guest_email: e.target.value })} />
            </label>
          </>}
          <div className="flex flex-wrap justify-end gap-2 pt-2">
            <button type="button" className="btn-secondary min-h-11" onClick={onClose}>{t('inventoryHolds.cancel')}</button>
            <button type="submit" className="btn-primary min-h-11">
              {t(editing ? 'inventoryHolds.save' : `inventoryHolds.${action}`)}
            </button>
          </div>
        </fieldset>
      </form>
    </Dialog>
  )
}
