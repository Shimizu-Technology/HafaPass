import i18next from 'i18next'
import en from '../locales/en.json'
import { LANGUAGES, normalizeLanguage } from '../utils/locale'

// Clerk renders its own sign-in/up cards; these values mirror the HafaPass tokens in
// tailwind.config.js so the auth screens use the same primary action (red), text,
// radius and font as the rest of the site.
export const clerkAppearance = {
  variables: {
    colorPrimary: '#c9362e', // action
    colorDanger: '#b91c1c', // action-danger
    colorForeground: '#0f172a', // content
    colorMutedForeground: '#475569', // content-muted
    colorInputForeground: '#0f172a',
    colorInput: '#ffffff',
    colorBackground: '#ffffff',
    fontFamily: '"Plus Jakarta Sans Variable", system-ui, -apple-system, sans-serif',
    borderRadius: '0.75rem',
  },
  elements: {
    rootBox: 'w-full max-w-md',
    headerTitle: 'font-display font-bold',
    cardBox: 'w-full max-w-full',
    card: 'w-full max-w-full shadow-card border border-neutral-200/60',
    formButtonPrimary: 'min-h-11 font-semibold normal-case shadow-none transition-[background-color,transform] duration-150 ease-out-strong hover:bg-action-hover active:scale-[0.97]',
    socialButtonsBlockButton: 'min-h-11',
    formFieldInputShowPasswordButton: 'min-h-11 min-w-11 inline-flex items-center justify-center',
    footerAction: 'flex flex-wrap items-center justify-center gap-x-1',
    footerActionLink: 'inline-block min-h-11 min-w-11 py-3 -my-3 whitespace-nowrap align-middle font-semibold text-brand-800 hover:text-brand-900',
    formFieldInput: 'min-h-11',
  },
}

function readEnglishKey(key, options) {
  const raw = key.split('.').reduce((cursor, part) => cursor?.[part], en)
  if (typeof raw !== 'string') return key
  if (!options) return raw
  return raw.replace(/\{\{\s*(\w+)\s*\}\}/g, (_match, name) => (options[name] ?? ''))
}

function defaultTranslate(key, options) {
  if (i18next.isInitialized) return i18next.t(key, options)
  return readEnglishKey(key, options)
}

function clerkLocaleTag(language) {
  const normalized = normalizeLanguage(language)
  if (normalized) {
    return LANGUAGES.find(entry => entry.code === normalized)?.intl || 'en-US'
  }
  return language || 'en-US'
}

// Clerk React 5.61.9 / @clerk/shared LocalizationResource: start title and
// subtitle have separate combined-flow keys. Partial resources retain all
// other Clerk wording and the free-plan branding while resolving our auth copy
// and accessible names through i18next.
export function buildClerkLocalization(t = defaultTranslate, language = 'en') {
  const signInTitle = t('auth.clerk.signIn.title')
  const signInSubtitle = t('auth.clerk.signIn.subtitle')
  const signUpTitle = t('auth.clerk.signUp.title')
  const signUpSubtitle = t('auth.clerk.signUp.subtitle')

  return {
    locale: clerkLocaleTag(language),
    socialButtonsBlockButton: t('auth.clerk.continueWithProvider', { provider: '{{provider|titleize}}' }),
    dividerText: t('auth.clerk.dividerText'),
    formButtonPrimary: t('auth.clerk.continue'),
    formButtonPrimary__verify: t('auth.clerk.verify'),
    backButton: t('auth.clerk.back'),
    formFieldLabel__emailAddress: t('auth.clerk.emailAddress'),
    formFieldInputPlaceholder__emailAddress: t('auth.clerk.emailPlaceholder'),
    formFieldLabel__password: t('auth.clerk.password'),
    formFieldInputPlaceholder__password: t('auth.clerk.passwordPlaceholder'),
    formFieldLabel__firstName: t('auth.clerk.firstName'),
    formFieldInputPlaceholder__firstName: t('auth.clerk.firstNamePlaceholder'),
    formFieldLabel__lastName: t('auth.clerk.lastName'),
    formFieldInputPlaceholder__lastName: t('auth.clerk.lastNamePlaceholder'),
    formFieldAction__forgotPassword: t('auth.clerk.forgotPassword'),
    formFieldHintText__optional: t('auth.clerk.optional'),
    footerActionLink__useAnotherMethod: t('auth.clerk.useAnotherMethod'),
    signIn: {
      start: {
        title: signInTitle,
        titleCombined: signInTitle,
        subtitle: signInSubtitle,
        subtitleCombined: signInSubtitle,
        actionText: t('auth.clerk.signIn.actionText'),
        actionLink: t('auth.clerk.signIn.actionLink'),
      },
      password: {
        title: t('auth.clerk.enterPasswordTitle'),
        subtitle: t('auth.clerk.enterPasswordSubtitle'),
        actionLink: t('auth.clerk.useAnotherMethod'),
      },
      emailCode: {
        title: t('auth.clerk.checkYourEmail'),
        subtitle: t('auth.clerk.toContinueToHafaPass'),
        formTitle: t('auth.clerk.verificationCode'),
        resendButton: t('auth.clerk.resendCode'),
      },
      forgotPassword: {
        title: t('auth.clerk.forgotPassword'),
        formTitle: t('auth.clerk.verificationCode'),
        resendButton: t('auth.clerk.resendCode'),
      },
      resetPassword: {
        title: t('auth.clerk.resetPassword'),
        formButtonPrimary: t('auth.clerk.resetPassword'),
      },
    },
    signUp: {
      start: {
        title: signUpTitle,
        titleCombined: signUpTitle,
        subtitle: signUpSubtitle,
        subtitleCombined: signUpSubtitle,
        actionText: t('auth.clerk.signUp.actionText'),
        actionLink: t('auth.clerk.signUp.actionLink'),
      },
      emailCode: {
        title: t('auth.clerk.verifyYourEmail'),
        subtitle: t('auth.clerk.enterVerificationCode'),
        formTitle: t('auth.clerk.verificationCode'),
        resendButton: t('auth.clerk.resendCode'),
      },
    },
    userButton: {
      action__manageAccount: t('auth.clerk.userButton.manageAccount'),
      action__signOut: t('auth.clerk.userButton.signOut'),
      action__signOutAll: t('auth.clerk.userButton.signOutAll'),
      action__addAccount: t('auth.clerk.userButton.addAccount'),
      action__openUserMenu: t('auth.clerk.userButton.openUserMenu'),
      action__closeUserMenu: t('auth.clerk.userButton.closeUserMenu'),
    },
  }
}

export const clerkLocalization = buildClerkLocalization(readEnglishKey, 'en')
