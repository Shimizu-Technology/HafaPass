import { useState, useEffect, useCallback, useRef } from 'react'
import { useParams } from 'react-router-dom'
import { Upload, FileSpreadsheet, AlertCircle, CheckCircle2, Trash2, Loader2, ShieldAlert, MailX } from 'lucide-react'
import EventWorkspace from '../../components/EventWorkspace'
import apiClient from '../../api/client'
import { useOrganizerIdentity, useOrganizerPageVisit, useOrganizerRequests } from '../../hooks/useOrganizerContext'
import { ROSTER_LIMITS, parseCsvText, suggestColumnMapping, extractDistinctStatusValues } from '../../utils/rosterCsvMapper'

const EMPTY_MAPPING = {
  name_mode: 'full',
  name_order: 'given_first',
  full_name_column: '',
  given_name_column: '',
  family_name_column: '',
  email_column: '',
  member_id_column: '',
  registration_number_column: '',
  status_column: '',
}

const REASON_LABELS = {
  missing_email: 'Missing email',
  invalid_email: 'Invalid email (discarded)',
  duplicate_member_id: 'Repeated Member ID',
  duplicate_registration_number: 'Repeated Reg #',
  conflicting_aliases: 'Conflicting IDs',
  possible_duplicate_name_email: 'Possible duplicate (name + email)',
  status_excluded: 'Excluded status',
  status_unknown: 'Blank / unknown status',
  missing_name: 'Missing name',
  name_too_long: 'Name too long',
  control_characters: 'Invalid control characters',
}

const OUTCOME_BADGES = {
  ready: 'bg-emerald-50 text-emerald-700 border-emerald-200',
  repeated: 'bg-amber-50 text-amber-800 border-amber-200',
  excluded: 'bg-neutral-100 text-neutral-700 border-neutral-200',
  review: 'bg-orange-50 text-orange-800 border-orange-200',
  invalid: 'bg-rose-50 text-rose-700 border-rose-200',
}

const MAX_EXPIRY_TIMER_MS = 2_147_483_647
const CLOCK_DISAGREEMENT_TOLERANCE_MS = 1_000
const EXPIRY_CLEARED_MESSAGE = 'This preview has expired. Staged rows were cleared from view; upload a fresh CSV to preview again.'
const INACTIVE_PREVIEW_MESSAGE = 'This preview has expired or been invalidated. Staged rows were cleared from view; upload a fresh CSV to preview again.'

const errorMessage = (error, fallback) =>
  error.response?.data?.errors?.join(', ') || error.response?.data?.error || fallback

const isIntakeDisabledError = error =>
  error.response?.status === 422 && error.response?.data?.code === 'roster_import_disabled'

const isTerminalPreviewError = error =>
  [401, 403, 404, 410].includes(error.response?.status) ||
  error.response?.data?.code === 'preview_not_active' ||
  isIntakeDisabledError(error)

const getMonotonicNowMs = () =>
  typeof performance !== 'undefined' && typeof performance.now === 'function'
    ? performance.now()
    : Date.now()

const captureExpiryClocks = () => ({
  monotonicMs: getMonotonicNowMs(),
  wallMs: Date.now(),
})

const computeExpiryDeadline = (nextPreview, requestSentAt = captureExpiryClocks()) => {
  if (!nextPreview || nextPreview.active === false || !nextPreview.expires_at) return null
  const expiresAtMs = Date.parse(nextPreview.expires_at)
  if (Number.isNaN(expiresAtMs)) return null
  const serverNowMs = nextPreview.server_time ? Date.parse(nextPreview.server_time) : Number.NaN
  const remainingMs = Number.isNaN(serverNowMs)
    ? expiresAtMs - requestSentAt.wallMs
    : expiresAtMs - serverNowMs
  return {
    baseMonotonicMs: requestSentAt.monotonicMs,
    baseWallMs: requestSentAt.wallMs,
    monotonicDeadlineMs: requestSentAt.monotonicMs + remainingMs,
    wallDeadlineMs: requestSentAt.wallMs + remainingMs,
  }
}

const getExpiryRemainingMs = deadline => {
  if (!deadline) return null
  return Math.min(
    deadline.monotonicDeadlineMs - getMonotonicNowMs(),
    deadline.wallDeadlineMs - Date.now()
  )
}

const hasExpiryClockDisagreement = deadline => {
  if (!deadline) return false
  const monoElapsed = getMonotonicNowMs() - deadline.baseMonotonicMs
  const wallElapsed = Date.now() - deadline.baseWallMs
  if (wallElapsed < -CLOCK_DISAGREEMENT_TOLERANCE_MS) return true
  return Math.abs(wallElapsed - monoElapsed) > CLOCK_DISAGREEMENT_TOLERANCE_MS
}

const earlierExpiryDeadline = (currentDeadline, candidateDeadline) => {
  if (!currentDeadline) return candidateDeadline
  if (!candidateDeadline) return currentDeadline
  const currentRemaining = getExpiryRemainingMs(currentDeadline)
  const candidateRemaining = getExpiryRemainingMs(candidateDeadline)
  if (candidateRemaining === null) return currentDeadline
  if (currentRemaining === null) return candidateDeadline
  return candidateRemaining < currentRemaining ? candidateDeadline : currentDeadline
}

const isExpiryDeadlinePassed = deadline => {
  const remainingMs = getExpiryRemainingMs(deadline)
  return remainingMs !== null && remainingMs <= 0
}

const formatColumnOptionLabel = (header, index) =>
  header ? `Column ${index + 1}: ${header}` : `Column ${index + 1}`

const visualStatusKey = value =>
  value.replace(/[\s\u00A0\u1680\u2000-\u200A\u202F\u205F\u3000\u200B-\u200D\uFEFF]+/g, ' ')

const formatCollidingStatusLabel = value => {
  if (value.includes('\u00A0')) {
    return `${value.replace(/\u00A0/g, '⍽')} (no-break space)`
  }
  if (/[\u1680\u2000-\u200A\u202F\u205F\u3000\u200B-\u200D\uFEFF]/.test(value)) {
    const marked = value.replace(/[\u1680\u2000-\u200A\u202F\u205F\u3000\u200B-\u200D\uFEFF]/g, ch =>
      `[U+${ch.codePointAt(0).toString(16).toUpperCase().padStart(4, '0')}]`
    )
    return `${marked} (special whitespace)`
  }
  if (/\s{2,}/.test(value)) {
    return `${value.replace(/ /g, '·')} (multiple spaces)`
  }
  return `${value} (regular space)`
}

