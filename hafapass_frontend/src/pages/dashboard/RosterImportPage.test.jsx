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

  it('starts source and accepted statuses unselected, clears selections on file or status column change, preserves XLSX instructions, and submits only after explicit choices', async () => {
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
    expect(screen.getByText(/Exporting from Excel, Numbers, or LibreOffice \(XLSX\)/i)).toBeInTheDocument()

    // Source scope starts unselected
    const sourceSelect = screen.getByLabelText(/Authoritative file source/i)
    expect(sourceSelect).toHaveValue('')

    const csvText = '\uFEFF氏名,メールアドレス,会員ID,ステータス\n田中 太郎,taro@example.test,0001,Confirmed\nJosé Cruz,,0002,Cancelled\n'
    await user.upload(screen.getByLabelText(/UTF-8 CSV file/i), makeCsvFile(csvText))

    await waitFor(() => expect(screen.getByText(/Detected 4 columns and 2 data rows locally/i)).toBeInTheDocument())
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
    expect(screen.getByText('José Cruz')).toBeInTheDocument()
    expect(screen.queryByRole('textbox', { name: /email/i })).not.toBeInTheDocument()

    // Accessible filter buttons expose aria-pressed
    const allFilter = screen.getByRole('button', { name: /All \(2\)/i })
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

  it('fences late file parse results when a newer file is chosen or cleared', async () => {
    const user = userEvent.setup()
    renderRosterImport()
    await screen.findByLabelText(/UTF-8 CSV file/i)

    const slowDeferred = createDeferred()
    const slowFile = makeCsvFile('Full Name,Email\nStale Athlete,stale@example.test\n', 'slow.csv', () => slowDeferred.promise)
    const fastFile = makeCsvFile('Full Name,Email\nFresh Athlete,fresh@example.test\n', 'fast.csv')

    const input = screen.getByLabelText(/UTF-8 CSV file/i)
    await user.upload(input, slowFile)
    await user.upload(input, fastFile)

    await waitFor(() => expect(screen.getByText(/Detected 2 columns and 1 data rows locally/i)).toBeInTheDocument())
    await user.click(screen.getByRole('button', { name: /Clear file/i }))
    expect(screen.queryByText(/Detected 2 columns/i)).not.toBeInTheDocument()

    // Now resolve the stale first file's arrayBuffer -> must NOT reappear
    const staleBytes = new TextEncoder().encode('Full Name,Email\nStale Athlete,stale@example.test\n')
    await act(async () => {
      slowDeferred.resolve(staleBytes.buffer)
      await Promise.resolve()
    })
    expect(screen.queryByText(/Detected 2 columns/i)).not.toBeInTheDocument()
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

    const { rerender } = renderRosterImport()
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

    // Discard clears preview and rows
    await user.click(screen.getByRole('button', { name: /Discard preview/i }))
    await waitFor(() => expect(screen.queryByText('Review Only Athlete')).not.toBeInTheDocument())

    // Organization switch remounts session cleanly
    mockIdentity = { ...mockIdentity, organizationId: '2' }
    apiClient.get.mockImplementation(url => {
      if (url === '/organizer/organizations') return Promise.resolve({ data: [{ id: 2, name: 'Org 2', role: 'owner' }] })
      if (url === '/organizer/events/11') return Promise.resolve({ data: { id: 11, title: 'Org 2 Event', permissions: { manage_attendees: true } } })
      return Promise.resolve({ data: { intake_enabled: true, previews: [] } })
    })
    rerender(
      <MemoryRouter initialEntries={['/dashboard/events/11/roster-import']}>
        <Routes>
          <Route path="/dashboard/events/:id/roster-import" element={<RosterImportPage />} />
        </Routes>
      </MemoryRouter>
    )
    expect(await screen.findByRole('heading', { name: 'Org 2 Event' })).toBeInTheDocument()
    expect(screen.queryByText('Review Only Athlete')).not.toBeInTheDocument()
  })

  it('fences late no-email mutation completions after filter change, row selection change, new file/preview, discard, and workspace remount', async () => {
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
    const reviewRows77 = [
      { id: 102, row_number: 2, outcome: 'review', reason_code: 'missing_email', display_name: 'Old Review Athlete', email: null, email_choice: 'needs_resolution', has_member_id: true, has_registration_number: false, resolvable_for_no_email: true },
      { id: 103, row_number: 3, outcome: 'review', reason_code: 'missing_email', display_name: 'Second Review Athlete', email: null, email_choice: 'needs_resolution', has_member_id: true, has_registration_number: false, resolvable_for_no_email: true },
    ]
    const readyRows77 = [
      { id: 101, row_number: 1, outcome: 'ready', display_name: 'Current Ready Athlete', email: 'ready@example.test', email_choice: 'use_email', has_member_id: true, has_registration_number: false, resolvable_for_no_email: false },
    ]

    // Scenario A: Filter switch during slow PATCH must NOT restore old 'review' filter/rows
    const patchAfterFilter = createDeferred()
    apiClient.patch.mockReturnValueOnce(patchAfterFilter.promise)
    apiClient.get.mockImplementation((url, config) => {
      if (url === '/organizer/events/11/roster_import_previews') {
        return Promise.resolve({ data: { intake_enabled: true, previews: [preview77] } })
      }
      if (url === '/organizer/events/11/roster_import_previews/77') {
        if (config?.params?.outcome === 'ready') {
          return Promise.resolve({
            data: { preview: preview77, rows: readyRows77, pagination: { page: 1, per_page: 50, total_count: 1, total_pages: 1 } },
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
    const filterPatchController = activeControllers[activeControllers.length - 1]

    // Switch filter to 'ready' while PATCH is still pending -> PATCH aborted & 'ready' loads
    await user.click(readyTab)
    expect(filterPatchController.signal.aborted).toBe(true)
    expect(readyTab).toHaveAttribute('aria-pressed', 'true')
    expect(await screen.findByText('Current Ready Athlete')).toBeInTheDocument()

    const getsBeforeLatePatch = apiClient.get.mock.calls.length
    await act(async () => {
      patchAfterFilter.resolve({ data: { preview: { ...preview77, revision: 2 } } })
      await Promise.resolve()
    })
    expect(apiClient.get.mock.calls.length).toBe(getsBeforeLatePatch)
    expect(readyTab).toHaveAttribute('aria-pressed', 'true')
    expect(screen.getByText('Current Ready Athlete')).toBeInTheDocument()
    expect(screen.queryByText('Old Review Athlete')).not.toBeInTheDocument()
    expect(screen.queryByText(/Marked 1 row\(s\)/i)).not.toBeInTheDocument()

    // Scenario B: Checkbox selection change during slow PATCH fences late mutation
    await user.click(reviewTab)
    await waitFor(() => expect(screen.getByText('Old Review Athlete')).toBeInTheDocument())
    const patchAfterSelection = createDeferred()
    apiClient.patch.mockReturnValueOnce(patchAfterSelection.promise)
    await user.click(screen.getByRole('checkbox', { name: 'Select row 2' }))
    await user.click(screen.getByRole('button', { name: /Issue selected without email \(1\)/i }))
    const selectionPatchController = activeControllers[activeControllers.length - 1]

    // Toggle another row checkbox while PATCH is in flight
    await user.click(screen.getByRole('checkbox', { name: 'Select row 3' }))
    expect(selectionPatchController.signal.aborted).toBe(true)
    expect(screen.getByRole('checkbox', { name: 'Select row 3' })).toBeChecked()
    await act(async () => {
      patchAfterSelection.resolve({ data: { preview: { ...preview77, revision: 3 } } })
      await Promise.resolve()
    })
    expect(screen.getByRole('checkbox', { name: 'Select row 3' })).toBeChecked()
    expect(screen.queryByText(/Marked 1 row\(s\)/i)).not.toBeInTheDocument()

    // Scenario C: Uploading a new file & submitting preview 88 while preview 77 PATCH & delayed rows are pending
    const patchBeforeNewFile = createDeferred()
    const delayedRows77 = createDeferred()
    apiClient.patch.mockReturnValueOnce(patchBeforeNewFile.promise)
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

    await user.click(screen.getByRole('button', { name: /Issue all missing\/invalid in view without email/i }))
    const newFilePatchController = activeControllers[activeControllers.length - 1]

    // Selecting a new CSV file aborts/fences the in-flight PATCH
    await user.upload(
      screen.getByLabelText(/UTF-8 CSV file/i),
      makeCsvFile('Full Name,Email\nFresh Preview 88 Athlete,fresh88@example.test\n', 'nogi.csv')
    )
    expect(newFilePatchController.signal.aborted).toBe(true)
    await waitFor(() => expect(screen.getByText(/Detected 2 columns and 1 data rows locally/i)).toBeInTheDocument())

    await user.selectOptions(screen.getByLabelText(/Authoritative file source/i), 'no_gi')
    await user.click(screen.getByRole('checkbox', { name: /I confirm this file contains eligible participants only/i }))
    await user.click(screen.getByRole('button', { name: /Build preview/i }))
    expect(await screen.findByText('Fresh Preview 88 Athlete')).toBeInTheDocument()

    // Late preview-77 PATCH and delayed preview-77 rows resolve -> MUST NOT restore preview 77
    await act(async () => {
      patchBeforeNewFile.resolve({ data: { preview: preview77 } })
      delayedRows77.resolve({ data: { preview: preview77, rows: reviewRows77, pagination: { page: 1, per_page: 50, total_count: 2, total_pages: 1 } } })
      await Promise.resolve()
    })
    expect(screen.getByText('Fresh Preview 88 Athlete')).toBeInTheDocument()
    expect(screen.queryByText('Old Review Athlete')).not.toBeInTheDocument()

    // Scenario D: Clicking Discard while a no-email PATCH is in flight aborts PATCH and keeps preview cleared
    apiClient.get.mockImplementation((url, config) => {
      if (url === '/organizer/events/11/roster_import_previews/88') {
        return delayedRows77.promise
      }
      return baseGet(url, config)
    })
    // Remount onto preview 77 to exercise Discard during in-flight PATCH + delayed rows
    mockIdentity = { ...mockIdentity, organizationId: '1b' }
    apiClient.get.mockImplementation((url, config) => {
      if (url === '/organizer/events/11/roster_import_previews') {
        return Promise.resolve({ data: { intake_enabled: true, previews: [preview77] } })
      }
      if (url === '/organizer/events/11/roster_import_previews/77') {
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
    const discardBtn = screen.getByRole('button', { name: /Discard preview/i })
    expect(discardBtn).toBeEnabled()
    await user.click(discardBtn)

    expect(discardPatchController.signal.aborted).toBe(true)
    expect(await screen.findByText('Preview discarded and staged rows cleared.')).toBeInTheDocument()

    await act(async () => {
      patchBeforeDiscard.resolve({ data: { preview: preview77 } })
      await Promise.resolve()
    })
    expect(screen.queryByText('Old Review Athlete')).not.toBeInTheDocument()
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
})
