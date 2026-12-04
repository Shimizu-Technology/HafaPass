import { StrictMode } from 'react'
import { render, act, waitFor } from '@testing-library/react'
import { describe, it, expect, vi, beforeEach } from 'vitest'
import usePartnerRefValidation from './usePartnerRefValidation'
import { resetMemoryAttribution } from '../utils/marketplaceAttribution'

function deferred() {
  let resolve
  let reject
  const promise = new Promise((res, rej) => {
    resolve = res
    reject = rej
  })
  return { promise, resolve, reject }
}

describe('usePartnerRefValidation', () => {
  beforeEach(() => {
    vi.clearAllMocks()
    window.localStorage.clear()
    resetMemoryAttribution()
  })

  it('reuses the same pending request across React StrictMode cleanup/replay and delivers explicit invalid outcome without duplicate POSTs', async () => {
    const landing = deferred()
    const apiClient = { post: vi.fn(() => landing.promise) }
    let latestHook = null

    function Harness(props) {
      latestHook = usePartnerRefValidation(props)
      return null
    }

    render(
      <StrictMode>
        <Harness
          search="?code=VIP&ref=INVALID"
          routeSlug="copa"
          eventSlug="copa"
          eventId={9}
          apiClient={apiClient}
        />
      </StrictMode>,
    )

    expect(apiClient.post).toHaveBeenCalledTimes(1)

    await act(async () => {
      landing.reject({ response: { status: 422, data: { valid: false, error: 'Invalid' } } })
      await Promise.resolve()
    })

    await waitFor(() => {
      expect(latestHook.validation).toMatchObject({ status: 'invalid', ref: 'INVALID' })
    })
    expect(latestHook.getLatestValidation()).toMatchObject({ status: 'invalid', ref: 'INVALID' })
    expect(apiClient.post).toHaveBeenCalledTimes(1)
  })

  it('reuses a synchronously or early-settled explicit invalid result across React StrictMode replay without duplicate POSTs', async () => {
    const apiClient = {
      post: vi.fn(() => Promise.reject({ response: { status: 422, data: { valid: false } } })),
    }
    let latestHook = null

    function Harness(props) {
      latestHook = usePartnerRefValidation(props)
      return null
    }

    render(
      <StrictMode>
        <Harness
          search="?code=VIP&ref=INVALID"
          routeSlug="copa"
          eventSlug="copa"
          eventId={9}
          apiClient={apiClient}
        />
      </StrictMode>,
    )

    await waitFor(() => {
      expect(latestHook.validation).toMatchObject({ status: 'invalid', ref: 'INVALID' })
    })
    expect(latestHook.getLatestValidation()).toMatchObject({ status: 'invalid', ref: 'INVALID' })
    expect(apiClient.post).toHaveBeenCalledTimes(1)
  })

  it('aborts OLD ensureValidation continuation when route changes to NEW while OLD is pending (exactly one OLD and one NEW, no stale overwrite)', async () => {
    const oldLanding = deferred()
    const newLanding = deferred()
    const apiClient = {
      post: vi.fn((_url, body) => {
        if (body.referral_code === 'OLD') return oldLanding.promise
        if (body.referral_code === 'NEW') return newLanding.promise
        return Promise.resolve({ data: { valid: false } })
      }),
    }
    let latestHook = null

    function Harness(props) {
      latestHook = usePartnerRefValidation(props)
      return null
    }

    const { rerender } = render(
      <Harness
        search="?ref=OLD"
        routeSlug="copa"
        eventSlug="copa"
        eventId={9}
        apiClient={apiClient}
      />,
    )

    expect(apiClient.post).toHaveBeenCalledTimes(1)
    expect(apiClient.post).toHaveBeenLastCalledWith('/partner_landings', expect.objectContaining({ referral_code: 'OLD' }))

    // Start ensureValidation while OLD is pending
    const oldEnsurePromise = latestHook.ensureValidation({ slug: 'copa', eventId: 9 }, 'OLD')

    // Route changes to NEW while OLD is still pending
    rerender(
      <Harness
        search="?ref=NEW"
        routeSlug="copa"
        eventSlug="copa"
        eventId={9}
        apiClient={apiClient}
      />,
    )

    expect(apiClient.post).toHaveBeenCalledTimes(2)
    expect(apiClient.post).toHaveBeenLastCalledWith('/partner_landings', expect.objectContaining({ referral_code: 'NEW' }))

    // OLD settles while NEW is active: OLD continuation must NOT start a second OLD request or overwrite NEW
    let oldEnsureResult
    await act(async () => {
      oldLanding.resolve({ data: { valid: true, event_id: 9, event_slug: 'copa', referral_code: 'OLD', recorded: true } })
      oldEnsureResult = await oldEnsurePromise
    })

    expect(oldEnsureResult).toBeNull()
    expect(apiClient.post.mock.calls.filter(([, body]) => body.referral_code === 'OLD')).toHaveLength(1)
    expect(apiClient.post.mock.calls.filter(([, body]) => body.referral_code === 'NEW')).toHaveLength(1)

    // NEW settles cleanly
    await act(async () => {
      newLanding.resolve({ data: { valid: true, event_id: 9, event_slug: 'copa', referral_code: 'NEW', recorded: true } })
      await Promise.resolve()
    })

    await waitFor(() => {
      expect(latestHook.validation).toMatchObject({ status: 'valid', ref: 'NEW', code: 'NEW' })
    })
    expect(latestHook.getLatestValidation()).toMatchObject({ status: 'valid', ref: 'NEW', code: 'NEW' })
    expect(apiClient.post).toHaveBeenCalledTimes(2)
  })

  it('adopts a handed-off pending operation across remount and StrictMode without duplicate POSTs, and isolates wrong-event or route-changed visits', async () => {
    const oldLanding = deferred()
    const newLanding = deferred()
    const apiClient = {
      post: vi.fn((_url, body) => {
        if (body.referral_code === 'OLD') return oldLanding.promise
        if (body.referral_code === 'NEW') return newLanding.promise
        return Promise.resolve({ data: { valid: true, event_id: body.event_id, event_slug: 'other', referral_code: body.referral_code } })
      }),
    }
    let sourceHook = null
    let destHook = null

    function Source(props) {
      sourceHook = usePartnerRefValidation(props)
      return null
    }
    function Dest(props) {
      destHook = usePartnerRefValidation(props)
      return null
    }

    const first = render(
      <Source
        search="?ref=OLD"
        routeSlug="copa"
        eventSlug="copa"
        eventId={9}
        apiClient={apiClient}
      />,
    )
    expect(apiClient.post).toHaveBeenCalledTimes(1)
    const handoff = sourceHook.getActiveHandoff({ slug: 'copa', eventId: 9 }, 'OLD')
    expect(handoff).toMatchObject({ ref: 'OLD', eventId: 9, slug: 'copa' })
    first.unmount()

    // Destination mounts under StrictMode with the handoff: must reuse the exact pending operation
    const second = render(
      <StrictMode>
        <Dest
          search="?ref=OLD"
          routeSlug="copa"
          eventSlug="copa"
          eventId={9}
          handoff={handoff}
          apiClient={apiClient}
        />
      </StrictMode>,
    )
    expect(apiClient.post).toHaveBeenCalledTimes(1)

    // Wrong event must NOT adopt event 9's handoff and must validate freshly
    const wrongEvent = render(
      <Dest
        search="?ref=OLD"
        routeSlug="other"
        eventSlug="other"
        eventId={10}
        handoff={handoff}
        apiClient={apiClient}
      />,
    )
    expect(apiClient.post).toHaveBeenCalledTimes(2)
    expect(apiClient.post).toHaveBeenLastCalledWith('/partner_landings', expect.objectContaining({ event_id: 10, referral_code: 'OLD' }))
    wrongEvent.unmount()

    // Route change on destination from OLD -> NEW aborts adopted OLD continuation and validates NEW freshly
    const ensureOldPromise = destHook.ensureValidation({ slug: 'copa', eventId: 9 }, 'OLD')
    second.rerender(
      <StrictMode>
        <Dest
          search="?ref=NEW"
          routeSlug="copa"
          eventSlug="copa"
          eventId={9}
          handoff={handoff}
          apiClient={apiClient}
        />
      </StrictMode>,
    )
    expect(apiClient.post).toHaveBeenCalledTimes(3)
    expect(apiClient.post).toHaveBeenLastCalledWith('/partner_landings', expect.objectContaining({ event_id: 9, referral_code: 'NEW' }))

    let ensureOldResult
    await act(async () => {
      oldLanding.resolve({ data: { valid: true, event_id: 9, event_slug: 'copa', referral_code: 'OLD', recorded: true } })
      ensureOldResult = await ensureOldPromise
    })
    expect(ensureOldResult).toBeNull()

    await act(async () => {
      newLanding.resolve({ data: { valid: true, event_id: 9, event_slug: 'copa', referral_code: 'NEW', recorded: true } })
      await Promise.resolve()
    })
    await waitFor(() => {
      expect(destHook.validation).toMatchObject({ status: 'valid', ref: 'NEW', code: 'NEW' })
    })
    expect(apiClient.post).toHaveBeenCalledTimes(3)
  })
})