function RosterImportSession({ eventId, identity }) {
  const { current, beginRequest } = useOrganizerRequests(identity, `/dashboard/events/${eventId}/roster-import`)
  const fileInputRef = useRef(null)
  const mountedRef = useRef(true)
  const pendingLoad = useRef(null)
  const initialLoadSeqRef = useRef(0)
  const pendingRowsRef = useRef(null)
  const pendingMutationRef = useRef(null)
  const pendingDiscardRef = useRef(null)
  const pendingSubmitRef = useRef(null)
  const rowsRequestSeqRef = useRef(0)
  const mutationSeqRef = useRef(0)
  const discardSeqRef = useRef(0)
  const submitSeqRef = useRef(0)
  const fileParseSeqRef = useRef(0)
  const previewEpochRef = useRef(0)
  const activePreviewIdRef = useRef(null)
  const outcomeFilterRef = useRef('all')
  const pageRef = useRef(1)
  const loadedViewRef = useRef({ previewId: null, filter: 'all', page: 1 })
  const loadingRowsRef = useRef(false)
  const updatingRowsRef = useRef(false)
  const mutatingRowIdsRef = useRef([])

  const [event, setEvent] = useState(null)
  const [intakeEnabled, setIntakeEnabled] = useState(true)
  const [loading, setLoading] = useState(true)
  const [loadError, setLoadError] = useState('')
  const [actionError, setActionError] = useState('')
  const [notice, setNotice] = useState('')

  // Local-only file & mapping state (cleared on file change/close/discard/unmount)
  const [selectedFile, setSelectedFile] = useState(null)
  const [parsingFile, setParsingFile] = useState(false)
  const [sourceScope, setSourceScope] = useState('')
  const [headers, setHeaders] = useState([])
  const [localDataRows, setLocalDataRows] = useState([])
  const [mapping, setMapping] = useState(EMPTY_MAPPING)
  const [acceptedStatuses, setAcceptedStatuses] = useState([])
  const [eligibleOnlyConfirmed, setEligibleOnlyConfirmed] = useState(false)
  const [submitting, setSubmitting] = useState(false)

  // Server preview & rows
  const [preview, setPreview] = useState(null)
  const [previewExpiryDeadline, setPreviewExpiryDeadline] = useState(null)
  const [rows, setRows] = useState([])
  const [outcomeFilter, setOutcomeFilter] = useState('all')
  const [page, setPage] = useState(1)
  const [loadedView, setLoadedView] = useState({ previewId: null, filter: 'all', page: 1 })
  const [loadingRows, setLoadingRows] = useState(false)
  const [pagination, setPagination] = useState({ page: 1, per_page: 50, total_count: 0, total_pages: 1 })
  const [selectedRowIds, setSelectedRowIds] = useState([])
  const [updatingRows, setUpdatingRows] = useState(false)
  const [mutatingRowIds, setMutatingRowIds] = useState([])
  const [discarding, setDiscarding] = useState(false)
  const [previewRefreshRequired, setPreviewRefreshRequired] = useState(false)

  const abortPendingRowRequests = useCallback(() => {
    rowsRequestSeqRef.current += 1
    pendingRowsRef.current?.controller.abort()
    pendingRowsRef.current = null
    loadingRowsRef.current = false
    if (mountedRef.current) setLoadingRows(false)
  }, [])

  const invalidatePendingNoEmailMutation = useCallback(() => {
    mutationSeqRef.current += 1
    pendingMutationRef.current?.controller.abort()
    pendingMutationRef.current = null
    updatingRowsRef.current = false
    mutatingRowIdsRef.current = []
    if (mountedRef.current) {
      setUpdatingRows(false)
      setMutatingRowIds([])
    }
  }, [])

  const abortPendingSubmit = useCallback(() => {
    submitSeqRef.current += 1
    pendingSubmitRef.current?.controller.abort()
    pendingSubmitRef.current = null
    if (mountedRef.current) setSubmitting(false)
  }, [])

  const abortPendingDiscard = useCallback(() => {
    discardSeqRef.current += 1
    pendingDiscardRef.current?.controller.abort()
    pendingDiscardRef.current = null
    if (mountedRef.current) setDiscarding(false)
  }, [])

  const abortAllPendingRequests = useCallback(() => {
    previewEpochRef.current += 1
    pendingLoad.current?.controller.abort()
    pendingLoad.current = null
    abortPendingRowRequests()
    invalidatePendingNoEmailMutation()
    abortPendingSubmit()
    abortPendingDiscard()
  }, [abortPendingDiscard, abortPendingRowRequests, abortPendingSubmit, invalidatePendingNoEmailMutation])

  const clearLocalFileState = useCallback(() => {
    fileParseSeqRef.current += 1
    setSelectedFile(null)
    setParsingFile(false)
    setSourceScope('')
    setHeaders([])
    setLocalDataRows([])
    setMapping(EMPTY_MAPPING)
    setAcceptedStatuses([])
    setEligibleOnlyConfirmed(false)
    if (fileInputRef.current) fileInputRef.current.value = ''
  }, [])

  const clearPreviewState = useCallback(() => {
    previewEpochRef.current += 1
    invalidatePendingNoEmailMutation()
    abortPendingRowRequests()
    abortPendingDiscard()
    activePreviewIdRef.current = null
    outcomeFilterRef.current = 'all'
    pageRef.current = 1
    loadedViewRef.current = { previewId: null, filter: 'all', page: 1 }
    setPreview(null)
    setPreviewExpiryDeadline(null)
    setRows([])
    setOutcomeFilter('all')
    setPage(1)
    setLoadedView({ previewId: null, filter: 'all', page: 1 })
    setPagination({ page: 1, per_page: 50, total_count: 0, total_pages: 1 })
    setSelectedRowIds([])
    setPreviewRefreshRequired(false)
  }, [abortPendingDiscard, abortPendingRowRequests, invalidatePendingNoEmailMutation])

  const clearPrivateState = useCallback(() => {
    abortAllPendingRequests()
    clearLocalFileState()
    clearPreviewState()
  }, [abortAllPendingRequests, clearLocalFileState, clearPreviewState])

  const reconcileLoadedView = useCallback(previewId => {
    if (activePreviewIdRef.current === previewId && loadedViewRef.current.previewId === previewId) {
      outcomeFilterRef.current = loadedViewRef.current.filter
      pageRef.current = loadedViewRef.current.page
      setOutcomeFilter(loadedViewRef.current.filter)
      setPage(loadedViewRef.current.page)
    }
  }, [])

  // Clear local file, mapping, and all in-flight request state when closing/leaving/remounting the page
  useEffect(() => {
    mountedRef.current = true
    return () => {
      mountedRef.current = false
      abortAllPendingRequests()
      activePreviewIdRef.current = null
      outcomeFilterRef.current = 'all'
      pageRef.current = 1
      loadedViewRef.current = { previewId: null, filter: 'all', page: 1 }
      clearLocalFileState()
    }
  }, [abortAllPendingRequests, clearLocalFileState])

  const loadPreviewRows = useCallback(async (
    previewId,
    filter = 'all',
    nextPage = 1,
    { expectedEpoch, preserveSelection = false, excludedSelectionIds = null, isInitialLoad = false, suppressGenericError = false } = {}
  ) => {
    const epoch = expectedEpoch ?? previewEpochRef.current
    abortPendingRowRequests()
    const request = beginRequest()
    if (!request) return 'superseded'
    const seq = rowsRequestSeqRef.current
    pendingRowsRef.current = request
    loadingRowsRef.current = true
    setLoadingRows(true)
    try {
      const params = { page: nextPage, per_page: 50 }
      if (filter !== 'all') params.outcome = filter
      const requestSentAt = captureExpiryClocks()
      const response = await apiClient.get(
        `/organizer/events/${eventId}/roster_import_previews/${previewId}`,
        { ...request.config, params }
      )
      if (!mountedRef.current || !request.current() || seq !== rowsRequestSeqRef.current ||
          epoch !== previewEpochRef.current || activePreviewIdRef.current !== previewId) {
        return 'superseded'
      }
      const nextPreview = response.data.preview
      if (nextPreview && nextPreview.id !== previewId) return 'superseded'
      if (nextPreview?.active === false) {
        clearPreviewState()
        setActionError(INACTIVE_PREVIEW_MESSAGE)
        return 'failed'
      }
      const nextDeadline = computeExpiryDeadline(nextPreview, requestSentAt)
      if (isExpiryDeadlinePassed(nextDeadline)) {
        clearPreviewState()
        setActionError(EXPIRY_CLEARED_MESSAGE)
        return 'failed'
      }
      const nextRows = response.data.rows || []
      const nextPagination = response.data.pagination || { page: 1, per_page: 50, total_count: 0, total_pages: 1 }
      const totalPages = nextPagination.total_pages || 0
      if (nextRows.length === 0 && totalPages > 0 && nextPage > totalPages) {
        if (nextDeadline) {
          setPreviewExpiryDeadline(prev => earlierExpiryDeadline(prev, nextDeadline))
        }
        pageRef.current = totalPages
        setPage(totalPages)
        return await loadPreviewRows(previewId, filter, totalPages, {
          expectedEpoch: epoch,
          preserveSelection,
          excludedSelectionIds,
          isInitialLoad,
          suppressGenericError,
        })
      }
      const effectivePage = nextPagination.page || nextPage
      if (effectivePage !== pageRef.current) {
        pageRef.current = effectivePage
        setPage(effectivePage)
      }
      const nextView = { previewId, filter, page: effectivePage }
      loadedViewRef.current = nextView
      setLoadedView(nextView)
      setPreview(nextPreview)
      setPreviewExpiryDeadline(nextDeadline)
      setRows(nextRows)
      setPagination(nextPagination)
      setPreviewRefreshRequired(false)
      if (preserveSelection) {
        const selectableIds = new Set(
          nextRows
            .filter(r => r.resolvable_for_no_email && r.email_choice !== 'issue_without_email')
            .map(r => r.id)
        )
        setSelectedRowIds(prev => prev.filter(id => selectableIds.has(id) && !excludedSelectionIds?.has(id)))
      } else {
        setSelectedRowIds([])
      }
      return 'loaded'
    } catch (error) {
      if (!mountedRef.current || !request.current() || seq !== rowsRequestSeqRef.current ||
          epoch !== previewEpochRef.current || activePreviewIdRef.current !== previewId) {
        return 'superseded'
      }
      if (isIntakeDisabledError(error)) {
        loadingRowsRef.current = false
        setLoadingRows(false)
        clearPrivateState()
        setIntakeEnabled(false)
        setActionError(errorMessage(error, 'Roster import intake is currently disabled for this environment.'))
        return 'failed'
      }
      if (isTerminalPreviewError(error)) {
        loadingRowsRef.current = false
        setLoadingRows(false)
        if (error.response?.data?.code === 'preview_not_active' || error.response?.status === 410) {
          clearPreviewState()
          setActionError(errorMessage(error, 'Could not load preview rows.'))
        } else {
          clearPrivateState()
          if (isInitialLoad) {
            setLoadError(errorMessage(error, 'Could not load participant import workspace.'))
          } else {
            setActionError(errorMessage(error, 'Could not load preview rows.'))
          }
        }
        return 'failed'
      }
      reconcileLoadedView(previewId)
      if (!suppressGenericError) {
        setActionError(errorMessage(error, 'Could not load preview rows.'))
      }
      return 'failed'
    } finally {
      if (pendingRowsRef.current === request) pendingRowsRef.current = null
      if (mountedRef.current && seq === rowsRequestSeqRef.current) {
        loadingRowsRef.current = false
        setLoadingRows(false)
      }
      request.release()
    }
  }, [abortPendingRowRequests, beginRequest, clearPreviewState, clearPrivateState, eventId, reconcileLoadedView])

  const fetchInitial = useCallback(async () => {
    abortAllPendingRequests()
    const request = beginRequest()
    if (!request) return
    const loadSeq = ++initialLoadSeqRef.current
    pendingLoad.current = request
    setLoading(true)
    setLoadError('')
    try {
      const requestSentAt = captureExpiryClocks()
      const [eventRes, previewsRes] = await Promise.all([
        apiClient.get(`/organizer/events/${eventId}`, request.config),
        apiClient.get(`/organizer/events/${eventId}/roster_import_previews`, request.config),
      ])
      if (!mountedRef.current || !request.current() || loadSeq !== initialLoadSeqRef.current) return
      setEvent(eventRes.data)
      setIntakeEnabled(previewsRes.data.intake_enabled !== false)
      const activePreview = (previewsRes.data.previews || []).find(p => p.active)
      const activeDeadline = computeExpiryDeadline(activePreview, requestSentAt)
      const nextEpoch = ++previewEpochRef.current
      if (activePreview && !isExpiryDeadlinePassed(activeDeadline)) {
        activePreviewIdRef.current = activePreview.id
        outcomeFilterRef.current = 'all'
        pageRef.current = 1
        loadedViewRef.current = { previewId: null, filter: 'all', page: 1 }
        setLoadedView({ previewId: null, filter: 'all', page: 1 })
        setPreview(activePreview)
        setPreviewExpiryDeadline(activeDeadline)
        setOutcomeFilter('all')
        setPage(1)
        await loadPreviewRows(activePreview.id, 'all', 1, { expectedEpoch: nextEpoch, isInitialLoad: true })
      } else {
        activePreviewIdRef.current = null
        outcomeFilterRef.current = 'all'
        pageRef.current = 1
        loadedViewRef.current = { previewId: null, filter: 'all', page: 1 }
        setLoadedView({ previewId: null, filter: 'all', page: 1 })
        setPreview(null)
        setPreviewExpiryDeadline(null)
        setRows([])
        setSelectedRowIds([])
      }
    } catch (error) {
      if (!mountedRef.current || !request.current() || loadSeq !== initialLoadSeqRef.current) return
      setLoading(false)
      if ([401, 403, 404].includes(error.response?.status)) clearPrivateState()
      setLoadError(errorMessage(error, 'Could not load participant import workspace.'))
    } finally {
      if (mountedRef.current && loadSeq === initialLoadSeqRef.current && current()) setLoading(false)
      if (pendingLoad.current === request) pendingLoad.current = null
      request.release()
    }
  }, [abortAllPendingRequests, beginRequest, clearPrivateState, current, eventId, loadPreviewRows])

  useEffect(() => { fetchInitial() }, [fetchInitial])

  useEffect(() => {
    if (!preview || preview.active === false || previewExpiryDeadline === null) return undefined

    const scheduledPreviewId = preview.id
    let timeoutId = null

    const reverifyPreviewOnClockUncertainty = () => {
      if (!mountedRef.current || !current()) return false
      if (activePreviewIdRef.current !== scheduledPreviewId) return false
      abortPendingRowRequests()
      loadedViewRef.current = { previewId: null, filter: outcomeFilterRef.current, page: pageRef.current }
      setLoadedView({ previewId: null, filter: outcomeFilterRef.current, page: pageRef.current })
      setRows([])
      setSelectedRowIds([])
      setPreviewRefreshRequired(true)
      loadPreviewRows(scheduledPreviewId, outcomeFilterRef.current, pageRef.current, {
        expectedEpoch: previewEpochRef.current,
      })
      return true
    }

    const expireIfDue = ({ reverifyOnVisibility = false } = {}) => {
      if (!mountedRef.current || !current()) return false
      if (activePreviewIdRef.current !== scheduledPreviewId) return false
      if (isExpiryDeadlinePassed(previewExpiryDeadline)) {
        clearPreviewState()
        setActionError(EXPIRY_CLEARED_MESSAGE)
        return true
      }
      if (reverifyOnVisibility || hasExpiryClockDisagreement(previewExpiryDeadline)) {
        return reverifyPreviewOnClockUncertainty()
      }
      return false
    }

    const schedule = (options = {}) => {
      if (expireIfDue(options)) return
      const remaining = Math.max(0, getExpiryRemainingMs(previewExpiryDeadline))
      const delay = Math.min(remaining, MAX_EXPIRY_TIMER_MS)
      timeoutId = window.setTimeout(() => {
        timeoutId = null
        schedule()
      }, delay)
    }

    const handleVisibilityChange = () => {
      if (document.visibilityState === 'visible') {
        if (timeoutId !== null) {
          window.clearTimeout(timeoutId)
          timeoutId = null
        }
        schedule({ reverifyOnVisibility: true })
      }
    }

    schedule()
    document.addEventListener('visibilitychange', handleVisibilityChange)
    return () => {
      if (timeoutId !== null) window.clearTimeout(timeoutId)
      document.removeEventListener('visibilitychange', handleVisibilityChange)
    }
  }, [abortPendingRowRequests, clearPreviewState, current, loadPreviewRows, preview, previewExpiryDeadline])

  const handleFileChange = async e => {
    abortPendingRowRequests()
    abortPendingSubmit()
    if (activePreviewIdRef.current && loadedViewRef.current.previewId === activePreviewIdRef.current) {
      outcomeFilterRef.current = loadedViewRef.current.filter
      pageRef.current = loadedViewRef.current.page
      setOutcomeFilter(loadedViewRef.current.filter)
      setPage(loadedViewRef.current.page)
    }
    setActionError('')
    setNotice('')
    const file = e.target.files?.[0]
    if (!file) {
      clearLocalFileState()
      return
    }

    const parseSeq = ++fileParseSeqRef.current

    // Clear prior file choices immediately so stale source/status selections
    // can never carry over onto a different file while parsing runs.
    setSelectedFile(null)
    setParsingFile(true)
    setSourceScope('')
    setHeaders([])
    setLocalDataRows([])
    setMapping(EMPTY_MAPPING)
    setAcceptedStatuses([])
    setEligibleOnlyConfirmed(false)

    if (file.size > ROSTER_LIMITS.maxFileBytes) {
      setParsingFile(false)
      if (fileInputRef.current) fileInputRef.current.value = ''
      setActionError('CSV file exceeds the 5 MiB limit. Split the export or remove unused columns and try again.')
      return
    }

    try {
      const buffer = await file.arrayBuffer()
      if (parseSeq !== fileParseSeqRef.current || !current()) return

      const decoder = new TextDecoder('utf-8', { fatal: true })
      const text = decoder.decode(buffer)
      const parsed = parseCsvText(text)
      if (parseSeq !== fileParseSeqRef.current || !current()) return

      if (parsed.exceededMaxColumns || parsed.columnCount > ROSTER_LIMITS.maxColumns) {
        clearLocalFileState()
        setActionError(
          parsed.exceededMaxColumns
            ? `CSV exceeds the ${ROSTER_LIMITS.maxColumns}-column limit.`
            : `CSV has ${parsed.columnCount} columns, exceeding the ${ROSTER_LIMITS.maxColumns}-column limit.`
        )
        return
      }
      if (parsed.headers.length === 0) {
        clearLocalFileState()
        setActionError('CSV file is empty or missing headers.')
        return
      }
      if (parsed.exceededMaxRows || parsed.dataRows.length > ROSTER_LIMITS.maxDataRows) {
        clearLocalFileState()
        setActionError(
          parsed.exceededMaxRows
            ? `CSV exceeds the ${ROSTER_LIMITS.maxDataRows}-row limit.`
            : `CSV has ${parsed.dataRows.length} rows, exceeding the ${ROSTER_LIMITS.maxDataRows}-row limit.`
        )
        return
      }

      const suggested = suggestColumnMapping(parsed.headers)
      setParsingFile(false)
      setSelectedFile(file)
      setSourceScope('')
      setHeaders(parsed.headers)
      setLocalDataRows(parsed.dataRows)
      setMapping(suggested)
      // Start accepted statuses and eligible-only confirmation unselected; never auto-accept.
      setAcceptedStatuses([])
      setEligibleOnlyConfirmed(false)
    } catch {
      if (parseSeq !== fileParseSeqRef.current || !current()) return
      clearLocalFileState()
      setActionError('File is not valid UTF-8. Open it locally in Excel, Numbers, or LibreOffice and export as UTF-8 CSV.')
    }
  }

  const updateMappingField = (field, value) => {
    setMapping(prev => {
      const next = { ...prev, [field]: value }
      if (field === 'status_column') {
        setAcceptedStatuses([])
        setEligibleOnlyConfirmed(false)
      }
      return next
    })
  }

  const toggleStatusValue = value => {
    setAcceptedStatuses(prev => (prev.includes(value) ? prev.filter(v => v !== value) : [...prev, value]))
  }

  const detectedStatusValues = extractDistinctStatusValues(localDataRows, mapping.status_column)
  const statusVisualCounts = detectedStatusValues.reduce((counts, item) => {
    const key = visualStatusKey(item.value)
    counts.set(key, (counts.get(key) || 0) + 1)
    return counts
  }, new Map())
  const hasStatusColumn = mapping.status_column !== ''
  const sourceScopeValid = sourceScope === 'gi' || sourceScope === 'no_gi'
  const nameMappingValid = mapping.name_mode === 'full'
    ? mapping.full_name_column !== ''
    : (mapping.given_name_column !== '' && mapping.family_name_column !== '')
  const statusMappingValid = hasStatusColumn ? acceptedStatuses.length > 0 : eligibleOnlyConfirmed
  const canSubmitPreview = Boolean(selectedFile) && intakeEnabled && sourceScopeValid && nameMappingValid && statusMappingValid && !submitting

  const handleClearFile = () => {
    abortPendingSubmit()
    clearLocalFileState()
  }

  const handleSubmitPreview = async e => {
    e.preventDefault()
    if (!canSubmitPreview || !current()) return
    const hadPendingMutation = Boolean(pendingMutationRef.current)
    if (hadPendingMutation && activePreviewIdRef.current) {
      setPreviewRefreshRequired(true)
    }
    invalidatePendingNoEmailMutation()
    abortPendingRowRequests()
    abortPendingSubmit()
    abortPendingDiscard()
    const request = beginRequest()
    if (!request) return
    const submitSeq = ++submitSeqRef.current
    pendingSubmitRef.current = request
    setSubmitting(true)
    setActionError('')
    setNotice('')

    try {
      const formData = new FormData()
      formData.append('csv_file', selectedFile)
      formData.append('source_scope', sourceScope)
      formData.append('mapping', JSON.stringify(mapping))
      formData.append('accepted_statuses', JSON.stringify(hasStatusColumn ? acceptedStatuses : []))
      formData.append('eligible_only_confirmed', String(!hasStatusColumn && eligibleOnlyConfirmed))

      const requestSentAt = captureExpiryClocks()
      const response = await apiClient.post(
        `/organizer/events/${eventId}/roster_import_previews`,
        formData,
        {
          ...request.config,
          headers: { ...(request.config.headers || {}), 'Content-Type': 'multipart/form-data' },
        }
      )
      if (!mountedRef.current || !request.current() || submitSeq !== submitSeqRef.current) return
      const nextPreview = response.data.preview
      if (nextPreview?.active === false) {
        clearPreviewState()
        setActionError(INACTIVE_PREVIEW_MESSAGE)
        return
      }
      const nextDeadline = computeExpiryDeadline(nextPreview, requestSentAt)
      if (isExpiryDeadlinePassed(nextDeadline)) {
        // Request-start cutoff is a conservative display bound on create; recheck
        // the newly created preview via detail GET while keeping row data hidden.
        const nextEpoch = ++previewEpochRef.current
        invalidatePendingNoEmailMutation()
        abortPendingRowRequests()
        abortPendingDiscard()
        activePreviewIdRef.current = nextPreview?.id ?? null
        outcomeFilterRef.current = 'all'
        pageRef.current = 1
        loadedViewRef.current = { previewId: null, filter: 'all', page: 1 }
        setLoadedView({ previewId: null, filter: 'all', page: 1 })
        setPreview(null)
        setPreviewExpiryDeadline(null)
        setRows([])
        setOutcomeFilter('all')
        setPage(1)
        setSelectedRowIds([])
        setPreviewRefreshRequired(false)
        clearLocalFileState()
        if (!nextPreview?.id) {
          clearPreviewState()
          setActionError(EXPIRY_CLEARED_MESSAGE)
          return
        }
        const rechecked = await loadPreviewRows(nextPreview.id, 'all', 1, { expectedEpoch: nextEpoch })
        if (rechecked === 'loaded' && mountedRef.current && request.current() && submitSeq === submitSeqRef.current) {
          setNotice('Preview created. No tickets, inventory holds, or emails were created.')
        }
        return
      }
      previewEpochRef.current += 1
      invalidatePendingNoEmailMutation()
      abortPendingRowRequests()
      const nextRows = response.data.rows || []
      const nextView = { previewId: nextPreview?.id ?? null, filter: 'all', page: 1 }
      activePreviewIdRef.current = nextPreview?.id ?? null
      outcomeFilterRef.current = 'all'
      pageRef.current = 1
      loadedViewRef.current = nextView
      setLoadedView(nextView)
      setPreview(nextPreview)
      setPreviewExpiryDeadline(nextDeadline)
      setRows(nextRows)
      setPagination(response.data.pagination || { page: 1, per_page: 50, total_count: 0, total_pages: 1 })
      setOutcomeFilter('all')
      setPage(1)
      setSelectedRowIds([])
      setPreviewRefreshRequired(false)
      clearLocalFileState()
      setNotice('Preview created. No tickets, inventory holds, or emails were created.')
    } catch (error) {
      if (!mountedRef.current || !request.current() || submitSeq !== submitSeqRef.current) return
      if (isIntakeDisabledError(error)) {
        clearPrivateState()
        setIntakeEnabled(false)
        setActionError(errorMessage(error, 'Roster import intake is currently disabled for this environment.'))
        return
      }
      if ([401, 403, 404].includes(error.response?.status)) {
        clearPrivateState()
        setActionError(errorMessage(error, 'Could not build participant preview.'))
        return
      }
      const openPreviewId = activePreviewIdRef.current
      if (openPreviewId) reconcileLoadedView(openPreviewId)
      setActionError(errorMessage(error, 'Could not build participant preview.'))
      if (hadPendingMutation && openPreviewId) {
        setPreviewRefreshRequired(true)
        await loadPreviewRows(
          openPreviewId,
          loadedViewRef.current.filter,
          loadedViewRef.current.page,
          { suppressGenericError: true }
        )
      }
    } finally {
      if (pendingSubmitRef.current === request) pendingSubmitRef.current = null
      if (mountedRef.current && submitSeq === submitSeqRef.current) setSubmitting(false)
      request.release()
    }
  }

  const handleResolveNoEmail = async (rowIds, choice = 'issue_without_email') => {
    if (
      !preview ||
      preview.active === false ||
      previewRefreshRequired ||
      !rowIds.length ||
      updatingRowsRef.current ||
      updatingRows ||
      discarding ||
      loadingRowsRef.current ||
      loadingRows ||
      !current()
    ) {
      return
    }
    if (
      loadedViewRef.current.previewId !== preview.id ||
      loadedViewRef.current.filter !== outcomeFilterRef.current ||
      loadedViewRef.current.page !== pageRef.current
    ) {
      return
    }
    if (isExpiryDeadlinePassed(previewExpiryDeadline)) {
      clearPreviewState()
      setActionError(EXPIRY_CLEARED_MESSAGE)
      return
    }
    const visibleRowIds = new Set(rows.map(r => r.id))
    const targetRowIds = Array.from(new Set(rowIds)).filter(id => visibleRowIds.has(id))
    if (!targetRowIds.length) return

    const targetPreviewId = preview.id
    const epoch = previewEpochRef.current
    abortPendingRowRequests()
    invalidatePendingNoEmailMutation()
    const request = beginRequest()
    if (!request) return
    const mutationSeq = ++mutationSeqRef.current
    pendingMutationRef.current = request
    updatingRowsRef.current = true
    mutatingRowIdsRef.current = targetRowIds
    setUpdatingRows(true)
    setMutatingRowIds(targetRowIds)
    setActionError('')
    setNotice('')
    try {
      await apiClient.patch(
        `/organizer/events/${eventId}/roster_import_previews/${targetPreviewId}/resolve_no_email`,
        { row_ids: targetRowIds, choice },
        request.config
      )
      if (!mountedRef.current || !request.current() || mutationSeq !== mutationSeqRef.current ||
          epoch !== previewEpochRef.current || activePreviewIdRef.current !== targetPreviewId) {
        if (
          mountedRef.current &&
          current() &&
          activePreviewIdRef.current === targetPreviewId &&
          !pendingSubmitRef.current &&
          !pendingDiscardRef.current
        ) {
          setPreviewRefreshRequired(true)
          await loadPreviewRows(
            targetPreviewId,
            outcomeFilterRef.current,
            pageRef.current,
            { suppressGenericError: true }
          )
        }
        return
      }
      setPreviewRefreshRequired(true)
      const mutatedSet = new Set(targetRowIds)
      setSelectedRowIds(prev => prev.filter(id => !mutatedSet.has(id)))
      const loadResult = await loadPreviewRows(
        targetPreviewId,
        outcomeFilterRef.current,
        pageRef.current,
        { expectedEpoch: epoch, preserveSelection: true, excludedSelectionIds: mutatedSet, suppressGenericError: true }
      )
      if (loadResult === 'superseded' || !mountedRef.current || !request.current() || mutationSeq !== mutationSeqRef.current ||
          epoch !== previewEpochRef.current || activePreviewIdRef.current !== targetPreviewId) {
        return
      }
      if (loadResult !== 'loaded') {
        setActionError('No-email selection was saved, but refreshing the preview failed. Refresh the preview before making more changes.')
        return
      }
      setActionError('')
      setNotice(
        choice === 'issue_without_email'
          ? `Marked ${targetRowIds.length} row(s) as Issue without email.`
          : `Returned ${targetRowIds.length} row(s) to Needs review.`
      )
    } catch (error) {
      if (!mountedRef.current || !request.current() || mutationSeq !== mutationSeqRef.current ||
          epoch !== previewEpochRef.current || activePreviewIdRef.current !== targetPreviewId) {
        if (
          mountedRef.current &&
          current() &&
          activePreviewIdRef.current === targetPreviewId &&
          !pendingSubmitRef.current &&
          !pendingDiscardRef.current
        ) {
          setPreviewRefreshRequired(true)
          await loadPreviewRows(
            targetPreviewId,
            outcomeFilterRef.current,
            pageRef.current,
            { suppressGenericError: true }
          )
        }
        return
      }
      if (isIntakeDisabledError(error)) {
        clearPrivateState()
        setIntakeEnabled(false)
        setActionError(errorMessage(error, 'Roster import intake is currently disabled for this environment.'))
        return
      }
      if (isTerminalPreviewError(error)) {
        if (error.response?.data?.code === 'preview_not_active') {
          clearPreviewState()
        } else {
          clearPrivateState()
        }
        setActionError(errorMessage(error, 'Could not update no-email selection.'))
        return
      }
      reconcileLoadedView(targetPreviewId)
      setActionError(errorMessage(error, 'Could not update no-email selection.'))
    } finally {
      if (pendingMutationRef.current === request) pendingMutationRef.current = null
      if (mountedRef.current && mutationSeq === mutationSeqRef.current) {
        updatingRowsRef.current = false
        mutatingRowIdsRef.current = []
        setUpdatingRows(false)
        setMutatingRowIds([])
      }
      request.release()
    }
  }

  const handleDiscardPreview = async () => {
    if (!preview || discarding || !current()) return
    const targetPreviewId = preview.id
    const hadPendingMutation = Boolean(pendingMutationRef.current)
    if (hadPendingMutation && activePreviewIdRef.current === targetPreviewId) {
      setPreviewRefreshRequired(true)
    }
    const epoch = ++previewEpochRef.current
    invalidatePendingNoEmailMutation()
    abortPendingRowRequests()
    abortPendingSubmit()
    abortPendingDiscard()
    const request = beginRequest()
    if (!request) return
    const discardSeq = ++discardSeqRef.current
    pendingDiscardRef.current = request
    setDiscarding(true)
    setActionError('')
    setNotice('')
    try {
      await apiClient.delete(
        `/organizer/events/${eventId}/roster_import_previews/${targetPreviewId}`,
        request.config
      )
      if (!mountedRef.current || !request.current() || discardSeq !== discardSeqRef.current ||
          epoch !== previewEpochRef.current || activePreviewIdRef.current !== targetPreviewId) {
        return
      }
      clearPrivateState()
      setNotice('Preview discarded and staged rows cleared.')
    } catch (error) {
      if (!mountedRef.current || !request.current() || discardSeq !== discardSeqRef.current ||
          epoch !== previewEpochRef.current || activePreviewIdRef.current !== targetPreviewId) {
        return
      }
      if (isIntakeDisabledError(error)) {
        clearPrivateState()
        setIntakeEnabled(false)
        setActionError(errorMessage(error, 'Roster import intake is currently disabled for this environment.'))
        return
      }
      if (isTerminalPreviewError(error)) {
        if (error.response?.data?.code === 'preview_not_active') {
          clearPreviewState()
        } else {
          clearPrivateState()
        }
        setActionError(errorMessage(error, 'Could not discard preview.'))
        return
      }
      reconcileLoadedView(targetPreviewId)
      setActionError(errorMessage(error, 'Could not discard preview.'))
      if (hadPendingMutation && activePreviewIdRef.current === targetPreviewId) {
        setPreviewRefreshRequired(true)
        await loadPreviewRows(
          targetPreviewId,
          loadedViewRef.current.filter,
          loadedViewRef.current.page,
          { expectedEpoch: epoch, suppressGenericError: true }
        )
      }
    } finally {
      if (pendingDiscardRef.current === request) pendingDiscardRef.current = null
      if (mountedRef.current && discardSeq === discardSeqRef.current) setDiscarding(false)
      request.release()
    }
  }

  const handleFilterChange = tab => {
    if (!preview || discarding) return
    if (isExpiryDeadlinePassed(previewExpiryDeadline)) {
      clearPreviewState()
      setActionError(EXPIRY_CLEARED_MESSAGE)
      return
    }
    setActionError('')
    outcomeFilterRef.current = tab
    pageRef.current = 1
    setOutcomeFilter(tab)
    setPage(1)
    setSelectedRowIds([])
    loadPreviewRows(preview.id, tab, 1)
  }

  const handlePageChange = nextPage => {
    if (!preview || discarding) return
    if (isExpiryDeadlinePassed(previewExpiryDeadline)) {
      clearPreviewState()
      setActionError(EXPIRY_CLEARED_MESSAGE)
      return
    }
    setActionError('')
    pageRef.current = nextPage
    setPage(nextPage)
    setSelectedRowIds([])
    loadPreviewRows(preview.id, outcomeFilterRef.current, nextPage)
  }

  const handleRefreshPreview = () => {
    if (!preview || discarding || loadingRowsRef.current || !current()) return
    setActionError('')
    loadPreviewRows(preview.id, outcomeFilterRef.current, pageRef.current)
  }

  const handleToggleRowSelection = (rowId, checked) => {
    if (!preview || preview.active === false || (previewRefreshRequired && !loadingRowsRef.current) || discarding || !current()) return
    if (isExpiryDeadlinePassed(previewExpiryDeadline)) {
      clearPreviewState()
      setActionError(EXPIRY_CLEARED_MESSAGE)
      return
    }
    if (
      loadedViewRef.current.previewId !== preview.id ||
      loadedViewRef.current.filter !== outcomeFilterRef.current ||
      loadedViewRef.current.page !== pageRef.current
    ) {
      return
    }
    if (mutatingRowIdsRef.current.includes(rowId)) return
    setSelectedRowIds(prev => (checked ? (prev.includes(rowId) ? prev : [...prev, rowId]) : prev.filter(id => id !== rowId)))
  }

  const resolvableInView = rows.filter(r => r.resolvable_for_no_email && r.email_choice !== 'issue_without_email')
  const rowsMatchView = Boolean(
    preview &&
    preview.active !== false &&
    loadedView.previewId === preview.id &&
    loadedView.filter === outcomeFilter &&
    loadedView.page === page
  )
  const rowActionsDisabled = updatingRows || discarding || loadingRows || previewRefreshRequired || !rowsMatchView
  const canToggleRowSelection = Boolean(preview && preview.active !== false && !discarding && !(previewRefreshRequired && !loadingRows) && rowsMatchView)

  if (loading || loadError) {
    return (
      <EventWorkspace eventId={eventId} event={event}>
        {loading ? (
          <p role="status">Loading participant import…</p>
        ) : (
          <div className="space-y-2">
            <p role="alert" className="text-sm text-red-700">{loadError}</p>
            <button type="button" className="btn-secondary" onClick={fetchInitial}>Retry participant import</button>
          </div>
        )}
      </EventWorkspace>
    )
  }

  return (
    <EventWorkspace eventId={eventId} event={event}>
      <div className="space-y-6">
        <div className="rounded-xl border border-neutral-200 bg-white p-5">
          <div className="flex flex-wrap items-start justify-between gap-4">
            <div>
              <h1 className="text-xl font-semibold text-neutral-950">Private participant CSV preview</h1>
              <p className="mt-1 text-sm text-neutral-600">
                Single event target: <span className="font-medium text-neutral-900">{event?.title || `Event #${eventId}`}</span>.
                Headers are inspected locally in your browser. Previewing never writes tickets, inventory holds, or emails.
              </p>
            </div>
            {preview && (
              <button
                type="button"
                onClick={handleDiscardPreview}
                disabled={discarding}
                className="inline-flex items-center gap-1.5 rounded-lg border border-neutral-300 bg-white px-3 py-2 text-sm font-medium text-neutral-700 hover:bg-neutral-50 disabled:opacity-50"
              >
                <Trash2 className="h-4 w-4" />
                Discard preview
              </button>
            )}
          </div>

          {!intakeEnabled && (
            <div className="mt-4 flex items-start gap-2.5 rounded-lg border border-amber-200 bg-amber-50 p-3 text-sm text-amber-900">
              <ShieldAlert className="mt-0.5 h-4 w-4 shrink-0" />
              <span>Roster import intake is currently disabled for this environment pending activation approval.</span>
            </div>
          )}

          {actionError && (
            <div role="alert" className="mt-4 flex flex-wrap items-center justify-between gap-2.5 rounded-lg border border-rose-200 bg-rose-50 p-3 text-sm text-rose-800">
              <div className="flex items-start gap-2.5">
                <AlertCircle className="mt-0.5 h-4 w-4 shrink-0" />
                <span>{actionError}</span>
              </div>
            </div>
          )}

          {preview && previewRefreshRequired && !loadingRows && (
            <div role="status" className="mt-4 flex flex-wrap items-center justify-between gap-2.5 rounded-lg border border-amber-200 bg-amber-50 p-3 text-sm text-amber-900">
              <div className="flex items-start gap-2.5">
                <AlertCircle className="mt-0.5 h-4 w-4 shrink-0" />
                <span>Preview refresh required before making more row changes.</span>
              </div>
              <button
                type="button"
                disabled={loadingRows || discarding}
                onClick={handleRefreshPreview}
                className="rounded-lg border border-amber-300 bg-white px-3 py-1.5 text-xs font-medium text-amber-900 hover:bg-amber-100 disabled:opacity-50"
              >
                Refresh preview
              </button>
            </div>
          )}

          {notice && (
            <div role="status" className="mt-4 flex items-start gap-2.5 rounded-lg border border-emerald-200 bg-emerald-50 p-3 text-sm text-emerald-800">
              <CheckCircle2 className="mt-0.5 h-4 w-4 shrink-0" />
              <span>{notice}</span>
            </div>
          )}
        </div>

        {/* Upload & Local Mapping Section */}
        <form onSubmit={handleSubmitPreview} className="rounded-xl border border-neutral-200 bg-white p-5 space-y-5">
          <div className="flex items-start justify-between gap-4">
            <div>
              <h2 className="text-base font-semibold text-neutral-950">1. Choose source and map UTF-8 CSV</h2>
              <p className="mt-1 text-sm text-neutral-600">
                Up to 5 MiB, 5,000 rows, and 60 columns. Only mapped allowlisted fields are staged; raw files and unmapped columns are discarded.
              </p>
            </div>
          </div>

          <div className="rounded-lg border border-neutral-200 bg-neutral-50 p-3.5 text-xs text-neutral-700 space-y-1">
            <div className="flex items-center gap-1.5 font-medium text-neutral-900">
              <FileSpreadsheet className="h-4 w-4 text-neutral-600" />
              Exporting from Excel, Numbers, or LibreOffice (XLSX)
            </div>
            <p>
              Open the workbook locally, select the single tournament sheet, keep name and ID columns formatted as <strong>Text</strong> so leading zeros and Unicode accents/Japanese characters are preserved, then export as <strong>CSV UTF-8</strong>. If Gi and No-Gi are combined, split them locally by source before upload when using registration numbers.
            </p>
          </div>

          <div className="grid gap-4 sm:grid-cols-2">
            <div>
              <label htmlFor="roster-csv-file" className="block text-sm font-medium text-neutral-800">
                UTF-8 CSV file
              </label>
              <input
                ref={fileInputRef}
                id="roster-csv-file"
                type="file"
                accept=".csv,text/csv"
                onChange={handleFileChange}
                className="mt-1 block w-full text-sm text-neutral-700 file:mr-3 file:rounded-lg file:border file:border-neutral-300 file:bg-white file:px-3 file:py-1.5 file:text-sm file:font-medium file:text-neutral-800 hover:file:bg-neutral-50"
              />
            </div>

            <div>
              <label htmlFor="roster-source-scope" className="block text-sm font-medium text-neutral-800">
                Authoritative file source (required)
              </label>
              <select
                id="roster-source-scope"
                value={sourceScope}
                onChange={e => setSourceScope(e.target.value)}
                className="mt-1 block w-full rounded-lg border border-neutral-300 bg-white px-3 py-2 text-sm text-neutral-900"
              >
                <option value="">-- Choose Gi or No-Gi --</option>
                <option value="gi">Gi</option>
                <option value="no_gi">No-Gi</option>
              </select>
            </div>
          </div>

          {parsingFile && headers.length === 0 && (
            <div className="flex items-center justify-between gap-3 border-t border-neutral-200 pt-4">
              <p role="status" className="text-sm text-neutral-600">Reading CSV locally…</p>
              <button
                type="button"
                onClick={handleClearFile}
                className="rounded-lg border border-neutral-300 bg-white px-3.5 py-2 text-sm font-medium text-neutral-700 hover:bg-neutral-50"
              >
                Clear file
              </button>
            </div>
          )}

          {headers.length > 0 && (
            <div className="space-y-4 border-t border-neutral-200 pt-4">
              <div className="flex flex-wrap items-center justify-between gap-2">
                <p className="text-sm font-medium text-neutral-900">
                  Detected {headers.length} columns and {localDataRows.length} data rows locally. Review or override suggested mappings:
                </p>
                <div className="flex items-center gap-3 text-sm">
                  <label className="inline-flex items-center gap-1.5">
                    <input
                      type="radio"
                      name="name_mode"
                      value="full"
                      checked={mapping.name_mode === 'full'}
                      onChange={() => updateMappingField('name_mode', 'full')}
                    />
                    Full name column
                  </label>
                  <label className="inline-flex items-center gap-1.5">
                    <input
                      type="radio"
                      name="name_mode"
                      value="split"
                      checked={mapping.name_mode === 'split'}
                      onChange={() => updateMappingField('name_mode', 'split')}
                    />
                    Split given / family
                  </label>
                </div>
              </div>

              <div className="grid gap-4 sm:grid-cols-2 lg:grid-cols-3">
                {mapping.name_mode === 'full' ? (
                  <div>
                    <label htmlFor="map-full-name" className="block text-xs font-medium text-neutral-700">
                      Full name (required)
                    </label>
                    <select
                      id="map-full-name"
                      value={mapping.full_name_column}
                      onChange={e => updateMappingField('full_name_column', e.target.value)}
                      className="mt-1 block w-full rounded-lg border border-neutral-300 bg-white px-2.5 py-2 text-sm"
                    >
                      <option value="">-- Select column --</option>
                      {headers.map((h, i) => <option key={i} value={String(i)}>{formatColumnOptionLabel(h, i)}</option>)}
                    </select>
                  </div>
                ) : (
                  <>
                    <div>
                      <label htmlFor="map-given-name" className="block text-xs font-medium text-neutral-700">
                        Given name (required)
                      </label>
                      <select
                        id="map-given-name"
                        value={mapping.given_name_column}
                        onChange={e => updateMappingField('given_name_column', e.target.value)}
                        className="mt-1 block w-full rounded-lg border border-neutral-300 bg-white px-2.5 py-2 text-sm"
                      >
                        <option value="">-- Select column --</option>
                        {headers.map((h, i) => <option key={i} value={String(i)}>{formatColumnOptionLabel(h, i)}</option>)}
                      </select>
                    </div>
                    <div>
                      <label htmlFor="map-family-name" className="block text-xs font-medium text-neutral-700">
                        Family name (required)
                      </label>
                      <select
                        id="map-family-name"
                        value={mapping.family_name_column}
                        onChange={e => updateMappingField('family_name_column', e.target.value)}
                        className="mt-1 block w-full rounded-lg border border-neutral-300 bg-white px-2.5 py-2 text-sm"
                      >
                        <option value="">-- Select column --</option>
                        {headers.map((h, i) => <option key={i} value={String(i)}>{formatColumnOptionLabel(h, i)}</option>)}
                      </select>
                    </div>
                    <div>
                      <label htmlFor="map-name-order" className="block text-xs font-medium text-neutral-700">
                        Display order
                      </label>
                      <select
                        id="map-name-order"
                        value={mapping.name_order}
                        onChange={e => updateMappingField('name_order', e.target.value)}
                        className="mt-1 block w-full rounded-lg border border-neutral-300 bg-white px-2.5 py-2 text-sm"
                      >
                        <option value="given_first">Given Family</option>
                        <option value="family_first">Family Given</option>
                      </select>
                    </div>
                  </>
                )}

                <div>
                  <label htmlFor="map-email" className="block text-xs font-medium text-neutral-700">Email (optional)</label>
                  <select
                    id="map-email"
                    value={mapping.email_column}
                    onChange={e => updateMappingField('email_column', e.target.value)}
                    className="mt-1 block w-full rounded-lg border border-neutral-300 bg-white px-2.5 py-2 text-sm"
                  >
                    <option value="">Not mapped</option>
                    {headers.map((h, i) => <option key={i} value={String(i)}>{formatColumnOptionLabel(h, i)}</option>)}
                  </select>
                </div>

                <div>
                  <label htmlFor="map-member-id" className="block text-xs font-medium text-neutral-700">Stable Member ID (optional)</label>
                  <select
                    id="map-member-id"
                    value={mapping.member_id_column}
                    onChange={e => updateMappingField('member_id_column', e.target.value)}
                    className="mt-1 block w-full rounded-lg border border-neutral-300 bg-white px-2.5 py-2 text-sm"
                  >
                    <option value="">Not mapped</option>
                    {headers.map((h, i) => <option key={i} value={String(i)}>{formatColumnOptionLabel(h, i)}</option>)}
                  </select>
                </div>

                <div>
                  <label htmlFor="map-reg-num" className="block text-xs font-medium text-neutral-700">Source Registration # (optional)</label>
                  <select
                    id="map-reg-num"
                    value={mapping.registration_number_column}
                    onChange={e => updateMappingField('registration_number_column', e.target.value)}
                    className="mt-1 block w-full rounded-lg border border-neutral-300 bg-white px-2.5 py-2 text-sm"
                  >
                    <option value="">Not mapped</option>
                    {headers.map((h, i) => <option key={i} value={String(i)}>{formatColumnOptionLabel(h, i)}</option>)}
                  </select>
                </div>

                <div>
                  <label htmlFor="map-status" className="block text-xs font-medium text-neutral-700">Eligibility Status (optional)</label>
                  <select
                    id="map-status"
                    value={mapping.status_column}
                    onChange={e => updateMappingField('status_column', e.target.value)}
                    className="mt-1 block w-full rounded-lg border border-neutral-300 bg-white px-2.5 py-2 text-sm"
                  >
                    <option value="">Not mapped</option>
                    {headers.map((h, i) => <option key={i} value={String(i)}>{formatColumnOptionLabel(h, i)}</option>)}
                  </select>
                </div>
              </div>

              {hasStatusColumn ? (
                <div className="rounded-lg border border-neutral-200 bg-neutral-50 p-3.5">
                  <p className="text-xs font-medium text-neutral-800">
                    Choose exact accepted status values to include (none are selected automatically; unchecked or unknown statuses will be excluded):
                  </p>
                  {detectedStatusValues.length > 0 ? (
                    <div className="mt-2 flex flex-wrap gap-2">
                      {detectedStatusValues.map(item => {
                        const displayLabel = statusVisualCounts.get(visualStatusKey(item.value)) > 1
                          ? formatCollidingStatusLabel(item.value)
                          : item.value
                        return (
                          <label
                            key={item.value}
                            className="inline-flex items-center gap-1.5 rounded-md border border-neutral-300 bg-white px-2.5 py-1 text-xs text-neutral-800"
                          >
                            <input
                              type="checkbox"
                              checked={acceptedStatuses.includes(item.value)}
                              onChange={() => toggleStatusValue(item.value)}
                            />
                            <span>{displayLabel}</span>
                            <span className="text-neutral-500">({item.count})</span>
                          </label>
                        )
                      })}
                    </div>
                  ) : (
                    <p className="mt-2 text-xs text-amber-800">
                      No non-blank status values were detected in this column. Choose a different status column or set Eligibility Status to Not mapped and confirm eligible-only.
                    </p>
                  )}
                </div>
              ) : (
                <label className="flex items-start gap-2 rounded-lg border border-amber-200 bg-amber-50 p-3 text-sm text-amber-900">
                  <input
                    type="checkbox"
                    className="mt-0.5"
                    checked={eligibleOnlyConfirmed}
                    onChange={e => setEligibleOnlyConfirmed(e.target.checked)}
                  />
                  <span>I confirm this file contains eligible participants only (no status column mapped).</span>
                </label>
              )}

              <div className="flex items-center justify-end gap-3">
                <button
                  type="button"
                  onClick={handleClearFile}
                  className="rounded-lg border border-neutral-300 bg-white px-3.5 py-2 text-sm font-medium text-neutral-700 hover:bg-neutral-50"
                >
                  Clear file
                </button>
                <button
                  type="submit"
                  disabled={!canSubmitPreview}
                  className="inline-flex items-center gap-2 rounded-lg bg-neutral-900 px-4 py-2 text-sm font-medium text-white hover:bg-neutral-800 disabled:opacity-50"
                >
                  {submitting ? <Loader2 className="h-4 w-4 animate-spin" /> : <Upload className="h-4 w-4" />}
                  Build preview
                </button>
              </div>
            </div>
          )}
        </form>

        {/* Preview Results Section */}
        {preview && (
          <div className="rounded-xl border border-neutral-200 bg-white p-5 space-y-4">
            <div className="flex flex-wrap items-center justify-between gap-2">
              <div>
                <h2 className="text-base font-semibold text-neutral-950">
                  2. Review staged preview ({preview.source_scope === 'gi' ? 'Gi' : 'No-Gi'} · rev {preview.revision})
                </h2>
                <p className="text-xs text-neutral-600">
                  To fix an invalid or missing email address, correct the source CSV and upload a fresh preview, or explicitly mark rows as Issue without email.
                </p>
              </div>
              {resolvableInView.length > 0 && (
                <div className="flex flex-wrap gap-2">
                  {selectedRowIds.length > 0 && (
                    <button
                      type="button"
                      disabled={rowActionsDisabled}
                      onClick={() => handleResolveNoEmail(selectedRowIds, 'issue_without_email')}
                      className="inline-flex items-center gap-1.5 rounded-lg bg-neutral-900 px-3 py-1.5 text-xs font-medium text-white hover:bg-neutral-800 disabled:opacity-50"
                    >
                      <MailX className="h-3.5 w-3.5" />
                      Issue selected without email ({selectedRowIds.length})
                    </button>
                  )}
                  <button
                    type="button"
                    disabled={rowActionsDisabled}
                    onClick={() => handleResolveNoEmail(resolvableInView.map(r => r.id), 'issue_without_email')}
                    className="inline-flex items-center gap-1.5 rounded-lg border border-neutral-300 bg-white px-3 py-1.5 text-xs font-medium text-neutral-800 hover:bg-neutral-50 disabled:opacity-50"
                  >
                    <MailX className="h-3.5 w-3.5" />
                    Issue all missing/invalid in view without email ({resolvableInView.length})
                  </button>
                </div>
              )}
            </div>

            <div className="grid grid-cols-2 gap-3 sm:grid-cols-6">
              {[
                { key: 'ready', label: 'Ready', value: preview.counts.ready },
                { key: 'repeated', label: 'Repeated', value: preview.counts.repeated },
                { key: 'excluded', label: 'Excluded', value: preview.counts.excluded },
                { key: 'review', label: 'Needs review', value: preview.counts.review },
                { key: 'invalid', label: 'Invalid', value: preview.counts.invalid },
                { key: 'no_email', label: 'No email chosen', value: preview.counts.no_email },
              ].map(card => (
                <div key={card.key} className="rounded-lg border border-neutral-200 bg-neutral-50 p-3">
                  <div className="text-xs text-neutral-600">{card.label}</div>
                  <div className="mt-0.5 text-lg font-semibold text-neutral-950">{card.value}</div>
                </div>
              ))}
            </div>

            <div className="flex flex-wrap items-center justify-between gap-2">
              <div role="group" aria-label="Filter preview rows by outcome" className="flex flex-wrap gap-1.5">
                {['all', 'ready', 'repeated', 'excluded', 'review', 'invalid'].map(tab => (
                  <button
                    key={tab}
                    type="button"
                    disabled={discarding}
                    aria-pressed={outcomeFilter === tab}
                    onClick={() => handleFilterChange(tab)}
                    className={`rounded-lg px-3 py-1.5 text-xs font-medium capitalize disabled:opacity-50 ${
                      outcomeFilter === tab
                        ? 'bg-neutral-900 text-white'
                        : 'border border-neutral-200 bg-white text-neutral-700 hover:bg-neutral-50'
                    }`}
                  >
                    {tab === 'all' ? `All (${preview.counts.total})` : tab}
                  </button>
                ))}
              </div>
              {loadingRows && (
                <p role="status" className="text-xs text-neutral-600">
                  Loading preview rows…
                </p>
              )}
            </div>

            <div className="overflow-x-auto rounded-lg border border-neutral-200">
              <table className="min-w-full divide-y divide-neutral-200 text-sm">
                <thead className="bg-neutral-50 text-left text-xs font-medium text-neutral-600">
                  <tr>
                    <th className="px-3 py-2 w-8" />
                    <th className="px-3 py-2">Row</th>
                    <th className="px-3 py-2">Participant</th>
                    <th className="px-3 py-2">Email</th>
                    <th className="px-3 py-2">IDs</th>
                    <th className="px-3 py-2">Outcome</th>
                  </tr>
                </thead>
                <tbody className="divide-y divide-neutral-100 bg-white">
                  {rows.map(row => {
                    const canSelect = row.resolvable_for_no_email && row.email_choice !== 'issue_without_email'
                    const checked = selectedRowIds.includes(row.id)
                    return (
                      <tr key={row.id}>
                        <td className="px-3 py-2">
                          {canSelect && (
                            <input
                              type="checkbox"
                              aria-label={`Select row ${row.row_number}`}
                              checked={checked}
                              disabled={!canToggleRowSelection || mutatingRowIds.includes(row.id)}
                              onChange={e => handleToggleRowSelection(row.id, e.target.checked)}
                            />
                          )}
                        </td>
                        <td className="px-3 py-2 font-mono text-xs text-neutral-600">#{row.row_number}</td>
                        <td className="px-3 py-2 font-medium text-neutral-900">{row.display_name || '—'}</td>
                        <td className="px-3 py-2 text-neutral-700">
                          {row.email || (row.email_choice === 'issue_without_email' ? 'Issue without email' : '—')}
                        </td>
                        <td className="px-3 py-2 text-xs text-neutral-600">
                          {[
                            row.has_member_id ? 'Member ID' : null,
                            row.has_registration_number ? 'Reg #' : null,
                          ].filter(Boolean).join(', ') || 'None'}
                        </td>
                        <td className="px-3 py-2">
                          <span className={`inline-flex rounded-full border px-2 py-0.5 text-xs font-medium ${OUTCOME_BADGES[row.outcome] || ''}`}>
                            {row.outcome}
                          </span>
                          {row.reason_code && (
                            <span className="ml-2 text-xs text-neutral-600">
                              {REASON_LABELS[row.reason_code] || row.reason_code}
                              {row.duplicate_of_row_number ? ` (row #${row.duplicate_of_row_number})` : ''}
                            </span>
                          )}
                        </td>
                      </tr>
                    )
                  })}
                  {rows.length === 0 && (
                    <tr>
                      <td colSpan={6} className="px-3 py-6 text-center text-sm text-neutral-500">
                        {loadingRows
                          ? 'Verifying preview rows…'
                          : previewRefreshRequired
                            ? 'Preview rows are hidden until refreshed.'
                            : 'No rows match this filter.'}
                      </td>
                    </tr>
                  )}
                </tbody>
              </table>
            </div>

            {pagination.total_pages > 1 && (
              <div className="flex items-center justify-between text-xs text-neutral-600">
                <span>Page {pagination.page} of {pagination.total_pages} ({pagination.total_count} rows)</span>
                <div className="flex gap-2">
                  <button
                    type="button"
                    disabled={page <= 1 || discarding}
                    onClick={() => handlePageChange(page - 1)}
                    className="rounded border border-neutral-300 px-2.5 py-1 disabled:opacity-50"
                  >
                    Previous
                  </button>
                  <button
                    type="button"
                    disabled={page >= pagination.total_pages || discarding}
                    onClick={() => handlePageChange(page + 1)}
                    className="rounded border border-neutral-300 px-2.5 py-1 disabled:opacity-50"
                  >
                    Next
                  </button>
                </div>
              </div>
            )}
          </div>
        )}
      </div>
    </EventWorkspace>
  )
}

export default function RosterImportPage() {
  const { id } = useParams()
  const identity = useOrganizerIdentity()
  const visit = useOrganizerPageVisit(`/dashboard/events/${id}/roster-import`)
  if (!visit.active) return null
  if (!identity.ready) return <p role="status" className="p-6">Preparing your account…</p>
  return <RosterImportSession key={`${identity.accountKey}:${identity.organizationId}:${id}:${visit.generation}`} eventId={id} identity={identity} />
}
