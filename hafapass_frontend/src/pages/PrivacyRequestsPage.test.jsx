import { render, screen, waitFor } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { I18nextProvider } from 'react-i18next'
import i18next from 'i18next'
import { MemoryRouter, Route, Routes } from 'react-router-dom'
import { beforeEach, describe, expect, it, vi } from 'vitest'
import apiClient from '../api/client'
import en from '../locales/en.json'
import { getOrderAccess } from '../utils/orderAccess'
import { GuestPrivacyRequestsPage } from './PrivacyRequestsPage'

vi.mock('../api/client', async importOriginal => ({ ...await importOriginal(), default: { post: vi.fn() } }))
vi.mock('../utils/orderAccess', async importOriginal => ({ ...await importOriginal(), getOrderAccess: vi.fn() }))

const show = (i18n) => {
  const tree = <MemoryRouter initialEntries={['/privacy/guest/27']}>
    <Routes><Route path="/privacy/guest/:orderId" element={<GuestPrivacyRequestsPage />} /></Routes>
  </MemoryRouter>
  return render(i18n ? <I18nextProvider i18n={i18n}>{tree}</I18nextProvider> : tree)
}

describe('guest privacy requests', () => {
  beforeEach(() => { vi.clearAllMocks(); getOrderAccess.mockReturnValue('verified-link') })

  it('submits only with the verified order link', async () => {
    apiClient.post.mockResolvedValue({ data: { id: 3 } })
    show()
    await userEvent.click(screen.getByRole('button', { name: 'Request my data' }))
    await waitFor(() => expect(apiClient.post).toHaveBeenCalledWith('/guest_privacy_requests',
      { kind: 'access', order_id: '27', guest_token: 'verified-link' }))
    expect(screen.getByRole('status')).toHaveTextContent('one-time code')
    await userEvent.type(screen.getByRole('textbox', { name: 'Email verification code' }), '123456')
    await userEvent.click(screen.getByRole('button', { name: 'Verify email' }))
    await waitFor(() => expect(apiClient.post).toHaveBeenCalledWith('/guest_privacy_requests/3/verify',
      { code: '123456' }))
    expect(screen.getByRole('status')).toHaveTextContent('Email verified')
  })

  it('explains how to recover access when the link is missing', async () => {
    getOrderAccess.mockReturnValue(null)
    show()
    expect(screen.getByRole('alert')).toHaveTextContent('Open the secure link')
    await userEvent.click(screen.getByRole('button', { name: 'Request deletion' }))
    expect(apiClient.post).not.toHaveBeenCalled()
  })

  it('localizes retryable 503 delivery failures and 403 recovery/verification errors without leaking raw English', async () => {
    const i18n = i18next.createInstance()
    await i18n.init({
      lng: 'ja',
      fallbackLng: 'en',
      resources: {
        en: { translation: en },
        ja: {
          translation: {
            buyerAccount: {
              privacyRequests: {
                ...en.buyerAccount.privacyRequests,
                requestData: 'データを請求',
                verifyEmail: 'メールを確認',
                codeSendRetryable: '現在コードを送信できません。1分後にもう一度お試しください。',
                guestSubmitFailed: '申請を送信できませんでした。有効な注文リンクを開いて再試行してください。',
                codeInvalid: 'コードが無効か期限切れです。新しく申請して再試行してください。',
              },
            },
          },
        },
      },
      interpolation: { escapeValue: false },
    })

    apiClient.post.mockRejectedValueOnce({
      response: { status: 503, data: { error: "We couldn't send your code right now. Try again in a minute.", retryable: true } },
    })
    show(i18n)
    await userEvent.click(screen.getByRole('button', { name: 'データを請求' }))
    expect(await screen.findByRole('alert')).toHaveTextContent('現在コードを送信できません。1分後にもう一度お試しください。')

    apiClient.post.mockRejectedValueOnce({
      response: { status: 403, data: { error: 'A current verified order link is required' } },
    })
    await userEvent.click(screen.getByRole('button', { name: 'データを請求' }))
    expect(await screen.findByRole('alert')).toHaveTextContent('申請を送信できませんでした。有効な注文リンクを開いて再試行してください。')

    apiClient.post.mockResolvedValueOnce({ data: { id: 9 } })
    await userEvent.click(screen.getByRole('button', { name: 'データを請求' }))
    apiClient.post.mockRejectedValueOnce({
      response: { status: 403, data: { error: 'Invalid or expired challenge' } },
    })
    await userEvent.type(screen.getByRole('textbox'), '654321')
    await userEvent.click(screen.getByRole('button', { name: 'メールを確認' }))
    expect(await screen.findByRole('alert')).toHaveTextContent('コードが無効か期限切れです。新しく申請して再試行してください。')
  })
})
