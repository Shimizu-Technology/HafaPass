import { useTranslation } from 'react-i18next'
import { lazy, Suspense, useCallback, useEffect, useState, useSyncExternalStore } from 'react'
import { useLocation } from 'react-router-dom'
import ClerkProviderWrapper from './components/ClerkProviderWrapper'
import App from './App'
import { useBackendAvailability } from './hooks/useBackendAvailability'
import PrivatePreviewPage from './pages/PrivatePreviewPage'
import EnvironmentBanner from './components/EnvironmentBanner'
import { loadAuthorizedScanner } from './utils/admissionStore'
import { currentScannerOwner, scannerBindingRevision, subscribeScannerBinding } from './utils/scannerAccountBinding'
import { hasSavedOfflineCash } from './utils/offlineCashJournal'

const API_BASE_URL = (import.meta.env.VITE_API_URL || 'http://localhost:3000/api/v1').replace(/\/$/, '')
const HEALTH_URL = `${API_BASE_URL}/health`
const SavedBoxOffice = lazy(() => import('./pages/dashboard/BoxOfficePage').then(module => ({ default: module.SavedBoxOffice })))
const ScannerPage = lazy(() => import('./pages/dashboard/ScannerPage'))

// Fast checks never flash a loading screen; slow ones get a quiet light gate.
export const GATE_DELAY_MS = 400
// A successful check is remembered for the browser session so reloads render
// immediately while the same health check re-validates in the background.
export const HEALTH_CACHE_KEY = 'hafapass_services_ok_at'
export const HEALTH_CACHE_TTL_MS = 5 * 60_000

function readRecentSuccess() {
  try {
    const checkedAt = Number(window.sessionStorage.getItem(HEALTH_CACHE_KEY))
    const age = Date.now() - checkedAt
    // A future timestamp (clock moved back) is not trusted.
    return checkedAt > 0 && age >= 0 && age < HEALTH_CACHE_TTL_MS
  } catch { return false }
}

function rememberHealth(available) {
  try {
    if (available) window.sessionStorage.setItem(HEALTH_CACHE_KEY, String(Date.now()))
    else window.sessionStorage.removeItem(HEALTH_CACHE_KEY)
  } catch { /* Unavailable storage only disables the fast path. */ }
}

function ServiceGate() {
  const { t } = useTranslation()
  const [visible, setVisible] = useState(false)
  useEffect(() => {
    const timer = window.setTimeout(() => setVisible(true), GATE_DELAY_MS)
    return () => window.clearTimeout(timer)
  }, [])
  if (!visible) return <main className="min-h-screen bg-neutral-50" aria-busy="true" />
  return (
    <main className="flex min-h-screen items-center justify-center bg-neutral-50 px-6 text-center" role="status">
      <div>
        <div aria-hidden="true" className="mx-auto h-9 w-9 rounded-full border-4 border-brand-100 border-t-brand-500 motion-safe:animate-spin" />
        <p className="mt-4 font-semibold text-neutral-700">{t('buyer.service.checking')}</p>
      </div>
    </main>
  )
}

// Once the application has rendered it is never unmounted for a later failed
// check: typed checkout and form state must survive. A banner explains instead.
function ConnectedApp({ owner, onMount, degraded, onRetry }) {
  const { t } = useTranslation()
  // Forget the owner on unmount: an app removed during an outage is not revived
  // with a degraded banner; nothing-rendered-yet rules apply again.
  useEffect(() => { onMount(owner); return () => onMount(undefined) }, [onMount, owner])
  return <>
    {degraded ? <div className="flex flex-wrap items-center justify-center gap-x-3 border-b border-amber-200 bg-amber-50 px-4 py-2 text-center text-sm text-amber-950" role="alert">
      <span>{t('buyer.service.degraded')}</span>
      <button type="button" onClick={onRetry} className="inline-flex min-h-11 items-center font-semibold underline focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-focus">{t('buyer.service.retry')}</button>
    </div> : null}
    <App />
  </>
}

