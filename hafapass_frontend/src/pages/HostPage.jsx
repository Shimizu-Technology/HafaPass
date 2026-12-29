import { useTranslation } from 'react-i18next'
import { useEffect, useId, useRef, useState } from 'react'
import { Link } from 'react-router-dom'
import { useAuth } from '@clerk/clerk-react'
import { ArrowRight, Check, ChevronDown } from 'lucide-react'
import GuamPhoto from '../components/GuamPhoto'
import ChipRow from '../components/ui/ChipRow'
import apiClient from '../api/client'
import SEO from '../components/SEO'
import usePrefersReducedMotion from '../hooks/usePrefersReducedMotion'
import { activeIntlLocale } from '../utils/locale'
import { organizerPayoutCopy, parseFeeTerms } from '../utils/feeTerms'
import { formatMoneyCents } from '../utils/money'
import { PUBLIC_WEB_URL } from '../utils/site'
import SupportLink from '../components/SupportLink'
import { useSupportContact } from '../utils/supportContact'
import {
  calculateHostPayout, describeFee, hostCtaTargets, MAX_QUANTITY, parseHostPricing, parsePriceInput, parseQuantityInput,
} from '../utils/hostPricing'
import { clerkPublishableKey } from '../utils/demoMode'

const clerkPubKey = clerkPublishableKey()

function usePublicConfig() {
  const [state, setState] = useState({ status: 'loading', config: null })
  const [attempt, setAttempt] = useState(0)
  useEffect(() => {
    let current = true
    setState({ status: 'loading', config: null })
    apiClient.get('/config')
      .then(response => { if (current) setState({ status: 'loaded', config: response.data }) })
      .catch(() => { if (current) setState({ status: 'failed', config: null }) })
    return () => { current = false }
  }, [attempt])
  return { ...state, retry: () => setAttempt(value => value + 1) }
}

function CtaGroup({ targets }) {
  const { t } = useTranslation()
  return (
    <div className="flex flex-wrap items-center gap-x-6 gap-y-1">
      <Link to={targets.primary} className="btn-primary gap-2 text-lg">
        {targets.signedIn ? t('buyerDiscovery.host.goToYourDashboard') : t('buyerDiscovery.host.startHosting')} <ArrowRight aria-hidden="true" className="h-5 w-5" />
      </Link>
      {targets.signIn && <p>{t('buyerDiscovery.host.alreadyHaveAnAccount')}<Link to={targets.signIn} className="pp-link">{t('buyerDiscovery.host.signIn')}</Link></p>}
    </div>
  )
}

// Fictional guests waiting at the door.
const DEMO_GUESTS = {
  general: ['Avery Lindqvist', 'Bram Okafor', 'Dashiell Pruitt'],
  under5: ['Calla Yorke', 'Elowen Marsh', 'Fenwick Abara'],
}
const SCAN_MS = 420

/**
 * The door, to try. Tap a guest's ticket: the phone reads it, and an admitted
 * guest turns the whole first screen green. An Under 5 ticket stops for a check
 * first, as the real scanner does for any ticket type set to verify. Reduced motion skips the beam and
 * the spreading green; the result is the same.
 */
