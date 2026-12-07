import { ClerkProvider, useAuth, useUser } from '@clerk/clerk-react'
import { useTranslation } from 'react-i18next'
import PageLoading from './PageLoading'
import { Sentry } from '../monitoring'
import { useEffect, useLayoutEffect, useMemo, useRef, useState, useSyncExternalStore } from 'react'
import { setAuthTokenGetter } from '../api/client'
import { buildClerkLocalization, clerkAppearance } from '../config/clerkAppearance'
import { clearAllAdmissionData } from '../utils/admissionStore'
import { clearUploadRecovery } from '../utils/uploadRecovery'
import { clearAllVenueDirections } from '../utils/venueDirectionsCache'
import { bindOrderAccessOwner } from '../utils/orderAccess'
import { captureScannerBindingContext, completeScannerBinding, currentScannerOwner, hasPendingScannerBinding, scannerBindingContextCurrent, scannerBindingRevision, scannerWithdrawalRevision, subscribeScannerBinding, withdrawScannerBinding } from '../utils/scannerAccountBinding'
import { clerkPublishableKey } from '../utils/demoMode'

const clerkPubKey = clerkPublishableKey()

const CLERK_PORTAL_SELECTOR = [
  '[data-clerk-component]',
  '[data-clerk-portal]',
  '#clerk-components',
  '[class*="cl-userButton"]',
  '[class*="cl-userProfile"]',
  '[class*="cl-modalBackdrop"]',
  '[class*="cl-modalContent"]',
  '[class*="cl-popoverBox"]',
  '[class*="cl-rootBox"]',
].join(', ')

const IGNORED_BODY_TAGS = new Set(['SCRIPT', 'STYLE', 'LINK', 'NOSCRIPT', 'TEMPLATE'])

function markClerkNoTranslate(element) {
  if (!element || element.nodeType !== 1) return
  if (element === document.body || element === document.documentElement || element.id === 'root') return
  if (element.getAttribute('translate') !== 'no') element.setAttribute('translate', 'no')
  if (!element.classList.contains('notranslate')) element.classList.add('notranslate')
}

function protectClerkSubtree(node) {
  if (!node || node.nodeType !== 1 || node.id === 'root') return
  if (node.matches?.(CLERK_PORTAL_SELECTOR)) markClerkNoTranslate(node)
  node.querySelectorAll?.(CLERK_PORTAL_SELECTOR).forEach(markClerkNoTranslate)
}

function useProtectClerkPortals(enabled) {
  useEffect(() => {
    if (!enabled || typeof document === 'undefined' || !document.body || typeof MutationObserver !== 'function') {
      return undefined
    }
    const portalObservers = new Map()

    const watchPortalContainer = (node) => {
      if (!node || node.nodeType !== 1 || node.id === 'root' || IGNORED_BODY_TAGS.has(node.tagName)) return
      protectClerkSubtree(node)
      if (portalObservers.has(node)) return
      const observer = new MutationObserver(records => {
        for (const record of records) {
          if (record.type === 'attributes') {
            protectClerkSubtree(record.target)
          } else {
            record.addedNodes.forEach(protectClerkSubtree)
          }
        }
      })
      observer.observe(node, {
        childList: true,
        subtree: true,
        attributes: true,
        attributeFilter: ['class', 'data-clerk-component', 'data-clerk-portal'],
      })
      portalObservers.set(node, observer)
    }

    const unwatchPortalContainer = (node) => {
      const observer = portalObservers.get(node)
      if (observer) {
        observer.disconnect()
        portalObservers.delete(node)
      }
    }

    Array.from(document.body.children).forEach(watchPortalContainer)

    const bodyObserver = new MutationObserver(records => {
      for (const record of records) {
        record.addedNodes.forEach(watchPortalContainer)
        record.removedNodes.forEach(unwatchPortalContainer)
      }
    })
    bodyObserver.observe(document.body, { childList: true })

    return () => {
      bodyObserver.disconnect()
      portalObservers.forEach(observer => observer.disconnect())
      portalObservers.clear()
    }
  }, [enabled])
}

