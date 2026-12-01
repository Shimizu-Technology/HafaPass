import { act, render, screen, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { beforeEach, describe, expect, it, vi } from 'vitest'
import VolunteerScannerLinksSection from './VolunteerScannerLinksSection'

const event = {
  id: 11,
  title: 'Copa de Marianas 2027',
  timezone: 'Pacific/Guam',
  ends_at: '2027-01-30T10:00:00Z',
}

describe('VolunteerScannerLinksSection', () => {
  beforeEach(() => {
    vi.clearAllMocks()
    Object.defineProperty(navigator, 'clipboard', {
      configurable: true,
      value: { writeText: vi.fn().mockResolvedValue(undefined) },
    })
  })

  it('creates a volunteer scanner link, protects the QR panel from telemetry capture, constrains QR size, and copies the URL', async () => {
    const onCreateLink = vi.fn().mockResolvedValue({
      id: 42,
      label: 'Main gate',
      status: 'active',
      state: 'active',
      effective: true,
      max_uses: 10,
      uses_count: 0,
      expires_at: '2027-01-30T10:00:00Z',
      join_url: 'https://hafapass.app/scanner-invites/join#token=test-secret-token',
      volunteers: [],
    })

    render(
      <VolunteerScannerLinksSection
        event={event}
        links={[]}
        defaultExpiresAt="2027-01-30T10:00:00Z"
        maxExpiresAt="2027-02-02T10:00:00Z"
        onCreateLink={onCreateLink}
        onRevokeLink={vi.fn()}
        onRevokeVolunteer={vi.fn()}
      />,
    )

    await userEvent.type(screen.getByLabelText('Label (optional)'), 'Main gate')
    await userEvent.type(screen.getByLabelText('Volunteer limit (optional)'), '10')
    await userEvent.click(screen.getByRole('button', { name: 'Create scanner link' }))

    expect(onCreateLink).toHaveBeenCalledWith({ label: 'Main gate', max_uses: 10 })
    const linkInput = await screen.findByLabelText('Volunteer scanner invite link')
    expect(linkInput).toHaveValue('https://hafapass.app/scanner-invites/join#token=test-secret-token')
    expect(linkInput.closest('.ph-no-capture')).not.toBeNull()

    const inlineQr = screen.getByRole('img', { name: /Volunteer scanner invite QR code for Copa de Marianas 2027/ })
    expect(inlineQr).toBeInTheDocument()
    expect(inlineQr.closest('.ph-no-capture')).not.toBeNull()
    expect(inlineQr.getAttribute('class')).toContain('w-full')
    expect(inlineQr.getAttribute('class')).toContain('max-w-[180px]')

    await userEvent.click(screen.getByRole('button', { name: 'Copy link' }))
    expect(navigator.clipboard.writeText).toHaveBeenCalledWith('https://hafapass.app/scanner-invites/join#token=test-secret-token')
    expect(screen.getByRole('button', { name: 'Copied' })).toBeInTheDocument()

    await userEvent.click(screen.getByRole('button', { name: 'Show large QR' }))
    const dialog = screen.getByRole('dialog')
    const dialogQr = within(dialog).getByRole('img', { name: /Volunteer scanner invite QR code/ })
    expect(dialogQr).toBeInTheDocument()
    expect(dialogQr.closest('.ph-no-capture')).not.toBeNull()
    expect(dialogQr.getAttribute('class')).toContain('w-full')
    expect(dialogQr.getAttribute('class')).toContain('h-auto')
    expect(dialogQr.getAttribute('class')).toContain('max-w-[260px]')

    await userEvent.click(within(dialog).getByRole('button', { name: 'Close' }))
    expect(screen.queryByRole('dialog')).not.toBeInTheDocument()
  })

  it('shows joined volunteers and supports revoking a link or an individual volunteer grant', async () => {
    const link = {
      id: 7,
      label: 'Door volunteers',
      status: 'active',
      state: 'active',
      effective: true,
      max_uses: 5,
      uses_count: 1,
      expires_at: '2027-01-30T10:00:00Z',
      volunteers: [
        {
          redemption_id: 91,
          user_id: 88,
          name: 'Tasi Cruz',
          email: 'tasi@example.com',
          status: 'active',
          effective: true,
          active_devices_count: 1,
        },
      ],
    }
    const onRevokeLink = vi.fn().mockResolvedValue({ ...link, status: 'revoked', state: 'revoked', effective: false })
    const onRevokeVolunteer = vi.fn().mockResolvedValue({ revoked_redemption_id: 91, revoked_devices_count: 1 })

    render(
      <VolunteerScannerLinksSection
        event={event}
        links={[link]}
        defaultExpiresAt="2027-01-30T10:00:00Z"
        onCreateLink={vi.fn()}
        onRevokeLink={onRevokeLink}
        onRevokeVolunteer={onRevokeVolunteer}
      />,
    )

    expect(screen.getByText('Door volunteers')).toBeInTheDocument()
    expect(screen.getByText('1 / 5 volunteers joined')).toBeInTheDocument()
    expect(screen.getByText('Tasi Cruz')).toBeInTheDocument()
    expect(screen.getByText('1 active phone')).toBeInTheDocument()

    await userEvent.click(screen.getByRole('button', { name: 'Revoke scanner access for Tasi Cruz' }))
    expect(onRevokeVolunteer).toHaveBeenCalledWith(link, link.volunteers[0])
    expect(await screen.findByText('Revoked scanner access and 1 scanner device for Tasi Cruz.')).toBeInTheDocument()

    await userEvent.click(screen.getByRole('button', { name: 'Revoke volunteer link Door volunteers' }))
    expect(onRevokeLink).toHaveBeenCalledWith(link)
    expect(await screen.findByText(/Link revoked\. No new volunteers can join through it/)).toBeInTheDocument()
  })

  it('displays API errors when creating a link fails', async () => {
    const onCreateLink = vi.fn().mockRejectedValue({
      response: { data: { error: 'Organizer verification is required before using volunteer scanner links.' } },
    })

    render(
      <VolunteerScannerLinksSection
        event={event}
        links={[]}
        onCreateLink={onCreateLink}
        onRevokeLink={vi.fn()}
        onRevokeVolunteer={vi.fn()}
      />,
    )

    await userEvent.click(screen.getByRole('button', { name: 'Create scanner link' }))
    expect(await screen.findByRole('alert')).toHaveTextContent('Organizer verification is required')
  })

  it('updates link status badges to Expired when expires_at passes while preserving Revoked and Full states', async () => {
    vi.useFakeTimers()
    const baseTime = new Date('2027-01-30T09:00:00Z')
    vi.setSystemTime(baseTime)

    try {
      const links = [
        {
          id: 1,
          label: 'Expiring gate',
          status: 'active',
          state: 'active',
          effective: true,
          max_uses: 5,
          uses_count: 1,
          expires_at: new Date(baseTime.getTime() + 60_000).toISOString(),
          volunteers: [],
        },
        {
          id: 2,
          label: 'Revoked gate',
          status: 'revoked',
          state: 'revoked',
          effective: false,
          max_uses: 5,
          uses_count: 1,
          expires_at: new Date(baseTime.getTime() + 30_000).toISOString(),
          volunteers: [],
        },
        {
          id: 3,
          label: 'Full gate',
          status: 'active',
          state: 'full',
          effective: false,
          max_uses: 2,
          uses_count: 2,
          expires_at: new Date(baseTime.getTime() + 180_000).toISOString(),
          volunteers: [],
        },
      ]

      const view = render(
        <VolunteerScannerLinksSection
          event={event}
          links={links}
          onCreateLink={vi.fn()}
          onRevokeLink={vi.fn()}
          onRevokeVolunteer={vi.fn()}
        />,
      )

      const expiringRow = screen.getByText('Expiring gate').closest('li')
      const revokedRow = screen.getByText('Revoked gate').closest('li')
      const fullRow = screen.getByText('Full gate').closest('li')

      expect(within(expiringRow).getByText('Active')).toBeInTheDocument()
      expect(within(revokedRow).getByText('Revoked')).toBeInTheDocument()
      expect(within(fullRow).getByText('Limit reached')).toBeInTheDocument()

      await act(async () => {
        await vi.advanceTimersByTimeAsync(60_001)
      })

      expect(within(expiringRow).getByText('Expired')).toBeInTheDocument()
      expect(within(revokedRow).getByText('Revoked')).toBeInTheDocument()
      expect(within(fullRow).getByText('Limit reached')).toBeInTheDocument()

      view.unmount()
      expect(vi.getTimerCount()).toBe(0)
    } finally {
      vi.useRealTimers()
    }
  })
})
