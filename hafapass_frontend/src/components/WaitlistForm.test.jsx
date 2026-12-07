import { expect, it, vi } from 'vitest'
import { render, screen } from '@testing-library/react'
import { I18nextProvider } from 'react-i18next'
import i18next from 'i18next'
import en from '../locales/en.json'
import WaitlistForm from './WaitlistForm'

vi.mock('../api/client', () => ({ default: { post: vi.fn(), get: vi.fn(), delete: vi.fn() } }))

it('states the event-specific email request and exit clearly at join', () => {
  render(<WaitlistForm event={{ slug: 'friday-show' }} />)
  expect(screen.getByText("We'll email you if tickets become available for this event. You can stop these alerts anytime.")).toBeInTheDocument()
})

import { beforeEach } from 'vitest'
import userEvent from '@testing-library/user-event'
import api from '../api/client'
beforeEach(() => { window.localStorage.clear(); api.get.mockReset() })
it('describes browser-saved credentials, not an email-wide search', async () => {
  render(<WaitlistForm event={{ slug: 'friday-show' }} />)
  await userEvent.type(screen.getByPlaceholderText('Enter your email'), 'buyer@example.test')
  await userEvent.click(screen.getByRole('button', { name: 'Check' }))
  expect(await screen.findByText(/No waitlist entries are saved in this browser for this email/)).toBeInTheDocument()
  expect(api.get).not.toHaveBeenCalled()
})
it('reports failed checks separately and retries saved credentials with readable statuses', async () => {
  window.localStorage.setItem('hafapass:waitlist:friday-show:buyer@example.test', JSON.stringify([{ id: 1, token: 'saved-token' }]))
  api.get.mockRejectedValueOnce(new Error('offline')).mockResolvedValue({ data: { entries: ['notified', 'offered', 'converted', 'expired'].map((status, id) => ({ id, position: id + 1, status, availability_email_sent: true })).concat([{ id: 5, position: 6, status: 'notified', availability_email_sent: false }]) } })
  render(<WaitlistForm event={{ slug: 'friday-show' }} />)
  await userEvent.type(screen.getByPlaceholderText('Enter your email'), 'buyer@example.test')
  await userEvent.click(screen.getByRole('button', { name: 'Check' }))
  expect(await screen.findByRole('alert')).toHaveTextContent("We couldn't check some saved waitlist entries.")
  expect(screen.queryByText(/No waitlist entries/)).not.toBeInTheDocument()
  await userEvent.click(screen.getByRole('button', { name: 'Check' }))
  for (const label of ['Availability email sent', 'Ticket offer available', 'Tickets claimed', 'Offer expired', 'Availability notification requested']) expect(await screen.findByText(label)).toBeInTheDocument()
  expect(screen.queryByRole('alert')).not.toBeInTheDocument()
})

it.each([
  [{ response: { status: 404 } }, 'Some saved waitlist entries are no longer available.'],
  [new Error('offline'), "We couldn't check some saved waitlist entries."],
])('keeps valid entries visible when another saved token fails (%j)', async (failure, warning) => {
  window.localStorage.setItem('hafapass:waitlist:friday-show:buyer@example.test', JSON.stringify([
    { id: 1, token: 'stale-token' }, { id: 2, token: 'valid-token' },
  ]))
  api.get.mockImplementation((_url, { params }) => params.management_token === 'stale-token'
    ? Promise.reject(failure)
    : Promise.resolve({ data: { entries: [{ id: 2, position: 7, status: 'offered' }] } }))
  render(<WaitlistForm event={{ slug: 'friday-show' }} />)
  await userEvent.type(screen.getByPlaceholderText('Enter your email'), 'buyer@example.test')
  await userEvent.click(screen.getByRole('button', { name: 'Check' }))
  expect(await screen.findByText('Ticket offer available')).toBeInTheDocument()
  expect(screen.getByText('#7')).toBeInTheDocument()
  expect(screen.getByRole('alert')).toHaveTextContent(warning)
  expect(screen.queryByText(/No waitlist entries/)).not.toBeInTheDocument()
})

