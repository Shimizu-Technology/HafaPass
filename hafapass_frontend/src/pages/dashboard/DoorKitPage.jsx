import { useCallback, useEffect, useMemo, useRef, useState } from 'react'
import { createPortal } from 'react-dom'
import { Link, useParams } from 'react-router-dom'
import { useTranslation } from 'react-i18next'
import { Maximize2, Printer, X } from 'lucide-react'
import { QRCodeSVG } from 'qrcode.react'
import apiClient from '../../api/client'
import EventWorkspace from '../../components/EventWorkspace'
import NoAccessNotice from '../../components/NoAccessNotice'
import { useOrganizerIdentity, useOrganizerPageVisit, useOrganizerRequests } from '../../hooks/useOrganizerContext'
import { eventTimeZone, formatEventDateTime } from '../../utils/eventTime'
import { formatMoneyCents } from '../../utils/money'
import { signUrl } from '../../utils/doorKitSign'
import './doorKitPrint.css'

// Door kit: the walk-up "Buy here" sign. People in line scan it and buy on
// their own phone; an access code on the sign unlocks hidden door prices.

export default function DoorKitPage() {
  const { id } = useParams()
  const path = `/dashboard/events/${id}/door-kit`
  const identity = useOrganizerIdentity()
  const visit = useOrganizerPageVisit(path)
  if (!visit.active) return null
  if (!identity.ready) return <p role="status" className="p-6">Preparing your account…</p>
  return <DoorKitSession key={`${identity.accountKey}:${identity.organizationId}:${id}:${visit.generation}`} id={id} path={path} identity={identity} />
}

