import { render, screen } from '@testing-library/react'
import { MemoryRouter } from 'react-router-dom'
import { afterEach, beforeEach, expect, it, vi } from 'vitest'
import apiClient from '../api/client'
import { resetSupportContactForTests } from '../utils/supportContact'
import Footer from './PublicFooter'
import { guamPhotos } from '../config/photoCredits'
vi.mock('../config/photoCredits', () => ({ guamPhotos: {} }))

vi.mock('../api/client', () => ({ default: { get: vi.fn() } }))
beforeEach(() => {
  window.localStorage.clear()
  resetSupportContactForTests()
  apiClient.get.mockRejectedValue(new Error('offline'))
})
afterEach(() => {
  vi.unstubAllEnvs()
  for (const key of Object.keys(guamPhotos)) delete guamPhotos[key]
})

it('routes the footer contact to the configured receiving mailbox', () => {
  vi.stubEnv('VITE_SUPPORT_EMAIL', 'operator@example.test')
  render(<MemoryRouter><Footer /></MemoryRouter>)
  expect(screen.getByRole('link', { name: "Contact support" })).toHaveAttribute('href', 'mailto:operator@example.test?subject=H%C3%A5faPass%20Support')
})

it('offers ticket recovery and support instead of unrelated social homepages', () => {
  render(<MemoryRouter><Footer /></MemoryRouter>)
  expect(screen.getByRole('link', { name: "Find my tickets" })).toHaveAttribute('href', '/orders/recover')
  expect(screen.getByRole('link', { name: "Contact support" }).getAttribute('href')).toMatch(/^(?:mailto:|\/orders\/recover$)/)
  for (const name of ['Instagram', 'Facebook', 'X']) {
    expect(screen.queryByRole('link', { name })).not.toBeInTheDocument()
  }
})

it('uses the admin-managed support contact and offers a call link when a phone is set', async () => {
  vi.stubEnv('VITE_SUPPORT_EMAIL', '')
  apiClient.get.mockResolvedValue({ data: { support_email: 'help@example.test', support_phone: '671-555-0100' } })
  render(<MemoryRouter><Footer /></MemoryRouter>)

  expect(await screen.findByRole('link', { name: 'Call 671-555-0100' })).toHaveAttribute('href', 'tel:6715550100')
  expect(screen.getByRole('link', { name: "Contact support" })).toHaveAttribute('href', 'mailto:help@example.test?subject=H%C3%A5faPass%20Support')
})

it('sends people to in-app ticket help instead of a broken mailto when no contact is configured', () => {
  vi.stubEnv('VITE_SUPPORT_EMAIL', '')
  render(<MemoryRouter><Footer /></MemoryRouter>)
  expect(screen.getByRole('link', { name: "Contact support" })).toHaveAttribute('href', '/orders/recover')
  expect(screen.queryByRole('link', { name: /^Call / })).not.toBeInTheDocument()
})

it('points organizers to the host landing page with pricing', () => {
  render(<MemoryRouter><Footer /></MemoryRouter>)
  expect(screen.getByRole('link', { name: "Host an event" })).toHaveAttribute('href', '/host')
  screen.getAllByRole('link', { name: 'Organizer Agreement' }).forEach(link => expect(link).toHaveAttribute('href', '/policies/organizer-agreement'))
})


it('keeps buyer and policy links without credit links when no photos are configured', () => {
  render(<MemoryRouter><Footer /></MemoryRouter>)
  for (const path of ['/events', '/host', '/orders/recover', '/policies/privacy', '/policies/buyer-terms', '/policies/refunds', '/policies/organizer-agreement', '/policies/accessibility', '/policies/cookies']) {
    expect(document.querySelector(`footer a[href="${path}"]`)).not.toBeNull()
  }
  expect(document.querySelector('.ft-credits a')).not.toBeInTheDocument()
})

it('shows source, author and license when a credited photo is configured', () => {
  guamPhotos.qa = { file: 'qa-photo', title: 'QA photo source', author: 'QA photographer', license: 'QA photo license', sourceUrl: 'https://example.test/photo', licenseUrl: 'https://example.test/license' }
  render(<MemoryRouter><Footer /></MemoryRouter>)
  expect(screen.getByText(/^Photos show Guam, not HåfaPass events\./)).toBeInTheDocument()
  expect(screen.getByRole('link', { name: 'QA photo source (opens in a new tab)' })).toHaveAttribute('href', guamPhotos.qa.sourceUrl)
  expect(screen.getByRole('link', { name: 'QA photo license (opens in a new tab)' })).toHaveAttribute('href', guamPhotos.qa.licenseUrl)
  expect(screen.getByText(/QA photographer/)).toBeInTheDocument()
})

it('identifies the company destination and avoids a duplicate contact entry', () => {
  render(<MemoryRouter><Footer /></MemoryRouter>)
  expect(screen.getByRole('link', { name: 'Shimizu Technology (opens in a new tab)' })).toHaveAttribute('href', 'https://shimizu-technology.com')
  expect(screen.getAllByRole('link', { name: 'Contact support' })).toHaveLength(1)
  expect(screen.queryByRole('link', { name: 'Contact', exact: true })).not.toBeInTheDocument()
})
