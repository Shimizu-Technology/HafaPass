import LatestEventUpdate from '../components/LatestEventUpdate'
import { TicketTop, TicketStub } from '../components/Ticket'
import { approvedImageUrl, focalPosition } from '../utils/eventPageDesign'
import useTranslatedContent from '../hooks/useTranslatedContent'
import MachineTranslationNotice from '../components/MachineTranslationNotice'
import { useTranslation } from 'react-i18next'
import { useState, useEffect, useLayoutEffect, useRef, useSyncExternalStore } from 'react'
import { useAuth } from '@clerk/clerk-react'
import { useLocation, useParams, Link } from 'react-router-dom'
import { Calendar, MapPin, Clock, AlertTriangle, Loader2, Download, Share2, Smartphone, ChevronDown, ChevronUp, Sparkles, Sun } from 'lucide-react'
import api, { getApiAuthContext, subscribeApiAuthContext } from '../api/client'
import { apiErrorCodeMessage, buyerApiErrorMessage, isTimeoutError, slowConnectionMessage } from '../api/errors'
import QRCode from '../components/QRCode'
import PassTicketCard from '../components/PassTicketCard'
import TicketSwitcher from '../components/TicketSwitcher'
import useMotionOk from '../hooks/useMotionOk'
import usePrefersReducedMotion from '../hooks/usePrefersReducedMotion'
import useTilt from '../hooks/useTilt'
import SEO from '../components/SEO'
import { formatEventDate, formatEventTime, formatEventTimeRange } from '../utils/eventTime'
import { checkoutBuyerIdentity, getOrderAccess, orderAccessHeaders } from '../utils/orderAccess'
import { SellerLine } from '../components/PriceDisclosure'
import useScreenWakeLock from '../hooks/useScreenWakeLock'
import { visibleWallets } from '../utils/walletPlatform'
import { useSupportContact } from '../utils/supportContact'
import { revokeObjectUrlLater } from '../utils/download'
import { isClerkEnabled } from '../utils/demoMode'
import { TicketAgeNotice } from '../components/AgeDisclosureBadge'
import GetDirections from '../components/GetDirections'
import { hasDirections } from '../utils/directions'
import { clearAllVenueDirections, listCachedVenueDirections, saveVenueDirections } from '../utils/venueDirectionsCache'

// Mounted only with an authorized, scannable QR, so the lock follows the QR.
function ScreenWakeLock() {
  useScreenWakeLock(true)
  return null
}

function AddToHomeScreenInstructions() {
  const { t } = useTranslation()
  const [expanded, setExpanded] = useState(false)
  const reducedMotion = usePrefersReducedMotion()
  const isIOS = /iPad|iPhone|iPod/.test(navigator.userAgent)
  const isAndroid = /Android/.test(navigator.userAgent)

  if (!isIOS && !isAndroid) return null

  return (
    <div className="mt-4">
      <button
        onClick={() => setExpanded(!expanded)}
        aria-expanded={expanded}
        className="min-h-11 flex items-center gap-2 rounded text-sm text-content-inverse-muted hover:text-white transition-colors mx-auto focus-visible:outline focus-visible:outline-2 focus-visible:outline-offset-4 focus-visible:outline-white"
      >
        <Smartphone className="w-4 h-4" />
        <span>{t('buyerAccount.ticketPage.addToHomeScreen')}</span>
        {expanded ? <ChevronUp className="w-3.5 h-3.5" /> : <ChevronDown className="w-3.5 h-3.5" />}
      </button>
      {expanded && (
        <div className={reducedMotion ? 'overflow-hidden' : 'accordion-enter overflow-hidden'}>
          <div className="mt-3 p-3 bg-neutral-50 rounded-xl text-sm text-neutral-600 space-y-1.5">
            {isIOS ? (
              <>
                <p className="font-medium text-neutral-700">{t('buyerAccount.ticketPage.iOSInstructions')}</p>
                <p>{t('buyerAccount.ticketPage.1TapTheShareButtonInSafari')}</p>
                <p>{t('buyerAccount.ticketPage.2ScrollDownAndTapAddToHome')}</p>
                <p>{t('buyerAccount.ticketPage.3TapAddToConfirm')}</p>
              </>
            ) : (
              <>
                <p className="font-medium text-neutral-700">{t('buyerAccount.ticketPage.androidInstructions')}</p>
                <p>{t('buyerAccount.ticketPage.1TapTheMenuThreeDotsInChrome')}</p>
                <p>{t('buyerAccount.ticketPage.2TapAddToHomeScreen')}</p>
                <p>{t('buyerAccount.ticketPage.3TapAddToConfirm')}</p>
              </>
            )}
          </div>
        </div>
      )}
    </div>
  )
}

