import { expect, test } from '@playwright/test'

const json = (route, data, status = 200) =>
  route.fulfill({ status, contentType: 'application/json', body: JSON.stringify(data) })

// Browser E2E flow using the Clerk-free CI/local build and synthetic API
// fixtures: organizer creates a volunteer scanner invite link with QR code,
// checks briefing QR fits at 320px/390px/1280px, volunteer opens the link and
// lands on Check-in for that event, and the organizer revokes the volunteer
// link grant and the link.
for (const width of [320, 390, 1280]) {
  test(`organizer creates volunteer scanner link, volunteer joins into Check-in, and organizer revokes at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 844 })
    await page.context().grantPermissions(['clipboard-read', 'clipboard-write']).catch(() => {})

    const event = {
      id: 701,
      organization_id: 12,
      title: 'Copa de Marianas 2027',
      status: 'published',
      venue_name: 'UOG Calvo Field House',
      starts_at: '2027-01-30T00:00:00Z',
      ends_at: '2027-01-30T10:00:00Z',
      timezone: 'Pacific/Guam',
      ticket_types: [],
      permissions: {
        view_events: true,
        scan: true,
        manage_staff: true,
        manage_scanner_invites: true,
      },
      supported_locales: [],
      localized_content: {},
    }

    const token = 'synthetic-volunteer-token-43-chars-abcdefgh'
    let links = []
    let joinedToken = null

    await page.route('**/api/v1/health', route => json(route, { status: 'ok' }))
    await page.route('**/api/v1/config', route => json(route, { launch_capabilities: {} }))
    await page.route('**/api/v1/me', route => json(route, {
      id: 50,
      role: 'organizer',
      workspace: { organizations: 1, organizer: true, scanner: true },
    }))
    await page.route('**/api/v1/organizer/organizations', route =>
      json(route, [{ id: 12, name: 'Marianas Open', role: 'owner' }]),
    )
    await page.route('**/api/v1/organizer/events?*', route =>
      json(route, { events: [event], meta: { page: 1, pages: 1, count: 1 } }),
    )
    await page.route('**/api/v1/organizer/events/701', route => json(route, event))
    await page.route('**/api/v1/organizer/events/701/staff_assignments', route =>
      json(route, { assignments: [], candidates: [], pending_invitations: [] }),
    )
    await page.route('**/api/v1/organizer/events/701/scanner_invite_links', async route => {
      if (route.request().method() === 'POST') {
        const body = route.request().postDataJSON()
        const origin = new URL(page.url()).origin
        const created = {
          id: 901,
          event_id: 701,
          label: body.label || null,
          status: 'active',
          state: 'active',
          effective: true,
          max_uses: body.max_uses || null,
          uses_count: 0,
          expires_at: '2027-01-30T10:00:00Z',
          revoked_at: null,
          volunteers: [],
        }
        links = [created]
        return json(route, {
          ...created,
          token,
          join_url: `${origin}/scanner-invites/join#token=${token}`,
        }, 201)
      }
      return json(route, {
        links,
        default_expires_at: '2027-01-30T10:00:00Z',
        max_expires_at: '2027-02-02T10:00:00Z',
      })
    })
    await page.route('**/api/v1/scanner_invites/join', route => {
      const body = route.request().postDataJSON()
      joinedToken = body.token
      links = links.map(item => ({
        ...item,
        uses_count: 1,
        volunteers: [
          {
            redemption_id: 301,
            user_id: 88,
            name: 'Tasi Cruz',
            email: 'tasi@example.test',
            status: 'active',
            effective: true,
            expires_at: '2027-01-30T10:00:00Z',
            joined_at: '2027-01-30T00:05:00Z',
            active_devices_count: 1,
          },
        ],
      }))
      return json(route, {
        already_joined: false,
        redemption_id: 301,
        organization_id: 12,
        organization_name: 'Marianas Open',
        role: 'scanner',
        role_label: 'Door scanner',
        expires_at: '2027-01-30T10:00:00Z',
        event: {
          id: 701,
          title: 'Copa de Marianas 2027',
          timezone: 'Pacific/Guam',
        },
        scanner_path: '/dashboard/scanner?event=701',
      })
    })
    await page.route('**/api/v1/organizer/events/701/scanner_invite_links/901/volunteers/301', route => {
      links = links.map(item => ({
        ...item,
        volunteers: item.volunteers.map(v => ({
          ...v,
          status: 'revoked',
          effective: false,
          active_devices_count: 0,
        })),
      }))
      return json(route, {
        link: links[0],
        revoked_redemption_id: 301,
        revoked_devices_count: 1,
      })
    })
    await page.route('**/api/v1/organizer/events/701/scanner_invite_links/901', route => {
      links = links.map(item => ({
        ...item,
        status: 'revoked',
        state: 'revoked',
        effective: false,
        revoked_at: '2027-01-30T01:00:00Z',
      }))
      return json(route, links[0])
    })
    await page.route('**/api/v1/organizer/events/701/scanner_devices', route => {
      if (route.request().method() === 'POST') {
        return json(route, {
          id: 101,
          identifier: 'browser-e2e',
          name: 'Volunteer phone',
          status: 'active',
          effective: true,
          authorization_expires_at: '2027-01-30T10:00:00Z',
          last_manifest_version: 0,
          last_sequence: 0,
        }, 201)
      }
      return json(route, [])
    })
    await page.route('**/api/v1/organizer/events/701/admissions', route =>
      json(route, {
        counts: { total_tickets: 10, admitted: 0, remaining: 10 },
        recent_actions: [],
        flagged_conflicts: [],
      }),
    )

    // 1. Organizer opens Event Team page and creates a volunteer scanner link
    await page.goto('/dashboard/events/701/team')
    await expect(page.getByRole('heading', { name: 'Volunteer scanner link' })).toBeVisible()
    expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(width)

    await page.getByLabel('Label (optional)').fill('Main gate volunteers')
    await page.getByLabel('Volunteer limit (optional)').fill('5')
    await page.getByRole('button', { name: 'Create scanner link' }).click()

    const urlInput = page.getByLabel('Volunteer scanner invite link')
    await expect(urlInput).toBeVisible()
    const joinUrl = await urlInput.inputValue()
    expect(joinUrl).toContain(`/scanner-invites/join#token=${token}`)
    expect(joinUrl).not.toContain(`?token=`)
    await expect(page.getByRole('img', { name: /Volunteer scanner invite QR code for Copa de Marianas 2027/ })).toBeVisible()

    // Track every outgoing request URL and Referer header during volunteer join to confirm the raw token never leaves the browser in URLs/headers
    const leakedRequests = []
    page.on('request', req => {
      const reqUrl = req.url()
      const referer = req.headers()['referer'] || ''
      if (reqUrl.includes(token) || referer.includes(token)) {
        leakedRequests.push({ url: reqUrl, referer })
      }
    })

    // Open and close the enlarged briefing QR dialog; verify QR fits container at 320px without overflow
    await page.getByRole('button', { name: 'Show large QR' }).click()
    const dialog = page.getByRole('dialog')
    await expect(dialog).toBeVisible()
    const dialogQr = dialog.getByRole('img', { name: /Volunteer scanner invite QR code/ })
    await expect(dialogQr).toBeVisible()
    const [dialogBox, qrBox] = await Promise.all([dialog.boundingBox(), dialogQr.boundingBox()])
    expect(qrBox.width).toBeLessThanOrEqual(dialogBox.width)
    expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(width)
    await page.getByRole('button', { name: 'Close' }).click()
    await expect(page.getByRole('dialog')).toHaveCount(0)

    // 2. Volunteer opens the invite link and lands directly on the event scanner
    await page.goto(joinUrl)
    await expect(page).toHaveURL(/\/dashboard\/scanner\?event=701/)
    expect(joinedToken).toBe(token)
    expect(leakedRequests).toEqual([])
    await expect(page.getByRole('heading', { name: 'Check-in' })).toBeVisible()
    await expect(page.getByText(/You joined Copa de Marianas 2027 as a door scanner/)).toBeVisible()
    expect(await page.evaluate(() => localStorage.getItem('hafapass_organization_id'))).toBe('12')
    expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(width)

    // 3. Organizer returns to Event Team, sees joined volunteer, revokes volunteer & link
    await page.goto('/dashboard/events/701/team')
    await expect(page.getByText('Main gate volunteers')).toBeVisible()
    await expect(page.getByText('Tasi Cruz')).toBeVisible()
    await expect(page.getByText('1 active phone')).toBeVisible()

    await page.getByRole('button', { name: 'Revoke scanner access for Tasi Cruz' }).click()
    await expect(page.getByText('Revoked scanner access and 1 scanner device for Tasi Cruz.')).toBeVisible()

    await page.getByRole('button', { name: 'Revoke volunteer link Main gate volunteers' }).click()
    await expect(page.getByText(/Link revoked\. No new volunteers can join through it/)).toBeVisible()
    expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(width)
  })
}

