import EventWorkspace from '../../components/EventWorkspace'
import Dialog from '../../components/Dialog'
import { useState, useEffect, useCallback, useRef } from 'react'
import { Link, useParams } from 'react-router-dom'
import { Plus, Tag, Trash2, Pencil, ToggleLeft, ToggleRight, Loader2, KeyRound, Link2, QrCode, Download, Layers } from 'lucide-react'
import { QRCodeSVG } from 'qrcode.react'
import apiClient from '../../api/client'
import { useOrganizerIdentity, useOrganizerPageVisit, useOrganizerRequests } from '../../hooks/useOrganizerContext'
import SupportLink from '../../components/SupportLink'
import { DEFAULT_EVENT_TIME_ZONE, formatEventDateTime, toEventLocalInput, fromEventLocalInput } from '../../utils/eventTime'
import { promoDiscountToApi, promoDiscountFromApi } from '../../utils/promoDiscount'
import { saveBlob } from '../../utils/download'
import { formatMoneyCents } from '../../utils/money'

const EMPTY_FORM = { kind: 'promo', code: '', discount_type: 'percentage', discount_value: '', discount_scope: 'order', ticket_type_ids: [],
  max_uses: '', usage_unit: 'orders', max_per_buyer: '', starts_at: '', expires_at: '' }
const EMPTY_BULK = { kind: 'promo', count: '50', prefix: '', length: '8', discount_type: 'percentage', discount_value: '', discount_scope: 'order', ticket_type_ids: [], expires_at: '' }
const kindLabel = code => (code?.kind === 'access' ? 'access code' : 'promo code')
const capitalized = text => text.charAt(0).toUpperCase() + text.slice(1)
const plural = (count, word) => `${count} ${word}${count === 1 ? '' : 's'}`
const KIND_CHOICES = [['promo', 'Promo code', 'Takes money off public tickets'], ['access', 'Access code', 'Unlocks hidden tickets, with an optional discount']]
function codeDiscountLabel(code) {
  if (!code.discount_value) return 'No discount'
  const amount = code.discount_type === 'percentage' ? `${code.discount_value}%` : `$${promoDiscountFromApi(code.discount_value, code.discount_type)}`
  return code.discount_scope === 'ticket' ? `${amount} off each ticket` : `${amount} off the order`
}

const readPendingOperation = key => {
  try {
    const raw = window.sessionStorage.getItem(key)
    if (raw === null) return null
    const value = JSON.parse(raw)
    return value && typeof value.operation === 'string' ? value : { operation: 'unconfirmed_change' }
  } catch { return { operation: 'unconfirmed_change' } }
}
const uncertainResponse = error => !error.response || error.response.status >= 500
  || [408, 409, 429].includes(error.response.status) || error.response.data?.reconciliation_required === true
const errorMessage = (error, fallback) => error.response?.data?.errors?.join(', ') || error.response?.data?.error || fallback

