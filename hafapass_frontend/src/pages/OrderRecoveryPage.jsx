import { useTranslation } from 'react-i18next'
import { useState } from 'react'
import { Link } from 'react-router-dom'
import apiClient from '../api/client'
import { isOfflineError, isTimeoutError, offlineConnectionMessage, slowConnectionMessage } from '../api/errors'
import SEO from '../components/SEO'
import BuyerTitleBand from '../components/BuyerTitleBand'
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
    <div translate="no" className="notranslate public-listing-min-height pass-public bg-paper">
      <SEO title={t('buyerAccount.orderRecoveryPage.findYourOrder')} noIndex />
      <BuyerTitleBand compact title={t('buyerAccount.orderRecoveryPage.findYourOrder2')} description={submitted ? null : t('public.recover.lede')} />
      <div className="pp-wrap pp-narrow pb-16 pt-8 md:pt-12">
        {submitted ? (
          <div role="status">
            <h2 className="pp-h2 font-display text-ink">{t('buyerAccount.orderRecoveryPage.checkYourEmail')}</h2>
            <p className="pp-lede mt-3 max-w-xl text-ink-muted">{t('buyerAccount.orderRecoveryPage.ifThoseDetailsMatchAnOrderANew')}</p>
            <button type="button" onClick={() => setSubmitted(false)} className="pp-link mt-4 text-ink">{t('buyerAccount.orderRecoveryPage.tryAnotherOrder')}</button>
          </div>
        ) : (
          <form onSubmit={handleSubmit} className="max-w-xl space-y-5">
            <div>
              <label htmlFor="recovery-email" className="mb-1.5 block text-base font-semibold text-ink">{t('buyerAccount.orderRecoveryPage.emailAddress')}</label>
              <input id="recovery-email" type="email" autoComplete="email" className="input !text-base" value={email} onChange={event => setEmail(event.target.value)} placeholder={t('buyerAccount.orderRecoveryPage.emailPlaceholder')} required />
            </div>
            <div>
              <label htmlFor="reference" className="mb-1.5 block text-base font-semibold text-ink">{t('buyerAccount.orderRecoveryPage.orderReferenceOptional')}</label>
              <input id="reference" aria-describedby="reference-help" className="input !text-base uppercase placeholder:normal-case" value={reference} onChange={event => setReference(event.target.value)} placeholder={t('buyerAccount.orderRecoveryPage.hPAB12CD34')} />
              <p id="reference-help" className="mt-1.5 text-sm text-ink-muted">{t('buyerAccount.orderRecoveryPage.orderReferenceHelp')}</p>
            </div>
            <button disabled={submitting} className="btn-primary min-h-12 w-full sm:w-auto">{submitting ? t('buyerAccount.orderRecoveryPage.sending') : t('buyerAccount.orderRecoveryPage.emailSecureLink')}</button>
            {error && <p role="alert" className="text-base font-semibold text-red-700">{error}</p>}
          </form>
        )}
        <div className="mt-10 border-t border-perforation pt-5 text-base text-ink-muted">
          <p>{t('buyerAccount.orderRecoveryPage.haveAnAccount')} <Link to="/sign-in" className="pp-link text-ink">{t('buyerAccount.orderRecoveryPage.signIn')}</Link></p>
          <p>{t('buyerAccount.orderRecoveryPage.needHelp')}{' '}
            <a className="pp-link break-all text-ink" href={`mailto:${supportEmail}`}>{supportEmail}</a></p>
        </div>
      </div>
    </div>
  )
}