function DoorKitSession({ id, path, identity }) {
  const { t } = useTranslation()
  const { beginRequest } = useOrganizerRequests(identity, path)
  const [state, setState] = useState({ status: 'loading', data: null, error: null })
  const [code, setCode] = useState('')
  const [fullScreen, setFullScreen] = useState(false)
  const loadRequest = useRef(null)

  const load = useCallback(async () => {
    const request = beginRequest()
    if (!request) return
    loadRequest.current?.controller.abort()
    loadRequest.current = request
    const applies = () => request.current() && loadRequest.current === request
    setState(previous => ({ status: 'loading', data: previous.data, error: null }))
    try {
      const response = await apiClient.get(`/organizer/events/${id}/door_kit`, request.config)
      if (applies()) setState({ status: 'ready', data: response.data, error: null })
    } catch (error) {
      if (!applies() || error?.name === 'AbortError' || error?.name === 'CanceledError') return
      setState({ status: 'error', data: null, error: error.response?.status === 403 ? 'denied' : 'failed' })
    } finally { request.release() }
  }, [beginRequest, id])
  useEffect(() => { load() }, [load])

  const data = state.data
  const selectedCode = data?.access_codes?.find(entry => entry.code === code) || null
  const sign = useMemo(() => data && {
    event: data.event,
    url: signUrl(data.public_url, selectedCode?.code),
    salesStatus: data.sales_status,
    discountLabel: selectedCode?.discounts ? selectedCode.discount_label : null,
    types: [...data.ticket_types, ...(selectedCode?.ticket_types || []).filter(type => !data.ticket_types.some(listed => listed.id === type.id))],
  }, [data, selectedCode])

  let body
  if (state.status === 'loading' && !data) {
    body = <div aria-busy="true"><p role="status" className="sr-only">{t('doorKit.page.loading')}</p><div className="h-64 animate-pulse rounded-2xl bg-neutral-100 motion-reduce:animate-none" /></div>
  } else if (state.status === 'error') {
    body = state.error === 'denied'
      ? <NoAccessNotice title={t('doorKit.page.title')} detail={t('doorKit.page.denied')} />
      : <div role="alert" className="rounded-2xl border border-neutral-200 bg-white p-6 text-sm text-neutral-700">
        <p>{t('doorKit.page.error')}</p>
        <button type="button" onClick={load} className="btn-secondary mt-4 min-h-11 !px-4 text-sm">{t('doorKit.page.retry')}</button>
      </div>
  } else {
    const codes = data.access_codes || []
    body = <>
      {data.event.status !== 'published' && <p role="alert" className="mb-4 rounded-xl border border-amber-300 bg-amber-50 p-3 text-sm text-amber-950">{t('doorKit.page.notOnSale')}</p>}
      <section aria-labelledby="door-kit-sign-options" className="rounded-2xl border border-neutral-200 bg-white p-4 sm:p-5">
        <h2 id="door-kit-sign-options" className="text-base font-semibold text-neutral-950">{t('doorKit.sign.optionsTitle')}</h2>
        {codes.length > 0 ? <div className="mt-3">
          <label htmlFor="door-kit-code" className="block text-sm font-medium text-neutral-800">{t('doorKit.sign.codeLabel')}</label>
          <select id="door-kit-code" value={code} onChange={event => setCode(event.target.value)} className="input mt-1 min-h-11 w-full">
            <option value="">{t('doorKit.sign.codeNone')}</option>
            {codes.map(entry => <option key={entry.code} value={entry.code}>
              {t('doorKit.sign.codeOption', { code: entry.code, types: entry.ticket_types.map(type => type.name).join(', ') })}
            </option>)}
          </select>
          <p className="mt-1 text-xs text-neutral-600">{t('doorKit.sign.codeHelp')}</p>
          {selectedCode?.remaining_uses != null && <p className="mt-1 text-xs font-medium text-amber-900">{t('doorKit.sign.codeLimited', { count: selectedCode.remaining_uses })}</p>}
        </div> : !data.can_manage_codes && <p className="mt-2 text-sm text-neutral-600">{t('doorKit.sign.codeManagedElsewhere')}</p>}
        <div className="mt-4 grid grid-cols-1 gap-2 sm:flex sm:flex-wrap">
          <button type="button" onClick={() => window.print()} className="btn-primary min-h-11 gap-2 !px-4 text-sm"><Printer aria-hidden="true" className="h-4 w-4" />{t('doorKit.sign.print')}</button>
          <button type="button" onClick={() => setFullScreen(true)} className="btn-secondary min-h-11 gap-2 !px-4 text-sm"><Maximize2 aria-hidden="true" className="h-4 w-4" />{t('doorKit.sign.fullScreen')}</button>
        </div>
      </section>

      <section aria-label={t('doorKit.sign.previewLabel')} className="mt-5 rounded-2xl border-2 border-dashed border-neutral-300 bg-white p-4 sm:p-8" data-testid="door-kit-sign-preview">
        <BuyHereSign sign={sign} t={t} />
      </section>

      <p className="mt-5 flex flex-wrap gap-x-4 gap-y-1 text-sm" data-print="hide">
        <Link to={`/dashboard/events/${id}/night-summary`} className="inline-flex min-h-11 items-center font-semibold text-brand-800 underline underline-offset-2">{t('doorKit.page.summaryLink')}</Link>
        <Link to={`/dashboard/events/${id}/box-office`} className="inline-flex min-h-11 items-center font-semibold text-brand-800 underline underline-offset-2">{t('doorKit.page.boxOfficeLink')}</Link>
      </p>

      {fullScreen && <FullScreenSign sign={sign} t={t} onClose={() => setFullScreen(false)} />}
      {createPortal(
        <div className="door-kit-print" aria-hidden="true">
          <article className="door-kit-sign-page"><BuyHereSign sign={sign} t={t} print /></article>
        </div>,
        document.body,
      )}
    </>
  }

  return <EventWorkspace eventId={id}>
    <div className="mx-auto max-w-3xl">
      <header className="mb-5">
        <h1 className="text-2xl font-bold text-neutral-950 sm:text-3xl">{t('doorKit.page.title')}</h1>
        <p className="mt-1 text-sm text-neutral-600">{t('doorKit.page.description')}</p>
      </header>
      {body}
    </div>
  </EventWorkspace>
}

function FullScreenSign({ sign, t, onClose }) {
  const ref = useRef(null)
  useEffect(() => {
    const dialog = ref.current
    const previous = document.activeElement
    dialog.showModal?.()
    return () => { if (dialog.open) dialog.close?.(); if (previous?.isConnected) previous.focus() }
  }, [])
  return <dialog ref={ref} aria-label={t('doorKit.sign.previewLabel')} onCancel={onClose}
    className="fixed inset-0 m-0 h-dvh max-h-none w-screen max-w-none overflow-y-auto border-0 bg-white p-4 sm:p-8">
    <div className="mx-auto max-w-xl">
      <div className="flex justify-end">
        <button type="button" onClick={onClose} className="btn-secondary min-h-11 gap-2 !px-4 text-sm"><X aria-hidden="true" className="h-4 w-4" />{t('doorKit.sign.closeFullScreen')}</button>
      </div>
      <BuyHereSign sign={sign} t={t} />
    </div>
  </dialog>
}

