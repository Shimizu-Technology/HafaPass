import { act, fireEvent, render, screen } from '@testing-library/react'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { HelmetProvider } from 'react-helmet-async'
import { MemoryRouter, Route, Routes } from 'react-router-dom'
import apiClient from '../api/client'
import CheckoutWaitingRoomPage from './CheckoutWaitingRoomPage'
import { clearWaitingRoomBestPosition } from '../utils/checkoutWaitingRoom'

vi.mock('../api/client', () => ({ default: { get: vi.fn(), post: vi.fn() } }))

const waiting = position => ({ data: { status: 'waiting', title: 'Copa', position, poll_after: 15 } })

function openRoom() {
  return render(<HelmetProvider><MemoryRouter initialEntries={['/events/copa/waiting-room']}>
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

  it('disables Try again with a live countdown during a Retry-After window and retries when it ends', async () => {
    vi.useFakeTimers()
    apiClient.get
      .mockRejectedValueOnce({ response: { status: 503, headers: { 'retry-after': '8' }, data: { code: 'checkout_busy' } } })
      .mockResolvedValueOnce(waiting(6))
    openRoom()

    await act(async () => { await Promise.resolve() })
    const button = screen.getByRole('button', { name: 'Try again' })
    expect(button).toBeDisabled()
    expect(screen.getByText('Please wait 8 seconds before trying again. We’ll retry automatically when the wait ends.')).toBeInTheDocument()
    expect(button).toHaveAccessibleDescription('Please wait 8 seconds before trying again. We’ll retry automatically when the wait ends.')

    // Clicking while disabled does not fire a poll.
    fireEvent.click(button)
    expect(apiClient.get).toHaveBeenCalledTimes(1)

    // Countdown ticks down every second.
    await act(async () => { await vi.advanceTimersByTimeAsync(3_000) })
    expect(screen.getByText('Please wait 5 seconds before trying again. We’ll retry automatically when the wait ends.')).toBeInTheDocument()
    expect(button).toBeDisabled()

    // When Retry-After finishes, automatic retry succeeds and clears the cooldown.
    await act(async () => { await vi.advanceTimersByTimeAsync(5_000) })
    expect(apiClient.get).toHaveBeenCalledTimes(2)
    expect(screen.getByRole('status')).toHaveTextContent('You’re number 6 in line.')
    expect(screen.queryByText(/Please wait .* before trying again/)).not.toBeInTheDocument()
  })

  it('disables Rejoin the line with a countdown when rejoin hits a Retry-After window', async () => {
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
    expect(button).toBeEnabled()

    fireEvent.click(button)
    await act(async () => { await Promise.resolve() })

    expect(screen.getByRole('alert')).toHaveTextContent('Too many people are connecting from your network')
    expect(screen.getByRole('button', { name: 'Rejoin the line' })).toBeDisabled()
    expect(screen.getByText('Please wait 6 seconds before trying again. We’ll retry automatically when the wait ends.')).toBeInTheDocument()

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
