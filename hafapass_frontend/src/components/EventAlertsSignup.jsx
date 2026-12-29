import { useId, useState } from 'react'
import { useTranslation } from 'react-i18next'
import apiClient from '../api/client'

export default function EventAlertsSignup({ source = 'home' }) {
  const { t } = useTranslation()
  const id = useId()
  const [email, setEmail] = useState('')
  const [website, setWebsite] = useState('')
  const [state, setState] = useState('idle')
  async function submit(event) {
    event.preventDefault()
    setState('busy')
    try { await apiClient.post('/platform_subscriptions', { email, source, website }); setState('accepted') }
    catch { setState('error') }
  }
  const footer = source === 'footer'
  return <section data-testid={`email-signup-${source}`} aria-label={t('public.alerts.title')} className="al pass-public text-ink">
    <div>
      <h2 className={footer ? 'pp-h3 font-display' : 'pp-h2 font-display'}>{t('public.alerts.title')}</h2>
      {/* A failed send answers here, so the form never moves. */}
      <div className="mt-2 grid max-w-md">
        <p className={`col-start-1 row-start-1 text-ink-muted ${state === 'error' ? 'invisible' : ''}`}>{t('public.alerts.body')}</p>
        <p role={state === 'error' ? 'alert' : undefined} className="col-start-1 row-start-1 font-semibold text-red-800">{state === 'error' && t('public.alerts.error')}</p>
      </div>
    </div>
    <div>
      {/* Both messages reserve their wrapped height before any response. */}
      <div className="grid">
        <p role={state === 'accepted' ? 'status' : undefined} aria-hidden={state !== 'accepted' || undefined} className={`col-start-1 row-start-1 font-semibold ${state === 'accepted' ? '' : 'invisible'}`}>{t('emailBase.checkInbox')} <span className="[overflow-wrap:anywhere]">{email}</span></p>
        <form onSubmit={submit} aria-hidden={state === 'accepted' || undefined} inert={state === 'accepted' ? '' : undefined} className={`col-start-1 row-start-1 flex flex-col gap-3 sm:flex-row ${state === 'accepted' ? 'invisible' : ''}`}>
          <label className="sr-only" htmlFor={id}>{t('emailBase.alertsEmail')}</label>
          <input id={id} type="email" autoComplete="email" maxLength={254} required disabled={state === 'busy'} value={email} onChange={e => setEmail(e.target.value)} placeholder={t('emailBase.email')} className="input min-h-12 border-neutral-500 text-neutral-900" />
          <input aria-hidden="true" tabIndex={-1} autoComplete="off" name="website" value={website} onChange={e => setWebsite(e.target.value)} className="hidden" />
          <button disabled={state === 'busy'} className="btn-primary min-h-12 shrink-0">{t('public.alerts.submit')}</button>
        </form>
      </div>
    </div>
  </section>
}