export default function ServiceCheck() {
  const { t } = useTranslation()
  const binding = useSyncExternalStore(subscribeScannerBinding, scannerBindingRevision)
  const { status: checkedStatus, retry } = useBackendAvailability(HEALTH_URL)
  const location = useLocation()
  // Match React Router's optional trailing slash and case-insensitive paths.
  const boxOfficeEventId = /^\/dashboard\/events\/(\d+)\/box-office\/?$/i.exec(location.pathname)?.[1]
  const isScannerRoute = /^\/dashboard\/scanner\/?$/i.test(location.pathname)
  // Read once per mount: a failed check clears it, so retries show the gate again.
  const [recentSuccess, setRecentSuccess] = useState(readRecentSuccess)
  // The scanner owner the application last rendered for. A confirmed account
  // change during an outage falls back to the outage page instead.
  const [appOwner, setAppOwner] = useState(undefined)
  const markAppMounted = useCallback(owner => setAppOwner(owner), [])
  // The door scanner never uses the session shortcut: while checking, saved
  // door access must open first instead of being swapped in mid-scan.
  const coldOfflineCash = boxOfficeEventId && !navigator.onLine
  const useRecentSuccess = recentSuccess && !isScannerRoute && !coldOfflineCash
  const status = checkedStatus === 'checking' && useRecentSuccess ? 'available' : checkedStatus
  useEffect(() => {
    if (checkedStatus === 'checking') return
    rememberHealth(checkedStatus === 'available')
    if (checkedStatus === 'unavailable') setRecentSuccess(false)
  }, [checkedStatus])
  const [cachedScanner, setCachedScanner] = useState(null)
  const scannerRoute = JSON.stringify([location.key, location.pathname, location.search])

  useEffect(() => {
    let current = true
    const owner = currentScannerOwner()
    if (!isScannerRoute || import.meta.env.VITE_HAFAPASS_DEMO_DATA === '1') { setCachedScanner(null); return }
    const requestedEventId = new URLSearchParams(location.search).get('event')
    let eventId = requestedEventId
    try { eventId ??= window.localStorage.getItem('hafapass_scanner_event_id') } catch { /* Unavailable storage cannot authorize a fallback. */ }
    setCachedScanner(null)
    if (!eventId) return
    loadAuthorizedScanner(eventId).then(scanner => {
      if (current && owner && owner === currentScannerOwner() && scanner && Number(scanner.manifest?.payload?.event?.id) === Number(eventId)) {
        setCachedScanner({ scanner, eventId, route: scannerRoute, owner })
      }
    }).catch(() => { if (current) setCachedScanner(null) })
    return () => { current = false }
  }, [isScannerRoute, location.search, scannerRoute, status])

  const [cachedCash, setCachedCash] = useState(null)
  useEffect(() => {
    let current = true
    if (!boxOfficeEventId || import.meta.env.VITE_HAFAPASS_DEMO_DATA === '1') return
    const owner = currentScannerOwner()
    let organizationId
    try { organizationId = window.localStorage.getItem('hafapass_organization_id') } catch { return }
    hasSavedOfflineCash(owner, organizationId, boxOfficeEventId).then(saved => {
      if (current && owner === currentScannerOwner() && organizationId === window.localStorage.getItem('hafapass_organization_id')) {
        setCachedCash(saved ? { owner, organizationId, eventId: boxOfficeEventId, route: scannerRoute } : null)
      }
    }).catch(() => { if (current) setCachedCash(null) })
    return () => { current = false }
  }, [binding, boxOfficeEventId, scannerRoute, status])

  const cachedBoxOffice = cachedCash?.route === scannerRoute && cachedCash.owner === currentScannerOwner() ? (
    <main className="min-h-screen bg-neutral-50">
      <EnvironmentBanner offlineOnly />
      <div className="border-b border-amber-200 bg-amber-50 px-4 py-3 text-sm text-amber-950" role="status">
        {t('offlineCash.savedAccess')}
        <button type="button" className="ml-3 inline-flex min-h-11 items-center font-semibold underline"
          onClick={() => window.location.reload()}>{t('offlineCash.reconnect')}</button>
      </div>
      <Suspense fallback={<p className="px-4 py-8" role="status">{t('offlineCash.opening')}</p>}>
        <SavedBoxOffice key={cachedCash.owner + scannerRoute} owner={cachedCash.owner}
          organizationId={cachedCash.organizationId} eventId={cachedCash.eventId} />
      </Suspense>
    </main>
  ) : null
  // Previously authorized door access must survive an API or authentication-service outage.
  const cachedDoor = import.meta.env.VITE_HAFAPASS_DEMO_DATA !== '1' && isScannerRoute && cachedScanner?.route === scannerRoute ? <main className="min-h-screen bg-neutral-50">
      <EnvironmentBanner offlineOnly />
      <div className="border-b border-amber-200 bg-amber-50 px-4 py-3 text-sm text-amber-950" role="status">
        Using this device’s saved event access. Saved scans stay on this device. When services return, reload to reconnect.
        <button type="button" className="ml-3 inline-flex min-h-11 items-center font-semibold underline" onClick={() => window.location.reload()}>Reload to reconnect</button>
      </div>
      <Suspense fallback={<p className="px-4 py-8" role="status">Opening the saved scanner…</p>}><ScannerPage offlineOnly offlineEventId={cachedScanner.eventId} /></Suspense>
    </main> : null
  const renderServices = ({ scannerOwner }) => {
    const app = <ConnectedApp owner={scannerOwner} onMount={markAppMounted} degraded={status === 'unavailable'} onRetry={retry} />
    // Door safety first: during an outage the verified saved scanner replaces
    // the online one, and the online scanner never opens until a check passes.
    // Elsewhere a mounted application stays mounted for its owner.
    if (cachedDoor && cachedScanner.owner === scannerOwner && status !== 'available') return cachedDoor
    if (!isScannerRoute && appOwner !== undefined && appOwner === scannerOwner) return app
    if (cachedBoxOffice && cachedCash.owner === scannerOwner && status !== 'available') return cachedBoxOffice
    // Public browsing can start while health is pending. A later failure adds
    // the degraded banner without discarding the mounted page or its state.
    if (!isScannerRoute && !coldOfflineCash && status === 'checking') return app
    if (status === 'checking') return <ServiceGate />
    if (status === 'unavailable') return <PrivatePreviewPage onRetry={retry} />
    return app
  }
  // Health transitions must not unmount the observer of definitive Clerk
  // sign-out/account changes, including while the saved scanner is open.
  const savedFallback = cachedBoxOffice ?? (cachedScanner?.owner === currentScannerOwner() ? cachedDoor : null)
  return <ClerkProviderWrapper loadingFallback={savedFallback} loadingFallbackOwner={cachedBoxOffice ? cachedCash.owner : cachedScanner?.owner}>{renderServices}</ClerkProviderWrapper>
}
