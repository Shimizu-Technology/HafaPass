import { fireEvent, render, screen } from '@testing-library/react'
import { HelmetProvider } from 'react-helmet-async'
import { MemoryRouter, Route, Routes } from 'react-router-dom'
import { describe, expect, it, vi } from 'vitest'
import Layout from './Layout'
import TransferTicketDialog from './TransferTicketDialog'
import PendingTransfer from './PendingTransfer'
import SignInPage from '../pages/SignInPage'
import SignUpPage from '../pages/SignUpPage'
import OrderRecoveryPage from '../pages/OrderRecoveryPage'
import PrivacyRequestsPage, { GuestPrivacyRequestsPage } from '../pages/PrivacyRequestsPage'
import { isPrivateBuyerPath } from '../utils/routeTitle'

vi.mock('./Navbar', () => ({ default: () => <nav aria-label="Navbar stub" /> }))
vi.mock('./Footer', () => ({
  default: () => <footer>Marketing footer</footer>,
  WorkspaceFooter: () => <footer>Workspace footer</footer>,
}))
vi.mock('./EnvironmentBanner', () => ({ default: () => null }))
vi.mock('../api/client', async original => ({
  ...await original(),
  default: { get: vi.fn(), post: vi.fn(), delete: vi.fn() },
}))
vi.mock('@clerk/clerk-react', () => ({
  useAuth: () => ({ isLoaded: true, isSignedIn: false }),
  SignIn: () => <div data-testid="clerk-sign-in">Clerk SignIn</div>,
  SignUp: () => <div data-testid="clerk-sign-up">Clerk SignUp</div>,
}))

function mountRoute(path) {
  return render(
    <HelmetProvider>
      <MemoryRouter initialEntries={[path]}>
        <Routes>
          <Route element={<Layout />}>
            <Route path="*" element={<h1>Route content</h1>} />
          </Route>
        </Routes>
      </MemoryRouter>
    </HelmetProvider>,
  )
}

describe('private buyer surface notranslate protection vs public discovery', () => {
  const privateBuyerRoutes = [
    '/checkout/island-night',
    '/events/island-night/waiting-room',
    '/door-payment',
    '/orders/42/confirmation',
    '/orders/recover',
    '/tickets/private-credential-123',
    '/my-tickets',
    '/ticket-transfers/accept',
    '/waivers/sign',
    '/privacy',
    '/account/settings',
    '/privacy/guest/42',
    '/saved',
    '/email-preferences/token-123',
    '/email-confirm/token-123',
    '/unsubscribe/token-123',
    '/sign-in',
    '/sign-in/factor-one',
    '/sign-up',
    '/sign-up/verify-email-address',
  ]

  const publicDiscoveryRoutes = [
    '/',
    '/events',
    '/events/island-night',
    '/events/island-night/preview',
    '/discover',
    '/collections/weekend',
    '/venues/tumon-bay',
    '/organizers/guam-live',
    '/host',
    '/policies/buyer-terms',
  ]

  it.each(privateBuyerRoutes)('protects private buyer route %s with translate="no" and notranslate', path => {
    expect(isPrivateBuyerPath(path)).toBe(true)
    mountRoute(path)
    const main = screen.getByRole('main')
    expect(main).toHaveAttribute('translate', 'no')
    expect(main).toHaveClass('notranslate')
  })

  it.each(publicDiscoveryRoutes)('retains browser auto-translation on public discovery route %s', path => {
    expect(isPrivateBuyerPath(path)).toBe(false)
    mountRoute(path)
    const main = screen.getByRole('main')
    expect(main).not.toHaveAttribute('translate', 'no')
    expect(main).not.toHaveClass('notranslate')
  })

  it('marks standalone private buyer pages and portaled transfer dialogs with translate="no" and notranslate', () => {
    const pages = [
      <SignInPage key="sign-in" />,
      <SignUpPage key="sign-up" />,
      <OrderRecoveryPage key="recovery" />,
      <PrivacyRequestsPage key="privacy" />,
      <GuestPrivacyRequestsPage key="guest-privacy" />,
    ]

    for (const element of pages) {
      const { container, unmount } = render(
        <HelmetProvider>
          <MemoryRouter initialEntries={['/privacy/guest/42']}>
            <Routes>
              <Route path="*" element={element} />
            </Routes>
          </MemoryRouter>
        </HelmetProvider>,
      )
      expect(container.querySelector('[translate="no"].notranslate')).toBeTruthy()
      unmount()
    }

    const { container: dialogContainer, unmount: unmountTransfer } = render(
      <TransferTicketDialog ticketLabel="GA Ticket" onSend={vi.fn()} onClose={vi.fn()} />,
    )
    expect(dialogContainer.querySelector('[translate="no"].notranslate')).toBeTruthy()
    unmountTransfer()

    const { unmount: unmountPending } = render(
      <PendingTransfer transfer={{ id: 7, recipient_email: 'friend@example.invalid', expires_at: '2030-01-01T08:00:00Z' }} onCancel={vi.fn()} portalDialog />,
    )
    fireEvent.click(screen.getByRole('button', { name: 'Cancel transfer' }))
    const portaledDialog = screen.getByRole('dialog')
    expect(portaledDialog.closest('[translate="no"].notranslate')).toBeTruthy()
    unmountPending()
  })
})