function PromoCodesSession({ eventId, identity }) {
  const { current, beginRequest } = useOrganizerRequests(identity, `/dashboard/events/${eventId}/promo-codes`)
  const pendingLoad = useRef(null)
  const loadGeneration = useRef(0)
  const mutationBusy = useRef(false)
  const storageKey = `hafapass:pending-promo-codes:${identity.owner}:${identity.organizationId}:${eventId}`
  const [unconfirmed, setUnconfirmed] = useState(() => readPendingOperation(storageKey))
  const unconfirmedRef = useRef(unconfirmed)
  const [event, setEvent] = useState(null)
  const [refreshing, setRefreshing] = useState(false)
  const [loadError, setLoadError] = useState('')
  const [mutationError, setMutationError] = useState('')
  const [notice, setNotice] = useState('')
  const [activeMutation, setActiveMutation] = useState(null)
  const [confirmation, setConfirmation] = useState(null)
  const [codes, setCodes] = useState([])
  const [loading, setLoading] = useState(true)
  const [showForm, setShowForm] = useState(false)
  const [editingCode, setEditingCode] = useState(null)
  const [form, setForm] = useState(EMPTY_FORM)
  const [showBulk, setShowBulk] = useState(false)
  const [bulk, setBulk] = useState(EMPTY_BULK)
  const [qrFor, setQrFor] = useState(null)
  const [copiedId, setCopiedId] = useState(null)
  const saving = activeMutation === 'create_code' || activeMutation === 'edit_code'
  const clearPrivateState = useCallback(() => {
    setConfirmation(null); setEvent(null); setCodes([]); setShowForm(false); setEditingCode(null)
    setForm(EMPTY_FORM); setShowBulk(false); setBulk(EMPTY_BULK)
  }, [])
  const fetchData = useCallback(async () => {
    const request = beginRequest()
    if (!request) return
    pendingLoad.current?.controller.abort()
    pendingLoad.current = request
    const generation = ++loadGeneration.current
    const canApply = () => request.current() && generation === loadGeneration.current
    setRefreshing(true); setLoadError('')
    try {
      const [codesResponse, eventResponse] = await Promise.all([
        apiClient.get(`/organizer/events/${eventId}/promo_codes`, request.config),
        apiClient.get(`/organizer/events/${eventId}`, request.config),
      ])
      if (!canApply()) return
      if (eventResponse.data.permissions?.manage_marketing !== true) {
        clearPrivateState(); setEvent(eventResponse.data); return
      }
      setEvent(eventResponse.data)
      setCodes(Array.isArray(codesResponse.data) ? codesResponse.data : [])
    } catch (error) {
      if (!canApply()) return
      if ([401, 403, 404].includes(error.response?.status)) clearPrivateState()
      setLoadError(errorMessage(error, 'Promo codes could not be loaded.'))
    } finally {
      if (canApply()) { setLoading(false); setRefreshing(false) }
      request.release()
    }
  }, [beginRequest, clearPrivateState, eventId])
  useEffect(() => { fetchData() }, [fetchData])
  const eventTimeZone = event?.timezone || DEFAULT_EVENT_TIME_ZONE
  const canManage = event?.permissions?.manage_marketing === true
  const mutationsLocked = !canManage || refreshing || Boolean(loadError) || Boolean(activeMutation) || Boolean(unconfirmed)

  const askConfirmation = (operation, message, label, send, complete) => {
    if (!current() || mutationsLocked || mutationBusy.current) return
    setConfirmation({ operation, message, label, send, complete })
  }
  const confirmOperation = () => {
    if (!current() || !confirmation || mutationsLocked) return
    const chosen = confirmation
    setConfirmation(null)
    performMutation(chosen.operation, chosen.send, chosen.complete)
  }

  const performMutation = async (operation, send, complete) => {
    if (!current() || mutationsLocked || mutationBusy.current || unconfirmedRef.current) return
    const request = beginRequest()
    if (!request) return
    mutationBusy.current = true
    setActiveMutation(operation)
    setMutationError('')
    setNotice('')
    try {
      // These endpoints do not expose a replayable operation key. Remember an
      // in-flight write before transport so a remount cannot blindly repeat it.
      window.sessionStorage.setItem(storageKey, JSON.stringify({ operation, started_at: new Date().toISOString() }))
    } catch {
      mutationBusy.current = false
      setActiveMutation(null)
      request.release()
      setMutationError('This browser could not retain the request state. No change was sent. Allow browser storage and try again.')
      return
    }
    try {
      const response = await send(request.config)
      if (!request.current()) return
      window.sessionStorage.removeItem(storageKey)
      unconfirmedRef.current = null
      setUnconfirmed(null)
      complete(response.data || {})
      await fetchData()
    } catch (error) {
      if (!request.current()) return
      if (uncertainResponse(error)) {
        const pending = { operation }
        unconfirmedRef.current = pending
        setUnconfirmed(pending)
        setMutationError('The response was interrupted. The change may have completed. Do not repeat it; refresh the list and ask support to verify the result.')
      } else {
        window.sessionStorage.removeItem(storageKey)
        setMutationError(errorMessage(error, 'The change was rejected. Your draft is still available.'))
        if ([401, 403, 404].includes(error.response?.status)) clearPrivateState()
      }
    } finally {
      request.release()
      if (request.current()) { mutationBusy.current = false; setActiveMutation(null) }
    }
  }

  const ticketTypes = event?.ticket_types || []
  const toLocal = value => toEventLocalInput(value, eventTimeZone)
  const toApiTime = (value, saved) => saved && value === toLocal(saved) ? saved : value ? fromEventLocalInput(value, eventTimeZone)?.toISOString() : null
  const handleCreate = submitEvent => {
    submitEvent.preventDefault()
    const access = form.kind === 'access'
    const discount = access && !form.discount_value ? 0 : promoDiscountToApi(form.discount_value, form.discount_type)
    const payload = { kind: form.kind, code: form.code, discount_type: form.discount_type, discount_value: discount, discount_scope: form.discount_scope,
      ticket_type_ids: form.ticket_type_ids, max_uses: form.max_uses ? parseInt(form.max_uses, 10) : null, usage_unit: form.usage_unit,
      max_per_buyer: form.max_per_buyer ? parseInt(form.max_per_buyer, 10) : null,
      starts_at: toApiTime(form.starts_at, editingCode?.starts_at), expires_at: toApiTime(form.expires_at, editingCode?.expires_at) }
    if (payload.discount_value === null || (form.expires_at && !payload.expires_at) || (form.starts_at && !payload.starts_at)) {
      setMutationError('Enter a valid discount and expiration time.'); return
    }
    if (access && payload.ticket_type_ids.length === 0) { setMutationError('Choose the ticket types this access code unlocks.'); return }
    const codeId = editingCode?.id
    performMutation(codeId ? 'edit_code' : 'create_code', config => codeId
      ? apiClient.patch(`/organizer/events/${eventId}/promo_codes/${codeId}`, payload, config)
      : apiClient.post(`/organizer/events/${eventId}/promo_codes`, payload, config), () => {
      setForm(EMPTY_FORM)
      setShowForm(false); setEditingCode(null); setNotice(`${capitalized(kindLabel(form))} ${codeId ? 'updated' : 'created'}.`)
    })
  }
  const editCode = code => {
    setEditingCode(code)
    setShowBulk(false)
    setForm({ kind: code.kind || 'promo', code: code.code, discount_type: code.discount_type,
      discount_value: code.discount_value ? promoDiscountFromApi(code.discount_value, code.discount_type) : '',
      discount_scope: code.discount_scope || 'order', ticket_type_ids: code.ticket_type_ids || [],
      max_uses: code.max_uses ? String(code.max_uses) : '', usage_unit: code.usage_unit || 'orders',
      max_per_buyer: code.max_per_buyer ? String(code.max_per_buyer) : '',
      starts_at: toLocal(code.starts_at), expires_at: toLocal(code.expires_at) })
    setShowForm(true)
  }
  const downloadCsv = async (batchId, filename) => {
    const request = beginRequest()
    if (!request) return
    try {
      const response = await apiClient.get(`/organizer/events/${eventId}/promo_codes/export`,
        { ...request.config, params: batchId ? { batch_id: batchId } : {}, responseType: 'blob' })
      if (request.current()) saveBlob(response.data, filename)
    } catch (error) {
      if (request.current()) setMutationError(errorMessage(error, 'The CSV could not be downloaded. Try again.'))
    } finally {
      request.release()
    }
  }
  const handleBulk = submitEvent => {
    submitEvent.preventDefault()
    const access = bulk.kind === 'access'
    const discount = access && !bulk.discount_value ? 0 : promoDiscountToApi(bulk.discount_value, bulk.discount_type)
    const expiresAt = toApiTime(bulk.expires_at)
    if (discount === null) { setMutationError('Enter a valid discount.'); return }
    if (bulk.expires_at && !expiresAt) { setMutationError('Enter a valid end time.'); return }
    if (access && bulk.ticket_type_ids.length === 0) { setMutationError('Choose the ticket types these access codes unlock.'); return }
    const payload = { kind: bulk.kind, count: parseInt(bulk.count, 10), prefix: bulk.prefix, length: parseInt(bulk.length, 10), discount_type: bulk.discount_type,
      discount_value: discount, discount_scope: bulk.discount_scope, ticket_type_ids: bulk.ticket_type_ids, expires_at: expiresAt }
    performMutation('generate_codes', config => apiClient.post(`/organizer/events/${eventId}/promo_codes/bulk`, payload, config), data => {
      setShowBulk(false); setBulk(EMPTY_BULK)
      setNotice(`Created ${plural(data.count || 0, 'single-use code')}. The CSV download has started.`)
      if (data.batch_id) downloadCsv(data.batch_id, `${event.slug || 'event'}-codes-${String(data.batch_id).slice(0, 8)}.csv`)
    })
  }
  const copyLink = async code => {
    try {
      await navigator.clipboard.writeText(code.share_url)
      setCopiedId(code.id)
      window.setTimeout(() => setCopiedId(current => (current === code.id ? null : current)), 2000)
    } catch {
      setQrFor(code.id)
    }
  }
  const toggleActive = code => performMutation('update_code', config => apiClient.patch(`/organizer/events/${eventId}/promo_codes/${code.id}`, { active: !code.active }, config), () => setNotice(`${capitalized(kindLabel(code))} updated.`))
  const deleteCode = code => {
    askConfirmation('delete_code', `Delete ${kindLabel(code)} ${code.code}?`, 'Remove code', config => apiClient.delete(`/organizer/events/${eventId}/promo_codes/${code.id}`, config), () => setNotice(`${capitalized(kindLabel(code))} removed.`))
  }
  if (loading) return <div className="flex justify-center py-20" role="status"><Loader2 className="w-8 h-8 text-brand-500 animate-spin" /> Loading promo codes…</div>
  if (!event) return <main className="mx-auto max-w-3xl px-4 py-8">
    <Link to="/dashboard" className="inline-flex min-h-11 items-center font-medium text-brand-800">All events</Link>
    <h1 className="mt-3 text-2xl font-bold">Promo codes</h1>
    <p role="alert" className="mt-4 text-sm text-red-800">{loadError || mutationError || 'Event access is unavailable.'}</p>
    <button type="button" disabled={refreshing} onClick={fetchData} className="btn-secondary mt-3">Retry promo codes</button>
  </main>
  if (!canManage) return <EventWorkspace eventId={eventId} event={event}><p role="status" className="text-neutral-700">Your event access does not include this tool.</p></EventWorkspace>
 const typeName = id => ticketTypes.find(type => type.id === id)?.name || `Ticket type ${id}`
 // Plain functions, not components: a component defined here would remount
 // its inputs on every keystroke.
 const ticketTypeChoices = ({ value, onChange, idPrefix, access }) => (
  <fieldset className="min-w-0 sm:col-span-2">
   <legend className="block text-sm font-medium text-neutral-700 mb-1.5">{access ? 'Unlocks these ticket types' : 'Applies to'}</legend>
   {!access && <p className="mb-2 text-xs text-neutral-500">Leave every box clear to apply to all ticket types.</p>}
   {access && <p className="mb-2 text-xs text-neutral-500">Buyers with this code see and can buy hidden types you tick. Set a type to Hidden on the Tickets page.</p>}
   <div className="grid grid-cols-1 gap-2 sm:grid-cols-2">
    {ticketTypes.map(type => (
     <label key={type.id} htmlFor={`${idPrefix}-type-${type.id}`} className="flex min-h-11 min-w-0 items-center gap-3 rounded-xl border border-neutral-200 px-3 py-2 text-sm">
      <input id={`${idPrefix}-type-${type.id}`} type="checkbox" className="h-5 w-5 shrink-0" checked={value.includes(type.id)}
       onChange={changeEvent => onChange(changeEvent.target.checked ? [...value, type.id] : value.filter(id => id !== type.id))} />
      <span className="min-w-0 flex-1 [overflow-wrap:anywhere]">{type.name}</span>
      {type.visibility && type.visibility !== 'public' && <span className="shrink-0 rounded-full bg-amber-50 px-2 py-0.5 text-xs font-semibold text-amber-950">{type.visibility === 'hidden' ? 'Hidden' : 'Off'}</span>}
     </label>
    ))}
   </div>
  </fieldset>
 )
 const kindChoices = ({ value, onChange, idPrefix, locked }) => (
  <fieldset className="min-w-0 sm:col-span-2">
   <legend className="block text-sm font-medium text-neutral-700 mb-1.5">Kind of code</legend>
   <div className="grid grid-cols-1 gap-2 sm:grid-cols-2">
    {KIND_CHOICES.map(([kind, label, help]) => (
     <label key={kind} htmlFor={`${idPrefix}-kind-${kind}`} className={`flex min-h-11 min-w-0 cursor-pointer items-start gap-3 rounded-xl border p-3 text-sm ${value === kind ? 'border-brand-600 bg-brand-50' : 'border-neutral-200'}`}>
      <input id={`${idPrefix}-kind-${kind}`} type="radio" name={`${idPrefix}-kind`} value={kind} checked={value === kind} disabled={locked}
       onChange={() => onChange(kind)} className="mt-0.5 h-5 w-5 shrink-0" />
      <span className="min-w-0"><span className="block font-semibold text-neutral-900">{label}</span><span className="block text-neutral-600">{help}</span></span>
     </label>
    ))}
   </div>
  </fieldset>
 )
 const discountFields = ({ value, setValue, idPrefix, optional }) => (<>
  <div>
   <label htmlFor={`${idPrefix}-discount_type`} className="block text-sm font-medium text-neutral-700 mb-1.5">Discount type</label>
   <select id={`${idPrefix}-discount_type`} value={value.discount_type} onChange={e => setValue({ ...value, discount_type: e.target.value })} className="input min-w-0 max-w-full">
    <option value="percentage">Percentage (%)</option>
    <option value="fixed">Fixed amount ($)</option>
   </select>
  </div>
  <div>
   <label htmlFor={`${idPrefix}-discount_value`} className="block text-sm font-medium text-neutral-700 mb-1.5">
    {value.discount_type === 'percentage' ? 'Discount (%)' : 'Discount ($)'}{optional && <span className="text-content-muted font-normal"> (optional)</span>}
   </label>
   <input type="number" inputMode="decimal" min={value.discount_type === 'percentage' ? 1 : 0.01} max={value.discount_type === 'percentage' ? 100 : undefined} step={value.discount_type === 'percentage' ? 1 : 0.01} id={`${idPrefix}-discount_value`} value={value.discount_value} onChange={e => setValue({ ...value, discount_value: e.target.value })} className="input min-w-0 max-w-full" placeholder={optional ? 'No discount' : value.discount_type === 'percentage' ? 'e.g. 20' : 'e.g. 5.00'} required={!optional} />
  </div>
  <div className="sm:col-span-2">
   <label htmlFor={`${idPrefix}-discount_scope`} className="block text-sm font-medium text-neutral-700 mb-1.5">Discount applies</label>
   <select id={`${idPrefix}-discount_scope`} value={value.discount_scope} onChange={e => setValue({ ...value, discount_scope: e.target.value })} className="input min-w-0 max-w-full">
    <option value="order">Once per order</option>
    <option value="ticket">To each ticket</option>
   </select>
  </div>
 </>)
 const access = form.kind === 'access'
 return (
  <EventWorkspace eventId={eventId} event={event}><div className="min-w-0 w-full max-w-4xl mx-auto">

   <div className="flex flex-col items-start gap-4 mb-8 sm:flex-row sm:items-center sm:justify-between">
    <div className="min-w-0">
     <h2 className="text-2xl font-bold tracking-tight text-neutral-900">Promo codes</h2>
     <p className="text-sm text-neutral-500 mt-1">Discount codes, access codes for hidden tickets, and shareable code links</p>
    </div>
    <div className="flex w-full flex-wrap gap-2 sm:w-auto">
     <button type="button" disabled={mutationsLocked} onClick={() => {
       setShowBulk(false)
       // Opening the form always starts a fresh create, so a cancelled edit's
       // values never come back as a duplicate code.
       if (editingCode || !showForm) { setEditingCode(null); setForm(EMPTY_FORM); setShowForm(true) }
       else setShowForm(false)
     }} className="btn-primary text-sm !py-2.5 gap-1.5">
      <Plus className="w-4 h-4" /> New code
     </button>
     <button type="button" disabled={mutationsLocked} onClick={() => { if (editingCode) setForm(EMPTY_FORM); setShowForm(false); setEditingCode(null); setShowBulk(!showBulk) }} className="btn-secondary text-sm !py-2.5 gap-1.5">
      <Layers className="w-4 h-4" /> Generate codes
     </button>
     {codes.length > 0 && <button type="button" disabled={refreshing} onClick={() => downloadCsv(null, `${event.slug || 'event'}-codes.csv`)} className="btn-secondary text-sm !py-2.5 gap-1.5">
      <Download className="w-4 h-4" /> Export CSV
     </button>}
    </div>
   </div>

   {confirmation && <Dialog labelledBy="promo-codes-confirm-title" onClose={() => setConfirmation(null)}>
     <h3 id="promo-codes-confirm-title" className="text-lg font-semibold text-neutral-950">Confirm action</h3>
     <p className="mt-3 break-words text-sm text-neutral-700">{confirmation.message}</p>
     <div className="mt-5 flex flex-wrap gap-3"><button type="button" className="btn-secondary" onClick={() => setConfirmation(null)}>Cancel</button><button type="button" className="btn-primary" disabled={mutationsLocked} onClick={confirmOperation}>{confirmation.label}</button></div>
   </Dialog>}
   {refreshing && <p role="status" className="mb-4 text-sm text-neutral-700">Updating the list…</p>}
   {loadError && <div role="alert" className="mb-4 rounded-xl border border-red-200 bg-red-50 p-4 text-sm text-red-800"><p>{loadError} The previous list and your draft are retained; actions are paused until the list is refreshed.</p><button type="button" disabled={refreshing} onClick={fetchData} className="mt-2 min-h-11 font-semibold underline">Retry list</button></div>}
   {mutationError && <div role="alert" className="mb-4 rounded-xl border border-red-200 bg-red-50 p-4 text-sm text-red-800"><p>{mutationError}</p><button type="button" disabled={refreshing || Boolean(activeMutation)} onClick={fetchData} className="mt-2 min-h-11 font-semibold underline">Check latest list</button></div>}
   {unconfirmed && <section aria-label="Unconfirmed operation" className="mb-4 rounded-xl border border-amber-200 bg-amber-50 p-4 text-sm text-amber-950"><p>An earlier {unconfirmed.operation.replaceAll('_', ' ')} request is not confirmed. Changes are paused to avoid repeating an unconfirmed request. Refresh the list and contact support before repeating it.</p><div className="mt-2 flex flex-wrap gap-3"><button type="button" disabled={refreshing || Boolean(activeMutation)} onClick={fetchData} className="min-h-11 font-semibold underline">Refresh latest list</button><SupportLink subject="Verify an unconfirmed event-tool operation" className="inline-flex min-h-11 items-center font-semibold underline">Contact support</SupportLink></div></section>}
   {notice && <p role="status" className="mb-4 rounded-xl border border-brand-200 bg-brand-50 p-4 text-sm text-brand-900">{notice}</p>}

   {showForm && (
    <form onSubmit={handleCreate} className="card p-4 sm:p-6 mb-6"><fieldset className="min-w-0" disabled={mutationsLocked}>
     <h3 className="font-semibold text-neutral-900 mb-4">{editingCode ? 'Edit' : 'Create'} {kindLabel(form)}</h3>
     <div className="grid grid-cols-1 sm:grid-cols-2 gap-4">
      {kindChoices({ value: form.kind, idPrefix: 'promo', locked: Boolean(editingCode),
        onChange: kind => setForm({ ...form, kind, usage_unit: kind === 'access' && !editingCode ? 'tickets' : form.usage_unit }) })}
      <div className="sm:col-span-2">
       <label htmlFor="promo-code" className="block text-sm font-medium text-neutral-700 mb-1.5">Code</label>
       <input id="promo-code" value={form.code} onChange={e => setForm({ ...form, code: e.target.value.toUpperCase() })} className="input min-w-0 max-w-full uppercase" placeholder={access ? 'e.g. SPONSORVIP' : 'e.g. SUMMER20'} maxLength={40} autoCapitalize="characters" spellCheck="false" required />
       <p className="mt-1 text-xs text-neutral-500">Letters, numbers, dashes and underscores.</p>
      </div>
      {discountFields({ value: form, setValue: setForm, idPrefix: 'promo', optional: access })}
      {ticketTypes.length > 0 && ticketTypeChoices({ value: form.ticket_type_ids, onChange: ids => setForm({ ...form, ticket_type_ids: ids }), idPrefix: 'promo', access })}
      <div>
       <label htmlFor="promo-max_uses" className="block text-sm font-medium text-neutral-700 mb-1.5">Usage limit <span className="text-content-muted font-normal">(optional)</span></label>
       <input type="number" inputMode="numeric" min="1" step="1" id="promo-max_uses" value={form.max_uses} onChange={e => setForm({ ...form, max_uses: e.target.value })} className="input min-w-0 max-w-full" placeholder="Unlimited" />
      </div>
      <div>
       <label htmlFor="promo-usage_unit" className="block text-sm font-medium text-neutral-700 mb-1.5">Count uses in</label>
       <select id="promo-usage_unit" value={form.usage_unit} disabled={Boolean(editingCode?.current_uses)} onChange={e => setForm({ ...form, usage_unit: e.target.value })} className="input min-w-0 max-w-full">
        <option value="orders">Orders</option>
        <option value="tickets">Tickets</option>
       </select>
       {editingCode?.current_uses > 0 && <p className="mt-1 text-xs text-neutral-500">Fixed once the code has been used.</p>}
      </div>
      <div className="sm:col-span-2">
       <label htmlFor="promo-max_per_buyer" className="block text-sm font-medium text-neutral-700 mb-1.5">Limit per buyer <span className="text-content-muted font-normal">(optional, in {form.usage_unit})</span></label>
       <input type="number" inputMode="numeric" min="1" step="1" id="promo-max_per_buyer" value={form.max_per_buyer} onChange={e => setForm({ ...form, max_per_buyer: e.target.value })} className="input min-w-0 max-w-full" placeholder="Unlimited" />
       <p className="mt-1 text-xs text-neutral-500">Counted by buyer email and HåfaPass account.</p>
      </div>
      <div>
       <label htmlFor="promo-starts_at" className="block text-sm font-medium text-neutral-700 mb-1.5">Starts ({event.timezone === 'Pacific/Guam' || !event.timezone ? 'Guam time' : event.timezone}) <span className="text-content-muted font-normal">(optional)</span></label>
       <input type="datetime-local" id="promo-starts_at" value={form.starts_at} onChange={e => setForm({ ...form, starts_at: e.target.value })} className="input min-w-0 max-w-full" />
      </div>
      <div>
       <label htmlFor="promo-expires_at" className="block text-sm font-medium text-neutral-700 mb-1.5">Expires ({event.timezone === 'Pacific/Guam' || !event.timezone ? 'Guam time' : event.timezone}) <span className="text-content-muted font-normal">(optional)</span></label>
       <input type="datetime-local" id="promo-expires_at" value={form.expires_at} onChange={e => setForm({ ...form, expires_at: e.target.value })} className="input min-w-0 max-w-full" />
      </div>
     </div>
     <div className="flex flex-wrap gap-3 mt-5">
      <button type="submit" disabled={saving} className="btn-primary text-sm !py-2.5">{saving ? 'Saving…' : editingCode ? 'Save changes' : 'Create code'}</button>
      <button type="button" onClick={() => { setShowForm(false); setEditingCode(null); setForm(EMPTY_FORM) }} className="btn-secondary text-sm !py-2.5">Cancel</button>
     </div>
    </fieldset></form>
   )}

   {showBulk && (
    <form onSubmit={handleBulk} className="card p-4 sm:p-6 mb-6"><fieldset className="min-w-0" disabled={mutationsLocked}>
     <h3 className="font-semibold text-neutral-900">Generate single-use codes</h3>
     <p className="mt-1 mb-4 text-sm text-neutral-600">Each code works for one order. You get a CSV with every code and its link to hand out.</p>
     <div className="grid grid-cols-1 sm:grid-cols-2 gap-4">
      {kindChoices({ value: bulk.kind, idPrefix: 'bulk', onChange: kind => setBulk({ ...bulk, kind }) })}
      <div>
       <label htmlFor="bulk-count" className="block text-sm font-medium text-neutral-700 mb-1.5">How many</label>
       <input id="bulk-count" type="number" inputMode="numeric" min="1" max="500" step="1" value={bulk.count} onChange={e => setBulk({ ...bulk, count: e.target.value })} className="input min-w-0 max-w-full" required />
      </div>
      <div>
       <label htmlFor="bulk-prefix" className="block text-sm font-medium text-neutral-700 mb-1.5">Prefix <span className="text-content-muted font-normal">(optional)</span></label>
       <input id="bulk-prefix" value={bulk.prefix} onChange={e => setBulk({ ...bulk, prefix: e.target.value.toUpperCase() })} className="input min-w-0 max-w-full uppercase" placeholder="e.g. CLASS97-" maxLength={24} autoCapitalize="characters" spellCheck="false" />
      </div>
      <div className="sm:col-span-2">
       <label htmlFor="bulk-length" className="block text-sm font-medium text-neutral-700 mb-1.5">Random characters</label>
       <input id="bulk-length" type="number" inputMode="numeric" min="6" max="16" step="1" value={bulk.length} onChange={e => setBulk({ ...bulk, length: e.target.value })} className="input min-w-0 max-w-full" required />
      </div>
      {discountFields({ value: bulk, setValue: setBulk, idPrefix: 'bulk', optional: bulk.kind === 'access' })}
      {ticketTypes.length > 0 && ticketTypeChoices({ value: bulk.ticket_type_ids, onChange: ids => setBulk({ ...bulk, ticket_type_ids: ids }), idPrefix: 'bulk', access: bulk.kind === 'access' })}
      <div className="sm:col-span-2">
       <label htmlFor="bulk-expires_at" className="block text-sm font-medium text-neutral-700 mb-1.5">Expires <span className="text-content-muted font-normal">(optional)</span></label>
       <input type="datetime-local" id="bulk-expires_at" value={bulk.expires_at} onChange={e => setBulk({ ...bulk, expires_at: e.target.value })} className="input min-w-0 max-w-full" />
      </div>
     </div>
     <div className="flex flex-wrap gap-3 mt-5">
      <button type="submit" disabled={activeMutation === 'generate_codes'} className="btn-primary text-sm !py-2.5">{activeMutation === 'generate_codes' ? 'Generating…' : 'Generate and download'}</button>
      <button type="button" onClick={() => setShowBulk(false)} className="btn-secondary text-sm !py-2.5">Cancel</button>
     </div>
    </fieldset></form>
   )}

   {codes.length === 0 ? (
    <div className="card px-4 py-8 sm:p-12 text-center">
     <Tag className="w-10 h-10 text-neutral-300 mx-auto mb-3" />
     <p className="text-content-muted">No promo codes yet</p>
     <p className="text-sm text-content-muted mt-1">Create a discount, an access code for hidden tickets, or a batch of single-use codes</p>
    </div>
   ) : (
    <div className="space-y-3">
     {codes.map(pc => {
      const report = pc.report || {}
      // The API sends sales totals only to members who can view finances.
      const showMoney = report.gross_cents !== undefined
      const Icon = pc.kind === 'access' ? KeyRound : Tag
      return (
      <div key={pc.id} className="card p-4 sm:p-5">
       <div className="flex min-w-0 flex-col gap-4 sm:flex-row sm:items-start sm:justify-between">
        <div className="flex min-w-0 flex-1 items-start gap-3 sm:gap-4">
         <div className={`w-10 h-10 shrink-0 rounded-xl flex items-center justify-center ${pc.active ? 'bg-emerald-50' : 'bg-neutral-100'}`}>
          <Icon aria-hidden="true" className={`w-5 h-5 ${pc.active ? 'text-emerald-700' : 'text-neutral-600'}`} />
         </div>
         <div className="min-w-0 flex-1">
          <div className="flex flex-wrap items-center gap-2">
           <p className="font-mono font-semibold text-neutral-900 [overflow-wrap:anywhere]">{pc.code}</p>
           <span className="rounded-full bg-neutral-100 px-2 py-0.5 text-xs font-semibold text-neutral-700">{pc.kind === 'access' ? 'Access code' : 'Promo code'}</span>
           {pc.batch_id && <span className="rounded-full bg-neutral-100 px-2 py-0.5 text-xs font-semibold text-neutral-700">Generated</span>}
          </div>
          <p className="text-sm text-content-muted [overflow-wrap:anywhere]">
           {codeDiscountLabel(pc)}
           {pc.starts_at && ` · Starts ${formatEventDateTime(pc.starts_at, eventTimeZone)}`}
           {pc.expires_at && ` · Expires ${formatEventDateTime(pc.expires_at, eventTimeZone)}`}
          </p>
          <p className="text-sm text-content-muted [overflow-wrap:anywhere]">
           {pc.ticket_type_ids?.length ? `${pc.kind === 'access' ? 'Unlocks' : 'For'} ${pc.ticket_type_ids.map(typeName).join(', ')}` : 'All ticket types'}
           {' '}&middot; {pc.current_uses}{pc.max_uses ? `/${pc.max_uses}` : ''} {pc.usage_unit === 'tickets' ? 'tickets' : 'orders'} used
           {pc.max_per_buyer && ` · ${plural(pc.max_per_buyer, pc.usage_unit === 'tickets' ? 'ticket' : 'order')} per buyer`}
          </p>
         </div>
        </div>
        <div className="flex shrink-0 flex-wrap items-center gap-1 self-end sm:self-start">
         <button type="button" onClick={() => copyLink(pc)} aria-label={`Copy link for code ${pc.code}`} className="inline-flex min-h-11 items-center gap-1.5 rounded-xl px-3 text-sm font-medium text-brand-800 hover:bg-neutral-100"><Link2 aria-hidden="true" className="h-4 w-4" />{copiedId === pc.id ? 'Copied' : 'Copy link'}</button>
         <button type="button" onClick={() => setQrFor(qrFor === pc.id ? null : pc.id)} aria-expanded={qrFor === pc.id} aria-label={`Show QR code for ${pc.code}`} className="inline-flex min-h-11 min-w-11 items-center justify-center rounded-xl hover:bg-neutral-100"><QrCode aria-hidden="true" className="h-4 w-4" /></button>
         <button type="button" disabled={mutationsLocked} onClick={() => editCode(pc)} aria-label={`Edit ${kindLabel(pc)} ${pc.code}`} className="inline-flex min-h-11 min-w-11 items-center justify-center rounded-xl hover:bg-neutral-100 focus-visible:ring-2 focus-visible:ring-brand-700"><Pencil className="h-4 w-4" /></button>
         <button
          type="button" disabled={mutationsLocked} onClick={() => toggleActive(pc)}
          className="inline-flex min-h-11 min-w-11 items-center justify-center rounded-xl hover:bg-neutral-100 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-brand-700 focus-visible:ring-offset-2 disabled:opacity-50 transition-colors"
          title={pc.active ? 'Deactivate' : 'Activate'}
          aria-label={`${pc.active ? 'Deactivate' : 'Activate'} ${kindLabel(pc)} ${pc.code}`}
         >
          {pc.active ? <ToggleRight className="w-5 h-5 text-emerald-700" /> : <ToggleLeft className="w-5 h-5 text-neutral-600" />}
         </button>
         <button
          type="button" disabled={mutationsLocked} onClick={() => deleteCode(pc)}
          className="inline-flex min-h-11 min-w-11 items-center justify-center rounded-xl text-red-700 hover:bg-red-50 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-brand-700 focus-visible:ring-offset-2 disabled:opacity-50 transition-colors"
          aria-label={`Delete ${kindLabel(pc)} ${pc.code}`}
         >
          <Trash2 className="w-4 h-4" />
         </button>
        </div>
       </div>
       <dl className={`mt-4 grid grid-cols-2 gap-px overflow-hidden rounded-xl border border-neutral-200 bg-neutral-200 text-sm ${showMoney ? 'sm:grid-cols-5' : ''}`}>
        {[['Orders', report.uses ?? 0], ['Tickets', report.tickets ?? 0],
          ...(showMoney ? [['Discount', formatMoneyCents(report.discount_cents ?? 0)], ['Gross', formatMoneyCents(report.gross_cents ?? 0)],
            ['Net', formatMoneyCents(report.net_cents ?? 0)]] : [])].map(([label, value]) => (
         <div key={label} className={`bg-white px-3 py-2 ${showMoney ? 'last:col-span-2 sm:last:col-span-1' : ''}`}>
          <dt className="text-xs text-neutral-500">{label}</dt>
          <dd className="font-semibold text-neutral-900">{value}</dd>
         </div>
        ))}
       </dl>
       {qrFor === pc.id && (
        <div className="mt-4 flex flex-col items-center gap-3 rounded-xl border border-neutral-200 p-4 sm:flex-row sm:items-start">
         <div className="rounded-lg bg-white p-2"><QRCodeSVG value={pc.share_url} size={160} level="M" title={`QR code for ${pc.code}`} /></div>
         <div className="min-w-0 text-sm">
          <p className="font-medium text-neutral-900">Scan to open the event with this code applied</p>
          <label htmlFor={`code-link-${pc.id}`} className="mt-2 block text-xs text-neutral-500">Link</label>
          <input id={`code-link-${pc.id}`} readOnly value={pc.share_url} onFocus={focusEvent => focusEvent.target.select()} className="input mt-1 w-full min-w-0 text-sm" />
         </div>
        </div>
       )}
      </div>
     )})}
    </div>
   )}
  </div></EventWorkspace>
 )
}

export default function PromoCodesPage() {
  const { id: eventId } = useParams()
  const identity = useOrganizerIdentity()
  const visit = useOrganizerPageVisit(`/dashboard/events/${eventId}/promo-codes`)
  if (!visit.active) return null
  if (!identity.ready) return <p className="p-6" role="status">Preparing your account…</p>
  return <PromoCodesSession key={`${identity.accountKey}:${identity.organizationId}:${eventId}:${visit.generation}`} eventId={eventId} identity={identity} />
}