function WalletButton({ label, icon, onClick, disabled, loading }) {
  const { t } = useTranslation()
  return (
      <button onClick={onClick} disabled={disabled || loading}
        className="w-full min-h-12 flex items-center justify-center gap-2 px-4 py-3 rounded-xl bg-neutral-900 hover:bg-neutral-800 text-white text-base font-semibold disabled:cursor-not-allowed disabled:opacity-50">
        {icon}
        <span>{loading ? t('buyerAccount.ticketPage.opening') : label}</span>
      </button>
  )
}

// Apple Wallet icon (SVG)
function AppleWalletIcon() {
  return (
    <svg aria-hidden="true" className="w-5 h-5" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="2" strokeLinecap="round" strokeLinejoin="round">
      <rect x="3" y="5" width="18" height="14" rx="2" />
      <line x1="3" y1="10" x2="21" y2="10" />
    </svg>
  )
}

// Google Wallet icon (SVG)
function GoogleWalletIcon() {
  return (
    <svg aria-hidden="true" className="w-5 h-5" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="2" strokeLinecap="round" strokeLinejoin="round">
      <path d="M21 12V7a2 2 0 0 0-2-2H5a2 2 0 0 0-2 2v10a2 2 0 0 0 2 2h7" />
      <circle cx="18" cy="18" r="3" />
      <path d="M18 15v6" />
      <path d="M15 18h6" />
    </svg>
  )
}

export default function TicketPage() {
  const location = useLocation()
  const orderId = new URLSearchParams(location.search).get('order')
  // Keyed by order, not ticket: previous/next keeps the order's ticket list.
  return isClerkEnabled()
    ? <AuthenticatedTicket key={orderId || ''} orderId={orderId} />
    : <OrderTickets key={JSON.stringify([orderId, getOrderAccess(orderId)])} orderId={orderId} />
}

function AuthenticatedTicket({ orderId }) {
  const { t } = useTranslation()
  const { isLoaded, userId, sessionId } = useAuth()
  const context = useSyncExternalStore(subscribeApiAuthContext, getApiAuthContext)
  const accountReady = context?.ready && context.userId === userId && context.sessionId === sessionId
  if (!isLoaded || checkoutBuyerIdentity() !== (userId || null)
    || (userId ? !accountReady : context?.userId)) {
    return <div className="grid min-h-[60vh] place-items-center" role="status">{t('buyerAccount.ticketPage.preparingYourAccount')}</div>
  }
  // Guests keep their explicit order capability; signed-in requests bind to the
  // authoritative session. A changed session remounts private state immediately.
  return <OrderTickets key={JSON.stringify([userId, sessionId, context?.generation, orderId, getOrderAccess(orderId)])}
    orderId={orderId} authContext={userId ? context : undefined} />
}

// One order's tickets, scoped to the order, the account session and the guest
// token. Paging between them remounts only the ticket itself, which fetches
// its own QR; the list, a pending focus move and the entrance stay here.
function OrderTickets({ orderId, authContext }) {
  const { credential } = useParams()
  const [siblings, setSiblings] = useState(null)
  const alive = useRef(false)
  const loaded = useRef(false)
  const pending = useRef(false)
  const shown = useRef(false)
  useEffect(() => {
    alive.current = true
    return () => { alive.current = false }
  }, [])
  // Loaded once per scope. Paging never drops a request in flight; until the
  // list arrives, each newly opened ticket tries again.
  useEffect(() => {
    if (!orderId || loaded.current || pending.current) return
    pending.current = true
    const scope = { buyerId: checkoutBuyerIdentity(), auth: getApiAuthContext(), token: getOrderAccess(orderId) }
    const current = () => alive.current && checkoutBuyerIdentity() === scope.buyerId && getApiAuthContext() === scope.auth
      && getOrderAccess(orderId) === scope.token
    api.get(`/orders/${encodeURIComponent(orderId)}`, { headers: orderAccessHeaders(orderId, scope.token), authContext })
      .then(response => {
        if (!current()) return
        loaded.current = true
        setSiblings(switchableTickets(response.data))
      })
      .catch(() => {})
      .finally(() => { pending.current = false })
  }, [orderId, authContext, credential])
  const content = <TicketContent key={JSON.stringify([credential, orderId])} authContext={authContext}
    siblings={siblings || []} shown={shown} framed={Boolean(orderId)} />
  if (!orderId) return content
  // Inside an order the frame and the switcher stay mounted while each ticket
  // loads, fails or shows, so paging keeps focus on the switcher and the QR in
  // place. Links mark the move as a ticket switch so Layout keeps scroll and focus.
  const list = siblings || []
  const position = list.findIndex(item => item.display_credential === credential)
  const sibling = item => item && { to: `/tickets/${encodeURIComponent(item.display_credential)}?order=${encodeURIComponent(orderId)}`, state: { ticketSwitch: true } }
  return (
    <div className="min-h-dvh bg-brand-950 flex items-start justify-center px-3 sm:px-4 py-6 sm:py-8">
      <div className="flex w-full flex-col items-center">
        {position >= 0 && list.length > 1 && <div className="mb-4 w-full max-w-[380px] sm:max-w-sm">
          <TicketSwitcher tone="dark" position={position + 1} total={list.length} name={list[position].attendee_name}
            previous={sibling(list[position - 1])} next={sibling(list[position + 1])} />
        </div>}
        {content}
      </div>
    </div>
  )
}

