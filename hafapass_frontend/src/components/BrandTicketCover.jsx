import { useTranslation } from 'react-i18next'

export default function BrandTicketCover() {
  const { t } = useTranslation()
  // The HafaPass pass printed on ink: a dashed print frame, a red Admit-one
  // tab and the promise in the display face. No gradient, no glow.
  return (
    <div
      data-testid="brand-art-frame"
      data-brand-variant="1"
      className="relative aspect-video overflow-hidden bg-[#032827] text-white"
    >
      <svg
        aria-hidden="true"
        viewBox="0 0 1600 900"
        className="pointer-events-none absolute inset-0 h-full w-full"
        preserveAspectRatio="none"
      >
        <rect x="44" y="44" width="1512" height="812" rx="28" fill="none" stroke="#f5f1e8" strokeOpacity="0.22" strokeWidth="3" strokeDasharray="14 12" vectorEffect="non-scaling-stroke" />
      </svg>
      <svg
        aria-hidden="true"
        viewBox="0 0 24 24"
        className="pointer-events-none absolute -right-6 top-1/2 h-[78%] -translate-y-1/2 text-[#f5f1e8] opacity-[0.07]"
        fill="none"
        stroke="currentColor"
        strokeWidth="1.25"
        strokeLinecap="round"
        strokeLinejoin="round"
      >
        <path d="M2 9a3 3 0 0 1 0 6v2a2 2 0 0 0 2 2h16a2 2 0 0 0 2-2v-2a3 3 0 0 1 0-6V7a2 2 0 0 0-2-2H4a2 2 0 0 0-2 2Z" />
        <path d="M13 5v2" />
        <path d="M13 17v2" />
        <path d="M13 11v2" />
      </svg>

      {/* Top-left tab — same position & compact scale as event posters */}
      <div className="pointer-events-none absolute left-5 top-[10.5%] z-10 sm:left-6">
        <span
          data-testid="brand-art-pill"
          className="inline-flex items-center rounded-md bg-action px-2.5 py-[5px] text-[11px] font-bold uppercase leading-none tracking-[0.14em] text-white"
        >
          {t('pass.home.brandArtBadge')}
        </span>
      </div>

      {/* Poster-style vertically centered title block */}
      <div
        data-testid="brand-art-title-block"
        className="absolute inset-x-0 top-[50%] z-10 -translate-y-1/2 px-5 sm:px-6"
      >
        <p className="font-display text-[1.6rem] font-extrabold uppercase leading-[0.98] tracking-[-0.01em] text-white sm:text-[1.95rem]">
          <span className="block">{t('pass.home.brandArtTitle')}</span>
          <span className="block text-[#f5f1e8]">{t('pass.home.brandArtAccent')}</span>
        </p>
        <p className="mt-1.5 max-w-[82%] truncate text-[12px] font-medium leading-snug text-brand-100 sm:mt-2">
          {t('pass.home.brandArtCategories')}
        </p>
        <div aria-hidden="true" className="mt-2.5 h-[3px] w-12 rounded-full bg-action sm:mt-3" />
      </div>
    </div>
  )
}
