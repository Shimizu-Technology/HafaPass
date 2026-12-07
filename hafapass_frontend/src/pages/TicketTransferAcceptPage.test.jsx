import { act, render, screen } from '@testing-library/react'
import { beforeEach, describe, expect, it, vi } from 'vitest'
import { I18nextProvider } from 'react-i18next'
import i18next from 'i18next'
import { MemoryRouter, Route, Routes } from 'react-router-dom'
import apiClient from '../api/client'
import en from '../locales/en.json'
import TicketTransferAcceptPage from './TicketTransferAcceptPage'

vi.mock('../api/client', () => ({
  default: {
    post: vi.fn(),
  },
}))

async function createI18n(lng = 'en') {
  const instance = i18next.createInstance()
  await instance.init({
    lng,
    fallbackLng: 'en',
    resources: {
      en: { translation: en },
      ja: {
        translation: {
          ...en,
          buyerErrors: {
            ...en.buyerErrors,
            networkConnection: '現在HåfaPassに接続できません。もう一度お試しください。',
          },
          buyerAccount: {
            ...en.buyerAccount,
            ticketTransferAcceptPage: {
              ...en.buyerAccount.ticketTransferAcceptPage,
              transferUnavailable: '譲渡を利用できません',
              thisTransferCouldNotBeAccepted: 'この譲渡を受け入れることができませんでした。',
            },
          },
        },
      },
    },
    interpolation: { escapeValue: false },
  })
  return instance
}

describe('TicketTransferAcceptPage error localization', () => {
  beforeEach(() => {
    vi.clearAllMocks()
  })

  it('uses the localized fallback for uncoded backend errors in Japanese while preserving English detail', async () => {
    const jaI18n = await createI18n('ja')
    apiClient.post.mockRejectedValueOnce({
      response: { status: 422, data: { error: 'This transfer link has expired.' } },
    })

    const { unmount } = render(
      <I18nextProvider i18n={jaI18n}>
        <MemoryRouter initialEntries={['/transfers/accept?token=expired-ja']}>
          <Routes>
            <Route path="/transfers/accept" element={<TicketTransferAcceptPage />} />
          </Routes>
        </MemoryRouter>
      </I18nextProvider>,
    )

    expect(await screen.findByRole('heading', { name: '譲渡を利用できません' })).toBeInTheDocument()
    expect(screen.getByText('この譲渡を受け入れることができませんでした。')).toBeInTheDocument()
    expect(screen.queryByText('This transfer link has expired.')).not.toBeInTheDocument()
    unmount()

    const enI18n = await createI18n('en')
    apiClient.post.mockRejectedValueOnce({
      response: { status: 422, data: { error: 'This transfer link has expired.' } },
    })

    render(
      <I18nextProvider i18n={enI18n}>
        <MemoryRouter initialEntries={['/transfers/accept?token=expired-en']}>
          <Routes>
            <Route path="/transfers/accept" element={<TicketTransferAcceptPage />} />
          </Routes>
        </MemoryRouter>
      </I18nextProvider>,
    )

    expect(await screen.findByText('This transfer link has expired.')).toBeInTheDocument()
  })

  it('updates a displayed network failure when the active language changes', async () => {
    const i18n = await createI18n('en')
    apiClient.post.mockRejectedValueOnce({ code: 'ERR_NETWORK', message: 'Network Error' })

    render(
      <I18nextProvider i18n={i18n}>
        <MemoryRouter initialEntries={['/transfers/accept?token=net-fail']}>
          <Routes>
            <Route path="/transfers/accept" element={<TicketTransferAcceptPage />} />
          </Routes>
        </MemoryRouter>
      </I18nextProvider>,
    )

    expect(await screen.findByText("We couldn't connect to HåfaPass right now. Please try again.")).toBeInTheDocument()

    await act(async () => {
      await i18n.changeLanguage('ja')
    })

    expect(await screen.findByRole('heading', { name: '譲渡を利用できません' })).toBeInTheDocument()
    expect(screen.getByText('現在HåfaPassに接続できません。もう一度お試しください。')).toBeInTheDocument()
    expect(screen.queryByText("We couldn't connect to HåfaPass right now. Please try again.")).not.toBeInTheDocument()
  })
})
