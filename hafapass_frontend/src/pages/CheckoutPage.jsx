import { clearWaitingRoomAdmission, getWaitingRoomAdmission, waitingRoomPath, waitingRoomRequired } from '../utils/checkoutWaitingRoom'
import { isCheckoutBusy, retryCheckoutBusy } from '../utils/retryCheckoutBusy'
import { approvedImageUrl, focalPosition } from '../utils/eventPageDesign'
import useContentLanguage from '../hooks/useContentLanguage'
import BuyerEventText from '../components/BuyerEventText'
import BuyerTicketTypeText from '../components/BuyerTicketTypeText'
import { formatMoneyCents } from '../utils/money'
import { isTicketSaleUnavailable, TICKET_SELECTION_UNAVAILABLE } from '../utils/ticketPricing'
import { useState, useEffect, useLayoutEffect, useRef, useCallback } from 'react'
import { useAuth } from '@clerk/clerk-react'
import { useParams, useNavigate, useLocation, Link } from 'react-router-dom'
import { Trans, useTranslation } from 'react-i18next'
import { ArrowLeft, Check, Tag, X, Loader2, Calendar, MapPin, Timer } from 'lucide-react'
import apiClient from '../api/client'
import usePricingScheduleRefresh from '../hooks/usePricingScheduleRefresh'
import { formatScheduleTime } from '../utils/serverClock'
import { buyerApiErrorMessage, isNetworkError, isOfflineError, isTimeoutError, networkConnectionMessage, offlineConnectionMessage, slowConnectionMessage } from '../api/errors'
import PolicyLanguageNotice from '../components/PolicyLanguageNotice'
import StripeProvider from '../components/StripeProvider'
import PaymentForm from '../components/PaymentForm'
import PaymentModeBanner from '../components/PaymentModeBanner'
import SEO from '../components/SEO'
import { formatEventDate, formatEventTimeRange } from '../utils/eventTime'
import { CheckoutAttemptConflict, checkoutBuyerIdentity, checkoutBuyerMatches, checkoutAttemptCurrent, activeCheckoutBuyerBound, recordCheckoutOutcome, checkoutDefinitelyRejected, clearActiveCheckout, clearCheckoutAttempt, getCheckoutAttempt, prepareCheckoutAttempt, getActiveCheckout, orderAccessHeaders, saveActiveCheckout } from '../utils/orderAccess'
import {
  MAX_LOOKUP_CODE_LENGTH,
  anonymousId,
  checkoutCarrySearch,
  confirmApiEventIdentity,
  currentAttribution,
  getConfirmedApiEventIdentity,
  hasAnyFreshPromoterRef,
  parsePromoterRef,
  resolvePartnerNavigation,
  resolvePromoterRef,
  trackFunnel,
  waitingRoomCarrySearch,
} from '../utils/marketplaceAttribution'
import usePartnerRefValidation from '../hooks/usePartnerRefValidation'
import { parseFeeTerms } from '../utils/feeTerms'
import { SellerLine } from '../components/PriceDisclosure'
import { estimateCheckoutLine } from '../utils/checkoutEstimate'
import PaidCheckoutGate from '../components/PaidCheckoutGate'
import { useAccountRole } from '../utils/workspace'
import { useSupportContact } from '../utils/supportContact'
import RegistrationQuestionField from '../components/checkout/RegistrationQuestionField'
import { answersPayload, questionAnswerError } from '../utils/registrationAnswers'
import { isClerkEnabled } from '../utils/demoMode'
import DemoCheckoutNotice from '../demo/DemoCheckoutNotice'
import AgeDisclosureSection from '../components/checkout/AgeDisclosureSection'
import { ageCheckboxLabel, ageScopeKey, buildAgeAcknowledgementPayload, isValidModernAgeDisclosure, selectedAgeEntries } from '../utils/ageDisclosure'

export const PARTNER_REF_SUBMIT_WAIT_MS = 4000

export default function CheckoutPage() {
  const { slug } = useParams()
  return <div className="min-h-screen bg-surface">
    {isClerkEnabled() ? <AuthenticatedCheckout key={slug} /> : <CheckoutContent key={slug} buyerId={checkoutBuyerIdentity()} />}
    <CheckoutSupport />
  </div>
}

function selectedTicketType(event, ticketTypeId) {
  return event?.ticket_types?.find(type => String(type.id) === String(ticketTypeId))
}

function hasUnavailableTicketSelection(event, lineItems) {
  return lineItems?.some(item => isTicketSaleUnavailable(selectedTicketType(event, item.ticket_type_id)))
}

// Empty ticket_type_ids means a question applies to every ticket type.
function questionAppliesTo(question, ticketTypeIds) {
  const scoped = (question.ticket_type_ids || []).map(String)
  return scoped.length === 0 || ticketTypeIds.some(id => scoped.includes(String(id)))
}

function orderQuestionsFor(event, lineItems) {
  const ticketTypeIds = (lineItems || []).map(item => item.ticket_type_id)
  return (event?.registration_questions || []).filter(question => question.scope !== 'ticket' && questionAppliesTo(question, ticketTypeIds))
}

// One card per ticket whose type asks for attendee details or has per-ticket
// questions; every other ticket keeps the buyer's name and stays card-free.
function attendeeSlotsFor(event, lineItems) {
  const ticketQuestions = (event?.registration_questions || []).filter(question => question.scope === 'ticket')
  const quantities = new Map()
  ;(lineItems || []).forEach(item => quantities.set(String(item.ticket_type_id), (quantities.get(String(item.ticket_type_id)) || 0) + item.quantity))
  return [...quantities].flatMap(([ticketTypeId, quantity]) => {
    const ticketType = selectedTicketType(event, ticketTypeId)
    if (!ticketType) return []
    const mode = ticketType.attendee_info_mode || 'none'
    const questions = ticketQuestions.filter(question => questionAppliesTo(question, [ticketTypeId]))
    if (mode === 'none' && questions.length === 0) return []
    const admissions = ticketType.admissions_per_night || 1
    return Array.from({ length: quantity * admissions }, (_, index) => ({
      key: `${ticketType.id}_${index}`, valueKey: `${ticketType.id}_${admissions}_${index}`, ticketType, index, mode, admissions, optional: index % admissions !== 0,
      questions: index % admissions === 0 ? questions : [],
    })).filter(slot => mode !== 'none' || slot.questions.length > 0)
  })
}

function waiverSlotsFor(event, lineItems) {
  const waivers = event?.waivers || []
  if (waivers.length === 0) return []
  const quantities = new Map()
  ;(lineItems || []).forEach(item => quantities.set(String(item.ticket_type_id), (quantities.get(String(item.ticket_type_id)) || 0) + item.quantity))
  return waivers.map(waiver => {
    let slotOrder = 0
    const slots = [...quantities].flatMap(([ticketTypeId, quantity]) => {
      const ticketType = selectedTicketType(event, ticketTypeId)
      if (!ticketType || !questionAppliesTo(waiver, [ticketTypeId])) return []
      const admissions = ticketType.admissions_per_night || 1
      return Array.from({ length: quantity * admissions }, (_, index) => {
        const orderIndex = slotOrder++
        return {
          key: `${waiver.id}_${ticketType.id}_${index}`,
          slotKey: `${ticketType.id}_${admissions}_${index}`,
          ticketType,
          index,
          admissions,
          defaultMode: orderIndex === 0 ? 'sign_now' : 'sign_later',
        }
      })
    })
    return { waiver, slots }
  }).filter(group => group.slots.length > 0)
}

const BUYER_EMAIL_PATTERN = /^[^\s@]+@[^\s@]+\.[^\s@]+$/
const MINIMUM_CARD_CHARGE_CENTS = 50
const EMPTY_SEATS = []

function hasCatalogSelection(event, catalogSelections) {
  if (!catalogSelections || typeof catalogSelections !== 'object') return false
  return Object.entries(catalogSelections).some(([id, value]) =>
    Number.isInteger(value?.quantity) && value.quantity > 0
    && (!event?.catalog_items || event.catalog_items.some(item => String(item.id) === String(id)))
  )
}

function selectionMatchesEvent(event, lineItems, slug, catalogSelections) {
  if (event?.slug !== slug || !Array.isArray(lineItems)) return false
  const ticketsValid = lineItems.every(item => Number.isInteger(item.quantity) && item.quantity > 0
    && selectedTicketType(event, item.ticket_type_id))
  if (!ticketsValid) return false
  return lineItems.length > 0 || hasCatalogSelection(event, catalogSelections)
}

function hasOwn(object, key) {
  return Boolean(object && Object.prototype.hasOwnProperty.call(object, key))
}

function classifyEventResponse(data) {
  if (!data || typeof data !== 'object' || Array.isArray(data)
    || typeof data.slug !== 'string' || !data.slug || !Array.isArray(data.ticket_types)) {
    return { kind: 'malformed' }
  }
  if (!hasOwn(data, 'age_disclosure')) {
    return { kind: 'legacy', data }
  }
  if (!isValidModernAgeDisclosure(data.age_disclosure)) {
    return { kind: 'malformed' }
  }
  return { kind: 'modern', data }
}

function questionRequirementSignature(question) {
  return JSON.stringify([
    String(question?.id ?? ''),
    Boolean(question?.required),
    question?.kind || question?.field_type || '',
    Array.isArray(question?.options) ? question.options : [],
  ])
}

function orderQuestionsRequirementSignature(questions) {
  return (questions || []).map(questionRequirementSignature).join('|')
}

function attendeeSlotsRequirementSignature(slots) {
  return (slots || []).map(slot => [
    slot.valueKey,
    slot.key,
    slot.mode,
    slot.admissions,
    slot.optional ? '1' : '0',
    orderQuestionsRequirementSignature(slot.questions),
  ].join(':')).join('|')
}

function waiverRevision(waiver) {
  return JSON.stringify([
    waiver.version,
    waiver.content_digest || [waiver.title, waiver.body],
    waiver.collect_minor_age_mode,
  ])
}

function waiverGroupsRequirementSignature(groups) {
  return (groups || []).map(({ waiver, slots }) => [
    String(waiver.id),
    waiverRevision(waiver),
    waiver.required ? '1' : '0',
    (slots || []).map(slot => `${slot.key}:${slot.slotKey}:${slot.admissions}:${slot.defaultMode}`).join(','),
  ].join(':')).join('|')
}

function computeCheckoutTotals(targetEvent, targetLineItems, targetCatalogSelections, { orderData, refreshedQuote, promoData, waitlistOffer, selectedSeats }) {
  // Ticket prices are scoped to the visit's ticket selection. The quote's
  // cart subtotal and total also depend on the posted catalog and promo.
  const samePromo = refreshedQuote?.promoData === promoData
  const matchingCartQuote = samePromo && refreshedQuote?.catalogSelections === targetCatalogSelections
    ? refreshedQuote
    : null
  const orderLines = orderData ? (orderData.order_items || []).map(item => ({
    ...item, price_cents: item.unit_price_cents, lineTotal: item.subtotal_cents, feeCents: item.fee_cents || 0,
  })) : (targetLineItems || []).map(item => {
    const line = estimateCheckoutLine(targetEvent, item, { waitlistOffer, seats: selectedSeats })
    const fresh = refreshedQuote?.items.find(quote => String(quote.ticket_type_id) === String(item.ticket_type_id))
    return line && fresh ? {
      ...line, lineTotal: fresh.unit_price_cents * item.quantity,
      feeCents: (fresh.all_in_price_cents - fresh.unit_price_cents) * item.quantity,
    } : line
  }).filter(Boolean)
  const feeDataMissing = !orderData && orderLines.some(line => line.feeCents === null)
  const subtotalCents = orderLines.reduce((s, l) => s + l.lineTotal, 0)
  const catalogSubtotalCents = Object.entries(targetCatalogSelections || {}).reduce((sum, [id, selection]) => {
    const item = targetEvent?.catalog_items?.find(candidate => candidate.id === Number(id))
    if (!item || !selection?.quantity) return sum
    return sum + (item.kind === 'donation' ? (selection.amount_cents || 0) : item.price_cents) * selection.quantity
  }, 0)
  const serviceFeeCents = orderData ? 0 : orderLines.reduce((sum, line) => sum + line.feeCents, 0)
  const discountCents = (samePromo ? refreshedQuote?.discount_cents : undefined) ?? promoData?.discount_cents ?? 0
  const totalCents = Math.max(subtotalCents + catalogSubtotalCents + serviceFeeCents - discountCents, 0)
  const displayedSubtotal = orderData?.subtotal_cents ?? matchingCartQuote?.subtotal_cents ?? (subtotalCents + catalogSubtotalCents)
  const displayedFee = orderData?.service_fee_cents ?? serviceFeeCents
  const displayedDiscount = orderData?.discount_cents ?? discountCents
  const displayedTotal = orderData?.total_cents ?? matchingCartQuote?.current_total_cents ?? totalCents
  return {
    orderLines,
    feeDataMissing,
    subtotalCents,
    catalogSubtotalCents,
    serviceFeeCents,
    discountCents,
    totalCents,
    displayedSubtotal,
    displayedFee,
    displayedDiscount,
    displayedTotal,
  }
}

function sameEventIdentity(left, right) {
  if (!left || !right || left.slug !== right.slug) return false
  if (left.id != null && right.id != null && String(left.id) !== String(right.id)) return false
  return true
}

function extractTrustedRestrictedSnapshot(event) {
  const classified = classifyEventResponse(event)
  if (classified.kind !== 'modern' || classified.data.age_disclosure.entries.length === 0) return null
  return {
    id: classified.data.id ?? null,
    slug: classified.data.slug,
    age_disclosure: classified.data.age_disclosure,
  }
}

function selectionSignature(lineItems) {
  if (!Array.isArray(lineItems)) return ''
  return lineItems.map(item => `${item?.ticket_type_id ?? ''}:${item?.quantity ?? ''}`).join(',')
}

function snapshotMissingFeeData(event, lineItems, { waitlistOffer, seats } = {}) {
  if (!event || !Array.isArray(lineItems) || lineItems.length === 0) return false
  return lineItems.some(item => {
    const line = estimateCheckoutLine(event, item, { waitlistOffer, seats })
    return line && line.feeCents === null
  })
}

// The event request for checkout: live-money proof events, or the public page
// plus any hidden types the link's code unlocked.
function eventRequestParams(liveMoneyProof, code) {
  return { ...(liveMoneyProof ? { live_money_proof: true } : {}), ...(code ? { code } : {}) }
}

function eventRequestUrl(slug, liveMoneyProof, code) {
  const params = new URLSearchParams()
  if (liveMoneyProof) params.set('live_money_proof', 'true')
  if (code) params.set('code', code)
  const query = params.toString()
  return `/events/${slug}${query ? `?${query}` : ''}`
}

function checkoutPricingConflict(error) {
  const { status, data } = error.response || {}
  if (status !== 409 || data?.checkout_recovery_required === true) return null
  if (data?.code === 'sales_closed') return data
  if (data?.code === 'price_changed' && Number.isSafeInteger(data.current_total_cents) && Array.isArray(data.items)) return data
  return null
}

function AuthenticatedCheckout() {
  const { t } = useTranslation()
  const { isLoaded, userId } = useAuth()
  // ClerkProviderWrapper binds local recovery state after this identity settles.
  // Its public children can otherwise mount while Clerk is still hydrating.
  if (!isLoaded || checkoutBuyerIdentity() !== (userId || null)) return <div className="grid place-items-center py-20" role="status">{t('buyer.Checkout.preparingYourAccount')}</div>
  return <CheckoutContent key={userId || 'guest'} buyerId={userId || null} />
}

