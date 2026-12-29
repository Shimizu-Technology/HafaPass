import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { render, screen, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { Link, MemoryRouter, Navigate, Route, Routes, useNavigate } from 'react-router-dom'

const auth = vi.hoisted(() => ({ isLoaded: true, isSignedIn: false }))
// Shared across module resets so each fresh HostPage import sees the same mock.
const apiClient = vi.hoisted(() => ({ get: vi.fn() }))
vi.mock('../api/client', () => ({ default: apiClient }))
vi.mock('../components/SEO', () => ({ default: () => null }))
vi.mock('@clerk/clerk-react', () => ({
  useAuth: () => auth,
  SignIn: function MockSignIn({ forceRedirectUrl }) {
    const navigate = useNavigate()
    return <div><h1>Sign in to continue</h1><button onClick={() => { auth.isSignedIn = true; navigate(forceRedirectUrl) }}>Complete sign in</button></div>
  },
  SignUp: function MockSignUp({ signInUrl, forceRedirectUrl }) {
    const navigate = useNavigate()
    if (auth.isSignedIn) return <Navigate to={forceRedirectUrl} replace />
    return <div><h1>Create an account</h1><Link to={signInUrl}>Use an existing account</Link>
      <button onClick={() => { auth.isSignedIn = true; navigate(forceRedirectUrl) }}>Complete signup</button></div>
  },
}))

// The fee fields the API sends today; the bearer and payout fields are optional.
const feeOnlyConfig = { service_fee_percent: '5.0', service_fee_flat_cents: 100 }
const platformConfig = { ...feeOnlyConfig, processing_fee_bearer: 'platform', payout_schedule_text: 'within 3 to 5 business days after your event' }
const organizerConfig = { ...feeOnlyConfig, processing_fee_bearer: 'organizer', payout_schedule_text: 'within 3 to 5 business days after your event' }

async function load({ clerkKey = 'pk_test_host_fixture' } = {}) {
  vi.resetModules()
  vi.stubEnv('VITE_CLERK_PUBLISHABLE_KEY', clerkKey)
  const [{ default: HostPage }, { default: ProtectedRoute }, { default: SignInPage }, { default: SignUpPage }] = await Promise.all([
    import('./HostPage'), import('../components/ProtectedRoute'), import('./SignInPage'), import('./SignUpPage'),
  ])
  return render(<MemoryRouter initialEntries={['/host']}><Routes>
    <Route path='/host' element={<HostPage />} />
    <Route path='/dashboard' element={<ProtectedRoute><h1>Create your organizer profile</h1></ProtectedRoute>} />
    <Route path='/sign-in' element={<SignInPage />} />
    <Route path='/sign-up' element={<SignUpPage />} />
  </Routes></MemoryRouter>)
}

const cancellation = 'If an event is cancelled, we automatically start eligible card refunds, including the service fee.'
const pricing = () => screen.getByRole('region', { name: 'You only pay when you sell.' })

beforeEach(() => {
  apiClient.get.mockReset()
  apiClient.get.mockResolvedValue({ data: feeOnlyConfig })
  Object.assign(auth, { isLoaded: true, isSignedIn: false })
  window.sessionStorage.clear()
})
afterEach(() => vi.unstubAllEnvs())

describe('host page pricing', () => {
  const user = () => userEvent.setup()
  const setOrder = async (price, quantity) => {
    const section = pricing()
    await user().clear(within(section).getByLabelText('Ticket price'))
    if (price) await user().type(within(section).getByLabelText('Ticket price'), price)
    await user().clear(within(section).getByLabelText('Tickets'))
    await user().type(within(section).getByLabelText('Tickets'), quantity)
  }
  const value = (card, label) => within(within(pricing()).getByRole('region', { name: card })).getByText(label).nextSibling

  it('keeps the full ticket price for the organizer when HåfaPass covers card processing', async () => {
    apiClient.get.mockResolvedValue({ data: platformConfig })
    await load()
    expect(await screen.findByTestId('host-fee-summary')).toHaveTextContent('5% + $1.00 per paid ticket')
    expect(apiClient.get).toHaveBeenCalledWith('/config')
    const section = pricing()
    expect(within(section).getByText('Card processing included')).toBeInTheDocument()
    expect(within(section).getByText(/Payouts are made by check on the schedule in your Organizer Agreement/)).toBeInTheDocument()
    expect(within(section).getByLabelText('Ticket price')).toHaveAttribute('inputmode', 'decimal')
    expect(within(section).getByText(/Card processing is included in the HåfaPass fee/)).toBeInTheDocument()

    // Default $25 x 1: fee $1.25 + $1.00.
    expect(value('Buyer pays the fee', 'Buyer pays for 1 ticket')).toHaveTextContent('$27.25')
    expect(value('Buyer pays the fee', 'You receive')).toHaveTextContent('$25.00')
    expect(value('You absorb the fee', 'You receive')).toHaveTextContent('$22.75')
    expect(within(section).getByRole('status')).toHaveTextContent('Buyer pays $27.25, you receive $25.00; if you absorb the fee, you receive $22.75.')
    expect(section.querySelector('[aria-live]')).toBeNull()

    await setOrder('40', '2')
    // 5% of $80 = $4.00 plus 2 x $1.00.
    expect(value('Buyer pays the fee', 'Buyer pays for 2 tickets')).toHaveTextContent('$86.00')
    expect(value('You absorb the fee', 'HåfaPass fee')).toHaveTextContent('$6.00')
    expect(value('You absorb the fee', 'You receive')).toHaveTextContent('$74.00')
    expect(screen.getByText(/HåfaPass charges 5% \+ \$1\.00 per paid ticket, with card processing included/)).toBeInTheDocument()
    expect(screen.queryByText(/Standard payout target|remaining reserve/)).not.toBeInTheDocument()
  })

  it.each([
    ['the organizer bears card processing', organizerConfig],
    ['the API does not say who bears card processing', feeOnlyConfig],
  ])('labels proceeds as before card processing when %s', async (_case, config) => {
    apiClient.get.mockResolvedValue({ data: config })
    await load()
    await screen.findByTestId('host-fee-summary')
    const section = pricing()
    expect(within(section).queryByText('Card processing included')).not.toBeInTheDocument()
    expect(within(section).queryAllByText('You receive')).toHaveLength(0)
    expect(value('Buyer pays the fee', 'You receive before card processing')).toHaveTextContent('$25.00')
    expect(value('You absorb the fee', 'You receive before card processing')).toHaveTextContent('$22.75')
    expect(within(section).getByText(/Card processing is deducted from your proceeds at settlement/)).toBeInTheDocument()
    expect(within(section).getByRole('status')).toHaveTextContent('if you absorb the fee, you receive $22.75, before card processing.')
    expect(screen.getByText(/HåfaPass charges 5% \+ \$1\.00 per paid ticket\. Card processing is deducted/)).toBeInTheDocument()
  })

  it('uses keyboard price picks with the loaded rate and preserves typed prices and product caveats', async () => {
    apiClient.get.mockResolvedValue({ data: { ...platformConfig, service_fee_percent: '6.0', service_fee_flat_cents: 175 } })
    await load()
    await screen.findByTestId('host-fee-summary')
    const picks = screen.getByRole('group', { name: 'Try a ticket price' })
    expect(within(picks).getByRole('button', { name: '$25', pressed: true })).toBeInTheDocument()
    expect(screen.queryByText('What it looks like for one ticket')).not.toBeInTheDocument()
    const higher = within(picks).getByRole('button', { name: '$59', pressed: false })
    higher.focus()
    await user().keyboard('{Enter}')
    expect(higher).toHaveAttribute('aria-pressed', 'true')
    expect(screen.getByLabelText('Ticket price')).toHaveValue('59')
    expect(value('Buyer pays the fee', 'Buyer pays for 1 ticket')).toHaveTextContent('$64.29')
    expect(value('You absorb the fee', 'You receive')).toHaveTextContent('$53.71')
    const lower = within(picks).getByRole('button', { name: '$10' })
    lower.focus()
    await user().keyboard(' ')
    expect(lower).toHaveAttribute('aria-pressed', 'true')
    expect(value('Buyer pays the fee', 'Buyer pays for 1 ticket')).toHaveTextContent('$12.35')
    await setOrder('25.00', '1')
    expect(within(picks).getByRole('button', { name: '$25', pressed: true })).toBeInTheDocument()
    expect(value('Buyer pays the fee', 'Buyer pays for 1 ticket')).toHaveTextContent('$28.25')
    await setOrder('12.50', '2')
    expect(within(picks).getAllByRole('button', { pressed: false })).toHaveLength(3)
    expect(value('Buyer pays the fee', 'Buyer pays for 2 tickets')).toHaveTextContent('$30.00')
    expect(screen.getByText(/only available through a private preview link/)).toBeInTheDocument()
    expect(screen.getByText(/Each device must be prepared online/)).toBeInTheDocument()
    expect(screen.getByText(/Prepare each phone online before the event/)).toBeVisible()
    expect(screen.getAllByText(/automatically start eligible card refunds, including the service fee/)).toHaveLength(2)
  })

  it('uses the agreement schedule when the fee config has no saved payout terms', async () => {
    apiClient.get.mockResolvedValue({ data: feeOnlyConfig })
    await load()
    await screen.findByTestId('host-fee-summary')
    expect(within(pricing()).getByText(/Payouts are made by check on the schedule in your Organizer Agreement/)).toBeInTheDocument()
    expect(screen.getByText(/Your dashboard shows a settlement statement/)).toBeInTheDocument()
  })

  it('shows the saved bank transfer schedule and reserve terms once the Copa terms take effect', async () => {
    apiClient.get.mockResolvedValue({ data: { ...platformConfig, organizer_payout_terms: 'bank_transfer_with_reserve', payout_schedule_text: 'within 2–3 business days after your event' } })
    await load()
    const timing = 'Standard payout target: bank transfer within 2–3 business days after your event.'
    expect(await within(pricing()).findByText(`${timing} ${cancellation}`)).toBeInTheDocument()
    const payoutQuestion = screen.getByText('When do I get paid?')
    await user().click(payoutQuestion)
    const answer = within(payoutQuestion.closest('details'))
    expect(answer.getByText(/hold about 10% of eligible proceeds.*reserve 30 days after your event/)).toBeVisible()
    expect(answer.getByRole('link', { name: /current Organizer Agreement/ })).toHaveAttribute('href', '/policies/organizer-agreement')
  })

  it('handles free tickets, a fee larger than the ticket and invalid prices', async () => {
    apiClient.get.mockResolvedValue({ data: platformConfig })
    await load()
    await screen.findByTestId('host-fee-summary')
    const section = pricing()
    await setOrder('0', '3')
    expect(within(section).getByText('Free tickets have no HåfaPass fee.')).toBeInTheDocument()
    expect(value('You absorb the fee', 'HåfaPass fee')).toHaveTextContent('$0.00')

    await setOrder('0.50', '1')
    // 5% of $0.50 rounds to $0.03 plus $1.00: absorbed proceeds floor at $0.00, like checkout.
    expect(value('You absorb the fee', 'HåfaPass fee')).toHaveTextContent('$1.03')
    expect(value('You absorb the fee', 'You receive')).toHaveTextContent('$0.00')
    expect(within(section).getByText(/the fee is more than the ticket price/)).toBeInTheDocument()

    await setOrder('12.345', '1')
    const price = within(section).getByLabelText('Ticket price')
    expect(price).toHaveAttribute('aria-invalid', 'true')
    expect(price).toHaveAccessibleDescription(/Enter a ticket price like 25 or 12.50/)
    expect(value('Buyer pays the fee', 'You receive')).toHaveTextContent('—')
    expect(within(section).getByRole('status')).toBeEmptyDOMElement()
  })

  it('shows a calm fallback without numbers when pricing is missing, then recovers on retry', async () => {
    apiClient.get.mockResolvedValueOnce({ data: { payment_mode: 'test' } }).mockResolvedValueOnce({ data: platformConfig })
    await load()
    expect(await screen.findByText('Current rates aren’t available right now')).toBeInTheDocument()
    const section = pricing()
    expect(within(section).queryByLabelText('Ticket price')).not.toBeInTheDocument()
    expect(within(section).queryByText(/\$\d/)).not.toBeInTheDocument()
    expect(within(section).queryByText(/\d%/)).not.toBeInTheDocument()
    expect(within(section).getByText('Free tickets are always free')).toBeInTheDocument()
    expect(screen.getByText(/Paid tickets carry a per-ticket HåfaPass fee\. There are no setup/)).toBeInTheDocument()
    await userEvent.setup().click(within(section).getByRole('button', { name: 'Try again' }))
    expect(await screen.findByTestId('host-fee-summary')).toHaveTextContent('5% + $1.00 per paid ticket')
  })

  it('keeps payout guidance neutral while config is loading', async () => {
    apiClient.get.mockReturnValue(new Promise(() => {}))
    await load()
    await userEvent.click(screen.getByText('When do I get paid?'))
    const faq = within(screen.getByText('When do I get paid?').closest('details'))
    expect(faq.getByText(/Payout method and timing are set in your Organizer Agreement/)).toBeVisible()
    expect(faq.getByRole('link', { name: /current Organizer Agreement/ })).toHaveAttribute('href', '/policies/organizer-agreement')
    expect(within(pricing()).getByText(`Payout method and timing are set in your Organizer Agreement. ${cancellation}`)).toBeVisible()
    expect(screen.queryByText(/Payouts are made by check|Standard payout target|remaining reserve/)).not.toBeInTheDocument()
  })

  it('keeps payout guidance neutral when the config request fails', async () => {
    apiClient.get.mockRejectedValue(new Error('Network unavailable'))
    await load()
    expect(await screen.findByText('Current rates aren’t available right now')).toBeInTheDocument()
    expect(screen.queryByTestId('host-fee-summary')).not.toBeInTheDocument()
    await userEvent.click(screen.getByText('When do I get paid?'))
    const faq = within(screen.getByText('When do I get paid?').closest('details'))
    expect(faq.getByText(/Payout method and timing are set in your Organizer Agreement/)).toBeVisible()
    expect(faq.getByRole('link', { name: /current Organizer Agreement/ })).toHaveAttribute('href', '/policies/organizer-agreement')
    expect(within(pricing()).getByText(`Payout method and timing are set in your Organizer Agreement. ${cancellation}`)).toBeVisible()
    expect(screen.queryByText(/Payouts are made by check|Standard payout target|remaining reserve/)).not.toBeInTheDocument()
  })
})

describe('host page calls to action', () => {
  it('sends guests through signup and lands them in organizer setup', async () => {
    await load()
    const [hero] = screen.getAllByRole('link', { name: /Start hosting/ })
    expect(hero).toHaveAttribute('href', '/sign-up?returnTo=%2Fdashboard')
    screen.getAllByRole('link', { name: 'Sign in' }).forEach(link => expect(link).toHaveAttribute('href', '/sign-in?returnTo=%2Fdashboard'))
    const user = userEvent.setup()
    await user.click(hero)
    expect(await screen.findByRole('heading', { name: 'Create an account' })).toBeInTheDocument()
    expect(screen.getByRole('link', { name: 'Use an existing account' })).toHaveAttribute('href', '/sign-in?returnTo=%2Fdashboard')
    await user.click(screen.getByRole('button', { name: 'Complete signup' }))
    expect(await screen.findByRole('heading', { name: 'Create your organizer profile' })).toBeInTheDocument()
  })

  it('returns an existing account to organizer setup after sign in', async () => {
    await load()
    const user = userEvent.setup()
    await user.click(screen.getAllByRole('link', { name: 'Sign in' })[1])
    await user.click(await screen.findByRole('button', { name: 'Complete sign in' }))
    expect(await screen.findByRole('heading', { name: 'Create your organizer profile' })).toBeInTheDocument()
  })

  it('takes signed-in organizers straight to the dashboard', async () => {
    auth.isSignedIn = true
    await load()
    const links = screen.getAllByRole('link', { name: /Go to your dashboard/ })
    expect(links).toHaveLength(2)
    links.forEach(link => expect(link).toHaveAttribute('href', '/dashboard'))
    expect(screen.queryByRole('link', { name: 'Sign in' })).not.toBeInTheDocument()
    await userEvent.setup().click(links[0])
    expect(await screen.findByRole('heading', { name: 'Create your organizer profile' })).toBeInTheDocument()
  })

  it('lets the protected dashboard decide while the account is still loading', async () => {
    auth.isLoaded = false
    await load()
    screen.getAllByRole('link', { name: /Start hosting/ }).forEach(link => expect(link).toHaveAttribute('href', '/dashboard'))
    expect(screen.queryByRole('link', { name: 'Sign in' })).not.toBeInTheDocument()
  })

  it('goes straight to the dashboard when sign-in is not configured locally', async () => {
    await load({ clerkKey: '' })
    screen.getAllByRole('link', { name: /Start hosting/ }).forEach(link => expect(link).toHaveAttribute('href', '/dashboard'))
  })
})

describe('door scanner demo', () => {
  const door = () => document.querySelector('.ho-door')
  const tryIt = () => within(door()).getByRole('group', { name: 'Two guests are at your door. Tap a ticket.' })

  it('admits a general ticket at once and shows the ticket type and guest', async () => {
    await load()
    await userEvent.click(within(tryIt()).getByRole('button', { name: 'Avery Lindqvist General admission' }))
    await within(door()).findByText('Admitted')
    expect(door()).toHaveTextContent('Admitted')
    expect(door()).toHaveTextContent('Avery Lindqvist')
    expect(door()).toHaveTextContent('Example · names are fictional')
  })

  it('holds an Under 5 ticket for an age check, admits or cancels, and cycles guests', async () => {
    await load()
    const user = userEvent.setup()
    await user.click(within(tryIt()).getByRole('button', { name: 'Calla Yorke Under 5' }))
    expect(screen.getByTestId('door-checked-count')).toHaveTextContent('188')
    expect(await within(door()).findByText('Verify before admitting')).toBeInTheDocument()
    expect(door()).toHaveTextContent('Check age')
    expect(door()).toHaveTextContent('Calla YorkeUnder 5')
    expect(door()).not.toHaveTextContent('Admitted')
    const confirm = within(door()).getByRole('button', { name: 'Admit' })
    expect(confirm).toBeEnabled()
    expect(within(door()).getByRole('button', { name: 'Cancel' })).toBeEnabled()
    // Big enough to press at a busy door.
    expect(confirm).toHaveClass('min-h-12')
    expect(within(door()).getByRole('button', { name: 'Cancel' })).toHaveClass('min-h-12')
    await user.click(confirm)
    expect(door()).toHaveTextContent('Admitted')
    expect(screen.getByTestId('door-checked-count')).toHaveTextContent('189')
    // The used button is gone; focus moves to the result instead of the page.
    expect(document.activeElement).toHaveTextContent('Calla Yorke')
    expect(document.activeElement).toHaveAttribute('aria-live', 'polite')
    expect(door()).toHaveTextContent('Under 5')
    expect(within(door()).queryByRole('button', { name: 'Admit' })).not.toBeInTheDocument()

    await user.click(within(tryIt()).getByRole('button', { name: 'Elowen Marsh Under 5' }))
    await user.click(await within(door()).findByRole('button', { name: 'Cancel' }))
    expect(door()).toHaveTextContent('Not admitted')
    expect(document.activeElement).toHaveTextContent('Not admitted')
    expect(door()).toHaveTextContent('The ticket wasn’t used. Ready for the next guest.')

    await user.click(within(tryIt()).getByRole('button', { name: 'Avery Lindqvist General admission' }))
    expect(await within(tryIt()).findByRole('button', { name: 'Bram Okafor General admission' })).toBeVisible()
  })
})
