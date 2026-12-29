import { afterEach, describe, expect, it } from 'vitest'
import i18next from 'i18next'
import { configureEnabledLanguages, setActiveLanguage } from './locale'
import { DEMO_ORDERS } from '../demo/demoFixtures'
import { childTicketHref, getChildNightStatus, nightEnds, selectSpotlightNight, sortedChildTickets, ticketToShow } from './passTicket'

const originalSupported = [...(i18next.options.supportedLngs || ['en'])]

describe('passTicket helpers', () => {
  afterEach(async () => {
    i18next.removeResourceBundle('ja', 'translation')
    i18next.options.supportedLngs = originalSupported
    i18next.services.languageUtils.supportedLngs = originalSupported
    i18next.services.languageUtils.resolveHierarchyCache = {}
    window.history.replaceState({}, '', '/')
    setActiveLanguage('en')
    configureEnabledLanguages('en')
    await i18next.changeLanguage('en')
  })

  it('maps every child night status code to its localized English label', () => {
    const now = new Date('2026-11-22T05:00:00Z') // 2026-11-22 15:00 ChST
    const cases = [
      [{ status: 'cancelled', event: { status: 'published' } }, 'cancelled', 'Cancelled'],
      [{ status: 'issued', event: { status: 'cancelled' } }, 'cancelled', 'Cancelled'],
      [{ status: 'issued', refund_pending: true, event: { status: 'published' } }, 'refund_pending', 'Refund Pending'],
      [{ status: 'issued', admission_block_reason: 'Pending refund review', event: { status: 'published' } }, 'refund_pending', 'Refund Pending'],
      [{ status: 'issued', event: { status: 'postponed' } }, 'postponed', 'Postponed'],
      [{ status: 'checked_in', event: { status: 'published' } }, 'checked_in', 'Checked In'],
      [{ status: 'transferred', event: { status: 'published' } }, 'transferred', 'Transferred'],
      [{ status: 'issued', admission_allowed: false, event: { status: 'published' } }, 'access_paused', 'Access Paused'],
      [{ status: 'issued', event: { status: 'published', timezone: 'Pacific/Guam', starts_at: '2026-11-22T09:00:00Z', ends_at: '2026-11-22T12:00:00Z' } }, 'tonight', 'Tonight'],
      [{ status: 'issued', event: { status: 'published', timezone: 'Pacific/Guam', starts_at: '2026-11-23T09:00:00Z', ends_at: '2026-11-23T12:00:00Z' } }, 'upcoming', 'Upcoming'],
      [{ status: 'issued', event: { status: 'published', timezone: 'Pacific/Guam', starts_at: '2026-11-20T09:00:00Z', ends_at: '2026-11-20T12:00:00Z' } }, 'past', 'Past'],
    ]

    for (const [child, expectedCode, expectedLabel] of cases) {
      const status = getChildNightStatus(child, now)
      expect(status.code).toBe(expectedCode)
      expect(status.label).toBe(expectedLabel)
    }
  })

  it('resolves all pass status labels through i18next when Japanese is active', async () => {
    configureEnabledLanguages('en,ja')
    i18next.options.supportedLngs = ['en', 'ja', 'cimode']
    i18next.services.languageUtils.supportedLngs = ['en', 'ja', 'cimode']
    i18next.services.languageUtils.resolveHierarchyCache = {}
    await i18next.changeLanguage('ja')
    i18next.addResourceBundle('ja', 'translation', {
      passTicket: {
        nightStatus: {
          cancelled: 'キャンセル済み',
          refund_pending: '返金処理中',
          postponed: '延期',
          checked_in: '入場済み',
          transferred: '譲渡済み',
          access_paused: '利用一時停止',
          tonight: '今夜',
          upcoming: '開催予定',
          past: '終了',
        },
      },
    }, true, true)
    setActiveLanguage('ja')

    const now = new Date('2026-11-22T05:00:00Z')
    expect(getChildNightStatus({ status: 'cancelled', event: { status: 'published' } }, now).label).toBe('キャンセル済み')
    expect(getChildNightStatus({ status: 'issued', refund_pending: true, event: { status: 'published' } }, now).label).toBe('返金処理中')
    expect(getChildNightStatus({ status: 'issued', event: { status: 'postponed' } }, now).label).toBe('延期')
    expect(getChildNightStatus({ status: 'checked_in', event: { status: 'published' } }, now).label).toBe('入場済み')
    expect(getChildNightStatus({ status: 'transferred', event: { status: 'published' } }, now).label).toBe('譲渡済み')
    expect(getChildNightStatus({ status: 'issued', admission_allowed: false, event: { status: 'published' } }, now).label).toBe('利用一時停止')
    expect(getChildNightStatus({ status: 'issued', event: { status: 'published', timezone: 'Pacific/Guam', starts_at: '2026-11-22T09:00:00Z' } }, now).label).toBe('今夜')
    expect(getChildNightStatus({ status: 'issued', event: { status: 'published', timezone: 'Pacific/Guam', starts_at: '2026-11-23T09:00:00Z' } }, now).label).toBe('開催予定')
    expect(getChildNightStatus({ status: 'issued', event: { status: 'published', timezone: 'Pacific/Guam', starts_at: '2026-11-20T09:00:00Z' } }, now).label).toBe('終了')
  })

  it('respects Guam (ChST, UTC+10) vs. JST (UTC+9) midnight rollover without shifting event instants', () => {
    // 2026-11-21T14:30:00Z = Nov 22 00:30 in Pacific/Guam (ChST) and Nov 21 23:30 in Asia/Tokyo (JST).
    const rolloverNow = new Date('2026-11-21T14:30:00Z')
    const guamNight = {
      id: 1,
      status: 'issued',
      admission_allowed: true,
      event: { status: 'published', timezone: 'Pacific/Guam', starts_at: '2026-11-22T09:00:00Z', ends_at: '2026-11-22T12:00:00Z' },
    }
    const tokyoNight = {
      id: 2,
      status: 'issued',
      admission_allowed: true,
      event: { status: 'published', timezone: 'Asia/Tokyo', starts_at: '2026-11-22T09:00:00Z', ends_at: '2026-11-22T12:00:00Z' },
    }

    expect(getChildNightStatus(guamNight, rolloverNow).code).toBe('tonight')
    expect(selectSpotlightNight([guamNight], rolloverNow).kind).toBe('tonight')

    // At the exact same UTC instant, it is still Nov 21 in JST, so a Nov 22 JST night is upcoming until JST midnight.
    expect(getChildNightStatus(tokyoNight, rolloverNow).code).toBe('upcoming')
    expect(selectSpotlightNight([tokyoNight], rolloverNow).kind).toBe('next')
    expect(getChildNightStatus(tokyoNight, new Date('2026-11-21T15:01:00Z')).code).toBe('tonight')
  })

  it('sorts child tickets chronologically and builds ticket hrefs safely', () => {
    const ordered = sortedChildTickets([
      { id: 2, event: { starts_at: '2026-11-23T09:00:00Z' } },
      { id: 1, event: { starts_at: '2026-11-22T09:00:00Z' } },
    ])
    expect(ordered.map(ticket => ticket.id)).toEqual([1, 2])
    expect(childTicketHref({ display_credential: 'tok/1' }, '42')).toBe('/tickets/tok%2F1?order=42')
    expect(childTicketHref({ ticket_url: '/tickets/abc?foo=1' }, '42')).toBe('/tickets/abc?foo=1&order=42')
    expect(childTicketHref({})).toBeNull()
  })
})