function priceLabel(type, t) {
  if (type.sold_out) return t('doorKit.sign.soldOut')
  return type.all_in_price_cents > 0 ? formatMoneyCents(type.all_in_price_cents) : t('doorKit.sign.free')
}

function BuyHereSign({ sign, t, print = false }) {
  if (!sign) return null
  const { event, url, types, salesStatus, discountLabel } = sign
  const queryStart = url.indexOf('?')
  const onSale = salesStatus?.on_sale !== false
  const zone = eventTimeZone(event.timezone)
  const anyFee = types.some(type => type.all_in_price_cents > type.price_cents)
  return <div className="flex flex-col items-center text-center text-neutral-950">
    <p className={`font-black uppercase tracking-wide text-brand-800 ${print ? 'text-6xl' : 'text-4xl sm:text-5xl'}`}>{onSale ? t('doorKit.sign.heading') : t('doorKit.sign.notOnSaleHeading')}</p>
    <h2 className={`mt-2 break-words font-bold [overflow-wrap:anywhere] ${print ? 'text-3xl' : 'text-xl sm:text-2xl'}`}>{event.title}</h2>
    <p className={print ? 'mt-1 text-lg' : 'mt-1 text-sm sm:text-base'}>
      {formatEventDateTime(event.starts_at, zone, { locale: 'en-US' })}
      {event.venue_name ? ` · ${event.venue_name}` : ''}
    </p>
    {onSale && <>
      <div className={print ? 'door-kit-sign-qr mt-4' : 'mt-4 w-full max-w-[18rem] sm:max-w-[20rem]'}>
        <QRCodeSVG value={url} size={320} level="M" marginSize={2} role="img" aria-label={t('doorKit.sign.qrLabel', { url })}
          title={t('doorKit.sign.qrLabel', { url })} className="h-auto w-full" />
      </div>
      <p className={`mt-2 font-semibold ${print ? 'text-xl' : 'text-sm'}`}>{t('doorKit.sign.scan')}</p>
      <p className={`mt-1 max-w-full [overflow-wrap:anywhere] text-neutral-700 ${print ? 'text-base' : 'text-xs'}`}>{t('doorKit.sign.orVisit')}{' '}
        {queryStart === -1 ? url : <>{url.slice(0, queryStart)}<wbr />{url.slice(queryStart)}</>}
      </p>
    </>}
    {types.length > 0
      ? <ul className={`mt-4 w-full max-w-md divide-y divide-neutral-200 rounded-xl border border-neutral-300 text-left ${print ? 'text-2xl' : 'text-base'}`}>
        {types.map(type => <li key={type.id} className="flex items-baseline justify-between gap-3 px-4 py-2">
          <span className="min-w-0 break-words [overflow-wrap:anywhere]">{type.name}{type.is_pass && <span className="ml-2 text-xs font-semibold uppercase text-neutral-600">{t('doorKit.sign.pass')}</span>}</span>
          <span className="shrink-0 font-bold tabular-nums">{priceLabel(type, t)}</span>
        </li>)}
      </ul>
      : <p className="mt-4 text-sm text-neutral-700">{t('doorKit.page.noTypes')}</p>}
    {anyFee && <p className={`mt-1 text-neutral-600 ${print ? 'text-sm' : 'text-xs'}`}>{t('doorKit.sign.priceNote')}</p>}
    {discountLabel && <p className={`mt-1 font-medium text-neutral-800 ${print ? 'text-base' : 'text-sm'}`}>{t('doorKit.sign.beforeDiscount', { discount: discountLabel })}</p>}
    {onSale
      ? <p className={`mt-4 font-semibold ${print ? 'text-2xl' : 'text-base sm:text-lg'}`}>{t('doorKit.sign.instructions')}</p>
      : <p role={print ? undefined : 'alert'} className="mt-4 rounded-lg border border-amber-300 bg-amber-50 p-3 text-sm font-medium text-amber-950">
        {t('doorKit.sign.salesClosed', { reason: salesStatus?.message || '' })}
      </p>}
  </div>
}
