import { beforeEach, describe, expect, it, vi } from 'vitest'
import { render, screen } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { MemoryRouter } from 'react-router-dom'
import OrderRecoveryPage from './OrderRecoveryPage'
import apiClient from '../api/client'

vi.mock('../api/client', async original => ({
  ...await original(),
  default: { post: vi.fn() },
}))
vi.mock('../components/SEO', () => ({ default: () => null }))

describe('OrderRecoveryPage', () => {
  beforeEach(() => {
    vi.clearAllMocks()
    apiClient.post.mockResolvedValue({ data: { message: 'Accepted' } })
  })

  it('allows recovery with email alone without requiring an order reference', async () => {
    render(<MemoryRouter><OrderRecoveryPage /></MemoryRouter>)

    await userEvent.type(screen.getByLabelText('Email address'), 'guest@example.com')
    await userEvent.click(screen.getByRole('button', { name: 'Email secure links' }))

    expect(await screen.findByRole('heading', { name: 'Check your email' })).toBeInTheDocument()
    expect(apiClient.post).toHaveBeenCalledWith('/order_lookup', { buyer_email: 'guest@example.com' })
  })

  it('sends the optional order reference when provided', async () => {
    render(<MemoryRouter><OrderRecoveryPage /></MemoryRouter>)

    await userEvent.type(screen.getByLabelText('Email address'), 'guest@example.com')
    await userEvent.type(screen.getByLabelText('Order reference (optional)'), 'HP-AB12CD34')
    await userEvent.click(screen.getByRole('button', { name: 'Email secure links' }))

    expect(await screen.findByRole('heading', { name: 'Check your email' })).toBeInTheDocument()
    expect(apiClient.post).toHaveBeenCalledWith('/order_lookup', {
      buyer_email: 'guest@example.com',
      reference: 'HP-AB12CD34',
    })
  })

  it('shows a rate-limit message on 429', async () => {
    apiClient.post.mockRejectedValue({ response: { status: 429 } })
    render(<MemoryRouter><OrderRecoveryPage /></MemoryRouter>)

    await userEvent.type(screen.getByLabelText('Email address'), 'guest@example.com')
    await userEvent.click(screen.getByRole('button', { name: 'Email secure links' }))

    expect(await screen.findByRole('alert')).toHaveTextContent('Please wait before requesting another access link.')
  })

  it('explains the 100-order cap, older-order reference recovery, and two-minute cooldown', async () => {
    render(<MemoryRouter><OrderRecoveryPage /></MemoryRouter>)

    expect(screen.getByText(/your most recent guest orders \(up to 100\)/i)).toBeInTheDocument()
    expect(screen.getByText(/enter an order reference to recover an older order/i)).toBeInTheDocument()
    expect(screen.getByText(/wait at least two minutes between requests/i)).toBeInTheDocument()

    await userEvent.type(screen.getByLabelText('Email address'), 'guest@example.com')
    await userEvent.click(screen.getByRole('button', { name: 'Email secure links' }))

    expect(await screen.findByRole('heading', { name: 'Check your email' })).toBeInTheDocument()
    expect(screen.getByText(/wait at least two minutes before requesting links for another order/i)).toBeInTheDocument()
  })
})