// Follows connectivity changes so the offline explanation appears and clears
// as the buyer's phone drops and regains signal.
const subscribeConnectivity = callback => {
  window.addEventListener('online', callback)
  window.addEventListener('offline', callback)
  return () => {
    window.removeEventListener('online', callback)
    window.removeEventListener('offline', callback)
  }
}
const isOffline = () => typeof navigator !== 'undefined' && navigator.onLine === false

// The keepsake lean follows a mouse only: on a phone the QR must lie flat for the scanner.
const finePointer = () => typeof window !== 'undefined' && window.matchMedia?.('(hover: hover) and (pointer: fine)').matches === true

// The other single tickets in this order, in order, for the previous/next switcher.
const switchableTickets = order => (Array.isArray(order?.tickets) ? order.tickets : [])
  .filter(item => item.display_credential && !(item.pass_parent || item.is_pass))

// Loads support contact details only for the holders who need them.
function TransferredRefundSupport() {
  const { t } = useTranslation()
  const support = useSupportContact()
  return (
    <div className="mb-4 rounded-xl border border-amber-300 bg-amber-50 p-4 text-sm text-amber-900">
      {t('buyerAccount.ticketPage.transferredRefundContactSupport')}{' '}
      <a href={support.mailto(t('buyerAccount.ticketPage.transferredRefundSubject'))} className="font-semibold underline underline-offset-4">{t('footer.contactSupport')}</a>
    </div>
  )
}

