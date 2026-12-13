import { offlineCashScope } from '../../utils/offlineCashJournal'
import { currentScannerOwner } from '../../utils/scannerAccountBinding'
import { isCheckoutBusy, retryCheckoutBusy } from '../../utils/retryCheckoutBusy'
import { estimateCheckoutLine } from '../../utils/checkoutEstimate'
import { formatMoneyCents } from '../../utils/money'
import { calculateTender, findLocationEntry, normalizeLocationEntries, parseDollarInput, readStoredLocation, writeStoredLocation } from '../../utils/cashTender'
import OpenDoorCheckouts from './OpenDoorCheckouts'
import { useOrganizerIdentity, useOrganizerPageVisit, useOrganizerRequests } from '../../hooks/useOrganizerContext'
import NoAccessNotice from '../../components/NoAccessNotice'
import EventWorkspace from '../../components/EventWorkspace'
import { useState, useEffect, useCallback, useRef } from 'react'
import { useTranslation } from 'react-i18next'
import { useParams } from 'react-router-dom'
import { Loader2, ShoppingCart, CreditCard, Banknote, Plus, Minus, MapPin, UserCheck } from 'lucide-react'
import apiClient from '../../api/client'
import BoxOfficeReceipt from './BoxOfficeReceipt'
import { useLaunchCapabilityState } from '../../hooks/useLaunchCapabilities'
import SeatSelector from '../../components/SeatSelector'
import SupportLink from '../../components/SupportLink'
import BoxOfficeCardSale from './BoxOfficeCardSale'
import QuickTenderPanel from '../../components/boxOffice/QuickTenderPanel'
import RecentBoxOfficeSales from '../../components/boxOffice/RecentBoxOfficeSales'
import DrawerReportSection from '../../components/boxOffice/DrawerReportSection'
import OfflineCashPanel from '../../components/boxOffice/OfflineCashPanel'
import useOfflineCash from '../../hooks/useOfflineCash'

const onlineCardMethods = [
  ['door_card_link', 'boxOfficeCard.link'],
  ['door_card_keyed', 'boxOfficeCard.keyed'],
]
function heldAtLocation(event, ticketTypeId, location) {
  const holds = (event.box_office_held_inventory?.[ticketTypeId] || [])
    .filter(hold => hold.sales_location == null || hold.sales_location.toLowerCase() === location?.toLowerCase())
  return holds.length ? holds.reduce((sum, hold) => sum + hold.remaining_quantity, 0) : null
}

function availableAtLocation(event, type, location) {
  const available = type.door_available_quantity ?? (type.quantity_available == null
    ? Number.MAX_SAFE_INTEGER : type.quantity_available - type.quantity_sold)
  const held = heldAtLocation(event, type.id, location)
  const cap = type.door_allocation == null ? Number.MAX_SAFE_INTEGER
    : Math.max(0, type.door_allocation - (type.door_sold_quantity || 0) - (type.door_held_quantity || 0))
  const sharedCapacity = event.box_office_capacity_remaining ?? Number.MAX_SAFE_INTEGER
  const passCapacity = type.box_office_pass_capacity_remaining ?? Number.MAX_SAFE_INTEGER
  return Math.min(Math.min(available, sharedCapacity, passCapacity) + (held ?? 0), cap)
}

const isOnlineCard = method => onlineCardMethods.some(([key]) => method === key)
const TERMINAL_COMPLETED_STATUSES = ['completed', 'partially_refunded', 'refunded']
const ADMIT_WINDOW_TICK_MS = 60_000

// A refresh that fails for connectivity or server reasons says nothing about permissions.
const permissionLost = error => error?.fatal === true || [401, 403, 404].includes(error?.response?.status)

const readSavedSale = key => {
  try {
    const raw = window.sessionStorage.getItem(key)
    if (raw === null) return null
    const sale = JSON.parse(raw)
    const payload = sale?.payload
    const valid = typeof sale?.key === 'string' && sale.key.trim() && Number.isSafeInteger(sale.total_cents) && sale.total_cents >= 0
      && payload && (['door_cash', 'door_card'].includes(payload.payment_method) || isOnlineCard(payload.payment_method))
      && (sale.online_order_id == null || (isOnlineCard(payload.payment_method) && Number.isSafeInteger(sale.online_order_id) && sale.online_order_id > 0))
      && Array.isArray(payload.line_items) && payload.line_items.length > 0
      && payload.line_items.every(item => Number.isSafeInteger(item?.ticket_type_id) && item.ticket_type_id > 0 && Number.isSafeInteger(item?.quantity) && item.quantity > 0)
    return valid ? sale : { recoveryRequired: true }
  } catch { return { recoveryRequired: true } }
}

export function SavedBoxOffice({ owner, organizationId, eventId }) {
  const scope = offlineCashScope(owner, organizationId, eventId)
  const current = useCallback(() => {
    try {
      return owner === currentScannerOwner() && organizationId === window.localStorage.getItem('hafapass_organization_id')
    } catch { return false }
  }, [organizationId, owner])
  const [pending, setPending] = useState(() => readSavedSale(scope) ?? readSavedSale(`hafapass:pending-box-office:${owner}:${eventId}`))
  const offline = useOfflineCash({ scope, eventId, current, offlineOnly: true })
  const clearRecoveredSale = () => {
    try {
      window.sessionStorage.removeItem(scope)
      const legacy = `hafapass:pending-box-office:${owner}:${eventId}`
      if (readSavedSale(legacy)?.key === pending?.key) window.sessionStorage.removeItem(legacy)
    } catch { /* The IndexedDB journal keeps the same sale reference. */ }
    setPending(null)
  }

  if (!current()) return null
  return <div className="mx-auto max-w-lg px-3 py-4">
    <OfflineCashPanel offline={offline} pendingSale={pending} onRecover={clearRecoveredSale} current={current} />
  </div>
}

export default function BoxOfficePage() {
  const { id } = useParams()
  const identity = useOrganizerIdentity()
  const visit = useOrganizerPageVisit(`/dashboard/events/${id}/box-office`)
  if (!visit.active) return null
  if (!identity.ready) return <p role="status" className="p-6">Preparing your account…</p>
  return <BoxOfficePageSession key={`${identity.accountKey}:${identity.organizationId}:${id}:${visit.generation}`} id={id} identity={identity} />
}

