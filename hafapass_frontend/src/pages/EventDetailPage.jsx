import { carryWaitingRoomAdmission, clearWaitingRoomAdmission, getWaitingRoomAdmission, waitingRoomPath } from '../utils/checkoutWaitingRoom'
import { clearPicks, pickedForAnotherDate, savePicks } from '../utils/ticketPicks'
import OrganizerEmailOptIn from '../components/OrganizerEmailOptIn'
import { allInPriceNoteKey } from '../utils/priceDisclosure'
import { useTranslation } from 'react-i18next'
import { useCallback, useState, useEffect, useLayoutEffect, useRef } from 'react'
import { useParams, useNavigate, useSearchParams, useLocation, Link } from 'react-router-dom'
import { Users, ArrowLeft, Share2, CalendarPlus, Check, Heart, Bell, UserPlus, ChevronRight, AlertTriangle, BadgeCheck } from 'lucide-react'
import GetDirections from '../components/GetDirections'
import VenueMapPreview from '../components/VenueMapPreview'
import { hasDirections } from '../utils/directions'
import apiClient from '../api/client'
import usePricingScheduleRefresh from '../hooks/usePricingScheduleRefresh'
import useEndedRefresh from '../hooks/useEndedRefresh'
import useWhenPassed from '../hooks/useWhenPassed'
import usePaidCheckoutAdminOnly, { publishPaidCheckoutAdminOnly } from '../hooks/usePaidCheckoutAdminOnly'
import useCodeDiscount, { knownFree, leftToPay } from '../hooks/useCodeDiscount'
import { discountOf, discountRequest, mayCoverAll, startCheck } from '../utils/checkoutCheck'
import { NO_CHANGES, anyChange, changeText, extrasOnSale, orderChanges, seatChanges, typeOf, typeOnSale } from '../utils/orderChanges'
import { currentAccountRole } from '../utils/workspace'
import PaidCheckoutGate from '../components/PaidCheckoutGate'
import { isTimeoutError, slowConnectionMessage } from '../api/errors'
import WhosGoing from '../components/WhosGoing'
import TicketTypesSection from '../components/TicketTypesSection'
import EventCatalogSection from '../components/EventCatalogSection'
import SeatSelector from '../components/SeatSelector'
import HeldSeats from '../components/HeldSeats'
import WaitlistForm from '../components/WaitlistForm'
import SEO from '../components/SEO'
import RouteLoading from '../components/RouteLoading'
import EventDescription from '../components/EventDescription'
import EventPageSections from '../components/EventPageSections'
import { normalizePageCustomization, approvedImageUrl } from '../utils/eventPageDesign'
import { accentStyle } from '../utils/eventPageDesign'
import MachineTranslationNotice from '../components/MachineTranslationNotice'
import useTranslatedContent from '../hooks/useTranslatedContent'
import useContentLanguage from '../hooks/useContentLanguage'
import NotFound from '../components/NotFound'
import EventTicket from '../components/EventTicket'
import PublicMessage from '../components/PublicMessage'
import ChipRow from '../components/ui/ChipRow'
import { formatEventDate, formatEventTime, formatEventTimeRange } from '../utils/eventTime'
import { PUBLIC_WEB_URL } from '../utils/site'
import { eventBrowseReturn } from '../utils/browseReturn'
import { formatTicketPrice, isTicketSaleUnavailable, priceSummary, purchasableAllInPrices, ticketAllInCents, ticketPriceCents } from '../utils/ticketPricing'
import { AllInPriceNote, SellerLine } from '../components/PriceDisclosure'
import { getPrimaryAction, selectionAction } from '../utils/eventPrimaryAction'
import { getServerNow } from '../utils/serverClock'
import { eventEnd, hasEnded } from '../utils/eventEnd'
import {
  MAX_LOOKUP_CODE_LENGTH,
  captureQueryAttribution,
  checkoutCarrySearch,
  confirmApiEventIdentity,
  resolvePartnerNavigation,
  trackFunnel,
} from '../utils/marketplaceAttribution'
import usePartnerRefValidation from '../hooks/usePartnerRefValidation'
import EventCodeEntry from '../components/EventCodeEntry'

const publicEventUrl = (slug, code) => `/events/${slug}${code ? `?code=${encodeURIComponent(code)}` : ''}`

// The API repeats a public answer for up to 15 seconds. Only a donation or extra
// that was switched off can be wrong in it: anything else clears it at once. It
// keeps no copy for a series that can't exist, and answers the same.
const FRESH = { params: { series: '.' } }

const NOTHING_PICKED = { lineItems: [], count: 0, totalCents: 0, blocked: false }
const NO_EXTRAS = {}
const extrasCents = draft => Object.values(draft).reduce((sum, item) => sum + item.quantity * (item.amount_cents || 0), 0)
const occasionOf = event => (event ? `${event.id}:${Date.parse(event.starts_at)}` : null)
const actionKind = event => getPrimaryAction(event, priceSummary(event.ticket_types || []), getServerNow()).kind
// The form someone picks from, or null when there is nothing to pick from.
const formOf = (event, kind) => {
  if (['private', 'closed', 'past'].includes(kind)) return null
  if (event.assigned_seating) {
    return ['paid', 'free'].includes(kind) && event.checkout_waiting_room_enabled && !getWaitingRoomAdmission(event.slug) ? 'queue' : 'seats'
  }
  return event.ticket_types?.length > 0 ? 'tickets' : 'extras'
}

// When an old event link resolves, the event already loaded is handed to the
// page mounted at the current link so the swap needs no second request or
// spinner. Module scope (not history state) keeps a reload from reusing it.
let resolvedEventHandoff = null

const codeRateLimited = err => err?.response?.status === 429 && err.response.data?.code === 'code_rate_limited'

export default function EventDetailPage() {
  const { slug } = useParams()
  const [params] = useSearchParams()
  const location = useLocation()
  // Public pages can reuse their outlet when reduced motion is enabled.
  // Event inventory and offer selections belong to this specific route/context.
  return <EventDetailContent key={JSON.stringify([slug, location.pathname.endsWith('/preview'), location.hash,
    params.get('preview'), params.get('preview_token'), params.get('live_money_proof'), params.get('waitlist_offer')])} />
}

