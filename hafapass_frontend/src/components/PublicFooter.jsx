import { useTranslation } from 'react-i18next'
import { Link } from 'react-router-dom'
import { guamPhotos } from '../config/photoCredits'
import { useSupportContact } from '../utils/supportContact'
import EventAlertsSignup from './EventAlertsSignup'

const POLICIES = [['privacy', 'footer.privacy'], ['buyer-terms', 'buyer.Footer.buyerTerms'], ['refunds', 'buyer.Footer.refunds'],
  ['organizer-agreement', 'buyer.Footer.organizerAgreement'], ['accessibility', 'buyer.Footer.accessibility'], ['cookies', 'buyer.Footer.cookies']]

// One footer for every buyer-facing page: links, who made it, photo credits.
export default function PublicFooter({ alerts = false }) {
  const { t } = useTranslation()
  const support = useSupportContact()
  return (
    <>
      {alerts && <div className="pass-public border-t border-perforation bg-paper-deep py-10 md:py-14"><div className="pp-wrap"><EventAlertsSignup source="footer" /></div></div>}
      <footer className="ft pass-public">
        <div className="pp-wrap">
          <div className="gap-x-16 md:grid md:grid-cols-[minmax(0,1fr)_minmax(0,2fr)]">
            <div className="mb-4">
              <Link to="/" className="font-display text-2xl font-bold text-ink">{t('nav.brandName')}</Link>
              <p>{t('footer.tagline')}</p>
            </div>
            <div>
              <ul className="ft-links font-semibold text-ink">
                <li><Link to="/events">{t('footer.browseEvents')}</Link></li>
                <li><Link to="/host">{t('nav.hostEvent')}</Link></li>
                <li><Link to="/orders/recover">{t('footer.findTickets')}</Link></li>
                <li><a href={support.mailto()}>{t('footer.contactSupport')}</a></li>
                {support.tel && <li><a href={support.tel}>{t('footer.callSupport', { phone: support.phone })}</a></li>}
              </ul>
              <ul className="ft-links">
                {POLICIES.map(([slug, key]) => <li key={slug}><Link to={`/policies/${slug}`}>{t(key)}</Link></li>)}
              </ul>
            </div>
          </div>
          <div className="mt-5 border-t border-perforation pt-5 text-sm leading-relaxed md:flex md:justify-between md:gap-10">
            <p className="ft-credits max-w-2xl">
              {t('public.footer.photos')}{' '}
              {Object.values(guamPhotos).map((photo, index) => <span key={photo.file}>
                {index > 0 && ' · '}
                <a href={photo.sourceUrl} target="_blank" rel="noopener noreferrer">{photo.title}<span className="sr-only">{t('footer.opensNewTab')}</span></a>
                {' '}{t('footer.photoCreditBy', { author: photo.author })}{', '}
                <a href={photo.licenseUrl} target="_blank" rel="noopener noreferrer">{photo.license}<span className="sr-only">{t('footer.opensNewTab')}</span></a>
              </span>)}{'.'}
            </p>
            <p className="mt-3 shrink-0 md:mt-0">&copy; {new Date().getFullYear()} <a className="!inline !min-h-0 underline underline-offset-2" href="https://shimizu-technology.com" target="_blank" rel="noopener noreferrer">{t('footer.companyName')}<span className="sr-only">{t('footer.opensNewTab')}</span></a></p>
          </div>
        </div>
      </footer>
    </>
  )
}
