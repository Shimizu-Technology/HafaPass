import { render, screen } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { expect, it } from 'vitest'
import { I18nextProvider } from 'react-i18next'
import i18next from 'i18next'
import en from '../locales/en.json'
import MachineTranslationNotice from './MachineTranslationNotice'
import PolicyLanguageNotice from './PolicyLanguageNotice'
import useTranslatedContent from '../hooks/useTranslatedContent'
import { configureEnabledLanguages } from '../utils/locale'

async function setup(lng = 'en', extraResources = {}) {
  const i18n = i18next.createInstance()
  await i18n.init({
    lng,
    fallbackLng: 'en',
    resources: {
      en: { translation: en },
      ...extraResources,
    },
  })
  return i18n
}

function EventText({ event }) {
  const content = useTranslatedContent(event)
  return <div><h1>{content.title}</h1><p>{content.description}</p>{content.notice && <MachineTranslationNotice {...content.notice} />}</div>
}

it('labels machine-translated event text and switches to the original and back', async () => {
  const user = userEvent.setup()
  const event = {
    title: '선셋 피에스타', description: '의자를 가져오세요', machine_translated: true,
    original_content: { title: 'Sunset Fiesta', description: 'Bring a chair' },
  }
  render(<I18nextProvider i18n={await setup('ko')}><EventText event={event} /></I18nextProvider>)

  expect(screen.getByRole('heading')).toHaveTextContent('선셋 피에스타')
  expect(screen.getByText('Translated automatically')).toBeInTheDocument()
  await user.click(screen.getByRole('button', { name: 'Show original' }))
  expect(screen.getByRole('heading')).toHaveTextContent('Sunset Fiesta')
  expect(screen.getByText('Bring a chair')).toBeInTheDocument()
  expect(screen.getByRole('button', { name: 'Show translation' })).toHaveAttribute('aria-pressed', 'true')
  await user.click(screen.getByRole('button', { name: 'Show translation' }))
  expect(screen.getByRole('heading')).toHaveTextContent('선셋 피에스타')
})

it('shows no translation control for original text', async () => {
  render(<I18nextProvider i18n={await setup()}><EventText event={{ title: 'Sunset Fiesta', machine_translated: false }} /></I18nextProvider>)
  expect(screen.queryByRole('button')).not.toBeInTheDocument()
})

it('resolves localized policy and waiver governing notices in non-English locales and omits them in English', async () => {
  expect(en.waivers.originalGoverns).toContain("The organizer's original version governs")
  expect(en.waivers.originalGoverns).not.toMatch(/written in English/i)

  const { unmount } = render(<I18nextProvider i18n={await setup('en')}><PolicyLanguageNotice /></I18nextProvider>)
  expect(screen.queryByRole('note')).not.toBeInTheDocument()
  unmount()
  const { unmount: unmountWaiverEn } = render(<I18nextProvider i18n={await setup('en')}><PolicyLanguageNotice kind="waiver" /></I18nextProvider>)
  expect(screen.queryByRole('note')).not.toBeInTheDocument()
  unmountWaiverEn()

  const jaResources = {
    ja: {
      translation: {
        policy: {
          englishGoverns: 'この規約は英語原文が優先されます。',
        },
        waivers: {
          originalGoverns: 'この同意書は主催者が作成した原文が優先されます。',
        },
      },
    },
  }
  configureEnabledLanguages('ja')
  try {
    const { unmount: unmountPolicyJa } = render(
      <I18nextProvider i18n={await setup('ja', jaResources)}><PolicyLanguageNotice /></I18nextProvider>,
    )
    expect(screen.getByRole('note')).toHaveTextContent('この規約は英語原文が優先されます。')
    expect(screen.getByRole('note')).not.toHaveTextContent('The English version governs')
    unmountPolicyJa()

    render(<I18nextProvider i18n={await setup('ja', jaResources)}><PolicyLanguageNotice kind="waiver" /></I18nextProvider>)
    const waiverNotice = screen.getByRole('note')
    expect(waiverNotice).toHaveTextContent('この同意書は主催者が作成した原文が優先されます。')
    expect(waiverNotice).not.toHaveTextContent("The organizer's original version governs")
  } finally {
    configureEnabledLanguages('en')
  }
})
