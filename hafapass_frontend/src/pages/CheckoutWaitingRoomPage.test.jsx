import { act, fireEvent, render, screen, waitFor } from '@testing-library/react'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { HelmetProvider } from 'react-helmet-async'
import { MemoryRouter, Route, Routes, useLocation } from 'react-router-dom'
import apiClient from '../api/client'
import CheckoutWaitingRoomPage from './CheckoutWaitingRoomPage'
import { clearWaitingRoomBestPosition } from '../utils/checkoutWaitingRoom'
import { createPartnerRefCarry, promoterRefFor, resetMemoryAttribution, saveValidatedPromoterRef } from '../utils/marketplaceAttribution'

vi.mock('../api/client', () => ({ default: { get: vi.fn(), post: vi.fn() } }))

const waiting = position => ({ data: { status: 'waiting', title: 'Copa', position, poll_after: 15 } })

function openRoom(options = {}) {
  return render(<HelmetProvider><MemoryRouter initialEntries={[{ pathname: '/events/copa/waiting-room', ...options }]}>
    <Routes>
      <Route path="/events/:slug/waiting-room" element={<CheckoutWaitingRoomPage />} />
      <Route path="/events/:slug" element={<p>Event tickets</p>} />
    </Routes>
  </MemoryRouter></HelmetProvider>)
}

