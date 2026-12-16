import { useId, useState } from 'react'
import { useTranslation } from 'react-i18next'
import apiClient from '../api/client'

// Self-contained: Home redesign #231 can move this band without changing signup behavior.
export default function EventAlertsSignup({ source = 'home', ticketStock = false }) {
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
  const sectionStyle = !ticketStock
    ? footer ? 'my-6 rounded-2xl border border-white/20 p-4 text-content-inverse sm:p-6' : 'my-6 rounded-2xl border border-neutral-200 bg-white p-4 text-content shadow-card sm:p-6'
    : footer
      ? 'my-8 border-t border-perforation pt-6 text-ink sm:grid sm:grid-cols-[minmax(0,5fr)_minmax(0,7fr)] sm:gap-x-8'
      : 'my-10 rounded-[1.25rem] bg-white p-5 text-ink sm:grid sm:grid-cols-[minmax(0,5fr)_minmax(0,7fr)] sm:items-center sm:gap-x-8 sm:p-7'
  return <section data-testid={`email-signup-${source}`} className={sectionStyle}>
    <div>
      <h2 className={!ticketStock ? 'font-display text-lg font-bold' : footer ? 'text-base font-bold' : 'font-display text-2xl font-bold'}>{t('emailBase.signup')}</h2>
      <p className={`my-2 text-sm${!ticketStock ? '' : ' text-ink-muted'}`}>{t('emailBase.consent')}</p>
    </div>
    <div className={footer && ticketStock ? 'self-center' : undefined}>
    {/* Both messages reserve their wrapped height before any response. */}
    <div className="grid">
      <p role={state === 'accepted' ? 'status' : undefined} aria-hidden={state !== 'accepted' || undefined} className={`col-start-1 row-start-1 ${state === 'accepted' ? '' : 'invisible'}`}>{t('emailBase.checkInbox')} <span>{email}</span></p>
    <form onSubmit={submit} aria-hidden={state === 'accepted' || undefined} inert={state === 'accepted' ? '' : undefined} className={`col-start-1 row-start-1 flex flex-col gap-3 sm:flex-row ${state === 'accepted' ? 'invisible' : ''}`}>
      <label className="sr-only" htmlFor={id}>{t('emailBase.alertsEmail')}</label>
      <input id={id} type="email" autoComplete="email" maxLength={254} required disabled={state === 'busy'} value={email} onChange={e => setEmail(e.target.value)} placeholder={!ticketStock ? undefined : t('emailBase.alertsEmail')} className={`input text-neutral-900${!ticketStock ? '' : ' border-neutral-500'}`} />
      <input aria-hidden="true" tabIndex={-1} autoComplete="off" name="website" value={website} onChange={e => setWebsite(e.target.value)} className="hidden" />
      <button disabled={state === 'busy'} className="btn-primary shrink-0">{t('emailBase.subscribe')}</button>
    </form>
    </div>
    <p role={state === 'error' ? 'alert' : undefined} aria-hidden={state !== 'error' || undefined} className={`${!ticketStock ? 'mt-2 text-sm' : 'mt-1 text-xs leading-tight'} ${state === 'error' ? '' : 'invisible'}`}>{t('emailBase.error')}</p>
    </div>
  </section>
}
