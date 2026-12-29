import { afterEach, describe, expect, it, vi } from 'vitest'
import { render, screen } from '@testing-library/react'
import { MemoryRouter, Route, Routes, useLocation } from 'react-router-dom'
import { capturePostHogPageView, initPostHog, resetPostHogStateForTests } from '../utils/posthog'

const clerkPropsSpy = vi.fn()

vi.mock('@clerk/clerk-react', () => ({
  useAuth: () => ({ isLoaded: true, isSignedIn: false }),
  SignIn: props => { clerkPropsSpy('SignIn', props); return <div data-testid="clerk-sign-in">sign in page</div> },
  SignUp: props => { clerkPropsSpy('SignUp', props); return <div data-testid="clerk-sign-up">sign up page</div> },
}))

async function renderAt(path, { demo, clerkKey = '' } = {}) {
  vi.resetModules()
  vi.stubEnv('VITE_HAFAPASS_DEMO_DATA', demo ? '1' : '')
  vi.stubEnv('VITE_CLERK_PUBLISHABLE_KEY', clerkKey)
  const { default: ProtectedRoute } = await import('./ProtectedRoute')
  render(<MemoryRouter initialEntries={[path]}><Routes>
    <Route path="/sign-in/*" element={<p>sign in page</p>} />
    <Route path="*" element={<ProtectedRoute><p>private page</p></ProtectedRoute>} />
  </Routes></MemoryRouter>)
}

describe('ProtectedRoute', () => {
  afterEach(() => {
    vi.unstubAllEnvs()
    vi.resetModules()
    vi.clearAllMocks()
    window.sessionStorage.clear()
    resetPostHogStateForTests()
  })

  it('demo mode opens staff routes with the demo identity', async () => {
    await renderAt('/dashboard/finances', { demo: true })
    expect(await screen.findByText('private page')).toBeInTheDocument()
  })

  it('demo mode keeps the sign-in-is-off notice on buyer account routes', async () => {
    await renderAt('/my-tickets', { demo: true })
    expect(await screen.findByText('Sign-in is off in this preview. These are sample tickets.')).toBeInTheDocument()
    expect(screen.queryByText('private page')).not.toBeInTheDocument()
  })

  it('flag off with Clerk configured still sends signed-out visitors to sign in, even on staff routes', async () => {
    await renderAt('/dashboard', { demo: false, clerkKey: 'pk_test_example' })
    expect(await screen.findByText('sign in page')).toBeInTheDocument()
    expect(screen.queryByText('private page')).not.toBeInTheDocument()
  })

  it('flag off without Clerk in development behaves as before', async () => {
    await renderAt('/dashboard', { demo: false })
    expect(await screen.findByText('private page')).toBeInTheDocument()
  })

  it.each([
    ['fragment /join#token=', '/scanner-invites/join#token='],
    ['trailing slash /join/#token=', '/scanner-invites/join/#token='],
    ['percent-encoded /jo%69n#token=', '/scanner-invites/jo%69n#token='],
    ['percent-encoded /%73canner-invites/%6Aoin/#token=', '/%73canner-invites/%6Aoin/#token='],
    ['percent-encoded /scanner%2Dinvites/join/#token=', '/scanner%2Dinvites/join/#token='],
    ['legacy query /join?token=', '/scanner-invites/join?token='],
    ['legacy trailing slash /join/?token=', '/scanner-invites/join/?token='],
    ['legacy percent-encoded /jo%69n?token=', '/scanner-invites/jo%69n?token='],
  ])('keeps volunteer scanner invite tokens out of sign-in, sign-up, and captured PostHog events (%s)', async (_label, prefix) => {
    vi.resetModules()
    vi.stubEnv('VITE_HAFAPASS_DEMO_DATA', '')
    vi.stubEnv('VITE_CLERK_PUBLISHABLE_KEY', 'pk_test_example')

    const { HelmetProvider } = await import('react-helmet-async')
    const { default: ProtectedRoute } = await import('./ProtectedRoute')
    const { default: SignInPage } = await import('../pages/SignInPage')
    const { default: SignUpPage } = await import('../pages/SignUpPage')

    const mockPostHog = { init: vi.fn(), capture: vi.fn() }
    initPostHog({ PROD: true, VITE_PUBLIC_POSTHOG_KEY: 'phc_RealProductionKey123' }, mockPostHog)

    const secretToken = 'volunteer-raw-bearer-token-999999'
    const observedLocations = []
    function PageViewSpy() {
      const location = useLocation()
      observedLocations.push(`${location.pathname}${location.search}${location.hash}`)
      capturePostHogPageView(location, mockPostHog)
      return null
    }

    const { unmount } = render(
      <HelmetProvider>
        <MemoryRouter initialEntries={[`${prefix}${secretToken}`]}>
          <PageViewSpy />
          <Routes>
            <Route path="/scanner-invites/join" element={<ProtectedRoute><p>join page</p></ProtectedRoute>} />
            <Route path="/sign-in/*" element={<SignInPage />} />
            <Route path="/sign-up/*" element={<SignUpPage />} />
          </Routes>
        </MemoryRouter>
      </HelmetProvider>,
    )

    expect(await screen.findByTestId('clerk-sign-in')).toBeInTheDocument()
    const signInCall = clerkPropsSpy.mock.calls.find(([name]) => name === 'SignIn')
    expect(signInCall).toBeTruthy()
    const signInProps = signInCall[1]
    expect(signInProps.signUpUrl).not.toContain(secretToken)
    expect(signInProps.forceRedirectUrl).not.toContain(secretToken)
    expect(signInProps.forceRedirectUrl).toMatch(/^\/scanner-invites\/join\?intent=/)
    unmount()

    // Now follow signUpUrl into SignUpPage and verify sign-up also never carries the token
    render(
      <HelmetProvider>
        <MemoryRouter initialEntries={[signInProps.signUpUrl]}>
          <PageViewSpy />
          <Routes>
            <Route path="/sign-up/*" element={<SignUpPage />} />
          </Routes>
        </MemoryRouter>
      </HelmetProvider>,
    )
    expect(await screen.findByTestId('clerk-sign-up')).toBeInTheDocument()
    const signUpCall = clerkPropsSpy.mock.calls.find(([name]) => name === 'SignUp')
    expect(signUpCall).toBeTruthy()
    expect(signUpCall[1].signInUrl).not.toContain(secretToken)
    expect(signUpCall[1].forceRedirectUrl).not.toContain(secretToken)

    // No sign-in/sign-up URL or captured PostHog event ever contains the raw token or returnTo
    expect(observedLocations.filter(loc => loc.startsWith('/sign-')).join(' ')).not.toContain(secretToken)
    const capturedPayload = JSON.stringify(mockPostHog.capture.mock.calls)
    expect(capturedPayload).not.toContain(secretToken)
    expect(capturedPayload).not.toContain('returnTo')
  })
})