function BoxOfficePageSession({ id, identity }) {
  const { t } = useTranslation()
  const { current, beginRequest } = useOrganizerRequests(identity, `/dashboard/events/${id}/box-office`)
  const requestApi = useCallback(async (method, url, payload, options = {}) => {
    const request = beginRequest()
    if (!request) throw new DOMException('Page context changed', 'AbortError')
    try {
      const response = method === 'get' || method === 'delete'
        ? await apiClient[method](url, { ...payload, ...request.config })
        : await apiClient[method](url, payload, { ...options, ...request.config })
      if (!request.current()) throw new DOMException('Page context changed', 'AbortError')
      return response
    } finally { request.release() }
  }, [beginRequest])
  const { capabilities, status: capabilityStatus, retry: retryCapabilities } = useLaunchCapabilityState()
  const [event, setEvent] = useState(null)
  const [loading, setLoading] = useState(true)
  const [error, setError] = useState(null)
  const [countsStale, setCountsStale] = useState(false)
  const eventLoaded = useRef(false)
  const lastTicketTypes = useRef(new Map())
  const saleErrorRef = useRef(null)
  const [quantities, setQuantities] = useState({})
  const [buyerInfoOpen, setBuyerInfoOpen] = useState(false)
  const [buyerName, setBuyerName] = useState('')
  const [buyerEmail, setBuyerEmail] = useState('')
  const [paymentMethod, setPaymentMethod] = useState('door_cash')
  const [submitting, setSubmitting] = useState(false)
  const [retryingBusy, setRetryingBusy] = useState(false)
  const [summary, setSummary] = useState(null)
  const eventLoadGeneration = useRef(0)
  const summaryLoadGeneration = useRef(0)
  const pendingCheckVersionRef = useRef(0)
  const [cardAccount, setCardAccount] = useState(null)
  const [saleError, setSaleError] = useState(null)
  const [onlineSaleInitial, setOnlineSaleInitial] = useState(null)
  const [recoveredOrderId, setRecoveredOrderId] = useState(null)
  const saleRequestBusy = useRef(false)
  const [seatReservation, setSeatReservation] = useState(null)
  const [seatSelectorKey, setSeatSelectorKey] = useState(0)

  // Quick tender state (UI-only math; never alters order totals)
  const [tenderMode, setTenderMode] = useState('none')
  const [tenderCents, setTenderCents] = useState(null)
  const [customTenderInput, setCustomTenderInput] = useState('')

  // Sell and admit now toggle (default ON for single-night events, OFF for multi-night passes)
  const [admitNowPref, setAdmitNowPref] = useState(true)
  const [idCheckConfirmed, setIdCheckConfirmed] = useState(false)
  const [admitClockNowMs, setAdmitClockNowMs] = useState(() => Date.now())
  const [admitWindowClockOffsetMs, setAdmitWindowClockOffsetMs] = useState(0)

  // Sales location (persisted per device in localStorage wrapped in try/catch)
  const locationStorageKey = `hafapass:box-office-location:${identity.organizationId ?? 'default'}:${id}`
  const [salesLocation, setSalesLocation] = useState('Door')

  // Server-side pending recovery status + refresh counter for Recent sales & Drawer report
  const [checkingPending, setCheckingPending] = useState(false)
  const [pendingCheckNotice, setPendingCheckNotice] = useState('')
  const [salesRefreshToken, setSalesRefreshToken] = useState(0)

  const legacyStorageKey = `hafapass:pending-box-office:${identity.owner}:${id}`
  const saleStorageKey = offlineCashScope(identity.owner, identity.organizationId, id)
  const receiptStorageKey = `hafapass:box-office-receipt:${identity.owner}:${identity.organizationId ?? 'default'}:${id}`
  const [lastOrder, setLastOrder] = useState(() => {
    try {
      const orderId = Number(window.sessionStorage.getItem(receiptStorageKey))
      return Number.isSafeInteger(orderId) && orderId > 0 ? { id: orderId } : null
    } catch { return null }
  })
  const authorizedEvent = useRef(false)
  const [accessRefreshing, setAccessRefreshing] = useState(false)
  const importedLegacyKey = useRef(null)
  const [pendingSale, setPendingSale] = useState(() => readSavedSale(saleStorageKey))
  const pendingSaleRef = useRef(pendingSale)
  const saleLocked = submitting || accessRefreshing || Boolean(pendingSale)
  const onlineOrderId = pendingSale?.online_order_id
  const cardSalePath = `/organizer/events/${id}/box_office_card_sales`
  const onlinePayment = isOnlineCard(paymentMethod)

  const locationEntries = normalizeLocationEntries(event?.box_office_locations)
  const locationOptions = locationEntries.map(entry => entry.name)
  const selectedLocationEntry = findLocationEntry(event?.box_office_locations, salesLocation)
  const locationAdmitsAtDoor = Boolean(selectedLocationEntry?.admits_at_door)

  const selectSalesLocation = nextLocation => {
    setSalesLocation(nextLocation)
    if (!event.assigned_seating) {
      setQuantities(previous => Object.fromEntries((event.ticket_types || []).map(type =>
        [type.id, Math.min(previous[type.id] || 0, availableAtLocation(event, type, nextLocation))])))
    }
    writeStoredLocation(locationStorageKey, nextLocation)
    const entry = findLocationEntry(event?.box_office_locations, nextLocation)
    setAdmitNowPref(Boolean(entry?.admits_at_door))
  }

  const resetTender = () => {
    setTenderMode('none')
    setTenderCents(null)
    setCustomTenderInput('')
  }

  // Refresh counts and prune unavailable types without replacing the next sale's draft.
  const fetchEvent = useCallback(async ({ keepDraft = false } = {}) => {
    const generation = ++eventLoadGeneration.current
    const canApply = () => current() && generation === eventLoadGeneration.current
    if (!current()) return
    const wasAuthorized = authorizedEvent.current
    setError(null)
    authorizedEvent.current = false
    setAccessRefreshing(true)
    try {
      const res = await requestApi('get', `/organizer/events/${id}`)
      if (!canApply()) return
      if (String(res.data.id) !== String(id) || res.data.organization_id == null || (identity.organizationId != null && String(res.data.organization_id) !== String(identity.organizationId))) {
        throw Object.assign(new Error('Event authorization does not match this page'), { fatal: true })
      }
      if (res.data.permissions?.box_office !== true) throw Object.assign(new Error('Box office access is not available for your role'), { fatal: true, boxOfficeDenied: true })
      authorizedEvent.current = true
      eventLoaded.current = true
      setCountsStale(false)
      // Legacy operations have no organization namespace. Import only after
      // this bound event response proves their original event is accessible.
      try {
        const legacy = readSavedSale(legacyStorageKey)
        if (legacy?.recoveryRequired) {
          pendingSaleRef.current = legacy
          setPendingSale(legacy)
        } else if (legacy?.key && !pendingSaleRef.current) {
          window.sessionStorage.setItem(saleStorageKey, JSON.stringify(legacy))
          pendingSaleRef.current = legacy
          setPendingSale(legacy)
        }
        if (legacy?.key && legacy.key === pendingSaleRef.current?.key) importedLegacyKey.current = legacy.key
      } catch {
        const unresolved = { recoveryRequired: true }
        pendingSaleRef.current = unresolved
        setPendingSale(unresolved)
      }
      const loadedAtMs = Date.now()
      const serverNowMs = Date.parse(res.data.box_office_admit_window?.server_now || res.data.box_office_server_now)
      setAdmitWindowClockOffsetMs(Number.isFinite(serverNowMs) ? serverNowMs - loadedAtMs : 0)
      setAdmitClockNowMs(loadedAtMs)
      setEvent(res.data)
      const previousTypes = lastTicketTypes.current
      const ticketTypes = new Map((res.data.ticket_types || []).map(type => [String(type.id), type.visibility]))
      lastTicketTypes.current = ticketTypes
      if (keepDraft) {
        if (!pendingSaleRef.current) {
          setSalesLocation(previous => findLocationEntry(res.data.box_office_locations, previous).name)
          // Door-only hidden types are saleable. Drop types newly hidden
          // during this draft, switched off, or removed from the catalog.
          setQuantities(previous => Object.fromEntries(Object.entries(previous).filter(([typeId]) =>
            ticketTypes.has(typeId) && ticketTypes.get(typeId) !== 'off' &&
            (ticketTypes.get(typeId) !== 'hidden' || previousTypes.get(typeId) === 'hidden'))))
        }
        return
      }
      const resolvedLoc = readStoredLocation(locationStorageKey, res.data.box_office_locations)
      const activeLoc = pendingSaleRef.current?.payload?.sales_location || resolvedLoc
      setSalesLocation(activeLoc)
      const activeLocEntry = findLocationEntry(res.data.box_office_locations, activeLoc)
      // Initialize quantities to 0
      const initial = {}
      res.data.ticket_types?.forEach(tt => { initial[tt.id] = 0 })
      if (!pendingSaleRef.current) {
        setQuantities(initial)
        setAdmitNowPref(Boolean(activeLocEntry?.admits_at_door))
      } else if (!pendingSaleRef.current.recoveryRequired) {
        const payload = pendingSaleRef.current.payload
        setQuantities(Object.fromEntries(payload.line_items.map(item => [item.ticket_type_id, item.quantity])))
        setBuyerInfoOpen(isOnlineCard(payload.payment_method) || Boolean(payload.buyer_name || payload.buyer_email))
        setBuyerName(payload.buyer_name || '')
        setBuyerEmail(payload.buyer_email || '')
        setPaymentMethod(payload.payment_method)
        if (typeof payload.admit_now === 'boolean') setAdmitNowPref(payload.admit_now)
      }
    } catch (refreshError) {
      if (!canApply()) return
      if (eventLoaded.current && !permissionLost(refreshError)) {
        // Bad signal after a sale must not take the receipt away: keep the page and say the counts are old.
        authorizedEvent.current = wasAuthorized
        setCountsStale(true)
      } else {
        eventLoaded.current = false
        setError(refreshError?.boxOfficeDenied || refreshError?.response?.status === 403 ? 'denied' : 'failed')
      }
    } finally {
      if (canApply()) { setLoading(false); setAccessRefreshing(false) }
    }
  }, [id, requestApi, current, identity.organizationId, legacyStorageKey, saleStorageKey, locationStorageKey])

  const [admissionContext, setAdmissionContext] = useState(null)
  const admissionContextGeneration = useRef(0)
  const fetchAdmissionContext = useCallback(async () => {
    const generation = ++admissionContextGeneration.current
    const canApply = () => current() && generation === admissionContextGeneration.current
    if (!current()) return
    try {
      const res = await requestApi('get', `/organizer/events/${id}/box_office/admission_context`)
      if (!canApply()) return
      setAdmissionContext(res.data?.rows || [])
    } catch {
      // Admission context is advisory — a failure does not block sales.
    }
  }, [id, requestApi, current])

  const fetchSummary = useCallback(async () => {
    const generation = ++summaryLoadGeneration.current
    const canApply = () => current() && generation === summaryLoadGeneration.current
    if (!current()) return
    try {
      const res = await requestApi('get', `/organizer/events/${id}/box_office/summary`)
      if (!canApply()) return
      setSummary(res.data)
    } catch {
      // The confirmed sale and saved operation remain independent of summary availability.
    }
  }, [id, requestApi, current])

  const fetchCardAccount = useCallback(async () => {
    try {
      const res = await requestApi('get', '/organizer/card_present_account')
      if (!current()) return
      setCardAccount(res.data)
    } catch {
      if (!current()) return
      setCardAccount({ status: 'unavailable', payment_ready: false })
    }
  }, [requestApi, current])

  const updateAfterOfflineChange = useCallback(orderId => {
    if (orderId) setLastOrder({ id: orderId })
    void fetchSummary()
    // A background sync must not clear the next customer's cart (or win over an undo's draft-keeping refresh).
    void fetchEvent({ keepDraft: true })
    setSalesRefreshToken(value => value + 1)
  }, [fetchEvent, fetchSummary])
  const offline = useOfflineCash({ scope: saleStorageKey, eventId: id, current, requestApi,
    onChange: updateAfterOfflineChange })

  const recoverOfflineSale = () => {
    try {
      window.sessionStorage.removeItem(saleStorageKey)
      if (importedLegacyKey.current === pendingSaleRef.current?.key) window.sessionStorage.removeItem(legacyStorageKey)
    } catch { /* IndexedDB retains the UUID if the online journal is still present on reload. */ }
    pendingSaleRef.current = null
    setPendingSale(null)
    setQuantities({})
    setBuyerInfoOpen(false)
    setBuyerName('')
    setBuyerEmail('')
    setSaleError(null)
    resetTender()
  }

  useEffect(() => { fetchEvent(); fetchSummary(); fetchCardAccount(); fetchAdmissionContext() }, [fetchAdmissionContext, fetchCardAccount, fetchEvent, fetchSummary])

  // Refresh the local clock every minute (and when returning to the tab) so a
  // box-office page left open across doors-open or event-end updates the
  // admission-window open flag without waiting for a manual reload.
  useEffect(() => {
    if (!event) return undefined
    const tick = () => setAdmitClockNowMs(Date.now())
    const interval = window.setInterval(tick, ADMIT_WINDOW_TICK_MS)
    const onVisible = () => { if (!document.hidden) tick() }
    document.addEventListener('visibilitychange', onVisible)
    return () => {
      window.clearInterval(interval)
      document.removeEventListener('visibilitychange', onVisible)
    }
  }, [event])

  const updateQty = (ttId, delta) => {
    setQuantities(prev => ({
      ...prev,
      [ttId]: Math.max(0, (prev[ttId] || 0) + delta)
    }))
  }

  const handleSaleUndone = orderId => {
    setLastOrder(previous => previous?.id === orderId ? null : previous)
    try {
      if (window.sessionStorage.getItem(receiptStorageKey) === String(orderId)) {
        window.sessionStorage.removeItem(receiptStorageKey)
      }
    } catch { /* The receipt is already dismissed on screen. */ }
    fetchEvent({ keepDraft: true })
    fetchSummary()
    setSalesRefreshToken(value => value + 1)
  }

  const updateReceipt = useCallback(receipt => {
    setLastOrder(previous => previous && previous.id === receipt.id ? { ...previous, receipt } : previous)
  }, [])

  const openReceiptOrder = useCallback(order => {
    setLastOrder(order)
    try {
      window.sessionStorage.setItem(receiptStorageKey, String(order.id))
    } catch {
      // Receipt stays open in memory even if storage is unavailable.
    }
  }, [receiptStorageKey])

  // A failed sale explains itself where the volunteer is looking, not above the fold.
  useEffect(() => {
    if (!saleError) return
    saleErrorRef.current?.focus({ preventScroll: true })
    saleErrorRef.current?.scrollIntoView?.({ block: 'center' })
  }, [saleError])

  const totalItems = Object.values(quantities).reduce((s, q) => s + q, 0)
  const totalCents = seatReservation
    ? seatReservation.seats.reduce((sum, seat) => sum + seat.price_cents, 0)
    : event?.ticket_types?.reduce((s, tt) => s + (quantities[tt.id] || 0) * (tt.current_price_cents ?? tt.price_cents), 0) || 0

  const cartTypes = event?.ticket_types?.filter(type => quantities[type.id] > 0) ?? []
  const passTypes = cartTypes.filter(type => type.is_pass)
  const hasPassInCart = passTypes.length > 0
  const mustSelectPass = !cartTypes.length && event?.ticket_types?.length > 0 && event.ticket_types.every(type => type.is_pass)
  const typeHasStoredVerify = (typeId) => {
    if (admissionContext) {
      const row = admissionContext.find(r => r.ticket_type_id === typeId)
      if (row) return row.stored_door_check_mode === 'verify'
    }
    return event?.ticket_types?.find(t => t.id === typeId)?.door_check_mode === 'verify'
  }
  const typeIsAgeRestricted = (typeId) => {
    if (admissionContext) {
      return admissionContext.some(row => row.ticket_type_id === typeId && row.restricted && row.stored_door_check_mode !== 'verify')
    }
    return false
  }
  const hasStoredVerifyInCart = Boolean(event?.ticket_types?.some(tt => typeHasStoredVerify(tt.id) && (quantities[tt.id] || 0) > 0))
  const hasAgeRestrictedInCart = Boolean(event?.ticket_types?.some(tt => typeIsAgeRestricted(tt.id) && (quantities[tt.id] || 0) > 0))

  const admitWindow = event?.box_office_admit_window
  const hasAdmitWindow = Boolean(event && Object.prototype.hasOwnProperty.call(event, 'box_office_admit_window'))
  const admitWindowOpensAtMs = admitWindow?.opens_at ? Date.parse(admitWindow.opens_at) : Number.NaN
  const admitWindowClosesAtMs = admitWindow?.closes_at ? Date.parse(admitWindow.closes_at) : Number.NaN
  const serverAlignedNowMs = admitClockNowMs + admitWindowClockOffsetMs
  const admitWindowOpen = !hasAdmitWindow ||
    (serverAlignedNowMs >= admitWindowOpensAtMs && serverAlignedNowMs < admitWindowClosesAtMs)
  const admitWindowBeforeOpen = admitWindowOpensAtMs > serverAlignedNowMs
  const admitWindowOpensLabel = admitWindowBeforeOpen
    ? new Intl.DateTimeFormat('en-US', {
      dateStyle: 'medium',
      timeStyle: 'short',
      timeZone: event?.timezone || 'Pacific/Guam',
    }).format(new Date(admitWindowOpensAtMs))
    : null
  const passNight = passTypes[0]?.box_office_admit_windows
    ?.filter(night => serverAlignedNowMs >= Date.parse(night.opens_at) && serverAlignedNowMs < Date.parse(night.closes_at)
      && (!cartTypes.some(type => !type.is_pass) || night.event_id === event.id)
      && passTypes.every(type => type.box_office_admit_windows?.some(window => window.event_id === night.event_id)))
    .sort((a, b) => Date.parse(b.opens_at) - Date.parse(a.opens_at) || a.event_id - b.event_id)[0]
  const hasWaiverInCart = cartTypes.some(type => type.box_office_waiver_required)
  const admitNowBlockedReason = hasWaiverInCart ? 'waiver'
    : hasStoredVerifyInCart ? 'verify'
    : !locationAdmitsAtDoor ? 'location'
    : mustSelectPass || (hasPassInCart && !passNight) ? 'pass'
    : !hasPassInCart && !admitWindowOpen ? 'window'
    : null
  const effectiveAdmitNow = paymentMethod === 'door_cash' && !admitNowBlockedReason && admitNowPref

  const admissionNight = hasPassInCart && passNight ? passNight.event_id : event?.id
  const restrictedAdmissionCount = admissionContext && admissionNight ? cartTypes.reduce((total, type) => {
    const qty = quantities[type.id] || 0
    if (qty <= 0) return total
    const row = admissionContext.find(r => r.ticket_type_id === type.id && r.admission_event_id === admissionNight && r.restricted)
    if (!row) return total
    return total + qty * (row.admissions_per_night || 1)
  }, 0) : 0
  const restrictedCartScope = admissionContext && admissionNight ? cartTypes.flatMap(type => {
    if (!(quantities[type.id] > 0)) return []
    return admissionContext
      .filter(r => r.ticket_type_id === type.id && r.admission_event_id === admissionNight && r.restricted)
      .map(r => ({
        ticket_type_id: r.ticket_type_id,
        admission_event_id: r.admission_event_id,
        outcome: 'ok',
        min_age: r.min_age,
        rule_version: r.rule_version,
        service_day: r.service_day,
      }))
  }) : []

  const idCheckResetKey = JSON.stringify(Object.entries(quantities).filter(([, q]) => q > 0).sort())
  useEffect(() => { setIdCheckConfirmed(false) }, [idCheckResetKey, admissionContext, admissionNight])

  const lines = Object.entries(quantities)
    .filter(([, quantity]) => quantity > 0)
    .map(([ticket_type_id, quantity]) => ({ ticket_type_id: Number(ticket_type_id), quantity }))
  const lineExceedsStock = lines.some(line => {
    const type = cartTypes.find(type => type.id === line.ticket_type_id)
    return !type || line.quantity > availableAtLocation(event, type, salesLocation)
  })
  const unreservedByType = new Map(lines.map(line => [line.ticket_type_id,
    Math.max(0, line.quantity - (heldAtLocation(event, line.ticket_type_id, salesLocation) ?? 0))]))
  const unreservedItems = [...unreservedByType.values()].reduce((total, quantity) => total + quantity, 0)
  const passDemandByType = new Map(passTypes.map(type => [type.id,
    unreservedByType.get(type.id) * (type.admissions_per_night ?? 1)]))
  const passNightExceedsStock = event?.box_office_pass_capacity_groups?.some(group =>
    group.ticket_type_ids.reduce((total, typeId) => total + (passDemandByType.get(typeId) ?? 0), 0) > group.remaining)
  const cartExceedsStock = !event?.assigned_seating &&
    (lineExceedsStock || passNightExceedsStock || unreservedItems > (event?.box_office_capacity_remaining ?? Infinity))
  const feeLines = onlinePayment
    ? lines.map(line => estimateCheckoutLine(event, line, { seats: seatReservation?.seats }))
    : []
  const feeTotal = feeLines.every(line => line?.feeCents != null)
    ? feeLines.reduce((sum, line) => sum + line.feeCents, 0)
    : null
  const onlineQuote = pendingSale
    ? pendingSale.online_quote
    : feeTotal === null ? null : { total: totalCents + feeTotal, fee: feeTotal }
  const saleBarTotal = onlinePayment ? onlineQuote?.total : pendingSale?.total_cents ?? totalCents

  const postOnlineCardSale = useCallback(async sale => {
    const { payload, key } = sale
    const { expected_total_cents: _cashQuote, admit_now: _admitNow, ...checkoutPayload } = payload
    const response = await requestApi('post', cardSalePath, {
      ...checkoutPayload, expected_total_cents: sale.online_quote?.total,
    }, { headers: { 'Idempotency-Key': key } })
    return response.data
  }, [cardSalePath, requestApi])

  const restoreOnlineSetup = useCallback(() => postOnlineCardSale(pendingSaleRef.current), [postOnlineCardSale])

  const keepOnlineSale = (sale, orderId, initial = null) => {
    const saved = { ...sale, online_order_id: orderId }
    window.sessionStorage.setItem(saleStorageKey, JSON.stringify(saved))
    pendingSaleRef.current = saved
    setPendingSale(saved)
    setOnlineSaleInitial(initial)
  }

  const finishOnlineSale = () => {
    if (!current()) return
    try {
      window.sessionStorage.removeItem(saleStorageKey)
    } catch {
      setSaleError({ message: t('boxOfficeCard.storageError') })
      return
    }
    pendingSaleRef.current = null
    setPendingSale(null)
    setOnlineSaleInitial(null)
    setPaymentMethod('door_cash')
    setBuyerInfoOpen(false)
    setBuyerName('')
    setBuyerEmail('')
    setSeatReservation(null)
    setSeatSelectorKey(value => value + 1)
    setSaleError(null)
    resetTender()
    fetchEvent()
    fetchSummary()
    setSalesRefreshToken(value => value + 1)
  }

  const clearPendingAndReset = (completedOrder, tenderSummary = null, scanNow = null) => {
    if (['completed', 'partially_refunded', 'refunded'].includes(completedOrder.status)) {
      setLastOrder({ id: completedOrder.id, receipt: completedOrder.receipt, fresh: true, tenderSummary, scanNow })
      try {
        window.sessionStorage.setItem(receiptStorageKey, String(completedOrder.id))
      } catch {
        // The confirmed order is available in this tab even if storage is full.
      }
    }
    try {
      window.sessionStorage.removeItem(saleStorageKey)
      if (importedLegacyKey.current === pendingSaleRef.current?.key) window.sessionStorage.removeItem(legacyStorageKey)
    } catch {
      // Ignore storage cleanup errors once confirmed on server.
    }
    pendingSaleRef.current = null
    setPendingSale(null)
    setPendingCheckNotice('')
    setSaleError(null)
    const reset = {}
    event?.ticket_types?.forEach(tt => { reset[tt.id] = 0 })
    setQuantities(reset)
    setBuyerInfoOpen(false)
    setBuyerName('')
    setBuyerEmail('')
    setSeatReservation(null)
    setSeatSelectorKey(value => value + 1)
    resetTender()
    fetchSummary()
    fetchEvent()
    setSalesRefreshToken(value => value + 1)
  }

  const handleCheckPendingServerStatus = async () => {
    const saved = pendingSaleRef.current
    if (!saved?.key || checkingPending || saleRequestBusy.current || !current()) return
    const requestedKey = saved.key
    const lookupVersion = ++pendingCheckVersionRef.current
    setCheckingPending(true)
    setPendingCheckNotice('')
    try {
      const { data } = await requestApi('get', `/organizer/events/${id}/box_office/recover`, {
        headers: { 'Idempotency-Key': requestedKey },
      })
      if (!current() || pendingCheckVersionRef.current !== lookupVersion || pendingSaleRef.current?.key !== requestedKey) return
      const state = data?.state
      const method = data?.payment_method || saved.payload?.payment_method
      if (state === 'completed' && data?.receipt) {
        clearPendingAndReset({
          id: data.order_id,
          status: data.receipt.status || data.status || 'completed',
          receipt: data.receipt,
        })
      } else if (state === 'pending_payment') {
        if (isOnlineCard(method) && data?.order_id && data?.card_sale_accessible !== false) {
          keepOnlineSale(saved, data.order_id)
        } else {
          setPendingCheckNotice(t('boxOfficeCashTable.serverStatusPendingPayment'))
        }
      } else if (state === 'outcome_unknown') {
        if (data?.reason === 'in_progress') {
          setPendingCheckNotice(t('boxOfficeCashTable.recoverInProgress'))
        } else if (isOnlineCard(method) && data?.order_id && data?.card_sale_accessible) {
          keepOnlineSale(saved, data.order_id)
        } else {
          setPendingCheckNotice(t(isOnlineCard(method) && data?.card_sale_accessible === false
            ? 'boxOfficeCashTable.serverStatusOutcomeUnknownNoCardAccess'
            : 'boxOfficeCashTable.serverStatusOutcomeUnknown'))
        }
      } else if (state === 'failed') {
        if (isOnlineCard(method) && data?.order_id && data?.card_sale_accessible !== false) {
          keepOnlineSale(saved, data.order_id)
        } else {
          try {
            window.sessionStorage.removeItem(saleStorageKey)
            if (importedLegacyKey.current === saved.key) window.sessionStorage.removeItem(legacyStorageKey)
          } catch {
            // Ignore storage cleanup errors once confirmed failed on server.
          }
          pendingSaleRef.current = null
          setPendingSale(null)
          setPendingCheckNotice('')
          setSaleError({ message: t('boxOfficeCashTable.serverStatusFailed'), reconciliationRequired: false })
        }
      } else {
        setPendingCheckNotice(t('boxOfficeCashTable.serverStatusNotFound'))
      }
    } catch (err) {
      if (current() && pendingCheckVersionRef.current === lookupVersion && pendingSaleRef.current?.key === requestedKey && err?.name !== 'AbortError' && err?.name !== 'CanceledError') {
        setPendingCheckNotice(err.response?.data?.error || t('boxOfficeCashTable.recoverError'))
      }
    } finally {
      if (current() && pendingCheckVersionRef.current === lookupVersion) setCheckingPending(false)
    }
  }

  const currentTenderSummary = () => {
    if (paymentMethod !== 'door_cash' || totalCents <= 0) return null
    const rawTender = tenderMode === 'exact'
      ? totalCents
      : tenderMode === 'preset'
        ? tenderCents
        : tenderMode === 'custom'
          ? parseDollarInput(customTenderInput)
          : null
    if (rawTender == null || Number.isNaN(rawTender)) return null
    const calc = calculateTender({ totalCents, tenderedCents: rawTender })
    if (calc.status === 'change' || calc.status === 'exact') {
      return { tenderedCents: calc.tenderedCents, changeDueCents: calc.changeDueCents }
    }
    return null
  }

  const handleSale = async () => {
    if (!current() || !authorizedEvent.current || checkingPending || pendingSaleRef.current?.recoveryRequired) return
    if (saleRequestBusy.current || accessRefreshing || pendingSaleRef.current?.online_order_id ||
        (!pendingSaleRef.current && (totalItems === 0 || cartExceedsStock || (onlinePayment && !onlineQuote)))) return
    saleRequestBusy.current = true
    const recoveringSavedSale = Boolean(pendingSaleRef.current)
    const capturedTender = recoveringSavedSale ? null : currentTenderSummary()
    setSubmitting(true)
    setSaleError(null)
    setPendingCheckNotice('')
    // Starting the next sale dismisses the previous buyer's receipt so it can never be mistaken for this one.
    setLastOrder(null)
    try { window.sessionStorage.removeItem(receiptStorageKey) } catch { /* the receipt is already dismissed on screen */ }

    try {
      let sale = pendingSaleRef.current
      if (!sale) {
        const payload = {
          line_items: lines,
          seat_hold_token: seatReservation?.seatHoldToken,
          payment_method: paymentMethod,
          sales_location: salesLocation,
          buyer_name: buyerName || undefined,
          buyer_email: buyerEmail || undefined,
          expected_total_cents: totalCents,
        }
        if (paymentMethod === 'door_cash') {
          payload.admit_now = effectiveAdmitNow
          if (effectiveAdmitNow && hasAgeRestrictedInCart && idCheckConfirmed && restrictedAdmissionCount > 0) {
            payload.id_check_capable = true
            payload.id_check_outcome = 'ok'
            payload.id_check_count = restrictedAdmissionCount
            payload.id_check_scope = restrictedCartScope
          }
        }
        sale = {
          key: `box-office-${crypto.randomUUID()}`,
          payload,
          total_cents: totalCents,
          ...(onlinePayment && { online_quote: onlineQuote }),
          created_at: new Date().toISOString(),
        }
        // Persist before recording the sale: a lost response or reload keeps the same cash or card identity.
        window.sessionStorage.setItem(saleStorageKey, JSON.stringify(sale))
        pendingSaleRef.current = sale
        setPendingSale(sale)
      }
      const retryOptions = { current, onRetry: setRetryingBusy, budgetMs: 15_000, initialBackoffMs: 1_000 }
      if (isOnlineCard(sale.payload.payment_method)) {
        const onlineOrder = await retryCheckoutBusy(() => postOnlineCardSale(sale), retryOptions)
        if (current()) keepOnlineSale(sale, onlineOrder.id, onlineOrder)
        return
      }
      const hasOfflineFallback = sale.payload.admit_now && offline.journal?.pack?.sales_location === sale.payload.sales_location
      const res = await retryCheckoutBusy(() => requestApi('post', `/organizer/events/${id}/box_office`, sale.payload,
        { headers: { 'Idempotency-Key': sale.key }, ...(hasOfflineFallback && { timeout: 5000 }) }), retryOptions)
      if (!current()) return
      const terminalCompleted = TERMINAL_COMPLETED_STATUSES.includes(res.data?.status) &&
        !res.data?.card_present_payment?.reconciliation_required
      if (!terminalCompleted) {
        setSaleError({
          message: res.data?.error || t('boxOfficeCashTable.serverStatusOutcomeUnknown'),
          reconciliationRequired: true,
          orderId: res.data?.id,
        })
        return
      }
      clearPendingAndReset(res.data, capturedTender, res.data?.scan_now)
    } catch (err) {
      if (!current()) return
      if (isCheckoutBusy(err)) {
        setSaleError({ message: t('boxOfficeCard.busyTryAgain') })
        return
      }
      const fallback = pendingSaleRef.current?.payload
      if (!err.response && fallback?.admit_now && offline.journal?.pack?.sales_location === fallback.sales_location) {
        offline.setActive(true)
      }
      const data = err.response?.data
      const priceChanged = data?.code === 'price_changed'
      const stockUnavailable = err.response?.status === 422 && data?.code === 'stock_unavailable'
      const isOnlineSale = isOnlineCard(pendingSaleRef.current?.payload?.payment_method || paymentMethod)
      if (isOnlineSale && data?.order_id && pendingSaleRef.current) {
        keepOnlineSale(pendingSaleRef.current, data.order_id)
        return
      }
      const uncertain = data?.terminal_state !== 'failed'
      setSaleError({
        message: data?.error || (uncertain ? 'The connection was interrupted. This sale may have completed. Retry this saved sale or ask a manager to verify its outcome.' : 'Failed to process sale.'),
        reconciliationRequired: uncertain,
        orderId: data?.order_id,
      })
      if (!uncertain) {
        window.sessionStorage.removeItem(saleStorageKey)
        if (importedLegacyKey.current === pendingSaleRef.current?.key) window.sessionStorage.removeItem(legacyStorageKey)
        pendingSaleRef.current = null
        setPendingSale(null)
        if (priceChanged || stockUnavailable) void fetchEvent({ keepDraft: true })
      }
    } finally {
      saleRequestBusy.current = false
      if (current()) setSubmitting(false)
    }
  }

  const offlinePanel = <OfflineCashPanel offline={offline} event={event} location={salesLocation}
    admittingLocation={locationAdmitsAtDoor} pendingSale={pendingSale} onRecover={recoverOfflineSale} current={current} />
  if (offline.active) {
    return event ? <EventWorkspace eventId={id} event={event}><div className="mx-auto max-w-lg">{offlinePanel}</div></EventWorkspace>
      : <div className="mx-auto max-w-lg px-3 py-4">{offlinePanel}</div>
  }

  if (loading) return <div className="flex justify-center py-20"><Loader2 className="w-8 h-8 text-brand-500 animate-spin" /></div>
  if (error && offline.journal?.pack) {
    return <div className="mx-auto max-w-lg px-3 py-4">{offlinePanel}
      <button type="button" onClick={fetchEvent} className="btn-secondary min-h-11">{t('offlineCash.retryEvent')}</button>
    </div>
  }
  if (error === 'denied') return <div className="mx-auto max-w-2xl px-4 py-8">
    <NoAccessNotice title={t('pageTitles.boxOffice')} detail={t('boxOfficeCashTable.denied')} />
  </div>
  if (error) return <div role="alert" className="max-w-2xl mx-auto px-4 py-8 text-center text-red-700"><p>Failed to load event.</p><button type="button" onClick={fetchEvent} className="btn-primary mt-4">Retry event</button></div>

  return (
    <EventWorkspace eventId={id} event={event}><div className="max-w-4xl mx-auto pb-[calc(6rem+env(safe-area-inset-bottom))] max-sm:[&_:is(input,select,textarea,button,a,summary)]:scroll-mb-[calc(6rem+env(safe-area-inset-bottom))] sm:pb-0">
      {/* Header */}
      <div className="flex flex-wrap items-start justify-between gap-4 mb-6">
        <div className="flex items-center gap-3">
          <ShoppingCart className="w-6 h-6 text-brand-600 shrink-0" />
          <div>
            <h2 className="text-2xl font-bold text-neutral-900 font-display">Box office</h2>
            <p className="text-sm text-neutral-500">{event.title}</p>
          </div>
        </div>

        {/* Sales Location Picker */}
        <div className="w-full sm:w-auto rounded-xl border border-neutral-200 bg-white px-3.5 py-2.5">
          <div className="flex items-center gap-1.5 text-xs font-semibold text-neutral-600">
            <MapPin aria-hidden="true" className="h-3.5 w-3.5 text-brand-600" />
            <span id="box-office-location-label">{t('boxOfficeCashTable.locationLabel')}</span>
          </div>
          {locationOptions.length === 1 ? (
            <p className="mt-1 text-sm font-semibold text-neutral-900" data-testid="active-sales-location">{salesLocation}</p>
          ) : locationOptions.length <= 6 ? (
            <div className="mt-1.5 flex flex-wrap gap-1.5" role="group" aria-labelledby="box-office-location-label">
              {locationOptions.map(loc => (
                <button
                  key={loc}
                  type="button"
                  disabled={saleLocked}
                  aria-pressed={salesLocation === loc}
                  onClick={() => selectSalesLocation(loc)}
                  className={`min-h-11 rounded-lg border px-3 py-1.5 text-sm font-semibold transition disabled:opacity-50 ${
                    salesLocation === loc
                      ? 'border-brand-500 bg-brand-50 text-brand-800'
                      : 'border-neutral-200 bg-neutral-50 text-neutral-700 hover:border-neutral-300'
                  }`}
                >
                  {loc}
                </button>
              ))}
            </div>
          ) : (
            <select
              aria-labelledby="box-office-location-label"
              disabled={saleLocked}
              value={salesLocation}
              onChange={e => selectSalesLocation(e.target.value)}
              className="input mt-1.5 min-h-11 text-sm"
            >
              {locationOptions.map(loc => <option key={loc} value={loc}>{loc}</option>)}
            </select>
          )}
        </div>
      </div>

      {offlinePanel}

      {countsStale && <div role="status" className="mb-4 flex flex-wrap items-center gap-x-3 gap-y-1 rounded-xl border border-amber-300 bg-amber-50 p-3 text-sm text-amber-950">
        <span>Ticket counts may be out of date.</span>
        <button type="button" onClick={fetchEvent} disabled={accessRefreshing} className="min-h-11 font-semibold underline disabled:opacity-50">Retry</button>
      </div>}

      {lastOrder && !pendingSale && <>
        {lastOrder.scanNow && <div className="mb-4 rounded-xl border-2 border-amber-400 bg-amber-50 p-4" role="alert">
          <p className="text-base font-bold text-amber-900">{lastOrder.scanNow.message}</p>
          {lastOrder.scanNow.restricted_types?.map(rt => (
            <p key={rt.ticket_type_id} className="mt-1 text-sm font-semibold text-amber-800">
              {rt.name} — CHECK ID · {rt.min_age}+
            </p>
          ))}
        </div>}
        <BoxOfficeReceipt key={lastOrder.id} eventId={id} order={lastOrder}
          requestApi={requestApi} current={current} onReceiptChange={updateReceipt} />
      </>}

      <div className="grid grid-cols-1 lg:grid-cols-3 gap-8">
        {/* Left: Ticket Selection */}
        <div className="lg:col-span-2 min-w-0 space-y-4">
          {!onlineOrderId && !recoveredOrderId && <OpenDoorCheckouts path={cardSalePath}
            requestApi={requestApi} onOpen={setRecoveredOrderId} />}
          {recoveredOrderId ? <BoxOfficeCardSale key={recoveredOrderId} path={`${cardSalePath}/${recoveredOrderId}`}
            requestApi={requestApi} current={current} onPaid={() => { fetchSummary(); setSalesRefreshToken(v => v + 1) }} onNext={() => setRecoveredOrderId(null)}
            recovery /> : onlineOrderId ? <BoxOfficeCardSale key={onlineOrderId} path={`${cardSalePath}/${onlineOrderId}`}
            initial={onlineSaleInitial} requestApi={requestApi} current={current} retrySetup={restoreOnlineSetup}
            onPaid={() => { fetchSummary(); setSalesRefreshToken(v => v + 1) }} onNext={finishOnlineSale} /> : <>
          <p role="status" className={retryingBusy ? 'text-sm text-neutral-700' : 'sr-only'}>
            {retryingBusy ? t('boxOfficeCard.busyRetrying') : ''}
          </p>
          {pendingSale?.recoveryRequired && <div role="alert" className="rounded-xl border border-amber-300 bg-amber-50 p-4 text-sm text-amber-950"><p>A saved sale recovery record could not be safely read. Money actions are paused. Contact support to verify the original outcome before starting or retrying a sale.</p><SupportLink subject="Recover an unreadable box office sale" className="mt-2 inline-flex min-h-11 items-center font-semibold underline">Contact support</SupportLink></div>}
          {pendingSale && !pendingSale.recoveryRequired && <div className="rounded-xl border border-amber-300 bg-amber-50 p-4 text-sm text-amber-950" role="status">
            <p className="font-semibold">A saved sale needs confirmation</p>
            <p className="mt-1">Retry checks the original saved sale. Don&apos;t collect another payment until its result is confirmed.</p>
            <p className="mt-2 break-all font-mono text-xs">Reference: {pendingSale.key}</p>
            <div className="mt-3 flex flex-wrap items-center gap-2">
              <button
                type="button"
                onClick={handleCheckPendingServerStatus}
                disabled={checkingPending || submitting}
                className="btn-secondary min-h-11 !px-3.5 text-xs"
              >
                {checkingPending ? t('boxOfficeCashTable.recoverChecking') : t('boxOfficeCashTable.checkServerStatus')}
              </button>
            </div>
            {pendingCheckNotice && <p className="mt-2 text-xs font-medium text-amber-950">{pendingCheckNotice}</p>}
          </div>}
          <h2 className="text-lg font-semibold text-neutral-900">Select tickets</h2>

          {event.assigned_seating ? (
            <div className="rounded-2xl border border-neutral-200 bg-white p-4 sm:p-5">
              {saleLocked ? <p className="text-sm text-neutral-600">Seat selection is locked while the saved sale is being confirmed.</p> : <SeatSelector
                key={seatSelectorKey}
                event={event}
                source="box_office"
                reserveLabel="Hold seats for this sale"
                onReserved={(reservation) => {
                  const next = {}
                  event.ticket_types?.forEach(ticketType => { next[ticketType.id] = 0 })
                  reservation.lineItems.forEach(item => { next[item.ticket_type_id] = item.quantity })
                  setQuantities(next)
                  setSeatReservation(reservation)
                }}
              />}
              {seatReservation && (
                <div className="mt-4 rounded-xl border border-emerald-200 bg-emerald-50 p-3 text-sm text-emerald-900" role="status">
                  <p className="font-semibold">Seats held for this sale</p>
                  <p className="mt-1">{seatReservation.seats.map(seat => seat.display_label).join(', ')}</p>
                </div>
              )}
            </div>
          ) : event.ticket_types?.map(tt => {
            const available = availableAtLocation(event, tt, salesLocation)
            const held = heldAtLocation(event, tt.id, salesLocation)
            const ageAlert = admissionContext?.find(row => row.ticket_type_id === tt.id && row.restricted)
            return (
              <div key={tt.id} className="flex items-center justify-between gap-3 p-4 sm:p-5 bg-white border border-neutral-200 rounded-xl">
                <div className="min-w-0 flex-1">
                  <p title={tt.name} className="font-medium text-neutral-900 line-clamp-2 break-words leading-snug">{tt.name}</p>
                  <p className="text-sm text-neutral-500">
                    ${((tt.current_price_cents ?? tt.price_cents) / 100).toFixed(2)} · {available === Number.MAX_SAFE_INTEGER ? 'Unlimited' : `${available} at door`}
                  </p>
                  {ageAlert && <p className="text-sm font-semibold text-amber-700">{ageAlert.door_alert_label}</p>}
                  {held !== null && <p className="text-sm font-medium text-neutral-700">{t('inventoryHolds.heldAtLocation', { count: held })}</p>}
                </div>
                <div className="flex items-center gap-2 sm:gap-3 shrink-0">
                  <button
                    onClick={() => updateQty(tt.id, -1)}
                    aria-label={`Remove ${tt.name}`}
                    disabled={saleLocked || !quantities[tt.id]}
                    className="w-11 h-11 sm:w-12 sm:h-12 flex items-center justify-center rounded-xl bg-neutral-100 hover:bg-neutral-200 disabled:opacity-30 transition"
                  >
                    <Minus className="w-5 h-5" />
                  </button>
                  <span className="w-10 text-center text-xl font-semibold tabular-nums">{quantities[tt.id] || 0}</span>
                  <button
                    onClick={() => updateQty(tt.id, 1)}
                    aria-label={`Add ${tt.name}`}
                    disabled={saleLocked || (quantities[tt.id] || 0) >= available}
                    className="w-11 h-11 sm:w-12 sm:h-12 flex items-center justify-center rounded-xl bg-brand-500 text-white hover:bg-brand-600 disabled:opacity-30 transition"
                  >
                    <Plus className="w-5 h-5" />
                  </button>
                </div>
              </div>
            )
          })}

          {cartExceedsStock && !saleError && <p role="status" className="text-sm font-medium text-amber-950">
            {t('boxOfficeCashTable.adjustCartToStock')}
          </p>}

          {/* Buyer Info (optional) */}
          <div className="mt-6">
            <button type="button" aria-expanded={buyerInfoOpen} aria-controls="box-office-buyer-info"
              onClick={() => setBuyerInfoOpen(open => !open)} className="inline-flex min-h-11 items-center gap-2 text-sm font-semibold text-brand-800">
              {buyerInfoOpen ? <Minus aria-hidden="true" className="h-4 w-4" /> : <Plus aria-hidden="true" className="h-4 w-4" />}
              {t(buyerInfoOpen ? 'boxOfficeCashTable.hideBuyerInfo' : 'boxOfficeCashTable.addBuyerInfo')}
            </button>
            <div id="box-office-buyer-info" hidden={!buyerInfoOpen}
              className={buyerInfoOpen ? 'mt-2 grid grid-cols-1 gap-3 sm:grid-cols-2' : undefined}>
              <input
                type="text"
                aria-label="Buyer name" disabled={saleLocked} placeholder="Name"
                value={buyerName}
                onChange={e => setBuyerName(e.target.value)}
                className="min-h-11 px-4 py-2.5 rounded-xl border border-neutral-300 text-base sm:text-sm focus:outline-none focus:ring-2 focus:ring-brand-500/20 focus:border-brand-500"
              />
              <input
                type="email"
                aria-label="Buyer email" disabled={saleLocked} placeholder="Email"
                value={buyerEmail}
                onChange={e => setBuyerEmail(e.target.value)}
                className="min-h-11 px-4 py-2.5 rounded-xl border border-neutral-300 text-base sm:text-sm focus:outline-none focus:ring-2 focus:ring-brand-500/20 focus:border-brand-500"
              />
            </div>
          </div>

          {/* Payment Method */}
          <div className="mt-6">
            <h2 className="text-lg font-semibold text-neutral-900 mb-3">Payment method</h2>
            <div className="grid grid-cols-2 gap-3">
              <button
                type="button" aria-pressed={paymentMethod === 'door_cash'}
                disabled={saleLocked} onClick={() => { setPaymentMethod('door_cash'); setBuyerInfoOpen(false) }}
                className={`flex-1 flex items-center justify-center gap-2 px-4 py-3 rounded-xl border-2 text-sm font-medium transition ${
                  paymentMethod === 'door_cash'
                    ? 'border-brand-500 bg-brand-50 text-brand-700'
                    : 'border-neutral-200 text-neutral-600 hover:border-neutral-300'
                }`}
              >
                <Banknote className="w-5 h-5" /> Cash
              </button>
              <button
                type="button" aria-pressed={paymentMethod === 'door_card'} onClick={() => setPaymentMethod('door_card')}
                disabled={saleLocked || !capabilities.door_card || !cardAccount?.payment_ready}
                className={`flex-1 flex items-center justify-center gap-2 px-4 py-3 rounded-xl border-2 text-sm font-medium transition ${
                  paymentMethod === 'door_card'
                    ? 'border-brand-500 bg-brand-50 text-brand-700'
                    : 'border-neutral-200 text-neutral-600 hover:border-neutral-300'
                } disabled:cursor-not-allowed disabled:opacity-40`}
              >
                <CreditCard className="w-5 h-5" /> Card at Door
              </button>
            </div>
            {event.online_door_card_enabled && <div className="mt-3 grid gap-2 sm:grid-cols-2">
              {onlineCardMethods.map(([method, label]) => (
                <button key={method} type="button" aria-pressed={paymentMethod === method}
                  disabled={saleLocked} onClick={() => { setPaymentMethod(method); setBuyerInfoOpen(true) }}
                  className={`flex min-h-12 items-center justify-center gap-2 rounded-xl border-2 px-3 py-2 text-sm font-semibold ${paymentMethod === method
                    ? 'border-brand-500 bg-brand-50 text-brand-700' : 'border-neutral-200 text-neutral-700'}`}>
                  <CreditCard aria-hidden="true" className="h-5 w-5 shrink-0" /> {t(label)}
                </button>
              ))}
            </div>}
            {onlinePayment && totalItems > 0 && <p className="mt-3 font-semibold text-neutral-900" aria-live="polite">
              {onlineQuote ? t('boxOfficeCard.feeQuote', {
                total: formatMoneyCents(onlineQuote.total), fee: formatMoneyCents(onlineQuote.fee),
              }) : t('boxOfficeCard.feeUnavailable')}
            </p>}
            {!capabilities.door_card && capabilityStatus === 'loading' && (
              <p role="status" className="mt-2 text-xs text-neutral-600">Checking whether the Clover reader is available…</p>
            )}
            {!capabilities.door_card && capabilityStatus === 'error' && (
              <p role="alert" className="mt-2 text-xs text-amber-800">We couldn&apos;t check whether the Clover reader is available.{pendingSale ? '' : ' Use cash, or'} <button type="button" onClick={retryCapabilities} className="font-semibold underline">try again</button>. Never record a card payment manually.</p>
            )}
            {(capabilities.door_card || capabilityStatus === 'ready') && (!capabilities.door_card || !cardAccount?.payment_ready) && (
              <p className="mt-2 text-xs text-amber-700">{!capabilities.door_card ? `Clover reader payments are unavailable.${pendingSale || event.online_door_card_enabled ? '' : ' Use cash.'} Never record a card payment manually.` : 'Card sales stay disabled until a Bank of Hawaii Clover merchant and terminal are verified by HåfaPass. Never record a card sale manually.'}</p>
            )}

            {/* Quick Tender for Cash */}
            {paymentMethod === 'door_cash' && !pendingSale && (
              <QuickTenderPanel
                totalCents={totalCents}
                tenderMode={tenderMode}
                tenderCents={tenderCents}
                customInput={customTenderInput}
                disabled={saleLocked}
                onSelectExact={() => {
                  setTenderMode('exact')
                  setTenderCents(totalCents)
                  setCustomTenderInput('')
                }}
                onSelectPreset={cents => {
                  setTenderMode('preset')
                  setTenderCents(cents)
                  setCustomTenderInput('')
                }}
                onCustomChange={value => {
                  setCustomTenderInput(value)
                  setTenderMode(value.trim() === '' ? 'none' : 'custom')
                  setTenderCents(null)
                }}
                onClear={resetTender}
              />
            )}

            {/* Sell and Admit Now Toggle */}
            {paymentMethod === 'door_cash' && (
              <div className="mt-4 rounded-xl border border-neutral-200 bg-white p-3.5">
                <label
                  htmlFor="box-office-admit-now"
                  className={`flex min-h-11 items-start gap-3 ${saleLocked || Boolean(admitNowBlockedReason) ? 'cursor-not-allowed opacity-70' : 'cursor-pointer'}`}
                >
                  <input
                    id="box-office-admit-now"
                    type="checkbox"
                    checked={effectiveAdmitNow}
                    disabled={saleLocked || Boolean(admitNowBlockedReason)}
                    onChange={e => setAdmitNowPref(e.target.checked)}
                    aria-describedby="box-office-admit-now-help"
                    className="mt-1 h-5 w-5 rounded border-neutral-300 text-brand-600 focus:ring-brand-500"
                  />
                  <div className="min-w-0">
                    <span className="flex items-center gap-1.5 text-sm font-semibold text-neutral-900">
                      <UserCheck aria-hidden="true" className="h-4 w-4 text-brand-600" />
                      {t('boxOfficeCashTable.admitNowLabel')}
                    </span>
                    <p id="box-office-admit-now-help" className="mt-0.5 text-xs text-neutral-600">
                      {admitNowBlockedReason === 'waiver'
                        ? t('boxOfficeCashTable.admitNowWaiverRequired')
                        : admitNowBlockedReason === 'pass'
                        ? t('boxOfficeCashTable.admitNowNoOpenPassNight')
                        : admitNowBlockedReason === 'verify'
                          ? t('boxOfficeCashTable.admitNowVerifyDisabled')
                          : admitNowBlockedReason === 'location'
                            ? t('boxOfficeCashTable.admitNowLocationDisabled', { location: salesLocation })
                            : admitNowBlockedReason === 'window'
                              ? (admitWindowOpensLabel
                                ? t('boxOfficeCashTable.admitNowWindowClosedWithTime', {
                                  time: admitWindowOpensLabel,
                                  timezone: event?.timezone || 'Pacific/Guam',
                                })
                                : t('boxOfficeCashTable.admitNowWindowClosed'))
                              : passNight ? t('boxOfficeCashTable.admitNowPassHelp', { night: passNight.title })
                                : t('boxOfficeCashTable.admitNowHelp')}
                    </p>
                  </div>
                </label>
              </div>
            )}

            {/* ID check confirmation for age-restricted types */}
            {paymentMethod === 'door_cash' && effectiveAdmitNow && hasAgeRestrictedInCart && restrictedAdmissionCount > 0 && (
              <div className="mt-3 rounded-xl border-2 border-amber-400 bg-amber-50 p-3.5">
                <label
                  htmlFor="box-office-id-check-confirm"
                  className={`flex min-h-11 items-start gap-3 ${saleLocked ? 'cursor-not-allowed opacity-70' : 'cursor-pointer'}`}
                >
                  <input
                    id="box-office-id-check-confirm"
                    type="checkbox"
                    checked={idCheckConfirmed}
                    disabled={saleLocked}
                    onChange={e => setIdCheckConfirmed(e.target.checked)}
                    className="mt-1 h-5 w-5 rounded border-amber-400 text-amber-600 focus:ring-amber-500"
                  />
                  <div className="min-w-0">
                    <span className="text-sm font-bold text-amber-900">
                      {`ID checked for all ${restrictedAdmissionCount}`}
                    </span>
                    {admissionContext?.filter(r => r.restricted && cartTypes.some(t => t.id === r.ticket_type_id) && r.admission_event_id === admissionNight).map(r => (
                      <p key={`${r.ticket_type_id}-${r.admission_event_id}`} className="mt-0.5 text-xs font-semibold text-amber-800">
                        {r.door_alert_label}
                      </p>
                    ))}
                  </div>
                </label>
              </div>
            )}
          </div>

          {saleError && (
            <div ref={saleErrorRef} tabIndex={-1} data-route-focus role="alert" className={`rounded-xl border p-4 text-sm ${saleError.reconciliationRequired ? 'border-amber-300 bg-amber-50 text-amber-900' : 'border-red-200 bg-red-50 text-red-800'}`}>
              <p className="font-semibold">{saleError.reconciliationRequired ? paymentMethod !== 'door_cash' ? 'Do not charge the card again' : 'Do not record another cash sale' : 'Sale not completed'}</p>
              <p className="mt-1">{saleError.message}</p>
              {saleError.orderId && <p className="mt-1 font-mono text-xs">Order #{saleError.orderId}</p>}
              {saleError.reconciliationRequired && <p className="mt-2">Use Retry saved sale to check the original sale, or ask a manager to compare {onlinePayment ? t('boxOfficeCard.stripeRecords') : paymentMethod === 'door_card' ? 'the terminal receipt' : 'the cash sale records'}. The saved reference survives a reload in this tab.</p>}
            </div>
          )}

          <div className="fixed inset-x-0 bottom-0 z-20 flex items-center gap-3 border-t border-neutral-200 bg-white px-4 pt-3 pb-[calc(0.75rem+env(safe-area-inset-bottom))] sm:static sm:mt-6 sm:block sm:border-0 sm:bg-transparent sm:p-0">
            {saleBarTotal != null && <span className="shrink-0 font-bold tabular-nums sm:hidden">{formatMoneyCents(saleBarTotal)}</span>}
            <button
              onClick={handleSale}
              disabled={submitting || checkingPending || accessRefreshing || pendingSale?.recoveryRequired || (!pendingSale && (totalItems === 0 || cartExceedsStock || (onlinePayment && !onlineQuote) || (event.assigned_seating && !seatReservation) || (effectiveAdmitNow && hasAgeRestrictedInCart && restrictedAdmissionCount > 0 && !idCheckConfirmed)))}
              className="min-h-11 w-full rounded-xl bg-brand-600 px-3 py-2 text-white font-semibold sm:py-4 sm:text-lg hover:bg-brand-700 disabled:opacity-40 disabled:cursor-not-allowed transition flex items-center justify-center gap-2"
            >
              {submitting ? (
                <><Loader2 className="w-5 h-5 animate-spin" /> {paymentMethod === 'door_card' ? 'Waiting for terminal…' : 'Processing…'}</>
              ) : onlinePayment ? (
                <>{pendingSale ? 'Retry saved sale' : t('boxOfficeCard.prepare')}</>
              ) : (
                <>{pendingSale ? 'Retry saved sale' : t('boxOfficeCashTable.processSale')}<span className="hidden sm:inline">· ${((pendingSale?.total_cents ?? totalCents) / 100).toFixed(2)} ({totalItems} ticket{totalItems !== 1 ? 's' : ''})</span></>
              )}
            </button>
          </div>
          </>}
          {onlineOrderId && saleError && <p role="alert" className="text-sm text-red-800">{saleError.message}</p>}
        </div>

        {/* Right: Summary, Recent Sales & Recovery */}
        <div className="space-y-6">
          {/* Session Summary */}
          {summary && (
            <div className="p-5 bg-white border border-neutral-200 rounded-xl">
              <h3 className="text-sm font-semibold text-neutral-500 uppercase tracking-wider mb-3">Door sales summary</h3>
              <div className="space-y-2">
                <div className="flex justify-between">
                  <span className="text-sm text-neutral-600">Total orders</span>
                  <span className="font-semibold">{summary.total_orders}</span>
                </div>
                <div className="flex justify-between">
                  <span className="text-sm text-neutral-600">Total tickets</span>
                  <span className="font-semibold">{summary.total_tickets}</span>
                </div>
                <div className="flex justify-between">
                  <span className="text-sm text-neutral-600">Cash</span>
                  <span className="font-semibold">${((summary.by_payment_method?.door_cash || 0) / 100).toFixed(2)}</span>
                </div>
                <div className="flex justify-between">
                  <span className="text-sm text-neutral-600">Card</span>
                  <span className="font-semibold">${((summary.by_payment_method?.door_card || 0) / 100).toFixed(2)}</span>
                </div>
                {onlineCardMethods.map(([method]) => {
                  const cents = summary.by_payment_method?.[method] || 0
                  return (event.online_door_card_enabled || cents !== 0) && <div key={method} className="flex justify-between gap-2">
                    <span className="text-sm text-neutral-600">{t(`boxOfficeCard.channel.${method}`)}</span>
                    <span className="font-semibold">${(cents / 100).toFixed(2)}</span>
                  </div>
                })}
                <div className="flex justify-between pt-2 border-t border-neutral-100">
                  <span className="text-sm font-medium text-neutral-900">Total revenue</span>
                  <span className="font-bold text-brand-600">${((summary.total_revenue_cents || 0) / 100).toFixed(2)}</span>
                </div>
              </div>
            </div>
          )}

          <RecentBoxOfficeSales
            eventId={id}
            requestApi={requestApi}
            current={current}
            refreshToken={salesRefreshToken}
            onOpenReceipt={openReceiptOrder}
            onOpenCardSale={setRecoveredOrderId}
            onSaleUndone={handleSaleUndone}
          />
        </div>
      </div>

      {/* Drawer Report */}
      <div className="mt-8">
        <DrawerReportSection
          eventId={id}
          eventSlug={event.slug}
          eventTimezone={event.timezone}
          requestApi={requestApi}
          current={current}
          refreshToken={salesRefreshToken}
        />
      </div>
    </div></EventWorkspace>
  )
}
