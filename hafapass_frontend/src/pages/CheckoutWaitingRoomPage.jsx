import { useEffect, useState } from 'react'
import { Link, useLocation, useNavigate, useParams } from 'react-router-dom'
import { useTranslation } from 'react-i18next'
import apiClient from '../api/client'
import SEO from '../components/SEO'
import { clearWaitingRoomAdmission, saveWaitingRoomAdmission, waitingRoomVisitorId } from '../utils/checkoutWaitingRoom'

export default function CheckoutWaitingRoomPage() {
  const { slug } = useParams()
  const location = useLocation()
  const navigate = useNavigate()
  const { t } = useTranslation()
  const selection = location.state
  const [entry, setEntry] = useState(null)
  const [error, setError] = useState(false)
  const [attempt, setAttempt] = useState(0)
  const eventTitle = selection?.event?.title || entry?.title

  useEffect(() => {
    const abort = new AbortController()
    const config = { signal: abort.signal, headers: { 'X-Waiting-Room-Id': waitingRoomVisitorId() } }
    const path = `/events/${encodeURIComponent(slug)}/waiting_room`
    let timer

    const poll = async (join = false) => {
      try {
        const { data } = join ? await apiClient.post(path, {}, config) : await apiClient.get(path, config)
        if (abort.signal.aborted) return
        setError(false)
        if (data.status === 'admitted' || data.status === 'disabled') {
          const destination = data.slug || slug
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
          timer = setTimeout(() => { void poll(true) }, 1_000)
          return
        }

        setEntry(data)
        timer = setTimeout(poll, 1_500 + Math.random() * 1_000)
      } catch (failure) {
        if (abort.signal.aborted) return
        setError(true)
        if (failure.response?.status === 404) return
        const retryAfter = Number(failure.response?.headers?.['retry-after']) || 0
        timer = setTimeout(() => { void poll(join) }, Math.max(5, retryAfter) * 1_000)
      }
    }
    void poll(true)
    return () => { abort.abort(); clearTimeout(timer) }
  }, [slug, location.search, selection, navigate, attempt])

  return (
    <div className="mx-auto max-w-lg px-4 py-10 sm:py-16">
      <SEO title={t('checkoutWaitingRoom.title')} noIndex />
      <div className="card p-5 sm:p-8">
        <h1 className="font-display text-3xl font-semibold text-neutral-950">{t('checkoutWaitingRoom.title')}</h1>
        {eventTitle && <p className="mt-2 break-words text-neutral-700">{eventTitle}</p>}
        <p role="status" className="mt-6 text-lg font-semibold tabular-nums text-neutral-950">
          {entry?.position ? t('checkoutWaitingRoom.position', { position: entry.position }) : t('checkoutWaitingRoom.joining')}
        </p>
        <p className="mt-2 text-sm text-neutral-700">{t('checkoutWaitingRoom.description')}</p>
        {error && <div className="mt-4">
          <p role="alert" className="text-sm text-red-700">{t('checkoutWaitingRoom.pollError')}</p>
          <button type="button" className="btn-secondary mt-2 min-h-11" onClick={() => { setError(false); setAttempt(value => value + 1) }}>
            {t('checkoutWaitingRoom.tryAgain')}
          </button>
        </div>}
        <Link to={`/events/${slug}${location.search}`} className="mt-4 inline-flex min-h-11 items-center font-semibold text-brand-700 underline">
          {t('checkout.backToEvent')}
        </Link>
      </div>
    </div>
  )
}