function AuthTokenSync({ children, loadingFallback, loadingFallbackOwner }) {
  useSyncExternalStore(subscribeScannerBinding, scannerBindingRevision)
  const initialFallbackOwner = useRef(currentScannerOwner())
  const observedOwner = useRef(initialFallbackOwner.current)
  const verifiedWithdrawal = useRef(scannerWithdrawalRevision())
  const [boundUser, setBoundUser] = useState(null)
  const [bindingReady, setBindingReady] = useState(false)
  const [bindingFailed, setBindingFailed] = useState(false)
  const [bindingWithdrawn, setBindingWithdrawn] = useState(hasPendingScannerBinding)
  const [bindingAttempt, setBindingAttempt] = useState(0)
  const { getToken, isLoaded: authLoaded, sessionId, userId } = useAuth()
  const { isLoaded, isSignedIn, user } = useUser()
  const currentUserId = isSignedIn && user ? user.id : null
  const { t } = useTranslation()

  useEffect(() => {
    return setAuthTokenGetter(() => getToken(), {
      userId: currentUserId, sessionId,
      ready: Boolean(authLoaded && isLoaded && currentUserId && userId === currentUserId),
    })
  }, [getToken, authLoaded, isLoaded, currentUserId, userId, sessionId])

  useLayoutEffect(() => {
    if (!isLoaded || authLoaded === false || (authLoaded && userId !== currentUserId)) return
    Sentry.setUser(currentUserId ? { id: currentUserId } : null)
    let active = true
    let bindingContext
    const current = () => active && (!bindingContext || scannerBindingContextCurrent(bindingContext))
    setBindingReady(false)
    setBindingFailed(false)
    const prepareBinding = async () => {
      try {
        bindingContext = captureScannerBindingContext()
        if (!bindingContext) throw new Error('Scanner binding storage is unavailable')
        const previous = bindingContext.owner
        const changed = (previous && previous !== currentUserId)
          || (observedOwner.current && observedOwner.current !== currentUserId)
          || verifiedWithdrawal.current !== scannerWithdrawalRevision() || hasPendingScannerBinding()
        let orderBindingError
        try { bindOrderAccessOwner(currentUserId, { withdraw: Boolean(changed) }) } catch (error) { orderBindingError = error }
        if (changed) {
          setBindingWithdrawn(true)
          withdrawScannerBinding()
          bindingContext = captureScannerBindingContext()
          await clearAllAdmissionData({ isCurrent: current })
          if (!current()) return
          clearUploadRecovery(previous)
          clearAllVenueDirections()
        }
        // A session-storage failure must not prevent the attendee-cache purge.
        // Both privacy boundaries must succeed before any routes reopen.
        if (orderBindingError) throw orderBindingError
        if (!current()) return
        if (changed) window.localStorage.removeItem('hafapass_organization_id')
        completeScannerBinding(currentUserId, { context: bindingContext })
        observedOwner.current = currentUserId
        verifiedWithdrawal.current = scannerWithdrawalRevision()
        setBindingWithdrawn(false)
        setBoundUser(currentUserId)
        setBindingReady(true)
      } catch {
        // Keep the previous owner and cached routes inaccessible until a full purge succeeds.
        if (active) {
          if (!bindingContext || scannerBindingContextCurrent(bindingContext)) withdrawScannerBinding()
          setBindingWithdrawn(true)
          setBindingFailed(true)
        }
      }
    }
    void prepareBinding()
    return () => { active = false }
  }, [isLoaded, currentUserId, authLoaded, userId, sessionId, bindingAttempt])

  // Only the account-bound, verified door cache can operate before Clerk loads.
  // A definitive sign-out or account switch still purges that cache before routes mount.
  if (bindingFailed) return <div translate="no" className="notranslate mx-auto max-w-md px-4 py-12" role="alert">
    <p>{t('auth.accountPreparationFailed')}</p>
    <button className="btn-primary mt-4" onClick={() => setBindingAttempt(attempt => attempt + 1)}>{t('auth.retryAccountPreparation')}</button>
  </div>
  const currentVerification = verifiedWithdrawal.current === scannerWithdrawalRevision()
  // Clerk resolving is not an account change. Decide this during render so
  // the existing routes never disappear while the layout effect confirms it.
  // A withdrawal (including a peer tab's) or unreadable storage must still lock.
  const bindingContext = captureScannerBindingContext()
  const unchangedBinding = currentVerification && !bindingWithdrawn && !hasPendingScannerBinding()
    && bindingContext && bindingContext.owner === currentUserId
    && authLoaded !== false && (!authLoaded || userId === currentUserId)
  const savedOwner = currentVerification && !bindingWithdrawn && !hasPendingScannerBinding()
    && (!bindingReady || (boundUser && boundUser === currentScannerOwner())) ? currentScannerOwner() : null
  if (!isLoaded && loadingFallback && savedOwner && savedOwner === (loadingFallbackOwner ?? initialFallbackOwner.current)) return loadingFallback
  // The real navigation depends on the account being prepared, so a static
  // header keeps the page's frame in place until it can render.
  if (isLoaded && !unchangedBinding && (!bindingReady || boundUser !== currentUserId)) return <PageLoading header message={t('buyer.layout.preparingAccount')} />
  return typeof children === 'function' ? children({ scannerOwner: isLoaded ? (currentVerification && currentUserId === currentScannerOwner() ? currentUserId : null) : savedOwner }) : children
}

export default function ClerkProviderWrapper({ children, loadingFallback, loadingFallbackOwner }) {
  const { t, i18n } = useTranslation()
  const activeLanguage = i18n.language || i18n.resolvedLanguage || 'en'
  const localization = useMemo(
    () => buildClerkLocalization(t, activeLanguage),
    [t, activeLanguage],
  )
  useProtectClerkPortals(Boolean(clerkPubKey))

  if (!clerkPubKey) {
    return <>{typeof children === 'function' ? children({ scannerOwner: currentScannerOwner() }) : children}</>
  }

  return (
    <ClerkProvider publishableKey={clerkPubKey} afterSignOutUrl="/" appearance={clerkAppearance} localization={localization}>
      <AuthTokenSync loadingFallback={loadingFallback} loadingFallbackOwner={loadingFallbackOwner}>{children}</AuthTokenSync>
    </ClerkProvider>
  )
}