function DoorDemo({ onState }) {
  const { t } = useTranslation()
  const id = useId()
  const reducedMotion = usePrefersReducedMotion()
  // ready | scanning | admitted | hold | cancelled
  const [screen, setScreen] = useState('ready')
  const [guest, setGuest] = useState(null)
  const [line, setLine] = useState({ general: 0, under5: 0 })
  const [checkedCount, setCheckedCount] = useState(188)
  const result = useRef(null)
  const focusResult = useRef(false)
  const scanTimer = useRef(0)

  useEffect(() => () => clearTimeout(scanTimer.current), [])
  useEffect(() => {
    onState(screen)
    // Admit and Cancel disappear once used; focus moves to the result.
    if (focusResult.current) { focusResult.current = false; result.current?.focus({ preventScroll: true }) }
  }, [screen, onState])

  const finish = (next, kind) => {
    setScreen(next)
    if (next === 'admitted') setCheckedCount(count => Math.min(290, count + 1))
    // That guest has been dealt with; the next one steps up.
    if (next !== 'hold') setLine(current => ({ ...current, [kind]: (current[kind] + 1) % DEMO_GUESTS[kind].length }))
  }
  const scan = kind => {
    clearTimeout(scanTimer.current)
    setGuest({ name: DEMO_GUESTS[kind][line[kind]], kind })
    const next = kind === 'general' ? 'admitted' : 'hold'
    if (reducedMotion) return finish(next, kind)
    setScreen('scanning')
    scanTimer.current = window.setTimeout(() => finish(next, kind), SCAN_MS)
  }
  const decide = next => { focusResult.current = true; finish(next, guest.kind) }
  const label = kind => t(`buyerDiscovery.host.doorDemo.${kind}Ticket`)

  return (
    <div className="ho-door">
      <p id={`${id}-try`} className="ho-try">{t('public.host.tryDoor')}</p>
      <div role="group" aria-labelledby={`${id}-try`} className="ho-line">
        {['general', 'under5'].map(kind => <button key={kind} type="button" onClick={() => scan(kind)} className="ho-ticket tactile-press">
          <span aria-hidden="true" className="tk-paper"><img src="/images/app/lantern-market.webp" alt="" /></span>
          <img src="/images/app/lantern-market.webp" alt="" width="800" height="450" className="ho-poster" />
          <span className="ho-guest font-display">{DEMO_GUESTS[kind][line[kind]]}</span>
          <small>{label(kind)}</small>
        </button>)}
      </div>
      <div className="ho-phone">
        <div ref={result} tabIndex={-1} aria-live="polite" data-door-state={screen} className="ho-screen">
          <p className="ho-bar"><span>{t('buyerDiscovery.host.doorScanner')}</span>
            <span data-testid="door-checked-counter" className="tabular-nums"><span className="sr-only">{t('buyerDiscovery.host.checkedIn')} </span><b data-testid="door-checked-count">{checkedCount}</b> {t('public.host.ofSold', { count: 290 })}</span></p>
          {(screen === 'ready' || screen === 'scanning') && <div className="ho-view">
            <div aria-hidden="true" className="ho-finder" />
            <p>{t(screen === 'ready' ? 'public.host.ready' : 'public.host.reading')}</p>
          </div>}
          {screen === 'admitted' && <div className="ho-view">
            <Check aria-hidden="true" className="ho-check" strokeWidth={3} />
            <p className="ho-word font-display">{t('buyerDiscovery.host.admitted')}</p>
            <p className="ho-name">{guest.name}<br />{label(guest.kind)}</p>
          </div>}
          {screen === 'hold' && <div className="ho-view">
            <p className="sr-only">{t('buyerDiscovery.host.doorDemo.verifyFirst')}</p>
            <p className="ho-word font-display">{t('public.host.checkAge')}</p>
            <p className="ho-name">{guest.name}<br />{label(guest.kind)}</p>
            <div className="ho-decide">
              <button type="button" className="min-h-12" onClick={() => decide('admitted')}>{t('buyerDiscovery.host.doorDemo.confirmAdmit')}</button>
              <button type="button" className="min-h-12" onClick={() => decide('cancelled')}>{t('buyerDiscovery.host.doorDemo.cancel')}</button>
            </div>
          </div>}
          {screen === 'cancelled' && <div className="ho-view">
            <p className="ho-word font-display">{t('buyerDiscovery.host.doorDemo.notAdmitted')}</p>
            <p className="ho-name">{t('buyerDiscovery.host.doorDemo.notUsed')}</p>
          </div>}
        </div>
      </div>
      <p className="ho-note">{t('buyerDiscovery.host.doorDemo.fictional')}</p>
    </div>
  )
}

function ResultRow({ label, value, strong = false }) {
  return <div data-strong={strong || undefined}><dt>{label}</dt><dd className={`tabular-nums ${strong ? 'font-display' : ''}`}>{value}</dd></div>
}

