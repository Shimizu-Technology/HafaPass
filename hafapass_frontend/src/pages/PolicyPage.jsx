import { useTranslation } from 'react-i18next'
import { useEffect, useState } from 'react'
import { Link, Navigate, useParams } from 'react-router-dom'
import apiClient from '../api/client'
import { apiErrorMessage } from '../api/errors'
import BuyerTitleBand from '../components/BuyerTitleBand'
import PublicMessage from '../components/PublicMessage'
import SEO from '../components/SEO'
import PolicyLanguageNotice from '../components/PolicyLanguageNotice'
import { PUBLIC_WEB_URL } from '../utils/site'

export default function PolicyPage() {
  const { t } = useTranslation()
  const { policy } = useParams()
  const [registry, setRegistry] = useState(null)
  const [error, setError] = useState(null)

  useEffect(() => {
    setError(null)
    apiClient.get('/config')
      .then(response => {
        setRegistry({
          version: response.data.buyer_terms_version,
          effectiveDate: response.data.policy_effective_date,
          policies: response.data.policies || {},
        })
      })
      .catch(failure => setError(failure))
  }, [])

  if (error) {
    return <div className="public-listing-min-height pass-public bg-paper"><div className="pp-wrap pp-narrow pt-6">
      <PublicMessage as="h1" title={t('buyerDiscovery.policy.policyUnavailable')} actions={<button type="button" className="btn-primary" onClick={() => window.location.reload()}>{t('buyerDiscovery.policy.retry')}</button>}>
        <p role="alert">{apiErrorMessage(error, t('buyerDiscovery.policy.weCouldNotLoadTheAuthoritativePolicy'), t)}</p>
      </PublicMessage>
    </div></div>
  }

  if (!registry) {
    return <div role="status" aria-label={t('buyerDiscovery.policy.loadingPolicy')} className="public-listing-min-height pass-public bg-paper"><div data-header-band="dark" className="pp-band pp-band-wait" /></div>
  }

  const content = registry.policies[policy]
  if (!content) return <Navigate to="/policies/buyer-terms" replace />
  // Policies stay readable even if the config omits publication metadata.
  const effectiveDate = registry.effectiveDate
    ? new Intl.DateTimeFormat('en-US', { month: 'long', day: 'numeric', year: 'numeric', timeZone: 'UTC' })
      .format(new Date(`${registry.effectiveDate}T00:00:00Z`))
    : null

  return (
    <div className="public-listing-min-height pass-public bg-paper">
      <SEO title={content.title} description={content.summary} url={`${PUBLIC_WEB_URL}/policies/${policy}`} />
      <BuyerTitleBand compact title={<span translate="no" lang="en" className="notranslate">{content.title}</span>}>
        {effectiveDate && (
          <p className="mt-4 text-base">{t('buyerDiscovery.policy.effective')} <time dateTime={registry.effectiveDate}>{effectiveDate}</time> · {t('buyerDiscovery.policy.versionLabel', { version: registry.version })}</p>
        )}
      </BuyerTitleBand>
      <article className="pp-wrap pp-narrow pb-16 pt-8 md:pt-12">
        <PolicyLanguageNotice className="mb-6" />
        <div translate="no" lang="en" data-testid="authoritative-policy-body" className="notranslate pol">
          <p className="pp-lede font-semibold text-ink">{content.summary}</p>
          {content.sections.map(section => (
            <section key={section.heading}>
              <h2 className="pp-h3 font-display text-ink">{section.heading}</h2>
              {String(section.body).split(/\n\s*\n/).map((paragraph, index) => <p key={index}>{paragraph}</p>)}
            </section>
          ))}
        </div>
        <nav aria-label={t('buyerDiscovery.policy.otherPolicies')} className="mt-12">
          <h2 className="pp-h3 font-display text-ink">{t('buyerDiscovery.policy.otherPolicies')}</h2>
          <ul role="list" className="pp-rows mt-3">
            {Object.entries(registry.policies).filter(([key]) => key !== policy).map(([key, document]) => (
              <li key={key}><Link to={`/policies/${key}`}><span translate="no" lang="en" className="notranslate">{document.title}</span></Link></li>
            ))}
          </ul>
        </nav>
      </article>
    </div>
  )
}
