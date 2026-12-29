import { readFileSync } from 'node:fs'
import { resolve } from 'node:path'
import { Linter } from 'eslint'
import { describe, expect, it } from 'vitest'

// Every page and component a buyer can reach: discovery, waiting room, checkout,
// confirmation, recovery, tickets and passes, transfers, waivers, legal, privacy and auth.
const pages = [
  'EventDetailPage', 'EventsPage', 'HomePage', 'CheckoutWaitingRoomPage', 'CheckoutPage', 'OrderConfirmationPage',
  'TicketPage', 'MyTicketsPage', 'OrderRecoveryPage', 'TicketTransferAcceptPage', 'WaiverSignPage', 'PolicyPage',
  'PrivacyRequestsPage', 'HostPage', 'OrganizerPage', 'VenuePage', 'SavedPage', 'CollectionsPage', 'CollectionPage',
  'PrivatePreviewPage', 'SignInPage', 'SignUpPage',
  'DistributionRedirectPage', 'DoorPaymentReturnPage', 'EmailPreferencesPage', 'UnsubscribePage',
]
const components = [
  'Navbar', 'Footer', 'Layout', 'EventCard', 'EventCover', 'EventRack', 'EventTicket', 'TicketFan', 'OrderTicket', 'TicketStamp', 'TearTicket', 'PublicMessage', 'EventCatalogSection',
  'EventCodeEntry', 'EventDescription', 'EventPageSections', 'EventAlertsSignup', 'LatestEventUpdate',
  'EventUpdatesPanel', 'BuyerTitleBand', 'BuyerEventText', 'BuyerTicketTypeText', 'GetDirections', 'VenueMapPreview',
  'WhosGoing', 'MarketplacePagination', 'TicketTypesSection', 'AgeDisclosureBadge', 'PriceDisclosure', 'SeatSelector',
  'WaitlistForm', 'PaidCheckoutGate', 'PaymentForm', 'PaymentModeBanner', 'StripeProvider', 'TestPaymentBadge',
  'checkout/AgeDisclosureSection', 'checkout/RegistrationQuestionField', 'PassTicketCard', 'BuyerTicketPass', 'Ticket',
  'TicketSwitcher', 'TranslatedTicketContent', 'QRCode', 'TransferTicketDialog', 'PendingTransfer',
  'PolicyLanguageNotice', 'MachineTranslationNotice', 'LanguageSwitcher', 'InstallAppHelp', 'SupportLink',
  'EmailPreferencesLink', 'OrganizerEmailOptIn', 'GuamPhoto', 'ProtectedRoute', 'SEO',
  'FormErrorSummary', 'EmptyInventory', 'ErrorFallback', 'PageLoading', 'RouteLoading',
  'NotFound', 'EnvironmentBanner', 'ClerkProviderWrapper', 'NoTranslate',
]
// Not audited: src/ServiceCheck.jsx owns the staff-only offline scanner;
// FeeTermsNote, EventAccessNotice, VerificationNotice, AudienceMailingsPage,
// and PlatformInvitationAcceptPage are staff/organizer surfaces; and
// DemoPreviewBanner only renders in fictional demo builds.
const files = [...pages.map(name => `pages/${name}.jsx`), ...components.map(name => `components/${name}.jsx`)]
// The product name (also split across styled spans) and Stripe's test card number stay as written.
const literalNames = new Set(['HåfaPass', 'Håfa', 'Pass', '4242 4242 4242 4242'])
// `ariaLabel` is the prop ChipRow forwards to aria-label.
const visibleAttributes = new Set(['aria-label', 'ariaLabel', 'aria-description', 'aria-valuetext', 'aria-roledescription', 'placeholder', 'alt', 'title'])