test('percent-encoded scanner invite join paths never leak bearer tokens over the network or into auth returnTo', async ({ page }) => {
  await page.setViewportSize({ width: 390, height: 844 })
  const token = 'encoded-path-volunteer-secret-token-43chars'
  let joinedToken = null

  await page.route('**/api/v1/health', route => json(route, { status: 'ok' }))
  await page.route('**/api/v1/config', route => json(route, { launch_capabilities: {} }))
  await page.route('**/api/v1/me', route => json(route, {
    id: 88,
    role: 'organizer',
    workspace: { organizations: 1, organizer: false, scanner: true },
  }))
  await page.route('**/api/v1/organizer/organizations', route =>
    json(route, [{ id: 12, name: 'Marianas Open', role: 'scanner' }]),
  )
  await page.route('**/api/v1/organizer/events?*', route =>
    json(route, {
      events: [{
        id: 701,
        organization_id: 12,
        title: 'Copa de Marianas 2027',
        status: 'published',
        venue_name: 'UOG Calvo Field House',
        starts_at: '2027-01-30T00:00:00Z',
        ends_at: '2027-01-30T10:00:00Z',
        timezone: 'Pacific/Guam',
        ticket_types: [],
        permissions: { view_events: true, scan: true },
        supported_locales: [],
        localized_content: {},
      }],
      meta: { page: 1, pages: 1, count: 1 },
    }),
  )
  await page.route('**/api/v1/organizer/events/701/scanner_devices', route => json(route, []))
  await page.route('**/api/v1/organizer/events/701/admissions', route =>
    json(route, {
      counts: { total_tickets: 10, admitted: 0, remaining: 10 },
      recent_actions: [],
      flagged_conflicts: [],
    }),
  )
  await page.route('**/api/v1/scanner_invites/join', route => {
    joinedToken = route.request().postDataJSON()?.token || null
    return json(route, {
      already_joined: false,
      redemption_id: 302,
      organization_id: 12,
      organization_name: 'Marianas Open',
      role: 'scanner',
      role_label: 'Door scanner',
      expires_at: '2027-01-30T10:00:00Z',
      event: { id: 701, title: 'Copa de Marianas 2027', timezone: 'Pacific/Guam' },
      scanner_path: '/dashboard/scanner?event=701',
    })
  })

  const leakedRequests = []
  page.on('request', req => {
    const reqUrl = req.url()
    const referer = req.headers()['referer'] || ''
    if (reqUrl.includes(token) || referer.includes(token)) {
      leakedRequests.push({ url: reqUrl, referer })
    }
  })

  // 1. Direct percent-encoded join path with fragment token redeems cleanly without leaking token in any request URL/Referer
  await page.goto(`/scanner-invites/jo%69n#token=${token}`)
  await expect(page).toHaveURL(/\/dashboard\/scanner\?event=701/)
  expect(joinedToken).toBe(token)
  expect(leakedRequests).toEqual([])

  // 2. Signed-out handoff for percent-encoded join paths and arbitrary token routes never copies token into sign-in URL or outgoing requests
  const signInUrls = await page.evaluate(async rawToken => {
    const { signInDestination } = await import('/src/utils/authDestination.js')
    return [
      signInDestination({ pathname: '/scanner-invites/jo%69n', search: '', hash: `#token=${rawToken}` }),
      signInDestination({ pathname: '/%73canner-invites/%6Aoin/', search: `?token=${rawToken}`, hash: '' }),
      signInDestination({ pathname: '/dashboard', search: `?token=${rawToken}`, hash: `#token=${rawToken}` }),
    ]
  }, token)

  for (const redirectUrl of signInUrls) {
    expect(redirectUrl).not.toContain(token)
    expect(redirectUrl).not.toContain('token=')
    await page.goto(redirectUrl)
    await expect(page.getByRole('heading', { name: /Sign in/i })).toBeVisible()
  }
  expect(leakedRequests).toEqual([])
})
