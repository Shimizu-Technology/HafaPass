import { fireEvent, render, screen } from '@testing-library/react'
import { HelmetProvider } from 'react-helmet-async'
import { MemoryRouter, Route, Routes } from 'react-router-dom'
import { describe, expect, it, vi } from 'vitest'
import App from '../App'
import { APP_ROUTES } from '../appRoutes'
import Layout from './Layout'
import NoTranslate from './NoTranslate'
import TransferTicketDialog from './TransferTicketDialog'
import PendingTransfer from './PendingTransfer'
import SignInPage from '../pages/SignInPage'
import SignUpPage from '../pages/SignUpPage'
import OrderRecoveryPage from '../pages/OrderRecoveryPage'
import PrivacyRequestsPage, { GuestPrivacyRequestsPage } from '../pages/PrivacyRequestsPage'
import { isPrivateBuyerPath, PRIVATE_BUYER_ROUTE_PATTERNS } from '../utils/routeTitle'
import { isWorkspacePath } from '../utils/workspacePath'

vi.mock('./Navbar', () => ({
  default: () => (
    <header>
      <nav aria-label="Navbar stub">Public nav</nav>
      <NoTranslate as="span" className="inline-flex">
        <button type="button" aria-label="Open user menu">Account</button>
      </NoTranslate>
    </header>
  ),
}))
vi.mock('./Footer', () => ({
  default: () => <footer>Marketing footer</footer>,
  WorkspaceFooter: () => <footer>Workspace footer</footer>,
}))
vi.mock('./EnvironmentBanner', () => ({ default: () => null }))
vi.mock('../pages/HomePage', () => ({ default: () => <h1>Home discovery</h1> }))
vi.mock('../api/client', async original => ({
  ...await original(),
  default: { get: vi.fn(), post: vi.fn(), delete: vi.fn() },
}))
vi.mock('@clerk/clerk-react', () => ({
  useAuth: () => ({ isLoaded: true, isSignedIn: false }),
  SignIn: () => <div data-testid="clerk-sign-in">Clerk SignIn</div>,
  SignUp: () => <div data-testid="clerk-sign-up">Clerk SignUp</div>,
  SignedIn: ({ children }) => children,
  UserButton: () => <button type="button">Account options</button>,
}))

function samplePathForPattern(pattern) {
  return pattern
    .replace('/*', '/factor-one')
    .replace(':slug', 'island-night')
    .replace(':id', '42')
    .replace(':credential', 'private-credential-123')
    .replace(':token', 'token-123')
    .replace(':orderId', '42')
    .replace(':code', 'abc123')
    .replace(':policy', 'buyer-terms')
}

function mountLayoutForPath(path) {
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

function mountApp(path) {
  return render(
    <HelmetProvider>
      <MemoryRouter initialEntries={[path]}>
        <App />
      </MemoryRouter>
    </HelmetProvider>,
  )
}

describe('private buyer surface notranslate protection vs public discovery', () => {
  const publicAndFallbackAppPatterns = [
    '/',
    '/events',
    '/events/:slug',
    '/events/:slug/preview',
    '/discover',
    '/collections/:slug',
    '/venues/:slug',
    '/organizers/:slug',
    '/host',
    '/pricing',
    '/go/:code',
    '/refer/:code',
    '/partner-stats',
    '/policies/:policy',
    '*',
  ]

  it('keeps App route config and the single private buyer inventory strictly in sync', () => {
    const appRoutePaths = APP_ROUTES.map(route => route.path)

    for (const pattern of PRIVATE_BUYER_ROUTE_PATTERNS) {
      const route = APP_ROUTES.find(entry => entry.path === pattern)
      expect(route, `Expected App route config to include private route ${pattern}`).toBeDefined()
      expect(route.noTranslate).toBe(true)
      expect(route.element.type).toBe(NoTranslate)
    }

    const nonWorkspaceAppRoutes = APP_ROUTES.filter(route => !isWorkspacePath(samplePathForPattern(route.path)))
    const expectedNonWorkspace = new Set([...PRIVATE_BUYER_ROUTE_PATTERNS, ...publicAndFallbackAppPatterns])

    for (const route of nonWorkspaceAppRoutes) {
      expect(
        expectedNonWorkspace.has(route.path),
        `Unclassified non-workspace route in App config: ${route.path}`,
      ).toBe(true)

      if (publicAndFallbackAppPatterns.includes(route.path)) {
        expect(route.noTranslate).toBe(false)
        expect(route.element.type).not.toBe(NoTranslate)
      }
    }

    expect(new Set(appRoutePaths).size).toBe(appRoutePaths.length)
  })

  it.each([
    ...PRIVATE_BUYER_ROUTE_PATTERNS.map(samplePathForPattern),
    '/sign-in',
    '/sign-up',
  ])('protects private buyer route %s with translate="no" and notranslate', path => {
    expect(isPrivateBuyerPath(path)).toBe(true)
    mountLayoutForPath(path)
    const main = screen.getByRole('main')
    expect(main).toHaveAttribute('translate', 'no')
    expect(main).toHaveClass('notranslate')
  })

  it.each(
    publicAndFallbackAppPatterns.filter(pattern => pattern !== '*').map(samplePathForPattern),
  )('retains browser auto-translation on public discovery route %s', path => {
    expect(isPrivateBuyerPath(path)).toBe(false)
    mountLayoutForPath(path)
    const main = screen.getByRole('main')
    expect(main).not.toHaveAttribute('translate', 'no')
    expect(main).not.toHaveClass('notranslate')
  })

  it('mounts actual App routes with notranslate on private routes and open translation on public discovery', async () => {
    const { unmount: unmountHome } = mountApp('/')
    const publicMain = screen.getByRole('main')
    expect(publicMain).not.toHaveAttribute('translate', 'no')
    expect(publicMain).not.toHaveClass('notranslate')
    const header = screen.getByRole('banner')
    expect(header).not.toHaveAttribute('translate', 'no')
    expect(header).not.toHaveClass('notranslate')
    expect(screen.getByRole('button', { name: 'Open user menu' }).closest('[translate="no"].notranslate')).toBeTruthy()
    unmountHome()

    for (const privatePath of ['/orders/recover', '/sign-in', '/sign-up']) {
      const { unmount } = mountApp(privatePath)
      const main = await screen.findByRole('main')
      expect(main).toHaveAttribute('translate', 'no')
      expect(main).toHaveClass('notranslate')
      unmount()
    }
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
