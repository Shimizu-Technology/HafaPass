import { act, cleanup, render, screen, waitFor } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { MemoryRouter, Route, Routes, useLocation } from 'react-router-dom'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import i18next from 'i18next'
import DistributionRedirectPage from './DistributionRedirectPage'
import apiClient from '../api/client'
import { configureEnabledLanguages, setActiveLanguage } from '../utils/locale'
import * as attribution from '../utils/marketplaceAttribution'

vi.mock('../api/client', () => ({
  default: { get: vi.fn() },
}))

function DestinationEcho() {
  const location = useLocation()
  return <div data-testid="destination">{`${location.pathname}${location.search}`}</div>
}

const originalSupported = [...(i18next.options.supportedLngs || ['en'])]

describe('DistributionRedirectPage', () => {
  beforeEach(() => {
    vi.clearAllMocks()
    vi.spyOn(attribution, 'anonymousId').mockReturnValue('anon-123')
    vi.spyOn(attribution, 'saveAttribution').mockImplementation(() => {})
  })

  afterEach(async () => {
    cleanup()
    vi.restoreAllMocks()
    i18next.removeResourceBundle('ja', 'translation')
    i18next.options.supportedLngs = originalSupported
    i18next.services.languageUtils.supportedLngs = originalSupported
    i18next.services.languageUtils.resolveHierarchyCache = {}
    setActiveLanguage('en')
    configureEnabledLanguages('en')
    await i18next.changeLanguage('en')
  })

  const renderAt = initialEntry => render(
    <MemoryRouter initialEntries={[initialEntry]}>
      <Routes>
        <Route path="/go/:code" element={<DistributionRedirectPage />} />
        <Route path="/refer/:code" element={<DistributionRedirectPage />} />
        <Route path="/events" element={<DestinationEcho />} />
        <Route path="/events/:slug" element={<DestinationEcho />} />
      </Routes>
    </MemoryRouter>,
  )

  it('redirects /go/:code partner links and saves attribution', async () => {
    apiClient.get.mockResolvedValueOnce({
      data: {
        event_slug: 'copa-2027',
        attribution: { distribution_code: 'PARTNER1' },
      },
    })

    renderAt('/go/PARTNER1')
    expect(screen.getByText('Opening your event…')).toBeInTheDocument()

    await waitFor(() => {
      expect(screen.getByTestId('destination')).toHaveTextContent('/events/copa-2027?distribution_code=PARTNER1')
    })
    expect(apiClient.get).toHaveBeenCalledWith('/distribution_links/PARTNER1', { params: { anonymous_id: 'anon-123' } })
    expect(attribution.saveAttribution).toHaveBeenCalledWith({ distribution_code: 'PARTNER1' })
  })

  it('redirects /refer/:code referral links with event_referral_code', async () => {
    apiClient.get.mockResolvedValueOnce({
      data: {
        event_slug: 'copa-2027',
        attribution: { event_referral_code: 'REF9' },
      },
    })

    renderAt('/refer/REF9')

    await waitFor(() => {
      expect(screen.getByTestId('destination')).toHaveTextContent('/events/copa-2027?event_referral_code=REF9')
    })
    expect(apiClient.get).toHaveBeenCalledWith('/event_referrals/REF9', { params: { anonymous_id: 'anon-123' } })
  })

  it('shows localized fallback copy and lets the buyer browse events when a partner link fails', async () => {
    apiClient.get.mockRejectedValueOnce(new Error('Not found'))

    renderAt('/go/EXPIRED')

    expect(await screen.findByText('This partner link is unavailable or has expired.')).toBeInTheDocument()
    const user = userEvent.setup()
    await user.click(screen.getByRole('button', { name: 'Browse events' }))
    expect(screen.getByTestId('destination')).toHaveTextContent('/events')
  })

  it('resolves loading and fallback copy through i18next when Japanese is active without refetching on language switch', async () => {
    let rejectRequest
    apiClient.get.mockImplementationOnce(() => new Promise((_resolve, reject) => { rejectRequest = reject }))

    configureEnabledLanguages('en,ja')
    i18next.options.supportedLngs = ['en', 'ja', 'cimode']
    i18next.services.languageUtils.supportedLngs = ['en', 'ja', 'cimode']
    i18next.services.languageUtils.resolveHierarchyCache = {}
    await i18next.changeLanguage('ja')
    i18next.addResourceBundle('ja', 'translation', {
      buyerRedirect: {
        linkUnavailable: 'このパートナーリンクは利用できないか、有効期限が切れています。',
        browseEvents: 'イベントを探す',
        openingEvent: 'イベントを開いています…',
      },
    }, true, true)

    renderAt('/go/BADLINK')
    expect(screen.getByText('イベントを開いています…')).toBeInTheDocument()

    await act(async () => {
      rejectRequest(new Error('expired'))
    })

    expect(await screen.findByText('このパートナーリンクは利用できないか、有効期限が切れています。')).toBeInTheDocument()
    expect(screen.getByRole('button', { name: 'イベントを探す' })).toBeInTheDocument()

    await act(async () => {
      await i18next.changeLanguage('en')
    })
    expect(screen.getByText('This partner link is unavailable or has expired.')).toBeInTheDocument()
    expect(apiClient.get).toHaveBeenCalledTimes(1)
  })
})