// String literals an expression can render: `{'Sold out'}`, `{open ? 'Close' : 'Open'}`,
// `{note || 'None'}` and the static parts of template literals.
function renderedStrings(node) {
  if (!node) return []
  switch (node.type) {
    case 'Literal': return typeof node.value === 'string' ? [[node, node.value]] : []
    case 'TemplateLiteral':
      return [
        ...node.quasis.map(quasi => [quasi, quasi.value.cooked || '']),
        ...node.expressions.flatMap(renderedStrings),
      ]
    case 'ConditionalExpression': return [...renderedStrings(node.consequent), ...renderedStrings(node.alternate)]
    case 'LogicalExpression': return [...renderedStrings(node.left), ...renderedStrings(node.right)]
    default: return []
  }
}

function lint(file, source = readFileSync(resolve(import.meta.dirname, '..', file), 'utf8')) {
  const linter = new Linter()
  const results = linter.verify(source, [{
    files: ['**/*.jsx'],
    languageOptions: { parserOptions: { ecmaVersion: 'latest', sourceType: 'module', ecmaFeatures: { jsx: true } } },
    plugins: { extraction: { rules: { copy: { create(context) {
      const check = (node, text) => {
        if (/[a-zA-Z]{2}/.test(text) && !literalNames.has(text.trim())) context.report({ node, message: `Extract buyer copy: ${text.trim()}` })
      }
      const isVisibleAttribute = node => node?.type === 'JSXAttribute' && visibleAttributes.has(node.name.name)
      return {
        JSXText(node) { check(node, node.value) },
        JSXAttribute(node) {
          if (isVisibleAttribute(node) && node.value?.type === 'Literal') check(node, node.value.value)
        },
        JSXExpressionContainer(node) {
          const parent = node.parent
          if (!['JSXElement', 'JSXFragment'].includes(parent?.type) && !isVisibleAttribute(parent)) return
          for (const [stringNode, text] of renderedStrings(node.expression)) check(stringNode, text)
        },
        CallExpression(node) {
          if (node.callee.name !== 't') return
          const [, options] = node.arguments
          if (renderedStrings(options).length > 0) context.report({ node: options, message: 'Extract buyer copy from a t() default string' })
          if (options?.type !== 'ObjectExpression') return
          for (const property of options.properties) {
            if (property.key?.name === 'defaultValue' && renderedStrings(property.value).some(([, text]) => /[a-zA-Z]{2}/.test(text))) {
              context.report({ node: property.value, message: 'Extract buyer copy from defaultValue' })
            }
          }
        },
      }
    } } } } },
    rules: { 'extraction/copy': 'error' },
  }], { filename: file })
  // Only this rule and parse errors count; disable comments for app lint rules are not ours to judge.
  return results.filter(result => result.fatal || result.ruleId === 'extraction/copy')
}

describe('buyer interface extraction', () => {
  it('flags copy in text, visible attributes, expressions and t() defaults', () => {
    const source = `export default function Sample({ t, open }) {
      return <div className="text-sm">
        <ChipRow ariaLabel="Event actions" />
        <button aria-label={'Close dialog'} title={open ? t('a') : 'Open menu'}>{open || 'Nothing yet'}</button>
        <p>{\`Only \${open ? 'Active' : 'Closed'} left\`} HåfaPass {t('b', 'Fallback copy')} {t('c', { defaultValue: 'Default copy' })}</p>
      </div>
    }`
    expect(lint('components/Sample.jsx', source).map(result => result.message)).toEqual([
      'Extract buyer copy: Event actions',
      'Extract buyer copy: Close dialog',
      'Extract buyer copy: Open menu',
      'Extract buyer copy: Nothing yet',
      'Extract buyer copy: Only',
      'Extract buyer copy: Active',
      'Extract buyer copy: Closed',
      'Extract buyer copy: left',
      'Extract buyer copy from a t() default string',
      'Extract buyer copy from defaultValue',
    ])
  })

  for (const file of files) it(`${file} has no hardcoded English JSX copy`, () => {
    expect(lint(file).map(result => `${result.line}: ${result.message}`)).toEqual([])
  })
})
