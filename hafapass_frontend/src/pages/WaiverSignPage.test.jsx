import { render, screen, waitFor } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { I18nextProvider } from 'react-i18next'
import i18next from 'i18next'
import { MemoryRouter, Route, Routes } from 'react-router-dom'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import apiClient from '../api/client'
import en from '../locales/en.json'
import WaiverSignPage from './WaiverSignPage'

vi.mock('../api/client', () => ({
  default: {
    post: vi.fn(),
  },
}))

const pendingResponse = {
  status: 'pending',
  all_signed: false,
  participant_name: 'Junior Cruz',
  ticket: { id: 42, code: 'HP-T42', ticket_type_name: 'Player Entry', attendee_name: 'Junior Cruz' },
  event: {
    id: 11,
    slug: 'fd-alumni-basketball',
    title: 'FD Alumni Basketball Tourney',
    starts_at: '2026-12-10T08:00:00Z',
    timezone: 'Pacific/Guam',
    venue_name: 'FD Jungle Gym',
  },
  waivers: [
    {
      id: 7,
      title: 'Player Liability Waiver',
      body: 'I understand the risks of basketball competition.',
      version: '2.0',
      required: true,
      collect_minor_age_mode: 'age',
      signed: false,
      acceptance: null,
    },
  ],
}