function FeeCalculator({ pricing, reserve }) {
  const { t } = useTranslation()
  const id = useId()
  const [priceInput, setPriceInput] = useState('25')
  const [quantityInput, setQuantityInput] = useState('1')
  const priceCents = parsePriceInput(priceInput)
  const quantity = parseQuantityInput(quantityInput)
  const priceError = priceInput.trim() && priceCents === null ? t('buyerDiscovery.host.enterATicketPriceLike25Or') : null
  const quantityError = quantityInput.trim() && quantity === null ? t('buyerDiscovery.host.enterAWholeNumberFrom1To', { value1: MAX_QUANTITY.toLocaleString(activeIntlLocale()) }) : null
  const ready = priceCents !== null && quantity !== null
  const result = ready ? calculateHostPayout({ priceCents, quantity, pricing }) : null
  const money = cents => (result ? formatMoneyCents(cents) : '—')
  const ticketsLabel = t('buyerDiscovery.host.ticketCount', { count: quantity || 1, formattedCount: (quantity || 1).toLocaleString(activeIntlLocale()) })
  const absorbsMoreThanPrice = Boolean(result?.feeExceedsPrice)
  // Only a confirmed platform bearer means the organizer keeps the full price.
  const receiveLabel = pricing.processingIncluded === true ? t('buyerDiscovery.host.youReceive') : t('buyerDiscovery.host.youReceiveBeforeCardProcessing')
  const summary = result
    ? t('buyerDiscovery.host.buyerPaysYouReceiveIfYouAbsorb', { value1: money(result.buyerPays.buyerTotalCents), value2: money(result.buyerPays.organizerReceivesCents), value3: money(result.organizerAbsorbs.organizerReceivesCents), value4: pricing.processingIncluded === true ? '' : t('buyerDiscovery.host.beforeCardProcessing') })
    : ''

  const options = [['buyerPaysTheFee', result?.buyerPays], ['youAbsorbTheFee', result?.organizerAbsorbs]]
  return (
    <div className="ho-calc">
      <p role="status" className="sr-only">{summary}</p>
      <h3 className="pp-h3 font-display">{t('buyerDiscovery.host.feeCalculator')}</h3>
      <div className="mt-4 grid grid-cols-[minmax(0,1fr)_7rem] gap-3">
        <div>
          <label htmlFor={`${id}-price`} className="mb-1.5 block text-base font-semibold text-ink">{t('buyerDiscovery.host.ticketPrice')}</label>
          <div className="relative">
            <span aria-hidden="true" className="pointer-events-none absolute left-4 top-1/2 -translate-y-1/2 text-neutral-500">$</span>
            <input id={`${id}-price`} type="text" inputMode="decimal" autoComplete="off" enterKeyHint="done" value={priceInput}
              onChange={event => setPriceInput(event.target.value)} placeholder="e.g. 25.00"
              aria-invalid={priceError ? true : undefined} aria-describedby={priceError ? `${id}-price-error` : undefined}
              className={`input !pl-8 text-base tabular-nums ${priceError ? 'input-error' : ''}`} />
          </div>
        </div>
        <div>
          <label htmlFor={`${id}-quantity`} className="mb-1.5 block text-base font-semibold text-ink">{t('buyerDiscovery.host.tickets2')}</label>
          <input id={`${id}-quantity`} type="text" inputMode="numeric" pattern="[0-9]*" autoComplete="off" enterKeyHint="done" value={quantityInput}
            onChange={event => setQuantityInput(event.target.value)}
            aria-invalid={quantityError ? true : undefined} aria-describedby={quantityError ? `${id}-quantity-error` : undefined}
            className={`input text-base tabular-nums ${quantityError ? 'input-error' : ''}`} />
        </div>
      </div>
      <ChipRow role="group" ariaLabel={t('buyerDiscovery.host.tryATicketPrice')} bleed="none" className="mt-3">
        {[10, 25, 59].map(price => (
          <button
            key={price}
            type="button"
            aria-pressed={priceCents === price * 100}
            onClick={() => setPriceInput(String(price))}
            className="chip tabular-nums"
          >
            {new Intl.NumberFormat(activeIntlLocale(), { style: 'currency', currency: 'USD', maximumFractionDigits: 0 }).format(price)}
          </button>
        ))}
      </ChipRow>
      {priceError && <p id={`${id}-price-error`} className="mt-2 text-sm text-red-700">{priceError}</p>}
      {quantityError && <p id={`${id}-quantity-error`} className="mt-2 text-sm text-red-700">{quantityError}</p>}
      {result && result.subtotalCents === 0 && <p className="mt-5 flex items-start gap-2 font-semibold"><Check aria-hidden="true" className="mt-1 h-4 w-4 shrink-0" />{t('buyerDiscovery.host.freeTicketsHaveNoHåfaPassFee')}</p>}
      <div className="ho-totals">
        {options.map(([key, figures]) => <section key={key} aria-labelledby={`${id}-${key}`}>
          <h4 id={`${id}-${key}`} className="font-bold">{t(`buyerDiscovery.host.${key}`)}</h4>
          <dl>
            <ResultRow label={t('buyerDiscovery.host.buyerPaysFor', { ticketsLabel })} value={money(figures?.buyerTotalCents)} />
            <ResultRow label={t('buyerDiscovery.host.håfapassFee')} value={money(result?.feeCents)} />
            <ResultRow label={receiveLabel} value={money(figures?.organizerReceivesCents)} strong />
          </dl>
        </section>)}
      </div>
      <p className="mt-4">{t('public.host.splitNote')}</p>
      {reserve && <p className="mt-3 font-semibold">{reserve}</p>}
      {absorbsMoreThanPrice && <p className="mt-4">{t('buyerDiscovery.host.atThisPriceTheFeeIsMore')}</p>}
      {!ready && !priceError && !quantityError && <p className="mt-4">{t('buyerDiscovery.host.enterATicketPriceAndNumberOf')}</p>}
      <p className="mt-5 text-sm text-ink-muted">{t('buyerDiscovery.host.estimateForOneOrderBeforePromoCodes')}{pricing.processingIncluded === true
        ? t('buyerDiscovery.host.cardProcessingIsIncludedInTheHåfaPass')
        : t('buyerDiscovery.host.cardProcessingIsDeductedFromYourProceeds')}
      {' '}{t('buyerDiscovery.host.yourDashboardShowsTheExactAmountsFor')}</p>
    </div>
  )
}

