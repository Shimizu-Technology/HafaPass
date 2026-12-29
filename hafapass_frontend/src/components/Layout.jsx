import { useTranslation } from 'react-i18next'
import { Suspense, useEffect, useRef, useState } from 'react'
import { useLocation, useOutlet } from 'react-router-dom'
import Navbar from './Navbar'
import { WorkspaceFooter } from './Footer'
import PublicFooter from './PublicFooter'
import EnvironmentBanner from './EnvironmentBanner'
import DemoPreviewBanner from './DemoPreviewBanner'
import RouteLoading from './RouteLoading'
import SEO from './SEO'
import { isWorkspacePath } from '../utils/workspace'
import { isPrivateBuyerPath, routeTitleKey, usesPublicStyle, offersEventAlerts } from '../utils/routeTitle'
import usePrefersReducedMotion from '../hooks/usePrefersReducedMotion'

export default function Layout() {
  const { t } = useTranslation()
  const translation = useRef(t)
  translation.current = t
  const location = useLocation()
  const main = useRef(null)
  const previousPath = useRef(location.pathname)
  const [announcement, setAnnouncement] = useState('')
  const outlet = useOutlet()
  const reducedMotion = usePrefersReducedMotion()
  // Fade pages in only after the first in-app navigation, never on first load.
  const navigated = useRef(false)
  if (previousPath.current !== location.pathname) navigated.current = true
  const operational = /^\/(dashboard|admin|support|checkout|orders|tickets|sign-in|sign-up)(?:\/|$)/.test(location.pathname)
  const workspace = isWorkspacePath(location.pathname)
  const checkout = /^\/checkout(?:\/|$)/.test(location.pathname)
  const privateBuyerSurface = isPrivateBuyerPath(location.pathname)
  const publicStyle = usesPublicStyle(location.pathname)
  const defaultTitleKey = routeTitleKey(location.pathname)

  // Paging between tickets of one order is marked { ticketSwitch: true }: the
  // switcher keeps focus and announces the change, and the QR stays in view.
  const ticketSwitch = useRef(false)
  ticketSwitch.current = location.state?.ticketSwitch === true

  useEffect(() => {
    if (previousPath.current === location.pathname) return undefined
    previousPath.current = location.pathname
    if (ticketSwitch.current) return undefined
    const content = main.current
    if (!content) return undefined
    window.scrollTo({ top: 0, behavior: 'instant' })
    // Focus only for a different page. Query/filter/hash updates leave the
    // user's input and in-page focus alone, including ticket-type anchors.
    content.focus({ preventScroll: true })
    setAnnouncement(translation.current('buyer.layout.loading'))
    const orient = () => {
      const hash = window.location.hash
      let anchor = null
      try { anchor = hash && document.getElementById(decodeURIComponent(hash.slice(1))) } catch { /* Invalid fragments still get page focus. */ }
      const heading = content.querySelector('h1')
      const target = anchor || heading
      if (!target) return false
      if (document.activeElement === content) {
        const needsFocusTarget = !target.hasAttribute('tabindex') && target.tabIndex < 0
          && !target.matches('[contenteditable="true"], [contenteditable=""]')
        if (needsFocusTarget) {
          target.setAttribute('tabindex', '-1')
          target.addEventListener('blur', () => {
            if (target.getAttribute('tabindex') === '-1') target.removeAttribute('tabindex')
          }, { once: true })
        }
        target.focus({ preventScroll: !anchor })
      }
      setAnnouncement(heading?.textContent?.trim() || translation.current('buyer.layout.loaded'))
      return true
    }
    if (orient()) return undefined
    // Authorized pages can load their heading after their access/data request.
    // Stop after the first heading; ordinary saved-state updates never refocus.
    const observer = new MutationObserver(() => { if (orient()) observer.disconnect() })
    observer.observe(content, { childList: true, subtree: true })
    return () => observer.disconnect()
  }, [location.pathname]) // Search/hash updates are intentionally not route changes.

  return (
    <div className={`app-shell flex flex-col${workspace ? '' : ' app-shell-public'}`}>
      <div role="status" aria-live="polite" aria-atomic="true" className="sr-only">{announcement}</div>
      <a href="#main-content" className="sr-only focus:not-sr-only focus:fixed focus:left-4 focus:top-4 focus:z-[100] focus:rounded-xl focus:bg-white focus:px-4 focus:py-3 focus:text-neutral-950">{t('buyer.layout.skip')}</a>
      {/* Workspace and account routes always replace the previous page's title
          and stay out of indexes; a page's own <SEO> renders later and wins. */}
      {defaultTitleKey && <SEO title={t(defaultTitleKey)} noIndex />}
      {import.meta.env.VITE_HAFAPASS_DEMO_DATA === '1' && <DemoPreviewBanner />}
      <EnvironmentBanner />
      <Navbar />
      <main
        ref={main}
        id="main-content"
        tabIndex={-1}
        translate={privateBuyerSurface ? 'no' : undefined}
        className={`flex-1${privateBuyerSurface ? ' notranslate' : ''}${publicStyle ? ' pass-public' : ''}`}
      >
        <Suspense fallback={<RouteLoading />}>
        {operational || reducedMotion ? outlet :
          <div key={location.pathname} className={navigated.current ? 'route-fade' : undefined}>
            {outlet}
          </div>
        }
        </Suspense>
      </main>
      {/* Checkout keeps focus on its in-flow legal/support links. */}
      {!checkout && (workspace ? <WorkspaceFooter /> : <PublicFooter alerts={offersEventAlerts(location.pathname)} />)}
    </div>
  )
}