describe('WaiverSignPage', () => {
  beforeEach(() => {
    vi.clearAllMocks()
    window.sessionStorage.clear()
    window.history.replaceState({}, '', '/waivers/sign#token=secret-token-123')
  })

  it('scrubs the fragment token from the URL and records a guardian signature for a minor', async () => {
    apiClient.post
      .mockResolvedValueOnce({ data: pendingResponse })
      .mockResolvedValueOnce({
        data: {
          ...pendingResponse,
          status: 'signed',
          all_signed: true,
          waivers: [
            {
              ...pendingResponse.waivers[0],
              signed: true,
              acceptance: {
                id: 99,
                participant_name: 'Junior Cruz',
                signed_name: 'Elena Cruz',
                is_minor: true,
                guardian_name: 'Elena Cruz',
                guardian_relationship: 'Mother',
                version: '2.0',
                accepted_at: '2026-12-02T05:00:00Z',
              },
            },
          ],
        },
      })

    render(
      <MemoryRouter initialEntries={['/waivers/sign#token=secret-token-123']}>
        <Routes>
          <Route path="/waivers/sign" element={<WaiverSignPage />} />
        </Routes>
      </MemoryRouter>,
    )

    expect(await screen.findByText('FD Alumni Basketball Tourney')).toBeInTheDocument()
    expect(window.location.hash).toBe('')
    expect(window.location.search).toMatch(/^\?intent=/)
    expect(apiClient.post).toHaveBeenCalledWith('/waiver_signing_links/lookup', { token: 'secret-token-123' })

    const user = userEvent.setup()
    await user.click(screen.getByRole('checkbox', { name: /under 18/i }))
    await user.type(screen.getByLabelText(/Minor's age/i), '15')
    await user.type(screen.getByLabelText(/Parent or guardian name/i), 'Elena Cruz')
    await user.type(screen.getByLabelText(/Relationship to participant/i), 'Mother')
    await user.type(screen.getByLabelText(/Parent or guardian signature/i), 'Elena Cruz')
    await user.click(screen.getByRole('button', { name: 'Sign waiver' }))

    await waitFor(() => expect(apiClient.post).toHaveBeenCalledWith('/waiver_signing_links/sign', {
      token: 'secret-token-123',
      waivers: [
        {
          event_waiver_id: 7,
          version: '2.0',
          participant_name: 'Junior Cruz',
          signed_name: 'Elena Cruz',
          is_minor: true,
          minor_age: 15,
          guardian_name: 'Elena Cruz',
          guardian_relationship: 'Mother',
          guardian_signed_name: 'Elena Cruz',
        },
      ],
      required_waiver_ids: [7],
    }))

    expect(await screen.findByText('Waiver signed')).toBeInTheDocument()
    expect(screen.getByText(/Guardian signature: Elena Cruz \(Mother\) for Junior Cruz/)).toBeInTheDocument()
  })

  it('derives required_waiver_ids from lookup waivers including already-signed required waivers and excluding optional ones', async () => {
    const mixedResponse = {
      ...pendingResponse,
      waivers: [
        { ...pendingResponse.waivers[0], id: 5, required: true, signed: true, acceptance: { id: 50, version: '2.0', signed_name: 'Junior Cruz' } },
        { ...pendingResponse.waivers[0], id: 7, required: true, signed: false, collect_minor_age_mode: 'none' },
        { ...pendingResponse.waivers[0], id: 9, title: 'Optional Photo Release', required: false, signed: false, collect_minor_age_mode: 'none' },
      ],
    }
    apiClient.post
      .mockResolvedValueOnce({ data: mixedResponse })
      .mockResolvedValueOnce({ data: { ...mixedResponse, status: 'signed', all_signed: true } })

    render(
      <MemoryRouter initialEntries={['/waivers/sign#token=mixed-token']}>
        <Routes>
          <Route path="/waivers/sign" element={<WaiverSignPage />} />
        </Routes>
      </MemoryRouter>,
    )

    expect(await screen.findByText('Optional Photo Release')).toBeInTheDocument()
    const user = userEvent.setup()
    await user.type(document.getElementById('waiver-field-7_signed_name'), 'Junior Cruz')
    await user.type(document.getElementById('waiver-field-9_signed_name'), 'Junior Cruz')
    await user.click(screen.getByRole('button', { name: 'Sign waivers' }))

    await waitFor(() => expect(apiClient.post).toHaveBeenCalledWith('/waiver_signing_links/sign', expect.objectContaining({
      token: 'mixed-token',
      required_waiver_ids: [5, 7],
    })))
  })

  it('shows unavailable notice when the waiver link is revoked or cancelled', async () => {
    apiClient.post.mockResolvedValueOnce({ data: { status: 'revoked', all_signed: false, event: pendingResponse.event } })
    render(
      <MemoryRouter initialEntries={['/waivers/sign#token=revoked-token']}>
        <Routes>
          <Route path="/waivers/sign" element={<WaiverSignPage />} />
        </Routes>
      </MemoryRouter>,
    )

    expect(await screen.findByText('Waiver link unavailable')).toBeInTheDocument()
    expect(screen.getByText(/no longer valid/i)).toBeInTheDocument()
  })

  it('renders clean confirmation on already-signed lookup with no participant details returned', async () => {
    apiClient.post.mockResolvedValueOnce({ data: { status: 'signed', all_signed: true, event: pendingResponse.event } })
    render(
      <MemoryRouter initialEntries={['/waivers/sign#token=used-token']}>
        <Routes>
          <Route path="/waivers/sign" element={<WaiverSignPage />} />
        </Routes>
      </MemoryRouter>,
    )

    expect(await screen.findByText('Waiver signed')).toBeInTheDocument()
    expect(screen.queryByText(/Junior Cruz/)).not.toBeInTheDocument()
  })

  const originalOnLine = Object.getOwnPropertyDescriptor(window.navigator, 'onLine')

  afterEach(() => {
    if (originalOnLine) {
      Object.defineProperty(window.navigator, 'onLine', originalOnLine)
    } else {
      delete window.navigator.onLine
    }
  })

  it('protects organizer waiver text in translate="no" notranslate without marking unknown language as English', async () => {
    const i18n = i18next.createInstance()
    await i18n.init({
      lng: 'ja',
      fallbackLng: 'en',
      resources: {
        en: { translation: en },
        ja: {
          translation: {
            waivers: {
              ...en.waivers,
              originalGoverns: 'この同意書は主催者が作成した原文で表示されています。翻訳と相違がある場合は原文が優先されます。',
              signPage: {
                ...en.waivers.signPage,
                instructions: '以下の主催者の同意書原文を確認のうえ署名してください。',
                noAccountNote: 'アカウントは不要です。',
                navigationLabel: '同意書ナビゲーション',
                backToEvent: 'イベントに戻る',
                findYourOrder: '注文を探す',
                submitSingle: '同意書に署名する',
              },
            },
          },
        },
      },
      interpolation: { escapeValue: false },
    })

    const nonEnglishWaiver = {
      ...pendingResponse,
      waivers: [{
        ...pendingResponse.waivers[0],
        title: 'Exención de responsabilidad del torneo',
        body: 'Entiendo los riesgos de la competencia de baloncesto.',
      }],
    }
    apiClient.post.mockResolvedValueOnce({ data: nonEnglishWaiver })
    render(
      <I18nextProvider i18n={i18n}>
        <MemoryRouter initialEntries={['/waivers/sign#token=secret-token-123']}>
          <Routes>
            <Route path="/waivers/sign" element={<WaiverSignPage />} />
          </Routes>
        </MemoryRouter>
      </I18nextProvider>,
    )

    const body = await screen.findByTestId('authoritative-waiver-body-7')
    expect(body).toHaveAttribute('translate', 'no')
    expect(body).not.toHaveAttribute('lang')
    expect(body).toHaveClass('notranslate')
    expect(body).toHaveTextContent('Entiendo los riesgos de la competencia de baloncesto.')

    const title = screen.getByRole('heading', { name: 'Exención de responsabilidad del torneo', level: 2 })
    expect(title).toHaveAttribute('translate', 'no')
    expect(title).not.toHaveAttribute('lang')
    expect(title).toHaveClass('notranslate')

    const main = screen.getByRole('main')
    expect(main).toHaveAttribute('translate', 'no')
    expect(main).toHaveClass('notranslate')

    expect(screen.getByRole('note')).toHaveTextContent('翻訳と相違がある場合は原文が優先されます。')
    expect(screen.getByText('以下の主催者の同意書原文を確認のうえ署名してください。')).toBeInTheDocument()
    const nav = screen.getByRole('navigation', { name: '同意書ナビゲーション' })
    expect(nav).toHaveTextContent('イベントに戻る')
    expect(nav).toHaveTextContent('注文を探す')
  })

  it('localizes uncoded waiver lookup 404 and submit 422 validation errors on non-English locales', async () => {
    const i18n = i18next.createInstance()
    await i18n.init({
      lng: 'ja',
      fallbackLng: 'en',
      resources: {
        en: { translation: en },
        ja: {
          translation: {
            waivers: {
              ...en.waivers,
              signPage: {
                ...en.waivers.signPage,
                linkInvalidOrUnavailable: 'この同意書リンクは無効または利用できません。',
                submitFallbackError: '署名を保存できませんでした。入力内容を確認してください。',
                submitSingle: '同意書に署名する',
              },
            },
          },
        },
      },
      interpolation: { escapeValue: false },
    })

    apiClient.post.mockRejectedValueOnce({
      response: { status: 404, data: { error: 'This waiver link is invalid or no longer available' } },
    })
    const { unmount } = render(
      <I18nextProvider i18n={i18n}>
        <MemoryRouter initialEntries={['/waivers/sign#token=bad-token']}>
          <Routes>
            <Route path="/waivers/sign" element={<WaiverSignPage />} />
          </Routes>
        </MemoryRouter>
      </I18nextProvider>,
    )
    expect(await screen.findByRole('alert')).toHaveTextContent('この同意書リンクは無効または利用できません。')
    unmount()

    apiClient.post
      .mockResolvedValueOnce({ data: pendingResponse })
      .mockRejectedValueOnce({
        response: { status: 422, data: { error: 'Date of birth must be under 18 for Tournament Liability Waiver' } },
      })
    render(
      <I18nextProvider i18n={i18n}>
        <MemoryRouter initialEntries={['/waivers/sign#token=valid-token']}>
          <Routes>
            <Route path="/waivers/sign" element={<WaiverSignPage />} />
          </Routes>
        </MemoryRouter>
      </I18nextProvider>,
    )
    await screen.findByText('Player Liability Waiver')
    await userEvent.type(screen.getByLabelText(/Typed signature/i), 'Junior Cruz')
    await userEvent.click(screen.getByRole('button', { name: '同意書に署名する' }))
    expect(await screen.findByRole('alert')).toHaveTextContent('署名を保存できませんでした。入力内容を確認してください。')
  })

  it('renders mapped localized action copy for distinct coded waiver signing failures on non-English locales', async () => {
    const i18n = i18next.createInstance()
    await i18n.init({
      lng: 'ja',
      fallbackLng: 'en',
      resources: {
        en: { translation: en },
        ja: {
          translation: {
            waivers: {
              ...en.waivers,
              errors: {
                ...en.waivers.errors,
                minorDobInvalid: '18歳未満の有効な生年月日を入力してください。',
              },
              signPage: {
                ...en.waivers.signPage,
                expired: 'この同意書リンクは期限切れです。主催者に新しいリンクを依頼してください。',
                alreadySignedError: 'この同意書はすでに署名済みです。ページを再読み込みして確認するか注文を確認してください。',
                versionMismatchError: '同意書が更新されました。再読み込みして最新版を確認してください。',
                passUpdatedError: '署名中にパスが更新されました。もう一度お試しください。',
                submitFallbackError: '署名を保存できませんでした。入力内容を確認してください。',
                submitSingle: '同意書に署名する',
              },
            },
          },
        },
      },
      interpolation: { escapeValue: false },
    })

    const cases = [
      {
        code: 'waiver_expired',
        error: 'This waiver link has expired. Contact the event organizer for a new link.',
        expected: 'この同意書リンクは期限切れです。主催者に新しいリンクを依頼してください。',
      },
      {
        code: 'waiver_already_signed',
        error: 'This waiver has already been signed',
        expected: 'この同意書はすでに署名済みです。ページを再読み込みして確認するか注文を確認してください。',
      },
      {
        code: 'waiver_version_mismatch',
        error: 'You must accept the current version of Player Liability Waiver',
        expected: '同意書が更新されました。再読み込みして最新版を確認してください。',
      },
      {
        code: 'waiver_pass_updated',
        error: 'This pass was updated while signing. Please try again.',
        expected: '署名中にパスが更新されました。もう一度お試しください。',
      },
      {
        code: 'waiver_minor_dob_invalid',
        error: 'Date of birth must be under 18 for Player Liability Waiver',
        expected: '18歳未満の有効な生年月日を入力してください。',
      },
    ]

    apiClient.post.mockResolvedValueOnce({ data: pendingResponse })
    for (const testCase of cases) {
      apiClient.post.mockRejectedValueOnce({
        response: { status: 422, data: { code: testCase.code, error: testCase.error } },
      })
    }

    render(
      <I18nextProvider i18n={i18n}>
        <MemoryRouter initialEntries={['/waivers/sign#token=coded-token']}>
          <Routes>
            <Route path="/waivers/sign" element={<WaiverSignPage />} />
          </Routes>
        </MemoryRouter>
      </I18nextProvider>,
    )

    await screen.findByText('Player Liability Waiver')
    await userEvent.type(screen.getByLabelText(/Typed signature/i), 'Junior Cruz')

    for (const testCase of cases) {
      await userEvent.click(screen.getByRole('button', { name: '同意書に署名する' }))
      const alert = await screen.findByRole('alert')
      expect(alert).toHaveTextContent(testCase.expected)
      expect(alert).not.toHaveTextContent(testCase.error)
    }
  })

  it('preserves specific English validation details for coded waiver_validation_failed payloads and falls back when detail is absent', async () => {
    apiClient.post
      .mockResolvedValueOnce({ data: pendingResponse })
      .mockRejectedValueOnce({
        response: {
          status: 422,
          data: {
            code: 'waiver_validation_failed',
            error: 'Participant name for Player Liability Waiver is too long',
          },
        },
      })
      .mockRejectedValueOnce({
        response: {
          status: 422,
          data: { code: 'waiver_validation_failed' },
        },
      })

    render(
      <MemoryRouter initialEntries={['/waivers/sign#token=english-coded-token']}>
        <Routes>
          <Route path="/waivers/sign" element={<WaiverSignPage />} />
        </Routes>
      </MemoryRouter>,
    )

    await screen.findByText('Player Liability Waiver')
    await userEvent.type(screen.getByLabelText(/Typed signature/i), 'Junior Cruz')

    await userEvent.click(screen.getByRole('button', { name: 'Sign waiver' }))
    const detailAlert = await screen.findByRole('alert')
    expect(detailAlert).toHaveTextContent('Participant name for Player Liability Waiver is too long')
    expect(detailAlert).not.toHaveTextContent(en.waivers.signPage.submitFallbackError)

    await userEvent.click(screen.getByRole('button', { name: 'Sign waiver' }))
    const fallbackAlert = await screen.findByRole('alert')
    expect(fallbackAlert).toHaveTextContent(en.waivers.signPage.submitFallbackError)
  })

  it('shows offline copy only when browser is offline and neutral copy on generic online network failure', async () => {
    Object.defineProperty(window.navigator, 'onLine', { configurable: true, value: true })
    apiClient.post.mockRejectedValueOnce({ code: 'ERR_NETWORK', message: 'Network Error' })
    const { unmount } = render(
      <MemoryRouter initialEntries={['/waivers/sign#token=network-token']}>
        <Routes>
          <Route path="/waivers/sign" element={<WaiverSignPage />} />
        </Routes>
      </MemoryRouter>,
    )
    expect(await screen.findByRole('alert')).toHaveTextContent("We couldn't connect to HåfaPass right now. Please try again.")
    unmount()

    Object.defineProperty(window.navigator, 'onLine', { configurable: true, value: false })
    apiClient.post.mockRejectedValueOnce({ code: 'ERR_NETWORK', message: 'Network Error' })
    render(
      <MemoryRouter initialEntries={['/waivers/sign#token=offline-token']}>
        <Routes>
          <Route path="/waivers/sign" element={<WaiverSignPage />} />
        </Routes>
      </MemoryRouter>,
    )
    expect(await screen.findByRole('alert')).toHaveTextContent('You appear to be offline. Reconnect and try again.')
  })
})
