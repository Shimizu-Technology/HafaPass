import { render, screen } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { describe, expect, it, vi } from 'vitest'
import { I18nextProvider } from 'react-i18next'
import i18next from 'i18next'
import en from '../locales/en.json'
import PendingTransfer from './PendingTransfer'

async function createI18n(lng, extraResources = {}) {
  const instance = i18next.createInstance()
  await instance.init({
    lng,
    fallbackLng: 'en',
    resources: {
      en: { translation: en },
      ...extraResources,
    },
    interpolation: { escapeValue: false },
  })
  return instance
}

const transfer = {
  id: 12,
  recipient_email: 'friend@example.invalid',
  expires_at: '2030-01-01T12:00:00Z',
}

describe('PendingTransfer error localization', () => {
  it('shows the localized fallback for uncoded 401 cancel failures in Japanese without leaking English', async () => {
    const i18n = await createI18n('ja', {
      ja: {
        translation: {
          buyerAccount: {
            pendingTransfer: {
              ...en.buyerAccount.pendingTransfer,
              cancelTransfer: '譲渡をキャンセル',
              weCouldNotCancelTheTransferCheckYour: '譲渡をキャンセルできませんでした。接続を確認してもう一度お試しください。',
            },
          },
        },
      },
    })
    const onCancel = vi.fn().mockRejectedValueOnce({
      response: { status: 401, data: { error: 'Unauthorized' } },
    })

    render(
      <I18nextProvider i18n={i18n}>
        <PendingTransfer transfer={transfer} onCancel={onCancel} />
      </I18nextProvider>,
    )

    const user = userEvent.setup()
    await user.click(screen.getByRole('button', { name: '譲渡をキャンセル' }))
    const buttons = screen.getAllByRole('button', { name: '譲渡をキャンセル' })
    await user.click(buttons[buttons.length - 1])

    const alert = await screen.findByRole('alert')
    expect(alert).toHaveTextContent('譲渡をキャンセルできませんでした。接続を確認してもう一度お試しください。')
    expect(alert).not.toHaveTextContent('Unauthorized')
  })

  it('preserves server error detail for uncoded failures in English', async () => {
    const i18n = await createI18n('en')
    const onCancel = vi.fn().mockRejectedValueOnce({
      response: { status: 401, data: { error: 'Unauthorized' } },
    })

    render(
      <I18nextProvider i18n={i18n}>
        <PendingTransfer transfer={transfer} onCancel={onCancel} />
      </I18nextProvider>,
    )

    const user = userEvent.setup()
    await user.click(screen.getByRole('button', { name: 'Cancel transfer' }))
    const buttons = screen.getAllByRole('button', { name: 'Cancel transfer' })
    await user.click(buttons[buttons.length - 1])

    expect(await screen.findByRole('alert')).toHaveTextContent('Unauthorized')
  })
})