describe('CheckoutWaitingRoomPage', () => {
  beforeEach(() => {
    vi.resetAllMocks()
    sessionStorage.clear()
    clearWaitingRoomBestPosition('copa')
  })

  afterEach(() => {
    vi.useRealTimers()
  })

  it('joins a new visitor only after checking status', async () => {
    apiClient.get.mockResolvedValueOnce({ data: { status: 'rejoin', place_lost: false } })
    apiClient.post.mockResolvedValueOnce(waiting(3))
    openRoom()

    expect(await screen.findByRole('status')).toBeInTheDocument()
    expect(await screen.findByText('You’re number 3 in line.')).toBeInTheDocument()
    expect(apiClient.get).toHaveBeenCalledBefore(apiClient.post)
    expect(apiClient.post).toHaveBeenCalledTimes(1)
  })

  it('submits the whole selection to the waiting room and offers reselect on refusal', async () => {
    apiClient.get.mockResolvedValueOnce({ data: { status: 'rejoin', place_lost: false } })
    apiClient.post.mockImplementation(path => (path === '/partner_landings'
      ? Promise.resolve({ data: { valid: true, event_id: 9, event_slug: 'copa', referral_code: 'LOCAL', recorded: true } })
      : Promise.reject({ response: { status: 422, data: { code: 'ticket_selection_unavailable' } } })))
    openRoom({
      search: '?ref=LOCAL&code=FAMILY',
      state: {
        lineItems: [{ ticket_type_id: 77, quantity: 1 }, { ticket_type_id: 78, quantity: 1 }],
        waitlistOfferToken: 'saved-offer',
      },
    })

    expect(await screen.findByRole('alert')).toHaveTextContent('A selected ticket option is currently unavailable.')
    const cart = { ticket_type_ids: [77, 78] }
    expect(apiClient.get).toHaveBeenCalledWith('/events/copa/waiting_room', expect.objectContaining({
      params: cart,
      headers: { 'X-Waiting-Room-Id': expect.any(String) },
    }))
    expect(apiClient.post).toHaveBeenCalledWith('/events/copa/waiting_room', cart, expect.any(Object))
    expect(screen.getByRole('link', { name: 'Back to event' })).toHaveAttribute(
      'href', '/events/copa?ref=LOCAL&code=FAMILY&waitlist_offer=saved-offer',
    )
    fireEvent(window, new Event('focus'))
    expect(apiClient.get).toHaveBeenCalledTimes(1)
  })

  it('checks status immediately on resume without joining again', async () => {
    apiClient.get.mockResolvedValue(waiting(5))
    openRoom()
    expect(await screen.findByText('You’re number 5 in line.')).toBeInTheDocument()

    const nextPositions = [4, 3, 2]
    for (const [[target, event], position] of [
      [[document, 'visibilitychange'], nextPositions[0]],
      [[window, 'pageshow'], nextPositions[1]],
      [[window, 'focus'], nextPositions[2]],
    ]) {
      apiClient.get.mockResolvedValueOnce(waiting(position))
      fireEvent(target, new Event(event))
      expect(await screen.findByText(`You’re number ${position} in line.`)).toBeInTheDocument()
    }
    expect(apiClient.get).toHaveBeenCalledTimes(4)
    expect(apiClient.post).not.toHaveBeenCalled()
  })

  it('never displays a higher position than already shown in this session', async () => {
    apiClient.get.mockResolvedValueOnce(waiting(5))
    const { unmount } = openRoom()
    expect(await screen.findByText('You’re number 5 in line.')).toBeInTheDocument()

    // Moves forward to 2.
    apiClient.get.mockResolvedValueOnce(waiting(2))
    fireEvent(window, new Event('focus'))
    expect(await screen.findByText('You’re number 2 in line.')).toBeInTheDocument()

    // Someone ahead returns within grace: server sends 4, UI stays at 2.
    apiClient.get.mockResolvedValueOnce(waiting(4))
    fireEvent(window, new Event('focus'))
    await act(async () => { await Promise.resolve() })
    expect(screen.getByRole('status')).toHaveTextContent('You’re number 2 in line.')

    // Even if server temporarily returns null (past scan bound), UI keeps 2.
    apiClient.get.mockResolvedValueOnce(waiting(null))
    fireEvent(window, new Event('focus'))
    await act(async () => { await Promise.resolve() })
    expect(screen.getByRole('status')).toHaveTextContent('You’re number 2 in line.')

    // Reloading in the same session keeps the minimum shown position.
    unmount()
    apiClient.get.mockResolvedValueOnce(waiting(3))
    openRoom()
    expect(await screen.findByText('You’re number 2 in line.')).toBeInTheDocument()

    // Moving forward again updates to 1.
    apiClient.get.mockResolvedValueOnce(waiting(1))
    fireEvent(window, new Event('focus'))
    expect(await screen.findByText('You’re number 1 in line.')).toBeInTheDocument()
  })

  it('resets the saved minimum position on automatic rejoin after a room toggle', async () => {
    apiClient.get.mockResolvedValueOnce({ data: { status: 'waiting', title: 'Copa', generation: 1, entry_id: 10, position: 5, poll_after: 15 } })
    openRoom()
    expect(await screen.findByText('You’re number 5 in line.')).toBeInTheDocument()

    // Room toggled off and back on -> GET returns rejoin with place_lost: false, page silently POSTs.
    apiClient.get.mockResolvedValueOnce({ data: { status: 'rejoin', place_lost: false } })
    apiClient.post.mockResolvedValueOnce({
      data: {
        status: 'waiting',
        title: 'Copa',
        generation: 2,
        entry_id: 5000,
        position: null,
        position_band: { min: 2500, max: 5000 },
        admissions_per_second: 3,
        poll_after: 15,
      },
    })
    fireEvent(window, new Event('focus'))
    expect(await screen.findByText('About 2,500–5,000 people are ahead of you.')).toBeInTheDocument()
    expect(screen.getByText('Estimated wait: about 14–28 minutes.')).toBeInTheDocument()
    expect(screen.queryByText('You’re number 5 in line.')).not.toBeInTheDocument()
    expect(apiClient.post).toHaveBeenCalledTimes(1)
  })

  it('discards a saved minimum position when room generation or entry id changes without an intermediate rejoin', async () => {
    apiClient.get.mockResolvedValueOnce({ data: { status: 'waiting', title: 'Copa', generation: 1, entry_id: 10, position: 5, poll_after: 15 } })
    const { unmount } = openRoom()
    expect(await screen.findByText('You’re number 5 in line.')).toBeInTheDocument()

    unmount()
    apiClient.get.mockResolvedValueOnce({ data: { status: 'waiting', title: 'Copa', generation: 2, entry_id: 420, position: 300, poll_after: 15 } })
    openRoom()
    expect(await screen.findByText('You’re number 300 in line.')).toBeInTheDocument()
  })

  it('shows deep-queue bands with wait estimates and keeps them monotonic until place is lost', async () => {
    const deep = (band, extra = {}) => ({
      data: {
        status: 'waiting',
        title: 'Copa',
        generation: 1,
        entry_id: 8000,
        position: null,
        position_band: band,
        admissions_per_second: 3,
        poll_after: 15,
        ...extra,
      },
    })

    // Open-ended band before sales open.
    apiClient.get.mockResolvedValueOnce(deep({ min: 10000, max: null }, { sales_open_at: '2099-01-04T00:00:00Z' }))
    openRoom()
    expect(await screen.findByText('More than 10,000 people are ahead of you.')).toBeInTheDocument()
    expect(screen.getByText('Estimated wait once sales open: more than 55 minutes.')).toBeInTheDocument()

    // Moves forward into 2,500–5,000 once sales are open.
    apiClient.get.mockResolvedValueOnce(deep({ min: 2500, max: 5000 }))
    fireEvent(window, new Event('focus'))
    expect(await screen.findByText('About 2,500–5,000 people are ahead of you.')).toBeInTheDocument()
    expect(screen.getByText('Estimated wait: about 14–28 minutes.')).toBeInTheDocument()

    // Server reports a worse band (absent buyers returned within grace): UI stays at 2,500–5,000.
    apiClient.get.mockResolvedValueOnce(deep({ min: 5000, max: 10000 }))
    fireEvent(window, new Event('focus'))
    await act(async () => { await Promise.resolve() })
    expect(screen.getByRole('status')).toHaveTextContent('About 2,500–5,000 people are ahead of you.')

    // Open-ended 1,000+ tightens to 1,000–2,500 and never loosens back to 1,000+.
    apiClient.get.mockResolvedValueOnce(deep({ min: 1000, max: null }))
    fireEvent(window, new Event('focus'))
    expect(await screen.findByText('More than 1,000 people are ahead of you.')).toBeInTheDocument()
    expect(screen.getByText('Estimated wait: more than 5 minutes.')).toBeInTheDocument()

    apiClient.get.mockResolvedValueOnce(deep({ min: 1000, max: 2500 }))
    fireEvent(window, new Event('focus'))
    expect(await screen.findByText('About 1,000–2,500 people are ahead of you.')).toBeInTheDocument()

    apiClient.get.mockResolvedValueOnce(deep({ min: 1000, max: null }))
    fireEvent(window, new Event('focus'))
    await act(async () => { await Promise.resolve() })
    expect(screen.getByRole('status')).toHaveTextContent('About 1,000–2,500 people are ahead of you.')

    // Reaching exact position never regresses back to a deep band.
    apiClient.get.mockResolvedValueOnce({
      data: { status: 'waiting', title: 'Copa', generation: 1, entry_id: 8000, position: 980, position_band: null, admissions_per_second: 3, poll_after: 15 },
    })
    fireEvent(window, new Event('focus'))
    expect(await screen.findByText('You’re number 980 in line.')).toBeInTheDocument()

    apiClient.get.mockResolvedValueOnce(deep({ min: 1000, max: 2500 }))
    fireEvent(window, new Event('focus'))
    await act(async () => { await Promise.resolve() })
    expect(screen.getByRole('status')).toHaveTextContent('You’re number 980 in line.')
  })

  it('resets the minimum position after a lost place and explicit rejoin', async () => {
    apiClient.get.mockResolvedValueOnce(waiting(2))
    openRoom()
    expect(await screen.findByText('You’re number 2 in line.')).toBeInTheDocument()

    apiClient.get.mockResolvedValueOnce({ data: { status: 'rejoin', place_lost: true } })
    fireEvent(window, new Event('focus'))
    expect(await screen.findByText('Your previous place in line expired. Rejoin to get a new place.')).toBeInTheDocument()

    apiClient.post.mockResolvedValueOnce(waiting(12))
    fireEvent.click(screen.getByRole('button', { name: 'Rejoin the line' }))
    expect(await screen.findByText('You’re number 12 in line.')).toBeInTheDocument()
  })

  it('explains a lost place and waits for the buyer to rejoin', async () => {
    apiClient.get.mockResolvedValue({ data: { status: 'rejoin', place_lost: true } })
    apiClient.post.mockResolvedValueOnce(waiting(7))
    openRoom()

    expect(await screen.findByText('Your previous place in line expired. Rejoin to get a new place.')).toBeInTheDocument()
    expect(apiClient.post).not.toHaveBeenCalled()
    fireEvent.click(screen.getByRole('button', { name: 'Rejoin the line' }))
    expect(await screen.findByText('You’re number 7 in line.')).toBeInTheDocument()
    expect(apiClient.post).toHaveBeenCalledTimes(1)
  })

  it('shows a specific message and countdown for a shared network limit', async () => {
    apiClient.get.mockRejectedValueOnce({ response: {
      status: 429, headers: { 'retry-after': '60' }, data: { code: 'waiting_room_network_limit' },
    } })
    openRoom()

    expect(await screen.findByRole('alert')).toHaveTextContent('Too many people are connecting from your network')
    expect(await screen.findByText(/Please wait 60 seconds before trying again/)).toBeInTheDocument()
    fireEvent(window, new Event('focus'))
    expect(apiClient.get).toHaveBeenCalledTimes(1)
  })

  it('marks Try again aria-disabled with a live countdown during a Retry-After window, keeps focus, and retries when it ends', async () => {
    vi.useFakeTimers()
    apiClient.get
      .mockRejectedValueOnce({ response: { status: 503, headers: { 'retry-after': '8' }, data: { code: 'checkout_busy' } } })
      .mockResolvedValueOnce(waiting(6))
    openRoom()

    await act(async () => { await Promise.resolve() })
    const button = screen.getByRole('button', { name: 'Try again' })
    expect(button).not.toBeDisabled()
    expect(button).toHaveAttribute('aria-disabled', 'true')
    expect(screen.getByText('Please wait 8 seconds before trying again. We’ll retry automatically when the wait ends.')).toBeInTheDocument()
    expect(button).toHaveAccessibleDescription('Please wait 8 seconds before trying again. We’ll retry automatically when the wait ends.')

    // Focus stays on the button and clicking while aria-disabled does not fire a poll.
    button.focus()
    expect(button).toHaveFocus()
    fireEvent.click(button)
    expect(button).toHaveFocus()
    expect(apiClient.get).toHaveBeenCalledTimes(1)

    // Countdown ticks down every second while focus remains on the button.
    await act(async () => { await vi.advanceTimersByTimeAsync(3_000) })
    expect(screen.getByText('Please wait 5 seconds before trying again. We’ll retry automatically when the wait ends.')).toBeInTheDocument()
    expect(button).toHaveAttribute('aria-disabled', 'true')
    expect(button).toHaveFocus()

    // When Retry-After finishes, automatic retry succeeds and clears the cooldown.
    await act(async () => { await vi.advanceTimersByTimeAsync(5_000) })
    expect(apiClient.get).toHaveBeenCalledTimes(2)
    expect(screen.getByRole('status')).toHaveTextContent('You’re number 6 in line.')
    expect(screen.queryByText(/Please wait .* before trying again/)).not.toBeInTheDocument()
  })

  it('keeps focus on Rejoin the line with aria-disabled and a countdown when rejoin hits a Retry-After window', async () => {
    vi.useFakeTimers()
    apiClient.get.mockResolvedValueOnce({ data: { status: 'rejoin', place_lost: true } })
    apiClient.post
      .mockRejectedValueOnce({ response: {
        status: 429, headers: { 'retry-after': '6' }, data: { code: 'waiting_room_network_limit' },
      } })
      .mockResolvedValueOnce(waiting(9))
    openRoom()

    await act(async () => { await Promise.resolve() })
    const button = screen.getByRole('button', { name: 'Rejoin the line' })
    expect(button).not.toBeDisabled()
    expect(button).not.toHaveAttribute('aria-disabled')

    button.focus()
    expect(button).toHaveFocus()
    fireEvent.click(button)
    await act(async () => { await Promise.resolve() })

    expect(screen.getByRole('alert')).toHaveTextContent('Too many people are connecting from your network')
    expect(button).not.toBeDisabled()
    expect(button).toHaveAttribute('aria-disabled', 'true')
    expect(button).toHaveFocus()
    expect(button).toHaveAccessibleDescription('Please wait 6 seconds before trying again. We’ll retry automatically when the wait ends.')
    expect(screen.getByText('Please wait 6 seconds before trying again. We’ll retry automatically when the wait ends.')).toBeInTheDocument()

    // Clicking during cooldown is ignored.
    fireEvent.click(button)
    expect(apiClient.post).toHaveBeenCalledTimes(1)
    expect(button).toHaveFocus()

    await act(async () => { await vi.advanceTimersByTimeAsync(6_000) })
    expect(apiClient.post).toHaveBeenCalledTimes(2)
    expect(screen.getByRole('status')).toHaveTextContent('You’re number 9 in line.')
  })

  it('returns buyers to the event if the room turns off after their place expires', async () => {
    apiClient.get.mockResolvedValueOnce({ data: { status: 'rejoin', place_lost: true } })
    apiClient.get.mockResolvedValueOnce({ data: { status: 'disabled' } })
    openRoom()

    expect(await screen.findByRole('button', { name: 'Rejoin the line' })).toBeInTheDocument()
    fireEvent(window, new Event('focus'))
    expect(await screen.findByText('Event tickets')).toBeInTheDocument()
    expect(apiClient.post).not.toHaveBeenCalled()
  })

  it('carries URL code and validated ref independently through waiting room admission even when localStorage fails', async () => {
    localStorage.clear()
    resetMemoryAttribution()
    const getItem = Storage.prototype.getItem
    const setItem = Storage.prototype.setItem
    const getItemSpy = vi.spyOn(Storage.prototype, 'getItem').mockImplementation(function (key) {
      if (this === localStorage && key === 'hafapass_promoter_ref') throw new DOMException('Blocked', 'SecurityError')
      return getItem.call(this, key)
    })
    const setItemSpy = vi.spyOn(Storage.prototype, 'setItem').mockImplementation(function (key, value) {
      if (this === localStorage && key === 'hafapass_promoter_ref') throw new DOMException('Blocked', 'QuotaExceededError')
      return setItem.call(this, key, value)
    })

    try {
      let destinationState
      const LocationProbe = () => {
        const loc = useLocation()
        destinationState = loc.state
        return <p data-testid="dest">{loc.pathname}{loc.search}</p>
      }
      apiClient.post.mockImplementation(url => {
        if (url === '/partner_landings') {
          return Promise.resolve({ data: { valid: true, event_id: 9, event_slug: 'copa', referral_code: 'TUMON10', recorded: true } })
        }
        return Promise.resolve({ data: {} })
      })
      apiClient.get.mockResolvedValue({ data: { ...waiting(3).data, event_id: 9, slug: 'copa' } })

      render(
        <HelmetProvider>
          <MemoryRouter initialEntries={[{
            pathname: '/events/copa/waiting-room',
            search: '?code=VIP&ref=TUMON10',
            state: { event: { id: 9, slug: 'copa', title: 'Copa' }, lineItems: [{ ticket_type_id: 1, quantity: 1 }] },
          }]}>
            <Routes>
              <Route path="/events/:slug/waiting-room" element={<CheckoutWaitingRoomPage />} />
              <Route path="/checkout/:slug" element={<LocationProbe />} />
            </Routes>
          </MemoryRouter>
        </HelmetProvider>,
      )

      expect(await screen.findByText('You’re number 3 in line.')).toBeInTheDocument()
      expect(promoterRefFor('copa', 9)).toBe('TUMON10')
      apiClient.get.mockResolvedValueOnce({
        data: { status: 'admitted', event_id: 9, slug: 'copa', token: 'wr-token', expires_at: '2099-01-01T00:00:00Z' },
      })
      fireEvent(window, new Event('focus'))
      expect(await screen.findByTestId('dest')).toHaveTextContent('/checkout/copa?code=VIP&ref=TUMON10')
      expect(destinationState?.partnerRefCarry).toMatchObject({
        eventId: 9, ref: 'TUMON10', validated: true, capturedAt: expect.any(String),
      })
      expect(apiClient.post.mock.calls.filter(([url]) => url === '/partner_landings')).toHaveLength(1)
    } finally {
      getItemSpy.mockRestore()
      setItemSpy.mockRestore()
    }
  })

  it('drops an invalid URL ref in waiting room while preserving prior accepted attribution and URL-only code', async () => {
    localStorage.clear()
    resetMemoryAttribution()
    saveValidatedPromoterRef({ eventId: 9, slug: 'copa', code: 'PRIOR_PARTNER' })

    const LocationProbe = () => {
      const loc = useLocation()
      return <p data-testid="dest">{loc.pathname}{loc.search}{loc.hash}</p>
    }
    apiClient.post.mockImplementation(url => {
      if (url === '/partner_landings') {
        return Promise.reject({ response: { status: 422, data: { valid: false } } })
      }
      return Promise.resolve({ data: {} })
    })
    apiClient.get.mockResolvedValueOnce({
      data: { status: 'waiting', event_id: 9, title: 'Copa', slug: 'copa', position: 2, poll_after: 15 },
    })

    render(
      <HelmetProvider>
        <MemoryRouter initialEntries={['/events/copa/waiting-room?code=VIP&ref=INVALID']}>
          <Routes>
            <Route path="/events/:slug/waiting-room" element={<CheckoutWaitingRoomPage />} />
            <Route path="/events/:slug" element={<LocationProbe />} />
          </Routes>
        </MemoryRouter>
      </HelmetProvider>,
    )

    expect(await screen.findByText('You’re number 2 in line.')).toBeInTheDocument()
    // Wait for /partner_landings rejection to settle
    await act(async () => { await Promise.resolve() })
    expect(promoterRefFor('copa', 9)).toBe('PRIOR_PARTNER')

    apiClient.get.mockResolvedValueOnce({
      data: { status: 'disabled', event_id: 9, slug: 'copa' },
    })
    fireEvent(window, new Event('focus'))
    expect(await screen.findByTestId('dest')).toHaveTextContent('/events/copa?code=VIP#tickets')
    expect(screen.getByTestId('dest').textContent).not.toContain('INVALID')
    expect(promoterRefFor('copa', 9)).toBe('PRIOR_PARTNER')
  })

  it('keeps one in-flight /partner_landings request attached across waiting-room poll event_id resolution and drops INVALID before admission', async () => {
    localStorage.clear()
    resetMemoryAttribution()
    saveValidatedPromoterRef({ eventId: 9, slug: 'copa', code: 'PRIOR' })

    let rejectLanding
    const LocationProbe = () => {
      const loc = useLocation()
      return <p data-testid="dest">{loc.pathname}{loc.search}{loc.hash}</p>
    }
    apiClient.post.mockImplementation(url => {
      if (url === '/partner_landings') {
        return new Promise((_res, rej) => { rejectLanding = rej })
      }
      return Promise.resolve({ data: {} })
    })
    apiClient.get.mockResolvedValueOnce({
      data: { status: 'waiting', event_id: 9, title: 'Copa', slug: 'copa', position: 2, poll_after: 15 },
    })

    render(
      <HelmetProvider>
        <MemoryRouter initialEntries={['/events/copa/waiting-room?code=VIP&ref=INVALID']}>
          <Routes>
            <Route path="/events/:slug/waiting-room" element={<CheckoutWaitingRoomPage />} />
            <Route path="/events/:slug" element={<LocationProbe />} />
          </Routes>
        </MemoryRouter>
      </HelmetProvider>,
    )

    // First poll learns event_id=9 while /partner_landings is still pending
    expect(await screen.findByText('You’re number 2 in line.')).toBeInTheDocument()
    expect(apiClient.post.mock.calls.filter(([url]) => url === '/partner_landings')).toHaveLength(1)

    // Explicit valid:false arrives AFTER poll 1 resolved event_id and BEFORE admission
    await act(async () => {
      rejectLanding({ response: { status: 422, data: { valid: false } } })
      await Promise.resolve()
    })
    expect(apiClient.post.mock.calls.filter(([url]) => url === '/partner_landings')).toHaveLength(1)

    apiClient.get.mockResolvedValueOnce({
      data: { status: 'admitted', event_id: 9, slug: 'copa', admission_token: 'adm-1', expires_at: '2099-01-01T00:00:00Z' },
    })
    fireEvent(window, new Event('focus'))
    expect(await screen.findByTestId('dest')).toHaveTextContent('/events/copa?code=VIP#tickets')
    expect(promoterRefFor('copa', 9)).toBe('PRIOR')
  })

  it.each([
    ['old-API 404', { response: { status: 404, data: { error: 'Not Found' } } }],
    ['bare 422 without valid:false', { response: { status: 422, data: { error: 'Unprocessable' } } }],
    ['network error', new Error('Network Error')],
  ])('preserves explicit original ref across waiting-room admission on %s', async (_label, failure) => {
    localStorage.clear()
    resetMemoryAttribution()
    saveValidatedPromoterRef({ eventId: 9, slug: 'copa', code: 'PRIOR' })

    let rejectLanding
    const LocationProbe = () => {
      const loc = useLocation()
      return <p data-testid="dest">{loc.pathname}{loc.search}{loc.hash}</p>
    }
    apiClient.post.mockImplementation(url => {
      if (url === '/partner_landings') {
        return new Promise((_res, rej) => { rejectLanding = rej })
      }
      return Promise.resolve({ data: {} })
    })
    apiClient.get.mockResolvedValueOnce({
      data: { status: 'waiting', event_id: 9, title: 'Copa', slug: 'copa', position: 2, poll_after: 15 },
    })

    render(
      <HelmetProvider>
        <MemoryRouter initialEntries={['/events/copa/waiting-room?code=VIP&ref=EXPLICIT_REF']}>
          <Routes>
            <Route path="/events/:slug/waiting-room" element={<CheckoutWaitingRoomPage />} />
            <Route path="/events/:slug" element={<LocationProbe />} />
          </Routes>
        </MemoryRouter>
      </HelmetProvider>,
    )

    expect(await screen.findByText('You’re number 2 in line.')).toBeInTheDocument()
    await act(async () => {
      rejectLanding(failure)
      await Promise.resolve()
    })

    apiClient.get.mockResolvedValueOnce({
      data: { status: 'admitted', event_id: 9, slug: 'copa', admission_token: 'adm-1', expires_at: '2099-01-01T00:00:00Z' },
    })
    fireEvent(window, new Event('focus'))
    expect(await screen.findByTestId('dest')).toHaveTextContent('/events/copa?code=VIP&ref=EXPLICIT_REF#tickets')
  })

  it('drops an expired passive carry on waiting-room admission instead of promoting it to a fresh tagged visit', async () => {
    localStorage.clear()
    resetMemoryAttribution()
    let nowMs = Date.parse('2026-12-04T12:00:00.000Z')
    const dateSpy = vi.spyOn(Date, 'now').mockImplementation(() => nowMs)
    try {
      const capturedAt = new Date(nowMs - (30 * 24 * 60 * 60 * 1000 - 10_000)).toISOString()
      localStorage.setItem('hafapass_promoter_ref', JSON.stringify({ copa: { code: 'ORIGINAL', captured_at: capturedAt } }))
      const carry = createPartnerRefCarry({ eventId: 9, slug: 'copa', ref: 'ORIGINAL', capturedAt, validated: true })

      let destState = null
      const LocationProbe = () => {
        const loc = useLocation()
        destState = loc.state
        return <p data-testid="dest">{loc.pathname}{loc.search}</p>
      }
      apiClient.get.mockResolvedValueOnce({
        data: { status: 'waiting', event_id: 9, slug: 'copa', title: 'Copa', position: 2, poll_after: 60 },
      })

      render(
        <HelmetProvider>
          <MemoryRouter initialEntries={[{
            pathname: '/events/copa/waiting-room',
            search: '?code=VIP&ref=ORIGINAL',
            state: { event: { id: 9, slug: 'copa', title: 'Copa' }, lineItems: [{ ticket_type_id: 1, quantity: 1 }], partnerRefCarry: carry },
          }]}>
            <Routes>
              <Route path="/events/:slug/waiting-room" element={<CheckoutWaitingRoomPage />} />
              <Route path="/checkout/:slug" element={<LocationProbe />} />
            </Routes>
          </MemoryRouter>
        </HelmetProvider>,
      )

      expect(await screen.findByText('You’re number 2 in line.')).toBeInTheDocument()
      // 11s pass: attribution is now 1s past 30-day expiry
      nowMs += 11_000
      apiClient.get.mockResolvedValueOnce({
        data: { status: 'admitted', event_id: 9, slug: 'copa', admission_token: 'wr-token', expires_at: '2099-01-01T00:00:00Z' },
      })
      fireEvent(window, new Event('focus'))

      expect(await screen.findByTestId('dest')).toHaveTextContent('/checkout/copa?code=VIP')
      expect(screen.getByTestId('dest').textContent).not.toContain('ORIGINAL')
      expect(destState?.partnerRefCarry).toBeUndefined()
      expect(apiClient.post.mock.calls.filter(([url]) => url === '/partner_landings')).toHaveLength(0)
      expect(JSON.parse(localStorage.getItem('hafapass_promoter_ref')).copa.captured_at).toBe(capturedAt)
    } finally {
      dateSpy.mockRestore()
    }
  })

  it('isolates stale in-flight validation responses when navigating to another waiting room event', async () => {
    localStorage.clear()
    resetMemoryAttribution()
    let rejectEventA
    let navigateFn
    const Switcher = () => {
      navigateFn = useNavigate()
      return null
    }
    let destinationState
    const LocationProbe = () => {
      const loc = useLocation()
      destinationState = loc.state
      return <p data-testid="dest">{loc.pathname}{loc.search}{loc.hash}</p>
    }
    const { useNavigate } = await import('react-router-dom')
    apiClient.post.mockImplementation((_url, body) => {
      if (body.event_slug === 'event-a' || body.event_id === 1) {
        return new Promise((_res, rej) => { rejectEventA = rej })
      }
      return Promise.resolve({ data: { valid: true, event_id: 2, event_slug: 'event-b', referral_code: 'SAME_REF' } })
    })
    apiClient.get.mockImplementation(url => {
      if (url === '/events/event-a/waiting_room') {
        return Promise.resolve({ data: { status: 'waiting', event_id: 1, slug: 'event-a', title: 'Event A', position: 3, poll_after: 60 } })
      }
      return Promise.resolve({ data: { status: 'waiting', event_id: 2, slug: 'event-b', title: 'Event B', position: 4, poll_after: 60 } })
    })

    render(
      <HelmetProvider>
        <MemoryRouter initialEntries={['/events/event-a/waiting-room?ref=SAME_REF']}>
          <Switcher />
          <Routes>
            <Route path="/events/:slug/waiting-room" element={<CheckoutWaitingRoomPage />} />
            <Route path="/events/:slug" element={<LocationProbe />} />
          </Routes>
        </MemoryRouter>
      </HelmetProvider>,
    )

    expect(await screen.findByText('You’re number 3 in line.')).toBeInTheDocument()
    await act(async () => {
      navigateFn('/events/event-b/waiting-room?ref=SAME_REF')
    })
    expect(await screen.findByText('You’re number 4 in line.')).toBeInTheDocument()

    // Late invalid response from event-a must NOT overwrite event-b's valid outcome
    await act(async () => {
      rejectEventA({ response: { status: 422, data: { valid: false } } })
      await Promise.resolve()
    })

    apiClient.get.mockResolvedValueOnce({
      data: { status: 'admitted', event_id: 2, slug: 'event-b', admission_token: 'adm-b', expires_at: '2099-01-01T00:00:00Z' },
    })
    fireEvent(window, new Event('focus'))
    expect(await screen.findByTestId('dest')).toHaveTextContent('/events/event-b?ref=SAME_REF#tickets')
    expect(destinationState?.partnerRefCarry).toMatchObject({ eventId: 2, ref: 'SAME_REF', validated: true })
  })

  it('posts zero new partner landings and preserves original timestamp on passive carry through waiting room', async () => {
    localStorage.clear()
    resetMemoryAttribution()
    const day29 = new Date(Date.now() - 29 * 24 * 60 * 60 * 1000).toISOString()
    localStorage.setItem('hafapass_promoter_ref', JSON.stringify({ copa: { code: 'ORIGINAL', captured_at: day29 } }))
    const carry = createPartnerRefCarry({ eventId: 9, slug: 'copa', ref: 'ORIGINAL', capturedAt: day29, validated: true })

    let destState = null
    const LocationProbe = () => {
      const loc = useLocation()
      destState = loc.state
      return <p data-testid="dest">{loc.pathname}{loc.search}</p>
    }
    apiClient.get.mockResolvedValueOnce({
      data: { status: 'admitted', event_id: 9, slug: 'copa', token: 'wr-token', expires_at: '2099-01-01T00:00:00Z' },
    })

    render(
      <HelmetProvider>
        <MemoryRouter initialEntries={[{
          pathname: '/events/copa/waiting-room',
          search: '?code=VIP&ref=ORIGINAL',
          state: { event: { id: 9, slug: 'copa', title: 'Copa' }, lineItems: [{ ticket_type_id: 1, quantity: 1 }], partnerRefCarry: carry },
        }]}>
          <Routes>
            <Route path="/events/:slug/waiting-room" element={<CheckoutWaitingRoomPage />} />
            <Route path="/checkout/:slug" element={<LocationProbe />} />
          </Routes>
        </MemoryRouter>
      </HelmetProvider>,
    )

    expect(await screen.findByTestId('dest')).toHaveTextContent('/checkout/copa?code=VIP&ref=ORIGINAL')
    expect(apiClient.post.mock.calls.filter(([url]) => url === '/partner_landings')).toHaveLength(0)
    expect(JSON.parse(localStorage.getItem('hafapass_promoter_ref')).copa.captured_at).toBe(day29)
    expect(destState?.partnerRefCarry).toMatchObject({ eventId: 9, ref: 'ORIGINAL', capturedAt: day29, validated: true })
  })

  it('clears waiting room event_id and validation state when navigating to a different event without leaking stale event IDs', async () => {
    localStorage.clear()
    resetMemoryAttribution()
    let navigateFn
    const { useNavigate } = await import('react-router-dom')
    const Switcher = () => {
      navigateFn = useNavigate()
      return null
    }
    apiClient.post.mockImplementation((_url, body) => {
      if (body.event_slug === 'event-a' || body.event_id === 1) {
        return Promise.resolve({ data: { valid: true, event_id: 1, event_slug: 'event-a', referral_code: 'SAME_REF' } })
      }
      return Promise.reject({ response: { status: 422, data: { valid: false } } })
    })
    apiClient.get.mockImplementation(url => {
      if (url === '/events/event-a/waiting_room') {
        return Promise.resolve({ data: { status: 'waiting', event_id: 1, slug: 'event-a', title: 'Event A', position: 3, poll_after: 15 } })
      }
      return Promise.resolve({ data: { status: 'waiting', event_id: 2, slug: 'event-b', title: 'Event B', position: 4, poll_after: 15 } })
    })

    render(
      <HelmetProvider>
        <MemoryRouter initialEntries={['/events/event-a/waiting-room?ref=SAME_REF']}>
          <Switcher />
          <Routes>
            <Route path="/events/:slug/waiting-room" element={<CheckoutWaitingRoomPage />} />
          </Routes>
        </MemoryRouter>
      </HelmetProvider>,
    )
    expect(await screen.findByText('You’re number 3 in line.')).toBeInTheDocument()
    // Direct waiting room visit posts /partner_landings only once even after event_id arrives from poll
    expect(apiClient.post.mock.calls.filter(([url]) => url === '/partner_landings')).toHaveLength(1)

    await act(async () => {
      navigateFn('/events/event-b/waiting-room?ref=SAME_REF')
    })
    expect(await screen.findByText('You’re number 4 in line.')).toBeInTheDocument()
    const eventBLandingCalls = apiClient.post.mock.calls.filter(([url, body]) => url === '/partner_landings' && body.event_slug === 'event-b')
    expect(eventBLandingCalls).toHaveLength(1)
    expect(eventBLandingCalls[0][1].event_id).toBeUndefined()
  })

  it('drops invalid URL ref at exact retired slug when valid:false lacks event_id and preserves code=VIP and prior credit with one landing request', async () => {
    localStorage.clear()
    resetMemoryAttribution()
    saveValidatedPromoterRef({ eventId: 9, slug: 'copa-2027', code: 'PRIOR' })

    let rejectLanding
    const LocationProbe = () => {
      const loc = useLocation()
      return <p data-testid="dest">{loc.pathname}{loc.search}{loc.hash}</p>
    }
    apiClient.post.mockImplementation(url => {
      if (url === '/partner_landings') {
        return new Promise((_res, rej) => { rejectLanding = rej })
      }
      return Promise.resolve({ data: {} })
    })
    apiClient.get.mockResolvedValueOnce({
      data: {
        status: 'waiting',
        event_id: 9,
        title: 'Copa',
        slug: 'copa-2027',
        redirected_from: 'Copa-Old',
        position: 2,
        poll_after: 60,
      },
    })

    render(
      <HelmetProvider>
        <MemoryRouter initialEntries={['/events/Copa-Old/waiting-room?code=VIP&ref=INVALID']}>
          <Routes>
            <Route path="/events/:slug/waiting-room" element={<CheckoutWaitingRoomPage />} />
            <Route path="/events/:slug" element={<LocationProbe />} />
          </Routes>
        </MemoryRouter>
      </HelmetProvider>,
    )

    expect(await screen.findByText('You’re number 2 in line.')).toBeInTheDocument()
    expect(apiClient.post.mock.calls.filter(([url]) => url === '/partner_landings')).toHaveLength(1)

    await act(async () => {
      rejectLanding({ response: { status: 422, data: { valid: false, error: 'Partner link is not valid for this event' } } })
      await Promise.resolve()
    })

    apiClient.get.mockResolvedValueOnce({
      data: {
        status: 'admitted',
        event_id: 9,
        slug: 'copa-2027',
        redirected_from: 'Copa-Old',
        previous_slugs: ['Copa-Old'],
        admission_token: 'adm-retired',
        expires_at: '2099-01-01T00:00:00Z',
      },
    })
    fireEvent(window, new Event('focus'))

    expect(await screen.findByTestId('dest')).toHaveTextContent('/events/copa-2027?code=VIP#tickets')
    expect(screen.getByTestId('dest').textContent).not.toContain('INVALID')
    expect(apiClient.post.mock.calls.filter(([url]) => url === '/partner_landings')).toHaveLength(1)
    expect(promoterRefFor({ slug: 'copa-2027', eventId: 9, previousSlugs: ['Copa-Old'] })).toBe('PRIOR')
  })

  it('does not turn an expired day-31 carried history entry into a new landing on waiting-room reload or back navigation', async () => {
    localStorage.clear()
    resetMemoryAttribution()
    const nowMs = Date.parse('2026-12-04T12:00:00.000Z')
    const dateSpy = vi.spyOn(Date, 'now').mockReturnValue(nowMs)
    try {
      const day31 = new Date(nowMs - 31 * 24 * 60 * 60 * 1000).toISOString()
      localStorage.setItem('hafapass_promoter_ref', JSON.stringify({
        'event:9': { code: 'OLD_PARTNER', event_id: 9, captured_at: day31 },
      }))
      const oldCarry = { eventId: 9, slug: 'copa', ref: 'OLD_PARTNER', capturedAt: day31, validated: true }

      let destState = null
      const LocationProbe = () => {
        const loc = useLocation()
        destState = loc.state
        return <p data-testid="dest">{loc.pathname}{loc.search}</p>
      }
      apiClient.post.mockResolvedValue({
        data: { valid: true, event_id: 9, event_slug: 'copa', referral_code: 'OLD_PARTNER', recorded: true },
      })
      apiClient.get.mockResolvedValueOnce({
        data: { status: 'waiting', event_id: 9, slug: 'copa', title: 'Copa', position: 2, poll_after: 60 },
      })

      render(
        <HelmetProvider>
          <MemoryRouter initialEntries={[{
            pathname: '/events/copa/waiting-room',
            search: '?code=VIP&ref=OLD_PARTNER',
            state: { event: { id: 9, slug: 'copa', title: 'Copa' }, lineItems: [{ ticket_type_id: 1, quantity: 1 }], partnerRefCarry: oldCarry },
          }]}>
            <Routes>
              <Route path="/events/:slug/waiting-room" element={<CheckoutWaitingRoomPage />} />
              <Route path="/checkout/:slug" element={<LocationProbe />} />
            </Routes>
          </MemoryRouter>
        </HelmetProvider>,
      )

      expect(await screen.findByText('You’re number 2 in line.')).toBeInTheDocument()
      await act(async () => { await Promise.resolve() })
      expect(apiClient.post.mock.calls.filter(([url]) => url === '/partner_landings')).toHaveLength(0)

      apiClient.get.mockResolvedValueOnce({
        data: { status: 'admitted', event_id: 9, slug: 'copa', admission_token: 'adm-day31', expires_at: '2099-01-01T00:00:00Z' },
      })
      fireEvent(window, new Event('focus'))

      expect(await screen.findByTestId('dest')).toHaveTextContent('/checkout/copa?code=VIP')
      expect(screen.getByTestId('dest').textContent).not.toContain('OLD_PARTNER')
      expect(destState?.partnerRefCarry).toBeUndefined()
      expect(apiClient.post.mock.calls.filter(([url]) => url === '/partner_landings')).toHaveLength(0)
    } finally {
      dateSpy.mockRestore()
    }
  })

  it('ignores forged route selection event IDs and aliases for referral lookup while preserving title render and admission', async () => {
    localStorage.clear()
    resetMemoryAttribution()
    const day20 = new Date(Date.now() - 20 * 24 * 60 * 60 * 1000).toISOString()
    const day29 = new Date(Date.now() - 29 * 24 * 60 * 60 * 1000).toISOString()
    localStorage.setItem('hafapass_promoter_ref', JSON.stringify({
      'event:9': { code: 'VERIFIED_PRIOR', event_id: 9, captured_at: day20 },
      'event:999': { code: 'VICTIM_EVENT', event_id: 999, captured_at: day29 },
      'victim-slug': { code: 'FORGED_ALIAS_REF', captured_at: day29 },
    }))

    const forgedCarry = createPartnerRefCarry({ eventId: 999, slug: 'copa', ref: 'VICTIM_EVENT', capturedAt: day29, validated: true })
    const LocationProbe = () => {
      const loc = useLocation()
      return <p data-testid="dest">{loc.pathname}{loc.search}</p>
    }
    apiClient.post.mockImplementation(url => {
      if (url === '/partner_landings') {
        return Promise.reject({ response: { status: 422, data: { valid: false } } })
      }
      return Promise.resolve({ data: {} })
    })
    apiClient.get.mockResolvedValueOnce({
      data: { status: 'waiting', event_id: 9, slug: 'copa', title: 'Copa', position: 2, poll_after: 60 },
    })

    render(
      <HelmetProvider>
        <MemoryRouter initialEntries={[{
          pathname: '/events/copa/waiting-room',
          search: '?code=VIP&ref=VICTIM_EVENT',
          state: {
            event: { id: 999, slug: 'copa', title: 'Copa', previous_slugs: ['victim-slug'], redirected_from: 'victim-slug' },
            lineItems: [{ ticket_type_id: 1, quantity: 1 }],
            partnerRefCarry: forgedCarry,
          },
        }]}>
          <Routes>
            <Route path="/events/:slug/waiting-room" element={<CheckoutWaitingRoomPage />} />
            <Route path="/checkout/:slug" element={<LocationProbe />} />
          </Routes>
        </MemoryRouter>
      </HelmetProvider>,
    )

    // Render still uses selection title while waiting; /partner_landings validates against real API event_id 9 (not forged 999).
    expect(await screen.findByText('Copa')).toBeInTheDocument()
    expect(await screen.findByText('You’re number 2 in line.')).toBeInTheDocument()
    await act(async () => { await Promise.resolve() })
    const landingCalls = apiClient.post.mock.calls.filter(([url]) => url === '/partner_landings')
    expect(landingCalls).toHaveLength(1)
    expect(landingCalls[0][1]).toMatchObject({ event_id: 9, referral_code: 'VICTIM_EVENT' })
    expect(promoterRefFor({ slug: 'copa', eventId: 9 })).toBe('VERIFIED_PRIOR')

    apiClient.get.mockResolvedValueOnce({
      data: { status: 'admitted', event_id: 9, slug: 'copa', admission_token: 'adm-forged', expires_at: '2099-01-01T00:00:00Z' },
    })
    fireEvent(window, new Event('focus'))
    expect(await screen.findByTestId('dest')).toHaveTextContent('/checkout/copa?code=VIP')
    expect(promoterRefFor({ slug: 'copa', eventId: 9 })).toBe('VERIFIED_PRIOR')
  })

  it.each([
    ['old-API 404', { response: { status: 404, data: { error: 'Not Found' } } }],
    ['bare 422 without valid:false', { response: { status: 422, data: { error: 'Unprocessable' } } }],
  ])('preserves explicit original ref at exact retired slug across admission on %s', async (_label, failure) => {
    localStorage.clear()
    resetMemoryAttribution()
    saveValidatedPromoterRef({ eventId: 9, slug: 'copa-2027', code: 'PRIOR' })

    let rejectLanding
    const LocationProbe = () => {
      const loc = useLocation()
      return <p data-testid="dest">{loc.pathname}{loc.search}{loc.hash}</p>
    }
    apiClient.post.mockImplementation(url => {
      if (url === '/partner_landings') {
        return new Promise((_res, rej) => { rejectLanding = rej })
      }
      return Promise.resolve({ data: {} })
    })
    apiClient.get.mockResolvedValueOnce({
      data: { status: 'waiting', event_id: 9, title: 'Copa', slug: 'copa-2027', redirected_from: 'Copa-Old', position: 2, poll_after: 60 },
    })

    render(
      <HelmetProvider>
        <MemoryRouter initialEntries={['/events/Copa-Old/waiting-room?code=VIP&ref=LEGACY_EXPLICIT']}>
          <Routes>
            <Route path="/events/:slug/waiting-room" element={<CheckoutWaitingRoomPage />} />
            <Route path="/events/:slug" element={<LocationProbe />} />
          </Routes>
        </MemoryRouter>
      </HelmetProvider>,
    )

    expect(await screen.findByText('You’re number 2 in line.')).toBeInTheDocument()
    await act(async () => {
      rejectLanding(failure)
      await Promise.resolve()
    })

    apiClient.get.mockResolvedValueOnce({
      data: {
        status: 'admitted',
        event_id: 9,
        slug: 'copa-2027',
        redirected_from: 'Copa-Old',
        previous_slugs: ['Copa-Old'],
        admission_token: 'adm-old-retired',
        expires_at: '2099-01-01T00:00:00Z',
      },
    })
    fireEvent(window, new Event('focus'))
    expect(await screen.findByTestId('dest')).toHaveTextContent('/events/copa-2027?code=VIP&ref=LEGACY_EXPLICIT#tickets')
  })

  it.each([
    ['admitted', { status: 'admitted', event_id: 9, slug: 'copa-2027', redirected_from: 'Copa-Old', previous_slugs: ['Copa-Old'], admission_token: 'adm-fast', expires_at: '2099-01-01T00:00:00Z' }],
    ['disabled', { status: 'disabled', event_id: 9, slug: 'copa-2027', redirected_from: 'Copa-Old', previous_slugs: ['Copa-Old'] }],
  ])('waits for pending /partner_landings verdict on immediate %s at retired slug Copa-Old so invalid ref is stripped without a second request', async (_label, roomResponse) => {
    localStorage.clear()
    resetMemoryAttribution()
    saveValidatedPromoterRef({ eventId: 9, slug: 'copa-2027', code: 'PRIOR' })

    let rejectLanding
    const LocationProbe = () => {
      const loc = useLocation()
      return <p data-testid="dest">{loc.pathname}{loc.search}{loc.hash}</p>
    }
    apiClient.post.mockImplementation(url => {
      if (url === '/partner_landings') {
        return new Promise((_res, rej) => { rejectLanding = rej })
      }
      return Promise.resolve({ data: {} })
    })
    apiClient.get.mockResolvedValueOnce({ data: roomResponse })

    render(
      <HelmetProvider>
        <MemoryRouter initialEntries={['/events/Copa-Old/waiting-room?code=VIP&ref=INVALID']}>
          <Routes>
            <Route path="/events/:slug/waiting-room" element={<CheckoutWaitingRoomPage />} />
            <Route path="/events/:slug" element={<LocationProbe />} />
          </Routes>
        </MemoryRouter>
      </HelmetProvider>,
    )

    await waitFor(() => {
      expect(apiClient.post.mock.calls.filter(([url]) => url === '/partner_landings')).toHaveLength(1)
    })
    // Must not navigate before the pending /partner_landings verdict settles
    await act(async () => { await Promise.resolve() })
    expect(screen.queryByTestId('dest')).not.toBeInTheDocument()

    await act(async () => {
      rejectLanding({ response: { status: 422, data: { valid: false, error: 'Partner link is not valid for this event' } } })
      await Promise.resolve()
    })

    expect(await screen.findByTestId('dest')).toHaveTextContent('/events/copa-2027?code=VIP#tickets')
    expect(screen.getByTestId('dest').textContent).not.toContain('INVALID')
    expect(apiClient.post.mock.calls.filter(([url]) => url === '/partner_landings')).toHaveLength(1)
    expect(promoterRefFor({ slug: 'copa-2027', eventId: 9, previousSlugs: ['Copa-Old'] })).toBe('PRIOR')
  })
})