function CheckoutContent({ buyerId }) {
  const accountRole = useAccountRole()
  const { slug } = useParams()
  const navigate = useNavigate()
  const location = useLocation()

  const lifecycle = useRef({ active: false, generation: 0 })
  const currentRoute = useRef(null)
  const paymentContext = useRef(null)
  const rejectionContext = useRef(null)
  const activeSubmitRef = useRef(0)

  const { t, i18n } = useTranslation()
  const language = i18n.resolvedLanguage || i18n.language
  const translation = useRef(t)
  translation.current = t
  const activeLanguage = useRef(language)
  activeLanguage.current = language
  const navigationMatches = !location.state?.event || location.state.event.slug === slug
  const rawInitialEvent = navigationMatches ? location.state?.event || null : null
  const initialClassified = rawInitialEvent ? classifyEventResponse(rawInitialEvent) : null
  const initialEvent = initialClassified && initialClassified.kind !== 'malformed' ? initialClassified.data : null
  const [event, setEvent] = useState(initialEvent)
  const [confirmedPartnerEvent, setConfirmedPartnerEvent] = useState(() => getConfirmedApiEventIdentity(slug))
  const confirmedPartnerEventRef = useRef(confirmedPartnerEvent)
  confirmedPartnerEventRef.current = confirmedPartnerEvent
  const [identitySettledForSlug, setIdentitySettledForSlug] = useState(() => (confirmedPartnerEvent ? slug : null))
  const pendingIdentityRef = useRef(null)
  const updateConfirmedPartnerEvent = useCallback(apiEvent => {
    const confirmed = confirmApiEventIdentity(apiEvent)
    if (!confirmed) return null
    confirmedPartnerEventRef.current = confirmed
    setConfirmedPartnerEvent(confirmed)
    setIdentitySettledForSlug(slug)
    return confirmed
  }, [slug])
  const contentLanguage = useContentLanguage()
  const contentLanguageRef = useRef(contentLanguage)
  contentLanguageRef.current = contentLanguage
  const appliedLanguageRef = useRef(contentLanguage)
  const pendingLanguageRequestRef = useRef(null)
  const failedLanguageRef = useRef(null)
  const [loading, setLoading] = useState(!navigationMatches || !initialEvent)
  const [selectionRejectedFor, setSelectionRejectedFor] = useState(null)
  // Keep this checkout selection stable while a lazy confirmation route is loading.
  const [lineItems] = useState(() => navigationMatches ? location.state?.lineItems || null : null)
  const [catalogSelections, setCatalogSelections] = useState(() => navigationMatches ? location.state?.catalogSelections || {} : {})
  const catalogSelectionsRef = useRef(catalogSelections)
  catalogSelectionsRef.current = catalogSelections
  const [hasInitialCatalogSelection] = useState(() => Boolean(navigationMatches && location.state?.catalogSelections && Object.values(location.state.catalogSelections).some(v => v?.quantity > 0)))
  const waitlistOfferToken = location.state?.waitlistOfferToken || null
  const waitlistOffer = waitlistOfferToken ? location.state?.waitlistOffer || null : null
  const seatHoldToken = location.state?.seatHoldToken || null
  const seatHoldExpiresAt = location.state?.seatHoldExpiresAt || null
  const selectedSeats = location.state?.selectedSeats || EMPTY_SEATS
  const liveMoneyProof = location.state?.liveMoneyProof === true
  // A code from the event page link (?code=) is applied once the summary is
  // ready; it also loads hidden ticket types the code unlocked, so a reload
  // keeps the selection. A partner's ?ref= rides along independently.
  const carriedCode = (new URLSearchParams(location.search).get('code') || '').trim().toUpperCase().slice(0, MAX_LOOKUP_CODE_LENGTH)
  const lineItemsKey = selectionSignature(lineItems)
  currentRoute.current = {
    slug,
    pathname: location.pathname,
    search: location.search,
    locationKey: location.key,
    buyerId,
    liveMoneyProof,
    carriedCode,
    lineItemsKey,
  }
  useLayoutEffect(() => {
    const state = lifecycle.current
    state.active = true
    state.generation += 1
    state.buyerId = buyerId
    activeSubmitRef.current += 1
    return () => {
      state.active = false
      state.generation += 1
      activeSubmitRef.current += 1
    }
  }, [buyerId, slug, location.pathname, location.search, location.key, liveMoneyProof, carriedCode, lineItemsKey])
  const captureContext = useCallback(() => ({
    ...currentRoute.current, generation: lifecycle.current.generation,
  }), [])
  const contextCurrent = useCallback(context => lifecycle.current.active
    && lifecycle.current.generation === context.generation && lifecycle.current.buyerId === context.buyerId
    && checkoutBuyerIdentity() === context.buyerId
    && currentRoute.current.slug === context.slug && currentRoute.current.pathname === context.pathname
    && currentRoute.current.search === context.search
    && currentRoute.current.locationKey === context.locationKey
    && currentRoute.current.liveMoneyProof === context.liveMoneyProof
    && currentRoute.current.carriedCode === context.carriedCode
    && currentRoute.current.lineItemsKey === context.lineItemsKey, [])
  const checkoutPartnerTarget = {
    slug: confirmedPartnerEvent?.slug || slug,
    eventId: confirmedPartnerEvent?.eventId ?? null,
    previousSlugs: confirmedPartnerEvent?.previousSlugs ?? null,
    redirectedFrom: confirmedPartnerEvent?.redirectedFrom ?? null,
  }
  const checkoutPartnerTargetRef = useRef(checkoutPartnerTarget)
  checkoutPartnerTargetRef.current = checkoutPartnerTarget
  const {
    validation: activeRefValidation,
    handoff: activeRefHandoff,
    getLatestValidation: getLatestRefValidation,
    getActiveHandoff: getActiveRefHandoff,
    ensureValidation: ensureRefValidation,
  } = usePartnerRefValidation({
    search: location.search,
    routeSlug: slug,
    eventSlug: checkoutPartnerTarget.slug,
    eventId: checkoutPartnerTarget.eventId,
    previousSlugs: checkoutPartnerTarget.previousSlugs,
    redirectedFrom: checkoutPartnerTarget.redirectedFrom,
    carried: location.state?.partnerRefCarry,
    handoff: location.state?.partnerRefHandoff,
    enabled: Boolean(event) && identitySettledForSlug === slug,
    apiClient,
  })
  const returnToWaitingRoom = useCallback(selection => {
    clearWaitingRoomAdmission(slug)
    const target = checkoutPartnerTargetRef.current
    const { ref, dropInvalidRef, carry } = resolvePartnerNavigation(
      location.search,
      target,
      getLatestRefValidation(),
      { eventId: target.eventId, carried: location.state?.partnerRefCarry, handoff: location.state?.partnerRefHandoff },
    )
    const nextHandoff = !carry && !dropInvalidRef && ref
      ? getActiveRefHandoff(target, ref)
      : null
    const nextSearch = waitingRoomCarrySearch(location.search, { ref, dropInvalidRef })
    const nextState = { ...location.state, lineItems: selection, catalogSelections: catalogSelectionsRef.current }
    if (carry) {
      nextState.partnerRefCarry = carry
      delete nextState.partnerRefHandoff
    } else {
      delete nextState.partnerRefCarry
      if (nextHandoff) nextState.partnerRefHandoff = nextHandoff
      else delete nextState.partnerRefHandoff
    }
    navigate(`${waitingRoomPath(slug)}${nextSearch}`, {
      replace: true, state: nextState,
    })
  }, [slug, location.search, location.state, navigate, getLatestRefValidation, getActiveRefHandoff])
  const { ref: eventPathRef, dropInvalidRef: eventPathDropInvalidRef, carry: eventPathCarry } = resolvePartnerNavigation(
    location.search,
    checkoutPartnerTarget,
    activeRefValidation,
    { eventId: checkoutPartnerTarget.eventId, carried: location.state?.partnerRefCarry, handoff: location.state?.partnerRefHandoff },
  )
  const eventPathHandoff = !eventPathCarry && !eventPathDropInvalidRef && eventPathRef
    ? activeRefHandoff
    : null
  const eventPath = `/events/${slug}${checkoutCarrySearch({ code: carriedCode, ref: eventPathRef })}`
  const eventPathState = {
    ...(location.state?.browseFrom ? { browseFrom: location.state.browseFrom } : {}),
    ...(eventPathCarry
      ? { partnerRefCarry: eventPathCarry }
      : eventPathHandoff
        ? { partnerRefHandoff: eventPathHandoff }
        : {}),
  }
  const eventPathNavOptionsRef = useRef({ replace: true })
  eventPathNavOptionsRef.current = Object.keys(eventPathState).length > 0
    ? { replace: true, state: eventPathState }
    : { replace: true }
  const reselectPath = waitlistOfferToken
    ? `${eventPath}${eventPath.includes('?') ? '&' : '?'}waitlist_offer=${encodeURIComponent(waitlistOfferToken)}`
    : eventPath
  // Read at conflict time by the event-sync callbacks, which must stay stable.
  const conflictRouteRef = useRef(null)
  conflictRouteRef.current = {
    search: location.search,
    state: location.state,
    carriedCode,
    waitlistOfferToken,
    getLatestRefValidation,
    getActiveRefHandoff,
  }
  const seededEventId = useRef(initialEvent?.id ?? null)
  const eventSyncRef = useRef({
    appliedSeq: 0,
    latestIssuedSeq: 0,
    needsFreshSeq: 0,
    verified: false,
    inFlight: null,
  })
  const trustedRestrictedRef = useRef(extractTrustedRestrictedSnapshot(initialEvent))
  const [ageRefreshVersion, setAgeRefreshVersion] = useState(0)
  const eventRef = useRef(event)
  eventRef.current = event
  const orderDataRef = useRef(null)
  const stepRef = useRef('info')
  const beginEventRequest = useCallback((context, language = contentLanguageRef.current) => {
    const sync = eventSyncRef.current
    sync.inFlight?.supersede()
    sync.inFlight = null
    sync.latestIssuedSeq += 1
    return { seq: sync.latestIssuedSeq, context, language }
  }, [])
  const invalidateEventSync = useCallback(({ clearVerified = true } = {}) => {
    const sync = eventSyncRef.current
    sync.inFlight?.supersede()
    sync.inFlight = null
    sync.latestIssuedSeq += 1
    sync.needsFreshSeq = 0
    if (clearVerified) sync.verified = false
  }, [])
  const trackInFlightRequest = useCallback((promise) => {
    const sync = eventSyncRef.current
    let supersede
    // A submit that was awaiting this request can move on as soon as a newer
    // request takes ownership, even if the older network request has stalled.
    const superseded = new Promise(resolve => { supersede = () => resolve({ status: 'stale' }) })
    const pending = {
      supersede,
      promise: Promise.race([promise, superseded]).finally(() => {
        if (sync.inFlight === pending) sync.inFlight = null
      }),
    }
    sync.inFlight = pending
    return pending.promise
  }, [])
  const recordEventRequestFailure = useCallback((requestToken) => {
    if (!requestToken || !contextCurrent(requestToken.context)) return
    const sync = eventSyncRef.current
    if (requestToken.seq !== sync.latestIssuedSeq || requestToken.seq <= sync.appliedSeq) return
    sync.needsFreshSeq = Math.max(sync.needsFreshSeq, requestToken.seq)
    sync.verified = false
  }, [contextCurrent])
  const cancelEventRequest = useCallback(requestToken => {
    const sync = eventSyncRef.current
    if (requestToken.seq !== sync.latestIssuedSeq || !sync.inFlight) return
    // Wake submit even if a cancelled effect's network request never settles.
    sync.inFlight.supersede()
    sync.inFlight = null
    recordEventRequestFailure(requestToken)
  }, [recordEventRequestFailure])
  const isEventSyncCurrent = useCallback(() => {
    const sync = eventSyncRef.current
    return sync.verified
      && sync.appliedSeq >= sync.latestIssuedSeq
      && sync.appliedSeq >= sync.needsFreshSeq
      && !sync.inFlight
      && appliedLanguageRef.current === contentLanguageRef.current
  }, [])
  const visitContextKey = [slug, location.pathname, location.search, location.key, buyerId ?? '', liveMoneyProof ? '1' : '0', carriedCode, lineItemsKey].join('|')
  const prevVisitContextKey = useRef(visitContextKey)
  useLayoutEffect(() => {
    if (prevVisitContextKey.current === visitContextKey) return
    prevVisitContextKey.current = visitContextKey
    pendingLanguageRequestRef.current = null
    failedLanguageRef.current = null
    appliedLanguageRef.current = contentLanguageRef.current
    invalidateEventSync({ clearVerified: true })
    trustedRestrictedRef.current = extractTrustedRestrictedSnapshot(eventRef.current)
  }, [visitContextKey, invalidateEventSync])
  const autoCode = useRef(carriedCode)
  const validateCode = useRef(null)
  validateCode.current = null
  const [error, setError] = useState(null)
  const [configError, setConfigError] = useState(null)
  const [config, setConfig] = useState(null)
  const [configAttempt, setConfigAttempt] = useState(0)

  // Buyer form
  const [buyerName, setBuyerName] = useState('')
  const [buyerEmail, setBuyerEmail] = useState('')
  const [buyerPhone, setBuyerPhone] = useState('')
  const [termsAccepted, setTermsAccepted] = useState(false)
  const [platformOptIn, setPlatformOptIn] = useState(false)
  const [marketingOptIn, setMarketingOptIn] = useState(false)
  const [registrationAnswers, setRegistrationAnswers] = useState({})
  const [attendees, setAttendees] = useState({})
  const [waiverEntries, setWaiverEntries] = useState({})
  const [formErrors, setFormErrors] = useState({})
  const [submitting, setSubmitting] = useState(false)
  const [postingOrder, setPostingOrder] = useState(false)
  const [retryingBusy, setRetryingBusy] = useState(false)
  const busyStatus = <p role="status" className={retryingBusy ? 'my-3 text-sm text-neutral-700' : 'sr-only'}>
    {retryingBusy ? t('buyer.Checkout.busyRetrying') : ''}
  </p>
  const [submitError, setSubmitError] = useState(null)
  const [pricingConflict, setPricingConflict] = useState(null)
  const pricingConflictLatestRef = useRef(null)
  const updatePricingConflict = useCallback(conflict => {
    pricingConflictLatestRef.current = conflict
    setPricingConflict(conflict)
  }, [])
  const pricingConflictRef = useRef(null)
  useEffect(() => {
    if (pricingConflict) pricingConflictRef.current?.focus()
  }, [pricingConflict])
  const [cancelledCleanupRequired, setCancelledCleanupRequired] = useState(false)
  const [canStartNewCheckout, setCanStartNewCheckout] = useState(false)
  const [checkoutNeedsRecovery, setCheckoutNeedsRecovery] = useState(false)
  const [recoveryVersion, setRecoveryVersion] = useState(0)

  // Promo code (HP-7)
  const [promoInput, setPromoInput] = useState('')
  const [promoLoading, setPromoLoading] = useState(false)
  const [promoData, setPromoData] = useState(null)
  const promoDataLatestRef = useRef(null)
  const updatePromoData = useCallback(promo => {
    promoDataLatestRef.current = promo
    setPromoData(promo)
  }, [])
  const [promoError, setPromoError] = useState(null)
  // A code carried from the event page is checked before the order can be
  // placed: 'pending' while that check runs, 'failed' when it could not run.
  const [carriedCheck, setCarriedCheck] = useState(null)
  const [showPromo, setShowPromo] = useState(false)

  // Stripe
  const [clientSecret, setClientSecret] = useState(null)
  const [stripePublishableKey, setStripePublishableKey] = useState(null)
  const [stripeAccount, setStripeAccount] = useState(null)
  const [recovering, setRecovering] = useState(false)
  useLayoutEffect(() => {
    setSubmitting(false)
    setPostingOrder(false)
    setRetryingBusy(false)
    setRecovering(false)
  }, [buyerId, slug, location.pathname, location.search, location.key, liveMoneyProof, carriedCode, lineItemsKey])
  const [orderId, setOrderId] = useState(null)
  const [orderData, setOrderData] = useState(null)
  orderDataRef.current = orderData
  const refreshEventUrl = eventRequestUrl(slug, liveMoneyProof, carriedCode)
  const applyEventAndPricing = useCallback((nextEvent) => {
    setEvent(nextEvent)
    const current = pricingConflictLatestRef.current
    const conflictTime = Date.parse(current?.pricing_as_of || current?.server_now || current?.recorded_at || '')
    const nextPricingTime = Date.parse(nextEvent?.pricing_as_of || '')
    if (!Number.isFinite(conflictTime) || !Number.isFinite(nextPricingTime)) return
    if (nextPricingTime > conflictTime) {
      const currentPromo = promoDataLatestRef.current
      if (currentPromo && currentPromo === current.promoData && Number.isSafeInteger(current.discount_cents)) {
        updatePromoData({ ...currentPromo, discount_cents: current.discount_cents })
      }
      updatePricingConflict(null)
    }
  }, [updatePricingConflict, updatePromoData])

  const [checkoutRecovered, setCheckoutRecovered] = useState(false)
  const [step, setStep] = useState('info')
  stepRef.current = step
  const [secondsRemaining, setSecondsRemaining] = useState(null)

  const applyValidatedEventResponse = useCallback((rawData, requestToken, { allowConflictRedirect = true } = {}) => {
    if (!requestToken || !contextCurrent(requestToken.context) || getActiveCheckout(slug) || getCheckoutAttempt(slug)
      || orderDataRef.current || stepRef.current !== 'info') {
      return { status: 'ignored' }
    }
    const sync = eventSyncRef.current
    if (requestToken.seq !== sync.latestIssuedSeq) {
      return { status: 'stale' }
    }
    const classified = classifyEventResponse(rawData)
    if (classified.kind === 'malformed') {
      recordEventRequestFailure(requestToken)
      return { status: 'malformed' }
    }
    const freshEvent = classified.data
    // Every API event read confirms partner identity before any conflict
    // decision, so a reassigned slug (new event id) or new aliases are known
    // to the partner target and the identity gate even when the read redirects.
    const confirmedFresh = freshEvent.slug === slug || freshEvent.redirected_from === slug
      ? updateConfirmedPartnerEvent(freshEvent)
      : null
    const idConflict = seededEventId.current != null && freshEvent.id != null
      && String(freshEvent.id) !== String(seededEventId.current)
    const activeCatalogSelections = catalogSelectionsRef.current
    const catalogOnly = lineItems?.length === 0 && hasInitialCatalogSelection
    const selectionValid = catalogOnly
      ? hasCatalogSelection(freshEvent, activeCatalogSelections)
      : selectionMatchesEvent(freshEvent, lineItems, slug, activeCatalogSelections)
    if (freshEvent.slug !== slug || idConflict || !selectionValid) {
      if (!allowConflictRedirect) {
        recordEventRequestFailure(requestToken)
        return { status: 'needs_reselection' }
      }
      let conflictPath = reselectPath
      let conflictOptions = eventPathNavOptionsRef.current
      if (confirmedFresh) {
        // Resolve the partner carry against the event the API just confirmed,
        // not the identity this render still holds.
        const target = {
          slug: confirmedFresh.slug || slug,
          eventId: confirmedFresh.eventId,
          previousSlugs: confirmedFresh.previousSlugs ?? null,
          redirectedFrom: confirmedFresh.redirectedFrom ?? null,
        }
        const route = conflictRouteRef.current
        const partnerNav = resolvePartnerNavigation(
          route.search,
          target,
          route.getLatestRefValidation(),
          { eventId: confirmedFresh.eventId, carried: route.state?.partnerRefCarry, handoff: route.state?.partnerRefHandoff },
        )
        const partnerHandoff = !partnerNav.carry && !partnerNav.dropInvalidRef && partnerNav.ref
          ? route.getActiveRefHandoff(target, partnerNav.ref)
          : null
        const confirmedEventPath = `/events/${slug}${checkoutCarrySearch({ code: route.carriedCode, ref: partnerNav.ref })}`
        conflictPath = route.waitlistOfferToken
          ? `${confirmedEventPath}${confirmedEventPath.includes('?') ? '&' : '?'}waitlist_offer=${encodeURIComponent(route.waitlistOfferToken)}`
          : confirmedEventPath
        const conflictState = {
          ...(route.state?.browseFrom ? { browseFrom: route.state.browseFrom } : {}),
          ...(partnerNav.carry
            ? { partnerRefCarry: partnerNav.carry }
            : partnerHandoff
              ? { partnerRefHandoff: partnerHandoff }
              : {}),
        }
        conflictOptions = Object.keys(conflictState).length > 0 ? { replace: true, state: conflictState } : { replace: true }
      }
      navigate(conflictPath, conflictOptions)
      return { status: 'conflict' }
    }

    let nextEvent = freshEvent
    if (classified.kind === 'modern') {
      trustedRestrictedRef.current = extractTrustedRestrictedSnapshot(freshEvent)
    } else {
      const trusted = trustedRestrictedRef.current || extractTrustedRestrictedSnapshot(eventRef.current)
      if (trusted && sameEventIdentity(trusted, freshEvent)) {
        nextEvent = { ...freshEvent, age_disclosure: trusted.age_disclosure }
      }
    }

    const prevScopeKey = ageScopeKey(selectedAgeEntries(eventRef.current, lineItems))
    const nextEntries = selectedAgeEntries(nextEvent, lineItems)
    const nextScopeKey = ageScopeKey(nextEntries)
    seededEventId.current = nextEvent.id ?? seededEventId.current
    sync.appliedSeq = requestToken.seq
    sync.verified = true
    appliedLanguageRef.current = requestToken.language || contentLanguageRef.current
    if (failedLanguageRef.current?.language === appliedLanguageRef.current) {
      failedLanguageRef.current = null
    }
    eventRef.current = nextEvent
    applyEventAndPricing(nextEvent)
    if (!prevScopeKey && nextScopeKey) {
      setAgeRefreshNotice(translation.current('ageDisclosure.newlyRequiredRefreshNotice'))
    }
    return { status: 'ok', event: nextEvent, entries: nextEntries, scopeKey: nextScopeKey }
  }, [slug, lineItems, hasInitialCatalogSelection, navigate, reselectPath, contextCurrent, applyEventAndPricing, recordEventRequestFailure, updateConfirmedPartnerEvent])

  const startPricingRefresh = useCallback(() => {
    if (eventSyncRef.current.inFlight || stepRef.current !== 'info' || getCheckoutAttempt(slug) || getActiveCheckout(slug)) return false
    const token = beginEventRequest(captureContext())
    let settle
    const promise = new Promise((resolve) => { settle = resolve })
    token.settled = false
    token.settle = (result) => {
      if (token.settled) return
      token.settled = true
      settle(result)
    }
    trackInFlightRequest(promise)
    return token
  }, [slug, beginEventRequest, captureContext, trackInFlightRequest])
  const handleScheduleRefresh = useCallback((nextEvent, requestToken) => {
    const token = requestToken || beginEventRequest(captureContext())
    const result = applyValidatedEventResponse(nextEvent, token, { allowConflictRedirect: false })
    token.settle?.(result)
    return result.status === 'ok'
  }, [applyValidatedEventResponse, beginEventRequest, captureContext])
  const endPricingRefresh = useCallback((requestToken, outcome) => {
    if (!requestToken || requestToken.settled) return
    if (outcome === 'aborted') {
      cancelEventRequest(requestToken)
    } else if (outcome === 'error' || outcome === 'mismatched') {
      recordEventRequestFailure(requestToken)
    }
    requestToken.settle?.({ status: outcome })
  }, [cancelEventRequest, recordEventRequestFailure])
  usePricingScheduleRefresh(
    event,
    !orderData && !postingOrder && !recovering ? refreshEventUrl : null,
    handleScheduleRefresh,
    { onRequestStart: startPricingRefresh, onRequestEnd: endPricingRefresh }
  )

  const hasEvent = Boolean(event)
  useEffect(() => {
    if (!hasEvent || appliedLanguageRef.current === contentLanguage) return undefined
    if (!eventRef.current || orderDataRef.current || stepRef.current !== 'info') return undefined
    if (getActiveCheckout(slug) || getCheckoutAttempt(slug)) return undefined
    if (pendingLanguageRequestRef.current?.language === contentLanguage
      && pendingLanguageRequestRef.current?.visitKey === visitContextKey) {
      return undefined
    }
    if (failedLanguageRef.current?.language === contentLanguage
      && failedLanguageRef.current?.visitKey === visitContextKey) {
      return undefined
    }
    let active = true
    const context = captureContext()
    const requestToken = beginEventRequest(context, contentLanguage)
    pendingLanguageRequestRef.current = { language: contentLanguage, visitKey: visitContextKey, seq: requestToken.seq }
    const request = apiClient.get(`/events/${slug}`, { params: eventRequestParams(liveMoneyProof, carriedCode) })
      .then(response => {
        if (!active) return { status: 'ignored' }
        const result = applyValidatedEventResponse(response.data, requestToken, { allowConflictRedirect: true })
        if (result.status === 'malformed') {
          failedLanguageRef.current = { language: contentLanguage, visitKey: visitContextKey }
        }
        return result
      })
      .catch(() => {
        if (active && contextCurrent(requestToken.context) && requestToken.seq === eventSyncRef.current.latestIssuedSeq) {
          failedLanguageRef.current = { language: contentLanguage, visitKey: visitContextKey }
          recordEventRequestFailure(requestToken)
        }
        return { status: 'error' }
      })
      .finally(() => {
        if (pendingLanguageRequestRef.current?.seq === requestToken.seq) {
          pendingLanguageRequestRef.current = null
        }
      })
    trackInFlightRequest(request)
    return () => {
      active = false
      cancelEventRequest(requestToken)
      if (pendingLanguageRequestRef.current?.seq === requestToken.seq) {
        pendingLanguageRequestRef.current = null
      }
    }
  }, [hasEvent, contentLanguage, slug, liveMoneyProof, carriedCode, visitContextKey, captureContext, contextCurrent, beginEventRequest, applyValidatedEventResponse, recordEventRequestFailure, trackInFlightRequest, cancelEventRequest])

  useEffect(() => {
    if (!autoCode.current || !validateCode.current || orderData || step !== 'info' || !lineItems?.length) return
    const code = autoCode.current
    autoCode.current = null
    setShowPromo(true)
    setPromoInput(code)
    setCarriedCheck({ code, status: 'pending' })
    validateCode.current(code, { carried: true })
    // validateCode is refreshed on every render that reaches the order summary.
  }, [event, lineItems, config, orderData, step, loading])

  useEffect(() => {
    if (!location.pathname.startsWith('/checkout/')) return undefined
    const context = captureContext()
    if (!checkoutBuyerMatches(slug)) {
      setError(translation.current('buyer.Checkout.returnToTheAccountThatStartedThisSaved'))
      setLoading(false)
      return undefined
    }
    const resumeId = new URLSearchParams(location.search).get('resume')
    let expectedActiveId = getActiveCheckout(slug)
    const activeOrderId = /^\d+$/.test(resumeId || '') ? resumeId : expectedActiveId
    const attempt = getCheckoutAttempt(slug)
    if (!activeOrderId && !attempt) return undefined
    if (attempt && !checkoutAttemptCurrent(slug, attempt.payload.checkout_key, context.buyerId)) {
      setError(translation.current('buyer.Checkout.returnToTheAccountThatStartedThisSaved'))
      setLoading(false)
      return undefined
    }
    if (expectedActiveId && activeOrderId !== expectedActiveId) {
      setError(translation.current('buyer.Checkout.anotherSavedCheckoutIsActiveRecoverItBefore'))
      setLoading(false)
      return undefined
    }
    let cancelled = false
    let pendingAttemptKey = !activeOrderId ? attempt?.payload.checkout_key : null
    const current = () => !cancelled && contextCurrent(context)
      && getActiveCheckout(slug) === expectedActiveId
      && (pendingAttemptKey ? checkoutAttemptCurrent(slug, pendingAttemptKey, context.buyerId) : !getCheckoutAttempt(slug))
    setRecovering(true)
    const recover = async () => {
      if (!current()) return
      let id = activeOrderId
      if (!id) {
        let response
        try {
          response = await retryCheckoutBusy(() => apiClient.post('/orders', attempt.payload), { current, onRetry: setRetryingBusy })
        } catch (err) {
          if (current() && checkoutDefinitelyRejected(err)
            && clearCheckoutAttempt(slug, pendingAttemptKey, context.buyerId)) {
            pendingAttemptKey = null
            if (waitingRoomRequired(err)) {
              returnToWaitingRoom(attempt.payload.line_items)
              return
            }
            if (err.response?.data?.code === TICKET_SELECTION_UNAVAILABLE) {
              setSelectionRejectedFor(context.locationKey)
              setLoading(false)
              return
            }
            rejectionContext.current = context
            setCanStartNewCheckout(true)
          }
          throw err
        }
        if (!current()) return
        id = response.data.id
        if (!recordCheckoutOutcome(slug, pendingAttemptKey, context.buyerId, response.data)) {
          if (current()) throw new Error('Checkout outcome is not confirmed')
          return
        }
        clearWaitingRoomAdmission(slug)
        expectedActiveId = String(id)
        pendingAttemptKey = null
      }
      if (!current()) return
      // A legacy cache entry is not proof that the signed-in buyer owns it.
      // Automatic recovery must first pass the server's actual user check.
      const headers = context.buyerId && !activeCheckoutBuyerBound(slug) && !resumeId ? {} : orderAccessHeaders(id)
      const response = await apiClient.post(`/orders/${id}/payment_resume`, {}, { headers })
      if (!current()) return
      const order = response.data
      if (!order.client_secret) {
        navigate(`/orders/${id}/confirmation`, { replace: true })
        return
      }
      saveActiveCheckout(slug, id)
      expectedActiveId = String(id)
      paymentContext.current = { ...context, orderId: String(id) }
      invalidateEventSync({ clearVerified: false })
      if (order.event) updateConfirmedPartnerEvent(order.event)
      setEvent(order.event)
      setOrderData(order)
      setCheckoutRecovered(true)
      setOrderId(id)
      setClientSecret(order.client_secret)
      setStripePublishableKey(order.stripe_publishable_key)
      setStripeAccount(order.stripe_account || null)
      setStep('payment')
      setLoading(false)
    }
    recover().catch(err => {
      if (current()) {
        setError(isCheckoutBusy(err) ? translation.current('buyer.Checkout.busyTryAgain')
          : buyerApiErrorMessage(err, translation.current('buyer.Checkout.weCouldNotRestoreYourCheckoutRetryThis'), translation.current, { language: activeLanguage.current }))
        setLoading(false)
      }
    }).finally(() => { if (!cancelled && contextCurrent(context)) setRecovering(false) })
    return () => { cancelled = true }
  }, [navigate, slug, location.pathname, location.search, location.key, recoveryVersion, captureContext, contextCurrent, returnToWaitingRoom, invalidateEventSync, updateConfirmedPartnerEvent])

  const retrySavedCheckout = () => {
    setError(null)
    setSubmitError(null)
    setCheckoutNeedsRecovery(false)
    setRecoveryVersion(previous => previous + 1)
  }

  const startNewCheckout = () => {
    // The action is available only after a definitive no-order response.
    if (!canStartNewCheckout || !rejectionContext.current || !contextCurrent(rejectionContext.current)
      || !checkoutBuyerMatches(slug) || getActiveCheckout(slug) || getCheckoutAttempt(slug)) return
    setCanStartNewCheckout(false)
    setError(null)
    setSubmitError(null)
    // Re-select against current inventory and load fresh buyer terms/config.
    navigate(eventPath, eventPathNavOptionsRef.current)
  }

  useEffect(() => {
    let active = true
    apiClient.get('/config')
      .then(res => { if (active) setConfig(res.data) })
      .catch((err) => {
        console.error('Failed to load payment config:', err)
        if (active) setConfigError(translation.current('buyer.Checkout.unableToLoadPaymentConfigurationPleaseTryAgain'))
      })
    return () => { active = false }
  }, [configAttempt])
  const retryConfig = () => {
    setConfigError(null)
    setConfig(null)
    setConfigAttempt(attempt => attempt + 1)
  }

  const confirmedEventIdMismatch = Boolean(
    confirmedPartnerEvent?.eventId != null
    && event?.id != null
    && String(confirmedPartnerEvent.eventId) !== String(event.id),
  )

  useEffect(() => {
    if (!location.pathname.startsWith('/checkout/') || cancelledCleanupRequired) return
    // Recovery owns any earlier outcome, even a legacy attempt created with a
    // mismatched navigation snapshot. Never replace its original payload/key.
    if (getActiveCheckout(slug) || getCheckoutAttempt(slug) || new URLSearchParams(location.search).has('resume')
      || canStartNewCheckout || checkoutNeedsRecovery) return
    if (!lineItems || (lineItems.length === 0 && !hasInitialCatalogSelection)) {
      const activeOrderId = getActiveCheckout(slug)
      if (checkoutBuyerMatches(slug) && !activeOrderId && !getCheckoutAttempt(slug) && !new URLSearchParams(location.search).has('resume')) navigate(eventPath, eventPathNavOptionsRef.current)
      return
    }
    if (confirmedEventIdMismatch) {
      navigate(reselectPath, eventPathNavOptionsRef.current)
      return
    }
    if (event && !selectionMatchesEvent(event, lineItems, slug, catalogSelections) && !(lineItems.length === 0 && hasInitialCatalogSelection)) {
      navigate(eventPath, eventPathNavOptionsRef.current)
      return
    }
    if (!event) {
      let active = true
      const context = captureContext()
      const requestToken = beginEventRequest(context)
      const current = () => active && contextCurrent(context)
      setLoading(true)
      const request = apiClient.get(`/events/${slug}`, { params: eventRequestParams(liveMoneyProof, carriedCode) })
        .then(res => {
          if (!current()) return { status: 'ignored' }
          const result = applyValidatedEventResponse(res.data, requestToken, { allowConflictRedirect: true })
          if (result.status === 'ok') {
            setLoading(false)
          } else if (result.status === 'malformed') {
            setError(translation.current('buyer.Checkout.unableToLoadEventDetails'))
            setLoading(false)
          }
          return result
        })
        .catch(() => {
          if (current()) {
            recordEventRequestFailure(requestToken)
            setError(translation.current('buyer.Checkout.unableToLoadEventDetails'))
            setLoading(false)
          }
          return { status: 'error' }
        })
      trackInFlightRequest(request)
      return () => {
        active = false
        cancelEventRequest(requestToken)
      }
    }
  }, [slug, event, lineItems, hasInitialCatalogSelection, catalogSelections, navigate, liveMoneyProof, carriedCode, eventPath, reselectPath, confirmedEventIdMismatch, location.pathname, location.search, location.key, recoveryVersion,
    canStartNewCheckout, checkoutNeedsRecovery, cancelledCleanupRequired, captureContext, contextCurrent, beginEventRequest, applyValidatedEventResponse, recordEventRequestFailure, trackInFlightRequest, cancelEventRequest])

  // Seeded carts recheck on arrival and after the server rejects stale age evidence.
  useEffect(() => {
    if (!location.pathname.startsWith('/checkout/') || cancelledCleanupRequired) return undefined
    if (getActiveCheckout(slug) || getCheckoutAttempt(slug) || new URLSearchParams(location.search).has('resume')
      || canStartNewCheckout || checkoutNeedsRecovery || orderDataRef.current || stepRef.current !== 'info') return undefined
    const seeded = eventRef.current
    const sync = eventSyncRef.current
    if (!seeded || !lineItems?.length || sync.verified || sync.inFlight) return undefined
    if (snapshotMissingFeeData(seeded, lineItems, { waitlistOffer, seats: selectedSeats })) return undefined
    let active = true
    const context = captureContext()
    const requestToken = beginEventRequest(context)
    const request = apiClient.get(eventRequestUrl(slug, liveMoneyProof, carriedCode))
      .then(res => {
        if (!active) return { status: 'ignored' }
        return applyValidatedEventResponse(res.data, requestToken, { allowConflictRedirect: true })
      })
      .catch(() => {
        if (active) recordEventRequestFailure(requestToken)
        return { status: 'error' }
      })
    trackInFlightRequest(request)
    return () => {
      active = false
      cancelEventRequest(requestToken)
    }
  }, [slug, lineItems, liveMoneyProof, carriedCode, location.pathname, location.search, location.key, recoveryVersion, ageRefreshVersion,
    canStartNewCheckout, checkoutNeedsRecovery, cancelledCleanupRequired, waitlistOffer, selectedSeats, captureContext, beginEventRequest, applyValidatedEventResponse, recordEventRequestFailure, trackInFlightRequest, cancelEventRequest])

  // Confirm API event identity and exact-case historical aliases before using
  // partner attribution on direct checkout with staged route selection state.
  useEffect(() => {
    if (!location.pathname.startsWith('/checkout/')) return undefined
    // Without a loaded event there is nothing to attribute yet. Wait for the
    // event read to confirm identity instead of settling on an unconfirmed one.
    if (!event && !orderData && !getActiveCheckout(slug) && !getCheckoutAttempt(slug) && !confirmedPartnerEventRef.current) return undefined
    if (confirmedPartnerEventRef.current || !event || orderData || getActiveCheckout(slug) || getCheckoutAttempt(slug)) {
      setIdentitySettledForSlug(slug)
      return undefined
    }
    const needsLookup = Boolean(
      parsePromoterRef(location.search)
      || location.state?.partnerRefCarry
      || location.state?.partnerRefHandoff
      || hasAnyFreshPromoterRef(),
    )
    if (!needsLookup) {
      setIdentitySettledForSlug(slug)
      return undefined
    }
    let active = true
    const context = captureContext()
    const current = () => active && contextCurrent(context)
    const lookupIdentity = () => apiClient.get(`/events/${slug}`, { params: eventRequestParams(liveMoneyProof, carriedCode) })
      .then(res => {
        const data = res?.data
        if (!data || data.id == null || (data.slug !== slug && data.redirected_from !== slug)) return null
        const confirmed = confirmApiEventIdentity(data)
        if (current() && confirmed) {
          confirmedPartnerEventRef.current = confirmed
          setConfirmedPartnerEvent(confirmed)
        }
        return confirmed
      })
    // A seeded-cart recheck already in flight reads the same event and confirms
    // identity when it applies; reuse it and only look up again if it did not.
    const syncPending = eventSyncRef.current.inFlight
    const promise = (syncPending
      ? syncPending.promise.catch(() => null).then(() => confirmedPartnerEventRef.current || lookupIdentity())
      : lookupIdentity())
      .catch(() => null)
      .finally(() => {
        if (pendingIdentityRef.current?.promise === promise) pendingIdentityRef.current = null
        if (current()) setIdentitySettledForSlug(slug)
      })
    pendingIdentityRef.current = { slug, promise }
    return () => {
      active = false
      if (pendingIdentityRef.current?.promise === promise) pendingIdentityRef.current = null
    }
  }, [slug, event, orderData, location.pathname, location.search, location.key, location.state?.partnerRefCarry, location.state?.partnerRefHandoff, liveMoneyProof, carriedCode, captureContext, contextCurrent])

  useEffect(() => {
    const expiresAt = orderData?.expires_at || seatHoldExpiresAt
    if (!expiresAt) return undefined
    // The server's remaining seconds, measured when this order arrived, give
    // the phone clock's offset, so a clock that is minutes off doesn't end the
    // hold early. Date.now keeps counting while the phone sleeps.
    const deadline = new Date(expiresAt).getTime()
    const serverSeconds = orderData?.expires_at && Number.isFinite(orderData?.expires_in_seconds)
      ? orderData.expires_in_seconds : null
    const clockOffset = serverSeconds === null ? 0 : deadline - serverSeconds * 1000 - Date.now()

    const updateCountdown = () => {
      setSecondsRemaining(Math.max(0, Math.ceil((deadline - (Date.now() + clockOffset)) / 1000)))
    }
    updateCountdown()
    const timer = window.setInterval(updateCountdown, 1000)
    return () => window.clearInterval(timer)
  }, [orderData?.expires_at, orderData?.expires_in_seconds, seatHoldExpiresAt])

  const formatPrice = (cents) => cents === 0 ? t('events.free') : formatMoneyCents(cents)
  const formatDate = (dateStr) => formatEventDate(dateStr, event?.timezone, { weekday: 'short' })

  // Promo code validation
  const handlePromoValidate = async (codeOverride, { carried = false } = {}) => {
    const code = (typeof codeOverride === 'string' ? codeOverride : promoInput).trim()
    if (!code) return

    setPromoLoading(true)
    setPromoError(null)
    if (carried) setCarriedCheck({ code, status: 'pending' })
    try {
      const res = await apiClient.post('/promo_codes/validate', {
        event_id: event.id,
        code,
        // Codes can target ticket types and discount each ticket, so the
        // server prices the selected lines itself.
        line_items: lineItems.map(item => ({ ticket_type_id: item.ticket_type_id, quantity: item.quantity })),
        subtotal_cents: subtotalCents,
        // The pre-discount all-in total lets the server refuse a code that
        // would leave less than the minimum card charge.
        total_cents: subtotalCents + catalogSubtotalCents + serviceFeeCents,
      })
      if (res.data.valid) {
        updatePromoData(res.data)
        setPromoError(null)
      } else {
        updatePromoData(null)
        setPromoError(res.data.error || t('buyer.Checkout.invalidCode'))
      }
      // Any answer settles a carried code; a refused one leaves the order undiscounted.
      setCarriedCheck(null)
    } catch {
      if (carried) setCarriedCheck({ code, status: 'failed' })
      else setPromoError(t('buyer.Checkout.couldNotValidateCode'))
    } finally {
      setPromoLoading(false)
    }
  }

  const clearPromo = () => {
    updatePromoData(null)
    setPromoInput('')
    setPromoError(null)
  }
  const continueWithoutCarriedCode = () => {
    setCarriedCheck(null)
    clearPromo()
  }

  const [acknowledgedAgeScopeKey, setAcknowledgedAgeScopeKey] = useState(null)
  const [ageRefreshNotice, setAgeRefreshNotice] = useState(null)
  const activeAgeEntries = selectedAgeEntries(event, lineItems)
  const activeAgeScopeKey = ageScopeKey(activeAgeEntries)
  const ageAcknowledged = Boolean(activeAgeScopeKey) && acknowledgedAgeScopeKey === activeAgeScopeKey
  const lastNonEmptyAgeScopeKey = useRef(activeAgeScopeKey)
  const acknowledgedAgeScopeKeyRef = useRef(acknowledgedAgeScopeKey)
  acknowledgedAgeScopeKeyRef.current = acknowledgedAgeScopeKey
  useEffect(() => {
    if (!event) return
    const previousNonEmpty = lastNonEmptyAgeScopeKey.current
    if (activeAgeScopeKey) {
      if (previousNonEmpty && previousNonEmpty !== activeAgeScopeKey) {
        setAcknowledgedAgeScopeKey(null)
        setAgeRefreshNotice(translation.current('ageDisclosure.updatedRefreshNotice'))
        setFormErrors(prev => (prev.age ? { ...prev, age: null } : prev))
      }
      lastNonEmptyAgeScopeKey.current = activeAgeScopeKey
    } else {
      setAcknowledgedAgeScopeKey(null)
      setAgeRefreshNotice(null)
      setFormErrors(prev => (prev.age ? { ...prev, age: null } : prev))
      lastNonEmptyAgeScopeKey.current = ''
    }
  }, [activeAgeScopeKey, event])

  const orderQuestions = orderQuestionsFor(event, lineItems)
  const attendeeSlots = attendeeSlotsFor(event, lineItems)
  const attendeeGrouping = attendeeSlots.map(slot => slot.valueKey).join(',')
  useEffect(() => {
    setAttendees({})
    setFormErrors(previous => Object.fromEntries(Object.entries(previous).filter(([key]) => !key.startsWith('attendee_'))))
  }, [attendeeGrouping])
  const waiverGroups = waiverSlotsFor(event, lineItems)
  const slotTitle = slot => slot.admissions > 1
    ? t('familyPass.checkoutAdmission', { name: slot.ticketType.name, pass: Math.floor(slot.index / slot.admissions) + 1, admission: slot.index % slot.admissions + 1 })
    : t('buyer.Checkout.ticketNumber', { name: slot.ticketType.name, number: slot.index + 1 })
  const resolveWaiverEntry = (waiver, slot) => {
    const stored = waiverEntries[slot.key] || {}
    const revision = waiverRevision(waiver)
    const attendee = attendees[slot.slotKey] || {}
    const mode = stored.mode || slot.defaultMode
    const participantName = stored.participant_name !== undefined
      ? stored.participant_name
      : (attendee.name || (slot.defaultMode === 'sign_now' ? buyerName : ''))
    const participantEmail = stored.participant_email !== undefined
      ? stored.participant_email
      : (attendee.email || '')
    return {
      mode,
      participant_name: participantName,
      participant_email: participantEmail,
      signed_name: stored.signed_name?.revision === revision ? stored.signed_name.value : '',
      is_minor: Boolean(stored.is_minor),
      minor_age: stored.minor_age ?? '',
      minor_date_of_birth: stored.minor_date_of_birth || '',
      guardian_name: stored.guardian_name || '',
      guardian_relationship: stored.guardian_relationship || '',
      guardian_signed_name: stored.guardian_signed_name?.revision === revision ? stored.guardian_signed_name.value : '',
      waiver,
    }
  }
  const updateWaiverEntry = (slotKey, patch) => {
    setWaiverEntries(previous => ({
      ...previous,
      [slotKey]: { ...(previous[slotKey] || {}), ...patch },
    }))
    setFormErrors(previous => {
      const next = { ...previous }
      Object.keys(patch).forEach(part => { delete next[`waiver_${slotKey}_${part}`] })
      if (patch.mode || patch.is_minor !== undefined) {
        Object.keys(next).forEach(key => {
          if (key.startsWith(`waiver_${slotKey}_`)) delete next[key]
        })
      }
      return next
    })
  }
  const updateWaiverSignature = (slot, waiver, field, value) => {
    updateWaiverEntry(slot.key, { [field]: { value, revision: waiverRevision(waiver) } })
  }
  const errorTarget = field => ({ name: 'buyerName', email: 'buyerEmail', age: 'ageAcknowledged', terms: 'termsAccepted', catalog: 'catalog-section' })[field]
    || (field.startsWith('attendee_') ? field.replaceAll('_', '-')
      : field.startsWith('waiver_') ? field.replaceAll('_', '-')
        : field.replace('question_', 'question-').replace('catalog_', 'catalog-'))
  const errorLabel = field => {
    const attendeeField = field.match(/^attendee_([^_]+_\d+)_(.+)$/)
    if (attendeeField) {
      const slot = attendeeSlots.find(candidate => candidate.key === attendeeField[1])
      const part = attendeeField[2]
      const partLabel = part === 'name' ? t('checkout.fullName') : part === 'email' ? t('checkout.emailAddress')
        : slot?.questions.find(question => `question_${question.id}` === part)?.prompt
      return slot ? `${slotTitle(slot)} · ${partLabel}` : partLabel
    }
    const waiverField = field.match(/^waiver_(\d+)_(\d+)_(\d+)_(.+)$/)
    if (waiverField) {
      const waiver = event.waivers?.find(item => String(item.id) === waiverField[1])
      const ticketType = selectedTicketType(event, waiverField[2])
      const index = Number(waiverField[3])
      const ticketLabel = ticketType ? t('buyer.Checkout.ticketNumber', { name: ticketType.name, number: index + 1 }) : ''
      return [waiver?.title, ticketLabel].filter(Boolean).join(' · ')
    }
    if (field.startsWith('question_')) return event.registration_questions?.find(question => String(question.id) === field.slice(9))?.prompt
    if (field.startsWith('waiver_')) return event.waivers?.find(waiver => String(waiver.id) === field.slice(7))?.title
    if (field.startsWith('catalog_')) return event.catalog_items?.find(item => String(item.id) === field.slice(8))?.name
    if (field === 'catalog') return t('buyer.Checkout.extrasAndSupport')
    return { name: t('checkout.fullName'), email: t('checkout.emailAddress'), age: event?.age_disclosure?.copy?.heading || t('ageDisclosure.heading'), terms: t('buyer.Checkout.termsLabel') }[field]
  }
  const updateAttendee = (slot, changes, part) => {
    setAttendees(previous => {
      const current = previous[slot.valueKey] || {}
      return { ...previous, [slot.valueKey]: { ...current, ...changes, ...(changes.answers ? { answers: { ...current.answers, ...changes.answers } } : {}) } }
    })
    setFormErrors(previous => ({ ...previous, [`attendee_${slot.key}_${part}`]: null }))
  }
  // "Use my info" copies the buyer's name (and email) onto this ticket.
  const copyBuyerInfo = slot => {
    if (!buyerName.trim()) {
      setFormErrors(previous => ({ ...previous, name: t('buyer.Checkout.nameIsRequired') }))
      document.getElementById('buyerName')?.focus()
      return
    }
    updateAttendee(slot, { name: buyerName.trim(), ...(slot.mode === 'name_and_email' ? { email: buyerEmail.trim() } : {}) }, 'name')
    if (slot.mode === 'name_and_email') setFormErrors(previous => ({ ...previous, [`attendee_${slot.key}_email`]: null }))
  }

  const validateForm = ({
    targetEvent = event,
    targetOrderQuestions = orderQuestions,
    targetAttendeeSlots = attendeeSlots,
    targetWaiverGroups = waiverGroups,
    targetCatalogSelections = catalogSelections,
    targetAgeEntries = activeAgeEntries,
    targetAgeAcknowledged = ageAcknowledged,
    targetDisplayedTotal = displayedTotal,
  } = {}) => {
    const errors = {}
    if (!buyerName.trim()) errors.name = t('buyer.Checkout.nameIsRequired')
    if (!buyerEmail.trim()) errors.email = t('buyer.Checkout.emailIsRequired')
    else if (!BUYER_EMAIL_PATTERN.test(buyerEmail.trim())) errors.email = t('buyer.Checkout.pleaseEnterAValidEmail')
    if (targetAgeEntries.length > 0) {
      if (!ageCheckboxLabel(targetEvent?.age_disclosure, targetAgeEntries)) {
        errors.age = t('ageDisclosure.refreshCheckFailed')
      } else if (!targetAgeAcknowledged) {
        errors.age = t('ageDisclosure.confirmRequired')
      }
    }
    if (!termsAccepted) errors.terms = t('buyer.Checkout.youMustAcceptTheBuyerTermsToContinue')
    targetAttendeeSlots.forEach(slot => {
      const details = attendees[slot.valueKey] || {}
      const base = `attendee_${slot.key}`
      if (!slot.optional && slot.mode !== 'none' && !details.name?.trim()) errors[`${base}_name`] = t('buyer.Checkout.enterTheAttendeesFullName')
      if (slot.mode === 'name_and_email') {
        if (!slot.optional && !details.email?.trim()) errors[`${base}_email`] = t('buyer.Checkout.enterTheAttendeesEmail')
        else if (details.email?.trim() && !BUYER_EMAIL_PATTERN.test(details.email.trim())) errors[`${base}_email`] = t('buyer.Checkout.pleaseEnterAValidEmail')
      }
      slot.questions.forEach(question => {
        const message = questionAnswerError(question, details.answers?.[question.id], t)
        if (message) errors[`${base}_question_${question.id}`] = message
      })
    })
    targetOrderQuestions.forEach(question => {
      const message = questionAnswerError(question, registrationAnswers[question.id], t)
      if (message) errors[`question_${question.id}`] = message
    })
    targetWaiverGroups.forEach(({ waiver, slots }) => {
      if (!waiver.required) return
      slots.forEach(slot => {
        const entry = resolveWaiverEntry(waiver, slot)
        const errPrefix = `waiver_${slot.key}`
        if (entry.mode === 'sign_later') {
          if (entry.participant_email?.trim() && !BUYER_EMAIL_PATTERN.test(entry.participant_email.trim())) {
            errors[`${errPrefix}_participant_email`] = t('waivers.errors.participantEmailInvalid')
          }
          return
        }
        if (!entry.participant_name?.trim()) {
          errors[`${errPrefix}_participant_name`] = t('waivers.errors.participantNameRequired')
        }
        if (entry.is_minor) {
          if (!entry.guardian_name?.trim()) {
            errors[`${errPrefix}_guardian_name`] = t('waivers.errors.guardianNameRequired')
          }
          if (!entry.guardian_relationship?.trim()) {
            errors[`${errPrefix}_guardian_relationship`] = t('waivers.errors.guardianRelationshipRequired')
          }
          if (!entry.guardian_signed_name?.trim()) {
            errors[`${errPrefix}_guardian_signed_name`] = t('waivers.errors.guardianSignatureRequired')
          }
          if (waiver.collect_minor_age_mode === 'age') {
            const parsedAge = Number(entry.minor_age)
            if (entry.minor_age === '' || !Number.isInteger(parsedAge) || parsedAge < 0 || parsedAge > 17) {
              errors[`${errPrefix}_minor_age`] = t('waivers.errors.minorAgeInvalid')
            }
          }
          if (waiver.collect_minor_age_mode === 'dob') {
            if (!/^\d{4}-\d{2}-\d{2}$/.test(entry.minor_date_of_birth || '')) {
              errors[`${errPrefix}_minor_date_of_birth`] = t('waivers.errors.minorDobInvalid')
            }
          }
        } else if (!entry.signed_name?.trim()) {
          errors[`${errPrefix}_signed_name`] = t('waivers.errors.signatureRequired')
        }
      })
    })
    const activeCatalogEntries = Object.entries(targetCatalogSelections || {}).filter(([, value]) => value?.quantity > 0)
    if ((!lineItems || lineItems.length === 0) && activeCatalogEntries.length === 0) {
      errors.catalog = t('buyer.Checkout.selectAtLeastOneItem')
    }
    activeCatalogEntries.forEach(([id, value]) => {
      const item = targetEvent?.catalog_items?.find(candidate => candidate.id === Number(id))
      if (!item || item.kind !== 'donation') return
      const minCents = Math.max(item.minimum_price_cents || 0, MINIMUM_CARD_CHARGE_CENTS)
      const amountCents = Number(value.amount_cents || 0)
      if (!Number.isFinite(amountCents) || amountCents < minCents) {
        errors[`catalog_${item.id}`] = t('buyer.EventDetail.donationBelowMinimum', { amount: formatMoneyCents(minCents) })
      } else if (item.maximum_price_cents && amountCents > item.maximum_price_cents) {
        errors[`catalog_${item.id}`] = t('buyer.EventDetail.donationAboveMaximum', { amount: formatMoneyCents(item.maximum_price_cents) })
      }
    })
    if (!errors.catalog && (!lineItems || lineItems.length === 0) && targetDisplayedTotal > 0 && targetDisplayedTotal < MINIMUM_CARD_CHARGE_CENTS) {
      errors.catalog = t('buyer.Checkout.minimumCardCharge')
    }
    return errors
  }

  const handleInfoSubmit = async (e) => {
    e.preventDefault()
    if (submitting) return
    if (import.meta.env.VITE_HAFAPASS_DEMO_DATA === '1') return
    if (pricingConflict?.code === 'sales_closed') return
    // Placing the order before a carried code is checked would drop its discount.
    if (carriedCheck) return
    if (!selectionMatchesEvent(event, lineItems, slug, catalogSelections)) {
      if (lineItems?.length === 0 && hasInitialCatalogSelection) {
        setFormErrors({ catalog: t('buyer.Checkout.selectAtLeastOneItem') })
        return
      }
      if (getActiveCheckout(slug) || getCheckoutAttempt(slug)) retrySavedCheckout()
      else navigate(eventPath, eventPathNavOptionsRef.current)
      return
    }
    const selectedCatalogEntries = Object.entries(catalogSelections).filter(([, value]) => value?.quantity > 0)
    const isDonationOnly = lineItems.length === 0 && selectedCatalogEntries.length > 0 && selectedCatalogEntries.every(([id]) => {
      const item = event.catalog_items?.find(candidate => candidate.id === Number(id))
      return item?.kind === 'donation' && item.quantity_remaining == null
    })
    const admissionToken = getWaitingRoomAdmission(slug)
    if (event.checkout_waiting_room_enabled && !isDonationOnly && !admissionToken && !getCheckoutAttempt(slug) && !seatHoldToken) {
      returnToWaitingRoom(lineItems)
      return
    }
    setSubmitError(null)
    setCanStartNewCheckout(false)
    setCheckoutNeedsRecovery(false)
    const errors = validateForm()
    if (Object.keys(errors).length > 0) {
      setFormErrors(errors)
      const target = errorTarget(Object.keys(errors)[0])
      requestAnimationFrame(() => document.getElementById(target)?.focus())
      return
    }

    const context = captureContext()
    const submitId = ++activeSubmitRef.current
    const renderedOrderQuestionsSig = orderQuestionsRequirementSignature(orderQuestions)
    const renderedAttendeeSlotsSig = attendeeSlotsRequirementSignature(attendeeSlots)
    const renderedWaiverGroupsSig = waiverGroupsRequirementSignature(waiverGroups)
    let attempt
    let submittedPricing
    const submitCurrent = () => contextCurrent(context) && activeSubmitRef.current === submitId
    const stopAfterRefreshConflict = result => {
      if (result?.status === 'needs_reselection') {
        navigate(reselectPath, eventPathNavOptionsRef.current)
        return true
      }
      return result?.status === 'conflict'
    }
    const current = () => submitCurrent() && (!attempt || checkoutAttemptCurrent(slug, attempt.payload.checkout_key, context.buyerId))
    setSubmitting(true)
    try {
      const existingAttempt = getCheckoutAttempt(slug)
      const needsSyncGate = !existingAttempt && (
        lineItems.length > 0
          ? !isEventSyncCurrent()
          : (eventSyncRef.current.inFlight
            || eventSyncRef.current.appliedSeq < eventSyncRef.current.needsFreshSeq
            || appliedLanguageRef.current !== contentLanguageRef.current)
      )

      if (needsSyncGate) {
        let latestResult = null
        for (let waits = 0; waits < 6 && eventSyncRef.current.inFlight; waits += 1) {
          latestResult = await eventSyncRef.current.inFlight.promise
          if (!submitCurrent()) return
          if (stopAfterRefreshConflict(latestResult)) return
        }

        const stillNeedsFresh = lineItems.length > 0
          ? !isEventSyncCurrent()
          : (eventSyncRef.current.appliedSeq < eventSyncRef.current.needsFreshSeq
            || appliedLanguageRef.current !== contentLanguageRef.current)

        if (stillNeedsFresh && latestResult?.status !== 'conflict') {
          const requestToken = beginEventRequest(context)
          try {
            const request = apiClient.get(eventRequestUrl(slug, liveMoneyProof, carriedCode)).then(response => (
              submitCurrent()
                ? applyValidatedEventResponse(response.data, requestToken, { allowConflictRedirect: true })
                : { status: 'ignored' }
            ))
            latestResult = await trackInFlightRequest(request)
          } catch (refreshErr) {
            recordEventRequestFailure(requestToken)
            if (submitCurrent()) {
              setSubmitError(buyerApiErrorMessage(refreshErr, t('ageDisclosure.refreshCheckFailed'), t, { language }))
            }
            return
          }
          if (!submitCurrent()) return
          if (stopAfterRefreshConflict(latestResult) || latestResult?.status === 'ignored') return
        }

        for (let waits = 0; waits < 3 && eventSyncRef.current.inFlight; waits += 1) {
          latestResult = await eventSyncRef.current.inFlight.promise
          if (!submitCurrent()) return
          if (stopAfterRefreshConflict(latestResult)) return
        }

        const syncNowValid = lineItems.length > 0
          ? isEventSyncCurrent()
          : (eventSyncRef.current.appliedSeq >= eventSyncRef.current.needsFreshSeq
            && !eventSyncRef.current.inFlight
            && appliedLanguageRef.current === contentLanguageRef.current)
        if (!syncNowValid) {
          if (submitCurrent()) setSubmitError(t('ageDisclosure.refreshCheckFailed'))
          return
        }
      }

      if (!submitCurrent()) return

      const effectiveEvent = eventRef.current || event
      const effectiveCatalogSelections = catalogSelectionsRef.current
      if (!existingAttempt && hasUnavailableTicketSelection(effectiveEvent, lineItems)) {
        setSelectionRejectedFor(context.locationKey)
        return
      }
      if (!selectionMatchesEvent(effectiveEvent, lineItems, slug, effectiveCatalogSelections)) {
        if (lineItems?.length === 0 && hasInitialCatalogSelection) {
          setFormErrors({ catalog: t('buyer.Checkout.selectAtLeastOneItem') })
          return
        }
        navigate(reselectPath, eventPathNavOptionsRef.current)
        return
      }

      const effectiveSelectedCatalogEntries = Object.entries(effectiveCatalogSelections).filter(([, value]) => value?.quantity > 0)
      const effectiveIsDonationOnly = lineItems.length === 0 && effectiveSelectedCatalogEntries.length > 0
        && effectiveSelectedCatalogEntries.every(([id]) => {
          const item = effectiveEvent.catalog_items?.find(candidate => candidate.id === Number(id))
          return item?.kind === 'donation' && item.quantity_remaining == null
        })
      const effectiveAdmissionToken = getWaitingRoomAdmission(slug)
      if (effectiveEvent.checkout_waiting_room_enabled && !effectiveIsDonationOnly && !effectiveAdmissionToken && !getCheckoutAttempt(slug) && !seatHoldToken) {
        returnToWaitingRoom(lineItems)
        return
      }

      const effectivePromo = promoDataLatestRef.current
      const currentConflict = pricingConflictLatestRef.current
      if (currentConflict?.code === 'sales_closed') return
      const effectiveTotals = computeCheckoutTotals(effectiveEvent, lineItems, effectiveCatalogSelections, {
        orderData: null,
        refreshedQuote: currentConflict?.code === 'price_changed' ? currentConflict : null,
        promoData: effectivePromo,
        waitlistOffer,
        selectedSeats,
      })
      if (effectiveTotals.feeDataMissing) return
      if (!existingAttempt && config?.paid_checkout_admin_only === true && effectiveTotals.displayedTotal > 0 && accountRole !== 'admin') return

      const effectiveAgeEntries = selectedAgeEntries(effectiveEvent, lineItems)
      const effectiveScopeKey = ageScopeKey(effectiveAgeEntries)
      const effectiveAgeAcknowledged = Boolean(effectiveScopeKey) && acknowledgedAgeScopeKeyRef.current === effectiveScopeKey
      if (effectiveAgeEntries.length > 0) {
        if (!ageCheckboxLabel(effectiveEvent?.age_disclosure, effectiveAgeEntries)) {
          setSubmitError(t('ageDisclosure.refreshCheckFailed'))
          return
        }
        if (!effectiveAgeAcknowledged) {
          setAgeRefreshNotice(activeAgeScopeKey ? t('ageDisclosure.updatedRefreshNotice') : t('ageDisclosure.newlyRequiredRefreshNotice'))
          setFormErrors(previous => ({ ...previous, age: t('ageDisclosure.confirmRequired') }))
          requestAnimationFrame(() => document.getElementById('ageAcknowledged')?.focus())
          return
        }
      }

      const effectiveOrderQuestions = orderQuestionsFor(effectiveEvent, lineItems)
      const effectiveAttendeeSlots = attendeeSlotsFor(effectiveEvent, lineItems)
      const effectiveWaiverGroups = waiverSlotsFor(effectiveEvent, lineItems)
      const requirementsChanged =
        orderQuestionsRequirementSignature(effectiveOrderQuestions) !== renderedOrderQuestionsSig
        || attendeeSlotsRequirementSignature(effectiveAttendeeSlots) !== renderedAttendeeSlotsSig
        || waiverGroupsRequirementSignature(effectiveWaiverGroups) !== renderedWaiverGroupsSig
      const refreshedErrors = validateForm({
        targetEvent: effectiveEvent,
        targetOrderQuestions: effectiveOrderQuestions,
        targetAttendeeSlots: effectiveAttendeeSlots,
        targetWaiverGroups: effectiveWaiverGroups,
        targetCatalogSelections: effectiveCatalogSelections,
        targetAgeEntries: effectiveAgeEntries,
        targetAgeAcknowledged: effectiveAgeAcknowledged,
        targetDisplayedTotal: effectiveTotals.displayedTotal,
      })
      if (requirementsChanged || Object.keys(refreshedErrors).length > 0) {
        if (Object.keys(refreshedErrors).length > 0) {
          setFormErrors(refreshedErrors)
          const target = errorTarget(Object.keys(refreshedErrors)[0])
          requestAnimationFrame(() => document.getElementById(target)?.focus())
        }
        return
      }

      const promoChanged = promoData?.code !== effectivePromo?.code || promoData?.promo_code_id !== effectivePromo?.promo_code_id
      if (!existingAttempt && (effectiveTotals.displayedTotal !== displayedTotal || promoChanged)) {
        setSubmitError(t('buyer.Checkout.reviewUpdatedTotal', { total: formatPrice(effectiveTotals.displayedTotal) }))
        return
      }

      let activeConfirmed = confirmedPartnerEventRef.current
      if (!activeConfirmed && pendingIdentityRef.current?.slug === slug) {
        activeConfirmed = await pendingIdentityRef.current.promise
        if (!current()) return
      }
      if (activeConfirmed?.eventId != null && effectiveEvent?.id != null && String(activeConfirmed.eventId) !== String(effectiveEvent.id)) {
        const resyncTarget = {
          slug: activeConfirmed.slug || slug,
          eventId: activeConfirmed.eventId,
          previousSlugs: activeConfirmed.previousSlugs ?? null,
          redirectedFrom: activeConfirmed.redirectedFrom ?? null,
        }
        const resyncNav = resolvePartnerNavigation(
          location.search,
          resyncTarget,
          getLatestRefValidation(),
          { eventId: activeConfirmed.eventId, carried: location.state?.partnerRefCarry, handoff: location.state?.partnerRefHandoff },
        )
        const resyncHandoff = !resyncNav.carry && !resyncNav.dropInvalidRef && resyncNav.ref
          ? getActiveRefHandoff(resyncTarget, resyncNav.ref)
          : null
        const resyncPath = `/events/${slug}${checkoutCarrySearch({ code: carriedCode, ref: resyncNav.ref })}`
        const resyncState = {
          ...(location.state?.browseFrom ? { browseFrom: location.state.browseFrom } : {}),
          ...(resyncNav.carry
            ? { partnerRefCarry: resyncNav.carry }
            : resyncHandoff
              ? { partnerRefHandoff: resyncHandoff }
              : {}),
        }
        navigate(resyncPath, Object.keys(resyncState).length > 0 ? { replace: true, state: resyncState } : { replace: true })
        return
      }
      const partnerTarget = {
        slug: activeConfirmed?.slug || slug,
        eventId: activeConfirmed?.eventId ?? null,
        previousSlugs: activeConfirmed?.previousSlugs ?? null,
        redirectedFrom: activeConfirmed?.redirectedFrom ?? null,
      }
      const currentUrlRef = parsePromoterRef(location.search)
      let latestRefValidation = null
      if (currentUrlRef) {
        let waitTimerId = null
        try {
          latestRefValidation = await Promise.race([
            Promise.resolve(ensureRefValidation(partnerTarget, currentUrlRef)).catch(() => null),
            new Promise(resolve => {
              waitTimerId = window.setTimeout(() => resolve(null), PARTNER_REF_SUBMIT_WAIT_MS)
            }),
          ])
        } finally {
          if (waitTimerId != null) window.clearTimeout(waitTimerId)
        }
      }
      if (!current()) return
      const resolvedRefValidation = latestRefValidation || (currentUrlRef ? getLatestRefValidation() : null)
      const effectiveReferralCode = resolvePromoterRef(
        location.search,
        partnerTarget,
        partnerTarget.eventId,
        resolvedRefValidation,
      )
      trackFunnel(apiClient, effectiveEvent.id, 'checkout_started')
      const storedAttribution = currentAttribution()
      const loadedRequiredWaiverIds = lineItems?.length > 0
        && Array.isArray(effectiveEvent?.waivers)
        && effectiveEvent.waivers.every(waiver => typeof waiver.required === 'boolean')
        ? effectiveWaiverGroups
            .filter(({ waiver }) => waiver.required)
            .map(({ waiver }) => waiver.id)
            .filter(id => Number.isInteger(id) && id > 0)
        : null
      const payload = {
        event_id: effectiveEvent.id,
        buyer_name: buyerName.trim(),
        buyer_email: buyerEmail.trim(),
        marketing_opt_in: marketingOptIn,
        platform_opt_in: platformOptIn,
        buyer_phone: buyerPhone.trim() || null,
        line_items: lineItems.map(item => ({ ticket_type_id: item.ticket_type_id, quantity: item.quantity })),
        expected_total_cents: effectiveTotals.displayedTotal,
        // Send both during the API rollout: the server selects by the typed
        // code and cross-checks the ID; an older API still reads the ID.
        promo_code: effectivePromo?.code || null,
        promo_code_id: effectivePromo?.promo_code_id || null,
        catalog_items: effectiveSelectedCatalogEntries.map(([id, value]) => ({
          catalog_item_id: Number(id), quantity: value.quantity,
          amount_cents: effectiveEvent.catalog_items?.find(item => item.id === Number(id))?.kind === 'donation' ? (value.amount_cents || null) : null,
        })),
        registration_answers: answersPayload(effectiveOrderQuestions, registrationAnswers),
        ...(effectiveAttendeeSlots.length > 0 ? { attendee_assignments: effectiveAttendeeSlots.map(slot => {
          const details = attendees[slot.valueKey] || {}
          return {
            ticket_type_id: slot.ticketType.id,
            index: slot.index,
            admissions_per_night: slot.admissions,
            ...(slot.mode !== 'none' ? { attendee_name: (details.name || '').trim() } : {}),
            ...(slot.mode === 'name_and_email' ? { attendee_email: (details.email || '').trim() } : {}),
            registration_answers: answersPayload(slot.questions, details.answers || {}),
          }
        }) } : {}),
        waiver_acceptances: lineItems?.length > 0
          ? effectiveWaiverGroups.flatMap(({ waiver, slots }) =>
            slots.flatMap(slot => {
              const entry = resolveWaiverEntry(waiver, slot)
              if (entry.mode === 'sign_later') {
                return [{
                  event_waiver_id: waiver.id,
                  version: waiver.version,
                  ticket_type_id: slot.ticketType.id,
                  index: slot.index,
                  mode: 'sign_later',
                  ...(entry.participant_name?.trim() ? { participant_name: entry.participant_name.trim() } : {}),
                  ...(entry.participant_email?.trim() ? { participant_email: entry.participant_email.trim() } : {}),
                }]
              }
              const signedName = entry.is_minor ? entry.guardian_signed_name.trim() : entry.signed_name.trim()
              if (!waiver.required && !signedName) return []
              return [{
                event_waiver_id: waiver.id,
                version: waiver.version,
                ticket_type_id: slot.ticketType.id,
                index: slot.index,
                mode: 'sign_now',
                participant_name: entry.participant_name.trim(),
                signed_name: signedName,
                is_minor: Boolean(entry.is_minor),
                ...(entry.is_minor ? {
                  guardian_name: entry.guardian_name.trim(),
                  guardian_relationship: entry.guardian_relationship.trim(),
                  guardian_signed_name: entry.guardian_signed_name.trim(),
                  ...(waiver.collect_minor_age_mode === 'age' && entry.minor_age !== '' ? { minor_age: Number(entry.minor_age) } : {}),
                  ...(waiver.collect_minor_age_mode === 'dob' && entry.minor_date_of_birth ? { minor_date_of_birth: entry.minor_date_of_birth } : {}),
                } : {}),
              }]
            })
          )
          : [],
        ...(loadedRequiredWaiverIds ? { required_waiver_ids: loadedRequiredWaiverIds } : {}),
        referral_code: effectiveReferralCode,
        attribution: {
          source: new URLSearchParams(location.search).get('utm_source') || storedAttribution.source,
          medium: new URLSearchParams(location.search).get('utm_medium') || storedAttribution.medium,
          campaign: new URLSearchParams(location.search).get('utm_campaign') || storedAttribution.campaign,
          distribution_code: storedAttribution.distribution_code,
          event_referral_code: storedAttribution.event_referral_code,
          anonymous_id: anonymousId(),
        },
        waitlist_offer_token: waitlistOfferToken,
        ...(effectiveAdmissionToken && { waiting_room_token: effectiveAdmissionToken }),
        seat_hold_token: seatHoldToken,
        terms_accepted: termsAccepted,
        terms_version: config.buyer_terms_version,
        ...(effectiveAgeEntries.length > 0 && effectiveAgeAcknowledged
          ? { age_acknowledgement: buildAgeAcknowledgementPayload(effectiveAgeEntries) }
          : {}),
        live_money_proof: liveMoneyProof,
      }
      setPostingOrder(true)
      submittedPricing = { catalogSelections: effectiveCatalogSelections, promoData: effectivePromo }
      attempt = prepareCheckoutAttempt(slug, payload)
      if (!current()) return
      const response = await retryCheckoutBusy(() => apiClient.post('/orders', attempt.payload), { current, onRetry: setRetryingBusy })
      if (!current()) return
      const order = response.data
      if (!recordCheckoutOutcome(slug, attempt.payload.checkout_key, context.buyerId, order)) {
        if (current()) throw new Error('Checkout outcome is not confirmed')
        return
      }

      clearWaitingRoomAdmission(slug)
      if (order.client_secret && order.stripe_publishable_key) {
        paymentContext.current = { ...context, orderId: String(order.id) }
        setClientSecret(order.client_secret)
        setStripePublishableKey(order.stripe_publishable_key)
        setStripeAccount(order.stripe_account || null)
        setOrderId(order.id)
        setOrderData(order)
        setStep('payment')
      } else {
        navigate(`/orders/${order.id}/confirmation`, { state: { order, event: effectiveEvent }, replace: true })
      }
    } catch (err) {
      if (!current()) return
      let needsRecovery = false
      if (attempt && checkoutDefinitelyRejected(err) && clearCheckoutAttempt(slug, attempt.payload.checkout_key, context.buyerId)) {
        if (waitingRoomRequired(err)) {
          returnToWaitingRoom(lineItems)
          return
        }
        if (err.response?.data?.code === TICKET_SELECTION_UNAVAILABLE) {
          setSelectionRejectedFor(context.locationKey)
          return
        }
        if (err.response?.data?.code === 'attendee_grouping_changed') {
          invalidateEventSync({ clearVerified: true })
          setAttendees({})
          setEvent(null)
          setSubmitError(buyerApiErrorMessage(err, err.response.data.error, t, { language }))
          return
        }
        if (err.response?.data?.code === 'age_confirmation_refresh_required') {
          const message = buyerApiErrorMessage(
            err,
            t('buyerErrors.codes.age_confirmation_refresh_required'),
            t,
            { language },
          )
          invalidateEventSync({ clearVerified: true })
          setAcknowledgedAgeScopeKey(null)
          setAgeRefreshNotice(message)
          setAgeRefreshVersion(version => version + 1)
          setSubmitError(message)
          return
        }
        const conflict = checkoutPricingConflict(err)
        if (conflict) {
          const endedTier = conflict.items?.map(item => {
            const tier = selectedTicketType(eventRef.current || event, item.ticket_type_id)?.pricing_schedule?.active_tier
            return tier?.name !== item.active_tier_name && Date.parse(tier?.ends_at) <= Date.parse(conflict.server_now) ? tier : null
          }).find(Boolean)
          if (conflict.code === 'price_changed' && (submittedPricing.catalogSelections !== catalogSelectionsRef.current
            || submittedPricing.promoData !== promoDataLatestRef.current)) return
          updatePricingConflict({ ...conflict, recorded_at: new Date().toISOString(), endedTier, ...submittedPricing })
          return
        }
        rejectionContext.current = context
        setCanStartNewCheckout(true)
      } else if (err instanceof CheckoutAttemptConflict || getCheckoutAttempt(slug)) {
        needsRecovery = true
        setCheckoutNeedsRecovery(true)
      }
      // A timed-out order may still have been created; keep the recovery promise.
      setSubmitError(
        isCheckoutBusy(err) ? t('buyer.Checkout.busyTryAgain')
        : err instanceof CheckoutAttemptConflict ? t('orderAccess.errors.checkoutAttemptConflict')
        : isTimeoutError(err) ? [slowConnectionMessage(t), needsRecovery && t('buyer.Checkout.retryToRecoverTheSameCheckout')].filter(Boolean).join(' ')
        : isOfflineError(err) ? [offlineConnectionMessage(t), needsRecovery && t('buyer.Checkout.retryToRecoverTheSameCheckout')].filter(Boolean).join(' ')
        : isNetworkError(err) ? [networkConnectionMessage(t), needsRecovery && t('buyer.Checkout.retryToRecoverTheSameCheckout')].filter(Boolean).join(' ')
        : buyerApiErrorMessage(err, t('buyer.Checkout.somethingWentWrongRetryToRecoverTheSame'), t, { language }),
      )
    } finally {
      if (submitCurrent()) {
        setPostingOrder(false)
        setRetryingBusy(false)
        setSubmitting(false)
      }
    }
  }

  // Returns whether checkout moved on. Stripe has already accepted the payment
  // here, so the server owns the outcome: only a changed route or account stops
  // the move, never leftover browser storage from an earlier attempt.
  const handlePaymentSuccess = (paymentIntent) => {
    const context = paymentContext.current
    if (!context || context.orderId !== String(orderId) || !contextCurrent(context)) return false
    navigate(`/orders/${orderId}/confirmation`, { state: { order: orderData, event, paymentIntent }, replace: true })
    return true
  }

  if (configError) return (
    <div className="flex items-center justify-center bg-neutral-50 px-4 py-16">
      <div className="text-center">
        <p className="text-red-600 mb-4">{configError}</p>
        <button type="button" onClick={retryConfig} className="btn-primary">{t('buyer.Checkout.retry')}</button>
      </div>
    </div>
  )

  if (loading || recovering) return (
    <div className="flex flex-col items-center py-20">
      {busyStatus}
      <Loader2 className="w-8 h-8 text-brand-500 animate-spin" />
    </div>
  )

  if (error) return (
    <div className="max-w-2xl mx-auto px-4 py-16">
      <div className="card p-8 text-center">
        <p className="text-red-600 mb-4">{error}</p>
        {cancelledCleanupRequired
          ? <button type="button" onClick={() => window.location.reload()} className="btn-primary mb-3">{t('buyer.Checkout.reloadCheckout')}</button>
          : canStartNewCheckout
          ? <button type="button" onClick={startNewCheckout} className="btn-primary mb-3">{t('buyer.Checkout.startANewCheckout')}</button>
          : <button type="button" onClick={retrySavedCheckout} className="btn-primary mb-3">{t('buyer.Checkout.retrySavedCheckout')}</button>}
        <Link to={eventPath} state={eventPathState} className="mx-auto flex min-h-11 w-fit items-center font-semibold underline">{t('buyer.Checkout.backToEvent')}</Link>
      </div>
    </div>
  )

  if (!orderData && !getActiveCheckout(slug) && !getCheckoutAttempt(slug)
    && (selectionRejectedFor === location.key || hasUnavailableTicketSelection(event, lineItems))) return (
    <div className="max-w-2xl mx-auto px-4 py-16">
      <div className="card p-8 text-center">
        <p role="alert" className="text-red-600 mb-4">{t('checkout.ticketSelectionUnavailable')}</p>
        <Link to={reselectPath} state={eventPathState} className="mx-auto flex min-h-11 w-fit items-center font-semibold underline">{t('checkout.backToEvent')}</Link>
      </div>
    </div>
  )

  if (!event || (!lineItems && !orderData)) return null

  if (!config) return (
    <div className="flex justify-center py-20">
      <Loader2 className="w-8 h-8 text-brand-500 animate-spin" />
    </div>
  )

  // Never estimate a fee from a guessed rate. Before an order exists, each
  // ticket's buyer fee comes from the server (the same Commerce::ServiceFee
  // code checkout charges with), so this summary equals the all-in prices the
  // event page advertised. Missing fee data is an error, not a $0 fee.
  const feeTerms = parseFeeTerms(config)
  const refreshedQuote = pricingConflict?.code === 'price_changed' ? pricingConflict : null
  const {
    orderLines,
    feeDataMissing,
    subtotalCents,
    catalogSubtotalCents,
    serviceFeeCents,
    displayedSubtotal,
    displayedFee,
    displayedDiscount,
    displayedTotal,
  } = computeCheckoutTotals(event, lineItems, catalogSelections, {
    orderData,
    refreshedQuote,
    promoData,
    waitlistOffer,
    selectedSeats,
  })

  // A stale event snapshot without fee data is reloaded from the API.
  const retryFees = () => {
    if (feeDataMissing) {
      invalidateEventSync({ clearVerified: true })
      setEvent(null)
    }
    retryConfig()
  }

  if ((!feeTerms || feeDataMissing) && !orderData) return (
    <div className="max-w-2xl mx-auto px-4 py-16">
      <div className="card p-8 text-center" role="alert">
        <p className="text-red-600 mb-4">{t('checkout.feesUnavailable')}</p>
        <button type="button" onClick={retryFees} className="btn-primary mb-3">{t('checkout.retryFees')}</button>
        <Link to={eventPath} state={eventPathState} className="mx-auto flex min-h-11 w-fit items-center font-semibold underline">{t('checkout.backToEvent')}</Link>
      </div>
    </div>
  )

  // A created order carries its own bearer snapshot; legacy orders omit it.
  const feeBearer = orderData ? orderData.processing_fee_bearer : feeTerms?.bearer
  const feeIncludesProcessing = feeBearer === 'platform' && displayedFee > 0
  validateCode.current = handlePromoValidate
  // An access code that unlocked a ticket in this cart has to stay on the order.
  const unlockedNames = promoData?.kind === 'access' ? lineItems
    .filter(item => event.applied_code?.unlocked_ticket_type_ids?.includes(item.ticket_type_id))
    .map(item => selectedTicketType(event, item.ticket_type_id)?.name).filter(Boolean) : []
  // While production payments are in Stripe test mode only platform admins may
  // buy paid tickets; the API refuses everyone else. Free orders stay open.
  const paidCheckoutAdminOnly = config?.paid_checkout_admin_only === true && displayedTotal > 0
  const checkoutExpired = secondsRemaining === 0
  const countdownLabel = secondsRemaining === null
    ? null
    : `${Math.floor(secondsRemaining / 60)}:${String(secondsRemaining % 60).padStart(2, '0')}`

  const isCatalogOnly = orderData
    ? (orderData.order_items || []).length > 0 && !(orderData.order_items || []).some(item => item.item_kind === 'ticket')
    : (lineItems || []).length === 0
  const selectedCatalogSummary = orderData ? [] : Object.entries(catalogSelections)
    .filter(([, selection]) => selection?.quantity > 0)
    .map(([id, selection]) => {
      const item = event.catalog_items?.find(candidate => candidate.id === Number(id))
      if (!item) return null
      const unitCents = item.kind === 'donation' ? (selection.amount_cents || 0) : item.price_cents
      return { ...item, quantity: selection.quantity, lineTotal: unitCents * selection.quantity }
    })
    .filter(Boolean)
  const catalogKindLabel = kind => ({
    donation: t('buyer.Checkout.donationLabel'),
    merchandise: t('buyer.Checkout.merchandiseLabel'),
    add_on: t('buyer.Checkout.addOnLabel'),
    concession: t('buyer.Checkout.concessionLabel'),
  }[kind] || kind)

  const paymentMode = orderData?.payment_mode || config?.payment_mode || 'simulate'
  const isSimulate = paymentMode === 'simulate'

  return (
    <div className="bg-surface tabular-nums">
      <SEO title={event ? t('buyer.Checkout.checkout', { value1: event.title }) : t('buyer.Checkout.checkout2')} noIndex />
      <div className="max-w-2xl mx-auto px-4 sm:px-6 py-8">
        {/* Back link */}
        <Link to={eventPath} state={eventPathState} className="inline-flex min-h-11 items-center gap-1.5 text-neutral-600 hover:text-neutral-900 mb-4 text-sm font-medium transition-colors">
          <ArrowLeft className="w-4 h-4" />
          {t('checkout.backToEvent')}
        </Link>

        <h1 className="font-display text-3xl sm:text-4xl font-bold text-neutral-900 tracking-tight mb-2">{t('checkout.title')}</h1>
        <PaymentModeBanner mode={paymentMode} />

        {/* Progress */}
        <div className="flex items-center gap-3 mb-6">
          <div className={`flex items-center gap-1.5 text-sm font-medium ${step === 'info' ? 'text-brand-800' : 'text-success-700'}`}>
            {step === 'payment'
              ? <div className="w-5 h-5 rounded-full bg-success-600 flex items-center justify-center"><Check className="w-3 h-3 text-white" /></div>
              : <span className="w-5 h-5 rounded-full bg-brand-800 text-white text-xs flex items-center justify-center">1</span>
            }
            {t('checkout.yourInfo')}
          </div>
          {displayedTotal > 0 && <><div className="w-8 h-px bg-neutral-200" />
          <div className={`flex items-center gap-1.5 text-sm font-medium ${step === 'payment' ? 'text-brand-800' : 'text-neutral-600'}`}>
            <span className={`w-5 h-5 rounded-full text-xs flex items-center justify-center ${step === 'payment' ? 'bg-brand-800 text-white' : 'bg-neutral-200 text-neutral-700'}`}>2</span>
            {t('checkout.payment')}
          </div></>}
        </div>

        {/* Event summary card */}
        <div className="card p-4 mb-6 flex items-start gap-4">
          {approvedImageUrl(event.cover_image_url, event.image_asset_host) && (
            <div className="aspect-video w-24 sm:w-28 rounded-xl overflow-hidden flex-shrink-0 bg-brand-800">
              <img src={event.cover_image_url} alt={event.title} loading="lazy" decoding="async" width="160" height="90" className="w-full h-full object-cover" style={{ objectPosition: focalPosition(event.page_customization) }} />
            </div>
          )}
          <div className="min-w-0">
            <BuyerEventText event={event} as="p" className="font-semibold text-neutral-950 break-words" />
            <p className="text-sm text-neutral-500 flex items-center gap-1.5 mt-0.5">
              <Calendar className="w-3.5 h-3.5 flex-shrink-0" />
              {event.starts_at && formatDate(event.starts_at)} · {event.starts_at && formatEventTimeRange(event.starts_at, event.ends_at, event.timezone)}
            </p>
            {event.venue_name && (
              <p className="text-sm text-neutral-500 flex items-center gap-1.5 mt-0.5">
                <MapPin className="w-3.5 h-3.5 flex-shrink-0" />
                {event.venue_name}
              </p>
            )}
            <SellerLine seller={orderData?.seller || event.seller} className="mt-1" />
          </div>
        </div>

        {step === 'info' && pricingConflict && (
          <div ref={pricingConflictRef} tabIndex={-1} role="alert" className="mb-4 rounded-xl border border-amber-300 bg-amber-50 p-4 text-sm text-amber-950">
            {refreshedQuote ? <>
              <p className="font-semibold">
                {refreshedQuote.endedTier
                  ? t('buyer.Checkout.priceWindowEnded', { tier: refreshedQuote.endedTier.name,
                    date: formatScheduleTime(refreshedQuote.endedTier.ends_at, event.timezone) })
                  : t('buyer.Checkout.priceChanged')}
              </p>
              <p className="mt-1">
                {t('buyer.Checkout.reviewUpdatedTotal', { total: formatPrice(displayedTotal) })}
              </p>
              {refreshedQuote.items.some(item => item.active_tier_name) && (
                <ul className="mt-1 space-y-1">
                  {refreshedQuote.items.filter(item => item.active_tier_name).map(item => (
                    <li key={item.ticket_type_id}>{t('buyer.Checkout.updatedTierPrice', { ticket: item.name,
                      tier: item.active_tier_name, price: formatPrice(item.all_in_price_cents) })}</li>
                  ))}
                </ul>
              )}
            </> : <>
              <p className="font-semibold">{t('buyer.Checkout.salesClosed')}</p>
              <Link to={eventPath} state={eventPathState} className="mt-1 inline-flex min-h-11 items-center underline">{t('buyer.Checkout.returnToEvent')}</Link>
            </>}
          </div>
        )}

        {/* Order Summary */}
        <div className="rounded-2xl border border-neutral-200 bg-white p-5 sm:p-6 mb-6">
          <h2 className="text-base font-semibold text-neutral-900 mb-4">{t('checkout.orderSummary')}</h2>
          <div className="space-y-3 mb-4">
            {orderLines.map(line => (
              <div key={line.id || line.ticket_type_id} className="flex justify-between gap-4 items-start">
                <div className="min-w-0 flex-1 break-words">
                  <BuyerTicketTypeText ticketType={selectedTicketType(event, line.ticket_type_id) || line} />
                  {line.item_kind && line.item_kind !== 'ticket' && (
                    <span className="ml-2 inline-block rounded-full bg-neutral-100 px-2 py-0.5 text-xs font-medium text-neutral-700">{catalogKindLabel(line.item_kind)}</span>
                  )}
                  <span className="inline-block whitespace-nowrap text-neutral-600 ml-2 text-sm">&times; {line.quantity}</span>
                  {line.description && <p className="mt-0.5 text-xs text-neutral-600 break-words">{line.description}</p>}
                </div>
                <span className="max-w-[45%] shrink-0 text-right text-neutral-900 font-semibold text-sm">{formatPrice(line.lineTotal + line.feeCents)}
                </span>
              </div>
            ))}
            {selectedCatalogSummary.map(item => (
              <div key={`catalog-${item.id}`} className="flex justify-between gap-4 items-start">
                <div className="min-w-0 flex-1 break-words">
                  <span className="font-medium text-neutral-900">{item.name}</span>
                  <span className="ml-2 inline-block rounded-full bg-neutral-100 px-2 py-0.5 text-xs font-medium text-neutral-700">{catalogKindLabel(item.kind)}</span>
                  {item.kind !== 'donation' && <span className="inline-block whitespace-nowrap text-neutral-600 ml-2 text-sm">&times; {item.quantity}</span>}
                  {item.description && <p className="mt-0.5 text-xs text-neutral-600 break-words">{item.description}</p>}
                </div>
                <span className="max-w-[45%] shrink-0 text-right text-neutral-900 font-semibold text-sm">{formatMoneyCents(item.lineTotal)}</span>
              </div>
            ))}
            {selectedSeats.length > 0 && (
              <div className="rounded-xl bg-neutral-50 p-3">
                <p className="text-sm font-semibold text-neutral-500">{t('buyer.Checkout.assignedSeats')}</p>
                <ul className="mt-1 space-y-1 text-sm text-neutral-700">
                  {selectedSeats.map(seat => <li key={seat.id}>{seat.display_label}</li>)}
                </ul>
              </div>
            )}
          </div>
          {seatHoldToken && countdownLabel && step === 'info' && (
            <div className={`mb-4 flex items-center gap-2 rounded-xl border px-3 py-2.5 text-sm ${checkoutExpired ? 'border-red-200 bg-red-50 text-red-700' : 'border-amber-200 bg-amber-50 text-amber-800'}`}>
              <Timer className="h-4 w-4" />
              {checkoutExpired ? t('buyer.Checkout.yourSeatHoldExpiredReturnToTheEvent') : t('buyer.Checkout.seatsHeldFor', { value1: countdownLabel })}
            </div>
          )}
          <hr className="border-neutral-100 my-4" />
          <div className="space-y-3 rounded-xl bg-surface p-4 text-sm">
            <div className="flex justify-between"><span className="text-neutral-700">{t('checkout.subtotal')}</span><span>{formatPrice(displayedSubtotal)}</span></div>
            {displayedTotal > 0 && <div className="flex justify-between gap-4">
              <span className="text-neutral-700">
                {t('checkout.serviceFee')}
                {feeIncludesProcessing && <span className="block text-sm text-neutral-600">{t('checkout.serviceFeeIncludesProcessing')}</span>}
                {isCatalogOnly && displayedFee === 0 && <span className="block text-xs text-neutral-600">{t('buyer.Checkout.noServiceFeeLine')}</span>}
              </span>
              {/* A fee is an amount, never "Free": absorbed fees show $0.00. */}
              <span>{formatMoneyCents(displayedFee)}</span>
            </div>}
            {displayedDiscount > 0 && (
              <div className="flex justify-between text-success-700">
                <span className="flex items-center gap-1"><Tag className="w-3 h-3" /> {orderData?.promo_code?.code || promoData?.code || t('buyer.Checkout.discount')}</span>
                <span>-{formatPrice(displayedDiscount)}</span>
              </div>
            )}
          </div>
          <hr className="border-neutral-100 my-4" />
          <div className="flex justify-between gap-4 items-center">
            <span className="font-bold text-lg text-neutral-900">{t('checkout.total')}</span>
            <span className="font-bold text-lg text-neutral-900">{formatPrice(displayedTotal)}</span>
          </div>
        </div>

        {/* Promo Code (HP-7) — promo/access codes apply to tickets only */}
        {step === 'info' && (lineItems?.length > 0) && (
          <div className="mb-6">
            {!showPromo && !promoData ? (
              <button onClick={() => setShowPromo(true)} className="inline-flex min-h-11 items-center gap-1.5 text-sm font-medium text-brand-800 transition-colors hover:text-brand-900">
                <Tag className="w-3.5 h-3.5" /> {t('checkout.havePromoCode')}
              </button>
            ) : promoData ? (
              <div className="flex items-center justify-between gap-2 bg-success-50 border border-success-200 rounded-xl px-4 py-3">
                <div className="flex min-w-0 flex-wrap items-center gap-x-2 gap-y-1">
                  <Tag className="w-4 h-4 shrink-0 text-success-700" />
                  <span className="min-w-0 break-words [overflow-wrap:anywhere] text-sm font-medium text-success-800">{promoData.code}</span>
                  <span className="min-w-0 break-words text-sm text-success-700">{promoData.description || t('buyer.Checkout.accessCodeApplied')}</span>
                  {unlockedNames.length > 0 && <span className="w-full min-w-0 break-words text-sm text-success-700">{t('buyer.Checkout.codeUnlocks', { names: unlockedNames.join(', ') })}</span>}
                </div>
                {unlockedNames.length === 0 && <button aria-label={t('buyer.Checkout.removePromoCode')} onClick={clearPromo} className="inline-flex min-h-11 min-w-11 shrink-0 items-center justify-center rounded-lg text-success-700 hover:text-success-900 transition-colors">
                  <X className="w-4 h-4" />
                </button>}
              </div>
            ) : (
              <div className="flex gap-2">
                <input
                  type="text" value={promoInput} onChange={(e) => setPromoInput(e.target.value.toUpperCase())}
                  aria-label={t('buyer.Checkout.promoCode')} placeholder={t('checkout.enterCode')} className="input flex-1 !py-2.5 text-sm uppercase"
                  onKeyDown={(e) => e.key === 'Enter' && handlePromoValidate()}
                />
                <button onClick={handlePromoValidate} disabled={promoLoading || !promoInput.trim()}
                  className="btn-secondary !py-2.5 text-sm disabled:opacity-50">
                  {promoLoading ? <Loader2 className="w-4 h-4 animate-spin" /> : t('checkout.apply')}
                </button>
                <button aria-label={t('buyer.Checkout.closePromoCodeEntry')} onClick={() => { setShowPromo(false); setPromoError(null) }} className="inline-flex min-h-11 min-w-11 items-center justify-center rounded-lg text-neutral-600 hover:text-neutral-900">
                  <X className="w-4 h-4" />
                </button>
              </div>
            )}
            {promoError && <p className="text-danger-700 text-sm mt-1.5">{promoError}</p>}
            {carriedCheck?.status === 'pending' && <p role="status" className="mt-1.5 text-sm text-neutral-700 [overflow-wrap:anywhere]">{t('buyer.Checkout.checkingCarriedCode', { code: carriedCheck.code })}</p>}
            {carriedCheck?.status === 'failed' && (
              <div role="alert" className="mt-2 rounded-xl border border-danger-200 bg-danger-50 p-3 text-sm text-danger-800">
                <p className="[overflow-wrap:anywhere]">{t('buyer.Checkout.carriedCodeCheckFailed', { code: carriedCheck.code })}</p>
                <div className="mt-1 flex flex-wrap gap-x-4">
                  <button type="button" onClick={() => handlePromoValidate(carriedCheck.code, { carried: true })} disabled={promoLoading} className="min-h-11 font-semibold underline">{t('buyer.Checkout.retryCarriedCode')}</button>
                  <button type="button" onClick={continueWithoutCarriedCode} className="min-h-11 font-semibold underline">{t('buyer.Checkout.continueWithoutCode')}</button>
                </div>
              </div>
            )}
          </div>
        )}

        {/* Step 1: Info */}
        {step === 'info' && (
          <div className="rounded-2xl border border-neutral-200 bg-white p-5 sm:p-6 mb-6">
            <h2 className="text-base font-semibold text-neutral-900 mb-4">{t('checkout.yourInformation')}</h2>
            {submitError && (
              <div role="alert" className="bg-red-50 border border-red-200 rounded-xl p-3 mb-4">
                <p className="text-red-700 text-sm">{submitError}</p>
                {checkoutNeedsRecovery && <button type="button" onClick={retrySavedCheckout} className="mt-2 font-semibold underline">{t('buyer.Checkout.recoverEarlierCheckout')}</button>}
                {canStartNewCheckout && <button type="button" onClick={startNewCheckout} className="mt-2 font-semibold underline">{t('buyer.Checkout.startANewCheckout')}</button>}
              </div>
            )}
            <form onSubmit={handleInfoSubmit} noValidate>
              {Object.values(formErrors).some(Boolean) && <div role="alert" className="mb-4 rounded-xl border border-red-200 bg-red-50 p-4 text-sm text-red-800">
                <p className="font-semibold">{t('buyer.Checkout.checkYourInformationBeforeContinuing')}</p>
                <ul className="mt-2 space-y-1">
                  {Object.entries(formErrors).filter(([, message]) => message).map(([field, message]) => {
                    const target = errorTarget(field)
                    const label = errorLabel(field)
                    return <li key={field}><a href={`#${target}`} className="underline underline-offset-2" onClick={() => document.getElementById(target)?.focus()}>{label}: {message}</a></li>
                  })}
                </ul>
              </div>}
              <div className="space-y-4">
                <div>
                  <label htmlFor="buyerName" className="block text-sm font-medium text-neutral-700 mb-1.5">{t('checkout.fullName')}</label>
                  <input id="buyerName" autoComplete="name" required aria-invalid={Boolean(formErrors.name)} aria-describedby={formErrors.name ? 'buyer-name-error' : undefined} type="text" value={buyerName}
                    onChange={(e) => { setBuyerName(e.target.value); setFormErrors(p => ({ ...p, name: null })) }}
                    className={`input ${formErrors.name ? 'input-error' : ''}`}
                    placeholder={t('buyer.Checkout.enterYourFullName')} disabled={submitting} />
                  {formErrors.name && <p id="buyer-name-error" role="alert" className="text-danger-700 text-sm mt-1">{formErrors.name}</p>}
                </div>
                <div>
                  <label htmlFor="buyerEmail" className="block text-sm font-medium text-neutral-700 mb-1.5">{t('checkout.emailAddress')}</label>
                  <input id="buyerEmail" autoComplete="email" required aria-invalid={Boolean(formErrors.email)} aria-describedby={formErrors.email ? 'buyer-email-error' : undefined} type="email" value={buyerEmail}
                    onChange={(e) => { setBuyerEmail(e.target.value); setFormErrors(p => ({ ...p, email: null })) }}
                    className={`input ${formErrors.email ? 'input-error' : ''}`}
                    placeholder={t('buyer.Checkout.youexamplecom')} disabled={submitting} />
                  {formErrors.email && <p id="buyer-email-error" role="alert" className="text-danger-700 text-sm mt-1">{formErrors.email}</p>}
                </div>
                <div>
                  <label htmlFor="buyerPhone" className="block text-sm font-medium text-neutral-700 mb-1.5">
                    {t('checkout.phone')} <span className="text-neutral-600 font-normal">({t('checkout.optional')})</span>
                  </label>
                  <input id="buyerPhone" type="tel" autoComplete="tel" inputMode="tel" value={buyerPhone}
                    onChange={(e) => setBuyerPhone(e.target.value)}
                    className="input" placeholder="(671) 555-0123" disabled={submitting} />
                </div>
                {attendeeSlots.length > 0 && (
                  <fieldset className="rounded-xl border border-neutral-200 p-4">
                    <legend className="px-1 text-sm font-semibold text-neutral-900">{t('buyer.Checkout.ticketDetails')}</legend>
                    <p className="mb-3 text-base text-neutral-600">{t('buyer.Checkout.tellUsWhoEachTicketIsFor')}</p>
                    <div className="space-y-4">
                      {attendeeSlots.map(slot => {
                        const details = attendees[slot.valueKey] || {}
                        const base = `attendee-${slot.key.replace('_', '-')}`
                        const errorKey = part => `attendee_${slot.key}_${part}`
                        return <section key={slot.key} aria-labelledby={`${base}-title`} className="rounded-xl bg-neutral-50 p-4">
                          <div className="mb-3 flex flex-wrap items-center justify-between gap-2">
                            <h3 id={`${base}-title`} className="min-w-0 break-words text-base font-semibold text-neutral-900">{slotTitle(slot)}</h3>
                            {slot.index === 0 && slot.mode !== 'none' && <button type="button" disabled={submitting} onClick={() => copyBuyerInfo(slot)}
                              aria-label={t('buyer.Checkout.useMyInfoFor', { ticket: slotTitle(slot) })}
                              className="btn-secondary min-h-11 px-4 py-2 text-base">{t('buyer.Checkout.useMyInfo')}</button>}
                          </div>
                          <div className="space-y-4">
                            {slot.mode !== 'none' && <div>
                              <label htmlFor={`${base}-name`} className="mb-1 block text-base font-medium text-neutral-800">{slot.optional ? t('familyPass.optionalName') : `${t('checkout.fullName')} *`}</label>
                              <input id={`${base}-name`} type="text" autoComplete="off" value={details.name || ''} disabled={submitting}
                                aria-invalid={Boolean(formErrors[errorKey('name')])} aria-describedby={formErrors[errorKey('name')] ? `${base}-name-error` : undefined}
                                onChange={e => updateAttendee(slot, { name: e.target.value }, 'name')} className={`input text-base ${formErrors[errorKey('name')] ? 'input-error' : ''}`} />
                              {formErrors[errorKey('name')] && <p id={`${base}-name-error`} className="mt-1 text-base text-danger-700">{formErrors[errorKey('name')]}</p>}
                            </div>}
                            {slot.mode === 'name_and_email' && <div>
                              <label htmlFor={`${base}-email`} className="mb-1 block text-base font-medium text-neutral-800">{slot.optional ? t('familyPass.optionalEmail') : `${t('checkout.emailAddress')} *`}</label>
                              <input id={`${base}-email`} type="email" inputMode="email" autoComplete="off" value={details.email || ''} disabled={submitting}
                                aria-invalid={Boolean(formErrors[errorKey('email')])} aria-describedby={formErrors[errorKey('email')] ? `${base}-email-error` : undefined}
                                onChange={e => updateAttendee(slot, { email: e.target.value }, 'email')} className={`input text-base ${formErrors[errorKey('email')] ? 'input-error' : ''}`} />
                              {formErrors[errorKey('email')] && <p id={`${base}-email-error`} className="mt-1 text-base text-danger-700">{formErrors[errorKey('email')]}</p>}
                            </div>}
                            {slot.questions.map(question => <RegistrationQuestionField key={question.id} question={question} id={`${base}-question-${question.id}`}
                              value={details.answers?.[question.id]} error={formErrors[errorKey(`question_${question.id}`)]} disabled={submitting}
                              onChange={value => updateAttendee(slot, { answers: { [question.id]: value } }, `question_${question.id}`)} />)}
                          </div>
                        </section>
                      })}
                    </div>
                  </fieldset>
                )}
                {event.catalog_items?.length > 0 && (
                  <fieldset id="catalog-section" className="rounded-xl border border-neutral-200 p-4">
                    <legend className="px-1 text-sm font-semibold text-neutral-900">{t('buyer.Checkout.extrasAndSupport')}</legend>
                    {formErrors.catalog && <p role="alert" className="mb-3 text-sm text-danger-700">{formErrors.catalog}</p>}
                    <div className="space-y-3">
                      {event.catalog_items.map(item => {
                        const selection = catalogSelections[item.id] || { quantity: 0, amount_cents: item.minimum_price_cents || item.price_cents }
                        const itemError = formErrors[`catalog_${item.id}`]
                        return <div key={item.id} className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
                          <div className="min-w-0 break-words">
                            <p className="text-sm font-medium text-neutral-800">{item.name}</p>
                            <p className="text-sm text-neutral-600">{item.description || (item.kind === 'donation' ? t('buyer.Checkout.supportThisEvent') : formatPrice(item.price_cents))}</p>
                            {itemError && <p id={`catalog-${item.id}-error`} role="alert" className="mt-1 text-sm text-danger-700">{itemError}</p>}
                          </div>
                          <div className="flex items-center gap-2">
                            {item.kind === 'donation' && selection.quantity > 0 && <label className="flex items-center text-sm text-neutral-600">$<input id={`catalog-${item.id}`} aria-label={t('buyer.Checkout.amount', { value1: item.name })} type="number" inputMode="decimal" min={Math.max(item.minimum_price_cents || 0, MINIMUM_CARD_CHARGE_CENTS) / 100} max={item.maximum_price_cents ? item.maximum_price_cents / 100 : undefined} step="0.01" value={selection.amount_cents != null ? selection.amount_cents / 100 : ''} onChange={e => { setCatalogSelections(previous => ({ ...previous, [item.id]: { ...selection, amount_cents: Math.round(Number(e.target.value) * 100) } })); setFormErrors(p => ({ ...p, catalog: null, [`catalog_${item.id}`]: null })) }} className="ml-1 min-h-11 w-24 rounded-lg border border-neutral-300 px-2 py-1.5 text-sm" /></label>}
                            <input aria-label={t('buyer.Checkout.quantity', { value1: item.name })} type="number" min="0" max={item.quantity_remaining || 10} value={selection.quantity} onChange={e => { setCatalogSelections(previous => ({ ...previous, [item.id]: { ...selection, quantity: Math.max(0, Number(e.target.value) || 0) } })); setFormErrors(p => ({ ...p, catalog: null, [`catalog_${item.id}`]: null })) }} className="min-h-11 w-16 rounded-lg border border-neutral-300 px-2 py-1.5 text-sm" />
                          </div>
                        </div>
                      })}
                    </div>
                  </fieldset>
                )}
                {orderQuestions.length > 0 && (
                  <fieldset className="rounded-xl border border-neutral-200 p-4">
                    <legend className="px-1 text-sm font-semibold text-neutral-900">{t('buyer.Checkout.registration')}</legend>
                    <div className="space-y-4">
                      {orderQuestions.map(question => <RegistrationQuestionField key={question.id} question={question} id={`question-${question.id}`}
                        value={registrationAnswers[question.id]} error={formErrors[`question_${question.id}`]} disabled={submitting}
                        onChange={value => { setRegistrationAnswers(previous => ({ ...previous, [question.id]: value })); setFormErrors(previous => ({ ...previous, [`question_${question.id}`]: null })) }} />)}
                    </div>
                  </fieldset>
                )}
                {waiverGroups.length > 0 && (
                  <fieldset className="rounded-xl border border-neutral-200 p-4">
                    <legend className="px-1 text-sm font-semibold text-neutral-900">{t('waivers.sectionTitle')}</legend>
                    <p className="mb-3 text-sm text-neutral-600">{t('waivers.sectionSubtitle')}</p>
                    <div className="space-y-5">
                      {waiverGroups.map(({ waiver, slots }) => (
                        <div key={waiver.id} className="space-y-3 rounded-xl border border-neutral-200 p-4">
                          <div className="flex flex-wrap items-center justify-between gap-2">
                            <p translate="no" className="notranslate text-sm font-semibold text-neutral-900">{waiver.title}{waiver.required && ' *'}</p>
                            <span className="rounded-full bg-neutral-100 px-2.5 py-0.5 text-xs font-medium text-neutral-700">
                              {t('waivers.versionBadge', { version: waiver.version })}
                            </span>
                          </div>
                          <PolicyLanguageNotice kind="waiver" />
                          <div translate="no" className="notranslate max-h-36 overflow-y-auto whitespace-pre-wrap rounded-lg border border-neutral-200 bg-neutral-50 p-3 text-sm text-neutral-700">
                            {waiver.body}
                          </div>
                          <div className="space-y-3">
                            {slots.map(slot => {
                              const entry = resolveWaiverEntry(waiver, slot)
                              const base = `waiver-${slot.key.replaceAll('_', '-')}`
                              const err = part => formErrors[`waiver_${slot.key}_${part}`]
                              return (
                                <section key={slot.key} aria-labelledby={`${base}-title`} className="space-y-3 rounded-xl bg-neutral-50 p-3.5">
                                  <div className="flex flex-wrap items-center justify-between gap-2">
                                    <h3 id={`${base}-title`} className="text-sm font-semibold text-neutral-900">{slotTitle(slot)}</h3>
                                    <div role="radiogroup" aria-label={t('waivers.modeLabel')} className="inline-flex rounded-lg border border-neutral-300 bg-white p-0.5 text-xs font-medium">
                                      <button
                                        type="button"
                                        role="radio"
                                        aria-checked={entry.mode === 'sign_now'}
                                        disabled={submitting}
                                        onClick={() => updateWaiverEntry(slot.key, { mode: 'sign_now' })}
                                        className={`min-h-9 rounded-md px-3 py-1.5 transition-colors ${entry.mode === 'sign_now' ? 'bg-brand-600 text-white' : 'text-neutral-700 hover:bg-neutral-100'}`}
                                      >
                                        {t('waivers.signNow')}
                                      </button>
                                      <button
                                        type="button"
                                        role="radio"
                                        aria-checked={entry.mode === 'sign_later'}
                                        disabled={submitting}
                                        onClick={() => updateWaiverEntry(slot.key, { mode: 'sign_later' })}
                                        className={`min-h-9 rounded-md px-3 py-1.5 transition-colors ${entry.mode === 'sign_later' ? 'bg-brand-600 text-white' : 'text-neutral-700 hover:bg-neutral-100'}`}
                                      >
                                        {t('waivers.signLater')}
                                      </button>
                                    </div>
                                  </div>

                                  {entry.mode === 'sign_later' ? (
                                    <div className="space-y-3">
                                      <div>
                                        <label htmlFor={`${base}-participant-name`} className="mb-1 block text-sm font-medium text-neutral-800">
                                          {t('waivers.participantName')} <span className="font-normal text-neutral-500">({t('waivers.participantEmailOptional')})</span>
                                        </label>
                                        <input
                                          id={`${base}-participant-name`}
                                          type="text"
                                          autoComplete="off"
                                          value={entry.participant_name}
                                          disabled={submitting}
                                          onChange={e => updateWaiverEntry(slot.key, { participant_name: e.target.value })}
                                          placeholder={t('waivers.participantNamePlaceholder')}
                                          className="input text-base"
                                        />
                                      </div>
                                      <div>
                                        <label htmlFor={`${base}-participant-email`} className="mb-1 block text-sm font-medium text-neutral-800">
                                          {t('waivers.participantEmail')} <span className="font-normal text-neutral-500">({t('waivers.participantEmailOptional')})</span>
                                        </label>
                                        <input
                                          id={`${base}-participant-email`}
                                          type="email"
                                          inputMode="email"
                                          autoComplete="off"
                                          value={entry.participant_email}
                                          disabled={submitting}
                                          aria-invalid={Boolean(err('participant_email'))}
                                          aria-describedby={err('participant_email') ? `${base}-participant-email-error` : undefined}
                                          onChange={e => updateWaiverEntry(slot.key, { participant_email: e.target.value })}
                                          placeholder={t('waivers.participantEmailPlaceholder')}
                                          className={`input text-base ${err('participant_email') ? 'input-error' : ''}`}
                                        />
                                        <p className="mt-1 text-xs text-neutral-600">
                                          {buyerEmail.trim()
                                            ? t('waivers.participantEmailHelp', { email: buyerEmail.trim() })
                                            : t('waivers.participantEmailHelpFallback')}
                                        </p>
                                        {err('participant_email') && (
                                          <p id={`${base}-participant-email-error`} role="alert" className="mt-1 text-sm text-danger-700">{err('participant_email')}</p>
                                        )}
                                      </div>
                                    </div>
                                  ) : (
                                    <div className="space-y-3">
                                      <div>
                                        <label htmlFor={`${base}-participant-name`} className="mb-1 block text-sm font-medium text-neutral-800">
                                          {t('waivers.participantName')}{waiver.required && ' *'}
                                        </label>
                                        <input
                                          id={`${base}-participant-name`}
                                          type="text"
                                          autoComplete="off"
                                          value={entry.participant_name}
                                          disabled={submitting}
                                          aria-invalid={Boolean(err('participant_name'))}
                                          aria-describedby={err('participant_name') ? `${base}-participant-name-error` : undefined}
                                          onChange={e => updateWaiverEntry(slot.key, { participant_name: e.target.value })}
                                          placeholder={t('waivers.participantNamePlaceholder')}
                                          className={`input text-base ${err('participant_name') ? 'input-error' : ''}`}
                                        />
                                        {err('participant_name') && (
                                          <p id={`${base}-participant-name-error`} role="alert" className="mt-1 text-sm text-danger-700">{err('participant_name')}</p>
                                        )}
                                      </div>

                                      <label className="flex min-h-11 items-start gap-2.5 rounded-lg border border-neutral-200 bg-white px-3 py-2 text-sm text-neutral-800">
                                        <input
                                          id={`${base}-is-minor`}
                                          type="checkbox"
                                          checked={entry.is_minor}
                                          disabled={submitting}
                                          onChange={e => updateWaiverEntry(slot.key, { is_minor: e.target.checked })}
                                          className="mt-0.5 h-4 w-4 shrink-0 rounded border-neutral-300 text-brand-600"
                                        />
                                        <span>{t('waivers.isMinor')}</span>
                                      </label>

                                      {entry.is_minor ? (
                                        <div className="space-y-3 rounded-lg border border-amber-200 bg-amber-50/50 p-3">
                                          {waiver.collect_minor_age_mode === 'age' && (
                                            <div>
                                              <label htmlFor={`${base}-minor-age`} className="mb-1 block text-sm font-medium text-neutral-800">
                                                {t('waivers.minorAge')} *
                                              </label>
                                              <input
                                                id={`${base}-minor-age`}
                                                type="number"
                                                inputMode="numeric"
                                                min="0"
                                                max="17"
                                                value={entry.minor_age}
                                                disabled={submitting}
                                                aria-invalid={Boolean(err('minor_age'))}
                                                aria-describedby={err('minor_age') ? `${base}-minor-age-error` : undefined}
                                                onChange={e => updateWaiverEntry(slot.key, { minor_age: e.target.value })}
                                                placeholder={t('waivers.minorAgePlaceholder')}
                                                className={`input text-base ${err('minor_age') ? 'input-error' : ''}`}
                                              />
                                              {err('minor_age') && (
                                                <p id={`${base}-minor-age-error`} role="alert" className="mt-1 text-sm text-danger-700">{err('minor_age')}</p>
                                              )}
                                            </div>
                                          )}

                                          {waiver.collect_minor_age_mode === 'dob' && (
                                            <div>
                                              <label htmlFor={`${base}-minor-date-of-birth`} className="mb-1 block text-sm font-medium text-neutral-800">
                                                {t('waivers.minorDob')} *
                                              </label>
                                              <input
                                                id={`${base}-minor-date-of-birth`}
                                                type="date"
                                                value={entry.minor_date_of_birth}
                                                disabled={submitting}
                                                aria-invalid={Boolean(err('minor_date_of_birth'))}
                                                aria-describedby={err('minor_date_of_birth') ? `${base}-minor-date-of-birth-error` : undefined}
                                                onChange={e => updateWaiverEntry(slot.key, { minor_date_of_birth: e.target.value })}
                                                className={`input text-base ${err('minor_date_of_birth') ? 'input-error' : ''}`}
                                              />
                                              {err('minor_date_of_birth') && (
                                                <p id={`${base}-minor-date-of-birth-error`} role="alert" className="mt-1 text-sm text-danger-700">{err('minor_date_of_birth')}</p>
                                              )}
                                            </div>
                                          )}

                                          <div>
                                            <label htmlFor={`${base}-guardian-name`} className="mb-1 block text-sm font-medium text-neutral-800">
                                              {t('waivers.guardianName')} *
                                            </label>
                                            <input
                                              id={`${base}-guardian-name`}
                                              type="text"
                                              autoComplete="off"
                                              value={entry.guardian_name}
                                              disabled={submitting}
                                              aria-invalid={Boolean(err('guardian_name'))}
                                              aria-describedby={err('guardian_name') ? `${base}-guardian-name-error` : undefined}
                                              onChange={e => updateWaiverEntry(slot.key, { guardian_name: e.target.value })}
                                              placeholder={t('waivers.guardianNamePlaceholder')}
                                              className={`input text-base ${err('guardian_name') ? 'input-error' : ''}`}
                                            />
                                            {err('guardian_name') && (
                                              <p id={`${base}-guardian-name-error`} role="alert" className="mt-1 text-sm text-danger-700">{err('guardian_name')}</p>
                                            )}
                                          </div>

                                          <div>
                                            <label htmlFor={`${base}-guardian-relationship`} className="mb-1 block text-sm font-medium text-neutral-800">
                                              {t('waivers.guardianRelationship')} *
                                            </label>
                                            <input
                                              id={`${base}-guardian-relationship`}
                                              type="text"
                                              autoComplete="off"
                                              value={entry.guardian_relationship}
                                              disabled={submitting}
                                              aria-invalid={Boolean(err('guardian_relationship'))}
                                              aria-describedby={err('guardian_relationship') ? `${base}-guardian-relationship-error` : undefined}
                                              onChange={e => updateWaiverEntry(slot.key, { guardian_relationship: e.target.value })}
                                              placeholder={t('waivers.guardianRelationshipPlaceholder')}
                                              className={`input text-base ${err('guardian_relationship') ? 'input-error' : ''}`}
                                            />
                                            {err('guardian_relationship') && (
                                              <p id={`${base}-guardian-relationship-error`} role="alert" className="mt-1 text-sm text-danger-700">{err('guardian_relationship')}</p>
                                            )}
                                          </div>

                                          <div>
                                            <label htmlFor={`${base}-guardian-signed-name`} className="mb-1 block text-sm font-medium text-neutral-800">
                                              {t('waivers.guardianSignature')} *
                                            </label>
                                            <input
                                              id={`${base}-guardian-signed-name`}
                                              type="text"
                                              autoComplete="off"
                                              value={entry.guardian_signed_name}
                                              disabled={submitting}
                                              aria-invalid={Boolean(err('guardian_signed_name'))}
                                              aria-describedby={err('guardian_signed_name') ? `${base}-guardian-signed-name-error` : undefined}
                                              onChange={e => updateWaiverSignature(slot, waiver, 'guardian_signed_name', e.target.value)}
                                              placeholder={t('waivers.guardianSignaturePlaceholder')}
                                              className={`input text-base italic ${err('guardian_signed_name') ? 'input-error' : ''}`}
                                            />
                                            <p className="mt-1 text-xs text-neutral-600">{t('waivers.esignGuardianConsent', { version: waiver.version })}</p>
                                            {err('guardian_signed_name') && (
                                              <p id={`${base}-guardian-signed-name-error`} role="alert" className="mt-1 text-sm text-danger-700">{err('guardian_signed_name')}</p>
                                            )}
                                          </div>
                                        </div>
                                      ) : (
                                        <div>
                                          <label htmlFor={`${base}-signed-name`} className="mb-1 block text-sm font-medium text-neutral-800">
                                            {t('waivers.typedSignature')}{waiver.required && ' *'}
                                          </label>
                                          <input
                                            id={`${base}-signed-name`}
                                            type="text"
                                            autoComplete="off"
                                            value={entry.signed_name}
                                            disabled={submitting}
                                            aria-invalid={Boolean(err('signed_name'))}
                                            aria-describedby={err('signed_name') ? `${base}-signed-name-error` : undefined}
                                            onChange={e => updateWaiverSignature(slot, waiver, 'signed_name', e.target.value)}
                                            placeholder={t('waivers.typedSignaturePlaceholder')}
                                            className={`input text-base italic ${err('signed_name') ? 'input-error' : ''}`}
                                          />
                                          <p className="mt-1 text-xs text-neutral-600">{t('waivers.esignConsent', { version: waiver.version })}</p>
                                          {err('signed_name') && (
                                            <p id={`${base}-signed-name-error`} role="alert" className="mt-1 text-sm text-danger-700">{err('signed_name')}</p>
                                          )}
                                        </div>
                                      )}
                                    </div>
                                  )}
                                </section>
                              )
                            })}
                          </div>
                        </div>
                      ))}
                    </div>
                  </fieldset>
                )}
                <label htmlFor="platformOptIn" className="my-3 flex items-start gap-3 rounded-xl border border-neutral-200 p-4 text-sm text-neutral-700"><input id="platformOptIn" type="checkbox" checked={platformOptIn} disabled={submitting} onChange={e => setPlatformOptIn(e.target.checked)} className="mt-0.5 h-4 w-4 shrink-0 rounded border-neutral-300 text-brand-600" />{t('emailBase.checkout')}</label>
                <label className="flex items-start gap-3 rounded-xl border border-neutral-200 p-4 text-sm text-neutral-700" htmlFor="marketingOptIn">
                  <input id="marketingOptIn" type="checkbox" checked={marketingOptIn} onChange={event => setMarketingOptIn(event.target.checked)} disabled={submitting} className="mt-0.5 h-4 w-4 rounded border-neutral-300 text-brand-600" />
                  <span>{t('buyer.Checkout.marketingOptIn', { organizer: event.organizer?.business_name?.trim() || event.seller?.seller_name?.trim() || 'the organizer' })}</span>
                </label>
                {activeAgeEntries.length > 0 && (
                  <AgeDisclosureSection
                    disclosure={event.age_disclosure}
                    entries={activeAgeEntries}
                    checked={ageAcknowledged}
                    onChange={(checked) => {
                      setAcknowledgedAgeScopeKey(checked && activeAgeScopeKey ? activeAgeScopeKey : null)
                      if (checked) setAgeRefreshNotice(null)
                      setFormErrors(previous => ({ ...previous, age: null }))
                    }}
                    error={formErrors.age}
                    disabled={submitting}
                    refreshNotice={ageRefreshNotice}
                  />
                )}
                <div>
                  <label className="flex min-h-11 items-start gap-3 rounded-xl border border-neutral-200 p-3 text-sm text-neutral-600" htmlFor="termsAccepted">
                    <input
                      id="termsAccepted"
                      aria-invalid={Boolean(formErrors.terms)}
                      aria-describedby={formErrors.terms ? 'buyer-terms-error' : undefined}
                      type="checkbox"
                      checked={termsAccepted}
                      onChange={(event) => {
                        setTermsAccepted(event.target.checked)
                        setFormErrors(previous => ({ ...previous, terms: null }))
                      }}
                      className="mt-0.5 h-4 w-4 rounded border-neutral-300 text-brand-600 focus:ring-brand-500"
                      disabled={submitting}
                    />
                    <span><Trans t={t} i18nKey="buyer.Checkout.termsAgreement" components={{
                      buyerTerms: <Link className="text-brand-700 underline" to="/policies/buyer-terms" target="_blank" />,
                      refundPolicy: <Link className="text-brand-700 underline" to="/policies/refunds" target="_blank" />,
                      privacyPolicy: <Link className="text-brand-700 underline" to="/policies/privacy" target="_blank" />,
                    }} /></span>
                  </label>
                  {formErrors.terms && <p id="buyer-terms-error" className="text-danger-700 text-sm mt-1" role="alert">{formErrors.terms}</p>}
                </div>
              </div>
              {import.meta.env.VITE_HAFAPASS_DEMO_DATA === '1' ? (
                <DemoCheckoutNotice />
              ) : (
                <PaidCheckoutGate active={paidCheckoutAdminOnly}>
                {busyStatus}
                <button type="submit" disabled={submitting || checkoutExpired || pricingConflict?.code === 'sales_closed' || Boolean(carriedCheck)} className="w-full mt-6 btn-primary text-base !py-4 transition-colors duration-150">
                  {submitting
                    ? (isSimulate || displayedTotal === 0 ? t('checkout.placingOrder') : t('checkout.settingUpPayment'))
                    : t('buyer.Checkout.placeOrderTotal', { action: displayedTotal === 0 && !isSimulate ? (isCatalogOnly ? t('checkout.placeOrder') : t('checkout.getFreeTickets')) : isSimulate ? t('checkout.placeOrder') : t('checkout.continueToPayment'), total: formatPrice(displayedTotal) })}
                </button>
                </PaidCheckoutGate>
              )}
            </form>
          </div>
        )}

        {/* Step 2: Payment */}
        {import.meta.env.VITE_HAFAPASS_DEMO_DATA !== '1' && step === 'payment' && clientSecret && stripePublishableKey && (
          <div className="rounded-2xl border border-neutral-200 bg-white p-5 sm:p-6 mb-6">
            <div className="flex flex-wrap items-center justify-between gap-3 mb-2">
              <h2 className="text-base font-semibold text-neutral-900">{t('buyer.Checkout.payment')}</h2>
              <button disabled={submitting} onClick={async () => {
                const context = captureContext()
                const cancelId = ++activeSubmitRef.current
                const cancellingOrderId = orderId
                const viewCurrent = () => contextCurrent(context) && activeSubmitRef.current === cancelId
                const current = () => {
                  try { return viewCurrent() && getActiveCheckout(slug) === String(cancellingOrderId) && !getCheckoutAttempt(slug) }
                  catch { return false }
                }
                if (!current() || !paymentContext.current || !contextCurrent(paymentContext.current)
                  || paymentContext.current.orderId !== String(cancellingOrderId)) return
                setSubmitting(true)
                setSubmitError(null)
                try {
                  const response = await apiClient.post(`/orders/${cancellingOrderId}/cancel`, {}, { headers: orderAccessHeaders(cancellingOrderId) })
                  if (response.data?.status !== 'cancelled') throw new Error('Cancellation outcome is not confirmed')
                  if (!viewCurrent()) return
                  // Server cancellation is authoritative for this rendered order.
                  // Stop payment even when browser storage cannot be read/cleared;
                  // preserve any newer saved checkout rather than overwriting it.
                  paymentContext.current = null
                  setClientSecret(null)
                  setStripePublishableKey(null)
                  let cleared = false
                  try { cleared = current() && clearActiveCheckout(slug, cancellingOrderId) } catch { /* Preserve surviving recovery data. */ }
                  if (!cleared) {
                    setCancelledCleanupRequired(true)
                    setError(t('buyer.Checkout.yourOrderWasCancelledButThisPageCould'))
                    return
                  }
                  if (checkoutRecovered) {
                    // Recovery has the server order, not the original editable
                    // selection and buyer form. Re-select against fresh inventory.
                    navigate(eventPath, eventPathNavOptionsRef.current)
                    return
                  }
                  invalidateEventSync()
                  setAgeRefreshVersion(version => version + 1)
                  setStep('info')
                  setClientSecret(null)
                  setStripePublishableKey(null)
                  setOrderId(null)
                  setOrderData(null)
                } catch (err) {
                  if (current()) setSubmitError(buyerApiErrorMessage(err, t('buyer.Checkout.weCouldNotConfirmCancellationPleaseRefreshThis'), t, { language }))
                } finally { if (viewCurrent()) setSubmitting(false) }
              }}
                className="min-h-11 text-sm font-medium text-brand-800 hover:text-brand-900">{t('checkout.editInfo')}</button>
            </div>
            <p className="mb-4 text-sm text-neutral-600">{t('checkout.cancelAndEditExplanation')}</p>
            {submitError && <p role="alert" className="mb-4 text-sm text-red-700">{submitError}</p>}
            <div className="bg-neutral-50 rounded-xl p-3 mb-4 text-sm text-neutral-600">
              <span className="font-medium">{orderData?.buyer_name}</span> &middot; {orderData?.buyer_email}
            </div>
            {countdownLabel && (
              <div className={`mb-4 flex items-center gap-2 rounded-xl border px-3 py-2.5 text-sm ${checkoutExpired ? 'border-red-200 bg-red-50 text-red-700' : 'border-amber-200 bg-amber-50 text-amber-800'}`}>
                <Timer className="h-4 w-4" />
                {checkoutExpired
                  ? t(isCatalogOnly ? 'buyer.Checkout.yourOrderHoldExpired' : 'buyer.Checkout.yourTicketHoldExpiredReturnToTheEvent')
                  : t(isCatalogOnly ? 'buyer.Checkout.orderHeldFor' : 'buyer.Checkout.ticketsHeldFor', { value1: countdownLabel })}
              </div>
            )}
            {checkoutExpired && !submitting && (
              <Link to={eventPath} replace state={eventPathState} className="btn-primary mb-4 w-full">{t('buyer.Checkout.backToEvent')}</Link>
            )}
            <PaymentModeBanner mode={paymentMode} />
            <div className="relative z-[60]">
              <StripeProvider publishableKey={stripePublishableKey} clientSecret={clientSecret} stripeAccount={stripeAccount}>
                {/* A payment already in flight (or in a 3D Secure check) must finish
                    on this form; the server refunds a capture after the hold. */}
                {(!checkoutExpired || submitting) && (
                  <PaymentForm
                    totalCents={displayedTotal}
                    returnUrl={`${window.location.origin}/orders/${orderId}/confirmation`}
                    onSuccess={handlePaymentSuccess}
                    submitting={submitting}
                    setSubmitting={setSubmitting}
                  />
                )}
              </StripeProvider>
            </div>
          </div>
        )}

      </div>
    </div>
  )
}


function CheckoutSupport() {
  const { t } = useTranslation()
  const support = useSupportContact()
  return <div className="mx-auto flex max-w-2xl flex-wrap items-center justify-center gap-x-3 px-4 pb-8 text-sm text-content-muted">
    <span>{t('checkout.needHelp')}</span>
    <a href={support.mailto()} className="inline-flex min-h-11 items-center rounded font-medium text-brand-800 underline underline-offset-4">{t('footer.contactSupport')}</a>
    {support.tel && <a href={support.tel} className="inline-flex min-h-11 items-center rounded text-brand-800 underline underline-offset-4">{support.phone}</a>}
  </div>
}
