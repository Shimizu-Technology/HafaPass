import EventAlertsSignup from './EventAlertsSignup'
import { ChevronDown, ExternalLink } from 'lucide-react'
import { guamPhotos } from '../config/photoCredits'
import HafaPassMark from './HafaPassMark'
import { Link } from 'react-router-dom'
import { useTranslation } from 'react-i18next'
import { useSupportContact } from '../utils/supportContact'
import SupportLink from './SupportLink'

const footerLink = 'inline-flex min-h-11 items-center rounded text-sm text-ink-muted hover:text-ink focus-visible:outline focus-visible:outline-2 focus-visible:outline-offset-4 focus-visible:outline-focus'

// The public footer is paper, not a second dark slab: wordmark and one line,
// three short link groups, the policies line and the copyright. Pages that
// already offer event alerts in their content pass alerts={false} so the
// signup appears once.
export default function Footer({ alerts = true }) {
  const { t } = useTranslation()
  const support = useSupportContact()

  return (
    <footer className="pass-public relative border-t-2 border-dashed border-perforation bg-paper py-10 text-ink-muted sm:py-14">
      <div className="relative z-[2] mx-auto max-w-6xl px-6 lg:px-8">
        <div className="grid gap-x-8 gap-y-6 lg:grid-cols-[minmax(0,5fr)_minmax(0,7fr)]">
          {/* Brand */}
          <div className="max-w-xs">
            <div className="mb-2 flex items-center gap-2">
              <div className="flex h-8 w-8 items-center justify-center rounded-lg bg-ink">
                <HafaPassMark className="h-5 w-5 text-white" />
              </div>
              <span className="font-display text-lg font-bold tracking-tight text-ink">{t('nav.brandName')}</span>
            </div>
            <p className="text-sm leading-relaxed text-ink-muted">
              {t('footer.tagline')}
            </p>
          </div>

          <div className="grid grid-cols-2 gap-x-6 gap-y-5 sm:grid-cols-3">
            {/* Platform */}
            <div>
              <h3 className="pass-label mb-1">{t('footer.platform')}</h3>
              <ul>
                <li><Link to="/events" className={footerLink}>{t('footer.browseEvents')}</Link></li>
                <li><Link to="/host" className={footerLink}>{t('footer.forOrganizers')}</Link></li>
                <li><Link to="/sign-in" className={`${footerLink} min-w-11`}>{t('footer.signIn')}</Link></li>
              </ul>
            </div>

            {/* Help links lead to actual recovery and support, rather than generic social sites. */}
            <div>
              <h3 className="pass-label mb-1">{t('footer.help')}</h3>
              <ul>
                <li><Link to="/orders/recover" className={footerLink}>{t('footer.findTickets')}</Link></li>
                <li><a href={support.mailto()} className={footerLink}>{t('footer.contactSupport')}</a></li>
                {support.tel && <li><a href={support.tel} className={footerLink}>{t('footer.callSupport', { phone: support.phone })}</a></li>}
              </ul>
            </div>
            {/* Company */}
            <div className="col-span-2 sm:col-span-1">
              <h3 className="pass-label mb-1">{t('footer.company')}</h3>
              <ul>
                <li><a href="https://shimizu-technology.com" target="_blank" rel="noopener noreferrer" className={footerLink}>{t('footer.companyName')}<ExternalLink aria-hidden="true" className="ml-1.5 h-3.5 w-3.5 shrink-0" /><span className="sr-only">{t('footer.opensNewTab')}</span></a></li>
              </ul>
            </div>
          </div>
        </div>

        {alerts && <EventAlertsSignup source="footer" />}

        <div className={`${alerts ? '' : 'mt-8 '}border-t border-perforation pt-2`}>
          <ul className="flex flex-wrap gap-x-6">
            <li><Link to="/policies/privacy" className={footerLink}>{t('footer.privacy')}</Link></li>
            <li><Link to="/policies/buyer-terms" className={footerLink}>{t('buyer.Footer.buyerTerms')}</Link></li>
            <li><Link to="/policies/refunds" className={footerLink}>{t('buyer.Footer.refunds')}</Link></li>
            <li className="hidden md:list-item"><Link to="/policies/organizer-agreement" className={footerLink}>{t('buyer.Footer.organizerAgreement')}</Link></li>
            <li className="hidden md:list-item"><Link to="/policies/accessibility" className={footerLink}>{t('buyer.Footer.accessibility')}</Link></li>
            <li className="hidden md:list-item"><Link to="/policies/cookies" className={footerLink}>{t('buyer.Footer.cookies')}</Link></li>
          </ul>
          <details className="group md:hidden">
            <summary className="flex min-h-11 cursor-pointer list-none items-center justify-between gap-4 rounded text-sm font-semibold text-ink focus-visible:outline focus-visible:outline-2 focus-visible:outline-offset-4 focus-visible:outline-focus [&::-webkit-details-marker]:hidden">
              {t('buyerDiscovery.policy.otherPolicies')}
              <ChevronDown aria-hidden="true" className="h-4 w-4 shrink-0 group-open:rotate-180" />
            </summary>
            <ul className="grid grid-cols-2 gap-x-4 pb-2">
            <li><Link to="/policies/organizer-agreement" className={footerLink}>{t('buyer.Footer.organizerAgreement')}</Link></li>
            <li><Link to="/policies/accessibility" className={footerLink}>{t('buyer.Footer.accessibility')}</Link></li>
            <li><Link to="/policies/cookies" className={footerLink}>{t('buyer.Footer.cookies')}</Link></li>
            </ul>
          </details>
        </div>

        {Object.keys(guamPhotos).length > 0 && <details className="mb-5 mt-3 max-w-3xl">
          <summary className="inline-flex min-h-11 cursor-pointer items-center gap-2 rounded text-sm font-medium text-ink-muted underline underline-offset-4 focus-visible:outline focus-visible:outline-2 focus-visible:outline-offset-4 focus-visible:outline-focus">
            {t('footer.photoCredits')}
          </summary>
          <p className="mt-2 text-sm leading-relaxed">{t('footer.photoChanges')}</p>
          <ul className="mt-3 space-y-2 text-sm leading-relaxed">
            {Object.values(guamPhotos).map(photo => <li key={photo.file} className="break-words">
              <a href={photo.sourceUrl} target="_blank" rel="noopener noreferrer" className="rounded underline underline-offset-4 hover:text-ink focus-visible:outline focus-visible:outline-2 focus-visible:outline-offset-4 focus-visible:outline-focus">{photo.title}</a>
              {' '}{t('footer.photoCreditBy', { author: photo.author })}{' · '}
              <a href={photo.licenseUrl} target="_blank" rel="noopener noreferrer" className="rounded underline underline-offset-4 hover:text-ink focus-visible:outline focus-visible:outline-2 focus-visible:outline-offset-4 focus-visible:outline-focus">{photo.license}</a>
            </li>)}
          </ul>
        </details>}

        {/* Copyright */}
        <div className="mt-2 flex flex-col gap-1 pt-2 text-xs text-ink-muted sm:flex-row sm:items-center sm:justify-between">
          <p>
            &copy; {new Date().getFullYear()} {t('footer.copyright')}
          </p>
          <p>
            {t('footer.madeWith')}
          </p>
        </div>
      </div>
    </footer>
  )
}

// Workspace pages keep a single quiet line instead of the marketing footer.
// Organizer/admin screens never fall back to buyer ticket recovery.
export function WorkspaceFooter() {
  const { t } = useTranslation()
  return (
    <footer className="border-t border-neutral-200 bg-white">
      <div className="mx-auto flex max-w-6xl flex-col gap-1 px-4 py-4 text-xs text-neutral-500 sm:flex-row sm:items-center sm:justify-between sm:px-6 lg:px-8">
        <p>&copy; {new Date().getFullYear()} {t('footer.copyright')}</p>
        <SupportLink className="inline-flex min-h-11 items-center self-start font-medium text-neutral-600 hover:text-neutral-900 sm:self-auto">{t('footer.contactSupport')}</SupportLink>
      </div>
    </footer>
  )
}
