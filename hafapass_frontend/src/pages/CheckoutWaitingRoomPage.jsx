import { useEffect, useId, useRef, useState } from 'react'
import { Link, useLocation, useNavigate, useParams } from 'react-router-dom'
import { useTranslation } from 'react-i18next'
import apiClient from '../api/client'
import SEO from '../components/SEO'
import { TICKET_SELECTION_UNAVAILABLE } from '../utils/ticketPricing'
import {
  clearWaitingRoomAdmission,
  clearWaitingRoomBestPosition,
  saveWaitingRoomAdmission,
  updateWaitingRoomProgress,
  waitingRoomVisitorId,
} from '../utils/checkoutWaitingRoom'
import {
  confirmApiEventIdentity,
  getConfirmedApiEventIdentity,
  resolvePartnerNavigation,
  waitingRoomCarrySearch,
} from '../utils/marketplaceAttribution'
import usePartnerRefValidation from '../hooks/usePartnerRefValidation'

function formatBandWaitEstimate(band, rate, beforeSalesOpen, t) {
  if (!band || !Number.isFinite(rate) || rate <= 0) return null
  const suffix = beforeSalesOpen ? 'AfterOpen' : ''
  if (band.max) {
    const minMinutes = Math.max(1, Math.round(band.min / rate / 60))
    const maxMinutes = Math.max(minMinutes, Math.ceil(band.max / rate / 60))
    if (minMinutes === maxMinutes) {
      return t(`checkoutWaitingRoom.estimatedWaitAbout${suffix}`, { count: minMinutes })
    }
    return t(`checkoutWaitingRoom.estimatedWaitRange${suffix}`, { min: minMinutes, max: maxMinutes })
  }
  const minMinutes = Math.floor(band.min / rate / 60)
  if (minMinutes >= 1) {
    return t(`checkoutWaitingRoom.estimatedWaitMoreThan${suffix}`, { count: minMinutes })
  }
  return t(`checkoutWaitingRoom.estimatedWaitAbout${suffix}`, { count: 1 })
}