// `framed`: OrderTickets draws the page frame (and any switcher) around this ticket.
function TicketContent({ authContext, siblings: orderTickets = [], shown, framed = false }) {
  const { t, i18n } = useTranslation()
  const language = i18n.resolvedLanguage || i18n.language
  const offline = useSyncExternalStore(subscribeConnectivity, isOffline, () => false)
  const reducedMotion = usePrefersReducedMotion()
  const { credential } = useParams()
  const location = useLocation()
  const orderId = new URLSearchParams(location.search).get('order')
  const [ticket, setTicket] = useState(null)
  const eventContent = useTranslatedContent(ticket?.event)
  const [loading, setLoading] = useState(true)
  const [error, setError] = useState(null)
  const [offlineDirections, setOfflineDirections] = useState([])
  const [loadAttempt, setLoadAttempt] = useState(0)
  const [downloading, setDownloading] = useState(false)
  const [downloadError, setDownloadError] = useState(null)
  const [walletLoading, setWalletLoading] = useState(null)
  const [walletError, setWalletError] = useState(null)
  // A ticket reached with previous/next appears in place, without the entrance.
  const [enter] = useState(() => !shown?.current)
  const motionOk = useMotionOk()
  const tilt = useTilt({ enabled: motionOk && finePointer(), max: 4 })
  const lifecycle = useRef({ active: false, generation: 0 })
  const access = useRef({ buyerId: checkoutBuyerIdentity(), auth: getApiAuthContext(), token: getOrderAccess(orderId) })
  useLayoutEffect(() => {
    const state = lifecycle.current
    state.active = true
    state.generation += 1
    return () => { state.active = false; state.generation += 1 }
  }, [])

  function currentOperation() {
    const generation = lifecycle.current.generation
    return () => lifecycle.current.active && lifecycle.current.generation === generation
      && checkoutBuyerIdentity() === access.current.buyerId && getApiAuthContext() === access.current.auth
      && getOrderAccess(orderId) === access.current.token
  }

  useEffect(() => {
    let active = true
    const generation = lifecycle.current.generation
    const current = () => active && lifecycle.current.active && lifecycle.current.generation === generation
      && checkoutBuyerIdentity() === access.current.buyerId && getApiAuthContext() === access.current.auth
      && getOrderAccess(orderId) === access.current.token
    async function fetchTicket() {
      try {
        setLoading(true)
        setError(null)
        const response = await api.get(`/tickets/${encodeURIComponent(credential)}`, {
          headers: orderAccessHeaders(orderId, access.current.token), authContext,
        })
        if (!current()) return
        setTicket(response.data)
        setOfflineDirections([])
        saveVenueDirections(response.data?.event)
        if (Array.isArray(response.data?.child_tickets)) {
          response.data.child_tickets.forEach(child => saveVenueDirections(child?.event))
        }
      } catch (err) {
        if (!current()) return
        if (err.response?.status === 404) {
          clearAllVenueDirections()
          setOfflineDirections([])
          setError(t('buyerAccount.ticketPage.ticketNotFound'))
        } else if (err.response?.status === 401 || err.response?.status === 403) {
          clearAllVenueDirections()
          setOfflineDirections([])
          setError(t('buyerAccount.ticketPage.failedToLoadTicketPleaseTryAgain'))
        } else {
          setOfflineDirections(!err.response ? listCachedVenueDirections() : [])
          // TicketPage renders dedicated localized offline guidance (`offlineTicket`)
          // beneath `error`, so keep the load summary on `failedToLoadTicketPleaseTryAgain`
          // rather than duplicating generic offline/network copy.
          setError(
            apiErrorCodeMessage(err, t)
            || (isTimeoutError(err) ? slowConnectionMessage(t) : t('buyerAccount.ticketPage.failedToLoadTicketPleaseTryAgain')),
          )
        }
      } finally {
        if (current()) setLoading(false)
      }
    }
    fetchTicket()
    return () => { active = false }
  }, [credential, orderId, authContext, t, loadAttempt])

  useEffect(() => { if (ticket && shown) shown.current = true }, [ticket, shown])

  async function handleDownload() {
    const current = currentOperation()
    if (!current()) return
    if (import.meta.env.VITE_HAFAPASS_DEMO_DATA === '1') {
      setDownloadError(t('buyerAccount.ticketPage.demoPdfUnavailable'))
      return
    }
    let downloadUrl
    let downloadLink
    try {
      setDownloading(true)
      setDownloadError(null)
      const response = await api.get(`/tickets/${encodeURIComponent(credential)}/download`, {
        headers: orderAccessHeaders(orderId, access.current.token), authContext,
        responseType: 'blob',
      })
      if (!current()) return
      downloadUrl = window.URL.createObjectURL(new Blob([response.data], { type: 'application/pdf' }))
      downloadLink = document.createElement('a')
      downloadLink.href = downloadUrl
      downloadLink.setAttribute('download', `hafapass-ticket-${ticket.id}.pdf`)
      document.body.appendChild(downloadLink)
      downloadLink.click()
    } catch (error) {
      if (!current()) return
      let failure = error.response?.data
      if (error.response?.status === 422 && typeof failure?.text === 'function') {
        try { failure = JSON.parse(await failure.text()) } catch { failure = null }
      }
      if (!current()) return
      const unsupportedText = error.response?.status === 422 && failure?.error_code === 'unsupported_pdf_text'
      setDownloadError(unsupportedText
        ? t('buyerAccount.ticketPage.thePDFCannotDisplaySomeTextOnThis')
        : buyerApiErrorMessage(error, t('buyerAccount.ticketPage.weCouldnTDownloadThePDFYourTicket'), t, { language }))
    } finally {
      downloadLink?.remove()
      if (downloadUrl) revokeObjectUrlLater(downloadUrl)
      if (current()) setDownloading(false)
    }
  }

  async function handleShare() {
    if (!currentOperation()()) return
    if (navigator.share) {
      try {
        await navigator.share({
          title: eventContent.title || t('buyerAccount.ticketPage.myTicket'),
          text: t('buyerAccount.ticketPage.checkOutMyTicketFor', { event: eventContent.title }),
          url: window.location.href,
        })
      } catch {
        // User cancelled
      }
    }
  }

  async function handleWallet(kind) {
    const current = currentOperation()
    if (!current()) return
    let walletUrl
    setWalletLoading(kind)
    setWalletError(null)
    try {
      if (kind === 'apple') {
        const response = await api.get(`/tickets/${encodeURIComponent(credential)}/wallet/apple`, {
          headers: orderAccessHeaders(orderId, access.current.token), authContext, responseType: 'blob',
        })
        if (!current()) return
        walletUrl = window.URL.createObjectURL(response.data)
        const link = document.createElement('a')
        link.href = walletUrl
        link.download = `hafapass-ticket-${ticket.id}.pkpass`
        document.body.appendChild(link)
        link.click()
        link.remove()
      } else {
        const response = await api.get(`/tickets/${encodeURIComponent(credential)}/wallet/google`, {
          params: { response: 'json' }, headers: orderAccessHeaders(orderId, access.current.token), authContext,
        })
        if (!current()) return
        window.location.assign(response.data.url)
      }
    } catch (err) {
      if (current()) setWalletError(buyerApiErrorMessage(err, t('buyerAccount.ticketPage.walletIsUnavailable', { wallet: kind === 'apple' ? 'Apple' : 'Google' }), t, { language }))
    } finally {
      if (walletUrl) revokeObjectUrlLater(walletUrl)
      if (current()) setWalletLoading(null)
    }
  }

  const page = (className, children) => framed ? children : <div className={className}>{children}</div>

  if (loading) {
    // Inside an order, a calm placeholder holds the card's place under the switcher.
    return framed
      ? <div role="status" className="flex min-h-[32rem] w-full max-w-[380px] items-center justify-center rounded-[1.25rem] bg-white/5 sm:max-w-sm">
        <Loader2 aria-hidden="true" className="w-10 h-10 text-brand-300 animate-spin" />
        <span className="sr-only">{t('buyerAccount.ticketPage.loadingTicket')}</span>
      </div>
      : <div className="flex justify-center items-center min-h-dvh bg-brand-950">
        <Loader2 className="w-10 h-10 text-brand-500 animate-spin" />
      </div>
  }

  if (error) {
    return page('min-h-dvh bg-brand-950 px-4 py-12 text-center', (
        <div className={`card p-8 max-w-md mx-auto ${framed ? 'w-full text-center' : ''}`}>
          <AlertTriangle className="w-12 h-12 text-red-400 mx-auto mb-3" />
          <h1 className="text-xl font-bold text-neutral-950 mb-3">{t('buyerAccount.ticketPage.ticketUnavailable')}</h1>
          <div role="alert" className="mb-4">
            <p className="text-red-700 font-medium">{error}</p>
            {offline && <p className="mt-2 text-sm text-neutral-700">{t('buyerAccount.ticketPage.offlineTicket')}</p>}
          </div>
          <div className="flex flex-wrap justify-center gap-3"><button type="button" className="btn-primary text-sm" onClick={() => setLoadAttempt(value => value + 1)}>{t('buyerAccount.ticketPage.tryAgain')}</button><Link to="/orders/recover" className="btn-secondary text-sm">{t('buyerAccount.ticketPage.findMyOrder')}</Link></div>
          {offlineDirections.length > 0 && (
            <section aria-label={t('directions.savedVenueDirections')} className="mt-6 border-t border-neutral-200 pt-5 text-left">
              <h2 className="text-sm font-semibold text-neutral-900">{t('directions.savedVenueDirections')}</h2>
              <p className="mt-1 text-xs text-neutral-600">{t('directions.savedDirectionsOfflineHint')}</p>
              <div className="mt-3 space-y-3">
                {offlineDirections.map(loc => (
                  <div key={loc.event_id} className="rounded-xl border border-neutral-200 bg-neutral-50 p-3">
                    {loc.venue_name && <p className="text-sm font-semibold text-neutral-900 [overflow-wrap:anywhere]">{loc.venue_name}</p>}
                    {loc.venue_address && <p className="text-xs text-neutral-600 [overflow-wrap:anywhere]">{loc.venue_address}</p>}
                    {loc.getting_there_notes && (
                      <p className="mt-1.5 text-xs text-neutral-700 whitespace-pre-line [overflow-wrap:anywhere]">
                        <span className="font-semibold text-neutral-900">{t('directions.gettingThereLabel')}</span>{' '}
                        {loc.getting_there_notes}
                      </p>
                    )}
                    <div className="mt-2 -ml-2">
                      <GetDirections location={loc} compact />
                    </div>
                  </div>
                ))}
              </div>
            </section>
          )}
        </div>
    ))
  }

  const { event, ticket_type } = ticket
  const isPassParent = Boolean(ticket.pass_parent || (ticket.is_pass && !ticket.pass_child))

  if (isPassParent) {
    return page('min-h-dvh bg-brand-950 flex items-start sm:items-center justify-center px-3 sm:px-4 py-6 sm:py-8', <>
        <SEO title={t('pageTitles.ticket')} noIndex />
        <div className="w-full max-w-md">
          <LatestEventUpdate update={ticket.latest_event_update} />
          <PassTicketCard ticket={ticket} event={event} orderId={orderId} showSummaryBanner />
          <AddToHomeScreenInstructions />
        </div>
    </>)
  }

  const formatDate = (dateStr) => formatEventDate(dateStr, event?.timezone, { weekday: 'long', month: 'long' })
  const formatTime = (dateStr) => formatEventTime(dateStr, event?.timezone)

  const statusConfig = {
    access_paused: { label: t('buyerAccount.ticketPage.accessPaused'), bg: 'bg-amber-50', text: 'text-amber-800', border: 'border-amber-200', dot: 'bg-amber-500' },
    issued: { label: t('buyerAccount.ticketPage.valid'), bg: 'bg-emerald-50', text: 'text-emerald-700', border: 'border-emerald-200', dot: 'bg-emerald-500' },
    checked_in: { label: t('buyerAccount.ticketPage.used'), bg: 'bg-neutral-100', text: 'text-neutral-600', border: 'border-neutral-200', dot: 'bg-neutral-400' },
    cancelled: { label: t('buyerAccount.ticketPage.cancelled'), bg: 'bg-red-50', text: 'text-red-700', border: 'border-red-200', dot: 'bg-red-500' },
    transferred: { label: t('buyerAccount.ticketPage.transferred'), bg: 'bg-amber-50', text: 'text-amber-700', border: 'border-amber-200', dot: 'bg-amber-500' },
  }

  const accessPaused = ticket.status === 'issued' && ticket.admission_allowed !== true
  const status = accessPaused ? statusConfig.access_paused : statusConfig[ticket.status] || statusConfig.access_paused
  const showCredential = ticket.admission_allowed && Boolean(ticket.scan_credential)
  const wallets = visibleWallets(ticket.wallet_availability)
  const position = orderTickets.findIndex(item => item.display_credential === credential)
  const attendeeName = ticket.attendee_name || (position >= 0 ? orderTickets[position].attendee_name : null)

  return page('min-h-dvh bg-brand-950 flex items-start sm:items-center justify-center px-3 sm:px-4 py-6 sm:py-8', <>
      <SEO title={t('pageTitles.ticket')} noIndex />
      <div className={`w-full max-w-[380px] sm:max-w-sm${enter && !reducedMotion ? ' ticket-card-enter' : ''}`}>
        <LatestEventUpdate update={ticket.latest_event_update} />
        {['postponed', 'cancelled'].includes(event.status) && (
          <div className="mb-4 rounded-xl border border-amber-300 bg-amber-50 p-4 text-sm text-amber-900">
            <strong className="capitalize">{t('buyerAccount.ticketPage.event', { status: t(`buyerAccount.ticketPage.eventStatus.${event.status}`, { defaultValue: event.status }) })}</strong>{t('buyerAccount.ticketPage.keepThisTicketAndWatchYourEmailFor')}</div>
        )}
        {ticket.event_change_refund_contact_support && <TransferredRefundSupport />}
        {!ticket.admission_allowed && !['postponed', 'cancelled'].includes(event.status) && (
          <div className="mb-4 rounded-xl border border-red-300 bg-red-50 p-4 text-sm text-red-900">
            <strong>{t('buyerAccount.ticketPage.ticketUnavailable2')}</strong> {ticket.admission_block_reason || t('buyerAccount.ticketPage.thisTicketIsNotCurrentlyValidForEntry')}
          </div>
        )}
        {/* Main Ticket Card */}
        <div className="wallet-tilt" {...tilt.handlers}>
        <div ref={tilt.ref} className="ticket wallet-ticket">
          <TicketTop className="overflow-hidden">
          {motionOk && finePointer() && <span aria-hidden="true" className="wallet-foil"><span ref={tilt.sheenRef} /></span>}
          {/* Cover image banner */}
          {approvedImageUrl(event.cover_image_url, event.image_asset_host) && (
            <div className="aspect-video overflow-hidden relative">
              <img
                src={event.cover_image_url}
                alt={eventContent.title}
                className="w-full h-full object-cover"
                style={{ objectPosition: focalPosition(event.page_customization) }}
              />
            </div>
          )}

          {/* Status Badge */}
          <div className={`px-4 py-2.5 ${status.bg} ${status.border} border-b text-center`}>
            <span className={`inline-flex items-center gap-2 text-sm font-semibold ${status.text}`}>
              <span className={`w-2 h-2 rounded-full ${status.dot}`} />
              {status.label}
            </span>
            {ticket.status === 'checked_in' && ticket.checked_in_at && (
              <span className={`block text-xs ${status.text} opacity-75 mt-0.5`}>{t('buyerAccount.ticketPage.checkedInAt', { time: formatTime(ticket.checked_in_at) })}</span>
            )}
          </div>

          {ticket.pass_child && ticket.parent_pass?.ticket_type_name && (
            <div className="px-4 pt-4 text-center">
              <span className="inline-flex items-center gap-1.5 rounded-full border border-brand-200 bg-brand-50 px-3 py-1 text-xs font-semibold text-brand-900">
                <Sparkles aria-hidden="true" className="h-3.5 w-3.5 shrink-0" />
                {t('buyerAccount.ticketPage.partOfPass', { name: ticket.parent_pass.ticket_type_name })}
              </span>
            </div>
          )}

          {/* QR Code Section */}
          {showCredential ? <div
            className="px-4 sm:px-6 pt-6 pb-4 flex flex-col items-center"
            style={{ opacity: 1 }}
          >
            <ScreenWakeLock />
            <div className="bg-white p-3 rounded-xl border border-neutral-100 shadow-sm">
              <QRCode value={ticket.scan_credential} size={280} className="block w-full max-w-[17.5rem] h-auto" />
            </div>
            <p className="mt-2 text-sm text-content-muted tabular-nums break-all text-center select-all">{t('buyerAccount.ticketPage.ticketHPT', { id: ticket.id })}</p>
          </div> : (
            <div className="px-6 py-8 text-center">
              <AlertTriangle className="mx-auto mb-2 h-8 w-8 text-neutral-400" />
              <p className="text-sm font-medium text-neutral-700">{t('buyerAccount.ticketPage.entryCodeUnavailable')}</p>
              <p className="mt-1 text-sm text-neutral-500">{ticket.admission_allowed === true
                ? t('buyerAccount.ticketPage.openThisTicketFromYourSecureOrderConfirmation')
                : ticket.admission_block_reason || t(`buyerAccount.ticketPage.entryState.${ticket.status}`, { defaultValue: t('buyerAccount.ticketPage.thisTicketIsNotCurrentlyValidForEntry') })}</p>
            </div>
          )}

          {/* Who and what, readable at arm's length for door staff. */}
          <div className="px-4 pb-5 text-center sm:px-6">
            <p className="font-display text-2xl font-bold leading-tight text-neutral-950 [overflow-wrap:anywhere]">{ticket_type.name}</p>
            {attendeeName && <p className="mt-1 text-xl font-semibold text-neutral-800 [overflow-wrap:anywhere]">{attendeeName}</p>}
            {ticket.seat && <p className="mt-1 text-lg font-semibold text-brand-800">{ticket.seat.display_label}</p>}
            {ticket.age_disclosure && (
              <div className="mt-2.5 flex justify-center">
                <TicketAgeNotice disclosure={ticket.age_disclosure} align="center" />
              </div>
            )}
            {showCredential && <p className="mt-4 flex items-center justify-center gap-2 rounded-xl bg-amber-50 px-4 py-3 text-left text-base font-medium text-amber-950">
              <Sun aria-hidden="true" className="h-5 w-5 shrink-0" />{t('buyerAccount.ticketPage.brightnessTip')}
            </p>}
          </div>

          </TicketTop>
          <TicketStub>

          {/* Event Details */}
          <div className="px-4 sm:px-6 py-5 space-y-3">
            <div>
              <h1 className="font-display text-lg font-bold text-neutral-900">{eventContent.title}</h1>
              <MachineTranslationNotice {...eventContent.notice} />
              {ticket.seat?.obstructed_view && <p className="mt-1 text-sm text-amber-700">{t('buyerAccount.ticketPage.obstructedView')}{ticket.seat.view_note ? `: ${ticket.seat.view_note}` : ''}</p>}
            </div>

            <div className="space-y-2.5">
              <div className="flex items-start gap-2.5">
                <Calendar className="w-4 h-4 text-neutral-400 mt-0.5 flex-shrink-0" />
                <div>
                  <p className="text-sm text-neutral-700 font-sans">{formatDate(event.starts_at)}</p>
                  <p className="text-sm text-neutral-500 font-sans">
                    {formatEventTimeRange(event.starts_at, event.ends_at, event.timezone)}
                  </p>
                </div>
              </div>

              {(event.venue_name || event.venue_address) && (
                <div className="flex items-start gap-2.5">
                  <MapPin className="w-4 h-4 text-neutral-400 mt-0.5 flex-shrink-0" />
                  <div className="min-w-0 flex-1">
                    {event.venue_name && <p className="text-sm text-neutral-700 font-sans [overflow-wrap:anywhere]">{event.venue_name}</p>}
                    {event.venue_address && (
                      <p className="text-sm text-neutral-500 font-sans [overflow-wrap:anywhere]">{event.venue_address}</p>
                    )}
                    {hasDirections(event) && event.getting_there_notes && (
                      <p className="mt-1.5 rounded-lg bg-neutral-50 px-2.5 py-1.5 text-xs text-neutral-700 font-sans whitespace-pre-line [overflow-wrap:anywhere]">
                        <span className="font-semibold text-neutral-900">{t('directions.gettingThereLabel')}</span>{' '}
                        {event.getting_there_notes}
                      </p>
                    )}
                    {hasDirections(event) && (
                      <div className="mt-1.5 -ml-2">
                        <GetDirections event={event} compact />
                      </div>
                    )}
                  </div>
                </div>
              )}

              {event.doors_open_at && (
                <div className="flex items-center gap-2.5">
                  <Clock className="w-4 h-4 text-neutral-400 flex-shrink-0" />
                  <p className="text-sm text-neutral-500 font-sans">{t('buyerAccount.ticketPage.doorsOpenAt', { time: formatTime(event.doors_open_at) })}</p>
                </div>
              )}
            </div>
            <SellerLine seller={ticket.seller} className="mt-3 font-sans" />

          </div>

          {/* Action Buttons: one tap to a wallet, or a printable PDF. */}
          <div className="px-4 sm:px-6 pb-5 space-y-2.5">
            {walletError && <p role="alert" className="text-center text-sm text-red-700">{walletError}</p>}
            {(wallets.apple || wallets.google) && (
              <div className={`grid grid-cols-1 gap-2 ${wallets.apple && wallets.google ? 'sm:grid-cols-2' : ''}`}>
                {wallets.apple && (
                  <WalletButton label={t('buyerAccount.ticketPage.appleWallet')} icon={<AppleWalletIcon />} disabled={!showCredential}
                    loading={walletLoading === 'apple'} onClick={() => handleWallet('apple')} />
                )}
                {wallets.google && (
                  <WalletButton label={t('buyerAccount.ticketPage.googleWallet')} icon={<GoogleWalletIcon />} disabled={!showCredential}
                    loading={walletLoading === 'google'} onClick={() => handleWallet('google')} />
                )}
              </div>
            )}
            {/* Download PDF */}
            <button
              onClick={handleDownload}
              disabled={downloading || !showCredential}
              className="w-full flex items-center justify-center gap-2 px-4 py-3 rounded-xl min-h-12 bg-action-teal hover:bg-action-teal-hover text-content-inverse text-base font-semibold transition-colors disabled:opacity-60 disabled:cursor-not-allowed focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-focus focus-visible:ring-offset-2"
            >
              {downloading ? (
                <Loader2 aria-hidden="true" className="w-5 h-5 animate-spin" />
              ) : (
                <Download aria-hidden="true" className="w-5 h-5" />
              )}
              <span>{downloading ? t('buyerAccount.ticketPage.generating') : t('buyerAccount.ticketPage.downloadPDF')}</span>
            </button>
            {downloadError && <p role="alert" className="rounded-xl bg-amber-50 p-3 text-sm text-amber-950">{downloadError}</p>}
            {showCredential && !downloadError && <p className="text-center text-sm text-neutral-600">{t('buyerAccount.ticketPage.saveForWeakSignal')}</p>}

            {/* Share */}
            {typeof navigator !== 'undefined' && navigator.share && (
              <button
                onClick={handleShare}
                className="w-full min-h-11 flex items-center justify-center gap-2 px-4 py-2.5 rounded-xl bg-neutral-100 hover:bg-neutral-200 text-neutral-700 text-sm font-medium transition-colors"
              >
                <Share2 className="w-4 h-4" />
                <span>{t('buyerAccount.ticketPage.shareTicket')}</span>
              </button>
            )}
            {typeof navigator !== 'undefined' && navigator.share && (
              <p className="text-center text-sm text-neutral-500">{t('buyerAccount.ticketPage.sharingDoesNotTransfer')}</p>
            )}

          </div>

          {/* Footer */}
          <div className="px-4 sm:px-6 py-3 bg-neutral-50 text-center border-t border-neutral-100">
            <p className="text-sm text-content-muted font-sans">
              {showCredential ? t('buyerAccount.ticketPage.presentThisQRCodeAtTheDoor') : t('buyerAccount.ticketPage.thisTicketHasNoActiveEntryCode')}
            </p>
          </div>
          </TicketStub>
        </div>
        </div>

        {/* Add to Home Screen */}
        <AddToHomeScreenInstructions />
      </div>
  </>)
}