function PricingSection({ configState, payoutSummary, reserve }) {
  const { t } = useTranslation()
  const pricing = configState.status === 'loaded' ? parseHostPricing(configState.config) : null
  const points = ['noSetupOrMonthlyFees', 'freeTicketsAreAlwaysFree', 'chooseWhetherBuyersPayTheFeeOr']

  return (
    <section id="pricing" aria-labelledby="pricing-heading" className="pp-sec scroll-mt-16">
      <div className="pp-wrap ho-pricing">
        <div>
          <h2 id="pricing-heading" className="pp-h2 font-display">{t('public.host.pricingTitle')}</h2>
          <div className="ho-fee">
            {configState.status === 'loading' && <div role="status" aria-label={t('buyerDiscovery.host.loadingPricing')} className="h-24 max-w-sm rounded-lg bg-paper-deep" />}
            {pricing && <>
              <p className="pp-h3 font-display" data-testid="host-fee-summary">{describeFee(pricing, t)}</p>
              {pricing.processingIncluded === true && <>
                <p className="mt-2 text-lg font-bold">{t('buyerDiscovery.host.cardProcessingIncluded')}</p>
                <p className="pp-lede mt-3">{t('buyerDiscovery.host.keepYourTicketPrice')}</p>
              </>}
            </>}
            {configState.status !== 'loading' && !pricing && <div role="status">
              <p className="pp-h3 font-display">{t('buyerDiscovery.host.currentRatesArenTAvailableRightNow')}</p>
              <p className="pp-lede mt-3">{t('buyerDiscovery.host.paidTicketsCarryAPerTicketHåfaPass')}</p>
              <div className="mt-3 flex flex-wrap gap-x-6">
                <button type="button" onClick={configState.retry} className="pp-link">{t('buyerDiscovery.host.tryAgain')}</button>
                <SupportLink subject={t('buyerDiscovery.host.håfapassPricing')} className="pp-link">{t('buyerDiscovery.host.emailUs')}</SupportLink>
              </div>
            </div>}
          </div>
          <ul className="mt-5 space-y-2.5 font-semibold">
            {points.map(key => <li key={key} className="flex items-start gap-3"><Check aria-hidden="true" className="mt-1 h-5 w-5 shrink-0 text-brand-700" /><span>{t(`buyerDiscovery.host.${key}`)}</span></li>)}
          </ul>
          <p className="mt-5 text-ink-muted">{payoutSummary} {t('buyerDiscovery.host.cancellationPromise')}</p>
        </div>
        <div className="min-w-0">
          {pricing ? <FeeCalculator pricing={pricing} reserve={reserve} /> : configState.status === 'loading' ? <div aria-hidden="true" className="h-[34rem] rounded-2xl bg-white" /> : null}
        </div>
      </div>
    </section>
  )
}

