import { useEffect, useId, useRef, useState } from 'react'
import { Link, useLocation, useNavigate, useParams } from 'react-router-dom'
import { useTranslation } from 'react-i18next'
import apiClient from '../api/client'
import SEO from '../components/SEO'
import {
  clearWaitingRoomAdmission,
  clearWaitingRoomBestPosition,
  saveWaitingRoomAdmission,
  updateWaitingRoomBestPosition,
  waitingRoomVisitorId,
} from '../utils/checkoutWaitingRoom'

export default function CheckoutWaitingRoomPage() {
  const { slug } = useParams()
  const location = useLocation()
  const navigate = useNavigate()
  const { t, i18n } = useTranslation()
  const retryNoticeId = useId()
  const selection = location.state
  const [entry, setEntry] = useState(null)
  const [error, setError] = useState(null)
  const [placeLost, setPlaceLost] = useState(false)
  const [retryAt, setRetryAt] = useState(0)
  const [retrySeconds, setRetrySeconds] = useState(0)
  const refresh = useRef(null)
  const eventTitle = selection?.event?.title || entry?.title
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
          const joined = await apiClient.post(path, {}, config)
          data = joined.data
        }
        if (abort.signal.aborted) return
        clearRetryWindow()
        setError(null)
        if (data.status === 'admitted' || data.status === 'disabled') {
          const destination = data.slug || slug
          clearWaitingRoomBestPosition(slug)
          if (destination !== slug) clearWaitingRoomBestPosition(destination)
          if (data.status === 'admitted') saveWaitingRoomAdmission(destination, data)
          else clearWaitingRoomAdmission(destination)

          const freshSeatHold = !selection?.seatHoldToken || Date.parse(selection.seatHoldExpiresAt) > Date.now()
          if (destination === slug && selection?.lineItems?.length && freshSeatHold) {
            const state = data.status === 'disabled' && selection.event
              ? { ...selection, event: { ...selection.event, checkout_waiting_room_enabled: false } }
              : selection
            navigate(`/checkout/${slug}${location.search}`, { replace: true, state })
          } else {
            navigate(`/events/${destination}${location.search}#tickets`, { replace: true })
          }
          return
        }
        if (data.status === 'rejoin') {
          clearWaitingRoomBestPosition(slug)
          setEntry(null)
          setPlaceLost(true)
          needsRejoin = true
          // Keep checking whether the room has been turned off.
          timer = setTimeout(() => { void poll() }, 15_000)
          return
        }

        needsRejoin = false
        setPlaceLost(false)
        const position = updateWaitingRoomBestPosition(slug, data.position)
        setEntry({ ...data, position })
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
  }, [slug, location.search, selection, navigate])

  const retryCoolingDown = retrySeconds > 0
  const showAction = placeLost || error === 'pollError'

  return (
    <div className="mx-auto max-w-lg px-4 py-10 sm:py-16">
      <SEO title={t('checkoutWaitingRoom.title')} noIndex />
      <div className="card p-5 sm:p-8">
        <h1 className="font-display text-3xl font-semibold text-neutral-950">{t('checkoutWaitingRoom.title')}</h1>
        {eventTitle && <p className="mt-2 break-words text-neutral-700">{eventTitle}</p>}
        <p role="status" className="mt-6 text-lg font-semibold tabular-nums text-neutral-950">
          {placeLost && t('checkoutWaitingRoom.placeLost')}
          {!placeLost && entry && (entry.position
            ? t('checkoutWaitingRoom.position', { position: entry.position })
            : t('checkoutWaitingRoom.inLine'))}
          {!placeLost && !entry && !error && t('checkoutWaitingRoom.joining')}
        </p>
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
            className="btn-secondary mt-2 min-h-11 disabled:cursor-not-allowed disabled:opacity-60"
            disabled={retryCoolingDown}
            aria-describedby={retryCoolingDown ? retryNoticeId : undefined}
            onClick={() => { void refresh.current?.(placeLost) }}
          >
            {t(placeLost ? 'checkoutWaitingRoom.rejoin' : 'checkoutWaitingRoom.tryAgain')}
          </button>
        )}
        <Link to={`/events/${slug}${location.search}`} className="mt-4 inline-flex min-h-11 items-center font-semibold text-brand-700 underline">
          {t('checkout.backToEvent')}
        </Link>
      </div>
    </div>
  )
}
