import { fireEvent, render, screen } from '@testing-library/react'
import { beforeEach, describe, expect, it, vi } from 'vitest'
import { HelmetProvider } from 'react-helmet-async'
import { MemoryRouter, Route, Routes } from 'react-router-dom'
import apiClient from '../api/client'
import CheckoutWaitingRoomPage from './CheckoutWaitingRoomPage'

vi.mock('../api/client', () => ({ default: { get: vi.fn(), post: vi.fn() } }))

const waiting = position => ({ data: { status: 'waiting', title: 'Copa', position, poll_after: 15 } })

function openRoom() {
  render(<HelmetProvider><MemoryRouter initialEntries={['/events/copa/waiting-room']}>
    <Routes>
      <Route path="/events/:slug/waiting-room" element={<CheckoutWaitingRoomPage />} />
      <Route path="/events/:slug" element={<p>Event tickets</p>} />
    </Routes>
  </MemoryRouter></HelmetProvider>)
}

describe('CheckoutWaitingRoomPage', () => {
  beforeEach(() => vi.resetAllMocks())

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

    for (const [target, event] of [[document, 'visibilitychange'], [window, 'pageshow'], [window, 'focus']]) {
      const position = apiClient.get.mock.calls.length
      apiClient.get.mockResolvedValueOnce(waiting(position))
      fireEvent(target, new Event(event))
      expect(await screen.findByText(`You’re number ${position} in line.`)).toBeInTheDocument()
    }
    expect(apiClient.get).toHaveBeenCalledTimes(4)
    expect(apiClient.post).not.toHaveBeenCalled()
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

  it('shows a specific message for a shared network limit', async () => {
    apiClient.get.mockRejectedValueOnce({ response: {
      status: 429, headers: { 'retry-after': '60' }, data: { code: 'waiting_room_network_limit' },
    } })
    openRoom()

    expect(await screen.findByRole('alert')).toHaveTextContent('Too many people are connecting from your network')
    fireEvent(window, new Event('focus'))
    expect(apiClient.get).toHaveBeenCalledTimes(1)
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