it('does not claim no saved entries when every saved token is unavailable', async () => {
  window.localStorage.setItem('hafapass:waitlist:friday-show:buyer@example.test', JSON.stringify([{ id: 1, token: 'stale-token' }]))
  api.get.mockRejectedValue({ response: { status: 404 } })
  render(<WaitlistForm event={{ slug: 'friday-show' }} />)
  await userEvent.type(screen.getByPlaceholderText('Enter your email'), 'buyer@example.test')
  await userEvent.click(screen.getByRole('button', { name: 'Check' }))
  expect(await screen.findByRole('alert')).toHaveTextContent('Their access links may have expired or been removed.')
  expect(screen.queryByText(/No waitlist entries/)).not.toBeInTheDocument()
})

it('distinguishes missing event (event_not_found) from invalid saved credential (waitlist_entry_not_found) on status check while preserving signed credential precedence, alert role, and non-disclosure', async () => {
  const i18n = i18next.createInstance()
  await i18n.init({
    lng: 'ja',
    fallbackLng: 'en',
    resources: {
      en: { translation: en },
      ja: {
        translation: {
          waitlist: { ...en.waitlist, check: '確認' },
          buyer: {
            WaitlistForm: {
              ...en.buyer.WaitlistForm,
              savedEntriesUnavailable: '保存済みの順番待ち登録の一部は利用できなくなっています。',
              checkFailed: '保存済みの順番待ち登録を確認できませんでした。',
            },
          },
          buyerErrors: {
            ...en.buyerErrors,
            codes: {
              ...en.buyerErrors.codes,
              event_not_found: 'このイベントが見つかりませんでした。',
            },
          },
        },
      },
    },
    interpolation: { escapeValue: false },
  })

  window.localStorage.setItem(
    'hafapass:waitlist:friday-show:buyer@example.test',
    JSON.stringify([{ id: 1, token: 'saved-token' }]),
  )
  api.get
    .mockRejectedValueOnce({ response: { status: 404, data: { code: 'event_not_found', error: 'Event not found' } } })
    .mockRejectedValueOnce({ response: { status: 404, data: { code: 'waitlist_entry_not_found', error: 'Waitlist entry not found' } } })

  const { unmount } = render(
    <I18nextProvider i18n={i18n}><WaitlistForm event={{ slug: 'friday-show' }} /></I18nextProvider>,
  )
  await userEvent.type(screen.getByPlaceholderText('Enter your email'), 'buyer@example.test')

  // Missing/unpublished event -> localized event_not_found, not savedEntriesUnavailable, no "no waitlist entries" claim
  await userEvent.click(screen.getByRole('button', { name: '確認' }))
  expect(api.get).toHaveBeenLastCalledWith('/events/friday-show/waitlist/status', { params: { management_token: 'saved-token' } })
  const missingEventAlert = await screen.findByRole('alert')
  expect(missingEventAlert).toHaveTextContent('このイベントが見つかりませんでした。')
  expect(missingEventAlert).not.toHaveTextContent('保存済みの順番待ち登録の一部は利用できなくなっています。')
  expect(screen.queryByText(/No waitlist entries/)).not.toBeInTheDocument()

  // Invalid saved credential on existing event -> localized savedEntriesUnavailable
  await userEvent.click(screen.getByRole('button', { name: '確認' }))
  const invalidCredAlert = await screen.findByRole('alert')
  expect(invalidCredAlert).toHaveTextContent('保存済みの順番待ち登録の一部は利用できなくなっています。')
  expect(screen.queryByText(/No waitlist entries/)).not.toBeInTheDocument()
  unmount()

  // Signed credential precedence: a valid saved entry stays visible even if another token fails with waitlist_entry_not_found
  window.localStorage.setItem(
    'hafapass:waitlist:friday-show:buyer@example.test',
    JSON.stringify([{ id: 1, token: 'stale-token' }, { id: 2, token: 'valid-token' }]),
  )
  api.get.mockImplementation((_url, { params }) => params.management_token === 'stale-token'
    ? Promise.reject({ response: { status: 404, data: { code: 'waitlist_entry_not_found', error: 'Waitlist entry not found' } } })
    : Promise.resolve({ data: { entries: [{ id: 2, position: 4, status: 'offered' }] } }))

  render(<WaitlistForm event={{ slug: 'friday-show' }} />)
  await userEvent.type(screen.getByPlaceholderText('Enter your email'), 'buyer@example.test')
  await userEvent.click(screen.getByRole('button', { name: 'Check' }))
  expect(await screen.findByText('#4')).toBeInTheDocument()
  expect(screen.getByRole('alert')).toHaveTextContent('Some saved waitlist entries are no longer available.')
  expect(screen.queryByText(/No waitlist entries/)).not.toBeInTheDocument()
})