function faqItems(pricing, payout, t) {
  const feeAnswer = pricing
    ? t('buyerDiscovery.host.håfapassChargesThereAreNoSetupOr', { value1: describeFee(pricing, t), value2: pricing.processingIncluded ? t('buyerDiscovery.host.withCardProcessingIncluded') : '', value3: pricing.processingIncluded ? '' : t('buyerDiscovery.host.processingDeducted') })
    : t('buyerDiscovery.host.paidTicketsCarryAPerTicketHåfaPass2')
  return [
    { q: t('buyerDiscovery.host.howMuchDoesHåfaPassCost'), a: feeAnswer },
    { q: t('buyerDiscovery.host.whoPaysTheFeeMeOrMy'), a: t('buyerDiscovery.host.youDecideForEachEventBuyersCan') },
    { q: t('buyerDiscovery.host.canIHostAFreeEvent'), a: t('buyerDiscovery.host.yesFreeTicketsHaveNoHåfaPassFee') },
    { q: t('buyerDiscovery.host.whenDoIGetPaid'), a: <>{payout.summary}{' '}{payout.detail && `${payout.detail} `}{t('buyerDiscovery.host.payoutSettlementStatement')}{' '}<Link to="/policies/organizer-agreement" className="inline-flex min-h-11 items-center font-semibold text-ink underline underline-offset-4">{t('buyerDiscovery.host.payoutAgreementLink')}</Link></> },
    { q: t('buyerDiscovery.host.howDoRefundsWork'), a: <>{t('buyerDiscovery.host.cancellationPromise')}{' '}{t('buyerDiscovery.host.youSetTheRefundRulesForYour')}<Link to="/policies/refunds" className="inline-flex min-h-11 items-center font-semibold text-ink underline underline-offset-4">{t('buyerDiscovery.host.refundCancellationPolicy')}</Link>.</> },
    { q: t('buyerDiscovery.host.doesMyDoorStaffNeedAnApp'), a: t('buyerDiscovery.host.noStaffOpenTheScannerInTheir') },
    { q: t('buyerDiscovery.host.howDoIGetHelp'), a: <>{t('buyerDiscovery.host.emailTheHåfaPassTeamAtAnyPoint')}<SupportLink subject={t('buyerDiscovery.host.hostingOnHåfaPass')} className="inline-flex min-h-11 items-center font-semibold text-ink underline underline-offset-4">{t('buyerDiscovery.host.contactSupport')}</SupportLink>.</> },
  ]
}

const SCREENS = [
  ['create', 'createYourEvent', 'addYourDateVenueArtworkAndTicket'],
  ['sales', 'sellAndShare', 'shareYourEventLinkBuyersPayBy'],
  ['door', 'scanAtTheDoorAndGetPaid', 'yourTeamChecksGuestsInFromTheir'],
]
const DOOR_TOOLS = [
  ['doorScannerOnAnyPhone', 'scanTicketsInThePhoneSBrowser'],
  ['cashBoxOffice', 'sellTicketsAtTheDoorForCash'],
  ['teamRoles', 'inviteManagersFinanceMarketingBoxOfficeAnd'],
]

