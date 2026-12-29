import { render, screen, waitFor } from '@testing-library/react'
import { HelmetProvider } from 'react-helmet-async'
import { I18nextProvider } from 'react-i18next'
import i18next from 'i18next'
import { MemoryRouter, Route, Routes } from 'react-router-dom'
import { beforeEach, describe, expect, it, vi } from 'vitest'
import apiClient from '../api/client'
import en from '../locales/en.json'
import PolicyPage from './PolicyPage'

vi.mock('../api/client', () => ({ default: { get: vi.fn() } }))

const titles = {
  'buyer-terms': 'Buyer Terms',
  refunds: 'Refund & Cancellation Policy',
  privacy: 'Privacy Policy',
  cookies: 'Cookie Notice',
  accessibility: 'Accessibility Statement',
  'organizer-agreement': 'Organizer Agreement',
}
const policies = Object.fromEntries(Object.entries(titles).map(([key, title]) => [key, {
  title, summary: `${title} summary.`, sections: [{ heading: 'Current practice', body: 'These terms apply now.' }],
}]))

const renderPolicy = key => render(
  <HelmetProvider><MemoryRouter initialEntries={[`/policies/${key}`]}><Routes>
    <Route path="/policies/:policy" element={<PolicyPage />} />
  </Routes></MemoryRouter></HelmetProvider>,
)

describe('public policy pages', () => {
  beforeEach(() => {
    apiClient.get.mockResolvedValue({ data: {
      buyer_terms_version: '2026-10-22', policy_status: 'approved', policy_effective_date: '2026-10-22', policies,
    } })
  })

  it.each(Object.entries(titles))('serves %s with its title, effective date, version, and share metadata', async (key, title) => {
    renderPolicy(key)
    expect(await screen.findByRole('heading', { name: title, level: 1 })).toBeInTheDocument()
    expect(screen.getByText('October 22, 2026')).toHaveAttribute('datetime', '2026-10-22')
    expect(screen.getByText(/Version 2026-10-22/)).toBeInTheDocument()
    expect(screen.queryByText(/draft|counsel|subject to review|not final/i)).not.toBeInTheDocument()
    await waitFor(() => expect(document.title).toBe(`${title} | HåfaPass`))
    expect(document.querySelector('meta[property="og:url"]').content).toMatch(new RegExp(`/policies/${key}$`))
    expect(document.querySelector('link[rel="canonical"]').href).toMatch(new RegExp(`/policies/${key}$`))
    expect(apiClient.get).toHaveBeenCalledWith('/config')
  })

  it('keeps the policy readable without draft labels when publication metadata is missing', async () => {
    apiClient.get.mockResolvedValue({ data: { policy_status: 'draft-pending-legal-review', policies } })
    renderPolicy('buyer-terms')
    expect(await screen.findByRole('heading', { name: 'Buyer Terms' })).toBeInTheDocument()
    expect(screen.queryByText(/draft/i)).not.toBeInTheDocument()
    expect(screen.queryByText(/Effective/)).not.toBeInTheDocument()
  })

  it('protects the authoritative English policy inside translate="no" notranslate alongside a translated notice', async () => {
    const i18n = i18next.createInstance()
    await i18n.init({
      lng: 'ja',
      fallbackLng: 'en',
      resources: {
        en: { translation: en },
        ja: {
          translation: {
            policy: { englishGoverns: 'この規約の正文は英語です。' },
            buyerDiscovery: {
              policy: {
                effective: '発効日',
                versionLabel: 'バージョン {{version}}',
                otherPolicies: 'その他のポリシー',
              },
            },
          },
        },
      },
      interpolation: { escapeValue: false },
    })

    render(
      <I18nextProvider i18n={i18n}>
        <HelmetProvider>
          <MemoryRouter initialEntries={['/policies/buyer-terms']}>
            <Routes>
              <Route path="/policies/:policy" element={<PolicyPage />} />
            </Routes>
          </MemoryRouter>
        </HelmetProvider>
      </I18nextProvider>,
    )

    const title = await screen.findByRole('heading', { name: 'Buyer Terms', level: 1 })
    const heading = title.querySelector('span')
    expect(heading.textContent).toBe(title.textContent)
    expect(heading).toHaveAttribute('translate', 'no')
    expect(heading).toHaveAttribute('lang', 'en')
    expect(heading).toHaveClass('notranslate')

    const body = screen.getByTestId('authoritative-policy-body')
    expect(body).toHaveAttribute('translate', 'no')
    expect(body).toHaveAttribute('lang', 'en')
    expect(body).toHaveClass('notranslate')
    expect(body).toHaveTextContent('These terms apply now.')

    const notice = screen.getByRole('note')
    expect(notice).toHaveTextContent('この規約の正文は英語です。')
    expect(notice.closest('[translate="no"]')).toBeNull()
    expect(screen.getByRole('navigation', { name: 'その他のポリシー' })).toBeInTheDocument()
  })
})