it('localizes waitlist validation via error codes or localized buyer fallback on non-English locales while preserving English details', async () => {
  api.post.mockRejectedValueOnce({
    response: { status: 422, data: { errors: ['Email is already on the waitlist for this ticket type'] } },
  })
  const { unmount } = render(<WaitlistForm event={{ slug: 'friday-show' }} />)
  await userEvent.type(screen.getByPlaceholderText('Your name'), 'Maya')
  await userEvent.type(screen.getByPlaceholderText('Email address'), 'buyer@example.test')
  await userEvent.click(screen.getByRole('button', { name: 'Join waitlist' }))
  expect(await screen.findByText('Email is already on the waitlist for this ticket type')).toBeInTheDocument()
  unmount()

  const i18n = i18next.createInstance()
  await i18n.init({
    lng: 'ja',
    fallbackLng: 'en',
    resources: {
      en: { translation: en },
      ja: {
        translation: {
          waitlist: { ...en.waitlist, join: '順番待ちに登録' },
          buyer: {
            WaitlistForm: {
              ...en.buyer.WaitlistForm,
              validationFailed: '順番待ちに登録できませんでした。入力内容を確認してください。',
              errors: {
                ...en.buyer.WaitlistForm.errors,
                alreadyJoined: 'このメールアドレスはすでに順番待ちに登録されています。',
              },
            },
          },
        },
      },
    },
    interpolation: { escapeValue: false },
  })

  api.post.mockRejectedValueOnce({
    response: { status: 422, data: { errors: ['Email is already on the waitlist for this ticket type'] } },
  })
  const { unmount: unmountJa } = render(<I18nextProvider i18n={i18n}><WaitlistForm event={{ slug: 'friday-show' }} /></I18nextProvider>)
  await userEvent.type(screen.getByPlaceholderText('Your name'), 'Maya')
  await userEvent.type(screen.getByPlaceholderText('Email address'), 'buyer@example.test')
  await userEvent.click(screen.getByRole('button', { name: '順番待ちに登録' }))
  expect(await screen.findByText('順番待ちに登録できませんでした。入力内容を確認してください。')).toBeInTheDocument()
  expect(screen.queryByText('Email is already on the waitlist for this ticket type')).not.toBeInTheDocument()

  api.post.mockRejectedValueOnce({
    response: { status: 422, data: { code: 'waitlist_already_joined', errors: ['Email is already on the waitlist for this ticket type'] } },
  })
  await userEvent.click(screen.getByRole('button', { name: '順番待ちに登録' }))
  expect(await screen.findByText('このメールアドレスはすでに順番待ちに登録されています。')).toBeInTheDocument()
  unmountJa()
})

