import { describe, it, expect, vi, beforeEach } from 'vitest'
import { render, screen, waitFor, act } from '@testing-library/react'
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

let mockIdentity
let mockVisit
let activeControllers

const mockCurrent = () => true
const mockBeginRequest = () => {
  const controller = new AbortController()
  activeControllers.push(controller)
  return {
    controller,
    config: { signal: controller.signal },
    current: () => !controller.signal.aborted,
    release: vi.fn(),
  }
}

vi.mock('../../hooks/useOrganizerContext', () => ({
  useOrganizerIdentity: () => mockIdentity,
  useOrganizerPageVisit: () => mockVisit,
  useOrganizerRequests: () => ({
    current: mockCurrent,
    beginRequest: mockBeginRequest,
  }),
}))

vi.mock('../../hooks/useLaunchCapabilities', () => ({
  default: () => ({}),
}))

function createDeferred() {
  let resolve
  let reject
  const promise = new Promise((res, rej) => {
    resolve = res
    reject = rej
  })
  return { promise, resolve, reject }
}

function makeCsvFile(text, name = 'copa_gi.csv', arrayBufferImpl = null) {
  const bytes = new TextEncoder().encode(text)
  const file = new File([bytes], name, { type: 'text/csv' })
  file.arrayBuffer = arrayBufferImpl || (async () => bytes.buffer)
  return file
}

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
    activeControllers = []
    mockIdentity = {
      accountKey: 'actor-1',
      owner: 'actor-1',
      organizationId: '1',
      ready: true,
      authContext: { ready: true, userId: 'actor-1' },
    }
    mockVisit = { active: true, generation: 0 }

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

  it.each([401, 403, 404])('clears loading and shows retry alert when initial workspace load returns %i', async status => {
    const user = userEvent.setup()
    const baseGet = apiClient.get.getMockImplementation()
    let failOnce = true
    apiClient.get.mockImplementation((url, config) => {
      if (url.endsWith('/roster_import_previews') && failOnce) {
        failOnce = false
        return Promise.reject({
          response: { status, data: { error: `Handled ${status} roster access error` } },
        })
      }
      return baseGet(url, config)
    })

    renderRosterImport()

    expect(await screen.findByRole('alert')).toHaveTextContent(`Handled ${status} roster access error`)
    expect(screen.queryByText('Loading participant import…')).not.toBeInTheDocument()
    expect(screen.queryByLabelText(/UTF-8 CSV file/i)).not.toBeInTheDocument()
    const retryBtn = screen.getByRole('button', { name: 'Retry participant import' })
    expect(retryBtn).toBeEnabled()

    await user.click(retryBtn)
    expect(await screen.findByLabelText(/UTF-8 CSV file/i)).toBeInTheDocument()
  })

  it('starts source and accepted statuses unselected, clears selections on file or status column change, preserves XLSX instructions, and submits inspected FormData with eligible statuses', async () => {
    const user = userEvent.setup()
    let submittedFormData = null
    apiClient.post.mockImplementationOnce((_url, body) => {
      submittedFormData = body
      return Promise.resolve({
        data: {
          preview: {
            id: 77,
            source_scope: 'gi',
            status: 'previewed',
            active: true,
            revision: 1,
            counts: { total: 3, ready: 1, repeated: 0, excluded: 1, review: 1, invalid: 0, no_email: 0 },
          },
          rows: [
            { id: 101, row_number: 1, outcome: 'ready', display_name: '田中 太郎', email: 'taro@example.test', email_choice: 'use_email', has_member_id: true, has_registration_number: false, resolvable_for_no_email: false },
            { id: 102, row_number: 2, outcome: 'review', reason_code: 'missing_email', display_name: 'Maria Santos', email: null, email_choice: 'needs_resolution', has_member_id: true, has_registration_number: false, resolvable_for_no_email: true },
            { id: 103, row_number: 3, outcome: 'excluded', reason_code: 'status_excluded', display_name: 'José Cruz', email: null, email_choice: 'none', has_member_id: true, has_registration_number: false, resolvable_for_no_email: false },
          ],
          pagination: { page: 1, per_page: 50, total_count: 3, total_pages: 1 },
        },
      })
    })
    apiClient.patch.mockResolvedValueOnce({ data: { preview: { id: 77 } } })

    renderRosterImport()

    expect(await screen.findByRole('heading', { name: 'Copa de Marianas 2027' })).toBeInTheDocument()
    expect(screen.getByRole('navigation', { name: 'Event workspace' })).toBeInTheDocument()
    expect(screen.getByText(/Exporting from Excel, Numbers, or LibreOffice \(XLSX\)/i)).toBeInTheDocument()

    // Source scope starts unselected
    const sourceSelect = screen.getByLabelText(/Authoritative file source/i)
    expect(sourceSelect).toHaveValue('')

    const csvText = '\uFEFF氏名,メールアドレス,会員ID,ステータス\n田中 太郎,taro@example.test,0001,Confirmed\nMaria Santos,,0002,Confirmed\nJosé Cruz,,0003,Cancelled\n'
    await user.upload(screen.getByLabelText(/UTF-8 CSV file/i), makeCsvFile(csvText))

    await waitFor(() => expect(screen.getByText(/Detected 4 columns and 3 data rows locally/i)).toBeInTheDocument())
    expect(screen.getByLabelText(/Full name \(required\)/i)).toHaveValue('0')
    expect(screen.getByLabelText(/Email \(optional\)/i)).toHaveValue('1')
    expect(screen.getByLabelText(/Stable Member ID/i)).toHaveValue('2')
    expect(screen.getByLabelText(/Eligibility Status/i)).toHaveValue('3')

    // Accepted statuses start UNCHECKED (no unsafe auto-accept) and Build preview is disabled
    const confirmedCheckbox = screen.getByRole('checkbox', { name: /Confirmed/i })
    const cancelledCheckbox = screen.getByRole('checkbox', { name: /Cancelled/i })
    expect(confirmedCheckbox).not.toBeChecked()
    expect(cancelledCheckbox).not.toBeChecked()
    expect(screen.getByRole('button', { name: /Build preview/i })).toBeDisabled()

    // Select Confirmed status only -> still disabled until Gi/No-Gi is chosen
    await user.click(confirmedCheckbox)
    expect(confirmedCheckbox).toBeChecked()
    expect(screen.getByRole('button', { name: /Build preview/i })).toBeDisabled()

    // Changing status column clears accepted statuses
    await user.selectOptions(screen.getByLabelText(/Eligibility Status/i), '')
    await user.selectOptions(screen.getByLabelText(/Eligibility Status/i), '3')
    expect(screen.getByRole('checkbox', { name: /Confirmed/i })).not.toBeChecked()

    // Explicitly choose Gi AND Confirmed -> Build preview enables
    await user.selectOptions(sourceSelect, 'gi')
    await user.click(screen.getByRole('checkbox', { name: /Confirmed/i }))
    expect(screen.getByRole('button', { name: /Build preview/i })).toBeEnabled()

    // Changing the file clears source selection and accepted statuses
    await user.upload(screen.getByLabelText(/UTF-8 CSV file/i), makeCsvFile(csvText, 'second.csv'))
    await waitFor(() => expect(sourceSelect).toHaveValue(''))
    expect(screen.getByRole('checkbox', { name: /Confirmed/i })).not.toBeChecked()

    // Re-select genuinely and submit
    await user.selectOptions(sourceSelect, 'gi')
    await user.click(screen.getByRole('checkbox', { name: /Confirmed/i }))
    await user.click(screen.getByRole('button', { name: /Build preview/i }))

    await waitFor(() => expect(screen.getByText('田中 太郎')).toBeInTheDocument())
    expect(submittedFormData).toBeInstanceOf(FormData)
    expect(submittedFormData.get('csv_file')).toBeInstanceOf(File)
    expect(submittedFormData.get('csv_file').name).toBe('second.csv')
    expect(submittedFormData.get('source_scope')).toBe('gi')
    expect(JSON.parse(submittedFormData.get('mapping'))).toEqual({
      name_mode: 'full',
      name_order: 'given_first',
      full_name_column: '0',
      given_name_column: '',
      family_name_column: '',
      email_column: '1',
      member_id_column: '2',
      registration_number_column: '',
      status_column: '3',
    })
    expect(JSON.parse(submittedFormData.get('accepted_statuses'))).toEqual(['Confirmed'])
    expect(submittedFormData.get('eligible_only_confirmed')).toBe('false')

    expect(screen.getByText('Maria Santos')).toBeInTheDocument()
    expect(screen.getByText('José Cruz')).toBeInTheDocument()
    expect(screen.queryByRole('textbox', { name: /email/i })).not.toBeInTheDocument()
    // Cancelled row is excluded and cannot be selected for no-email resolution
    expect(screen.getByRole('checkbox', { name: 'Select row 2' })).toBeInTheDocument()
    expect(screen.queryByRole('checkbox', { name: 'Select row 3' })).not.toBeInTheDocument()

    // Accessible filter buttons expose aria-pressed
    const allFilter = screen.getByRole('button', { name: /All \(3\)/i })
    const reviewFilter = screen.getByRole('button', { name: /^review$/i })
    expect(allFilter).toHaveAttribute('aria-pressed', 'true')
    expect(reviewFilter).toHaveAttribute('aria-pressed', 'false')

    await user.click(screen.getByRole('button', { name: /Issue all missing\/invalid in view without email/i }))
    await waitFor(() => expect(apiClient.patch).toHaveBeenCalledWith(
      '/organizer/events/11/roster_import_previews/77/resolve_no_email',
      { row_ids: [102], choice: 'issue_without_email' },
      expect.objectContaining({ signal: expect.any(AbortSignal) })
    ))
  })

  it('preserves a leading comma-only header record and non-breaking space status values in local inspection and submission', async () => {
    const user = userEvent.setup()
    let submittedFormData = null
    apiClient.post.mockImplementationOnce((_url, body) => {
      submittedFormData = body
      return Promise.resolve({
        data: {
          preview: {
            id: 78,
            source_scope: 'gi',
            status: 'previewed',
            active: true,
            revision: 1,
            counts: { total: 1, ready: 1, repeated: 0, excluded: 0, review: 0, invalid: 0, no_email: 0 },
          },
          rows: [
            { id: 201, row_number: 1, outcome: 'ready', display_name: 'Alice Cruz', email: 'alice@example.test', email_choice: 'use_email', has_member_id: false, has_registration_number: false, resolvable_for_no_email: false },
          ],
          pagination: { page: 1, per_page: 50, total_count: 1, total_pages: 1 },
        },
      })
    })

    renderRosterImport()
    const input = await screen.findByLabelText(/UTF-8 CSV file/i)

    // Leading comma-only record stays the 2-column header (2 data rows follow), matching Rails
    await user.upload(input, makeCsvFile(',\nFull Name,Email\nAlice Cruz,alice@example.test\n', 'leading_comma.csv'))
    await waitFor(() => expect(screen.getByText(/Detected 2 columns and 2 data rows locally/i)).toBeInTheDocument())
    expect(screen.getByLabelText(/Full name \(required\)/i)).toHaveValue('')

    // Status with non-breaking space keeps the exact value Rails String#strip retains
    await user.upload(input, makeCsvFile('Full Name,Email,Status\nAlice Cruz,alice@example.test,Confirmed\u00A0\n', 'nbsp_status.csv'))
    await waitFor(() => expect(screen.getByText(/Detected 3 columns and 1 data rows locally/i)).toBeInTheDocument())
    const nbspCheckbox = screen.getByRole('checkbox', { name: /Confirmed/i })
    await user.selectOptions(screen.getByLabelText(/Authoritative file source/i), 'gi')
    await user.click(nbspCheckbox)
    await user.click(screen.getByRole('button', { name: /Build preview/i }))

    await waitFor(() => expect(submittedFormData).not.toBeNull())
    expect(JSON.parse(submittedFormData.get('accepted_statuses'))).toEqual(['Confirmed\u00A0'])
  })

  it('fences a stale pending file read when replaced by a newer file without clearing', async () => {
    const user = userEvent.setup()
    renderRosterImport()
    const input = await screen.findByLabelText(/UTF-8 CSV file/i)

    const slowDeferred = createDeferred()
    const slowFile = makeCsvFile('Full Name,Email\nStale Athlete,stale@example.test\n', 'slow.csv', () => slowDeferred.promise)
    const fastFile = makeCsvFile('Full Name,Email,Status\nFresh Athlete,fresh@example.test,Confirmed\n', 'fast.csv')

    await user.upload(input, slowFile)
    await user.upload(input, fastFile)

    await waitFor(() => expect(screen.getByText(/Detected 3 columns and 1 data rows locally/i)).toBeInTheDocument())
    expect(screen.getByRole('checkbox', { name: /Confirmed/i })).toBeInTheDocument()

    // Resolve slow.csv while fast.csv remains selected -> fast.csv mapping must stay visible
    const staleBytes = new TextEncoder().encode('Full Name,Email\nStale Athlete,stale@example.test\n')
    await act(async () => {
      slowDeferred.resolve(staleBytes.buffer)
      await Promise.resolve()
    })
    expect(screen.getByText(/Detected 3 columns and 1 data rows locally/i)).toBeInTheDocument()
    expect(screen.getByRole('checkbox', { name: /Confirmed/i })).toBeInTheDocument()
  })

  it('fences a file read that resolves after clicking Clear file while reading is pending', async () => {
    const user = userEvent.setup()
    renderRosterImport()
    const input = await screen.findByLabelText(/UTF-8 CSV file/i)

    const slowDeferred = createDeferred()
    const slowFile = makeCsvFile('Full Name,Email\nCleared Athlete,cleared@example.test\n', 'slow_clear.csv', () => slowDeferred.promise)

    await user.upload(input, slowFile)
    expect(await screen.findByText('Reading CSV locally…')).toBeInTheDocument()
    await user.click(screen.getByRole('button', { name: /Clear file/i }))
    expect(screen.queryByText('Reading CSV locally…')).not.toBeInTheDocument()

    const staleBytes = new TextEncoder().encode('Full Name,Email\nCleared Athlete,cleared@example.test\n')
    await act(async () => {
      slowDeferred.resolve(staleBytes.buffer)
      await Promise.resolve()
    })
    expect(screen.queryByText(/Detected/i)).not.toBeInTheDocument()
    expect(screen.queryByText('Reading CSV locally…')).not.toBeInTheDocument()
  })

  it('aborts and fences late row filter responses across filter switches and discard, and clears private state on org/account remount', async () => {
    const user = userEvent.setup()
    const slowReady = createDeferred()
    const fastReview = createDeferred()

    const baseGet = apiClient.get.getMockImplementation()
    apiClient.get.mockImplementation((url, config) => {
      if (url === '/organizer/events/11/roster_import_previews') {
        return Promise.resolve({
          data: {
            intake_enabled: true,
            previews: [{
              id: 77, source_scope: 'gi', status: 'previewed', active: true, revision: 1,
              counts: { total: 2, ready: 1, repeated: 0, excluded: 0, review: 1, invalid: 0, no_email: 0 },
            }],
          },
        })
      }
      if (url === '/organizer/events/11/roster_import_previews/77' && config?.params?.outcome === 'ready') {
        return slowReady.promise
      }
      if (url === '/organizer/events/11/roster_import_previews/77' && config?.params?.outcome === 'review') {
        return fastReview.promise
      }
      return baseGet(url, config)
    })
    apiClient.delete.mockResolvedValueOnce({ data: { preview: { id: 77, status: 'invalidated', active: false } } })

    renderRosterImport()
    await waitFor(() => expect(screen.getByText('田中 太郎')).toBeInTheDocument())

    const readyTab = screen.getByRole('button', { name: /^ready$/i })
    const reviewTab = screen.getByRole('button', { name: /^review$/i })

    // Trigger slow 'ready' request, then switch to 'review' -> ready request must be aborted
    await user.click(readyTab)
    expect(readyTab).toHaveAttribute('aria-pressed', 'true')
    const readyController = activeControllers[activeControllers.length - 1]

    await user.click(reviewTab)
    expect(readyController.signal.aborted).toBe(true)
    expect(reviewTab).toHaveAttribute('aria-pressed', 'true')
    expect(readyTab).toHaveAttribute('aria-pressed', 'false')

    await act(async () => {
      fastReview.resolve({
        data: {
          preview: {
            id: 77, source_scope: 'gi', status: 'previewed', active: true, revision: 1,
            counts: { total: 2, ready: 1, repeated: 0, excluded: 0, review: 1, invalid: 0, no_email: 0 },
          },
          rows: [{ id: 102, row_number: 2, outcome: 'review', reason_code: 'missing_email', display_name: 'Review Only Athlete', email: null, email_choice: 'needs_resolution', has_member_id: true, has_registration_number: false, resolvable_for_no_email: true }],
          pagination: { page: 1, per_page: 50, total_count: 1, total_pages: 1 },
        },
      })
    })
    expect(await screen.findByText('Review Only Athlete')).toBeInTheDocument()

    // Late resolution of stale 'ready' response must NOT overwrite 'review' rows
    await act(async () => {
      slowReady.resolve({
        data: {
          preview: {
            id: 77, source_scope: 'gi', status: 'previewed', active: true, revision: 1,
            counts: { total: 2, ready: 1, repeated: 0, excluded: 0, review: 1, invalid: 0, no_email: 0 },
          },
          rows: [{ id: 101, row_number: 1, outcome: 'ready', display_name: 'Stale Ready Row', email: 'stale@example.test', email_choice: 'use_email', has_member_id: true, has_registration_number: false, resolvable_for_no_email: false }],
          pagination: { page: 1, per_page: 50, total_count: 1, total_pages: 1 },
        },
      })
    })
    expect(screen.getByText('Review Only Athlete')).toBeInTheDocument()
    expect(screen.queryByText('Stale Ready Row')).not.toBeInTheDocument()

    // Pending filter fetch disables stale row actions; failed filter fetch keeps displayed rows associated with their original filter
    const failingReady = createDeferred()
    apiClient.get.mockImplementation((url, config) => {
      if (url === '/organizer/events/11/roster_import_previews/77' && config?.params?.outcome === 'ready') {
        return failingReady.promise
      }
      return baseGet(url, config)
    })
    await user.click(readyTab)
    expect(screen.getByText('Loading preview rows…')).toBeInTheDocument()
    expect(screen.getByRole('checkbox', { name: 'Select row 2' })).toBeDisabled()
    expect(screen.getByRole('button', { name: /Issue all missing\/invalid in view without email/i })).toBeDisabled()

    await act(async () => {
      failingReady.reject({ response: { data: { error: 'Temporary filter load failure' } } })
      await Promise.resolve()
    })
    expect(await screen.findByRole('alert')).toHaveTextContent('Temporary filter load failure')
    expect(reviewTab).toHaveAttribute('aria-pressed', 'true')
    expect(readyTab).toHaveAttribute('aria-pressed', 'false')
    expect(screen.getByText('Review Only Athlete')).toBeInTheDocument()
    expect(screen.getByRole('checkbox', { name: 'Select row 2' })).toBeEnabled()
    expect(screen.getByRole('button', { name: /Issue all missing\/invalid in view without email/i })).toBeEnabled()

    // Discard clears preview and rows
    await user.click(screen.getByRole('button', { name: /Discard preview/i }))
    await waitFor(() => expect(screen.queryByText('Review Only Athlete')).not.toBeInTheDocument())
  })

  it('clears visible private rows immediately before new workspace requests resolve on organization and account changes', async () => {
    const baseGet = apiClient.get.getMockImplementation()
    apiClient.get.mockImplementation((url, config) => {
      if (url === '/organizer/events/11/roster_import_previews') {
        return Promise.resolve({
          data: {
            intake_enabled: true,
            previews: [{
              id: 77, source_scope: 'gi', status: 'previewed', active: true, revision: 1,
              counts: { total: 2, ready: 1, repeated: 0, excluded: 0, review: 1, invalid: 0, no_email: 0 },
            }],
          },
        })
      }
      return baseGet(url, config)
    })

    const { rerender } = renderRosterImport()
    expect(await screen.findByText('田中 太郎')).toBeInTheDocument()

    // Switch organization while private rows are still visible and hold new workspace requests pending
    const org2EventDeferred = createDeferred()
    const org2PreviewsDeferred = createDeferred()
    mockIdentity = { ...mockIdentity, organizationId: '2' }
    apiClient.get.mockImplementation(url => {
      if (url === '/organizer/organizations') return Promise.resolve({ data: [{ id: 2, name: 'Org 2', role: 'owner' }] })
      if (url === '/organizer/events/11') return org2EventDeferred.promise
      if (url === '/organizer/events/11/roster_import_previews') return org2PreviewsDeferred.promise
      return Promise.resolve({ data: {} })
    })
    rerender(
      <MemoryRouter initialEntries={['/dashboard/events/11/roster-import']}>
        <Routes>
          <Route path="/dashboard/events/:id/roster-import" element={<RosterImportPage />} />
        </Routes>
      </MemoryRouter>
    )
    // Old private rows disappear immediately while Org 2 requests are still pending
    expect(screen.queryByText('田中 太郎')).not.toBeInTheDocument()
    expect(screen.getByText('Loading participant import…')).toBeInTheDocument()

    await act(async () => {
      org2EventDeferred.resolve({ data: { id: 11, title: 'Org 2 Event', permissions: { manage_attendees: true } } })
      org2PreviewsDeferred.resolve({
        data: {
          intake_enabled: true,
          previews: [{
            id: 77, source_scope: 'gi', status: 'previewed', active: true, revision: 1,
            counts: { total: 2, ready: 1, repeated: 0, excluded: 0, review: 1, invalid: 0, no_email: 0 },
          }],
        },
      })
    })
    expect(await screen.findByRole('heading', { name: 'Org 2 Event' })).toBeInTheDocument()

    // Load a visible private row again under Org 2, then switch account identity within the SAME organization
    apiClient.get.mockImplementation((url, config) => {
      if (url === '/organizer/organizations') return Promise.resolve({ data: [{ id: 2, name: 'Org 2', role: 'owner' }] })
      if (url === '/organizer/events/11') return Promise.resolve({ data: { id: 11, title: 'Org 2 Event', permissions: { manage_attendees: true } } })
      if (url === '/organizer/events/11/roster_import_previews') {
        return Promise.resolve({
          data: {
            intake_enabled: true,
            previews: [{
              id: 77, source_scope: 'gi', status: 'previewed', active: true, revision: 1,
              counts: { total: 2, ready: 1, repeated: 0, excluded: 0, review: 1, invalid: 0, no_email: 0 },
            }],
          },
        })
      }
      return baseGet(url, config)
    })
    mockIdentity = { ...mockIdentity, accountKey: 'actor-1b', owner: 'actor-1b', authContext: { ready: true, userId: 'actor-1b' } }
    rerender(
      <MemoryRouter initialEntries={['/dashboard/events/11/roster-import']}>
        <Routes>
          <Route path="/dashboard/events/:id/roster-import" element={<RosterImportPage />} />
        </Routes>
      </MemoryRouter>
    )
    expect(await screen.findByText('田中 太郎')).toBeInTheDocument()

    const actor2EventDeferred = createDeferred()
    const actor2PreviewsDeferred = createDeferred()
    mockIdentity = { ...mockIdentity, accountKey: 'actor-2', owner: 'actor-2', authContext: { ready: true, userId: 'actor-2' } }
    apiClient.get.mockImplementation(url => {
      if (url === '/organizer/organizations') return Promise.resolve({ data: [{ id: 2, name: 'Org 2', role: 'owner' }] })
      if (url === '/organizer/events/11') return actor2EventDeferred.promise
      if (url === '/organizer/events/11/roster_import_previews') return actor2PreviewsDeferred.promise
      return Promise.resolve({ data: {} })
    })
    rerender(
      <MemoryRouter initialEntries={['/dashboard/events/11/roster-import']}>
        <Routes>
          <Route path="/dashboard/events/:id/roster-import" element={<RosterImportPage />} />
        </Routes>
      </MemoryRouter>
    )
    // Old private rows disappear immediately on account switch within the same org before requests resolve
    expect(screen.queryByText('田中 太郎')).not.toBeInTheDocument()
    expect(screen.getByText('Loading participant import…')).toBeInTheDocument()

    await act(async () => {
      actor2EventDeferred.resolve({ data: { id: 11, title: 'Org 2 Actor 2 Event', permissions: { manage_attendees: true } } })
      actor2PreviewsDeferred.resolve({ data: { intake_enabled: true, previews: [] } })
    })
    expect(await screen.findByRole('heading', { name: 'Org 2 Actor 2 Event' })).toBeInTheDocument()
    expect(screen.queryByText('田中 太郎')).not.toBeInTheDocument()
  })

  it('reconciles committed no-email updates across same-preview filter and page transitions, preserves selection during pending refresh, and fences pending row GETs on replacement, discard, and remount', async () => {
    const user = userEvent.setup()
    const baseGet = apiClient.get.getMockImplementation()

    const preview77 = {
      id: 77,
      source_scope: 'gi',
      status: 'previewed',
      active: true,
      revision: 1,
      counts: { total: 3, ready: 1, repeated: 0, excluded: 0, review: 2, invalid: 0, no_email: 0 },
    }
    const preview77Rev2 = {
      ...preview77,
      revision: 2,
      counts: { total: 3, ready: 2, repeated: 0, excluded: 0, review: 1, invalid: 0, no_email: 1 },
    }
    const reviewRows77 = [
      { id: 102, row_number: 2, outcome: 'review', reason_code: 'missing_email', display_name: 'Old Review Athlete', email: null, email_choice: 'needs_resolution', has_member_id: true, has_registration_number: false, resolvable_for_no_email: true },
      { id: 103, row_number: 3, outcome: 'review', reason_code: 'missing_email', display_name: 'Second Review Athlete', email: null, email_choice: 'needs_resolution', has_member_id: true, has_registration_number: false, resolvable_for_no_email: true },
    ]
    const readyRows77 = [
      { id: 101, row_number: 1, outcome: 'ready', display_name: 'Current Ready Athlete', email: 'ready@example.test', email_choice: 'use_email', has_member_id: true, has_registration_number: false, resolvable_for_no_email: false },
    ]
    const readyRows77Rev2 = [
      ...readyRows77,
      { id: 102, row_number: 2, outcome: 'ready', reason_code: 'missing_email', display_name: 'Old Review Athlete', email: null, email_choice: 'issue_without_email', has_member_id: true, has_registration_number: false, resolvable_for_no_email: true },
    ]

    // Scenario A: Filter switch during in-flight PATCH keeps new filter and reconciles committed totals/rows when PATCH commits
    const patchAfterFilter = createDeferred()
    let readyGetCount = 0
    apiClient.patch.mockReturnValueOnce(patchAfterFilter.promise)
    apiClient.get.mockImplementation((url, config) => {
      if (url === '/organizer/events/11/roster_import_previews') {
        return Promise.resolve({ data: { intake_enabled: true, previews: [preview77] } })
      }
      if (url === '/organizer/events/11/roster_import_previews/77') {
        if (config?.params?.outcome === 'ready') {
          readyGetCount += 1
          if (readyGetCount === 1) {
            return Promise.resolve({
              data: { preview: preview77, rows: readyRows77, pagination: { page: 1, per_page: 50, total_count: 1, total_pages: 1 } },
            })
          }
          return Promise.resolve({
            data: { preview: preview77Rev2, rows: readyRows77Rev2, pagination: { page: 1, per_page: 50, total_count: 2, total_pages: 1 } },
          })
        }
        return Promise.resolve({
          data: { preview: preview77, rows: reviewRows77, pagination: { page: 1, per_page: 50, total_count: 2, total_pages: 1 } },
        })
      }
      return baseGet(url, config)
    })

    const { rerender } = renderRosterImport()
    await waitFor(() => expect(screen.getByText('Old Review Athlete')).toBeInTheDocument())

    const reviewTab = screen.getByRole('button', { name: /^review$/i })
    const readyTab = screen.getByRole('button', { name: /^ready$/i })
    await user.click(reviewTab)
    await waitFor(() => expect(reviewTab).toHaveAttribute('aria-pressed', 'true'))

    // Start slow PATCH on 'review' filter
    await user.click(screen.getByRole('checkbox', { name: 'Select row 2' }))
    await user.click(screen.getByRole('button', { name: /Issue selected without email \(1\)/i }))

    // Switch filter to 'ready' while PATCH is still pending -> initial pre-commit 'ready' loads
    await user.click(readyTab)
    expect(readyTab).toHaveAttribute('aria-pressed', 'true')
    expect(await screen.findByText('Current Ready Athlete')).toBeInTheDocument()
    expect(readyGetCount).toBe(1)

    // When PATCH commits, it reconciles the CURRENT 'ready' filter with post-commit totals/rows without restoring 'review'
    await act(async () => {
      patchAfterFilter.resolve({ data: { preview: preview77Rev2 } })
      await Promise.resolve()
    })
    await waitFor(() => expect(readyGetCount).toBe(2))
    expect(readyTab).toHaveAttribute('aria-pressed', 'true')
    expect(screen.getByText(/rev 2/i)).toBeInTheDocument()
    expect(screen.getByText('Current Ready Athlete')).toBeInTheDocument()
    expect(screen.getByText('Issue without email')).toBeInTheDocument()
    expect(screen.getByText(/Marked 1 row\(s\) as Issue without email\./i)).toBeInTheDocument()

    // Scenario A2: Page transition during in-flight PATCH reconciles committed totals/rows on the target page
    const preview77Page51Rev2 = {
      ...preview77Rev2,
      revision: 2,
      counts: { total: 51, ready: 50, repeated: 0, excluded: 0, review: 1, invalid: 0, no_email: 1 },
    }
    const preview77Page51Rev3 = {
      ...preview77Page51Rev2,
      revision: 3,
      counts: { total: 51, ready: 51, repeated: 0, excluded: 0, review: 0, invalid: 0, no_email: 2 },
    }
    const page1Rows51 = [
      {
        id: 102,
        row_number: 2,
        outcome: 'ready',
        display_name: 'Old Review Athlete',
        email: null,
        email_choice: 'issue_without_email',
        has_member_id: true,
        has_registration_number: false,
        resolvable_for_no_email: true,
      },
      {
        id: 103,
        row_number: 3,
        outcome: 'review',
        display_name: 'Second Review Athlete',
        email: null,
        email_choice: 'needs_resolution',
        has_member_id: true,
        has_registration_number: false,
        resolvable_for_no_email: true,
      },
    ]
    const page2Rows51 = [
      {
        id: 104,
        row_number: 51,
        outcome: 'ready',
        display_name: 'Page 2 Athlete',
        email: 'page2@example.test',
        email_choice: 'use_email',
        has_member_id: true,
        has_registration_number: false,
        resolvable_for_no_email: false,
      },
    ]
    let page2GetCount = 0
    apiClient.get.mockImplementation((url, config) => {
      if (url === '/organizer/events/11/roster_import_previews/77') {
        if (config?.params?.page === 2) {
          page2GetCount += 1
          return Promise.resolve({
            data: {
              preview: page2GetCount === 1 ? preview77Page51Rev2 : preview77Page51Rev3,
              rows: page2Rows51,
              pagination: { page: 2, per_page: 50, total_count: 51, total_pages: 2 },
            },
          })
        }
        return Promise.resolve({
          data: {
            preview: preview77Page51Rev2,
            rows: page1Rows51,
            pagination: { page: 1, per_page: 50, total_count: 51, total_pages: 2 },
          },
        })
      }
      return baseGet(url, config)
    })
    await user.click(screen.getByRole('button', { name: /All \(3\)/i }))
    expect(await screen.findByText('Second Review Athlete')).toBeInTheDocument()

    const patchAfterPage = createDeferred()
    apiClient.patch.mockReturnValueOnce(patchAfterPage.promise)
    await user.click(screen.getByRole('checkbox', { name: 'Select row 3' }))
    await user.click(screen.getByRole('button', { name: /Issue selected without email \(1\)/i }))

    await user.click(screen.getByRole('button', { name: 'Next' }))
    expect(await screen.findByText('Page 2 Athlete')).toBeInTheDocument()
    expect(page2GetCount).toBe(1)

    await act(async () => {
      patchAfterPage.resolve({ data: { preview: preview77Page51Rev3 } })
      await Promise.resolve()
    })
    await waitFor(() => expect(page2GetCount).toBe(2))
    expect(screen.getByText('Page 2 Athlete')).toBeInTheDocument()
    expect(screen.getByText(/Page 2 of 2/i)).toBeInTheDocument()
    expect(screen.getByText(/rev 3/i)).toBeInTheDocument()
    expect(screen.getByRole('button', { name: /All \(51\)/i })).toBeInTheDocument()

    // Scenario B: Successful PATCH followed by pending refresh GET preserves row 3 selection AND applies refreshed rows
    const refreshAfterPatch = createDeferred()
    let reviewRefreshCalls = 0
    apiClient.get.mockImplementation((url, config) => {
      if (url === '/organizer/events/11/roster_import_previews/77' && config?.params?.outcome === 'review') {
        reviewRefreshCalls += 1
        if (reviewRefreshCalls === 1) {
          return Promise.resolve({
            data: { preview: preview77, rows: reviewRows77, pagination: { page: 1, per_page: 50, total_count: 2, total_pages: 1 } },
          })
        }
        return refreshAfterPatch.promise
      }
      return baseGet(url, config)
    })

    await user.click(reviewTab)
    expect(await screen.findByText('Old Review Athlete')).toBeInTheDocument()

    apiClient.patch.mockResolvedValueOnce({ data: { preview: preview77Rev2 } })
    await user.click(screen.getByRole('checkbox', { name: 'Select row 2' }))
    await user.click(screen.getByRole('button', { name: /Issue selected without email \(1\)/i }))

    // Wait until the PATCH succeeded and the post-PATCH refresh GET is pending
    await waitFor(() => expect(reviewRefreshCalls).toBe(2))
    expect(screen.getByText('Loading preview rows…')).toBeInTheDocument()
    expect(screen.getByRole('checkbox', { name: 'Select row 2' })).toBeDisabled()
    expect(screen.getByRole('checkbox', { name: 'Select row 3' })).toBeEnabled()

    // Select row 3 while the post-PATCH refresh GET is pending
    await user.click(screen.getByRole('checkbox', { name: 'Select row 3' }))
    expect(screen.getByRole('checkbox', { name: 'Select row 3' })).toBeChecked()

    // Resolve the refresh GET with updated rows (row 2 resolved/removed, row 3 remains)
    await act(async () => {
      refreshAfterPatch.resolve({
        data: {
          preview: preview77Rev2,
          rows: [reviewRows77[1]],
          pagination: { page: 1, per_page: 50, total_count: 1, total_pages: 1 },
        },
      })
      await Promise.resolve()
    })

    expect(screen.queryByText('Old Review Athlete')).not.toBeInTheDocument()
    expect(screen.getByText('Second Review Athlete')).toBeInTheDocument()
    expect(screen.getByText(/rev 2/i)).toBeInTheDocument()
    expect(screen.getByRole('checkbox', { name: 'Select row 3' })).toBeChecked()
    expect(screen.getByText(/Marked 1 row\(s\) as Issue without email\./i)).toBeInTheDocument()
    expect(screen.getByRole('button', { name: /Issue selected without email \(1\)/i })).toBeEnabled()

    // Scenario C: Start a real pending row GET on preview 77 before replacing with preview 88
    const delayedRows77 = createDeferred()
    let scenarioCRowsDeferredUsed = false
    apiClient.get.mockImplementation((url, config) => {
      if (url === '/organizer/events/11/roster_import_previews/77' && config?.params?.outcome === 'ready') {
        scenarioCRowsDeferredUsed = true
        return delayedRows77.promise
      }
      return baseGet(url, config)
    })
    apiClient.post.mockResolvedValueOnce({
      data: {
        preview: {
          id: 88,
          source_scope: 'no_gi',
          status: 'previewed',
          active: true,
          revision: 1,
          counts: { total: 1, ready: 1, repeated: 0, excluded: 0, review: 0, invalid: 0, no_email: 0 },
        },
        rows: [
          { id: 201, row_number: 1, outcome: 'ready', display_name: 'Fresh Preview 88 Athlete', email: 'fresh88@example.test', email_choice: 'use_email', has_member_id: true, has_registration_number: false, resolvable_for_no_email: false },
        ],
        pagination: { page: 1, per_page: 50, total_count: 1, total_pages: 1 },
      },
    })

    // Start an actual pending filter GET for preview 77 and verify its deferred promise is active
    await user.click(readyTab)
    expect(scenarioCRowsDeferredUsed).toBe(true)
    const scenarioCRowsController = activeControllers[activeControllers.length - 1]
    expect(scenarioCRowsController.signal.aborted).toBe(false)

    // Selecting a new CSV file aborts the pending preview-77 row GET
    await user.upload(
      screen.getByLabelText(/UTF-8 CSV file/i),
      makeCsvFile('Full Name,Email\nFresh Preview 88 Athlete,fresh88@example.test\n', 'nogi.csv')
    )
    expect(scenarioCRowsController.signal.aborted).toBe(true)
    await waitFor(() => expect(screen.getByText(/Detected 2 columns and 1 data rows locally/i)).toBeInTheDocument())

    await user.selectOptions(screen.getByLabelText(/Authoritative file source/i), 'no_gi')
    await user.click(screen.getByRole('checkbox', { name: /I confirm this file contains eligible participants only/i }))
    await user.click(screen.getByRole('button', { name: /Build preview/i }))
    expect(await screen.findByText('Fresh Preview 88 Athlete')).toBeInTheDocument()

    // Late resolution of preview-77 pending row GET MUST NOT restore preview 77
    await act(async () => {
      delayedRows77.resolve({ data: { preview: preview77, rows: reviewRows77, pagination: { page: 1, per_page: 50, total_count: 2, total_pages: 1 } } })
      await Promise.resolve()
    })
    expect(screen.getByText('Fresh Preview 88 Athlete')).toBeInTheDocument()
    expect(screen.queryByText('Old Review Athlete')).not.toBeInTheDocument()

    // Scenario D: Start a real pending row GET AND pending PATCH on preview 77 before clicking Discard
    const delayedDiscardRows77 = createDeferred()
    let scenarioDRowsDeferredUsed = false
    mockIdentity = { ...mockIdentity, organizationId: '1b' }
    apiClient.get.mockImplementation((url, config) => {
      if (url === '/organizer/events/11/roster_import_previews') {
        return Promise.resolve({ data: { intake_enabled: true, previews: [preview77] } })
      }
      if (url === '/organizer/events/11/roster_import_previews/77') {
        if (config?.params?.outcome === 'ready') {
          scenarioDRowsDeferredUsed = true
          return delayedDiscardRows77.promise
        }
        return Promise.resolve({
          data: { preview: preview77, rows: reviewRows77, pagination: { page: 1, per_page: 50, total_count: 2, total_pages: 1 } },
        })
      }
      return baseGet(url, config)
    })
    rerender(
      <MemoryRouter initialEntries={['/dashboard/events/11/roster-import']}>
        <Routes>
          <Route path="/dashboard/events/:id/roster-import" element={<RosterImportPage />} />
        </Routes>
      </MemoryRouter>
    )
    expect(await screen.findByText('Old Review Athlete')).toBeInTheDocument()

    const patchBeforeDiscard = createDeferred()
    apiClient.patch.mockReturnValueOnce(patchBeforeDiscard.promise)
    apiClient.delete.mockResolvedValueOnce({ data: { preview: { ...preview77, status: 'invalidated', active: false } } })

    await user.click(screen.getByRole('button', { name: /Issue all missing\/invalid in view without email/i }))
    const discardPatchController = activeControllers[activeControllers.length - 1]
    // Also start an actual pending row GET while PATCH is in flight
    await user.click(screen.getByRole('button', { name: /^ready$/i }))
    expect(scenarioDRowsDeferredUsed).toBe(true)
    const discardRowsController = activeControllers[activeControllers.length - 1]
    expect(discardRowsController.signal.aborted).toBe(false)

    const discardBtn = screen.getByRole('button', { name: /Discard preview/i })
    expect(discardBtn).toBeEnabled()
    await user.click(discardBtn)

    expect(discardPatchController.signal.aborted).toBe(true)
    expect(discardRowsController.signal.aborted).toBe(true)
    expect(await screen.findByText('Preview discarded and staged rows cleared.')).toBeInTheDocument()

    await act(async () => {
      patchBeforeDiscard.resolve({ data: { preview: preview77 } })
      delayedDiscardRows77.resolve({ data: { preview: preview77, rows: readyRows77, pagination: { page: 1, per_page: 50, total_count: 1, total_pages: 1 } } })
      await Promise.resolve()
    })
    expect(screen.queryByText('Old Review Athlete')).not.toBeInTheDocument()
    expect(screen.queryByText('Current Ready Athlete')).not.toBeInTheDocument()
    expect(screen.getByText('Preview discarded and staged rows cleared.')).toBeInTheDocument()

    // Scenario E: Workspace remount during an in-flight PATCH fences late completion cleanly
    mockIdentity = { ...mockIdentity, organizationId: '1c' }
    rerender(
      <MemoryRouter initialEntries={['/dashboard/events/11/roster-import']}>
        <Routes>
          <Route path="/dashboard/events/:id/roster-import" element={<RosterImportPage />} />
        </Routes>
      </MemoryRouter>
    )
    expect(await screen.findByText('Old Review Athlete')).toBeInTheDocument()

    const patchBeforeRemount = createDeferred()
    apiClient.patch.mockReturnValueOnce(patchBeforeRemount.promise)
    await user.click(screen.getByRole('button', { name: /Issue all missing\/invalid in view without email/i }))
    const remountPatchController = activeControllers[activeControllers.length - 1]

    mockIdentity = { ...mockIdentity, organizationId: '2' }
    apiClient.get.mockImplementation(url => {
      if (url === '/organizer/organizations') return Promise.resolve({ data: [{ id: 2, name: 'Org 2', role: 'owner' }] })
      if (url === '/organizer/events/11') return Promise.resolve({ data: { id: 11, title: 'Org 2 Remounted Event', permissions: { manage_attendees: true } } })
      return Promise.resolve({ data: { intake_enabled: true, previews: [] } })
    })
    rerender(
      <MemoryRouter initialEntries={['/dashboard/events/11/roster-import']}>
        <Routes>
          <Route path="/dashboard/events/:id/roster-import" element={<RosterImportPage />} />
        </Routes>
      </MemoryRouter>
    )
    expect(remountPatchController.signal.aborted).toBe(true)
    expect(await screen.findByRole('heading', { name: 'Org 2 Remounted Event' })).toBeInTheDocument()

    await act(async () => {
      patchBeforeRemount.resolve({ data: { preview: preview77 } })
      await Promise.resolve()
    })
    expect(screen.queryByText('Old Review Athlete')).not.toBeInTheDocument()
    expect(screen.queryByText(/Marked 2 row\(s\)/i)).not.toBeInTheDocument()
  })

  it.each([
    { label: '401 Unauthorized', status: 401, data: { error: 'Session expired.' } },
    { label: '403 Forbidden', status: 403, data: { error: 'Permission revoked.' } },
    { label: '404 Not Found', status: 404, data: { error: 'Roster preview not found' } },
    { label: '409 preview_not_active', status: 409, data: { error: 'This preview has expired or been invalidated.', code: 'preview_not_active' } },
  ])('clears private rows and stale selection promptly when no-email PATCH fails with $label', async ({ status, data }) => {
    const user = userEvent.setup()
    const preview77 = {
      id: 77,
      source_scope: 'gi',
      status: 'previewed',
      active: true,
      revision: 1,
      counts: { total: 2, ready: 1, repeated: 0, excluded: 0, review: 1, invalid: 0, no_email: 0 },
    }
    const rows77 = [
      { id: 1, row_number: 1, outcome: 'ready', display_name: 'Private Ready Athlete', email: 'ready@example.test', email_choice: 'use_email', has_member_id: true, has_registration_number: false, resolvable_for_no_email: false },
      { id: 2, row_number: 2, outcome: 'review', reason_code: 'missing_email', display_name: 'Private Review Athlete', email: null, email_choice: 'needs_resolution', has_member_id: true, has_registration_number: false, resolvable_for_no_email: true },
    ]
    const baseGet = apiClient.get.getMockImplementation()
    apiClient.get.mockImplementation((url, config) => {
      if (url === '/organizer/events/11/roster_import_previews') {
        return Promise.resolve({ data: { intake_enabled: true, previews: [preview77] } })
      }
      if (url === '/organizer/events/11/roster_import_previews/77') {
        return Promise.resolve({ data: { preview: preview77, rows: rows77, pagination: { page: 1, per_page: 50, total_count: 2, total_pages: 1 } } })
      }
      return baseGet(url, config)
    })
    apiClient.patch.mockRejectedValueOnce({ response: { status, data } })

    renderRosterImport()
    expect(await screen.findByText('Private Review Athlete')).toBeInTheDocument()

    await user.click(screen.getByRole('checkbox', { name: 'Select row 2' }))
    expect(screen.getByRole('button', { name: /Issue selected without email \(1\)/i })).toBeEnabled()
    await user.click(screen.getByRole('button', { name: /Issue selected without email \(1\)/i }))

    expect(await screen.findByRole('alert')).toHaveTextContent(data.error)
    expect(screen.queryByText('Private Ready Athlete')).not.toBeInTheDocument()
    expect(screen.queryByText('Private Review Athlete')).not.toBeInTheDocument()
    expect(screen.queryByText(/2\. Review staged preview/i)).not.toBeInTheDocument()
    expect(screen.queryByRole('button', { name: /Issue selected without email/i })).not.toBeInTheDocument()
    expect(screen.queryByRole('button', { name: /Discard preview/i })).not.toBeInTheDocument()
  })

  it.each([
    { label: '401 Unauthorized', status: 401, data: { error: 'Session expired.' } },
    { label: '403 Forbidden', status: 403, data: { error: 'Permission revoked.' } },
    { label: '404 Not Found', status: 404, data: { error: 'Roster preview not found' } },
    { label: '409 preview_not_active', status: 409, data: { error: 'This preview has expired or already been invalidated.', code: 'preview_not_active' } },
  ])('clears private rows and stale controls promptly when discard DELETE fails with $label', async ({ status, data }) => {
    const user = userEvent.setup()
    const preview77 = {
      id: 77,
      source_scope: 'gi',
      status: 'previewed',
      active: true,
      revision: 1,
      counts: { total: 1, ready: 0, repeated: 0, excluded: 0, review: 1, invalid: 0, no_email: 0 },
    }
    const rows77 = [
      { id: 2, row_number: 1, outcome: 'review', reason_code: 'missing_email', display_name: 'Private Discard Target', email: null, email_choice: 'needs_resolution', has_member_id: true, has_registration_number: false, resolvable_for_no_email: true },
    ]
    const baseGet = apiClient.get.getMockImplementation()
    apiClient.get.mockImplementation((url, config) => {
      if (url === '/organizer/events/11/roster_import_previews') {
        return Promise.resolve({ data: { intake_enabled: true, previews: [preview77] } })
      }
      if (url === '/organizer/events/11/roster_import_previews/77') {
        return Promise.resolve({ data: { preview: preview77, rows: rows77, pagination: { page: 1, per_page: 50, total_count: 1, total_pages: 1 } } })
      }
      return baseGet(url, config)
    })
    apiClient.delete.mockRejectedValueOnce({ response: { status, data } })

    renderRosterImport()
    expect(await screen.findByText('Private Discard Target')).toBeInTheDocument()

    await user.click(screen.getByRole('checkbox', { name: 'Select row 1' }))
    await user.click(screen.getByRole('button', { name: /Discard preview/i }))

    expect(await screen.findByRole('alert')).toHaveTextContent(data.error)
    expect(screen.queryByText('Private Discard Target')).not.toBeInTheDocument()
    expect(screen.queryByText(/2\. Review staged preview/i)).not.toBeInTheDocument()
    expect(screen.queryByRole('button', { name: /Discard preview/i })).not.toBeInTheDocument()
  })

  it('preserves ordinary recoverable PATCH/discard errors, reconciles filter state, and fences late cross-account failures', async () => {
    const user = userEvent.setup()
    const preview77 = {
      id: 77,
      source_scope: 'gi',
      status: 'previewed',
      active: true,
      revision: 1,
      counts: { total: 1, ready: 0, repeated: 0, excluded: 0, review: 1, invalid: 0, no_email: 0 },
    }
    const rows77 = [
      { id: 2, row_number: 1, outcome: 'review', reason_code: 'missing_email', display_name: 'Recoverable Athlete', email: null, email_choice: 'needs_resolution', has_member_id: true, has_registration_number: false, resolvable_for_no_email: true },
    ]
    const pendingFilterGet = createDeferred()
    const baseGet = apiClient.get.getMockImplementation()
    apiClient.get.mockImplementation((url, config) => {
      if (url === '/organizer/events/11/roster_import_previews') {
        return Promise.resolve({ data: { intake_enabled: true, previews: [preview77] } })
      }
      if (url === '/organizer/events/11/roster_import_previews/77') {
        if (config?.params?.outcome === 'ready') return pendingFilterGet.promise
        return Promise.resolve({ data: { preview: preview77, rows: rows77, pagination: { page: 1, per_page: 50, total_count: 1, total_pages: 1 } } })
      }
      return baseGet(url, config)
    })

    const { rerender } = renderRosterImport()
    expect(await screen.findByText('Recoverable Athlete')).toBeInTheDocument()

    // 1. Recoverable 500 on PATCH keeps private rows & selection visible
    apiClient.patch.mockRejectedValueOnce({ response: { status: 500, data: { error: 'Temporary server error.' } } })
    await user.click(screen.getByRole('checkbox', { name: 'Select row 1' }))
    await user.click(screen.getByRole('button', { name: /Issue selected without email \(1\)/i }))
    expect(await screen.findByRole('alert')).toHaveTextContent('Temporary server error.')
    expect(screen.getByText('Recoverable Athlete')).toBeInTheDocument()
    expect(screen.getByRole('checkbox', { name: 'Select row 1' })).toBeChecked()

    // 2. Recoverable 409 legal_hold on Discard after an aborted filter click keeps rows and reconciles filter back to 'all'
    apiClient.delete.mockRejectedValueOnce({
      response: { status: 409, data: { error: 'This preview cannot be discarded while retention holds apply.', code: 'legal_hold' } },
    })
    await user.click(screen.getByRole('button', { name: /^ready$/i }))
    await user.click(screen.getByRole('button', { name: /Discard preview/i }))
    expect(await screen.findByRole('alert')).toHaveTextContent('This preview cannot be discarded while retention holds apply.')
    expect(screen.getByText('Recoverable Athlete')).toBeInTheDocument()
    expect(screen.getByRole('button', { name: /^All \(1\)$/i })).toHaveAttribute('aria-pressed', 'true')
    expect(screen.getByRole('checkbox', { name: 'Select row 1' })).toBeEnabled()

    // 3. Late 403/preview_not_active rejection after account switch never leaks cross-account alert
    const delayedDelete = createDeferred()
    apiClient.delete.mockReturnValueOnce(delayedDelete.promise)
    await user.click(screen.getByRole('button', { name: /Discard preview/i }))

    mockIdentity = { ...mockIdentity, accountKey: 'user:other', organizationId: '99' }
    apiClient.get.mockImplementation(url => {
      if (url === '/organizer/organizations') return Promise.resolve({ data: [{ id: 99, name: 'Org 99', role: 'owner' }] })
      if (url === '/organizer/events/11') return Promise.resolve({ data: { id: 11, title: 'Org 99 Clean Event', permissions: { manage_attendees: true } } })
      return Promise.resolve({ data: { intake_enabled: true, previews: [] } })
    })
    rerender(
      <MemoryRouter initialEntries={['/dashboard/events/11/roster-import']}>
        <Routes>
          <Route path="/dashboard/events/:id/roster-import" element={<RosterImportPage />} />
        </Routes>
      </MemoryRouter>
    )
    expect(await screen.findByRole('heading', { name: 'Org 99 Clean Event' })).toBeInTheDocument()

    await act(async () => {
      delayedDelete.reject({ response: { status: 403, data: { error: 'Org 1 revoked' } } })
      await Promise.resolve()
    })
    expect(screen.queryByText('Org 1 revoked')).not.toBeInTheDocument()
    expect(screen.queryByText('Recoverable Athlete')).not.toBeInTheDocument()
  })

  it('clears private rows on the server-clock expiry deadline even when client clock is skewed', async () => {
    vi.useFakeTimers()
    try {
      // Skew client clock 1 hour AHEAD of server clock
      vi.setSystemTime(new Date('2026-12-06T11:00:00Z'))
      const serverTime = '2026-12-06T10:00:00Z'
      const expiresAt = '2026-12-06T10:00:10Z' // 10 seconds left on server clock

      const previewTimed = {
        id: 91,
        source_scope: 'gi',
        status: 'previewed',
        active: true,
        revision: 1,
        server_time: serverTime,
        expires_at: expiresAt,
        counts: { total: 1, ready: 1, repeated: 0, excluded: 0, review: 0, invalid: 0, no_email: 0 },
      }
      const rowsTimed = [
        { id: 301, row_number: 1, outcome: 'ready', display_name: 'Timed Private Athlete', email: 'timed@example.test', email_choice: 'use_email', has_member_id: true, has_registration_number: false, resolvable_for_no_email: false },
      ]
      const baseGet = apiClient.get.getMockImplementation()
      apiClient.get.mockImplementation((url, config) => {
        if (url === '/organizer/events/11/roster_import_previews') {
          return Promise.resolve({ data: { intake_enabled: true, previews: [previewTimed] } })
        }
        if (url === '/organizer/events/11/roster_import_previews/91') {
          return Promise.resolve({ data: { preview: previewTimed, rows: rowsTimed, pagination: { page: 1, per_page: 50, total_count: 1, total_pages: 1 } } })
        }
        return baseGet(url, config)
      })

      renderRosterImport()
      await act(async () => {
        await Promise.resolve()
        await Promise.resolve()
      })

      // Still visible at t=0 and t=9s despite client clock being 1 hour ahead of expires_at!
      expect(screen.getByText('Timed Private Athlete')).toBeInTheDocument()
      await act(async () => {
        vi.advanceTimersByTime(9_000)
        await Promise.resolve()
      })
      expect(screen.getByText('Timed Private Athlete')).toBeInTheDocument()

      // At t=10s (server expiry reached), private rows and preview clear promptly with truthful alert
      await act(async () => {
        vi.advanceTimersByTime(1_000)
        await Promise.resolve()
      })
      expect(screen.queryByText('Timed Private Athlete')).not.toBeInTheDocument()
      expect(screen.getByRole('alert')).toHaveTextContent(/This preview has expired/i)
    } finally {
      vi.useRealTimers()
    }
  })

  it('exits initial loading and shows error recovery when index lists preview 77 and its first detail GET returns 403', async () => {
    const user = userEvent.setup()
    const baseGet = apiClient.get.getMockImplementation()
    let failDetailOnce = true
    const preview77 = {
      id: 77,
      source_scope: 'gi',
      status: 'previewed',
      active: true,
      revision: 1,
      counts: { total: 1, ready: 1, repeated: 0, excluded: 0, review: 0, invalid: 0, no_email: 0 },
    }
    apiClient.get.mockImplementation((url, config) => {
      if (url === '/organizer/events/11/roster_import_previews') {
        return Promise.resolve({ data: { intake_enabled: true, previews: failDetailOnce ? [preview77] : [] } })
      }
      if (url === '/organizer/events/11/roster_import_previews/77' && failDetailOnce) {
        failDetailOnce = false
        return Promise.reject({ response: { status: 403, data: { error: 'Forbidden detail load' } } })
      }
      return baseGet(url, config)
    })

    renderRosterImport()

    expect(await screen.findByRole('alert')).toHaveTextContent('Forbidden detail load')
    expect(screen.queryByText('Loading participant import…')).not.toBeInTheDocument()
    const retryBtn = screen.getByRole('button', { name: 'Retry participant import' })
    expect(retryBtn).toBeEnabled()

    await user.click(retryBtn)
    expect(await screen.findByLabelText(/UTF-8 CSV file/i)).toBeInTheDocument()
  })

  it('exits initial loading and shows inactive error when index lists an active preview that is discarded before first detail GET', async () => {
    const baseGet = apiClient.get.getMockImplementation()
    const preview77 = {
      id: 77,
      source_scope: 'gi',
      status: 'previewed',
      active: true,
      revision: 1,
      counts: { total: 1, ready: 1, repeated: 0, excluded: 0, review: 0, invalid: 0, no_email: 0 },
    }
    apiClient.get.mockImplementation((url, config) => {
      if (url === '/organizer/events/11/roster_import_previews') {
        return Promise.resolve({ data: { intake_enabled: true, previews: [preview77] } })
      }
      if (url === '/organizer/events/11/roster_import_previews/77') {
        return Promise.resolve({
          data: { preview: { ...preview77, active: false, status: 'discarded' }, rows: [] },
        })
      }
      return baseGet(url, config)
    })

    renderRosterImport()

    expect(await screen.findByRole('alert')).toHaveTextContent(/This preview has expired or been invalidated/i)
    expect(screen.queryByText('Loading participant import…')).not.toBeInTheDocument()
    expect(screen.getByLabelText(/UTF-8 CSV file/i)).toBeInTheDocument()
  })

  it('clears private view and disables intake on 422 roster_import_disabled while keeping legal_hold on retry path', async () => {
    const user = userEvent.setup()
    const baseGet = apiClient.get.getMockImplementation()
    const preview88 = {
      id: 88,
      source_scope: 'gi',
      status: 'previewed',
      active: true,
      revision: 1,
      counts: { total: 1, ready: 0, repeated: 0, excluded: 0, review: 1, invalid: 0, no_email: 0 },
    }
    const rows88 = [
      { id: 401, row_number: 1, outcome: 'review', reason_code: 'missing_email', display_name: 'Open Row Athlete', email: null, email_choice: 'needs_resolution', has_member_id: true, has_registration_number: false, resolvable_for_no_email: true },
    ]
    apiClient.get.mockImplementation((url, config) => {
      if (url === '/organizer/events/11/roster_import_previews') {
        return Promise.resolve({ data: { intake_enabled: true, previews: [preview88] } })
      }
      if (url === '/organizer/events/11/roster_import_previews/88') {
        if (config?.params?.outcome === 'ready') {
          return Promise.reject({
            response: { status: 422, data: { code: 'roster_import_disabled', error: 'Roster import intake is disabled.' } },
          })
        }
        return Promise.resolve({
          data: { preview: preview88, rows: rows88, pagination: { page: 1, per_page: 50, total_count: 1, total_pages: 1 } },
        })
      }
      return baseGet(url, config)
    })

    renderRosterImport()
    expect(await screen.findByText('Open Row Athlete')).toBeInTheDocument()

    // Recoverable 422 (legal_hold) on discard keeps rows visible for retry
    apiClient.delete.mockRejectedValueOnce({
      response: { status: 422, data: { code: 'legal_hold', error: 'Held by active legal hold.' } },
    })
    await user.click(screen.getByRole('button', { name: /Discard preview/i }))
    expect(await screen.findByRole('alert')).toHaveTextContent('Held by active legal hold.')
    expect(screen.getByText('Open Row Athlete')).toBeInTheDocument()

    // Terminal 422 roster_import_disabled clears rows and switches to disabled intake state
    await user.click(screen.getByRole('button', { name: /^ready$/i }))
    expect(await screen.findByRole('alert')).toHaveTextContent('Roster import intake is disabled.')
    expect(screen.queryByText('Open Row Athlete')).not.toBeInTheDocument()
    expect(screen.getByText(/Roster import intake is currently disabled/i)).toBeInTheDocument()
  })

  it('anchors preview expiry deadline to request-send time so delayed responses past server expiry clear immediately', async () => {
    vi.useFakeTimers()
    try {
      vi.setSystemTime(new Date('2026-12-06T10:00:00Z'))
      const detailDeferred = createDeferred()
      let detailSignal = null
      const indexPreviewLongerLived = {
        id: 92,
        source_scope: 'gi',
        status: 'previewed',
        active: true,
        revision: 1,
        server_time: '2026-12-06T10:00:00Z',
        expires_at: '2026-12-06T10:05:00Z', // 5 minutes left so index timer cannot fire at t=2s
        counts: { total: 1, ready: 1, repeated: 0, excluded: 0, review: 0, invalid: 0, no_email: 0 },
      }
      const detailPreviewDelayed = {
        ...indexPreviewLongerLived,
        expires_at: '2026-12-06T10:00:01Z', // 1 second left when detail response was sampled
      }
      const baseGet = apiClient.get.getMockImplementation()
      apiClient.get.mockImplementation((url, config) => {
        if (url === '/organizer/events/11/roster_import_previews') {
          return Promise.resolve({ data: { intake_enabled: true, previews: [indexPreviewLongerLived] } })
        }
        if (url === '/organizer/events/11/roster_import_previews/92') {
          detailSignal = config?.signal
          return detailDeferred.promise
        }
        return baseGet(url, config)
      })

      renderRosterImport()
      await act(async () => {
        await Promise.resolve()
        await Promise.resolve()
      })

      // Delay response by 2 seconds (past the 1-second server remaining lifetime);
      // index timer must NOT have fired or aborted the pending detail request.
      await act(async () => {
        vi.advanceTimersByTime(2_000)
        await Promise.resolve()
      })
      expect(detailSignal?.aborted).toBe(false)
      expect(screen.queryByRole('alert')).not.toBeInTheDocument()

      await act(async () => {
        detailDeferred.resolve({
          data: {
            preview: detailPreviewDelayed,
            rows: [{ id: 501, row_number: 1, outcome: 'ready', display_name: 'Delayed Expired Athlete', email: 'd@example.test', email_choice: 'use_email', has_member_id: true, has_registration_number: false, resolvable_for_no_email: false }],
            pagination: { page: 1, per_page: 50, total_count: 1, total_pages: 1 },
          },
        })
        await Promise.resolve()
        await Promise.resolve()
      })

      expect(screen.queryByText('Delayed Expired Athlete')).not.toBeInTheDocument()
      expect(screen.getByRole('alert')).toHaveTextContent(/This preview has expired/i)
    } finally {
      vi.useRealTimers()
    }
  })

  it('does not abort a pending replacement upload or clear selected file/mapping when an earlier preview expires', async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true })
    try {
      vi.setSystemTime(new Date('2026-12-06T10:00:00Z'))
      const user = userEvent.setup({ advanceTimers: vi.advanceTimersByTime })
      const expiringPreview = {
        id: 93,
        source_scope: 'gi',
        status: 'previewed',
        active: true,
        revision: 1,
        server_time: '2026-12-06T10:00:00Z',
        expires_at: '2026-12-06T10:00:05Z',
        counts: { total: 1, ready: 1, repeated: 0, excluded: 0, review: 0, invalid: 0, no_email: 0 },
      }
      const replacementPreview = {
        id: 94,
        source_scope: 'gi',
        status: 'previewed',
        active: true,
        revision: 1,
        server_time: '2026-12-06T10:00:06Z',
        expires_at: '2026-12-06T12:00:06Z',
        counts: { total: 1, ready: 1, repeated: 0, excluded: 0, review: 0, invalid: 0, no_email: 0 },
      }
      const baseGet = apiClient.get.getMockImplementation()
      apiClient.get.mockImplementation((url, config) => {
        if (url === '/organizer/events/11/roster_import_previews') {
          return Promise.resolve({ data: { intake_enabled: true, previews: [expiringPreview] } })
        }
        if (url === '/organizer/events/11/roster_import_previews/93') {
          return Promise.resolve({
            data: {
              preview: expiringPreview,
              rows: [{ id: 601, row_number: 1, outcome: 'ready', display_name: 'Old Expiring Athlete', email: 'old@example.test', email_choice: 'use_email', has_member_id: true, has_registration_number: false, resolvable_for_no_email: false }],
              pagination: { page: 1, per_page: 50, total_count: 1, total_pages: 1 },
            },
          })
        }
        return baseGet(url, config)
      })

      renderRosterImport()
      expect(await screen.findByText('Old Expiring Athlete')).toBeInTheDocument()

      const file = makeCsvFile('Full Name,Email\nReplacement Athlete,rep@example.test\n', 'replacement.csv')
      await user.upload(screen.getByLabelText(/UTF-8 CSV file/i), file)
      await user.selectOptions(screen.getByLabelText(/Authoritative file source/i), 'gi')
      await user.click(await screen.findByLabelText(/I confirm this file contains eligible participants only/i))

      const postDeferred = createDeferred()
      let postSignal = null
      apiClient.post.mockImplementationOnce((_url, _body, config) => {
        postSignal = config?.signal
        return postDeferred.promise
      })

      await user.click(screen.getByRole('button', { name: /Build preview/i }))
      expect(apiClient.post).toHaveBeenCalledTimes(1)

      // Expire the old preview while the replacement POST is still in flight
      await act(async () => {
        vi.advanceTimersByTime(6_000)
        await Promise.resolve()
      })
      expect(screen.queryByText('Old Expiring Athlete')).not.toBeInTheDocument()
      expect(postSignal?.aborted).toBe(false)
      expect(screen.getByLabelText(/Authoritative file source/i)).toHaveValue('gi')

      // Resolve the replacement POST -> new preview loads cleanly
      await act(async () => {
        postDeferred.resolve({
          data: {
            preview: replacementPreview,
            rows: [{ id: 602, row_number: 1, outcome: 'ready', display_name: 'Replacement Athlete', email: 'rep@example.test', email_choice: 'use_email', has_member_id: true, has_registration_number: false, resolvable_for_no_email: false }],
            pagination: { page: 1, per_page: 50, total_count: 1, total_pages: 1 },
          },
        })
        await Promise.resolve()
        await Promise.resolve()
      })

      expect(await screen.findByText('Replacement Athlete')).toBeInTheDocument()
    } finally {
      vi.useRealTimers()
    }
  })

  it('clamps to page 1 when resolving the last review row on page 2 leaves page 2 empty', async () => {
    const user = userEvent.setup()
    const baseGet = apiClient.get.getMockImplementation()
    const previewRev1 = {
      id: 95,
      source_scope: 'gi',
      status: 'previewed',
      active: true,
      revision: 1,
      counts: { total: 51, ready: 0, repeated: 0, excluded: 0, review: 51, invalid: 0, no_email: 0 },
    }
    const previewRev2 = {
      ...previewRev1,
      revision: 2,
      counts: { total: 51, ready: 1, repeated: 0, excluded: 0, review: 50, invalid: 0, no_email: 1 },
    }
    const page1ReviewRows = [
      { id: 701, row_number: 1, outcome: 'review', reason_code: 'missing_email', display_name: 'Page 1 Review Athlete', email: null, email_choice: 'needs_resolution', has_member_id: true, has_registration_number: false, resolvable_for_no_email: true },
    ]
    const page2ReviewRows = [
      { id: 751, row_number: 51, outcome: 'review', reason_code: 'missing_email', display_name: 'Page 2 Last Review Athlete', email: null, email_choice: 'needs_resolution', has_member_id: true, has_registration_number: false, resolvable_for_no_email: true },
    ]
    let resolved = false
    apiClient.get.mockImplementation((url, config) => {
      if (url === '/organizer/events/11/roster_import_previews') {
        return Promise.resolve({ data: { intake_enabled: true, previews: [previewRev1] } })
      }
      if (url === '/organizer/events/11/roster_import_previews/95') {
        if (config?.params?.page === 2) {
          if (resolved) {
            return Promise.resolve({
              data: { preview: previewRev2, rows: [], pagination: { page: 2, per_page: 50, total_count: 50, total_pages: 1 } },
            })
          }
          return Promise.resolve({
            data: { preview: previewRev1, rows: page2ReviewRows, pagination: { page: 2, per_page: 50, total_count: 51, total_pages: 2 } },
          })
        }
        return Promise.resolve({
          data: {
            preview: resolved ? previewRev2 : previewRev1,
            rows: page1ReviewRows,
            pagination: { page: 1, per_page: 50, total_count: resolved ? 50 : 51, total_pages: resolved ? 1 : 2 },
          },
        })
      }
      return baseGet(url, config)
    })

    renderRosterImport()
    expect(await screen.findByText('Page 1 Review Athlete')).toBeInTheDocument()

    await user.click(screen.getByRole('button', { name: /^review$/i }))
    await user.click(screen.getByRole('button', { name: 'Next' }))
    expect(await screen.findByText('Page 2 Last Review Athlete')).toBeInTheDocument()

    apiClient.patch.mockImplementationOnce(() => {
      resolved = true
      return Promise.resolve({ data: { preview: previewRev2 } })
    })
    await user.click(screen.getByRole('checkbox', { name: 'Select row 51' }))
    await user.click(screen.getByRole('button', { name: /Issue selected without email \(1\)/i }))

    expect(await screen.findByText('Page 1 Review Athlete')).toBeInTheDocument()
    expect(screen.queryByText(/No rows match this filter/i)).not.toBeInTheDocument()
  })

  it('disambiguates visually identical status checkbox labels while submitting the exact normalized status value', async () => {
    const user = userEvent.setup()
    let submittedFormData = null
    apiClient.post.mockImplementationOnce((_url, body) => {
      submittedFormData = body
      return Promise.resolve({
        data: {
          preview: {
            id: 96,
            source_scope: 'gi',
            status: 'previewed',
            active: true,
            revision: 1,
            counts: { total: 2, ready: 1, repeated: 0, excluded: 1, review: 0, invalid: 0, no_email: 0 },
          },
          rows: [],
          pagination: { page: 1, per_page: 50, total_count: 0, total_pages: 1 },
        },
      })
    })

    renderRosterImport()
    expect(await screen.findByLabelText(/UTF-8 CSV file/i)).toBeInTheDocument()

    const csv = 'Full Name,Email,Status\nAlice,a@example.test,Paid Up\nBob,b@example.test,Paid\u00A0Up\n'
    const file = makeCsvFile(csv, 'statuses.csv')
    await user.upload(screen.getByLabelText(/UTF-8 CSV file/i), file)
    await user.selectOptions(screen.getByLabelText(/Authoritative file source/i), 'gi')

    const regularCheckbox = await screen.findByRole('checkbox', { name: /Paid Up \(regular space\)/i })
    const nbspCheckbox = screen.getByRole('checkbox', { name: /Paid⍽Up \(no-break space\)/i })
    expect(regularCheckbox).not.toBeChecked()
    expect(nbspCheckbox).not.toBeChecked()

    await user.click(nbspCheckbox)
    await user.click(screen.getByRole('button', { name: /Build preview/i }))

    await waitFor(() => expect(apiClient.post).toHaveBeenCalledTimes(1))
    expect(JSON.parse(submittedFormData.get('accepted_statuses'))).toEqual(['Paid\u00A0Up'])
  })

  it('uses a monotonic clock so a backward wall-clock step cannot admit an expired detail response', async () => {
    let monoMs = 1_000
    const perfSpy = vi.spyOn(performance, 'now').mockImplementation(() => monoMs)
    const dateSpy = vi.spyOn(Date, 'now').mockImplementation(() => Date.parse('2026-12-06T10:00:00Z'))
    try {
      const detailDeferred = createDeferred()
      const indexPreview = {
        id: 97,
        source_scope: 'gi',
        status: 'previewed',
        active: true,
        revision: 1,
        server_time: '2026-12-06T10:00:00Z',
        expires_at: '2026-12-06T10:05:00Z',
        counts: { total: 1, ready: 1, repeated: 0, excluded: 0, review: 0, invalid: 0, no_email: 0 },
      }
      const detailPreview = {
        ...indexPreview,
        expires_at: '2026-12-06T10:00:10Z', // 10s remaining
      }
      const baseGet = apiClient.get.getMockImplementation()
      apiClient.get.mockImplementation((url, config) => {
        if (url === '/organizer/events/11/roster_import_previews') {
          return Promise.resolve({ data: { intake_enabled: true, previews: [indexPreview] } })
        }
        if (url === '/organizer/events/11/roster_import_previews/97') {
          return detailDeferred.promise
        }
        return baseGet(url, config)
      })

      renderRosterImport()
      await waitFor(() => expect(apiClient.get).toHaveBeenCalledWith(
        '/organizer/events/11/roster_import_previews/97',
        expect.anything()
      ))

      // Advance monotonic clock by 11s while stepping wall clock backward by 60s
      monoMs += 11_000
      dateSpy.mockImplementation(() => Date.parse('2026-12-06T09:59:00Z'))

      await act(async () => {
        detailDeferred.resolve({
          data: {
            preview: detailPreview,
            rows: [{ id: 701, row_number: 1, outcome: 'ready', display_name: 'Backward Clock Athlete', email: 'b@example.test', email_choice: 'use_email', has_member_id: true, has_registration_number: false, resolvable_for_no_email: false }],
            pagination: { page: 1, per_page: 50, total_count: 1, total_pages: 1 },
          },
        })
        await Promise.resolve()
        await Promise.resolve()
      })

      expect(screen.queryByText('Backward Clock Athlete')).not.toBeInTheDocument()
      expect(await screen.findByRole('alert')).toHaveTextContent(/This preview has expired/i)
    } finally {
      perfSpy.mockRestore()
      dateSpy.mockRestore()
    }
  })

  it('clears private preview rows on wake/visibilitychange when wall-clock passes expiry while performance.now() stalls during sleep', async () => {
    const monoMs = 1_000
    let wallMs = Date.parse('2026-12-06T10:00:00Z')
    const perfSpy = vi.spyOn(performance, 'now').mockImplementation(() => monoMs)
    const dateSpy = vi.spyOn(Date, 'now').mockImplementation(() => wallMs)
    const visibilityDescriptor = Object.getOwnPropertyDescriptor(document, 'visibilityState')
    try {
      const sleepingPreview = {
        id: 102,
        source_scope: 'gi',
        status: 'previewed',
        active: true,
        revision: 1,
        server_time: '2026-12-06T10:00:00Z',
        expires_at: '2026-12-06T10:05:00Z', // 5m remaining
        counts: { total: 1, ready: 1, repeated: 0, excluded: 0, review: 0, invalid: 0, no_email: 0 },
      }
      const baseGet = apiClient.get.getMockImplementation()
      apiClient.get.mockImplementation((url, config) => {
        if (url === '/organizer/events/11/roster_import_previews') {
          return Promise.resolve({ data: { intake_enabled: true, previews: [sleepingPreview] } })
        }
        if (url === '/organizer/events/11/roster_import_previews/102') {
          return Promise.resolve({
            data: {
              preview: sleepingPreview,
              rows: [{ id: 1021, row_number: 1, outcome: 'ready', display_name: 'Sleeping Laptop Athlete', email: 'sleep@example.test', email_choice: 'use_email', has_member_id: true, has_registration_number: false, resolvable_for_no_email: false }],
              pagination: { page: 1, per_page: 50, total_count: 1, total_pages: 1 },
            },
          })
        }
        return baseGet(url, config)
      })

      renderRosterImport()
      expect(await screen.findByText('Sleeping Laptop Athlete')).toBeInTheDocument()

      // Simulate laptop sleep: performance.now() stays stalled while wall-clock advances past expiry
      wallMs += 6 * 60_000
      Object.defineProperty(document, 'visibilityState', { configurable: true, value: 'visible' })
      await act(async () => {
        document.dispatchEvent(new Event('visibilitychange'))
        await Promise.resolve()
      })

      expect(screen.queryByText('Sleeping Laptop Athlete')).not.toBeInTheDocument()
      expect(await screen.findByRole('alert')).toHaveTextContent(/This preview has expired/i)
    } finally {
      if (visibilityDescriptor) {
        Object.defineProperty(document, 'visibilityState', visibilityDescriptor)
      } else {
        delete document.visibilityState
      }
      perfSpy.mockRestore()
      dateSpy.mockRestore()
    }
  })

  it('rechecks an active create response via detail GET when pre-response processing time exceeds the request-start bound', async () => {
    let monoMs = 1_000
    let wallMs = Date.parse('2026-12-06T10:00:00Z')
    const perfSpy = vi.spyOn(performance, 'now').mockImplementation(() => monoMs)
    const dateSpy = vi.spyOn(Date, 'now').mockImplementation(() => wallMs)
    const user = userEvent.setup()
    try {
      const postDeferred = createDeferred()
      apiClient.post.mockImplementationOnce(() => postDeferred.promise)

      const baseGet = apiClient.get.getMockImplementation()
      apiClient.get.mockImplementation((url, config) => {
        if (url === '/organizer/events/11/roster_import_previews/98') {
          return Promise.resolve({
            data: {
              preview: {
                id: 98,
                source_scope: 'gi',
                status: 'previewed',
                active: true,
                revision: 1,
                server_time: '2026-12-06T10:00:04.200Z',
                expires_at: '2026-12-06T10:00:05Z',
                counts: { total: 1, ready: 1, repeated: 0, excluded: 0, review: 0, invalid: 0, no_email: 0 },
              },
              rows: [{ id: 801, row_number: 1, outcome: 'ready', display_name: 'Slow Upload Athlete', email: 'slow@example.test', email_choice: 'use_email', has_member_id: true, has_registration_number: false, resolvable_for_no_email: false }],
              pagination: { page: 1, per_page: 50, total_count: 1, total_pages: 1 },
            },
          })
        }
        return baseGet(url, config)
      })

      renderRosterImport()
      const file = makeCsvFile('Full Name,Email\nSlow Upload Athlete,slow@example.test\n', 'slow.csv')
      await user.upload(await screen.findByLabelText(/UTF-8 CSV file/i), file)
      await user.selectOptions(screen.getByLabelText(/Authoritative file source/i), 'gi')
      await user.click(await screen.findByLabelText(/I confirm this file contains eligible participants only/i))
      await user.click(screen.getByRole('button', { name: /Build preview/i }))
      expect(apiClient.post).toHaveBeenCalledTimes(1)

      // 4.1s elapse before response returns with 1s remaining at server sample time (10:00:04Z -> 10:00:05Z)
      monoMs += 4_100
      wallMs += 4_100
      await act(async () => {
        postDeferred.resolve({
          data: {
            preview: {
              id: 98,
              source_scope: 'gi',
              status: 'previewed',
              active: true,
              revision: 1,
              server_time: '2026-12-06T10:00:04Z',
              expires_at: '2026-12-06T10:00:05Z',
              counts: { total: 1, ready: 1, repeated: 0, excluded: 0, review: 0, invalid: 0, no_email: 0 },
            },
            rows: [{ id: 801, row_number: 1, outcome: 'ready', display_name: 'Slow Upload Athlete', email: 'slow@example.test', email_choice: 'use_email', has_member_id: true, has_registration_number: false, resolvable_for_no_email: false }],
            pagination: { page: 1, per_page: 50, total_count: 1, total_pages: 1 },
          },
        })
        await Promise.resolve()
      })

      expect(apiClient.get).toHaveBeenCalledWith(
        '/organizer/events/11/roster_import_previews/98',
        expect.anything()
      )
      expect(await screen.findByText('Slow Upload Athlete')).toBeInTheDocument()
      expect(screen.getByText(/Preview created\./i)).toBeInTheDocument()
      expect(screen.queryByRole('alert')).not.toBeInTheDocument()

      // Advance past the original 10:00:05Z cutoff (800ms remaining -> advance 900ms) and assert rows clear
      monoMs += 900
      wallMs += 900
      await waitFor(() => {
        expect(screen.queryByText('Slow Upload Athlete')).not.toBeInTheDocument()
      }, { timeout: 3000 })
      expect(await screen.findByRole('alert')).toHaveTextContent(/This preview has expired/i)
    } finally {
      perfSpy.mockRestore()
      dateSpy.mockRestore()
    }
  })

  it('keeps an in-flight no-email PATCH observable when selecting another CSV locally', async () => {
    const user = userEvent.setup()
    const previewRev1 = {
      id: 99,
      source_scope: 'gi',
      status: 'previewed',
      active: true,
      revision: 1,
      counts: { total: 1, ready: 0, repeated: 0, excluded: 0, review: 1, invalid: 0, no_email: 0 },
    }
    const previewRev2 = {
      ...previewRev1,
      revision: 2,
      counts: { total: 1, ready: 1, repeated: 0, excluded: 0, review: 0, invalid: 0, no_email: 1 },
    }
    let detailCalls = 0
    const baseGet = apiClient.get.getMockImplementation()
    apiClient.get.mockImplementation((url, config) => {
      if (url === '/organizer/events/11/roster_import_previews') {
        return Promise.resolve({ data: { intake_enabled: true, previews: [previewRev1] } })
      }
      if (url === '/organizer/events/11/roster_import_previews/99') {
        detailCalls += 1
        return Promise.resolve({
          data: {
            preview: detailCalls === 1 ? previewRev1 : previewRev2,
            rows: [
              detailCalls === 1
                ? { id: 901, row_number: 1, outcome: 'review', reason_code: 'missing_email', display_name: 'In-Flight Patch Athlete', email: null, email_choice: 'needs_resolution', has_member_id: true, has_registration_number: false, resolvable_for_no_email: true }
                : { id: 901, row_number: 1, outcome: 'ready', reason_code: 'missing_email', display_name: 'In-Flight Patch Athlete', email: null, email_choice: 'issue_without_email', has_member_id: true, has_registration_number: false, resolvable_for_no_email: true },
            ],
            pagination: { page: 1, per_page: 50, total_count: 1, total_pages: 1 },
          },
        })
      }
      return baseGet(url, config)
    })

    const patchDeferred = createDeferred()
    let patchSignal = null
    apiClient.patch.mockImplementationOnce((_url, _body, config) => {
      patchSignal = config?.signal
      return patchDeferred.promise
    })

    renderRosterImport()
    expect(await screen.findByText('In-Flight Patch Athlete')).toBeInTheDocument()

    await user.click(screen.getByRole('button', { name: /Issue all missing\/invalid in view without email/i }))
    expect(patchSignal?.aborted).toBe(false)

    // Selecting a different local CSV must NOT abort the pending PATCH
    await user.upload(
      screen.getByLabelText(/UTF-8 CSV file/i),
      makeCsvFile('Full Name,Email\nLocal Candidate,local@example.test\n', 'candidate.csv')
    )
    expect(patchSignal?.aborted).toBe(false)

    await act(async () => {
      patchDeferred.resolve({ data: { preview: previewRev2 } })
      await Promise.resolve()
    })

    expect(await screen.findByText(/rev 2/i)).toBeInTheDocument()
    expect(screen.getByText('Issue without email')).toBeInTheDocument()
  })

  it('keeps stale rows non-actionable and offers Refresh preview when a post-PATCH detail refresh fails', async () => {
    const user = userEvent.setup()
    const previewRev1 = {
      id: 100,
      source_scope: 'gi',
      status: 'previewed',
      active: true,
      revision: 1,
      counts: { total: 1, ready: 0, repeated: 0, excluded: 0, review: 1, invalid: 0, no_email: 0 },
    }
    const previewRev2 = {
      ...previewRev1,
      revision: 2,
      counts: { total: 1, ready: 1, repeated: 0, excluded: 0, review: 0, invalid: 0, no_email: 1 },
    }
    let detailCalls = 0
    const baseGet = apiClient.get.getMockImplementation()
    apiClient.get.mockImplementation((url, config) => {
      if (url === '/organizer/events/11/roster_import_previews') {
        return Promise.resolve({ data: { intake_enabled: true, previews: [previewRev1] } })
      }
      if (url === '/organizer/events/11/roster_import_previews/100') {
        detailCalls += 1
        if (detailCalls === 2) {
          return Promise.reject({ response: { status: 500, data: { error: 'Temporary server error' } } })
        }
        return Promise.resolve({
          data: {
            preview: detailCalls === 1 ? previewRev1 : previewRev2,
            rows: [
              detailCalls === 1
                ? { id: 1001, row_number: 1, outcome: 'review', reason_code: 'missing_email', display_name: 'Stale Refresh Athlete', email: null, email_choice: 'needs_resolution', has_member_id: true, has_registration_number: false, resolvable_for_no_email: true }
                : { id: 1001, row_number: 1, outcome: 'ready', reason_code: 'missing_email', display_name: 'Stale Refresh Athlete', email: null, email_choice: 'issue_without_email', has_member_id: true, has_registration_number: false, resolvable_for_no_email: true },
            ],
            pagination: { page: 1, per_page: 50, total_count: 1, total_pages: 1 },
          },
        })
      }
      return baseGet(url, config)
    })
    apiClient.patch.mockResolvedValueOnce({ data: { preview: previewRev2 } })

    renderRosterImport()
    expect(await screen.findByText('Stale Refresh Athlete')).toBeInTheDocument()

    await user.click(screen.getByRole('button', { name: /Issue all missing\/invalid in view without email/i }))
    expect(await screen.findByRole('alert')).toHaveTextContent(/saved, but refreshing the preview failed/i)
    expect(screen.getByRole('button', { name: /Issue all missing\/invalid in view without email/i })).toBeDisabled()
    expect(screen.getByLabelText('Select row 1')).toBeDisabled()

    await user.click(screen.getByRole('button', { name: /Refresh preview/i }))
    expect(await screen.findByText(/rev 2/i)).toBeInTheDocument()
    expect(screen.queryByRole('button', { name: /Refresh preview/i })).not.toBeInTheDocument()
  })

  it('rejects a CSV with a wide blank record (>60 columns) locally and includes 1-based column numbers in mapping labels', async () => {
    const user = userEvent.setup()
    renderRosterImport()
    const fileInput = await screen.findByLabelText(/UTF-8 CSV file/i)

    // 1. Wide blank record triggers column-limit error locally
    const wideCsv = `Full Name,Email\nAlice,a@example.test\n${','.repeat(70)}\n`
    await user.upload(fileInput, makeCsvFile(wideCsv, 'wide.csv'))
    expect(await screen.findByRole('alert')).toHaveTextContent(/60-column limit/i)

    // 2. Duplicate headers show 1-based column positions while submitting zero-based index
    let submittedFormData = null
    apiClient.post.mockImplementationOnce((_url, body) => {
      submittedFormData = body
      return Promise.resolve({
        data: {
          preview: {
            id: 101,
            source_scope: 'gi',
            status: 'previewed',
            active: true,
            revision: 1,
            counts: { total: 1, ready: 1, repeated: 0, excluded: 0, review: 0, invalid: 0, no_email: 0 },
          },
          rows: [],
          pagination: { page: 1, per_page: 50, total_count: 0, total_pages: 1 },
        },
      })
    })

    await user.upload(fileInput, makeCsvFile('Full Name,Email,Email\nAlice,old@example.test,new@example.test\n', 'dup-headers.csv'))
    const emailSelect = await screen.findByLabelText(/Email \(optional\)/i)
    const optionTexts = Array.from(emailSelect.options).map(o => o.textContent)
    expect(optionTexts).toEqual(['Not mapped', 'Column 1: Full Name', 'Column 2: Email', 'Column 3: Email'])

    await user.selectOptions(emailSelect, '2')
    await user.selectOptions(screen.getByLabelText(/Authoritative file source/i), 'gi')
    await user.click(screen.getByLabelText(/I confirm this file contains eligible participants only/i))
    await user.click(screen.getByRole('button', { name: /Build preview/i }))

    await waitFor(() => expect(apiClient.post).toHaveBeenCalledTimes(1))
    expect(JSON.parse(submittedFormData.get('mapping')).email_column).toBe('2')
  })

  it('hides preview rows and reverifies with server on visibility wake even when backward wall-clock offsets sleep', async () => {
    const monoMs = 1_000
    let wallMs = Date.parse('2026-12-06T10:00:00Z')
    const perfSpy = vi.spyOn(performance, 'now').mockImplementation(() => monoMs)
    const dateSpy = vi.spyOn(Date, 'now').mockImplementation(() => wallMs)
    const visibilityDescriptor = Object.getOwnPropertyDescriptor(document, 'visibilityState')
    try {
      const activePreview = {
        id: 102,
        source_scope: 'gi',
        status: 'previewed',
        active: true,
        revision: 1,
        server_time: '2026-12-06T10:00:00Z',
        expires_at: '2026-12-06T10:05:00Z',
        counts: { total: 1, ready: 1, repeated: 0, excluded: 0, review: 0, invalid: 0, no_email: 0 },
      }
      let detailCalls = 0
      const reverifyDeferred = createDeferred()
      const baseGet = apiClient.get.getMockImplementation()
      apiClient.get.mockImplementation((url, config) => {
        if (url === '/organizer/events/11/roster_import_previews') {
          return Promise.resolve({ data: { intake_enabled: true, previews: [activePreview] } })
        }
        if (url === '/organizer/events/11/roster_import_previews/102') {
          detailCalls += 1
          if (detailCalls === 1) {
            return Promise.resolve({
              data: {
                preview: activePreview,
                rows: [{ id: 1021, row_number: 1, outcome: 'ready', display_name: 'Backward Sleep Athlete', email: 'sleep@example.test', email_choice: 'use_email', has_member_id: true, has_registration_number: false, resolvable_for_no_email: false }],
                pagination: { page: 1, per_page: 50, total_count: 1, total_pages: 1 },
              },
            })
          }
          return reverifyDeferred.promise
        }
        return baseGet(url, config)
      })

      renderRosterImport()
      expect(await screen.findByText('Backward Sleep Athlete')).toBeInTheDocument()

      // Simulate sleep + backward wall-clock step so neither local clock reaches zero
      wallMs -= 2 * 60_000
      Object.defineProperty(document, 'visibilityState', { configurable: true, value: 'visible' })
      await act(async () => {
        document.dispatchEvent(new Event('visibilitychange'))
        await Promise.resolve()
      })

      // Rows MUST be hidden immediately while server confirmation is pending
      expect(screen.queryByText('Backward Sleep Athlete')).not.toBeInTheDocument()
      expect(detailCalls).toBe(2)

      // Server confirms preview is no longer active -> rows remain hidden and alert is shown
      await act(async () => {
        reverifyDeferred.resolve({
          data: {
            preview: { ...activePreview, active: false, status: 'expired' },
            rows: [],
            pagination: { page: 1, per_page: 50, total_count: 0, total_pages: 1 },
          },
        })
        await Promise.resolve()
      })
      expect(screen.queryByText('Backward Sleep Athlete')).not.toBeInTheDocument()
      expect(await screen.findByRole('alert')).toHaveTextContent(/This preview has expired or been invalidated/i)
    } finally {
      if (visibilityDescriptor) {
        Object.defineProperty(document, 'visibilityState', visibilityDescriptor)
      } else {
        delete document.visibilityState
      }
      perfSpy.mockRestore()
      dateSpy.mockRestore()
    }
  })

  it('applies a shorter deadline from an out-of-range page response before retrying page 1', async () => {
    let monoMs = 1_000
    let wallMs = Date.parse('2026-12-06T10:00:00Z')
    const perfSpy = vi.spyOn(performance, 'now').mockImplementation(() => monoMs)
    const dateSpy = vi.spyOn(Date, 'now').mockImplementation(() => wallMs)
    const user = userEvent.setup()
    try {
      const longPreview = {
        id: 103,
        source_scope: 'gi',
        status: 'previewed',
        active: true,
        revision: 1,
        server_time: '2026-12-06T10:00:00Z',
        expires_at: '2026-12-06T10:10:00Z', // 10 minutes
        counts: { total: 60, ready: 60, repeated: 0, excluded: 0, review: 0, invalid: 0, no_email: 0 },
      }
      const shortenedPreview = {
        ...longPreview,
        server_time: '2026-12-06T10:00:00Z',
        expires_at: '2026-12-06T10:00:00.200Z', // shortened to 200ms!
        counts: { total: 1, ready: 1, repeated: 0, excluded: 0, review: 0, invalid: 0, no_email: 0 },
      }
      const stalledRetry = createDeferred()
      const baseGet = apiClient.get.getMockImplementation()
      let detailCalls = 0
      apiClient.get.mockImplementation((url, config) => {
        if (url === '/organizer/events/11/roster_import_previews') {
          return Promise.resolve({ data: { intake_enabled: true, previews: [longPreview] } })
        }
        if (url === '/organizer/events/11/roster_import_previews/103') {
          detailCalls += 1
          if (detailCalls === 1) {
            return Promise.resolve({
              data: {
                preview: longPreview,
                rows: [{ id: 1031, row_number: 1, outcome: 'ready', display_name: 'Page One Athlete', email: 'p1@example.test', email_choice: 'use_email', has_member_id: true, has_registration_number: false, resolvable_for_no_email: false }],
                pagination: { page: 1, per_page: 50, total_count: 60, total_pages: 2 },
              },
            })
          }
          if (detailCalls === 2) {
            // Page 2 is now out of range (total_pages: 1) AND server shortened expires_at
            return Promise.resolve({
              data: {
                preview: shortenedPreview,
                rows: [],
                pagination: { page: 2, per_page: 50, total_count: 1, total_pages: 1 },
              },
            })
          }
          // Page 1 retry stalls
          return stalledRetry.promise
        }
        return baseGet(url, config)
      })

      renderRosterImport()
      expect(await screen.findByText('Page One Athlete')).toBeInTheDocument()

      await user.click(screen.getByRole('button', { name: /Next/i }))
      await waitFor(() => expect(detailCalls).toBe(3))

      // Advance past the 200ms shortened cutoff while page 1 retry is still stalled
      monoMs += 300
      wallMs += 300
      await waitFor(() => {
        expect(screen.queryByText('Page One Athlete')).not.toBeInTheDocument()
      }, { timeout: 3000 })
      expect(await screen.findByRole('alert')).toHaveTextContent(/This preview has expired/i)
    } finally {
      perfSpy.mockRestore()
      dateSpy.mockRestore()
    }
  })

  it('reconciles the open preview to committed rev 2 when a replacement upload aborts an in-flight no-email PATCH and then fails', async () => {
    const user = userEvent.setup()
    const previewRev1 = {
      id: 104,
      source_scope: 'gi',
      status: 'previewed',
      active: true,
      revision: 1,
      counts: { total: 1, ready: 0, repeated: 0, excluded: 0, review: 1, invalid: 0, no_email: 0 },
    }
    const previewRev2 = {
      ...previewRev1,
      revision: 2,
      counts: { total: 1, ready: 1, repeated: 0, excluded: 0, review: 0, invalid: 0, no_email: 1 },
    }
    let serverCommitted = false
    let detailCalls = 0
    const baseGet = apiClient.get.getMockImplementation()
    apiClient.get.mockImplementation((url, config) => {
      if (url === '/organizer/events/11/roster_import_previews') {
        return Promise.resolve({ data: { intake_enabled: true, previews: [previewRev1] } })
      }
      if (url === '/organizer/events/11/roster_import_previews/104') {
        detailCalls += 1
        return Promise.resolve({
          data: {
            preview: serverCommitted ? previewRev2 : previewRev1,
            rows: [
              {
                id: 1041,
                row_number: 1,
                outcome: serverCommitted ? 'ready' : 'review',
                reason_code: 'missing_email',
                display_name: 'Late Commit Athlete',
                email: null,
                email_choice: serverCommitted ? 'issue_without_email' : 'needs_resolution',
                has_member_id: true,
                has_registration_number: false,
                resolvable_for_no_email: true,
              },
            ],
            pagination: { page: 1, per_page: 50, total_count: 1, total_pages: 1 },
          },
        })
      }
      return baseGet(url, config)
    })

    let patchSignal = null
    apiClient.patch.mockImplementationOnce((_url, _body, config) => {
      patchSignal = config?.signal
      // Server commits rev 2 while client PATCH is in flight; Axios rejects with CanceledError on abort
      serverCommitted = true
      return new Promise((_resolve, reject) => {
        const rejectCanceled = () => reject(Object.assign(new Error('canceled'), { name: 'CanceledError', code: 'ERR_CANCELED' }))
        if (patchSignal?.aborted) {
          rejectCanceled()
        } else {
          patchSignal?.addEventListener('abort', rejectCanceled, { once: true })
        }
      })
    })
    apiClient.post.mockRejectedValueOnce({ response: { status: 422, data: { error: 'Bad CSV' } } })

    renderRosterImport()
    expect(await screen.findByText('Late Commit Athlete')).toBeInTheDocument()

    // Select a local file so Build preview is enabled
    await user.upload(screen.getByLabelText(/UTF-8 CSV file/i), makeCsvFile('Full Name,Email\nNew,new@example.test\n', 'new.csv'))
    await user.selectOptions(screen.getByLabelText(/Authoritative file source/i), 'gi')
    await user.click(screen.getByLabelText(/I confirm this file contains eligible participants only/i))

    // Start PATCH (server commits rev 2), then submit a failing replacement upload which aborts the PATCH
    await user.click(screen.getByRole('button', { name: /Issue all missing\/invalid in view without email/i }))
    await user.click(screen.getByRole('button', { name: /Build preview/i }))

    expect(patchSignal?.aborted).toBe(true)
    expect(await screen.findByRole('alert')).toHaveTextContent('Bad CSV')
    expect(await screen.findByText(/rev 2/i)).toBeInTheDocument()
    expect(screen.getByText('Issue without email')).toBeInTheDocument()
    expect(detailCalls).toBe(2)
  })

  it('does not report a false refresh failure when changing filter supersedes a post-save reload', async () => {
    const user = userEvent.setup()
    const previewRev1 = {
      id: 105,
      source_scope: 'gi',
      status: 'previewed',
      active: true,
      revision: 1,
      counts: { total: 1, ready: 0, repeated: 0, excluded: 0, review: 1, invalid: 0, no_email: 0 },
    }
    const previewRev2 = {
      ...previewRev1,
      revision: 2,
      counts: { total: 1, ready: 1, repeated: 0, excluded: 0, review: 0, invalid: 0, no_email: 1 },
    }
    const postSaveGetDeferred = createDeferred()
    let detailCalls = 0
    const baseGet = apiClient.get.getMockImplementation()
    apiClient.get.mockImplementation((url, config) => {
      if (url === '/organizer/events/11/roster_import_previews') {
        return Promise.resolve({ data: { intake_enabled: true, previews: [previewRev1] } })
      }
      if (url === '/organizer/events/11/roster_import_previews/105') {
        detailCalls += 1
        if (detailCalls === 1) {
          return Promise.resolve({
            data: {
              preview: previewRev1,
              rows: [{ id: 1051, row_number: 1, outcome: 'review', reason_code: 'missing_email', display_name: 'Filter Race Athlete', email: null, email_choice: 'needs_resolution', has_member_id: true, has_registration_number: false, resolvable_for_no_email: true }],
              pagination: { page: 1, per_page: 50, total_count: 1, total_pages: 1 },
            },
          })
        }
        if (detailCalls === 2) {
          return postSaveGetDeferred.promise
        }
        return Promise.resolve({
          data: {
            preview: previewRev2,
            rows: [{ id: 1051, row_number: 1, outcome: 'ready', reason_code: 'missing_email', display_name: 'Filter Race Athlete', email: null, email_choice: 'issue_without_email', has_member_id: true, has_registration_number: false, resolvable_for_no_email: true }],
            pagination: { page: 1, per_page: 50, total_count: 1, total_pages: 1 },
          },
        })
      }
      return baseGet(url, config)
    })
    apiClient.patch.mockResolvedValueOnce({ data: { preview: previewRev2 } })

    renderRosterImport()
    expect(await screen.findByText('Filter Race Athlete')).toBeInTheDocument()

    await user.click(screen.getByRole('button', { name: /Issue all missing\/invalid in view without email/i }))
    await waitFor(() => expect(detailCalls).toBe(2))

    // Organizer changes filter before post-save reload finishes -> supersedes call 2
    await user.click(screen.getByRole('button', { name: /^ready$/i }))
    await waitFor(() => expect(detailCalls).toBe(3))

    await act(async () => {
      postSaveGetDeferred.reject(new Error('Aborted'))
      await Promise.resolve()
    })

    expect(await screen.findByText(/rev 2/i)).toBeInTheDocument()
    expect(screen.queryByRole('alert')).not.toBeInTheDocument()
    expect(screen.queryByRole('button', { name: /Refresh preview/i })).not.toBeInTheDocument()
  })

  it('keeps Refresh preview visible when selecting a local CSV clears actionError while refresh is still required', async () => {
    const user = userEvent.setup()
    const previewRev1 = {
      id: 106,
      source_scope: 'gi',
      status: 'previewed',
      active: true,
      revision: 1,
      counts: { total: 1, ready: 0, repeated: 0, excluded: 0, review: 1, invalid: 0, no_email: 0 },
    }
    const previewRev2 = {
      ...previewRev1,
      revision: 2,
      counts: { total: 1, ready: 1, repeated: 0, excluded: 0, review: 0, invalid: 0, no_email: 1 },
    }
    let detailCalls = 0
    const baseGet = apiClient.get.getMockImplementation()
    apiClient.get.mockImplementation((url, config) => {
      if (url === '/organizer/events/11/roster_import_previews') {
        return Promise.resolve({ data: { intake_enabled: true, previews: [previewRev1] } })
      }
      if (url === '/organizer/events/11/roster_import_previews/106') {
        detailCalls += 1
        if (detailCalls === 2) {
          return Promise.reject({ response: { status: 500, data: { error: 'Temporary failure' } } })
        }
        return Promise.resolve({
          data: {
            preview: detailCalls === 1 ? previewRev1 : previewRev2,
            rows: [
              {
                id: 1061,
                row_number: 1,
                outcome: detailCalls === 1 ? 'review' : 'ready',
                reason_code: 'missing_email',
                display_name: 'Keep Refresh Visible Athlete',
                email: null,
                email_choice: detailCalls === 1 ? 'needs_resolution' : 'issue_without_email',
                has_member_id: true,
                has_registration_number: false,
                resolvable_for_no_email: true,
              },
            ],
            pagination: { page: 1, per_page: 50, total_count: 1, total_pages: 1 },
          },
        })
      }
      return baseGet(url, config)
    })
    apiClient.patch.mockResolvedValueOnce({ data: { preview: previewRev2 } })

    renderRosterImport()
    expect(await screen.findByText('Keep Refresh Visible Athlete')).toBeInTheDocument()

    await user.click(screen.getByRole('button', { name: /Issue all missing\/invalid in view without email/i }))
    expect(await screen.findByRole('alert')).toHaveTextContent(/saved, but refreshing the preview failed/i)
    expect(screen.getByRole('button', { name: /Refresh preview/i })).toBeInTheDocument()

    // Select a valid local CSV -> clears actionError, but Refresh preview MUST remain visible!
    await user.upload(screen.getByLabelText(/UTF-8 CSV file/i), makeCsvFile('Full Name,Email\nOther,o@example.test\n', 'other.csv'))
    expect(screen.queryByRole('alert')).not.toBeInTheDocument()
    expect(screen.getByRole('button', { name: /Refresh preview/i })).toBeInTheDocument()
    expect(screen.getByRole('button', { name: /Issue all missing\/invalid in view without email/i })).toBeDisabled()

    await user.click(screen.getByRole('button', { name: /Refresh preview/i }))
    expect(await screen.findByText(/rev 2/i)).toBeInTheDocument()
    expect(screen.queryByRole('button', { name: /Refresh preview/i })).not.toBeInTheDocument()
  })

  it('keeps private rows hidden and exposes Refresh preview recovery when wake re-verification fails transiently', async () => {
    const user = userEvent.setup()
    const monoMs = 1_000
    let wallMs = Date.parse('2026-12-06T10:00:00Z')
    const perfSpy = vi.spyOn(performance, 'now').mockImplementation(() => monoMs)
    const dateSpy = vi.spyOn(Date, 'now').mockImplementation(() => wallMs)
    const visibilityDescriptor = Object.getOwnPropertyDescriptor(document, 'visibilityState')
    try {
      const activePreview = {
        id: 107,
        source_scope: 'gi',
        status: 'previewed',
        active: true,
        revision: 1,
        server_time: '2026-12-06T10:00:00Z',
        expires_at: '2026-12-06T10:05:00Z',
        counts: { total: 1, ready: 1, repeated: 0, excluded: 0, review: 0, invalid: 0, no_email: 0 },
      }
      const recoveredPreview = {
        ...activePreview,
        revision: 2,
      }
      let detailCalls = 0
      const baseGet = apiClient.get.getMockImplementation()
      apiClient.get.mockImplementation((url, config) => {
        if (url === '/organizer/events/11/roster_import_previews') {
          return Promise.resolve({ data: { intake_enabled: true, previews: [activePreview] } })
        }
        if (url === '/organizer/events/11/roster_import_previews/107') {
          detailCalls += 1
          if (detailCalls === 2) {
            return Promise.reject({ response: { status: 500, data: { error: 'Transient wake network error' } } })
          }
          return Promise.resolve({
            data: {
              preview: detailCalls === 1 ? activePreview : recoveredPreview,
              rows: [
                {
                  id: 1071,
                  row_number: 1,
                  outcome: 'ready',
                  display_name: 'Wake Recovery Athlete',
                  email: 'wake@example.test',
                  email_choice: 'use_email',
                  has_member_id: true,
                  has_registration_number: false,
                  resolvable_for_no_email: false,
                },
              ],
              pagination: { page: 1, per_page: 50, total_count: 1, total_pages: 1 },
            },
          })
        }
        return baseGet(url, config)
      })

      renderRosterImport()
      expect(await screen.findByText('Wake Recovery Athlete')).toBeInTheDocument()

      // Simulate wake with backward clock step -> wake GET fails transiently with 500
      wallMs -= 2 * 60_000
      Object.defineProperty(document, 'visibilityState', { configurable: true, value: 'visible' })
      await act(async () => {
        document.dispatchEvent(new Event('visibilitychange'))
        await Promise.resolve()
      })

      // Private rows MUST remain hidden, error shown, and Refresh preview button available
      expect(await screen.findByRole('alert')).toHaveTextContent('Transient wake network error')
      expect(screen.queryByText('Wake Recovery Athlete')).not.toBeInTheDocument()
      const refreshBtn = screen.getByRole('button', { name: /Refresh preview/i })
      expect(refreshBtn).toBeEnabled()

      // Clicking Refresh preview recovers the preview and restores rows cleanly
      await user.click(refreshBtn)
      expect(await screen.findByText('Wake Recovery Athlete')).toBeInTheDocument()
      expect(screen.getByText(/rev 2/i)).toBeInTheDocument()
      expect(screen.queryByRole('button', { name: /Refresh preview/i })).not.toBeInTheDocument()
      expect(detailCalls).toBe(3)
    } finally {
      if (visibilityDescriptor) {
        Object.defineProperty(document, 'visibilityState', visibilityDescriptor)
      } else {
        delete document.visibilityState
      }
      perfSpy.mockRestore()
      dateSpy.mockRestore()
    }
  })

  it('does not abort an in-flight no-email PATCH or discard DELETE when returning to the tab', async () => {
    const user = userEvent.setup()
    const monoMs = 1_000
    const wallMs = Date.parse('2026-12-06T10:00:00Z')
    const perfSpy = vi.spyOn(performance, 'now').mockImplementation(() => monoMs)
    const dateSpy = vi.spyOn(Date, 'now').mockImplementation(() => wallMs)
    const visibilityDescriptor = Object.getOwnPropertyDescriptor(document, 'visibilityState')
    try {
      const previewRev1 = {
        id: 108,
        source_scope: 'gi',
        status: 'previewed',
        active: true,
        revision: 1,
        server_time: '2026-12-06T10:00:00Z',
        expires_at: '2026-12-06T10:05:00Z',
        counts: { total: 1, ready: 0, repeated: 0, excluded: 0, review: 1, invalid: 0, no_email: 0 },
      }
      const previewRev2 = {
        ...previewRev1,
        revision: 2,
        counts: { total: 1, ready: 1, repeated: 0, excluded: 0, review: 0, invalid: 0, no_email: 1 },
      }
      let detailCalls = 0
      const wakeGetAfterPatch = createDeferred()
      const wakeGetAfterDiscard = createDeferred()
      const baseGet = apiClient.get.getMockImplementation()
      apiClient.get.mockImplementation((url, config) => {
        if (url === '/organizer/events/11/roster_import_previews') {
          return Promise.resolve({ data: { intake_enabled: true, previews: [previewRev1] } })
        }
        if (url === '/organizer/events/11/roster_import_previews/108') {
          detailCalls += 1
          if (detailCalls === 1) {
            return Promise.resolve({
              data: {
                preview: previewRev1,
                rows: [{ id: 1081, row_number: 1, outcome: 'review', reason_code: 'missing_email', display_name: 'Tab Return Athlete', email: null, email_choice: 'needs_resolution', has_member_id: true, has_registration_number: false, resolvable_for_no_email: true }],
                pagination: { page: 1, per_page: 50, total_count: 1, total_pages: 1 },
              },
            })
          }
          if (detailCalls === 2) return wakeGetAfterPatch.promise
          if (detailCalls === 3) {
            return Promise.resolve({
              data: {
                preview: previewRev2,
                rows: [{ id: 1081, row_number: 1, outcome: 'ready', reason_code: 'missing_email', display_name: 'Tab Return Athlete', email: null, email_choice: 'issue_without_email', has_member_id: true, has_registration_number: false, resolvable_for_no_email: true }],
                pagination: { page: 1, per_page: 50, total_count: 1, total_pages: 1 },
              },
            })
          }
          return wakeGetAfterDiscard.promise
        }
        return baseGet(url, config)
      })

      const patchDeferred = createDeferred()
      let patchSignal = null
      apiClient.patch.mockImplementationOnce((_url, _body, config) => {
        patchSignal = config?.signal
        return patchDeferred.promise
      })

      renderRosterImport()
      expect(await screen.findByText('Tab Return Athlete')).toBeInTheDocument()

      // 1. Start PATCH, then return to tab -> rows hide for re-verification, but PATCH is NOT aborted
      await user.click(screen.getByRole('button', { name: /Issue all missing\/invalid in view without email/i }))
      expect(patchSignal?.aborted).toBe(false)

      Object.defineProperty(document, 'visibilityState', { configurable: true, value: 'visible' })
      await act(async () => {
        document.dispatchEvent(new Event('visibilitychange'))
        await Promise.resolve()
      })
      expect(patchSignal?.aborted).toBe(false)
      expect(screen.queryByText('Tab Return Athlete')).not.toBeInTheDocument()
      expect(detailCalls).toBe(2)

      // PATCH resolves -> post-PATCH refresh runs and restores committed rev 2 cleanly
      await act(async () => {
        patchDeferred.resolve({ data: { preview: previewRev2 } })
        await Promise.resolve()
      })
      expect(await screen.findByText(/rev 2/i)).toBeInTheDocument()
      expect(screen.getByText('Issue without email')).toBeInTheDocument()

      // 2. Start Discard DELETE, then return to tab -> DELETE is NOT aborted and completes cleanly
      const deleteDeferred = createDeferred()
      let deleteSignal = null
      apiClient.delete.mockImplementationOnce((_url, config) => {
        deleteSignal = config?.signal
        return deleteDeferred.promise
      })

      await user.click(screen.getByRole('button', { name: /Discard preview/i }))
      expect(deleteSignal?.aborted).toBe(false)

      await act(async () => {
        document.dispatchEvent(new Event('visibilitychange'))
        await Promise.resolve()
      })
      expect(deleteSignal?.aborted).toBe(false)
      expect(screen.queryByText('Tab Return Athlete')).not.toBeInTheDocument()

      await act(async () => {
        deleteDeferred.resolve({ data: { preview: { ...previewRev2, active: false, status: 'invalidated' } } })
        await Promise.resolve()
      })
      expect(await screen.findByText('Preview discarded and staged rows cleared.')).toBeInTheDocument()
      expect(screen.queryByRole('button', { name: /Discard preview/i })).not.toBeInTheDocument()
    } finally {
      if (visibilityDescriptor) {
        Object.defineProperty(document, 'visibilityState', visibilityDescriptor)
      } else {
        delete document.visibilityState
      }
      perfSpy.mockRestore()
      dateSpy.mockRestore()
    }
  })

  it('keeps Refresh preview recovery available when a wake recheck is canceled by CSV selection or replaced by a failed filter GET', async () => {
    const user = userEvent.setup()
    const monoMs = 1_000
    const wallMs = Date.parse('2026-12-06T10:00:00Z')
    const perfSpy = vi.spyOn(performance, 'now').mockImplementation(() => monoMs)
    const dateSpy = vi.spyOn(Date, 'now').mockImplementation(() => wallMs)
    const visibilityDescriptor = Object.getOwnPropertyDescriptor(document, 'visibilityState')
    try {
      const activePreview = {
        id: 109,
        source_scope: 'gi',
        status: 'previewed',
        active: true,
        revision: 1,
        server_time: '2026-12-06T10:00:00Z',
        expires_at: '2026-12-06T10:05:00Z',
        counts: { total: 1, ready: 1, repeated: 0, excluded: 0, review: 0, invalid: 0, no_email: 0 },
      }
      const wakeGet1 = createDeferred()
      const wakeGet2 = createDeferred()
      let wakeGet1Signal = null
      let wakeGet2Signal = null
      let detailCalls = 0
      const baseGet = apiClient.get.getMockImplementation()
      apiClient.get.mockImplementation((url, config) => {
        if (url === '/organizer/events/11/roster_import_previews') {
          return Promise.resolve({ data: { intake_enabled: true, previews: [activePreview] } })
        }
        if (url === '/organizer/events/11/roster_import_previews/109') {
          detailCalls += 1
          if (detailCalls === 2) {
            wakeGet1Signal = config?.signal
            return wakeGet1.promise
          }
          if (detailCalls === 4) {
            wakeGet2Signal = config?.signal
            return wakeGet2.promise
          }
          if (detailCalls === 5) return Promise.reject({ response: { status: 500, data: { error: 'Ready filter failed' } } })
          return Promise.resolve({
            data: {
              preview: activePreview,
              rows: [{ id: 1091, row_number: 1, outcome: 'ready', display_name: 'Wake Cancel Athlete', email: 'wc@example.test', email_choice: 'use_email', has_member_id: true, has_registration_number: false, resolvable_for_no_email: false }],
              pagination: { page: 1, per_page: 50, total_count: 1, total_pages: 1 },
            },
          })
        }
        return baseGet(url, config)
      })

      renderRosterImport()
      expect(await screen.findByText('Wake Cancel Athlete')).toBeInTheDocument()

      // 1. Trigger wake recheck, then cancel it by selecting a local CSV -> must stay hidden with Refresh preview
      Object.defineProperty(document, 'visibilityState', { configurable: true, value: 'visible' })
      await act(async () => {
        document.dispatchEvent(new Event('visibilitychange'))
        await Promise.resolve()
      })
      expect(detailCalls).toBe(2)
      expect(wakeGet1Signal?.aborted).toBe(false)
      expect(screen.queryByText('Wake Cancel Athlete')).not.toBeInTheDocument()

      await user.upload(screen.getByLabelText(/UTF-8 CSV file/i), makeCsvFile('Full Name,Email\nOther,o@example.test\n', 'other.csv'))
      expect(wakeGet1Signal?.aborted).toBe(true)
      expect(screen.queryByText(/No rows match this filter/i)).not.toBeInTheDocument()
      expect(screen.getByText(/Preview rows are hidden until refreshed/i)).toBeInTheDocument()
      expect(screen.getByRole('button', { name: /Refresh preview/i })).toBeEnabled()

      await user.click(screen.getByRole('button', { name: /Refresh preview/i }))
      expect(detailCalls).toBe(3)
      expect(await screen.findByText('Wake Cancel Athlete')).toBeInTheDocument()
      expect(screen.queryByRole('button', { name: /Refresh preview/i })).not.toBeInTheDocument()

      // 2. Trigger a second wake recheck and keep wakeGet2 pending, then fail the Ready filter GET ->
      // rows stay hidden and Refresh preview remains available; clicking it recovers
      await act(async () => {
        document.dispatchEvent(new Event('visibilitychange'))
        await Promise.resolve()
      })
      expect(detailCalls).toBe(4)
      expect(wakeGet2Signal?.aborted).toBe(false)
      expect(screen.queryByText('Wake Cancel Athlete')).not.toBeInTheDocument()

      await user.click(screen.getByRole('button', { name: /^ready$/i }))
      expect(detailCalls).toBe(5)
      expect(wakeGet2Signal?.aborted).toBe(true)
      expect(await screen.findByRole('alert')).toHaveTextContent('Ready filter failed')
      expect(screen.queryByText('Wake Cancel Athlete')).not.toBeInTheDocument()
      expect(screen.queryByText(/No rows match this filter/i)).not.toBeInTheDocument()
      expect(screen.getByText(/Preview rows are hidden until refreshed/i)).toBeInTheDocument()
      expect(screen.getByRole('button', { name: /Refresh preview/i })).toBeEnabled()

      await user.click(screen.getByRole('button', { name: /Refresh preview/i }))
      expect(detailCalls).toBe(6)
      expect(await screen.findByText('Wake Cancel Athlete')).toBeInTheDocument()
      expect(screen.queryByRole('button', { name: /Refresh preview/i })).not.toBeInTheDocument()
    } finally {
      if (visibilityDescriptor) {
        Object.defineProperty(document, 'visibilityState', visibilityDescriptor)
      } else {
        delete document.visibilityState
      }
      perfSpy.mockRestore()
      dateSpy.mockRestore()
    }
  })

  it('keeps stale Review rows non-actionable and shows Refresh preview when a post-PATCH reload is superseded by a failed filter GET', async () => {
    const user = userEvent.setup()
    const previewRev1 = {
      id: 110,
      source_scope: 'gi',
      status: 'previewed',
      active: true,
      revision: 1,
      counts: { total: 1, ready: 0, repeated: 0, excluded: 0, review: 1, invalid: 0, no_email: 0 },
    }
    const previewRev2 = {
      ...previewRev1,
      revision: 2,
      counts: { total: 1, ready: 1, repeated: 0, excluded: 0, review: 0, invalid: 0, no_email: 1 },
    }
    const postSaveGet = createDeferred()
    let detailCalls = 0
    const baseGet = apiClient.get.getMockImplementation()
    apiClient.get.mockImplementation((url, config) => {
      if (url === '/organizer/events/11/roster_import_previews') {
        return Promise.resolve({ data: { intake_enabled: true, previews: [previewRev1] } })
      }
      if (url === '/organizer/events/11/roster_import_previews/110') {
        detailCalls += 1
        if (detailCalls === 1) {
          return Promise.resolve({
            data: {
              preview: previewRev1,
              rows: [{ id: 1101, row_number: 1, outcome: 'review', reason_code: 'missing_email', display_name: 'Stale Row Athlete', email: null, email_choice: 'needs_resolution', has_member_id: true, has_registration_number: false, resolvable_for_no_email: true }],
              pagination: { page: 1, per_page: 50, total_count: 1, total_pages: 1 },
            },
          })
        }
        if (detailCalls === 2) return postSaveGet.promise
        if (detailCalls === 3) return Promise.reject({ response: { status: 500, data: { error: 'Ready tab network error' } } })
        return Promise.resolve({
          data: {
            preview: previewRev2,
            rows: [{ id: 1101, row_number: 1, outcome: 'ready', reason_code: 'missing_email', display_name: 'Stale Row Athlete', email: null, email_choice: 'issue_without_email', has_member_id: true, has_registration_number: false, resolvable_for_no_email: true }],
            pagination: { page: 1, per_page: 50, total_count: 1, total_pages: 1 },
          },
        })
      }
      return baseGet(url, config)
    })
    apiClient.patch.mockResolvedValueOnce({ data: { preview: previewRev2 } })

    renderRosterImport()
    expect(await screen.findByText('Stale Row Athlete')).toBeInTheDocument()

    await user.click(screen.getByRole('button', { name: /Issue all missing\/invalid in view without email/i }))
    await waitFor(() => expect(detailCalls).toBe(2))

    // Organizer switches to Ready before post-save reload completes, and the Ready GET fails
    await user.click(screen.getByRole('button', { name: /^ready$/i }))
    expect(await screen.findByRole('alert')).toHaveTextContent('Ready tab network error')

    await act(async () => {
      postSaveGet.reject(Object.assign(new Error('canceled'), { name: 'CanceledError', code: 'ERR_CANCELED' }))
      await Promise.resolve()
    })

    // Old Review row must stay non-actionable and Refresh preview must be shown
    expect(screen.getByRole('checkbox', { name: /Select row 1/i })).toBeDisabled()
    expect(screen.getByRole('button', { name: /Issue all missing\/invalid in view without email/i })).toBeDisabled()
    const refreshBtn = screen.getByRole('button', { name: /Refresh preview/i })
    expect(refreshBtn).toBeEnabled()

    // Clicking Refresh preview loads rev 2 and clears refresh-required state
    await user.click(refreshBtn)
    expect(await screen.findByText(/rev 2/i)).toBeInTheDocument()
    expect(screen.getByText('Issue without email')).toBeInTheDocument()
    expect(screen.queryByRole('button', { name: /Refresh preview/i })).not.toBeInTheDocument()
  })

  it('does not resurface an older active preview when the newest preview is inactive (SF #1)', async () => {
    const baseGet = apiClient.get.getMockImplementation()
    apiClient.get.mockImplementation((url, config) => {
      if (url === '/organizer/events/11/roster_import_previews') {
        return Promise.resolve({
          data: {
            intake_enabled: true,
            previews: [
              {
                id: 88, source_scope: 'gi', status: 'invalidated', active: false, revision: 2,
                counts: { total: 0, ready: 0, repeated: 0, already_issued: 0, excluded: 0, review: 0, invalid: 0, no_email: 0 },
              },
              {
                id: 77, source_scope: 'gi', status: 'previewed', active: true, revision: 1,
                counts: { total: 2, ready: 2, repeated: 0, already_issued: 0, excluded: 0, review: 0, invalid: 0, no_email: 0 },
              },
            ],
          },
        })
      }
      return baseGet(url, config)
    })

    renderRosterImport()
    expect(await screen.findByLabelText(/UTF-8 CSV file/i)).toBeInTheDocument()
    expect(screen.queryByText('田中 太郎')).not.toBeInTheDocument()
    expect(screen.queryByRole('button', { name: /Discard preview/i })).not.toBeInTheDocument()
  })

  it('shows Refresh preview button on a failed initial detail load and retries cleanly (SF #2)', async () => {
    const user = userEvent.setup()
    const baseGet = apiClient.get.getMockImplementation()
    let detailCalls = 0
    apiClient.get.mockImplementation((url, config) => {
      if (url === '/organizer/events/11/roster_import_previews') {
        return Promise.resolve({
          data: {
            intake_enabled: true,
            previews: [{
              id: 77, source_scope: 'gi', status: 'previewed', active: true, revision: 2,
              counts: { total: 2, ready: 2, repeated: 0, already_issued: 0, excluded: 0, review: 0, invalid: 0, no_email: 1 },
            }],
          },
        })
      }
      if (url === '/organizer/events/11/roster_import_previews/77') {
        detailCalls += 1
        if (detailCalls === 1) {
          return Promise.reject({ response: { status: 500, data: { error: 'Transient preview detail error' } } })
        }
        return baseGet(url, config)
      }
      return baseGet(url, config)
    })

    renderRosterImport()
    expect(await screen.findByRole('alert')).toHaveTextContent('Transient preview detail error')
    expect(screen.getByText('Preview rows are hidden until refreshed.')).toBeInTheDocument()
    expect(screen.queryByText('No rows match this filter.')).not.toBeInTheDocument()

    const refreshBtn = screen.getByRole('button', { name: /Refresh preview/i })
    expect(refreshBtn).toBeEnabled()
    await user.click(refreshBtn)

    expect(await screen.findByText('田中 太郎')).toBeInTheDocument()
    expect(screen.queryByRole('button', { name: /Refresh preview/i })).not.toBeInTheDocument()
  })

  it('supports bulk commit, door lookup, and unlisted manual add with and without email (a1.02 + G5)', async () => {
    const user = userEvent.setup()
    const baseGet = apiClient.get.getMockImplementation()
    apiClient.get.mockImplementation((url, config) => {
      if (url === '/organizer/events/11/roster_import_previews') {
        return Promise.resolve({
          data: {
            intake_enabled: true,
            issuance_enabled: true,
            can_issue: true,
            previews: [{
              id: 77, source_scope: 'gi', status: 'previewed', active: true, revision: 2,
              counts: { total: 2, ready: 2, repeated: 0, already_issued: 0, excluded: 0, review: 0, invalid: 0, no_email: 1 },
            }],
          },
        })
      }
      if (url === '/organizer/events/11/roster_participants') {
        return Promise.resolve({
          data: {
            participants: [],
            pagination: { page: 1, per_page: 25, total_count: 0, total_pages: 0 },
          },
        })
      }
      return baseGet(url, config)
    })

    apiClient.post.mockImplementation((url, body, config) => {
      if (url === '/organizer/events/11/roster_import_previews/77/commit') {
        return Promise.resolve({
          data: {
            replayed: false,
            commit_run: {
              id: 501,
              status: 'queued',
              total_eligible_rows: 2,
              issued_count: 0,
              already_issued_count: 0,
              no_email_count: 0,
            },
          },
        })
      }
      if (url === '/organizer/events/11/roster_commit_runs/501/pause') {
        return Promise.resolve({
          data: {
            commit_run: {
              id: 501,
              status: 'paused_operator',
              total_eligible_rows: 2,
              issued_count: 1,
              already_issued_count: 0,
              no_email_count: 0,
            },
          },
        })
      }
      if (url === '/organizer/events/11/roster_manual_issues') {
        return Promise.resolve({
          data: {
            outcome: 'issued',
            replayed: false,
            manual_request_id: 901,
            channel: body.channel,
            participant: {
              id: 301,
              display_name: body.display_name,
              email_delivery_intent: body.issue_without_email ? 'no_email' : 'held',
            },
            order: { id: 401, reference: 'HP-DOOR-001', status: 'completed', buyer_email: body.email },
            ticket: { id: 601, status: 'valid', attendee_name: body.display_name, attendee_email: body.email },
          },
        })
      }
      return Promise.resolve({ data: {}, config })
    })

    renderRosterImport()
    expect(await screen.findByText('田中 太郎')).toBeInTheDocument()

    // 1. Bulk commit & pause control
    await user.click(screen.getByRole('button', { name: /Commit ready rows \(2\)/i }))
    expect(await screen.findByText(/Commit run #501:/i)).toBeInTheDocument()
    const commitCall = apiClient.post.mock.calls.find(([u]) => u.endsWith('/commit'))
    expect(commitCall[1]).toEqual({ expected_revision: 2 })
    expect(commitCall[2].headers['Idempotency-Key']).toMatch(/^roster-commit-/)

    await user.click(screen.getByRole('button', { name: /Pause run/i }))
    expect(await screen.findByRole('button', { name: /Resume run/i })).toBeInTheDocument()
    expect(screen.getByRole('button', { name: /Cancel run/i })).toBeInTheDocument()

    // 2. Door lookup for unlisted athlete
    await user.type(screen.getByLabelText(/Search issued participants/i), 'Walkup Athlete')
    await user.click(screen.getByRole('button', { name: /Lookup participant/i }))
    expect(await screen.findByText(/No issued participants matched this lookup/i)).toBeInTheDocument()

    // 3. Door manual add with explicit Issue without email (G5)
    await user.type(screen.getByLabelText(/Participant full name/i), 'Walkup Athlete')
    const noEmailCheckbox = screen.getByRole('checkbox', { name: /Issue without email/i })
    await user.click(noEmailCheckbox)
    expect(screen.getByLabelText(/Participant contact email/i)).toBeDisabled()
    await user.click(screen.getByRole('button', { name: /Issue manual participant ticket/i }))

    expect(await screen.findByText(/Issued complimentary ticket for Walkup Athlete \(HP-DOOR-001\) · No email\./i)).toBeInTheDocument()
    const manualCall = apiClient.post.mock.calls.find(([u]) => u.endsWith('/roster_manual_issues'))
    expect(manualCall[1]).toMatchObject({
      channel: 'door',
      display_name: 'Walkup Athlete',
      email: null,
      issue_without_email: true,
    })
    expect(manualCall[2].headers['Idempotency-Key']).toMatch(/^roster-manual-/)
  })

  it('keeps paced roster confirmation mail controls hidden when mail_release_enabled is false', async () => {
    const baseGet = apiClient.get.getMockImplementation()
    apiClient.get.mockImplementation((url, config) => {
      if (url === '/organizer/events/11/roster_import_previews') {
        return Promise.resolve({
          data: { intake_enabled: true, issuance_enabled: true, mail_release_enabled: false, can_issue: true, previews: [] },
        })
      }
      return baseGet(url, config)
    })

    renderRosterImport()
    expect(await screen.findByText(/3\. Door lookup & unlisted participant add/i)).toBeInTheDocument()
    expect(screen.queryByText(/4\. Paced roster confirmation mail/i)).not.toBeInTheDocument()
  })

  it('shows flag-gated paced roster mail status, releases held confirmations, and corrects recipient emails', async () => {
    const user = userEvent.setup()
    const baseGet = apiClient.get.getMockImplementation()
    let mailCallCount = 0

    apiClient.get.mockImplementation((url, config) => {
      if (url === '/organizer/events/11/roster_import_previews') {
        return Promise.resolve({
          data: { intake_enabled: true, issuance_enabled: true, mail_release_enabled: true, can_issue: true, previews: [] },
        })
      }
      if (url === '/organizer/events/11/roster_mail') {
        mailCallCount += 1
        return Promise.resolve({
          data: {
            mail_release_enabled: true,
            event_mail_expired: false,
            counts: {
              total: 3,
              held: mailCallCount === 1 ? 1 : 0,
              released: mailCallCount === 1 ? 1 : 2,
              no_email: 1,
              deliveries: { queued: 1, sent: 1, delivered: 0, failed: 0, bounced: 0, suppressed: 0, cancelled: 0, unknown: 0 },
            },
            quota: {
              min_spacing_seconds: 1.0,
              max_requests_per_second: 1.0,
              max_batch_size: 100,
              next_batch_size: mailCallCount === 1 ? 1 : 0,
              organization_sent_or_queued_last_24h: 2,
              headroom_status: 'available',
              sufficient_headroom_for_single: true,
              sufficient_headroom_for_next_batch: true,
              sufficient_headroom_for_held: true,
            },
            participant_tickets: [
              {
                id: 701,
                order_id: 801,
                order_reference: 'HP-ROSTER-1',
                display_name: 'Maria Cruz',
                recipient_email: 'maria@example.test',
                confirmation_state: mailCallCount === 1 ? 'held' : 'released',
                status: 'active',
                can_release: mailCallCount === 1,
                can_correct: true,
                requires_credential_rotation_on_correct: false,
                active_delivery: mailCallCount === 1 ? null : { id: 901, status: 'queued', provider_outcome_unknown: false },
              },
              {
                id: 702,
                order_id: 802,
                order_reference: 'HP-ROSTER-2',
                display_name: 'Kenji Sato',
                recipient_email: 'wrong@example.test',
                confirmation_state: 'released',
                status: 'active',
                can_release: false,
                can_correct: true,
                requires_credential_rotation_on_correct: true,
                active_delivery: { id: 902, status: 'sent', provider_outcome_unknown: false },
              },
              {
                id: 703,
                order_id: 803,
                order_reference: 'HP-ROSTER-3',
                display_name: 'Door Athlete',
                recipient_email: null,
                confirmation_state: 'no_email',
                status: 'active',
                can_release: false,
                can_correct: false,
                requires_credential_rotation_on_correct: false,
                active_delivery: null,
              },
            ],
          },
        })
      }
      return baseGet(url, config)
    })

    apiClient.post.mockImplementation((url, body) => {
      if (url === '/organizer/events/11/roster_mail/release') {
        return Promise.resolve({
          data: { release_reference: 'roster-release/test', released_count: 1, already_released_count: 0, skipped_count: 0, items: [] },
        })
      }
      if (url === '/organizer/events/11/roster_mail/correct_recipient') {
        return Promise.resolve({
          data: {
            participant_ticket_id: body.participant_ticket_id,
            previous_delivery_id: 902,
            replacement_delivery_id: 903,
            credentials_rotated: body.rotate_credentials,
            manifest_generation: 4,
            scheduled_at: '2027-01-01T00:00:02Z',
          },
        })
      }
      return Promise.resolve({ data: {} })
    })

    renderRosterImport()

    expect(await screen.findByText(/4\. Paced roster confirmation mail/i)).toBeInTheDocument()
    expect(await screen.findByText(/Pacing: at least 1s between confirmation emails/i)).toBeInTheDocument()
    expect(screen.getByText('HP-ROSTER-1')).toBeInTheDocument()
    expect(screen.getByText('No email (door only)')).toBeInTheDocument()

    // Release held confirmations requires explicit confirmation before POSTing
    await user.click(screen.getByRole('button', { name: /Release next 1 confirmation$/i }))
    expect(apiClient.post).not.toHaveBeenCalledWith('/organizer/events/11/roster_mail/release', expect.anything(), expect.anything())
    expect(screen.getByText(/Send 1 participant confirmation email now\?/i)).toBeInTheDocument()
    await user.click(screen.getByRole('button', { name: /Confirm release \(1\)/i }))
    expect(await screen.findByText(/Released 1 confirmation email into the paced delivery queue\./i)).toBeInTheDocument()
    expect(apiClient.post).toHaveBeenCalledWith(
      '/organizer/events/11/roster_mail/release',
      { release_all_held: true, limit: 1 },
      expect.anything()
    )

    // Correct recipient on accepted delivery (shows credential rotation notice)
    const correctButtons = screen.getAllByRole('button', { name: /Correct email/i })
    await user.click(correctButtons[1])
    expect(screen.getByText(/saving will rotate the old ticket QR code and guest order link/i)).toBeInTheDocument()
    const emailInput = screen.getByLabelText(/Corrected recipient email/i)
    await user.clear(emailInput)
    await user.type(emailInput, 'kenji.fixed@example.test')
    await user.click(screen.getByRole('button', { name: /Save recipient/i }))

    expect(await screen.findByText(/Recipient updated, previous ticket links and QR codes rotated, and replacement confirmation queued\./i)).toBeInTheDocument()
    expect(apiClient.post).toHaveBeenCalledWith(
      '/organizer/events/11/roster_mail/correct_recipient',
      expect.objectContaining({
        participant_ticket_id: 702,
        new_email: 'kenji.fixed@example.test',
        rotate_credentials: true,
      }),
      expect.anything()
    )
  })

  const mailStatusResponse = (participantTickets) => ({
    data: {
      mail_release_enabled: true,
      event_mail_expired: false,
      counts: {
        total: participantTickets.length, held: 0, released: participantTickets.length, no_email: 0,
        deliveries: { queued: 0, sent: participantTickets.length, delivered: 0, failed: 0, bounced: 0, suppressed: 0, cancelled: 0, unknown: 0 },
      },
      quota: {
        min_spacing_seconds: 1.0, max_requests_per_second: 1.0, max_batch_size: 100, next_batch_size: 0,
        organization_sent_or_queued_last_24h: 1, headroom_status: 'available', sufficient_headroom_for_single: true,
        sufficient_headroom_for_next_batch: true, sufficient_headroom_for_held: true,
      },
      participant_tickets: participantTickets,
      pagination: { page: 1, per_page: 50, total_count: participantTickets.length, total_pages: 1 },
    },
  })

  const sentMailTicket = {
    id: 751,
    order_id: 851,
    order_reference: 'HP-MAIL-1',
    display_name: 'Private Mail Athlete',
    recipient_email: 'private-mail@example.test',
    confirmation_state: 'released',
    status: 'active',
    can_release: false,
    can_correct: true,
    requires_credential_rotation_on_correct: false,
    active_delivery: { id: 951, status: 'sent', provider_outcome_unknown: false },
  }

  it('keeps roster mail available after a successful preview discard', async () => {
    const user = userEvent.setup()
    const baseGet = apiClient.get.getMockImplementation()
    apiClient.get.mockImplementation((url, config) => {
      if (url === '/organizer/events/11/roster_import_previews') {
        return Promise.resolve({
          data: {
            intake_enabled: true, issuance_enabled: true, mail_release_enabled: true, can_issue: true,
            previews: [{
              id: 77, source_scope: 'gi', status: 'previewed', active: true, revision: 2,
              counts: { total: 2, ready: 2, repeated: 0, excluded: 0, review: 0, invalid: 0, no_email: 1 },
            }],
          },
        })
      }
      if (url === '/organizer/events/11/roster_mail') return Promise.resolve(mailStatusResponse([sentMailTicket]))
      return baseGet(url, config)
    })
    apiClient.delete.mockResolvedValueOnce({ data: { preview: { id: 77, status: 'invalidated', active: false } } })

    renderRosterImport()
    expect(await screen.findByText('HP-MAIL-1')).toBeInTheDocument()
    expect(await screen.findByText('田中 太郎')).toBeInTheDocument()

    await user.click(screen.getByRole('button', { name: /Discard preview/i }))
    expect(await screen.findByText('Preview discarded and staged rows cleared.')).toBeInTheDocument()
    expect(screen.queryByText('田中 太郎')).not.toBeInTheDocument()
    expect(screen.getByText(/4\. Paced roster confirmation mail/i)).toBeInTheDocument()
    expect(screen.getByText('HP-MAIL-1')).toBeInTheDocument()
  })

  it('clears loaded roster mail data and the correction draft when a refresh is denied with 403', async () => {
    const user = userEvent.setup()
    const baseGet = apiClient.get.getMockImplementation()
    let mailCalls = 0
    apiClient.get.mockImplementation((url, config) => {
      if (url === '/organizer/events/11/roster_import_previews') {
        return Promise.resolve({
          data: { intake_enabled: true, issuance_enabled: true, mail_release_enabled: true, can_issue: true, previews: [] },
        })
      }
      if (url === '/organizer/events/11/roster_mail') {
        mailCalls += 1
        if (mailCalls === 1) return Promise.resolve(mailStatusResponse([sentMailTicket]))
        return Promise.reject({ response: { status: 403, data: { error: 'Only the organization owner can manage roster confirmation mail.' } } })
      }
      return baseGet(url, config)
    })

    renderRosterImport()
    expect(await screen.findByText('Private Mail Athlete')).toBeInTheDocument()
    await user.click(screen.getByRole('button', { name: /Correct email/i }))
    const emailInput = screen.getByLabelText(/Corrected recipient email/i)
    await user.clear(emailInput)
    await user.type(emailInput, 'draft-secret@example.test')

    await user.click(screen.getByRole('button', { name: /Refresh/i }))

    expect(await screen.findByText('Only the organization owner can manage roster confirmation mail.')).toBeInTheDocument()
    expect(screen.queryByText('Private Mail Athlete')).not.toBeInTheDocument()
    expect(screen.queryByText('private-mail@example.test')).not.toBeInTheDocument()
    expect(screen.queryByDisplayValue('draft-secret@example.test')).not.toBeInTheDocument()
    expect(screen.queryByText(/4\. Paced roster confirmation mail/i)).not.toBeInTheDocument()
  })

  it('refreshes mail status and blocks another batch release after an uncertain release-all response', async () => {
    const user = userEvent.setup()
    const baseGet = apiClient.get.getMockImplementation()
    let held = 150
    let mailCalls = 0
    let refreshGate = null
    apiClient.get.mockImplementation((url, config) => {
      if (url === '/organizer/events/11/roster_import_previews') {
        return Promise.resolve({
          data: { intake_enabled: true, issuance_enabled: true, mail_release_enabled: true, can_issue: true, previews: [] },
        })
      }
      if (url === '/organizer/events/11/roster_mail') {
        mailCalls += 1
        const response = mailStatusResponse([])
        response.data.counts = { ...response.data.counts, total: 150, held, released: 150 - held }
        response.data.quota = { ...response.data.quota, next_batch_size: Math.min(held, 100) }
        if (refreshGate) return refreshGate.then(() => response)
        return Promise.resolve(response)
      }
      return baseGet(url, config)
    })
    // The server committed the first batch, but the response was lost.
    apiClient.post.mockImplementation(url => {
      if (url === '/organizer/events/11/roster_mail/release') {
        held = 50
        return Promise.reject(new Error('Network Error'))
      }
      return Promise.resolve({ data: {} })
    })

    renderRosterImport()
    await user.click(await screen.findByRole('button', { name: /Release next 100 confirmations$/i }))
    let releaseRefresh
    refreshGate = new Promise(resolve => { releaseRefresh = resolve })
    const callsBefore = mailCalls
    await user.click(screen.getByRole('button', { name: /Confirm release \(100\)/i }))

    // Until the refreshed status arrives, the stale "next 100" batch cannot be released again.
    await waitFor(() => expect(mailCalls).toBe(callsBefore + 1))
    expect(screen.getByRole('button', { name: /Release next 100 confirmations$/i })).toBeDisabled()
    refreshGate = null
    releaseRefresh()

    expect(await screen.findByText(/couldn't confirm whether the last release ran/i)).toBeInTheDocument()
    expect(screen.getByText(/Mail status was refreshed; check the held count before releasing again\./i)).toBeInTheDocument()
    const nextBatch = await screen.findByRole('button', { name: /Release next 50 confirmations$/i })
    await waitFor(() => expect(nextBatch).toBeEnabled())
    expect(apiClient.post).toHaveBeenCalledTimes(1)
  })

  it('keeps correction controls locked while a recipient save is pending', async () => {
    const user = userEvent.setup()
    const baseGet = apiClient.get.getMockImplementation()
    const otherTicket = {
      ...sentMailTicket, id: 752, order_id: 852, order_reference: 'HP-MAIL-2',
      display_name: 'Second Mail Athlete', recipient_email: 'second-mail@example.test',
    }
    apiClient.get.mockImplementation((url, config) => {
      if (url === '/organizer/events/11/roster_import_previews') {
        return Promise.resolve({
          data: { intake_enabled: true, issuance_enabled: true, mail_release_enabled: true, can_issue: true, previews: [] },
        })
      }
      if (url === '/organizer/events/11/roster_mail') return Promise.resolve(mailStatusResponse([sentMailTicket, otherTicket]))
      return baseGet(url, config)
    })
    let finishSave
    apiClient.post.mockImplementation(url => {
      if (url === '/organizer/events/11/roster_mail/correct_recipient') {
        return new Promise(resolve => {
          finishSave = () => resolve({ data: { credentials_rotated: false, previous_delivery_id: null, replacement_delivery_id: null } })
        })
      }
      return Promise.resolve({ data: {} })
    })

    renderRosterImport()
    expect(await screen.findByText('Second Mail Athlete')).toBeInTheDocument()
    await user.click(screen.getAllByRole('button', { name: /Correct email/i })[0])
    const emailInput = screen.getByLabelText(/Corrected recipient email/i)
    await user.clear(emailInput)
    await user.type(emailInput, 'first-fixed@example.test')
    await user.click(screen.getByRole('button', { name: /Save recipient/i }))

    expect(await screen.findByRole('button', { name: /Saving…/i })).toBeDisabled()
    expect(screen.getByRole('button', { name: /^Cancel$/i })).toBeDisabled()
    const otherCorrect = screen.getByRole('button', { name: /Correct email/i })
    expect(otherCorrect).toBeDisabled()
    await user.click(otherCorrect)
    expect(screen.getByDisplayValue('first-fixed@example.test')).toBeInTheDocument()

    finishSave()
    expect(await screen.findByText(/Recipient email updated/i)).toBeInTheDocument()
    await waitFor(() => expect(screen.getAllByRole('button', { name: /Correct email/i })).toHaveLength(2))
    screen.getAllByRole('button', { name: /Correct email/i }).forEach(button => expect(button).toBeEnabled())
  })

  it('reports a privacy-suppressed replacement as not sent instead of queued', async () => {
    const user = userEvent.setup()
    const baseGet = apiClient.get.getMockImplementation()
    apiClient.get.mockImplementation((url, config) => {
      if (url === '/organizer/events/11/roster_import_previews') {
        return Promise.resolve({
          data: { intake_enabled: true, issuance_enabled: true, mail_release_enabled: true, can_issue: true, previews: [] },
        })
      }
      if (url === '/organizer/events/11/roster_mail') {
        return Promise.resolve(mailStatusResponse([{ ...sentMailTicket, requires_credential_rotation_on_correct: true }]))
      }
      return baseGet(url, config)
    })
    apiClient.post.mockResolvedValue({
      data: {
        participant_ticket_id: 751, previous_delivery_id: 951, replacement_delivery_id: 952,
        credentials_rotated: true, manifest_generation: 5, scheduled_at: null,
      },
    })

    renderRosterImport()
    expect(await screen.findByText('Private Mail Athlete')).toBeInTheDocument()
    await user.click(screen.getByRole('button', { name: /Correct email/i }))
    const emailInput = screen.getByLabelText(/Corrected recipient email/i)
    await user.clear(emailInput)
    await user.type(emailInput, 'suppressed@example.test')
    await user.click(screen.getByRole('button', { name: /Save recipient/i }))

    expect(await screen.findByText(
      'Recipient updated and previous ticket links and QR codes rotated. The replacement confirmation was not sent because the new address is suppressed.'
    )).toBeInTheDocument()
    expect(screen.queryByText(/replacement confirmation queued/i)).not.toBeInTheDocument()
  })

  it('caps batch release button at 100, requires explicit confirmation, blocks on insufficient headroom, and reports held-ticket corrections accurately (SF3 + copy nits)', async () => {
    const user = userEvent.setup()
    const baseGet = apiClient.get.getMockImplementation()
    let headroomSufficient = false

    apiClient.get.mockImplementation((url, config) => {
      if (url === '/organizer/events/11/roster_import_previews') {
        return Promise.resolve({
          data: { intake_enabled: true, issuance_enabled: true, mail_release_enabled: true, can_issue: true, previews: [] },
        })
      }
      if (url === '/organizer/events/11/roster_mail') {
        return Promise.resolve({
          data: {
            mail_release_enabled: true,
            event_mail_expired: false,
            counts: {
              total: 150,
              held: 150,
              released: 0,
              no_email: 0,
              deliveries: { queued: 0, sent: 0, delivered: 0, failed: 0, bounced: 0, suppressed: 0, cancelled: 0, unknown: 0 },
            },
            quota: {
              min_spacing_seconds: 2.0,
              max_requests_per_second: 0.5,
              max_batch_size: 100,
              next_batch_size: 100,
              organization_sent_or_queued_last_24h: 40,
              headroom_status: headroomSufficient ? 'low' : 'insufficient',
              sufficient_headroom_for_single: true,
              sufficient_headroom_for_next_batch: headroomSufficient,
              sufficient_headroom_for_held: false,
            },
            participant_tickets: [
              {
                id: 711,
                order_id: 811,
                order_reference: 'HP-HELD-1',
                display_name: 'Held Athlete',
                recipient_email: 'held.typo@example.test',
                confirmation_state: 'held',
                status: 'active',
                can_release: true,
                can_correct: true,
                requires_credential_rotation_on_correct: false,
                active_delivery: null,
              },
            ],
          },
        })
      }
      return baseGet(url, config)
    })

    apiClient.post.mockImplementation((url, body) => {
      if (url === '/organizer/events/11/roster_mail/release') {
        return Promise.resolve({
          data: { release_reference: 'roster-release/batch-100', released_count: 100, already_released_count: 0, skipped_count: 0, items: [] },
        })
      }
      if (url === '/organizer/events/11/roster_mail/correct_recipient') {
        return Promise.resolve({
          data: {
            participant_ticket_id: body.participant_ticket_id,
            previous_delivery_id: null,
            replacement_delivery_id: null,
            credentials_rotated: false,
            manifest_generation: 2,
          },
        })
      }
      return Promise.resolve({ data: {} })
    })

    renderRosterImport()

    // 1. Batch button shows exact capped batch size (min(150, 100) = 100) and is disabled when headroom is insufficient
    const releaseBtn = await screen.findByRole('button', { name: /Release next 100 confirmations$/i })
    expect(releaseBtn).toBeDisabled()
    expect(screen.getByText(/Daily email headroom is currently insufficient for the next batch of 100 confirmation emails/i)).toBeInTheDocument()

    // 2. Correcting a HELD ticket with no prior delivery does NOT claim a prior email was cancelled
    await user.click(screen.getByRole('button', { name: /Correct email/i }))
    const emailInput = screen.getByLabelText(/Corrected recipient email/i)
    await user.clear(emailInput)
    await user.type(emailInput, 'held.fixed@example.test')
    await user.click(screen.getByRole('button', { name: /Save recipient/i }))
    expect(await screen.findByText(/Recipient email updated\. Confirmation remains held until released\./i)).toBeInTheDocument()
    expect(screen.queryByText(/cancelled/i)).not.toBeInTheDocument()

    // 3. Once headroom is sufficient, clicking Release opens confirmation; Cancel aborts without POST; Confirm fires POST with limit: 100
    headroomSufficient = true
    await user.click(screen.getByRole('button', { name: /Refresh mail status/i }))
    const enabledBtn = await screen.findByRole('button', { name: /Release next 100 confirmations$/i })
    await waitFor(() => expect(enabledBtn).toBeEnabled())

    await user.click(enabledBtn)
    expect(screen.getByText(/Send 100 participant confirmation emails now\?/i)).toBeInTheDocument()
    expect(screen.getByText(/50 additional held confirmations will stay held for a later batch\./i)).toBeInTheDocument()
    expect(apiClient.post).not.toHaveBeenCalledWith('/organizer/events/11/roster_mail/release', expect.anything(), expect.anything())

    await user.click(screen.getByRole('button', { name: /^Cancel$/i }))
    expect(screen.queryByText(/Send 100 participant confirmation emails now\?/i)).not.toBeInTheDocument()
    expect(apiClient.post).not.toHaveBeenCalledWith('/organizer/events/11/roster_mail/release', expect.anything(), expect.anything())

    await user.click(enabledBtn)
    await user.click(screen.getByRole('button', { name: /Confirm release \(100\)/i }))
    expect(await screen.findByText(/Released 100 confirmation emails into the paced delivery queue\./i)).toBeInTheDocument()
    expect(apiClient.post).toHaveBeenCalledWith(
      '/organizer/events/11/roster_mail/release',
      { release_all_held: true, limit: 100 },
      expect.anything()
    )
  })

  it('paginates roster confirmation mail table via Previous/Next and preserves current page after release refresh (SF-4)', async () => {
    const user = userEvent.setup()
    const baseGet = apiClient.get.getMockImplementation()
    const requestedPages = []

    apiClient.get.mockImplementation((url, config) => {
      if (url === '/organizer/events/11/roster_import_previews') {
        return Promise.resolve({
          data: { intake_enabled: true, issuance_enabled: true, mail_release_enabled: true, can_issue: true, previews: [] },
        })
      }
      if (url === '/organizer/events/11/roster_mail') {
        const reqPage = config?.params?.page ?? 1
        requestedPages.push({ page: reqPage, per_page: config?.params?.per_page })
        const isPage2 = reqPage === 2
        return Promise.resolve({
          data: {
            mail_release_enabled: true,
            event_mail_expired: false,
            counts: {
              total: 55,
              held: 55,
              released: 0,
              no_email: 0,
              deliveries: { queued: 0, sent: 0, delivered: 0, failed: 0, bounced: 0, suppressed: 0, cancelled: 0, unknown: 0 },
            },
            quota: {
              min_spacing_seconds: 1.0,
              max_requests_per_second: 1.0,
              max_batch_size: 100,
              next_batch_size: 55,
              organization_sent_or_queued_last_24h: 0,
              headroom_status: 'available',
              sufficient_headroom_for_single: true,
              sufficient_headroom_for_next_batch: true,
              sufficient_headroom_for_held: true,
            },
            pagination: {
              page: isPage2 ? 2 : 1,
              per_page: 50,
              total_count: 55,
              total_pages: 2,
            },
            participant_tickets: isPage2
              ? [
                  {
                    id: 751,
                    order_id: 851,
                    order_reference: 'HP-PAGE2-1',
                    display_name: 'Page Two Athlete',
                    recipient_email: 'page2@example.test',
                    confirmation_state: 'held',
                    status: 'active',
                    can_release: true,
                    can_correct: true,
                    requires_credential_rotation_on_correct: false,
                    active_delivery: null,
                  },
                ]
              : [
                  {
                    id: 701,
                    order_id: 801,
                    order_reference: 'HP-PAGE1-1',
                    display_name: 'Page One Athlete',
                    recipient_email: 'page1@example.test',
                    confirmation_state: 'held',
                    status: 'active',
                    can_release: true,
                    can_correct: true,
                    requires_credential_rotation_on_correct: false,
                    active_delivery: null,
                  },
                ],
          },
        })
      }
      return baseGet(url, config)
    })

    apiClient.post.mockImplementation(url => {
      if (url === '/organizer/events/11/roster_mail/release') {
        return Promise.resolve({
          data: { release_reference: 'roster-release/page2', released_count: 1, already_released_count: 0, skipped_count: 0, items: [] },
        })
      }
      return Promise.resolve({ data: {} })
    })

    renderRosterImport()

    expect(await screen.findByText('Page One Athlete')).toBeInTheDocument()
    const nav = screen.getByRole('navigation', { name: 'Roster confirmation mail pagination' })
    expect(nav).toHaveTextContent('Page 1 of 2 · 55 total')
    expect(requestedPages[0]).toEqual({ page: 1, per_page: 50 })

    const prevBtn = screen.getByRole('button', { name: 'Previous' })
    const nextBtn = screen.getByRole('button', { name: 'Next' })
    expect(prevBtn).toBeDisabled()
    expect(nextBtn).toBeEnabled()

    // Click Next -> fetches page=2, per_page=50 and renders page 2 rows
    await user.click(nextBtn)
    expect(await screen.findByText('Page Two Athlete')).toBeInTheDocument()
    expect(screen.queryByText('Page One Athlete')).not.toBeInTheDocument()
    expect(nav).toHaveTextContent('Page 2 of 2 · 55 total')
    expect(requestedPages[1]).toEqual({ page: 2, per_page: 50 })
    expect(prevBtn).toBeEnabled()
    expect(nextBtn).toBeDisabled()

    // Releasing a row on page 2 refreshes page=2 rather than snapping back to page 1
    await user.click(screen.getByRole('button', { name: /^Release$/i }))
    await waitFor(() => expect(requestedPages).toHaveLength(3))
    expect(requestedPages[2]).toEqual({ page: 2, per_page: 50 })
    expect(screen.getByText('Page Two Athlete')).toBeInTheDocument()
  })

  it('loads an existing paused_stock commit run on initial reload with Resume/Cancel controls and disables duplicate commit (SF-1)', async () => {
    const user = userEvent.setup()
    const baseGet = apiClient.get.getMockImplementation()
    apiClient.get.mockImplementation((url, config) => {
      if (url === '/organizer/events/11/roster_import_previews') {
        return Promise.resolve({
          data: {
            intake_enabled: true,
            issuance_enabled: true,
            can_issue: true,
            previews: [{
              id: 77, source_scope: 'gi', status: 'previewed', active: true, revision: 2,
              counts: { total: 2, ready: 2, repeated: 0, already_issued: 0, excluded: 0, review: 0, invalid: 0, no_email: 1 },
            }],
          },
        })
      }
      if (url === '/organizer/events/11/roster_commit_runs') {
        return Promise.resolve({
          data: {
            issuance_enabled: true,
            commit_runs: [{
              id: 502,
              roster_import_preview_id: 77,
              status: 'paused_stock',
              total_eligible_rows: 2,
              issued_count: 1,
              already_issued_count: 0,
              no_email_count: 0,
              pause_reason: 'insufficient_hold_capacity',
            }],
          },
        })
      }
      return baseGet(url, config)
    })

    apiClient.post.mockImplementation(url => {
      if (url === '/organizer/events/11/roster_commit_runs/502/resume') {
        return Promise.resolve({
          data: {
            commit_run: {
              id: 502,
              roster_import_preview_id: 77,
              status: 'queued',
              total_eligible_rows: 2,
              issued_count: 1,
              already_issued_count: 0,
              no_email_count: 0,
            },
          },
        })
      }
      return Promise.resolve({ data: {} })
    })

    renderRosterImport()

    expect(await screen.findByText(/Commit run #502:/i)).toBeInTheDocument()
    expect(screen.getByText(/paused_stock/i)).toBeInTheDocument()
    expect(screen.getByRole('button', { name: /Resume run/i })).toBeEnabled()
    expect(screen.getByRole('button', { name: /Cancel run/i })).toBeEnabled()
    expect(screen.getByRole('button', { name: /Commit ready rows \(2\)/i })).toBeDisabled()

    const runsGetCall = apiClient.get.mock.calls.find(([u]) => u === '/organizer/events/11/roster_commit_runs')
    expect(runsGetCall[1]).toEqual(expect.objectContaining({ signal: expect.any(AbortSignal) }))

    await user.click(screen.getByRole('button', { name: /Resume run/i }))
    expect(await screen.findByRole('button', { name: /Pause run/i })).toBeInTheDocument()
  })

  it('polls queued/running commit runs until paused_stock or terminal state, stops on hidden/unmount, and rotates Idempotency-Key after failed/cancelled runs (SF-1 + Nit #9)', async () => {
    const visibilityDescriptor = Object.getOwnPropertyDescriptor(document, 'visibilityState')
    vi.useFakeTimers({ shouldAdvanceTime: true })
    try {
      const user = userEvent.setup({ advanceTimers: vi.advanceTimersByTime })
      let runPollCount = 0
      let commitRunState = []
      const baseGet = apiClient.get.getMockImplementation()
      apiClient.get.mockImplementation((url, config) => {
        if (url === '/organizer/events/11/roster_import_previews') {
          return Promise.resolve({
            data: {
              intake_enabled: true,
              issuance_enabled: true,
              can_issue: true,
              previews: [{
                id: 77, source_scope: 'gi', status: 'previewed', active: true, revision: 2,
                counts: { total: 2, ready: 2, repeated: 0, already_issued: 0, excluded: 0, review: 0, invalid: 0, no_email: 1 },
              }],
            },
          })
        }
        if (url === '/organizer/events/11/roster_commit_runs') {
          runPollCount += 1
          return Promise.resolve({
            data: {
              issuance_enabled: true,
              commit_runs: commitRunState,
            },
          })
        }
        return baseGet(url, config)
      })

      let commitAttempt = 0
      apiClient.post.mockImplementation(url => {
        if (url === '/organizer/events/11/roster_import_previews/77/commit') {
          commitAttempt += 1
          const runId = commitAttempt === 1 ? 601 : 602
          return Promise.resolve({
            data: {
              replayed: false,
              commit_run: {
                id: runId,
                roster_import_preview_id: 77,
                status: 'queued',
                total_eligible_rows: 2,
                issued_count: 0,
                already_issued_count: 0,
                no_email_count: 0,
              },
            },
          })
        }
        if (url === '/organizer/events/11/roster_commit_runs/601/cancel') {
          return Promise.resolve({
            data: {
              commit_run: {
                id: 601,
                roster_import_preview_id: 77,
                status: 'cancelled',
                total_eligible_rows: 2,
                issued_count: 1,
                already_issued_count: 0,
                no_email_count: 0,
                failure_message: 'operator_cancelled',
              },
            },
          })
        }
        return Promise.resolve({ data: {} })
      })

      renderRosterImport()
      await waitFor(() => expect(screen.getByText('田中 太郎')).toBeInTheDocument())
      expect(runPollCount).toBe(1)

      // 1. Start commit -> enters queued state and polls after 3s into worker-driven paused_stock
      await user.click(screen.getByRole('button', { name: /Commit ready rows \(2\)/i }))
      expect(await screen.findByText(/Commit run #601:/i)).toBeInTheDocument()

      commitRunState = [{
        id: 601,
        roster_import_preview_id: 77,
        status: 'paused_stock',
        total_eligible_rows: 2,
        issued_count: 1,
        already_issued_count: 0,
        no_email_count: 0,
        pause_reason: 'insufficient_hold_capacity',
      }]

      await act(async () => {
        await vi.advanceTimersByTimeAsync(3_100)
      })
      expect(runPollCount).toBe(2)
      expect(screen.getByText(/paused_stock/i)).toBeInTheDocument()
      expect(screen.getByRole('button', { name: /Resume run/i })).toBeEnabled()
      expect(screen.getByRole('button', { name: /Cancel run/i })).toBeEnabled()

      // Once paused_stock, polling stops cleanly (no additional GETs after more time)
      await act(async () => {
        await vi.advanceTimersByTimeAsync(10_000)
      })
      expect(runPollCount).toBe(2)

      // 2. Cancel the paused run -> re-enables Commit and rotates Idempotency-Key for a fresh attempt (Nit #9)
      await user.click(screen.getByRole('button', { name: /Cancel run/i }))
      expect(await screen.findByText('Roster issuance run cancelled.')).toBeInTheDocument()
      expect(screen.getByText('cancelled')).toBeInTheDocument()

      const commitBtn = screen.getByRole('button', { name: /Commit ready rows \(2\)/i })
      expect(commitBtn).toBeEnabled()
      await user.click(commitBtn)
      expect(await screen.findByText(/Commit run #602:/i)).toBeInTheDocument()

      const commitCalls = apiClient.post.mock.calls.filter(([u]) => u.endsWith('/commit'))
      expect(commitCalls).toHaveLength(2)
      const firstKey = commitCalls[0][2].headers['Idempotency-Key']
      const secondKey = commitCalls[1][2].headers['Idempotency-Key']
      expect(firstKey).toMatch(/^roster-commit-/)
      expect(secondKey).toMatch(/^roster-commit-/)
      expect(secondKey).not.toBe(firstKey)

      // 3. Switching tab to hidden stops polling until visible again
      commitRunState = [{
        id: 602,
        roster_import_preview_id: 77,
        status: 'running',
        total_eligible_rows: 2,
        issued_count: 1,
        already_issued_count: 0,
        no_email_count: 0,
      }]
      Object.defineProperty(document, 'visibilityState', { configurable: true, value: 'hidden' })
      await act(async () => {
        document.dispatchEvent(new Event('visibilitychange'))
        await vi.advanceTimersByTimeAsync(10_000)
      })
      expect(runPollCount).toBe(2)

      // Returning to visible polls immediately and stops once completed
      commitRunState = [{
        id: 602,
        roster_import_preview_id: 77,
        status: 'completed',
        total_eligible_rows: 2,
        issued_count: 2,
        already_issued_count: 0,
        no_email_count: 0,
      }]
      Object.defineProperty(document, 'visibilityState', { configurable: true, value: 'visible' })
      await act(async () => {
        document.dispatchEvent(new Event('visibilitychange'))
        await Promise.resolve()
      })
      expect(runPollCount).toBe(3)
      expect(await screen.findByText(/completed/i)).toBeInTheDocument()

      await act(async () => {
        await vi.advanceTimersByTimeAsync(10_000)
      })
      expect(runPollCount).toBe(3)
    } finally {
      vi.useRealTimers()
      if (visibilityDescriptor) {
        Object.defineProperty(document, 'visibilityState', visibilityDescriptor)
      } else {
        delete document.visibilityState
      }
    }
  })
})