function EventDetailContent() {
  const { t } = useTranslation()
  const translation = useRef(t)
  translation.current = t
  const { slug } = useParams()
  const navigate = useNavigate()
  const location = useLocation()
  const browseFrom = eventBrowseReturn(location.state?.browseFrom)
  const liveRoute = useRef(null)
  const mounted = useRef(false)
  liveRoute.current = { slug }
  useLayoutEffect(() => {
    mounted.current = true
    return () => { mounted.current = false }
  }, [])
  const [searchParams] = useSearchParams()
  const isPreview = searchParams.get('preview') === 'true'
  const legacyPreviewToken = searchParams.get('preview_token')
  const tokenRoute = location.pathname.endsWith('/preview')
  const previewToken = tokenRoute ? new URLSearchParams(location.hash.slice(1)).get('t') : null
  const isLiveMoneyProof = searchParams.get('live_money_proof') === 'true'
  const handedOffEvent = useRef(resolvedEventHandoff?.slug === slug ? resolvedEventHandoff.event : null)
  // Set when a check found this event at a new link and on a new date.
  const cameFromDate = useRef(resolvedEventHandoff?.slug === slug ? resolvedEventHandoff.movedFrom : null)
  const liveLocation = useRef(location)
  liveLocation.current = location
  const viewTracked = useRef(false)
  const [event, setEvent] = useState(handedOffEvent.current)
  const [loading, setLoading] = useState(!handedOffEvent.current)
  const [error, setError] = useState(null)
  // Set when the server refused a code lookup as too many attempts (429).
  const [codeThrottled, setCodeThrottled] = useState(false)
  const [codeFailed, setCodeFailed] = useState(false)
  const [codeAttempt, setCodeAttempt] = useState(0)
  const [loadAttempt, setLoadAttempt] = useState(0)
  const [copied, setCopied] = useState(false)
  const [shareFallback, setShareFallback] = useState('')
  const [actionNotice, setActionNotice] = useState('')
  const summary = event ? priceSummary(event.ticket_types || []) : null
  const primaryAction = event ? getPrimaryAction(event, summary, getServerNow()) : null
  const occasion = occasionOf(event)
  const form = event ? formOf(event, primaryAction.kind) : null
  const canPick = form !== null && form !== 'queue'
  // Tickets and seats picked here belong to a round, donations and extras to
  // another. When the date moves, or something picked can't be bought any more,
  // a new round starts with only what is left (`kept`), and says what went.
  const [seen, setSeen] = useState({ event: null, form: null, round: 0, extrasRound: 0, offered: false, why: null, movedFrom: null })
  const { round, extrasRound } = seen
  const rounds = `${round}.${extrasRound}`
  const liveRounds = useRef(rounds)
  liveRounds.current = rounds
  const liveRound = useRef(round)
  liveRound.current = round
  // Held from the press until its check (and hold) is done, so what is sent is
  // exactly what was pressed. A new round is free of the one before it.
  const [lock, setLock] = useState(null)
  const lockRef = useRef(null)
  const checking = lock?.rounds === rounds ? lock.kind : null
  const [noAnswer, setNoAnswer] = useState(null)
  const [heldSelection, setHeldSelection] = useState(null)
  const [heldExtras, setHeldExtras] = useState(null)
  const selection = heldSelection?.round === round ? heldSelection : NOTHING_PICKED
  const catalogDraft = heldExtras?.round === extrasRound ? heldExtras.draft : NO_EXTRAS
  // Seats already held, until the event has been checked once more.
  const [heldSeats, setHeldSeats] = useState(null)
  const seatsWaiting = heldSeats?.round === round ? heldSeats : null
  // A count that a notice names is old once the buyer has changed it.
  const countsAre = useCallback((extra, countOf) => setSeen(now => {
    const short = now.changes?.short.filter(item => item.extra !== extra || countOf(item.id) === item.count)
    if (!short || short.length === now.changes.short.length) return now
    const changes = { ...now.changes, short }
    return { ...now, changes, why: now.why === 'picks' && !anyChange(changes) ? null : now.why }
  }), [])
  const setSelection = useCallback(next => {
    setHeldSelection({ ...next, round })
    setNoAnswer(null)
    countsAre(false, id => next.lineItems.find(item => item.ticket_type_id === id)?.quantity)
  }, [round, countsAre])
  const setCatalogDraft = useCallback(draft => {
    setHeldExtras({ draft, round: extrasRound })
    setNoAnswer(null)
    countsAre(true, id => draft[id]?.quantity)
  }, [extrasRound, countsAre])
  const liveChanges = useRef(null)
  liveChanges.current = seen.changes
  const seatsPicked = useRef(0)
  const setSeatsPicked = useCallback(count => { seatsPicked.current = count }, [])
  const before = seen.event
  if (event && occasionOf(before) !== occasion) {
    // The date this visitor saw (or picked for) before the event moved.
    const replaced = before !== null && before.id !== event.id
    const movedFrom = replaced ? null : before ? before.starts_at : cameFromDate.current || pickedForAnotherDate(event)
    setSeen({ event, form, round: round + 1, extrasRound: extrasRound + 1,
      offered: canPick, why: movedFrom ? 'moved' : replaced ? 'changed' : null, movedFrom })
  } else if (event && seen.form !== form && !(seen.form && form)) {
    setSeen({ ...seen, event, form, round: round + 1, extrasRound: extrasRound + 1, kept: null, keptExtras: null,
      offered: seen.offered || canPick, why: canPick && seen.offered ? 'reopened' : seen.why })
  } else if (event) {
    const changes = orderChanges(before, event, { lineItems: selection.lineItems, extras: catalogDraft })
    const reshaped = seen.form !== form
    if (anyChange(changes)) {
      const kept = selection.lineItems.filter(item => !reshaped && !changes.closedTickets.includes(item.ticket_type_id))
      const keptExtras = Object.entries(catalogDraft).filter(([id]) => !changes.closedExtras.includes(id))
      setSeen({ ...seen, event, form,
        ...(changes.closedTickets.length || reshaped ? { round: round + 1, kept: Object.fromEntries(kept.map(item => [item.ticket_type_id, item.quantity])) } : {}),
        ...(changes.closedExtras.length ? { extrasRound: extrasRound + 1, keptExtras: Object.fromEntries(keptExtras) } : {}),
        why: 'picks', changes, left: kept.length + keptExtras.length + (form === 'seats' ? seatsPicked.current : 0) > 0 })
    } else if (reshaped) {
      // Seats are kept by the map itself, so this page can't say which went.
      const seats = ['seats', 'queue'].some(kind => [seen.form, form].includes(kind))
      setSeen({ ...seen, event, form, round: round + 1, kept: null, offered: seen.offered || canPick, why: canPick && seen.offered && seats ? 'changed' : seen.why })
    } else if (before !== event) setSeen({ ...seen, event })
  }
  useEffect(() => { if (round > 1) clearPicks(slug) }, [round, slug])
  const [descriptionExpanded, setDescriptionExpanded] = useState(false)
  const [directionsOpen, setDirectionsOpen] = useState(false)
  const [directionsTrigger, setDirectionsTrigger] = useState(null)
  const directionsReturnFocusRef = useRef(null)
  const resumedAction = useRef(false)
  const [waitlistOfferResult, setWaitlistOfferResult] = useState(null)
  const [offerRefreshes, setOfferRefreshes] = useState(0)
  useEffect(() => {
    if (!legacyPreviewToken) return
    const remaining = new URLSearchParams(location.search)
    remaining.delete('preview_token')
    navigate(`/events/${encodeURIComponent(slug)}/preview${remaining.size ? `?${remaining}` : ''}#t=${encodeURIComponent(legacyPreviewToken)}`, { replace: true })
  }, [legacyPreviewToken, location.search, navigate, slug])
  const heroTicketsLink = useRef(null)
  const ticketPanel = useRef(null)
  const wasOpen = useRef(false)
  const toPanel = useRef(() => {})
  const waitlistOfferToken = searchParams.get('waitlist_offer')
  const waitlistOffer = waitlistOfferResult?.token === waitlistOfferToken ? waitlistOfferResult.offer : null
  const offerItems = waitlistOffer && !waitlistOffer.error ? [{ ticket_type_id: waitlistOffer.ticket_type_id, quantity: waitlistOffer.quantity }] : NOTHING_PICKED.lineItems
  // An offer that doesn't say its price counts as a paid one.
  const offerCents = offerItems.length === 0 ? 0 : Number.isSafeInteger(waitlistOffer.all_in_price_cents) ? waitlistOffer.all_in_price_cents * waitlistOffer.quantity : 1
  // The donation or extras picked on this page go to the same checkout.
  const offerExtras = offerItems.length ? extrasCents(catalogDraft) : 0
  const offerPaid = offerCents + offerExtras > 0
  const offerAdminOnly = usePaidCheckoutAdminOnly(offerPaid) && offerPaid
  const offerDiscount = useCodeDiscount(event, offerItems, { subtotalCents: offerCents, totalCents: offerCents }, offerAdminOnly)
  const [offerBlocked, setOfferBlocked] = useState(false)
  const offerSaleUnavailable = waitlistOfferToken && waitlistOffer?.event_slug === slug
    && (isTicketSaleUnavailable(waitlistOffer) || event?.ticket_types?.some(type => (
      type.id === waitlistOffer.ticket_type_id && !typeOnSale(type)
    )))
  // /events/:slug?code=X opens hidden ticket types an access code unlocks and
  // carries the code (and a promoter's ?ref=) on to checkout.
  const codeParam = (searchParams.get('code') || '').trim().toUpperCase().slice(0, MAX_LOOKUP_CODE_LENGTH)
  const codeRoute = !tokenRoute && !isPreview && !isLiveMoneyProof
  const currentCode = useRef(codeParam)
  currentCode.current = codeParam
  const loadedCode = useRef(codeParam)
  const loadedCodeAttempt = useRef(0)
  const content = useTranslatedContent(event)
  useLayoutEffect(() => {
    const panel = ticketPanel.current
    const inner = panel?.firstElementChild
    if (!inner) return undefined
    let frame = 0
    const measure = () => {
      frame = 0
      // Fit on first paint as well as after the panel sticks below the header.
      inner.style.setProperty('--ticket-panel-space', `${Math.max(112, panel.getBoundingClientRect().top + 16)}px`)
    }
    const schedule = () => { if (!frame) frame = requestAnimationFrame(measure) }
    measure()
    window.addEventListener('resize', schedule)
    window.addEventListener('scroll', schedule, { passive: true })
    return () => {
      cancelAnimationFrame(frame)
      window.removeEventListener('resize', schedule)
      window.removeEventListener('scroll', schedule)
    }
  }, [event, loading])

  const contentLanguage = useContentLanguage()
  const loadedLanguage = useRef(contentLanguage)

  // An old link: show the event at its current address.
  const followLink = useRef(null)
  followLink.current = (found, movedFrom = null) => {
    const { search, hash, state } = liveLocation.current
    if (!found.private_preview && !isPreview && !isLiveMoneyProof && !previewToken) confirmApiEventIdentity(found)
    resolvedEventHandoff = { slug: found.slug, event: found, movedFrom }
    navigate(`/events/${encodeURIComponent(found.slug)}${tokenRoute ? '/preview' : ''}${search}${hash}`, { replace: true, state })
  }
  // Pressed on the way to checkout, so what they see first is the new date.
  useEffect(() => {
    if (!cameFromDate.current) return undefined
    const timer = setTimeout(() => toPanel.current())
    return () => clearTimeout(timer)
  }, [])

  useEffect(() => {
    let active = true
    const current = () => active && liveRoute.current.slug === slug
    if (!current() || legacyPreviewToken) return undefined
    const initialEvent = handedOffEvent.current
    if (initialEvent && loadAttempt === 0) {
      resolvedEventHandoff = null
      if (!viewTracked.current) trackFunnel(apiClient, initialEvent.id, 'event_view')
      viewTracked.current = true
      return () => { active = false }
    }
    setLoading(true)
    setEvent(null)
    setError(null)
    const url = tokenRoute ? `/events/${slug}/private_preview` : isLiveMoneyProof ? `/events/${slug}?live_money_proof=true` :
      (isPreview ? `/events/${slug}?preview=true` : publicEventUrl(slug, currentCode.current))
    loadedCode.current = currentCode.current
    const codeUrl = !tokenRoute && !isLiveMoneyProof && !isPreview && currentCode.current
    setCodeThrottled(false)
    setCodeFailed(false)
    const request = tokenRoute ? apiClient.get(url, { headers: { 'X-Preview-Token': previewToken || '' } })
      // A throttled or failed code lookup still shows the public page, with
      // the code's message (and a retry when the lookup itself failed).
      : apiClient.get(url).catch(err => {
        if (!codeUrl || err?.response?.status === 404) throw err
        if (current()) {
          if (codeRateLimited(err)) setCodeThrottled(true)
          else setCodeFailed(true)
        }
        return apiClient.get(publicEventUrl(slug, null))
      })
    request
      .then(res => {
        if (!current()) return
        if (res.data.redirect_to) {
          navigate(`/events/${encodeURIComponent(res.data.redirect_to)}`, { replace: true })
          return
        }
        if (res.data.redirected_from === slug && res.data.slug && res.data.slug !== slug) {
          followLink.current(res.data)
          return
        }
        if (res.data.slug !== slug) throw new Error('Event response does not match its route')
        if (!res.data.private_preview && !isPreview && !isLiveMoneyProof && !previewToken) {
          confirmApiEventIdentity(res.data)
        }
        setEvent(res.data)
        if (!res.data.private_preview) trackFunnel(apiClient, res.data.id, 'event_view')
        setLoading(false)
      })
      .catch(error => { if (current()) {
        setError(error.response?.status === 404
          ? { message: translation.current('buyer.EventDetail.eventNotFound'), retryable: false }
          : { message: isTimeoutError(error) ? slowConnectionMessage() : translation.current('buyer.EventDetail.thisEventCouldntLoadPleaseTryAgain'), retryable: true })
        setLoading(false)
      } })
    return () => { active = false }
  }, [slug, isPreview, previewToken, tokenRoute, legacyPreviewToken, isLiveMoneyProof, loadAttempt, navigate])

  useEffect(() => {
    if (!previewToken) captureQueryAttribution(location.search)
  }, [previewToken, location.search])

  const publicEventId = !previewToken && !isPreview && !isLiveMoneyProof && !event?.private_preview ? event?.id : null
  const publicEventSlug = event?.slug || slug
  const publicEventPreviousSlugs = event?.previous_slugs
  const publicEventRedirectedFrom = event?.redirected_from
  if (publicEventId != null && event) {
    confirmApiEventIdentity(event)
  }
  const {
    getLatestValidation: getLatestRefValidation,
    getActiveHandoff: getActiveRefHandoff,
  } = usePartnerRefValidation({
    search: location.search,
    routeSlug: slug,
    eventSlug: publicEventSlug,
    eventId: publicEventId,
    previousSlugs: publicEventPreviousSlugs,
    redirectedFrom: publicEventRedirectedFrom,
    carried: location.state?.partnerRefCarry,
    handoff: location.state?.partnerRefHandoff,
    enabled: Boolean(publicEventId),
    apiClient,
  })

  usePricingScheduleRefresh(event, tokenRoute || isPreview ? null
    : isLiveMoneyProof ? `/events/${slug}?live_money_proof=true` : publicEventUrl(slug, codeParam), setEvent)

  // The page turns over by itself when the event ends, then asks the server in
  // case the end has moved.
  const [, renderAgain] = useState(0)
  useWhenPassed([event ? eventEnd(event) ?? NaN : NaN])
  const askAgain = (code = codeParam, options) => (
    tokenRoute ? apiClient.get(`/events/${slug}/private_preview`, { headers: { 'X-Preview-Token': previewToken || '' } })
      : apiClient.get(isLiveMoneyProof ? `/events/${slug}?live_money_proof=true` : isPreview ? `/events/${slug}?preview=true` : publicEventUrl(slug, code), options)
  )
  const refreshEvent = useEndedRefresh(event ? [event] : [], JSON.stringify([slug, codeParam, contentLanguage]), () => askAgain(), data => { if (liveRoute.current.slug === slug && data.slug === slug) setEvent(data) })

  // Applying or removing a code reloads the event quietly in place, keeping
  // the page and scroll position; the first load already used the URL's code.
  // It waits only for the event to exist, so replacing it (a favorite toggle)
  // never cancels a pending lookup; a lookup cut short by a real change
  // releases its markers so the next run asks again.
  const eventReady = Boolean(event)
  useEffect(() => {
    if (!codeRoute || (loadedCode.current === codeParam && loadedCodeAttempt.current === codeAttempt)) return undefined
    const previous = [loadedCode.current, loadedCodeAttempt.current]
    loadedCode.current = codeParam
    loadedCodeAttempt.current = codeAttempt
    if (!eventReady) return undefined
    let active = true
    let settled = false
    setCodeFailed(false)
    apiClient.get(publicEventUrl(slug, codeParam))
      .then(res => {
        settled = true
        if (active && liveRoute.current.slug === slug && res.data.slug === slug) {
          setCodeThrottled(false); setCodeFailed(false); setEvent(res.data)
        }
      })
      .catch(err => {
        settled = true
        // Keep the tickets already shown; the buyer can try the code again.
        if (!active) return
        if (codeRateLimited(err)) { setCodeThrottled(true); setCodeFailed(false) }
        else { setCodeThrottled(false); setCodeFailed(true) }
      })
    return () => {
      active = false
      if (!settled && loadedCode.current === codeParam && loadedCodeAttempt.current === codeAttempt) {
        [loadedCode.current, loadedCodeAttempt.current] = previous
      }
    }
  }, [codeParam, codeRoute, eventReady, slug, codeAttempt])

  // Switching language reloads the event text quietly, keeping the page (and any
  // ticket selection) in place; the first load already used the current language.
  useEffect(() => {
    if (loadedLanguage.current === contentLanguage) return undefined
    loadedLanguage.current = contentLanguage
    if (!event) return undefined
    let active = true
    const url = tokenRoute ? `/events/${slug}/private_preview` : isLiveMoneyProof ? `/events/${slug}?live_money_proof=true` :
      (isPreview ? `/events/${slug}?preview=true` : publicEventUrl(slug, currentCode.current))
    const request = tokenRoute ? apiClient.get(url, { headers: { 'X-Preview-Token': previewToken || '' } }) : apiClient.get(url)
    request
      .then(res => { if (active && liveRoute.current.slug === slug && res.data.slug === slug) setEvent(res.data) })
      .catch(() => { /* Keep the text already shown; the next navigation retries. */ })
    return () => { active = false }
  }, [contentLanguage, event, slug, isPreview, previewToken, tokenRoute, isLiveMoneyProof])

  useEffect(() => {
    if (!waitlistOfferToken) return undefined
    let active = true
    apiClient.get(`/waitlist_offers/${encodeURIComponent(waitlistOfferToken)}`)
      .then(res => {
        if (active && liveRoute.current.slug === slug) setWaitlistOfferResult({ token: waitlistOfferToken, offer: res.data })
      })
      .catch(error => {
        if (!active || liveRoute.current.slug !== slug) return
        const withdrawn = error.response?.status === 410 && error.response?.data?.code === 'offer_withdrawn' && error.response?.data?.event_slug === slug
        setWaitlistOfferResult({ token: waitlistOfferToken, offer: { error: withdrawn
          ? translation.current('buyer.EventDetail.offerWithdrawn')
          : translation.current('buyer.EventDetail.offerUnavailable') } })
      })
    return () => { active = false }
  }, [waitlistOfferToken, slug, offerRefreshes])

  // A paused offer stays paused in the offer response itself. When a pricing or
  // availability refresh shows its ticket type is no longer paused (a restricted
  // night republished), fetch the offer again so the claim button can return.
  const offeredType = event?.ticket_types?.find(type => type.id === waitlistOffer?.ticket_type_id)
  const offeredTypePaused = isTicketSaleUnavailable(offeredType)
  const offeredTypeWasPaused = useRef(false)
  useEffect(() => {
    if (offeredTypeWasPaused.current && !offeredTypePaused && waitlistOfferToken) setOfferRefreshes(count => count + 1)
    offeredTypeWasPaused.current = offeredTypePaused
  }, [offeredTypePaused, waitlistOfferToken])

  // `on`: the event as the check before checkout found it, perhaps at a new link.
  const partnerNavigationContext = (on = event) => {
    const target = {
      slug: on?.slug || slug,
      eventId: publicEventId,
      previousSlugs: on?.previous_slugs,
      redirectedFrom: on?.redirected_from,
    }
    const nav = resolvePartnerNavigation(
      location.search,
      target,
      getLatestRefValidation(),
      { eventId: publicEventId, carried: location.state?.partnerRefCarry, handoff: location.state?.partnerRefHandoff },
    )
    const handoff = !nav.carry && !nav.dropInvalidRef && nav.ref
      ? getActiveRefHandoff(target, nav.ref)
      : null
    return { ...nav, handoff }
  }

  // Only a code the server accepted travels on; a rejected one stays here with its message.
  const checkoutSearch = (partnerRef, on = event) => checkoutCarrySearch({
    code: on?.applied_code?.valid ? on.applied_code.code : null,
    ref: partnerRef,
  })
  const setCode = code => {
    // The same code again after a refused lookup: retry it.
    if (code && code === codeParam) { setCodeAttempt(attempt => attempt + 1); return }
    const params = new URLSearchParams(location.search)
    if (code) params.set('code', code)
    else params.delete('code')
    navigate(`${location.pathname}${params.size ? `?${params}` : ''}${location.hash}`, { replace: true, state: location.state })
  }

  // Asked at the moment of pressing: a page can sit open past the end of its
  // event, with its clock asleep. False puts "Event ended" where tickets were.
  const stillOn = () => {
    if (!event || !hasEnded(event)) return true
    renderAgain(count => count + 1)
    refreshEvent()
    ticketPanel.current?.focus({ preventScroll: true })
    return false
  }

  // Asked every time this page is about to move someone on: before a seat hold,
  // after it (`held`), and before checkout. What was picked is compared with the
  // event as it is now. Any difference stops here, shows the new state and names
  // what changed. Goes on ({ go: true }) only with all of it answered; no answer
  // keeps the picks and offers to try again.
  const checkOrder = async ({ lineItems = NOTHING_PICKED.lineItems, offer = null, extras = NO_EXTRAS, seats = null, readMap = null, held = false }) => {
    const no = { go: false }
    if (!stillOn()) return no
    const check = startCheck()
    const stale = () => !mounted.current || liveRoute.current.slug !== slug || liveRounds.current !== rounds || currentCode.current !== codeParam
    const cents = extrasCents(extras)
    let paidSales
    // True when paid sales are open to this visitor, null without an answer.
    const askPaidSales = () => (paidSales ??= check.ask(() => apiClient.get('/config')).then(config => {
      if (!config) return null
      const adminOnly = config.paid_checkout_admin_only === true
      publishPaidCheckoutAdminOnly(adminOnly)
      return !adminOnly || currentAccountRole() === 'admin'
    }))
    // Resolves to 'go', 'blocked' or 'unanswered' as soon as that is known. A
    // code can make the order free, and a free order never waits for the rule.
    const mayPay = (on, tickets) => {
      if (tickets.totalCents + cents <= 0) return 'go'
      const free = cents === 0 && lineItems.length > 0 && mayCoverAll(on.applied_code, lineItems, tickets.subtotalCents)
        ? check.ask(() => discountRequest(apiClient, on, lineItems, tickets)).then(answer => answer && knownFree(tickets.totalCents, discountOf(answer)))
        : Promise.resolve(false)
      const open = askPaidSales()
      return new Promise(resolve => {
        for (const reason of [free, open]) void reason.then(yes => { if (yes) resolve('go') })
        void Promise.all([free, open]).then(answers => resolve(answers.includes(null) ? 'unanswered' : 'blocked'))
      })
    }
    try {
      if (seats ? seats.some(seat => seat.price_cents > 0) || cents > 0 : offer ? offerPaid : selection.totalCents + cents > 0 && (lineItems.length || cents > 0)) void askPaidSales()
      const newMap = readMap ? check.ask(readMap) : null
      // With the code the page was loaded with, so it is compared like for like.
      const answer = await check.ask(() => askAgain(event.applied_code?.code || (codeThrottled || codeFailed ? null : codeParam), Object.keys(extras).length > 0 ? FRESH : undefined))
      if (stale()) return no
      if (answer?.redirect_to) {
        navigate(`/events/${encodeURIComponent(answer.redirect_to)}`, { replace: true })
        return no
      }
      if (answer?.id == null) return { go: false, unanswered: true }
      if (occasionOf(answer) !== occasion) {
        clearPicks(slug)
        if (answer.slug !== slug) followLink.current(answer, answer.id === event.id ? event.starts_at : null)
        else { setEvent(answer); toPanel.current() }
        return { go: false, moved: true }
      }
      // Same event, same date. A new link alone changes nothing for the buyer.
      const here = answer.slug === slug ? answer : { ...answer, slug, previous_slugs: event.previous_slugs, redirected_from: event.redirected_from }
      const newForm = formOf(here, actionKind(here))
      if (!newForm || (lineItems.length > 0 && !held && newForm !== form)) {
        setEvent(here)
        toPanel.current()
        return no
      }
      const changes = orderChanges(event, here, { lineItems: offer || seats ? [] : lineItems, extras, code: lineItems.length > 0 })
      const map = await newMap
      if (stale()) return no
      let seatsNow = null
      if (seats) {
        if (newMap && !map?.sections) return { go: false, unanswered: true }
        // The answer has every type this buyer can be sold, so one missing from it
        // is closed. Before a hold, the map itself says so for each seat.
        const typeClosed = id => { const type = typeOf(here, id); return type ? !typeOnSale(type) : held || Boolean(typeOf(event, id)) }
        seatsNow = seatChanges(seats, map, typeClosed)
      }
      const offerClosed = offer && typeOf(here, offer.ticket_type_id) && !typeOnSale(typeOf(here, offer.ticket_type_id))
      if (offerClosed || anyChange(changes) || (seatsNow && anyChange(seatsNow))) {
        if (seatsNow) seatsPicked.current = seats.length - seatsNow.closedIds.length
        setEvent(here)
        toPanel.current()
        return { go: false, map, seatsNow }
      }
      // Nothing differs, so these are the prices the buyer saw.
      let tickets
      if (offer) tickets = { subtotalCents: offerCents, totalCents: offerCents }
      else if (seats) {
        const sum = read => seats.reduce((total, seat) => total + read(seat), 0)
        tickets = { subtotalCents: sum(seat => seat.price_cents), totalCents: sum(seat => seat.all_in_price_cents ?? seat.price_cents) }
      } else {
        const sum = read => lineItems.reduce((total, item) => total + item.quantity * (read(typeOf(here, item.ticket_type_id)) ?? 0), 0)
        tickets = { subtotalCents: sum(ticketPriceCents), totalCents: sum(ticketAllInCents) }
      }
      const pay = await mayPay(here, tickets)
      // A refresh named a change to these picks after the answer above.
      if (stale() || liveChanges.current !== seen.changes) return no
      // The page has the paid sales rule now, and says why it stopped.
      if (pay === 'blocked') return { go: false, blocked: true }
      if (pay === 'unanswered') return { go: false, unanswered: true }
      if (answer.slug !== slug) carryWaitingRoomAdmission(slug, answer.slug)
      return { go: true, on: answer }
    } finally { check.end() }
  }

  const take = kind => {
    if (lockRef.current?.rounds === liveRounds.current) return null
    const mine = { kind, rounds }
    lockRef.current = mine
    setLock(mine)
    setNoAnswer(null)
    return () => {
      if (lockRef.current !== mine) return
      lockRef.current = null
      if (mounted.current) setLock(null)
    }
  }
  const afterCheck = async (kind, order, goOn, onStop) => {
    const release = take(kind)
    if (!release) return
    const pressed = document.activeElement
    const result = await checkOrder(order)
    release()
    if (result.unanswered && mounted.current) {
      setNoAnswer(kind)
      // A locked button lets go of the keyboard; "Try again" is that same button.
      setTimeout(() => { if (document.activeElement === document.body) pressed?.focus({ preventScroll: true }) })
    }
    if (result.go) goOn(result.on)
    else onStop?.(result)
  }
  // The seat map keeps the lock until its hold is made or refused.
  const seatRelease = useRef(null)
  const checkSeats = async order => {
    const release = take('seats')
    if (!release) return { go: false }
    seatRelease.current = { round, release }
    return checkOrder({ ...order, extras: catalogDraft })
  }
  const seatsSettled = settledRound => { if (seatRelease.current?.round === settledRound) seatRelease.current.release() }

  const joinCheckoutWaitingRoom = (state, on = event) => {
    if (!stillOn()) return
    const { ref, carry, handoff } = partnerNavigationContext(on)
    const nextState = { ...state }
    if (carry) {
      nextState.partnerRefCarry = carry
      delete nextState.partnerRefHandoff
    } else {
      delete nextState.partnerRefCarry
      if (handoff) nextState.partnerRefHandoff = handoff
      else delete nextState.partnerRefHandoff
    }
    navigate(`${waitingRoomPath(on.slug)}${checkoutSearch(ref, on)}`, { state: nextState })
  }

  const handleCheckout = (offer = null, elsewhere = false) => {
    if (event?.private_preview || event?.slug !== slug || !stillOn()) return
    // The picker says why paid sales are closed to this visitor.
    if (!offer && selection.blocked) return showPanel()
    if (!offer && !selection.count) return
    const lineItems = offer ? offerItems : selection.lineItems
    void afterCheck(offer ? 'offer' : 'tickets', { lineItems, offer, extras: catalogDraft }, on => sendTickets(on, lineItems, offer),
      // Pressed away from the picker, which now says why paid sales are closed.
      ({ blocked }) => { if (blocked && elsewhere) showPanel() })
  }

  const sendTickets = (on, lineItems, offer) => {
    // Every way into checkout comes through here, so Back always finds the picks.
    if (!offer) savePicks(on, lineItems)
    const hasCatalog = Object.keys(catalogDraft).length > 0
    const { ref, carry, handoff } = partnerNavigationContext(on)
    const state = {
      event: on,
      lineItems,
      ...(hasCatalog ? { catalogSelections: catalogDraft } : {}),
      waitlistOfferToken: offer ? waitlistOfferToken : null,
      waitlistOffer: offer,
      liveMoneyProof: isLiveMoneyProof,
      browseFrom,
      ...(carry ? { partnerRefCarry: carry } : handoff ? { partnerRefHandoff: handoff } : {}),
    }
    if (on.checkout_waiting_room_enabled && !getWaitingRoomAdmission(on.slug)) joinCheckoutWaitingRoom(state, on)
    else navigate(`/checkout/${on.slug}${checkoutSearch(ref, on)}`, { state })
  }

  const handleCatalogCheckout = () => {
    if (event?.private_preview || event?.slug !== slug || !stillOn()) return
    if (Object.keys(catalogDraft).length > 0) void afterCheck('extras', { extras: catalogDraft }, on => sendExtras(on, catalogDraft))
  }

  const sendExtras = (on, catalogSelections) => {
    const selectedEntries = Object.entries(catalogSelections).filter(([, value]) => value?.quantity > 0)
    if (selectedEntries.length === 0) return
    const isDonationOnly = selectedEntries.every(([id]) => {
      const item = on.catalog_items?.find(candidate => candidate.id === Number(id))
      return item?.kind === 'donation' && item.quantity_remaining == null
    })
    const { ref, carry, handoff } = partnerNavigationContext(on)
    const refSearch = checkoutCarrySearch({ ref })
    const state = {
      event: on,
      lineItems: [],
      catalogSelections,
      liveMoneyProof: isLiveMoneyProof,
      browseFrom,
      ...(carry ? { partnerRefCarry: carry } : handoff ? { partnerRefHandoff: handoff } : {}),
    }
    if (on.checkout_waiting_room_enabled && !isDonationOnly && !getWaitingRoomAdmission(on.slug)) {
      navigate(`${waitingRoomPath(on.slug)}${refSearch}`, { state })
    } else {
      navigate(`/checkout/${on.slug}${refSearch}`, { state })
    }
  }

  // Lets go of seats that won't be bought, so they can be picked again at once.
  const givenBack = useRef(null)
  const giveBack = ({ seatHoldToken }) => {
    if (givenBack.current === seatHoldToken) return
    givenBack.current = seatHoldToken
    apiClient.delete(`/events/${slug}/seat_holds`, { data: { token: seatHoldToken } }).catch(() => { /* The hold runs out by itself. */ })
  }

  const handleSeatCheckout = (held, pickedIn) => {
    if (!mounted.current || liveRoute.current.slug !== slug) return
    // The seats were cleared while the hold was out.
    if (pickedIn !== liveRound.current) return giveBack(held)
    seatRelease.current?.release()
    const mine = { held, round: pickedIn, changes: NO_CHANGES }
    setHeldSeats(mine)
    // Something changed and was named while the hold was out: that is read first.
    if (seen.changes !== liveChanges.current) toPanel.current()
    else goWithSeats.current(mine)
  }

  // The seats on show were cleared, by a new date for example: let them go too.
  const letGo = useRef(giveBack)
  letGo.current = giveBack
  useEffect(() => {
    if (!heldSeats || heldSeats.round === round) return
    letGo.current(heldSeats.held)
    setHeldSeats(null)
  }, [heldSeats, round])

  // Called as the page is when the hold is back, not as it was at the press.
  const goWithSeats = useRef(null)
  goWithSeats.current = mine => {
    const { held } = mine
    void afterCheck('held', { lineItems: held.lineItems, seats: held.seats, held: true, extras: catalogDraft }, on => sendSeats(held, on, catalogDraft), ({ moved, seatsNow }) => {
      if (seatsNow) setHeldSeats({ ...mine, changes: seatsNow })
      // Some of them can't be sold now, and a hold goes to checkout whole.
      if (moved || seatsNow?.gone.length) giveBack(held)
      setTimeout(() => { if (document.activeElement === document.body) toPanel.current() })
    })
  }

  const sendSeats = ({ lineItems, seatHoldToken, seatHoldExpiresAt, seats }, on, extras) => {
    if (event?.private_preview) return
    if (!mounted.current || liveRoute.current.slug !== slug || event?.slug !== slug) return
    if (!stillOn()) return
    // It ran out while the event was checked. The page says so now.
    if (Date.parse(seatHoldExpiresAt) <= getServerNow()) return toPanel.current()
    const { ref, carry, handoff } = partnerNavigationContext(on)
    const state = {
      event: on,
      lineItems,
      seatHoldToken,
      seatHoldExpiresAt,
      selectedSeats: seats,
      // Typed beside the map, so it goes with the seats.
      ...(Object.keys(extras).length > 0 ? { catalogSelections: extras } : {}),
      browseFrom,
      ...(carry ? { partnerRefCarry: carry } : handoff ? { partnerRefHandoff: handoff } : {}),
    }
    navigate(`/checkout/${on.slug}${checkoutSearch(ref, on)}`, { state })
  }

  const marketplaceAction = async (kind, ensureOn = false) => {
    if (!event || event.private_preview) return
    const enabled = kind === 'favorite' ? event.favorited : kind === 'follow' ? event.organizer?.followed : event.reminder
    if (ensureOn && enabled) return
    const update = () => setEvent(current => kind === 'follow'
      ? { ...current, organizer: { ...current.organizer, followed: !enabled } }
      : { ...current, [kind === 'favorite' ? 'favorited' : 'reminder']: !enabled })
    if (import.meta.env.VITE_HAFAPASS_DEMO_DATA === '1' && kind !== 'follow') {
      update()
      setActionNotice(t('buyer.EventDetail.demoSavedNotice'))
      return
    }
    try {
      const collection = kind === 'favorite' ? 'event_favorites' : kind === 'follow' ? 'organizer_follows' : 'event_reminders'
      const id = kind === 'follow' ? event.organizer.id : event.id
      if (enabled) await apiClient.delete(`/me/${collection}/${id}`)
      else await apiClient.post(`/me/${collection}`, kind === 'follow' ? { organization_id: id } : { event_id: id })
      if (mounted.current) update()
      setActionNotice(t('eventActions.actionSaved'))
    } catch (error) {
      if (error.response?.status === 401) {
        const params = new URLSearchParams(location.search)
        params.set('marketplace_action', kind)
        const returnTo = `${location.pathname}?${params}${location.hash}`
        navigate(`/sign-in?returnTo=${encodeURIComponent(returnTo)}`)
      } else setActionNotice(t('eventActions.actionFailed'))
    }
  }

  const marketplaceActionRef = useRef(marketplaceAction)
  marketplaceActionRef.current = marketplaceAction

  // The return URL carries an idempotent intent, consumed once after the event
  // loads. Only this event's action is resumed; ordinary visits never mutate it.
  useEffect(() => {
    const kind = searchParams.get('marketplace_action')
    if (!event || loading || resumedAction.current || !['favorite', 'follow', 'reminder'].includes(kind)) return
    resumedAction.current = true
    const params = new URLSearchParams(location.search)
    params.delete('marketplace_action')
    navigate(`${location.pathname}${params.size ? `?${params}` : ''}${location.hash}`, { replace: true, state: location.state })
    void marketplaceActionRef.current(kind, true)
    // The intent is consumed once, after this route's event is ready.
  }, [event, loading, searchParams, location, navigate])

  const ageLabels = { all_ages: t('buyer.EventDetail.allAges'), eighteen_plus: '18+', twenty_one_plus: '21+' }

  const buildGoogleCalendarUrl = (evt) => {
    const toGCalDate = (d) => new Date(d).toISOString().replace(/[-:]/g, '').replace(/\.\d{3}/, '')
    const start = toGCalDate(evt.starts_at)
    const end = evt.ends_at ? toGCalDate(evt.ends_at) : toGCalDate(new Date(new Date(evt.starts_at).getTime() + 2 * 3600000))
    const params = new URLSearchParams({
      action: 'TEMPLATE',
      text: evt.title,
      dates: `${start}/${end}`,
      details: evt.description || '',
      location: [evt.venue_name, evt.venue_address].filter(Boolean).join(', '),
    })
    return `https://calendar.google.com/calendar/render?${params.toString()}`
  }

  const handleShare = async () => {
    let url = window.location.href
    try {
      const response = await apiClient.post('/me/event_referrals', { event_id: event.id })
      url = response.data.url
    } catch {
      // Guests still get the canonical event URL; signed-in fans get measurable referral links.
    }
    if (navigator.share) {
      try {
        const summary = priceSummary(event.ticket_types || [])
        const priceText = !summary ? '' : summary.kind === 'free' ? `${t('events.free')}. ` : `${t('buyer.EventDetail.from', { value1: formatTicketPrice(summary.cents) })}. ${t(allInPriceNoteKey(event.ticket_types, event.service_fee_includes_processing === true), { platform: 'HåfaPass' })} `
        await navigator.share({ title: event.title, text: `${priceText}${event.short_description || event.description?.slice(0, 120) || ''}`, url })
      } catch {
        // Share cancellation is user-driven; no visible error needed.
      }
    } else {
      try {
        await navigator.clipboard.writeText(url)
        setCopied(true)
        setTimeout(() => setCopied(false), 2000)
      } catch { setShareFallback(url) }
    }
  }

  toPanel.current = () => {
    ticketPanel.current?.focus({ preventScroll: true })
    ticketPanel.current?.scrollIntoView({ behavior: 'auto', block: 'start' })
  }

  // One place for "down to the tickets", wherever it was asked from.
  const showPanel = (target = 'tickets', field = false) => {
    const panel = document.getElementById(target || 'tickets')
    panel?.scrollIntoView({ behavior: 'auto', block: 'start' })
    if (field) panel?.querySelector('input')?.focus({ preventScroll: true })
    else panel?.focus({ preventScroll: true })
  }

  if (loading) return <RouteLoading />
  if (error && !error.retryable) return <div className="route-loading"><NotFound kind="event" backTo={browseFrom} /></div>
  if (error) return (
    <div className="public-listing-min-height pp-wrap"><PublicMessage role="alert" as="h1" title={error.message} actions={<>
      <button type="button" className="btn-primary" onClick={() => setLoadAttempt(attempt => attempt + 1)}>{t('buyer.EventDetail.retryEvent')}</button>
      <Link to={browseFrom} className="pp-link">{t('buyer.EventDetail.browseEvents')}</Link>
    </>} /></div>
  )
  if (!event) return null

  const organizerName = event.organizer?.business_name || event.organizer?.name || ''
  const truncatedDescription = (event.short_description || event.description || '').slice(0, 160)
  const eventUrl = `${PUBLIC_WEB_URL}/events/${event.slug}`
  const advertisedDescription = !summary ? truncatedDescription
    : `${summary.kind === 'free' ? t('events.free') : `${t('buyer.EventDetail.from', { value1: formatTicketPrice(summary.cents) })}. ${t(allInPriceNoteKey(event.ticket_types, event.service_fee_includes_processing === true), { platform: 'HåfaPass' })}`}. ${truncatedDescription}`.slice(0, 160)
  // A direct link still opens after a postponement or cancellation so ticket
  // holders can read the status; sales are closed and the page offers no buying.
  const closedStatus = ['postponed', 'cancelled'].includes(event.status) ? event.status : null
  const showWaitlistOffer = !closedStatus && !event.private_preview && waitlistOffer && !waitlistOffer.error
  const onSale = ['paid', 'free'].includes(primaryAction.kind)
  // An event that ends while someone is reading keeps its panel, saying so,
  // instead of pulling the page up from under them.
  if (!['past', 'closed', 'private'].includes(primaryAction.kind)) wasOpen.current = true
  const sameDay = seen.movedFrom && formatEventDate(seen.movedFrom, event.timezone) === formatEventDate(event.starts_at, event.timezone)
  const moved = seen.why === 'moved'
  const changes = seen.why === 'picks' ? seen.changes : null
  const canPickAgain = onSale || extrasOnSale(event)
  const clearedNotice = seen.why && form && <p role="status" className="mb-4 rounded-xl border border-amber-300 bg-amber-50 p-4 text-base text-amber-950">
    {!(changes?.code && !changes.gone.length && !changes.short.length && !changes.priced.length) && <strong>{t(moved ? (sameDay ? 'public.event.timeMoved' : 'public.event.dateMoved') : seen.why === 'reopened' ? 'public.event.reopened' : 'public.event.saleChanged')}</strong>}{' '}
    {moved && `${t('public.event.nowOn', { date: formatEventDate(event.starts_at, event.timezone, { weekday: 'long', month: 'long' }), time: formatEventTime(event.starts_at, event.timezone) })} `}
    {changes && `${changeText(t, changes)} `}
    {changes && seen.left ? t(changes.gone.length ? 'public.event.restKept' : 'public.event.picksKept')
      : changes && !changes.gone.length ? null : canPickAgain ? t('public.event.pickAgain') : !changes && t('public.event.cleared')}
  </p>
  const canJoinBeforeSale = event.checkout_waiting_room_enabled && event.status === 'published' &&
    !event.private_preview && !onSale && (primaryAction.kind === 'notify' ||
      event.ticket_types?.some(type => !isTicketSaleUnavailable(type) && Date.parse(type.sales_start_at) > getServerNow()))
  const selectedAction = selectionAction({ ...selection, formattedTotal: formatTicketPrice(selection.totalCents) })
  const openPrimaryAction = click => {
    click.preventDefault()
    if (!stillOn()) return
    if (primaryAction.kind === 'notify') return void marketplaceAction('reminder')
    if (onSale && event.checkout_waiting_room_enabled && !getWaitingRoomAdmission(slug)) {
      return joinCheckoutWaitingRoom({ event, browseFrom })
    }
    showPanel(primaryAction.target, primaryAction.kind === 'waitlist')
  }
  // Someone who can't buy these yet is led back to the picker, which says so.
  const chosen = onSale && selection.count > 0 && !event.assigned_seating
  const blockedPick = chosen && selection.blocked
  const picked = chosen && !selection.blocked
  const retry = picked && noAnswer === 'tickets'
  const closingAction = click => {
    if (picked) { click.preventDefault(); handleCheckout(null, true) }
    else if (blockedPick) { click.preventDefault(); showPanel() }
    else openPrimaryAction(click)
  }
  // What hangs from the event's ticket: the way to buy it, or why you can't.
  const stubNote = closedStatus ? t(`public.event.${closedStatus}`) : { past: t('eventActions.ended'), closed: t('buyer.EventDetail.salesClosed') }[primaryAction.kind]
  const closingPrice = primaryAction.kind === 'waitlist' ? t('events.soldOut') : primaryAction.kind === 'notify' ? t('eventActions.salesOpen', { date: formatEventDate(primaryAction.opensAt, event.timezone, { month: 'short', year: undefined }) }) : summary?.kind === 'free' ? t('buyer.EventDetail.free') : summary ? t('buyer.EventDetail.from', { value1: formatTicketPrice(summary.cents) }) : t('buyer.EventDetail.ticketsAvailable')
  const ticketStub = primaryAction.actionable
    ? <a ref={heroTicketsLink} href={`#${primaryAction.target || 'tickets'}`} onClick={closingAction} className="tk-stub"><b className="font-display">{picked && checking === 'tickets' ? t('public.event.checking') : retry ? t('public.event.tryAgain') : picked ? t('eventActions.checkout') : t(primaryAction.labelKey)}</b><span className="tabular-nums">{retry ? t('public.event.noAnswerShort') : picked ? t('eventActions.selection', { count: selection.count, total: formatTicketPrice(selection.totalCents) }) : closingPrice}</span></a>
    : stubNote ? <p className="tk-stub" data-quiet="">{stubNote}</p> : null

  // Build JSON-LD structured data for the event
  const ticketTypes = event.ticket_types || []
  // Offers carry all-in prices (ticket + mandatory buyer fee), like every other display.
  const prices = purchasableAllInPrices(ticketTypes).map(price => price / 100)
  const design = normalizePageCustomization(event.page_customization)
  const eventAccentStyle = accentStyle(design.accent)
  const coverImage = approvedImageUrl(event.cover_image_url, event.image_asset_host) ? event.cover_image_url : null
  const lineup = design.sections.find(section => section.type === 'lineup' && section.enabled)
  const eventJsonLd = {
    '@context': 'https://schema.org',
    '@type': 'Event',
    name: event.title,
    startDate: event.starts_at,
    ...(event.ends_at && { endDate: event.ends_at }),
    ...(closedStatus && { eventStatus: closedStatus === 'postponed' ? 'https://schema.org/EventPostponed' : 'https://schema.org/EventCancelled' }),
    description: advertisedDescription,
    ...(coverImage && { image: coverImage }),
    ...(lineup?.items?.length && { performer: lineup.items.map(item => ({ '@type': 'Person', name: item.name })) }),
    url: eventUrl,
    ...(event.venue_name && {
      location: {
        '@type': 'Place',
        name: event.venue_name,
        ...(event.venue_address && { address: event.venue_address }),
      },
    }),
    ...(prices.length > 0 && !closedStatus && {
      offers: {
        '@type': 'AggregateOffer',
        lowPrice: Math.min(...prices).toFixed(2),
        highPrice: Math.max(...prices).toFixed(2),
        priceCurrency: 'USD',
        availability: event.purchasable ? 'https://schema.org/InStock' : 'https://schema.org/SoldOut',
        url: eventUrl,
      },
    }),
    ...(event.organizer?.business_name && {
      organizer: {
        '@type': 'Organization',
        name: event.organizer.business_name,
      },
    }),
  }

  return (
    <div className={`public-listing-min-height evp${event.private_preview ? ' evp-preview' : ''}${eventAccentStyle ? ' event-customized' : ''}`} style={eventAccentStyle}>
      <SEO
        title={event.title}
        description={advertisedDescription}
        image={coverImage || undefined}
        url={eventUrl}
        jsonLd={eventJsonLd}
        noIndex={isLiveMoneyProof || event.private_preview}
        noSocial={event.private_preview}
      />
      {event.private_preview && <div role="status" className="border-b border-amber-300 bg-amber-50 px-4 py-4 text-center text-sm font-semibold text-amber-950">
        {t('organizerVerification.previewBanner')}
      </div>}
      {closedStatus && <div role="status" className={`border-b px-4 py-4 text-center text-sm font-semibold ${closedStatus === 'cancelled' ? 'border-red-200 bg-red-50 text-red-900' : 'border-amber-300 bg-amber-50 text-amber-950'}`}>
        <AlertTriangle aria-hidden="true" className="mr-2 inline h-4 w-4 align-[-2px]" />
        {t(closedStatus === 'cancelled' ? 'buyer.EventDetail.cancelledBanner' : 'buyer.EventDetail.postponedBanner')}
      </div>}
      {/* One grid keeps purchasing beside the title on desktop and after the artwork on phones. */}
      <div>
        <div className={`pp-wrap ${onSale ? 'pb-4 lg:pb-16' : 'pb-12 lg:pb-16'}`}>
          <div className="evp-grid">
            <section data-header-band="dark" className="evp-head surface-dark">
              {coverImage && <div aria-hidden="true" className="evp-glow"><img src={coverImage} alt="" /></div>}
              <Link to={browseFrom} className="mb-1 flex min-h-11 w-fit items-center gap-1.5 text-base font-semibold text-brand-100 hover:text-white">
                <ArrowLeft aria-hidden="true" className="h-4 w-4" />{t('buyer.EventDetail.allEvents')}</Link>
              <EventTicket event={event} title={content.title} eager className="evp-ticket" data-testid="event-ticket" stub={ticketStub}>
                {event.category && event.category !== 'other' && (
                  <span className="tk-kind">{t(`buyer.categories.${event.category}`, { defaultValue: event.category_label || event.category })}</span>
                )}
                <h1 data-long={content.title?.length > 30 || undefined} className="tk-title font-display">{content.title}</h1>
                <dl className="tk-fields">
                  {event.starts_at && <div>
                    <dt>{t('buyer.EventDetail.dateAndTime')}</dt>
                    <dd className="tk-big">{formatEventDate(event.starts_at, event.timezone, { weekday: 'long', month: 'long' })}</dd>
                    <dd>{formatEventTimeRange(event.starts_at, event.ends_at, event.timezone)}</dd>
                  </div>}
                  {(event.venue_name || event.venue_address) && <div className={event.doors_open_at && !(event.venue_name?.length > 36) ? 'tk-half' : undefined}>
                    <dt>{t('buyer.EventDetail.venue')}</dt>
                    <dd>{event.venue?.slug
                      ? <Link to={`/venues/${event.venue.slug}`} className="tk-big">{event.venue_name}</Link>
                      : <span className="tk-big">{event.venue_name}</span>}</dd>
                  </div>}
                  {event.doors_open_at && <div className={event.venue_name?.length > 36 ? undefined : 'tk-half'}>
                    <dt>{t('buyer.EventDetail.doorsOpen')}</dt>
                    <dd className="tk-big">{formatEventTime(event.doors_open_at, event.timezone)}</dd>
                  </div>}
                </dl>
              </EventTicket>
              {content.notice && <MachineTranslationNotice {...content.notice} className="mt-4" />}
              {['paid', 'free'].includes(primaryAction.kind) && <p className="evp-yours">{t('public.ticket.yoursAfter')}</p>}
              {primaryAction.kind === 'notify' && <p className="mt-3 text-base text-brand-100">{t('eventActions.onSale', { date: formatEventDate(primaryAction.opensAt, event.timezone, { weekday: 'short', month: 'short', year: undefined }), time: formatEventTime(primaryAction.opensAt, event.timezone) })}</p>}
              {primaryAction.kind === 'past' && !wasOpen.current && <Link to="/orders/recover" className="pp-link mt-3">{t('buyer.EventDetail.findMyTickets')}</Link>}
              {(hasDirections(event) || event.venue_address || event.venue_city) && <div className="evp-where">
                {(event.venue_address || event.venue_city) && <p className="text-brand-100 [overflow-wrap:anywhere]">{event.venue_address || event.venue_city}</p>}
                {hasDirections(event) && event.getting_there_notes && (
                  <p className="mt-2 border-l-2 border-[#ffb12e] pl-3 text-base text-brand-100 whitespace-pre-line [overflow-wrap:anywhere]">
                    <span className="font-semibold text-white">{t('directions.gettingThereLabel')}</span>{' '}
                    {event.getting_there_notes}
                  </p>
                )}
                {hasDirections(event) && <><VenueMapPreview
                  event={event}
                  expanded={directionsOpen && directionsTrigger === 'map'}
                  onOpenDirections={(trigger) => {
                    directionsReturnFocusRef.current = trigger
                    setDirectionsTrigger('map')
                    setDirectionsOpen(true)
                  }}
                  className="mb-3 mt-1"
                />
                <GetDirections
                  event={event}
                  tone="dark"
                  open={directionsOpen}
                  onOpenChange={(nextOpen) => {
                    if (nextOpen) {
                      directionsReturnFocusRef.current = null
                      setDirectionsTrigger('button')
                    } else {
                      setDirectionsTrigger(null)
                    }
                    setDirectionsOpen(nextOpen)
                  }}
                  returnFocusRef={directionsReturnFocusRef}
                /></>}
              </div>}
              <WhosGoing attendeeCount={event.attendee_count} showAttendees={event.show_attendees} />
            </section>

            {/* Sidebar - Tickets */}
            {(primaryAction.kind !== 'past' || wasOpen.current) && <div
              ref={ticketPanel}
              id="tickets"
              tabIndex={-1}
              className="min-w-0 scroll-mt-24 rounded-2xl focus:outline-none focus-visible:outline focus-visible:outline-2 focus-visible:outline-offset-4 focus-visible:outline-focus lg:col-start-2 lg:row-start-1 lg:row-span-2 lg:self-stretch"
            >
              {primaryAction.kind === 'past' ? <div className="card p-5" role="status">
                <p className="pp-h3 font-display text-ink">{t('eventActions.ended')}</p>
                <p className="mt-2 text-base text-neutral-700">{t('public.event.endedHere')}</p>
                <Link to="/orders/recover" className="pp-link mt-3 text-ink">{t('buyer.EventDetail.findMyTickets')}</Link>
              </div> : <div>
                {showWaitlistOffer && !offerSaleUnavailable && (
                  <div className="mb-4 rounded-2xl border border-emerald-200 bg-emerald-50 p-5">
                    <p className="text-sm font-semibold text-emerald-900">{t('buyer.EventDetail.yourTicketsAreReserved')}</p>
                    <p className="mt-1 text-sm text-emerald-800">{t('buyer.EventDetail.reservedUntil', { quantity: waitlistOffer.quantity, ticket: waitlistOffer.ticket_type_name, time: formatEventTime(waitlistOffer.expires_at, event.timezone) })}</p>
                    {Number.isSafeInteger(waitlistOffer.all_in_price_cents) && waitlistOffer.all_in_price_cents > 0 && (
                      <p className="mt-1 text-sm font-semibold text-emerald-900">{t('buyer.EventDetail.eachFeesIncluded', { price: formatTicketPrice(waitlistOffer.all_in_price_cents) })}</p>
                    )}
                    <PaidCheckoutGate active={offerAdminOnly && leftToPay(offerCents, offerDiscount, offerExtras)} onBlocked={setOfferBlocked}>
                      <button className="btn-primary mt-4 w-full" disabled={Boolean(checking)} onClick={() => handleCheckout(waitlistOffer)}>{t(checking === 'offer' ? 'public.event.checking' : noAnswer === 'offer' ? 'public.event.tryAgain' : 'buyer.EventDetail.claimWaitlistOffer')}</button>
                      {noAnswer === 'offer' && <p role="alert" className="mt-2 text-sm text-emerald-900">{t('public.event.noAnswer')}</p>}
                    </PaidCheckoutGate>
                    {offerBlocked && offerExtras > 0 && knownFree(offerCents, offerDiscount) && <p className="mt-2 text-sm text-emerald-900">{t('public.event.freeWithoutExtras')}</p>}
                  </div>
                )}
                {showWaitlistOffer && offerSaleUnavailable && <p role="status" className="mb-4 rounded-xl bg-neutral-100 p-4 text-sm text-neutral-700">{t('checkout.ticketSelectionUnavailable')}</p>}
                {waitlistOffer?.error && <div className="mb-4 rounded-xl border border-red-200 bg-red-50 p-4 text-sm text-red-700">{waitlistOffer.error}</div>}
                {primaryAction.kind === 'waitlist' && <div id="waitlist" className="scroll-mt-24"><WaitlistForm event={event} ticketTypes={event.ticket_types} showOriginal={content.showingOriginal} accent soldOutFirst /></div>}
                <fieldset disabled={Boolean(checking)} className="card min-w-0 p-3 sm:p-5">
                  {clearedNotice}
                  {canJoinBeforeSale && <button type="button" className="btn-primary mb-3 min-h-11 w-full"
                    onClick={() => joinCheckoutWaitingRoom({ event, browseFrom })}>
                    {t('checkoutWaitingRoom.join')}
                  </button>}
                  {closedStatus ? (
                    <div className="p-2 text-sm text-neutral-700">
                      <p className="font-semibold text-neutral-900">{t('buyer.EventDetail.salesClosed')}</p>
                      <Link to="/orders/recover" className="mt-3 inline-flex min-h-11 items-center font-semibold text-brand-700 underline">{t('buyer.EventDetail.findMyTickets')}</Link>
                    </div>
                  ) : event.private_preview ? (
                    <div className="rounded-xl bg-amber-50 p-4 text-sm text-amber-950">
                      <button type="button" disabled aria-describedby="preview-ticket-explanation" className="btn-primary w-full min-h-11 opacity-60">{t('buyer.EventDetail.getTickets')}</button>
                      <p id="preview-ticket-explanation" className="mt-2">{t('organizerVerification.previewTicketsDisabled')}</p>
                    </div>
                  ) : seatsWaiting ? (
                    <HeldSeats event={event} held={seatsWaiting.held} changes={seatsWaiting.changes} extrasCents={extrasCents(catalogDraft)}
                      busy={checking === 'held'} unanswered={noAnswer === 'held'} onContinue={() => goWithSeats.current(seatsWaiting)} onPickAgain={() => setHeldSeats(null)} />
                  ) : event.assigned_seating && onSale && event.checkout_waiting_room_enabled && !getWaitingRoomAdmission(slug) ? (
                    <button type="button" className="btn-primary min-h-11 w-full" onClick={() => joinCheckoutWaitingRoom({ event, browseFrom })}>
                      {t('checkoutWaitingRoom.join')}
                    </button>
                  ) : event.assigned_seating ? (
                    <SeatSelector key={`seats-${round}`} event={event} beforeReserve={checkSeats} onSettled={() => seatsSettled(round)} onCountChange={setSeatsPicked} extrasCents={extrasCents(catalogDraft)} onReserved={held => handleSeatCheckout(held, round)} code={event.applied_code?.valid ? event.applied_code.code : null}
                      onWaitingRoomRequired={() => {
                        clearWaitingRoomAdmission(slug)
                        joinCheckoutWaitingRoom({ event, browseFrom })
                      }} />
                  ) : event.ticket_types && event.ticket_types.length > 0 ? (
                    primaryAction.kind === 'waitlist' ? <details><summary className="min-h-11 cursor-pointer font-semibold text-neutral-700">{t('eventActions.soldOutTypes', { count: event.ticket_types.length })}</summary><TicketTypesSection key={`tickets-${round}`} picks={round > 1 ? seen.kept || {} : undefined} event={event} ticketTypes={event.ticket_types} onCheckout={() => handleCheckout()} busy={checking === 'tickets'} unanswered={noAnswer === 'tickets'} extrasCents={extrasCents(catalogDraft)} onSelectionChange={setSelection} primaryAction={primaryAction} onPrimaryAction={openPrimaryAction} showOriginal={content.showingOriginal} showTranslationNotice={!content.notice} /></details> : <TicketTypesSection key={`tickets-${round}`} picks={round > 1 ? seen.kept || {} : undefined} event={event} ticketTypes={event.ticket_types} onCheckout={() => handleCheckout()} busy={checking === 'tickets'} unanswered={noAnswer === 'tickets'} extrasCents={extrasCents(catalogDraft)} onSelectionChange={setSelection} primaryAction={primaryAction} onPrimaryAction={openPrimaryAction} showOriginal={content.showingOriginal} showTranslationNotice={!content.notice} />
                  ) : (
                    <p className="text-neutral-500 text-center py-4">{t('buyer.EventDetail.noTicketsAvailable')}</p>
                  )}
                  {!closedStatus && !event.private_preview && extrasOnSale(event) && (
                    <EventCatalogSection
                      key={`extras-${extrasRound}`}
                      draft={extrasRound > 1 ? seen.keptExtras || undefined : undefined}
                      items={event.catalog_items}
                      onCheckout={handleCatalogCheckout}
                      busy={checking === 'extras'}
                      unanswered={noAnswer === 'extras'}
                      onDraftChange={setCatalogDraft}
                    />
                  )}
                  {!closedStatus && codeRoute && !event.private_preview && <EventCodeEntry appliedCode={event.applied_code} throttled={codeThrottled}
                    failedCode={codeFailed ? codeParam : null} onRetry={() => setCodeAttempt(attempt => attempt + 1)}
                    acceptsCodes={event.accepts_codes === true} ticketTypes={event.ticket_types} onApply={setCode} onRemove={() => setCode(null)} />}
                  {!closedStatus && <div className="mt-4 space-y-1 border-t border-neutral-100 pt-3">
                    <AllInPriceNote ticketTypes={event.ticket_types || []} includesProcessing={event.service_fee_includes_processing === true}
                      platform={event.seller?.ticketing_service} />
                    <SellerLine seller={event.seller} />
                  </div>}
                </fieldset>
              </div>}
            </div>}

            {/* Main content */}
            <div className="evp-body">
              {/* Action buttons */}
              {!event.private_preview && (
                <ChipRow role="group" ariaLabel={t('eventDetail.eventActions')} bleed="none" className="evp-actions">
                  {event.starts_at && !closedStatus && (
                    <a
                      href={buildGoogleCalendarUrl(event)}
                      target="_blank"
                      rel="noopener noreferrer"
                      className="chip"
                    >
                      <CalendarPlus aria-hidden="true" className="h-4 w-4 shrink-0" />
                      {t('buyer.EventDetail.addToCalendar')}
                    </a>
                  )}
                  <button type="button" onClick={handleShare} className="chip">
                    {copied ? <Check aria-hidden="true" className="h-4 w-4 shrink-0 text-emerald-600" /> : <Share2 aria-hidden="true" className="h-4 w-4 shrink-0" />}
                    {copied ? t('buyer.EventDetail.copied') : t('buyer.EventDetail.share')}
                  </button>
                  <button type="button" onClick={() => marketplaceAction('favorite')} aria-pressed={Boolean(event.favorited)} className="chip">
                    <Heart aria-hidden="true" className={`h-4 w-4 shrink-0 ${event.favorited ? 'fill-current' : ''}`} />
                    {event.favorited ? t('buyer.EventDetail.saved') : t('buyer.EventDetail.save')}
                  </button>
                  {!closedStatus && primaryAction.kind !== 'notify' && primaryAction.kind !== 'past' && (
                    <button type="button" onClick={() => marketplaceAction('reminder')} aria-pressed={Boolean(event.reminder)} className="chip">
                      <Bell aria-hidden="true" className={`h-4 w-4 shrink-0 ${event.reminder ? 'fill-current' : ''}`} />
                      {event.reminder ? t('buyer.EventDetail.reminderSet') : t('buyer.EventDetail.remindMe')}
                    </button>
                  )}
                </ChipRow>
              )}

              {actionNotice && <p role="status" className="mt-3 text-sm text-neutral-600">{actionNotice}</p>}
              {shareFallback && <label className="mt-3 block text-sm text-neutral-600">{t('eventActions.copyLink')}<input readOnly className="input mt-2" value={shareFallback} onFocus={e => e.target.select()} /><button type="button" className="btn-secondary mt-2" onClick={async () => { try { await navigator.clipboard.writeText(shareFallback); setCopied(true); setShareFallback('') } catch { /* The selected URL can be copied manually. */ } }}>{t('eventActions.copy')}</button></label>}
              {/* Badges */}
              {(event.age_disclosure?.event_rule?.badge || (event.age_restriction && event.age_restriction !== 'all_ages')) && (
                <ChipRow bleed="mobile" className="mb-6">
                  <span className="inline-flex h-9 items-center gap-1.5 rounded-full bg-white px-3 text-sm font-semibold text-ink whitespace-nowrap">
                    <Users aria-hidden="true" className="h-3.5 w-3.5" />
                    {event.age_disclosure?.event_rule?.badge || ageLabels[event.age_restriction] || event.age_restriction}
                  </span>
                </ChipRow>
              )}

              {/* Description */}
              {content.description && (
                <div className="mt-9 sm:mt-12">
                  <h2 className="pp-h3 font-display mb-3 text-ink">{t('buyer.EventDetail.about')}</h2>
                  <div id="event-description" className={!descriptionExpanded && content.description.length > 600 ? 'line-clamp-6' : ''}><EventDescription text={content.description} format={design.description_format} /></div>
                  {content.description.length > 600 && <button type="button" aria-controls="event-description" aria-expanded={descriptionExpanded} onClick={() => setDescriptionExpanded(value => !value)} className="inline-flex min-h-11 items-center text-sm font-semibold text-brand-800">{t(descriptionExpanded ? 'eventActions.readLess' : 'eventActions.readMore')}</button>}
                </div>
              )}

              <EventPageSections design={design} imageAssetHost={event.image_asset_host} />

              {event.organizer && (
                <div className="mt-9 border-t border-perforation pt-6 sm:mt-12">
                  <p className="text-base font-semibold text-ink-muted">{t('buyer.EventDetail.organizer')}</p>
                  <div className="mt-2 flex flex-wrap items-center justify-between gap-4">
                    <div className="flex min-w-0 flex-1 items-center gap-3">
                      {approvedImageUrl(event.organizer.logo_url, event.image_asset_host) && (
                        <img src={event.organizer.logo_url} alt="" loading="lazy" width="48" height="48" className="h-12 w-12 shrink-0 rounded-xl object-contain" />
                      )}
                      <p className="pp-h3 font-display min-w-0 text-ink">
                        {event.private_preview ? (
                          <span>
                            {organizerName.split(' ').slice(0, -1).join(' ')}{' '}<span className="whitespace-nowrap">{organizerName.split(' ').at(-1)}
                            {event.organizer.verified && (
                              <BadgeCheck
                                aria-label={t('buyer.EventDetail.verified')}
                                className="ml-1.5 inline-block h-[0.95em] w-[0.95em] align-[-0.14em] text-emerald-700"
                              />
                            )}</span>
                          </span>
                        ) : (
                          <Link to={`/organizers/${event.organizer.slug}`} className="hover:text-brand-600">
                            {organizerName.split(' ').slice(0, -1).join(' ')}{' '}<span className="whitespace-nowrap">{organizerName.split(' ').at(-1)}
                            {event.organizer.verified && (
                              <BadgeCheck
                                aria-label={t('buyer.EventDetail.verified')}
                                className="ml-1.5 inline-block h-[0.95em] w-[0.95em] align-[-0.14em] text-emerald-700"
                              />
                            )}</span>
                          </Link>
                        )}
                      </p>
                    </div>
                    {!event.private_preview && (
                      <button type="button" onClick={() => marketplaceAction('follow')} aria-pressed={event.organizer.followed} className="btn-secondary inline-flex shrink-0 items-center gap-2">
                        <UserPlus aria-hidden="true" className="h-4 w-4" />
                        {event.organizer.followed ? t('buyer.EventDetail.following') : t('buyer.EventDetail.follow')}
                      </button>
                    )}
                  </div>
                  {event.organizer.followed && <OrganizerEmailOptIn organizationId={event.organizer.id} />}
                </div>
              )}

            </div>


          </div>
        </div>
      </div>
      {primaryAction.actionable && <>
        {/* Room for the buy bar so the last content never sits underneath it. */}
        {/* Phones reach the ticket panel first, so the page ends with a way back to it. */}
        <div data-testid="event-closing-cta" className="border-t border-perforation bg-paper-deep lg:hidden">
          <div className="pp-wrap flex flex-wrap items-center justify-between gap-x-4 gap-y-3 py-5">
            <p className="min-w-0 text-lg font-bold text-ink">{retry ? t('public.event.noAnswerShort') : selection.count ? t('eventActions.selection', { count: selection.count, total: formatTicketPrice(selection.totalCents) }) : closingPrice}</p>
            <a href={`#${primaryAction.target || 'tickets'}`} onClick={closingAction} className="btn-primary event-buy min-h-12 shrink-0">
              {picked && checking === 'tickets' ? t('public.event.checking') : retry ? t('public.event.tryAgain') : picked ? t(selection.totalCents === 0 ? selectedAction.key : 'eventActions.checkout', selectedAction.values) : t(primaryAction.labelKey)}</a>
          </div>
        </div>
      </>}
    </div>
  )
}