describe('the ticket "Show my ticket" opens', () => {
  const admits = ticket => ticket.status === 'issued'
  const night = (id, day, from = '09', to = '13') => ({ id, status: 'issued', pass_child: true, event: {
    status: 'published', timezone: 'Pacific/Guam', starts_at: `2027-01-${day}T${from}:00:00Z`, ends_at: `2027-01-${day}T${to}:00:00Z` } })
  const pass = { id: 1, is_pass: true, pass_parent: true, child_tickets: [night(2, '08'), night(3, '15'), night(4, '22')] }
  const shown = (tickets, now) => ticketToShow(tickets, admits, Date.parse(now))?.id ?? null

  it('opens tonight, or the next night, and never one that is over', () => {
    expect(shown([pass], '2027-01-08T10:00:00Z')).toBe(2)
    // The first night was missed; its ticket is still issued.
    expect(shown([pass], '2027-01-09T01:00:00Z')).toBe(3)
    expect(shown([pass], '2027-01-15T10:00:00Z')).toBe(3)
    expect(shown([pass], '2027-01-23T00:00:00Z')).toBeNull()
  })

  it('opens the evening once the afternoon of the same day is over', () => {
    const twoSittings = { ...pass, child_tickets: [night(2, '08', '01', '04'), night(3, '08')] }
    expect(shown([twoSittings], '2027-01-08T05:00:00Z')).toBe(3)
  })

  it('goes by each night of the sample pass, not by the last one', () => {
    const [sample] = DEMO_ORDERS['9002'].tickets
    const at = time => {
      const now = `2027-02-${time}:00+10:00`
      const { kind, ticket } = selectSpotlightNight(sample.child_tickets, new Date(now))
      return [shown([sample], now), kind, ticket?.id ?? null, sample.child_tickets.map(child => getChildNightStatus(child, new Date(now)).code)]
    }
    expect(at('12T21:59')).toEqual([92002, 'tonight', 92002, ['tonight', 'upcoming']])
    expect(at('12T22:01')).toEqual([92003, 'next', 92003, ['past', 'upcoming']])
    expect(at('12T23:30')).toEqual([92003, 'next', 92003, ['past', 'upcoming']])
    expect(at('13T00:30')).toEqual([92003, 'tonight', 92003, ['past', 'tonight']])
    expect(at('13T22:31')).toEqual([null, null, null, ['past', 'past']])
    expect(nightEnds([sample])).toEqual([Date.parse('2027-02-12T22:00:00+10:00'), Date.parse('2027-02-13T22:30:00+10:00')])
  })

  it('goes by the night’s own end even when its event lists the whole pass', () => {
    const nights = [night(2, '08'), night(3, '15')]
    nights[0].event.ticket_types = [{ is_pass: true, included_events: nights.map(child => ({ ...child.event })) }]
    expect(shown([{ ...pass, child_tickets: nights }], '2027-01-08T13:01:00Z')).toBe(3)
    expect(nightEnds([{ child_tickets: nights }])[0]).toBe(Date.parse('2027-01-08T13:00:00Z'))
  })

  it('keeps a night with no end time on top for as long as the door admits', () => {
    const nights = [night(2, '08'), night(3, '09')]
    nights[0].event.ends_at = null
    const open = { ...pass, child_tickets: nights }
    // Started at 09:00Z. The door takes it until 21:00Z, long after midnight on Guam.
    for (const now of ['2027-01-08T13:01:00Z', '2027-01-08T20:59:00Z']) {
      expect(shown([open], now)).toBe(2)
      expect(selectSpotlightNight(nights, new Date(now)).ticket.id).toBe(2)
      expect(getChildNightStatus(nights[0], new Date(now)).code).toBe('tonight')
    }
    expect(shown([open], '2027-01-08T21:01:00Z')).toBe(3)
    expect(getChildNightStatus(nights[0], new Date('2027-01-08T21:01:00Z')).code).toBe('past')
    expect(nightEnds([open])[0]).toBe(Date.parse('2027-01-08T21:00:00Z'))
  })

  it('leaves the choice to the holder when there is more than one to choose from', () => {
    const now = '2027-01-08T10:00:00Z'
    expect(shown([pass, { ...pass, id: 9 }], now)).toBeNull()
    expect(shown([{ ...pass, admissions_per_night: 4 }], now)).toBeNull()
    expect(shown([{ id: 7, status: 'issued' }, pass], now)).toBeNull()
    expect(shown([{ id: 6, status: 'cancelled' }, { id: 7, status: 'issued' }, { id: 8, status: 'issued' }], now)).toBe(7)
  })
})
