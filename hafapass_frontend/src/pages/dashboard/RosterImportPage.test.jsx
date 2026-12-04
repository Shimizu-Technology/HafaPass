import { describe, it, expect, vi, beforeEach } from 'vitest'
import { render, screen, waitFor } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { MemoryRouter, Route, Routes } from 'react-router-dom'
import RosterImportPage from './RosterImportPage'
import apiClient from '../../api/client'

vi.mock('../../api/client', () => ({
  default: {
    get: vi.fn(),
    post: vi.fn(),
    patch: vi.fn(),
    delete: vi.fn(),
  },
}))

const mockIdentity = {
  accountKey: 'actor-1',
  owner: 'actor-1',
  organizationId: '1',
  ready: true,
  authContext: { ready: true, userId: 'actor-1' },
}
const mockCurrent = () => true
const mockBeginRequest = () => ({
  current: () => true,
  controller: { abort: vi.fn() },
  config: {},
  release: vi.fn(),
})

vi.mock('../../hooks/useOrganizerContext', () => ({
  useOrganizerIdentity: () => mockIdentity,
  useOrganizerPageVisit: () => ({ active: true, generation: 0 }),
  useOrganizerRequests: () => ({
    current: mockCurrent,
    beginRequest: mockBeginRequest,
  }),
}))

vi.mock('../../hooks/useLaunchCapabilities', () => ({
  default: () => ({}),
}))

function renderRosterImport() {
  return render(
    <MemoryRouter initialEntries={['/dashboard/events/11/roster-import']}>
      <Routes>
        <Route path="/dashboard/events/:id/roster-import" element={<RosterImportPage />} />
      </Routes>
    </MemoryRouter>
  )
}

describe('RosterImportPage', () => {
  beforeEach(() => {
    vi.clearAllMocks()
    apiClient.get.mockImplementation(url => {
      if (url === '/organizer/organizations') {
        return Promise.resolve({ data: [{ id: 1, name: 'Synthetic organizer', role: 'owner' }] })
      }
      if (url === '/organizer/events/11') {
        return Promise.resolve({
          data: { id: 11, title: 'Copa de Marianas 2027', permissions: { manage_attendees: true } },
        })
      }
      if (url === '/organizer/events/11/roster_import_previews') {
        return Promise.resolve({
          data: { intake_enabled: true, previews: [] },
        })
      }
      if (url === '/organizer/events/11/roster_import_previews/77') {
        return Promise.resolve({
          data: {
            preview: {
              id: 77,
              source_scope: 'gi',
              status: 'previewed',
              active: true,
              revision: 2,
              counts: { total: 2, ready: 2, repeated: 0, excluded: 0, review: 0, invalid: 0, no_email: 1 },
            },
            rows: [
              { id: 101, row_number: 1, outcome: 'ready', display_name: '田中 太郎', email: 'taro@example.test', email_choice: 'use_email', has_member_id: true, has_registration_number: false, resolvable_for_no_email: false },
              { id: 102, row_number: 2, outcome: 'ready', reason_code: 'missing_email', display_name: 'José Cruz', email: null, email_choice: 'issue_without_email', has_member_id: true, has_registration_number: false, resolvable_for_no_email: true },
            ],
            pagination: { page: 1, per_page: 50, total_count: 2, total_pages: 1 },
          },
        })
      }
      return Promise.resolve({ data: {} })
    })
  })

  it('keeps the upload form hidden until the event workspace loads and lets the organizer retry', async () => {
    const user = userEvent.setup()
    const get = apiClient.get.getMockImplementation()
    let failOnce = true
    apiClient.get.mockImplementation((url, config) => {
      if (url.endsWith('/roster_import_previews') && failOnce) {
        failOnce = false
        return Promise.reject(new Error('Synthetic load error'))
      }
      return get(url, config)
    })

    renderRosterImport()

    expect(screen.getByText('Loading participant import…')).toBeInTheDocument()
    expect(await screen.findByRole('alert')).toHaveTextContent('Could not load participant import workspace.')
    expect(screen.queryByLabelText(/UTF-8 CSV file/i)).not.toBeInTheDocument()
    await user.click(screen.getByRole('button', { name: 'Retry participant import' }))
    expect(await screen.findByLabelText(/UTF-8 CSV file/i)).toBeInTheDocument()
  })

  it('auto-suggests Japanese/English headers locally, allows status filtering, submits preview, and resolves no-email without inline email editing', async () => {
    const user = userEvent.setup()
    apiClient.post.mockResolvedValueOnce({
      data: {
        preview: {
          id: 77,
          source_scope: 'gi',
          status: 'previewed',
          active: true,
          revision: 1,
          counts: { total: 2, ready: 1, repeated: 0, excluded: 0, review: 1, invalid: 0, no_email: 0 },
        },
        rows: [
          { id: 101, row_number: 1, outcome: 'ready', display_name: '田中 太郎', email: 'taro@example.test', email_choice: 'use_email', has_member_id: true, has_registration_number: false, resolvable_for_no_email: false },
          { id: 102, row_number: 2, outcome: 'review', reason_code: 'missing_email', display_name: 'José Cruz', email: null, email_choice: 'needs_resolution', has_member_id: true, has_registration_number: false, resolvable_for_no_email: true },
        ],
        pagination: { page: 1, per_page: 50, total_count: 2, total_pages: 1 },
      },
    })
    apiClient.patch.mockResolvedValueOnce({ data: { preview: { id: 77 } } })

    renderRosterImport()

    expect(await screen.findByRole('heading', { name: 'Copa de Marianas 2027' })).toBeInTheDocument()
    expect(screen.getByRole('navigation', { name: 'Event workspace' })).toBeInTheDocument()

    const csvText = '\uFEFF氏名,メールアドレス,会員ID,ステータス\n田中 太郎,taro@example.test,0001,Confirmed\nJosé Cruz,,0002,Confirmed\n'
    const bytes = new TextEncoder().encode(csvText)
    const file = new File([bytes], 'copa_gi.csv', { type: 'text/csv' })
    file.arrayBuffer = async () => bytes.buffer

    const input = screen.getByLabelText(/UTF-8 CSV file/i)
    await user.upload(input, file)

    await waitFor(() => expect(screen.getByText(/Detected 4 columns and 2 data rows locally/i)).toBeInTheDocument())
    expect(screen.getByLabelText(/Full name \(required\)/i)).toHaveValue('0')
    expect(screen.getByLabelText(/Email \(optional\)/i)).toHaveValue('1')
    expect(screen.getByLabelText(/Stable Member ID/i)).toHaveValue('2')
    expect(screen.getByLabelText(/Eligibility Status/i)).toHaveValue('3')

    await user.click(screen.getByRole('button', { name: /Build preview/i }))

    await waitFor(() => expect(screen.getByText('田中 太郎')).toBeInTheDocument())
    expect(screen.getByText('José Cruz')).toBeInTheDocument()
    // No inline email editor input exists
    expect(screen.queryByRole('textbox', { name: /email/i })).not.toBeInTheDocument()

    await user.click(screen.getByRole('button', { name: /Issue all missing\/invalid in view without email/i }))
    await waitFor(() => expect(apiClient.patch).toHaveBeenCalledWith(
      '/organizer/events/11/roster_import_previews/77/resolve_no_email',
      { row_ids: [102], choice: 'issue_without_email' },
      {}
    ))
  })
})
