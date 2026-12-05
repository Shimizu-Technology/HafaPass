import { act, fireEvent, render, screen } from '@testing-library/react'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { HelmetProvider } from 'react-helmet-async'
import { MemoryRouter, Route, Routes } from 'react-router-dom'
import apiClient from '../api/client'
import CheckoutWaitingRoomPage from './CheckoutWaitingRoomPage'
import { clearWaitingRoomBestPosition } from '../utils/checkoutWaitingRoom'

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
    apiClient.post.mockRejectedValueOnce({ response: { status: 422, data: { code: 'ticket_selection_unavailable' } } })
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
      headers: expect.objectContaining({ 'X-Checkout-Code': 'FAMILY', 'X-Waitlist-Offer-Token': 'saved-offer' }),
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
})