it('maps distinct waitlist join and leave error codes to localized action copy on non-English locales', async () => {
  const i18n = i18next.createInstance()
  await i18n.init({
    lng: 'ja',
    fallbackLng: 'en',
    resources: {
      en: { translation: en },
      ja: {
        translation: {
          waitlist: { ...en.waitlist, join: '順番待ちに登録', check: '確認', leave: '解除' },
          buyer: {
            WaitlistForm: {
              ...en.buyer.WaitlistForm,
              validationFailed: '順番待ちに登録できませんでした。入力内容を確認してください。',
              errors: {
                ...en.buyer.WaitlistForm.errors,
                ticketTypeNotFound: 'このチケット種別は順番待ちの対象外です。',
                alreadyJoined: 'このメールアドレスはすでに順番待ちに登録されています。',
                invalidEmail: '有効なメールアドレスを入力してください。',
                invalidQuantity: '枚数は1〜10枚の間で選択してください。',
                entryNotFound: 'このリンクに対応する順番待ち登録が見つかりませんでした。',
                entryInactive: 'この順番待ち登録はすでに有効ではありません。',
              },
            },
          },
        },
      },
    },
    interpolation: { escapeValue: false },
  })

  const joinCases = [
    { code: 'waitlist_invalid_email', errors: ['Email is invalid'], expected: '有効なメールアドレスを入力してください。' },
    { code: 'waitlist_invalid_quantity', errors: ['Quantity must be less than or equal to 10'], expected: '枚数は1〜10枚の間で選択してください。' },
    { code: 'waitlist_ticket_type_not_found', errors: ['Ticket type not found for this event'], expected: 'このチケット種別は順番待ちの対象外です。' },
    { code: 'waitlist_validation_failed', errors: ['Email is invalid', 'Quantity must be less than or equal to 10'], expected: '順番待ちに登録できませんでした。入力内容を確認してください。' },
  ]
  for (const testCase of joinCases) {
    api.post.mockRejectedValueOnce({
      response: { status: 422, data: { code: testCase.code, errors: testCase.errors } },
    })
  }

  render(<I18nextProvider i18n={i18n}><WaitlistForm event={{ slug: 'friday-show' }} /></I18nextProvider>)
  await userEvent.type(screen.getByPlaceholderText('Your name'), 'Maya')
  await userEvent.type(screen.getByPlaceholderText('Email address'), 'buyer@example.test')

  for (const testCase of joinCases) {
    await userEvent.click(screen.getByRole('button', { name: '順番待ちに登録' }))
    expect(await screen.findByText(testCase.expected)).toBeInTheDocument()
  }

  // Leave flow: inactive entry vs missing/invalid credential
  window.localStorage.setItem('hafapass:waitlist:friday-show:buyer@example.test', JSON.stringify([{ id: 1, token: 'saved-token' }]))
  api.get.mockResolvedValueOnce({ data: { entries: [{ id: 1, position: 2, status: 'waiting' }] } })
  api.delete
    .mockRejectedValueOnce({ response: { status: 404, data: { code: 'waitlist_entry_inactive', error: 'No active waitlist entry found' } } })
    .mockRejectedValueOnce({ response: { status: 404, data: { code: 'waitlist_entry_not_found', error: 'Waitlist entry not found' } } })

  const confirmSpy = vi.spyOn(window, 'confirm').mockReturnValue(true)
  const alertSpy = vi.spyOn(window, 'alert').mockImplementation(() => {})
  try {
    await userEvent.type(screen.getByPlaceholderText('Enter your email'), 'buyer@example.test')
    await userEvent.click(screen.getByRole('button', { name: '確認' }))
    const leaveBtn = await screen.findByRole('button', { name: '解除' })

    await userEvent.click(leaveBtn)
    expect(alertSpy).toHaveBeenCalledWith('この順番待ち登録はすでに有効ではありません。')

    await userEvent.click(leaveBtn)
    expect(alertSpy).toHaveBeenCalledWith('このリンクに対応する順番待ち登録が見つかりませんでした。')
  } finally {
    confirmSpy.mockRestore()
    alertSpy.mockRestore()
  }
})

it('preserves specific English validation details for coded waitlist_validation_failed payloads and falls back when detail is absent', async () => {
  api.post
    .mockRejectedValueOnce({
      response: {
        status: 422,
        data: { code: 'waitlist_validation_failed', errors: ['Phone is too long', 'Name is too long'] },
      },
    })
    .mockRejectedValueOnce({
      response: {
        status: 422,
        data: { code: 'waitlist_validation_failed', error: 'Phone number is invalid' },
      },
    })
    .mockRejectedValueOnce({
      response: {
        status: 422,
        data: { code: 'waitlist_validation_failed', errors: [] },
      },
    })

  render(<WaitlistForm event={{ slug: 'friday-show' }} />)
  await userEvent.type(screen.getByPlaceholderText('Your name'), 'Maya')
  await userEvent.type(screen.getByPlaceholderText('Email address'), 'buyer@example.test')

  await userEvent.click(screen.getByRole('button', { name: 'Join waitlist' }))
  expect(await screen.findByText('Phone is too long, Name is too long')).toBeInTheDocument()
  expect(screen.queryByText(en.buyer.WaitlistForm.validationFailed)).not.toBeInTheDocument()

  await userEvent.click(screen.getByRole('button', { name: 'Join waitlist' }))
  expect(await screen.findByText('Phone number is invalid')).toBeInTheDocument()

  await userEvent.click(screen.getByRole('button', { name: 'Join waitlist' }))
  expect(await screen.findByText(en.buyer.WaitlistForm.validationFailed)).toBeInTheDocument()
})
