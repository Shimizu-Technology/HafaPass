import { useTranslation } from 'react-i18next'
import { useState } from 'react'
import { Link } from 'react-router-dom'
import { CheckCircle, Mail } from 'lucide-react'
import apiClient from '../api/client'
import { isOfflineError, isTimeoutError, offlineConnectionMessage, slowConnectionMessage } from '../api/errors'
import SEO from '../components/SEO'
import Ticket from '../components/Ticket'
import { DEFAULT_SUPPORT_EMAIL, useSupportContact } from '../utils/supportContact'

export default function OrderRecoveryPage() {
  const { t } = useTranslation()
  const supportEmail = useSupportContact().email || DEFAULT_SUPPORT_EMAIL
  const [reference, setReference] = useState('')
  const [email, setEmail] = useState('')
  const [submitting, setSubmitting] = useState(false)
  const [submitted, setSubmitted] = useState(false)
  const [error, setError] = useState('')

  async function handleSubmit(event) {
    event.preventDefault()
    setSubmitting(true)
    setError('')
    try {
      const payload = { buyer_email: email.trim() }
      if (reference.trim()) payload.reference = reference.trim()
      await apiClient.post('/order_lookup', payload)
      setSubmitted(true)
    } catch (requestError) {
      setError(requestError.response?.status === 429 ? t('buyerAccount.orderRecoveryPage.pleaseWaitBeforeRequestingAnotherAccessLink')
        : isTimeoutError(requestError) ? slowConnectionMessage(t)
          : isOfflineError(requestError) ? offlineConnectionMessage(t)
            : t('buyerAccount.orderRecoveryPage.weCouldNotRequestTheLinkRightNow'))
    } finally {
      setSubmitting(false)
    }
  }

  return (
    <div translate="no" className="notranslate pass-public min-h-[70vh] bg-paper px-4 py-10 sm:py-16">
      <SEO title={t('buyerAccount.orderRecoveryPage.findYourOrder')} noIndex />
      <div className="mx-auto max-w-lg">
        <Ticket stub={<div className="px-6 py-4 text-sm text-ink-muted sm:px-8">
          {t('buyerAccount.orderRecoveryPage.haveAnAccount')}<Link to="/sign-in" className="inline-flex min-h-11 items-center font-semibold text-brand-800 underline">{t('buyerAccount.orderRecoveryPage.signIn')}</Link>
        </div>}>
        <div className="px-6 pb-1 pt-7 sm:px-8">
          <h1 className="font-display text-4xl font-bold tracking-tight text-ink">{t('buyerAccount.orderRecoveryPage.findYourOrder2')}</h1>
          <p className="mt-2 text-ink-muted">{t('buyerAccount.orderRecoveryPage.enterTheReferenceFromYourReceiptAndThe')}</p>
        </div>
        <div className="px-6 pb-7 pt-5 sm:px-8">
          {submitted ? (
            <div className="text-center">
              <CheckCircle className="mx-auto mb-3 h-10 w-10 text-emerald-600" />
              <h2 className="font-semibold text-neutral-950">{t('buyerAccount.orderRecoveryPage.checkYourEmail')}</h2>
              <p className="mt-2 text-sm text-neutral-600">{t('buyerAccount.orderRecoveryPage.ifThoseDetailsMatchAnOrderANew')}</p>
              <button onClick={() => setSubmitted(false)} className="mt-3 min-h-11 text-sm font-semibold text-brand-800">{t('buyerAccount.orderRecoveryPage.tryAnotherOrder')}</button>
            </div>
          ) : (
            <form onSubmit={handleSubmit} className="space-y-4">
              <div>
                <label htmlFor="recovery-email" className="mb-1.5 block text-sm font-medium text-neutral-700">{t('buyerAccount.orderRecoveryPage.emailAddress')}</label>
                <input id="recovery-email" type="email" autoComplete="email" className="input" value={email} onChange={event => setEmail(event.target.value)} placeholder={t('buyerAccount.orderRecoveryPage.emailPlaceholder')} required />
              </div>
              <div>
                <label htmlFor="reference" className="mb-1.5 block text-sm font-medium text-neutral-700">{t('buyerAccount.orderRecoveryPage.orderReferenceOptional')}</label>
                <input id="reference" aria-describedby="reference-help" className="input uppercase placeholder:normal-case" value={reference} onChange={event => setReference(event.target.value)} placeholder={t('buyerAccount.orderRecoveryPage.hPAB12CD34')} />
                <p id="reference-help" className="mt-1 text-xs text-ink-muted">{t('buyerAccount.orderRecoveryPage.orderReferenceHelp')}</p>
              </div>
              <button disabled={submitting} className="btn-primary flex w-full items-center justify-center gap-2"><Mail className="h-4 w-4" />{submitting ? t('buyerAccount.orderRecoveryPage.sending') : t('buyerAccount.orderRecoveryPage.emailSecureLink')}</button>
              {error && <p role="alert" className="text-sm text-red-700">{error}</p>}
            </form>
          )}
        </div>
        </Ticket>
        <p className="mt-5 text-center text-sm text-ink-muted">
          {t('buyerAccount.orderRecoveryPage.needHelp')}{' '}
          <a className="font-semibold text-brand-700 underline" href={`mailto:${supportEmail}`}>{supportEmail}</a>
        </p>
      </div>
    </div>
  )
}
