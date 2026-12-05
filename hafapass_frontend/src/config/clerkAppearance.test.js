import { describe, expect, it } from 'vitest'
import i18next from 'i18next'
import tailwindConfig from '../../tailwind.config.js'
import en from '../locales/en.json'
import { buildClerkLocalization, clerkAppearance, clerkLocalization } from './clerkAppearance'

function fakeResources(source, path = '') {
  return Object.fromEntries(Object.entries(source).map(([key, value]) => {
    const full = path ? `${path}.${key}` : key
    return [key, typeof value === 'object'
      ? fakeResources(value, full)
      : `XX:${full} ${(value.match(/\{\{[^}]+\}\}/g) || []).join('')}`.trim()]
  }))
}

describe('Clerk appearance', () => {
  it('uses the HafaPass primary action, text and danger tokens', () => {
    const { colors } = tailwindConfig.theme.extend
    expect(clerkAppearance.variables).toMatchObject({
      colorPrimary: colors.action.DEFAULT,
      colorDanger: colors.action.danger,
      colorForeground: colors.content.DEFAULT,
      colorMutedForeground: colors.content.muted,
      borderRadius: '0.75rem',
    })
    expect(clerkAppearance.variables.fontFamily).toContain('Plus Jakarta Sans Variable')
  })
})

it('brands the standard and combined Clerk screens while preserving partial defaults', () => {
  for (const [flow, title] of [['signIn', 'Sign in to HåfaPass'], ['signUp', 'Create your HåfaPass account']]) {
    expect(clerkLocalization[flow].start.title).toBe(title)
    expect(clerkLocalization[flow].start.titleCombined).toBe(title)
    expect(clerkLocalization[flow].start.subtitleCombined).toBe(clerkLocalization[flow].start.subtitle)
  }
  expect(clerkLocalization.signUp.start.subtitle).toContain("You don't need an account to buy tickets.")
  expect(clerkLocalization.socialButtonsBlockButton).toBe('Continue with {{provider|titleize}}')
  expect(clerkLocalization.userButton.action__openUserMenu).toBe('Open user menu')
  expect(clerkLocalization.userButton.action__closeUserMenu).toBe('Close user menu')
  expect(clerkLocalization.formFieldLabel__newPassword).toBe('New password')
  expect(clerkLocalization.formFieldLabel__confirmPassword).toBe('Confirm password')
  expect(clerkLocalization.formFieldLabel__signOutOfOtherSessions).toBe('Sign out of all other devices')
  expect(clerkLocalization.formFieldError__notMatchingPasswords).toBe("Passwords don't match.")
  expect(clerkLocalization.unstable__errors.form_password_incorrect).toContain('Password is incorrect')
  expect(clerkLocalization.unstable__errors.form_code_incorrect).toContain('Incorrect verification code')
  expect(clerkLocalization.unstable__errors.form_identifier_not_found).toContain("Couldn't find your account")
  expect(clerkAppearance.elements.userButtonBox).toContain('notranslate')
  expect(clerkAppearance.elements.userButtonTrigger).toContain('notranslate')
  expect(clerkAppearance.elements.userButtonPopoverRootBox).toContain('notranslate')
  expect(clerkAppearance.elements.userButtonPopoverCard).toContain('notranslate')
  expect(clerkAppearance.elements.userButtonPopoverMain).toContain('notranslate')
  expect(clerkAppearance.elements.modalBackdrop).toContain('notranslate')
  expect(clerkAppearance.elements.modalContent).toContain('notranslate')
  expect(clerkAppearance.elements.footerActionLink).not.toContain('inline-flex')
  expect(clerkAppearance.elements.footerActionLink).toContain('min-h-11')
  expect(clerkAppearance.elements).not.toHaveProperty('footer', 'hidden')
})

describe('buildClerkLocalization', () => {
  it('resolves Clerk sign-in/up strings and accessible names through i18next', async () => {
    const instance = i18next.createInstance()
    await instance.init({
      lng: 'ja',
      fallbackLng: 'en',
      resources: {
        en: { translation: en },
        ja: { translation: fakeResources(en) },
      },
      interpolation: { escapeValue: false },
    })

    const localized = buildClerkLocalization(instance.t.bind(instance), 'ja')
    expect(localized.locale).toBe('ja-JP')
    expect(localized.signIn.start.title).toBe('XX:auth.clerk.signIn.title')
    expect(localized.signIn.start.titleCombined).toBe('XX:auth.clerk.signIn.title')
    expect(localized.signIn.start.subtitle).toBe('XX:auth.clerk.signIn.subtitle')
    expect(localized.signUp.start.title).toBe('XX:auth.clerk.signUp.title')
    expect(localized.signUp.start.subtitle).toBe('XX:auth.clerk.signUp.subtitle')
    expect(localized.formButtonPrimary).toBe('XX:auth.clerk.continue')
    expect(localized.formFieldLabel__emailAddress).toBe('XX:auth.clerk.emailAddress')
    expect(localized.formFieldLabel__newPassword).toBe('XX:auth.clerk.newPassword')
    expect(localized.formFieldLabel__confirmPassword).toBe('XX:auth.clerk.confirmPassword')
    expect(localized.formFieldLabel__signOutOfOtherSessions).toBe('XX:auth.clerk.signOutOfOtherSessions')
    expect(localized.backButton).toBe('XX:auth.clerk.back')
    expect(localized.socialButtonsBlockButton).toBe('XX:auth.clerk.continueWithProvider {{provider|titleize}}')
    expect(localized.userButton.action__openUserMenu).toBe('XX:auth.clerk.userButton.openUserMenu')
    expect(localized.userButton.action__closeUserMenu).toBe('XX:auth.clerk.userButton.closeUserMenu')
    expect(localized.userButton.action__signOut).toBe('XX:auth.clerk.userButton.signOut')
    expect(localized.formFieldError__notMatchingPasswords).toBe('XX:auth.clerk.errors.notMatchingPasswords')
    expect(localized.formFieldError__verificationLinkExpired).toBe('XX:auth.clerk.errors.verificationLinkExpired')
    expect(localized.unstable__errors.form_password_incorrect).toBe('XX:auth.clerk.errors.passwordIncorrect')
    expect(localized.unstable__errors.form_password_or_identifier_incorrect).toBe('XX:auth.clerk.errors.passwordOrIdentifierIncorrect')
    expect(localized.unstable__errors.form_password_length_too_short).toBe('XX:auth.clerk.errors.passwordLengthTooShort')
    expect(localized.unstable__errors.form_password_pwned).toBe('XX:auth.clerk.errors.passwordPwned')
    expect(localized.unstable__errors.form_code_incorrect).toBe('XX:auth.clerk.errors.codeIncorrect')
    expect(localized.unstable__errors.form_identifier_not_found).toBe('XX:auth.clerk.errors.identifierNotFound')
    expect(localized.unstable__errors.form_param_format_invalid__email_address).toBe('XX:auth.clerk.errors.emailFormatInvalid')
    expect(localized.unstable__errors.form_param_nil).toBe('XX:auth.clerk.errors.paramNil')
  })
})