export default function CheckoutWaitingRoomPage() {
  const { slug } = useParams()
  const location = useLocation()
  const navigate = useNavigate()
  const { t, i18n } = useTranslation()
  const retryNoticeId = useId()
  const selection = location.state
  const selectionMatchesSlug = Boolean(
    selection?.event && (selection.event.slug === slug || selection.event.redirected_from === slug),
  )
  const [entryState, setEntryState] = useState(null)
  const entry = entryState?.requestedSlug === slug ? entryState.data : null
  const [error, setError] = useState(null)
  const [placeLost, setPlaceLost] = useState(false)
  const [retryAt, setRetryAt] = useState(0)
  const [retrySeconds, setRetrySeconds] = useState(0)
  const refresh = useRef(null)
  const eventTitle = (selectionMatchesSlug ? selection.event.title : null) || entry?.title
  const confirmedForSlug = getConfirmedApiEventIdentity(slug)
  const confirmedMatchesEntry = confirmedForSlug && (entry?.event_id == null || String(confirmedForSlug.eventId) === String(entry.event_id))
    ? confirmedForSlug
    : null
  const resolvedEventId = entry?.event_id ?? confirmedMatchesEntry?.eventId ?? null
  const resolvedSlug = entry?.slug || confirmedMatchesEntry?.slug || slug
  const resolvedPreviousSlugs = entry?.previous_slugs ?? confirmedMatchesEntry?.previousSlugs ?? null
  const resolvedRedirectedFrom = entry?.redirected_from
    ?? (entry?.slug && entry.slug !== slug ? slug : null)
    ?? confirmedMatchesEntry?.redirectedFrom
    ?? null
  const {
    validation: activeValidation,
    handoff: activeRefHandoff,
    getLatestValidation: getLatestRefValidation,
    getActiveHandoff: getActiveRefHandoff,
    awaitPendingValidation: awaitPendingRefValidation,
  } = usePartnerRefValidation({
    search: location.search,
    routeSlug: slug,
    eventSlug: resolvedSlug,
    eventId: resolvedEventId,
    previousSlugs: resolvedPreviousSlugs,
    redirectedFrom: resolvedRedirectedFrom,
    carried: location.state?.partnerRefCarry,
    handoff: location.state?.partnerRefHandoff,
    apiClient,
  })

  useEffect(() => {
    setEntryState(null)
    setError(null)
    setPlaceLost(false)
    setRetryAt(0)
    setRetrySeconds(0)
  }, [slug])
  const salesOpenAt = entry?.sales_open_at && Date.parse(entry.sales_open_at)
  const salesOpenLabel = Number.isFinite(salesOpenAt) && new Intl.DateTimeFormat(i18n.resolvedLanguage, {
    timeZone: 'Pacific/Guam', month: 'short', day: 'numeric', hour: 'numeric', minute: '2-digit',
  }).format(salesOpenAt)

  useEffect(() => {
    if (!retryAt) {
      setRetrySeconds(0)
      return undefined
    }
    const updateCountdown = () => {
      const remaining = Math.ceil((retryAt - Date.now()) / 1_000)
      if (remaining <= 0) {
        setRetrySeconds(0)
        setRetryAt(0)
        return false
      }
      setRetrySeconds(remaining)
      return true
    }
    if (!updateCountdown()) return undefined
    const interval = setInterval(() => {
      if (!updateCountdown()) clearInterval(interval)
    }, 1_000)
    return () => clearInterval(interval)
  }, [retryAt])

  useEffect(() => {
    const abort = new AbortController()
    const config = { signal: abort.signal, headers: { 'X-Waiting-Room-Id': waitingRoomVisitorId() } }
    const path = `/events/${encodeURIComponent(slug)}/waiting_room`
    const ticketTypeIds = Array.isArray(selection?.lineItems) ? selection.lineItems.map(item => item.ticket_type_id) : []
    const cart = ticketTypeIds.length ? { ticket_type_ids: ticketTypeIds } : {}
    let timer
    let pending = false
    let needsRejoin = false
    let retryAtMs = 0

    const clearRetryWindow = () => {
      retryAtMs = 0
      setRetryAt(0)
      setRetrySeconds(0)
    }

    const poll = async (rejoin = false) => {
      if (pending || abort.signal.aborted || Date.now() < retryAtMs) return

      clearTimeout(timer)
      pending = true
      if (rejoin) clearWaitingRoomBestPosition(slug)
      try {
        let { data } = rejoin ? await apiClient.post(path, cart, config)
          : await apiClient.get(path, ticketTypeIds.length ? { ...config, params: cart } : config)
        if (!rejoin && !needsRejoin && data.status === 'rejoin' && !data.place_lost && !abort.signal.aborted) {
          clearWaitingRoomBestPosition(slug)
          const joined = await apiClient.post(path, cart, config)
          data = joined.data
        }
        if (abort.signal.aborted) return
        clearRetryWindow()
        setError(null)
        if (data.event_id != null) {
          confirmApiEventIdentity({
            eventId: data.event_id,
            slug: data.slug || slug,
            previousSlugs: data.previous_slugs,
            redirectedFrom: data.redirected_from || (data.slug && data.slug !== slug ? slug : null),
          })
        }
        if (data.status === 'admitted' || data.status === 'disabled') {
          const destination = data.slug || slug
          const apiConfirmed = getConfirmedApiEventIdentity(destination) || getConfirmedApiEventIdentity(slug)
          const destinationEventId = data.event_id ?? apiConfirmed?.eventId ?? null
          const matchingConfirmed = apiConfirmed && (destinationEventId == null || String(apiConfirmed.eventId) === String(destinationEventId))
            ? apiConfirmed
            : null
          const destinationTarget = {
            slug: destination,
            eventId: destinationEventId,
            previousSlugs: data.previous_slugs ?? matchingConfirmed?.previousSlugs ?? null,
            redirectedFrom: data.redirected_from ?? (destination !== slug ? slug : null) ?? matchingConfirmed?.redirectedFrom ?? null,
          }
          const latestRefValidation = (await awaitPendingRefValidation(destinationTarget)) || getLatestRefValidation()
          if (abort.signal.aborted) return
          clearWaitingRoomBestPosition(slug)
          if (destination !== slug) clearWaitingRoomBestPosition(destination)
          if (data.status === 'admitted') saveWaitingRoomAdmission(destination, data)
          else clearWaitingRoomAdmission(destination)

          const { ref: carryRef, dropInvalidRef, carry: nextCarry } = resolvePartnerNavigation(
            location.search,
            destinationTarget,
            latestRefValidation,
            { eventId: destinationEventId, carried: selection?.partnerRefCarry, handoff: selection?.partnerRefHandoff },
          )
          const nextHandoff = !nextCarry && !dropInvalidRef && carryRef
            ? getActiveRefHandoff(destinationTarget, carryRef)
            : null
          const carrySearch = waitingRoomCarrySearch(location.search, {
            ref: carryRef,
            dropInvalidRef,
          })

          const freshSeatHold = !selection?.seatHoldToken || Date.parse(selection.seatHoldExpiresAt) > Date.now()
          const hasSelection = Boolean(selectionMatchesSlug && (selection?.lineItems?.length || (selection?.catalogSelections && Object.values(selection.catalogSelections).some(v => v?.quantity > 0))))
          if (destination === slug && hasSelection && freshSeatHold) {
            const baseState = data.status === 'disabled' && selection.event
              ? { ...selection, event: { ...selection.event, checkout_waiting_room_enabled: false } }
              : { ...selection }
            if (nextCarry) {
              baseState.partnerRefCarry = nextCarry
              delete baseState.partnerRefHandoff
            } else {
              delete baseState.partnerRefCarry
              if (nextHandoff) baseState.partnerRefHandoff = nextHandoff
              else delete baseState.partnerRefHandoff
            }
            navigate(`/checkout/${slug}${carrySearch}`, { replace: true, state: baseState })
          } else {
            const destState = nextCarry
              ? { partnerRefCarry: nextCarry }
              : nextHandoff
                ? { partnerRefHandoff: nextHandoff }
                : undefined
            navigate(`/events/${destination}${carrySearch}#tickets`, {
              replace: true,
              state: destState,
            })
          }
          return
        }
        if (data.status === 'rejoin') {
          clearWaitingRoomBestPosition(slug)
          setEntryState(null)
          setPlaceLost(true)
          needsRejoin = true
          // Keep checking whether the room has been turned off.
          timer = setTimeout(() => { void poll() }, 15_000)
          return
        }

        needsRejoin = false
        setPlaceLost(false)
        const progress = updateWaitingRoomProgress(slug, data)
        setEntryState({ requestedSlug: slug, data: { ...data, ...progress } })
        // An older API can omit the interval during a rolling deploy.
        const delay = typeof data.poll_after === 'number' ? data.poll_after : 2 + Math.random()
        timer = setTimeout(() => { void poll() }, delay * 1_000)
      } catch (failure) {
        if (abort.signal.aborted) return
        if (failure.response?.data?.code === TICKET_SELECTION_UNAVAILABLE) {
          setEntryState(null)
          setPlaceLost(false)
          clearRetryWindow()
          setError('ticketSelectionUnavailable')
          abort.abort()
          return
        }
        const networkLimited = failure.response?.data?.code === 'waiting_room_network_limit'
        setError(networkLimited ? 'networkLimit' : 'pollError')
        if (failure.response?.status === 404) {
          clearRetryWindow()
          return
        }
        const rawRetryAfter = failure.response?.headers?.['retry-after'] ?? failure.response?.data?.retry_after
        const parsedRetryAfter = Number(rawRetryAfter)
        const retryAfter = Number.isFinite(parsedRetryAfter) && parsedRetryAfter > 0 ? parsedRetryAfter : 0
        const delay = Math.max(5, retryAfter) * 1_000
        if (retryAfter > 0) {
          retryAtMs = Date.now() + retryAfter * 1_000
          setRetryAt(retryAtMs)
          setRetrySeconds(Math.ceil(retryAfter))
        } else {
          clearRetryWindow()
        }
        timer = setTimeout(() => {
          clearRetryWindow()
          void poll(rejoin)
        }, delay)
      } finally {
        pending = false
      }
    }

    const resume = () => { if (document.visibilityState === 'visible') void poll() }
    refresh.current = poll
    window.addEventListener('focus', resume)
    window.addEventListener('pageshow', resume)
    document.addEventListener('visibilitychange', resume)
    void poll()
    return () => {
      abort.abort()
      clearTimeout(timer)
      refresh.current = null
      window.removeEventListener('focus', resume)
      window.removeEventListener('pageshow', resume)
      document.removeEventListener('visibilitychange', resume)
    }
  }, [slug, location.search, selection, selectionMatchesSlug, navigate, getLatestRefValidation, getActiveRefHandoff, awaitPendingRefValidation])

  const retryCoolingDown = retrySeconds > 0
  const selectionUnavailable = error === 'ticketSelectionUnavailable'
  const showAction = placeLost || error === 'pollError'
  const numberFormatter = new Intl.NumberFormat(i18n.resolvedLanguage)
  const statusText = (() => {
    if (placeLost) return t('checkoutWaitingRoom.placeLost')
    if (entry) {
      if (entry.position) {
        return t('checkoutWaitingRoom.position', { position: entry.position })
      }
      if (entry.position_band) {
        if (entry.position_band.max) {
          return t('checkoutWaitingRoom.positionBand', {
            min: numberFormatter.format(entry.position_band.min),
            max: numberFormatter.format(entry.position_band.max),
          })
        }
        return t('checkoutWaitingRoom.positionMoreThan', {
          min: numberFormatter.format(entry.position_band.min),
        })
      }
      return t('checkoutWaitingRoom.inLine')
    }
    return !error ? t('checkoutWaitingRoom.joining') : ''
  })()
  const waitEstimateLabel = !placeLost && entry && !entry.position
    ? formatBandWaitEstimate(entry.position_band, entry.admissions_per_second, Boolean(salesOpenLabel), t)
    : null

  return (
    <div className="mx-auto max-w-lg px-4 py-10 sm:py-16">
      <SEO title={t('checkoutWaitingRoom.title')} noIndex />
      <div className="card p-5 sm:p-8">
        <h1 className="font-display text-3xl font-semibold text-neutral-950">{t('checkoutWaitingRoom.title')}</h1>
        {eventTitle && <p className="mt-2 break-words text-neutral-700">{eventTitle}</p>}
        {statusText && <p role="status" className="mt-6 text-lg font-semibold tabular-nums text-neutral-950">
          {statusText}
        </p>}
        {waitEstimateLabel && (
          <p className="mt-1 text-sm font-medium tabular-nums text-neutral-800">{waitEstimateLabel}</p>
        )}
        {!selectionUnavailable && <p className="mt-2 text-sm text-neutral-700">{t('checkoutWaitingRoom.description')}</p>}
        {salesOpenLabel && <p className="mt-2 text-sm font-medium text-neutral-900">
          {t('checkoutWaitingRoom.salesOpenAt', { date: salesOpenLabel })}
        </p>}
        {error && <p role="alert" className="mt-4 text-sm text-red-700">{selectionUnavailable
          ? t('checkout.ticketSelectionUnavailable') : t(`checkoutWaitingRoom.${error}`)}</p>}
        {retryCoolingDown && (
          <p id={retryNoticeId} className="mt-2 text-sm tabular-nums text-neutral-700">
            {t('checkoutWaitingRoom.retryCooldown', { count: retrySeconds })}
          </p>
        )}
        {showAction && (
          <button
            type="button"
            className="btn-secondary mt-2 min-h-11 aria-disabled:cursor-not-allowed aria-disabled:opacity-60"
            aria-disabled={retryCoolingDown || undefined}
            aria-describedby={retryCoolingDown ? retryNoticeId : undefined}
            onClick={() => {
              if (retryCoolingDown) return
              void refresh.current?.(placeLost)
            }}
          >
            {t(placeLost ? 'checkoutWaitingRoom.rejoin' : 'checkoutWaitingRoom.tryAgain')}
          </button>
        )}
        {(() => {
          const backOutcome = resolvePartnerNavigation(
            location.search,
            {
              slug: resolvedSlug,
              eventId: resolvedEventId,
              previousSlugs: resolvedPreviousSlugs,
              redirectedFrom: resolvedRedirectedFrom,
            },
            activeValidation,
            { eventId: resolvedEventId, carried: selection?.partnerRefCarry, handoff: selection?.partnerRefHandoff },
          )
          const backHandoff = !backOutcome.carry && !backOutcome.dropInvalidRef && backOutcome.ref
            ? activeRefHandoff
            : null
          const backState = backOutcome.carry
            ? { partnerRefCarry: backOutcome.carry }
            : backHandoff
              ? { partnerRefHandoff: backHandoff }
              : undefined
          const backParams = new URLSearchParams(waitingRoomCarrySearch(location.search, {
            ref: backOutcome.ref,
            dropInvalidRef: backOutcome.dropInvalidRef,
          }))
          // A paused selection returns to the event with its waitlist offer reopened.
          if (selectionUnavailable && selection?.waitlistOfferToken) backParams.set('waitlist_offer', selection.waitlistOfferToken)
          return (
            <Link
              to={`/events/${slug}${backParams.size ? `?${backParams}` : ''}`}
              state={{ ...backState, browseFrom: selection?.browseFrom }}
              className="mt-4 inline-flex min-h-11 items-center font-semibold text-brand-700 underline"
            >
              {t('checkout.backToEvent')}
            </Link>
          )
        })()}
      </div>
    </div>
  )
}
