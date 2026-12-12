import { describe, expect, it, vi } from 'vitest'
import { render, screen, within } from '@testing-library/react'
import OfflineCashPanel from './OfflineCashPanel'

vi.mock('react-i18next', () => ({
  useTranslation: () => ({
    t: (key, options = {}) => {
      const text = options.defaultValue && typeof options.defaultValue === 'string' ? options.defaultValue : key
      return text.replace('{{count}}', options.count ?? '')
    },
  }),
}))

const basePack = {
  id: 15, token: 'signed-pack', device_id: 'dev', event_id: 8, clockOffset: 0,
  opens_at: new Date(Date.now() - 3_600_000).toISOString(), expires_at: new Date(Date.now() + 3_600_000).toISOString(),
  items: [{ ticket_type_id: 31, name: 'GA', remaining: 3, unit_price_cents: 1700 }],
}

function offlineWith(journal) {
  const noop = vi.fn()
  return {
    journal: { queue: [], attention: [], resolved: [], synced: {}, acknowledged: {}, ...journal },
    online: true, active: false, setActive: noop, busy: false, saving: false, error: '',
    prepare: noop, queueCash: noop, sync: noop, close: noop, handoff: noop, resolveAttention: noop, releaseUndone: noop,
  }
}

const reviewSale = (key, extra = {}) => ({ key, order_id: 90, total_cents: 1700, manager_review: true, ...extra })

describe('OfflineCashPanel manager-review sales', () => {
  it('lists each synced sale routed to manager review with its order reference', () => {
    const offline = offlineWith({
      pack: basePack,
      synced: {
        a: reviewSale('a', { order_reference: 'HP-REVIEW-1' }),
        b: { key: 'b', order_id: 91, total_cents: 1700, manager_review: false },
      },
    })
    render(<OfflineCashPanel offline={offline} event={{ ticket_types: [] }} location="Door" />)

    const banner = screen.getByTestId('manager-review-sales')
    expect(within(banner).getByText(/HP-REVIEW-1/)).toBeInTheDocument()
    expect(within(banner).getAllByRole('listitem')).toHaveLength(1)
    expect(banner).toHaveTextContent('nobody was admitted automatically')
  })

  it('falls back to the order id when an older API omits the reference', () => {
    const offline = offlineWith({ pack: basePack, synced: { a: reviewSale('a') } })
    render(<OfflineCashPanel offline={offline} event={{ ticket_types: [] }} location="Door" />)
    expect(within(screen.getByTestId('manager-review-sales')).getByText(/#90/)).toBeInTheDocument()
  })

  it('keeps the warning after the pack is archived, and apart from upload failures', () => {
    const { token: _token, ...archivedPack } = basePack
    const offline = offlineWith({
      pack: null,
      archives: [{ pack: archivedPack, archived_at: '2026-12-02T02:00:00Z', attention: [],
        synced: { a: reviewSale('a', { order_reference: 'HP-REVIEW-2' }) } }],
    })
    render(<OfflineCashPanel offline={offline} event={{ ticket_types: [] }} location="Door" />)

    expect(within(screen.getByTestId('manager-review-sales')).getByText(/HP-REVIEW-2/)).toBeInTheDocument()
    // Review sales are completed orders: no resubmit/attention controls for them.
    expect(screen.queryByText('offlineCash.resolve')).not.toBeInTheDocument()
  })

  it('renders no banner when nothing needs review', () => {
    const offline = offlineWith({ pack: basePack, synced: { a: { key: 'a', order_id: 1, manager_review: false } } })
    render(<OfflineCashPanel offline={offline} event={{ ticket_types: [] }} location="Door" />)
    expect(screen.queryByTestId('manager-review-sales')).not.toBeInTheDocument()
  })
})
