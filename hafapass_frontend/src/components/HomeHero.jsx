import { useTranslation } from 'react-i18next'
import HeroFannedDeck from './HeroFannedDeck'

/**
 * Self-contained Home hero: dark teal band, full-width stable headline and
 * subline (plus desktop search form at lg+), and the smooth HåfaPass Deck
 * (always leading with the branded HåfaPass default pass, followed by up to
 * 3 featured upcoming events).
 */
export default function HomeHero({
  events = [],
  loading = false,
  searchCard = null,
}) {
  const { t } = useTranslation()

  return (
    <section
      data-header-band="dark"
      data-testid="home-hero-section"
      className="overflow-x-clip bg-brand-950 pb-12 text-white sm:pb-20 lg:pb-24 pt-6 sm:pt-12 lg:pt-16"
    >
      <div className="mx-auto grid max-w-6xl items-start gap-7 px-4 sm:gap-10 sm:px-6 lg:grid-cols-[minmax(0,6fr)_minmax(0,5fr)] lg:gap-14 lg:px-8">
        <div className="min-w-0 lg:pt-4">
          <h1
            className="hero-rise max-w-xl font-display text-[2.5rem] font-bold leading-[1.0] tracking-tight sm:text-6xl lg:text-[4.5rem]"
            data-hero-animate="false"
          >
            {t('pass.home.title')}
          </h1>
          <p className="mt-4 max-w-md text-lg leading-relaxed text-brand-100">
            {t('pass.home.lede')}
          </p>
          {searchCard && <div className="mt-6">{searchCard}</div>}
        </div>
        <div className="min-w-0">
          <HeroFannedDeck events={events} loading={loading} />
        </div>
      </div>
    </section>
  )
}
