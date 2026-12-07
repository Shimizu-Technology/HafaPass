import { useTranslation } from 'react-i18next'
import { useEffect, useState } from 'react'
import { Link, Navigate, useParams } from 'react-router-dom'
import { Loader2 } from 'lucide-react'
import apiClient from '../api/client'
import { apiErrorMessage } from '../api/errors'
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
    return (
      <div className="min-h-screen bg-neutral-50 px-4 py-20">
        <div className="mx-auto max-w-xl rounded-2xl border border-red-200 bg-white p-8 text-center">
          <h1 className="text-2xl font-bold text-neutral-950">{t('buyerDiscovery.policy.policyUnavailable')}</h1>
          <p role="alert" className="mt-3 text-neutral-700">{apiErrorMessage(error, t('buyerDiscovery.policy.weCouldNotLoadTheAuthoritativePolicy'), t)}</p>
          <button className="btn-primary mt-6" onClick={() => window.location.reload()}>{t('buyerDiscovery.policy.retry')}</button>
        </div>
      </div>
    )
  }

  if (!registry) {
    return <div role="status" aria-label={t('buyerDiscovery.policy.loadingPolicy')} className="grid min-h-screen place-items-center"><Loader2 aria-hidden="true" className="h-8 w-8 animate-spin motion-reduce:animate-none text-brand-600" /></div>
  }

  const content = registry.policies[policy]
  if (!content) return <Navigate to="/policies/buyer-terms" replace />
  // Policies stay readable even if the config omits publication metadata.
  const effectiveDate = registry.effectiveDate
    ? new Intl.DateTimeFormat('en-US', { month: 'long', day: 'numeric', year: 'numeric', timeZone: 'UTC' })
      .format(new Date(`${registry.effectiveDate}T00:00:00Z`))
    : null

  return (
    <div className="min-h-screen bg-neutral-50 px-4 py-12">
      <SEO title={content.title} description={content.summary} url={`${PUBLIC_WEB_URL}/policies/${policy}`} />
      <article className="mx-auto max-w-3xl rounded-2xl border border-neutral-200 bg-white p-6 shadow-soft sm:p-10">
        <h1 translate="no" lang="en" className="notranslate mt-3 text-3xl font-bold tracking-tight text-neutral-950">{content.title}</h1>
        {effectiveDate && (
          <p className="mt-3 text-sm font-medium text-brand-800">{t('buyerDiscovery.policy.effective')} <time dateTime={registry.effectiveDate}>{effectiveDate}</time> · {t('buyerDiscovery.policy.versionLabel', { version: registry.version })}</p>
        )}
        <PolicyLanguageNotice className="mt-5" />
        <div translate="no" lang="en" data-testid="authoritative-policy-body" className="notranslate mt-6 space-y-7">
          <p className="text-base leading-7 text-neutral-600">{content.summary}</p>
          {content.sections.map(section => (
            <section key={section.heading}>
              <h2 className="text-lg font-semibold text-neutral-900">{section.heading}</h2>
              {String(section.body).split(/\n\s*\n/).map((paragraph, index) => (
                <p key={index} className="mt-2 leading-7 text-neutral-600">{paragraph}</p>
              ))}
            </section>
          ))}
        </div>
        <nav aria-label={t('buyerDiscovery.policy.otherPolicies')} className="mt-10 border-t border-neutral-200 pt-6 text-sm text-neutral-700">
          <p className="font-semibold text-neutral-900">{t('buyerDiscovery.policy.otherPolicies')}</p>
          <ul className="mt-2 flex flex-wrap gap-x-4">
            {Object.entries(registry.policies).filter(([key]) => key !== policy).map(([key, document]) => (
              <li key={key}><Link className="inline-flex min-h-11 items-center text-brand-800 underline" to={`/policies/${key}`}><span translate="no" lang="en" className="notranslate">{document.title}</span></Link></li>
            ))}
          </ul>
        </nav>
      </article>
    </div>
  )
}
