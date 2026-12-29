import { useTranslation } from 'react-i18next'
import { RefreshCw, RotateCcw } from 'lucide-react'
import HafaPassMark from './HafaPassMark'

// Rendered by the root error boundary, so it avoids router links and any
// data: the actions are a retry, a full reload and a plain link home.
export default function ErrorFallback({ error, resetError }) {
  const { t } = useTranslation()
  return (
    <main className="pp-full pass-public bg-paper">
      <section aria-labelledby="application-error-title" className="pp-wrap py-10 md:py-16">
        <a href="/" className="inline-flex min-h-11 items-center gap-2 text-ink">
          <HafaPassMark className="h-7 w-7" /><span className="text-lg font-bold">HåfaPass</span>
        </a>
        <h1 id="application-error-title" className="pp-h1 font-display mt-8 max-w-3xl text-ink">{t('buyer.ErrorFallback.somethingInterruptedThisPage')}</h1>
        <p className="pp-lede mt-3 max-w-xl text-ink-muted">{t('buyer.ErrorFallback.theIssueHasBeenRecordedWhenMonitoringIs')}</p>
        <div className="mt-7 flex max-w-xl flex-col gap-3 sm:flex-row">
          <button type="button" onClick={resetError} className="btn-primary min-h-12 gap-2">
            <RotateCcw className="h-4 w-4" aria-hidden="true" />{t('buyer.ErrorFallback.tryAgain')}</button>
          <button type="button" onClick={() => window.location.reload()} className="btn-secondary min-h-12 gap-2">
            <RefreshCw className="h-4 w-4" aria-hidden="true" />{t('buyer.ErrorFallback.reloadHafaPass')}</button>
        </div>
        <a href="/" className="pp-link mt-4 text-ink">{t('buyer.ErrorFallback.goHome')}</a>

        {import.meta.env.DEV && error?.message && (
          <details className="mt-6 max-w-xl rounded-xl border border-perforation p-4 text-left">
            <summary className="cursor-pointer text-sm font-semibold text-ink">{t('buyer.ErrorFallback.developmentDetails')}</summary>
            <pre className="mt-3 overflow-auto whitespace-pre-wrap text-xs leading-5 text-ink">{error.message}</pre>
          </details>
        )}
      </section>
    </main>
  )
}
