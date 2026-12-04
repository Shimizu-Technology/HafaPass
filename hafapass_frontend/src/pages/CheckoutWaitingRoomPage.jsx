import { useEffect, useId, useRef, useState } from 'react'
import { Link, useLocation, useNavigate, useParams } from 'react-router-dom'
import { useTranslation } from 'react-i18next'
import apiClient from '../api/client'
import SEO from '../components/SEO'
import {
  clearWaitingRoomAdmission,
  clearWaitingRoomBestPosition,
  saveWaitingRoomAdmission,
  updateWaitingRoomProgress,
  waitingRoomVisitorId,
} from '../utils/checkoutWaitingRoom'
import {
  capturePromoterRef,
  createPartnerRefCarry,
  isValidPartnerRefCarry,
  parsePromoterRef,
  promoterRefEntryFor,
  validationMatchesTarget,
  waitingRoomCarrySearch,
} from '../utils/marketplaceAttribution'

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

function resolveWaitingRoomCarryOutcome(search, target, validation) {
  const incomingRef = parsePromoterRef(search)
  const priorEntry = promoterRefEntryFor(target)
  if (incomingRef) {
    if (validationMatchesTarget(validation, target, incomingRef)) {
      if (validation.status === 'valid') {
        const code = validation.code || incomingRef
        return {
          ref: code,
          dropInvalidRef: false,
          carry: createPartnerRefCarry({
            eventId: target.eventId,
            slug: target.slug,
            ref: code,
            capturedAt: validation.capturedAt || priorEntry?.captured_at,
            validated: true,
          }),
        }
      }
      if (validation.status === 'invalid') {
        return {
          ref: priorEntry?.code || null,
          dropInvalidRef: true,
          carry: priorEntry
            ? createPartnerRefCarry({
              eventId: target.eventId,
              slug: target.slug,
              ref: priorEntry.code,
              capturedAt: priorEntry.captured_at,
              validated: true,
            })
            : null,
        }
      }
      if (validation.status === 'unavailable') {
        return { ref: incomingRef, dropInvalidRef: false, carry: null }
      }
    }
    return { ref: incomingRef, dropInvalidRef: false, carry: null }
  }
  return {
    ref: priorEntry?.code || null,
    dropInvalidRef: false,
    carry: priorEntry
      ? createPartnerRefCarry({
        eventId: target.eventId,
        slug: target.slug,
        ref: priorEntry.code,
        capturedAt: priorEntry.captured_at,
        validated: true,
      })
      : null,
  }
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
  const [refValidation, setRefValidation] = useState(null)
  const refValidationRef = useRef(null)
  const lastCaptureKeyRef = useRef(null)
  const [error, setError] = useState(null)
  const [placeLost, setPlaceLost] = useState(false)
  const [retryAt, setRetryAt] = useState(0)
  const [retrySeconds, setRetrySeconds] = useState(0)
  const refresh = useRef(null)
  const eventTitle = (selectionMatchesSlug ? selection.event.title : null) || entry?.title
  const resolvedEventId = (selectionMatchesSlug ? selection.event.id : null) ?? entry?.event_id ?? null
  const resolvedPreviousSlugs = entry?.previous_slugs || (selectionMatchesSlug ? selection.event.previous_slugs : null)
  const resolvedRedirectedFrom = entry?.redirected_from || (selectionMatchesSlug ? selection.event.redirected_from : null)
  const urlRef = parsePromoterRef(location.search)
  const activeValidation = validationMatchesTarget(
    refValidation,
    { slug: entry?.slug || slug, eventId: resolvedEventId, previousSlugs: resolvedPreviousSlugs, redirectedFrom: resolvedRedirectedFrom },
    urlRef,
  ) ? refValidation : null
  refValidationRef.current = activeValidation

  useEffect(() => {
    setEntryState(null)
    setError(null)
    setPlaceLost(false)
    setRetryAt(0)
    setRetrySeconds(0)
  }, [slug])

  useEffect(() => {
    setRefValidation(null)
    refValidationRef.current = null
    lastCaptureKeyRef.current = null
  }, [slug, urlRef])

  useEffect(() => {
    if (!urlRef) return undefined
    const captureKey = `${slug}|${urlRef}`
    const carried = location.state?.partnerRefCarry
    const validCarry = isValidPartnerRefCarry(carried, { eventId: resolvedEventId, ref: urlRef })
    if (lastCaptureKeyRef.current === captureKey && !validCarry) return undefined
    lastCaptureKeyRef.current = captureKey

    let active = true
    capturePromoterRef(location.search, slug, {
      eventId: resolvedEventId,
      previousSlugs: resolvedPreviousSlugs,
      redirectedFrom: resolvedRedirectedFrom,
      carried,
      apiClient,
      onValidated: outcome => {
        if (!active) return
        refValidationRef.current = outcome
        setRefValidation(outcome)
      },
    })
    return () => { active = false }
  }, [location.search, location.state?.partnerRefCarry, slug, urlRef, resolvedEventId, resolvedPreviousSlugs, resolvedRedirectedFrom])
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
        let { data } = rejoin ? await apiClient.post(path, {}, config) : await apiClient.get(path, config)
        if (!rejoin && !needsRejoin && data.status === 'rejoin' && !data.place_lost && !abort.signal.aborted) {
          clearWaitingRoomBestPosition(slug)
          const joined = await apiClient.post(path, {}, config)
          data = joined.data
        }
        if (abort.signal.aborted) return
        clearRetryWindow()
        setError(null)
        if (data.status === 'admitted' || data.status === 'disabled') {
          const destination = data.slug || slug
          const destinationEventId = data.event_id ?? (selectionMatchesSlug ? selection?.event?.id : null) ?? null
          const destinationTarget = {
            slug: destination,
            eventId: destinationEventId,
            previousSlugs: data.previous_slugs || (selectionMatchesSlug ? selection?.event?.previous_slugs : null),
            redirectedFrom: data.redirected_from || (destination !== slug ? slug : null),
          }
          clearWaitingRoomBestPosition(slug)
          if (destination !== slug) clearWaitingRoomBestPosition(destination)
          if (data.status === 'admitted') saveWaitingRoomAdmission(destination, data)
          else clearWaitingRoomAdmission(destination)

          const { ref: carryRef, dropInvalidRef, carry: nextCarry } = resolveWaitingRoomCarryOutcome(location.search, destinationTarget, refValidationRef.current)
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
            if (nextCarry) baseState.partnerRefCarry = nextCarry
            else delete baseState.partnerRefCarry
            navigate(`/checkout/${slug}${carrySearch}`, { replace: true, state: baseState })
          } else {
            navigate(`/events/${destination}${carrySearch}#tickets`, {
              replace: true,
              state: nextCarry ? { partnerRefCarry: nextCarry } : undefined,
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
  }, [slug, location.search, selection, selectionMatchesSlug, navigate])

  const retryCoolingDown = retrySeconds > 0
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
        <p role="status" className="mt-6 text-lg font-semibold tabular-nums text-neutral-950">
          {statusText}
        </p>
        {waitEstimateLabel && (
          <p className="mt-1 text-sm font-medium tabular-nums text-neutral-800">{waitEstimateLabel}</p>
        )}
        <p className="mt-2 text-sm text-neutral-700">{t('checkoutWaitingRoom.description')}</p>
        {salesOpenLabel && <p className="mt-2 text-sm font-medium text-neutral-900">
          {t('checkoutWaitingRoom.salesOpenAt', { date: salesOpenLabel })}
        </p>}
        {error && <p role="alert" className="mt-4 text-sm text-red-700">{t(`checkoutWaitingRoom.${error}`)}</p>}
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
          const backOutcome = resolveWaitingRoomCarryOutcome(location.search, {
            slug: entry?.slug || slug,
            eventId: resolvedEventId,
            previousSlugs: resolvedPreviousSlugs,
            redirectedFrom: resolvedRedirectedFrom,
          }, activeValidation)
          return (
            <Link
              to={`/events/${slug}${waitingRoomCarrySearch(location.search, {
                ref: backOutcome.ref,
                dropInvalidRef: backOutcome.dropInvalidRef,
              })}`}
              state={backOutcome.carry ? { partnerRefCarry: backOutcome.carry } : undefined}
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