function HostContent({ targets }) {
  const { t } = useTranslation()
  const support = useSupportContact()
  const configState = usePublicConfig()
  const [door, setDoor] = useState('ready')
  const pricing = configState.status === 'loaded' ? parseHostPricing(configState.config) : null
  const payout = organizerPayoutCopy(t, parseFeeTerms(configState.config))
  const h = key => t(`buyerDiscovery.host.${key}`)

  return (
    <div className="bg-paper text-ink">
      <SEO title={h('hostYourEvent')} description={h('sellTicketsForYourGuamEventWith')} url={`${PUBLIC_WEB_URL}/host`} image={`${PUBLIC_WEB_URL}/og-host.jpg`} />

      <section aria-labelledby="host-heading" data-header-band="dark" data-door={door} className="ho-hero surface-dark">
        <div className="pp-wrap ho-grid">
          <div className="min-w-0">
            <h1 id="host-heading" className="pp-h1 font-display">{t('public.host.title')}</h1>
            <p className="pp-lede ho-lede">{t('public.host.lede')}</p>
            <div className="mt-5"><CtaGroup targets={targets} /></div>
          </div>
          <DoorDemo onState={setDoor} />
        </div>
      </section>

      <PricingSection configState={configState} payoutSummary={payout.summary} reserve={payout.reserve} />

      <section aria-labelledby="publish-heading" className="pp-dark surface-dark pp-sec">
        <div className="pp-wrap">
          <h2 id="publish-heading" className="pp-h2 font-display max-w-3xl">{h('publishYourself')}</h2>
          <ol role="list" tabIndex={0} aria-labelledby="publish-heading" className="hm-screens">
            {SCREENS.map(([file, title, body]) => <li key={file}>
              <div className="pp-phone"><img src={`/images/app/${file}.webp`} alt={t(`public.host.${file}Alt`)} width="780" height="1500" loading="lazy" decoding="async" /></div>
              <h3 className="pp-h3 font-display">{h(title)}</h3>
              <p>{h(body)}</p>
            </li>)}
          </ol>
          <p className="mt-7 text-sm text-brand-100">{t('public.home.screensNote')}</p>
          <div className="ho-verify">
            <h3 className="pp-h3 font-display">{h('oneTimeVerification')}</h3>
            <p>{h('verificationBody')}</p>
          </div>
        </div>
      </section>

      <section aria-labelledby="door-heading" className="pp-sec">
        <div className="pp-wrap ho-doorway">
          <h2 id="door-heading" className="pp-h2 font-display">{h('runTheDoor')}</h2>
          <div className="pp-phone"><img src="/images/app/box-office.webp" alt={t('public.host.boxOfficeAlt')} width="780" height="1500" loading="lazy" decoding="async" /></div>
          <ul role="list" className="ho-tools">
            {DOOR_TOOLS.map(([title, body]) => <li key={title}><h3 className="pp-h3 font-display">{h(title)}</h3><p>{h(body)}</p></li>)}
          </ul>
        </div>
      </section>

      <section aria-labelledby="local-help-heading" className="pp-photo-band surface-dark">
        <GuamPhoto photo="tumonSunset" />
        <div className="pp-wrap pp-photo-band-in">
          <h2 id="local-help-heading" className="pp-h1 font-display max-w-4xl">{h('localHelp')}</h2>
          <div className="max-w-xl">
            <p className="pp-lede font-semibold">{h('localHelpBody')}</p>
            {(support.email || support.tel) && <div className="mt-4 flex flex-wrap items-center gap-x-6 gap-y-2">
              {support.email && <SupportLink subject={h('hostingOnHåfaPass')} className="ho-talk">{h('firstEventHelp')}</SupportLink>}
              {support.tel && <a href={support.tel} className="pp-link text-lg">{support.phone}</a>}
            </div>}
          </div>
        </div>
      </section>

      <section aria-labelledby="faq-heading" className="pp-sec">
        <div className="pp-wrap ho-faq">
          <h2 id="faq-heading" className="pp-h2 font-display">{h('questionsOrganizersAsk')}</h2>
          <div className="border-b border-perforation">
            {faqItems(pricing, payout, t).map(({ q, a }) => (
              <details key={q} className="host-faq group border-t border-perforation">
                <summary className="flex min-h-14 cursor-pointer list-none items-center justify-between gap-4 rounded py-4 text-left text-lg font-bold focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-focus [&::-webkit-details-marker]:hidden">
                  {q}
                  <ChevronDown aria-hidden="true" className="h-5 w-5 shrink-0 text-ink-muted transition-transform duration-200 ease-out-strong group-open:rotate-180" />
                </summary>
                <div className="host-faq-answer pb-5 pr-9 leading-relaxed text-ink-muted">{a}</div>
              </details>
            ))}
          </div>
        </div>
      </section>

      <section aria-labelledby="final-cta-heading" className="pp-dark surface-dark pp-sec">
        <div className="pp-wrap">
          <h2 id="final-cta-heading" className="pp-h2 font-display max-w-3xl">{h('readyToSellYourFirstTicket')}</h2>
          <p className="pp-lede mt-4 max-w-xl">{h('createYourOrganizerProfileInAMinute')}</p>
          <div className="mt-6"><CtaGroup targets={targets} /></div>
        </div>
      </section>
    </div>
  )
}

function ClerkHostPage() {
  const { isLoaded, isSignedIn } = useAuth()
  return <HostContent targets={hostCtaTargets({ clerkEnabled: true, isLoaded, isSignedIn })} />
}

export default function HostPage() {
  return clerkPubKey ? <ClerkHostPage /> : <HostContent targets={hostCtaTargets({ clerkEnabled: false })} />
}
