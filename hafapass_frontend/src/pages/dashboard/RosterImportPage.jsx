import { useState, useEffect, useCallback, useRef } from 'react'
import { useParams } from 'react-router-dom'
import { Upload, FileSpreadsheet, AlertCircle, CheckCircle2, Trash2, Loader2, ShieldAlert, MailX, UserPlus, Search, Play, Pause, Mail, Send, RefreshCw, Pencil } from 'lucide-react'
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
  already_issued: 'Already issued',
  previously_voided: 'Previously voided',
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
  already_issued: 'bg-sky-50 text-sky-700 border-sky-200',
  excluded: 'bg-neutral-100 text-neutral-700 border-neutral-200',
  review: 'bg-orange-50 text-orange-800 border-orange-200',
  invalid: 'bg-rose-50 text-rose-700 border-rose-200',
}

const generateIdempotencyKey = prefix => {
  if (typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function') {
    return `${prefix}-${crypto.randomUUID()}`
  }
  return `${prefix}-${Date.now()}-${Math.random().toString(36).slice(2, 12)}`
}

const EMPTY_MANUAL_FORM = {
  channel: 'door',
  display_name: '',
  email: '',
  issue_without_email: false,
  member_id: '',
  source_scope: '',
  registration_number: '',
  academy: '',
  division: '',
}

const MAX_EXPIRY_TIMER_MS = 2_147_483_647
const CLOCK_DISAGREEMENT_TOLERANCE_MS = 1_000
const ACTIVE_COMMIT_RUN_STATUSES = ['queued', 'running', 'paused_stock', 'paused_operator']
const POLLABLE_COMMIT_RUN_STATUSES = ['queued', 'running']
const RETRYABLE_TERMINAL_RUN_STATUSES = ['failed', 'cancelled', 'expired']
const COMMIT_RUN_POLL_INTERVAL_MS = 3_000
const EXPIRY_CLEARED_MESSAGE = 'This preview has expired. Staged rows were cleared from view; upload a fresh CSV to preview again.'
const INACTIVE_PREVIEW_MESSAGE = 'This preview has expired or been invalidated. Staged rows were cleared from view; upload a fresh CSV to preview again.'

const selectRelevantCommitRun = (runs, activePreviewId = null) => {
  if (!Array.isArray(runs) || runs.length === 0) return null
  const activeRun = runs.find(run => ACTIVE_COMMIT_RUN_STATUSES.includes(run?.status))
  if (activeRun) return activeRun
  if (activePreviewId != null) {
    const previewRun = runs.find(run => run?.roster_import_preview_id === activePreviewId)
    if (previewRun) return previewRun
  }
  return runs[0] || null
}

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
  const pendingCommitRunsRef = useRef(null)
  const pendingMailStatusRef = useRef(null)
  const rowsRequestSeqRef = useRef(0)
  const mutationSeqRef = useRef(0)
  const discardSeqRef = useRef(0)
  const submitSeqRef = useRef(0)
  const commitRunsSeqRef = useRef(0)
  const mailStatusSeqRef = useRef(0)
  const fileParseSeqRef = useRef(0)
  const previewEpochRef = useRef(0)
  const activePreviewIdRef = useRef(null)
  const outcomeFilterRef = useRef('all')
  const pageRef = useRef(1)
  const mailPageRef = useRef(1)
  const loadedViewRef = useRef({ previewId: null, filter: 'all', page: 1 })
  const loadingRowsRef = useRef(false)
  const updatingRowsRef = useRef(false)
  const mutatingRowIdsRef = useRef([])

  const [event, setEvent] = useState(null)
  const [intakeEnabled, setIntakeEnabled] = useState(true)
  const [issuanceEnabled, setIssuanceEnabled] = useState(false)
  const [mailReleaseEnabled, setMailReleaseEnabled] = useState(false)
  const [canIssue, setCanIssue] = useState(false)
  const [loading, setLoading] = useState(true)
  const [loadError, setLoadError] = useState('')
  const [actionError, setActionError] = useState('')
  const [notice, setNotice] = useState('')

  // Roster mail release, delivery status, and recipient correction state (flag-gated)
  const [mailStatus, setMailStatus] = useState(null)
  const [mailPage, setMailPage] = useState(1)
  const [loadingMailStatus, setLoadingMailStatus] = useState(false)
  const [releasingMail, setReleasingMail] = useState(false)
  const [confirmingBatchRelease, setConfirmingBatchRelease] = useState(false)
  const [mailError, setMailError] = useState('')
  const [mailNotice, setMailNotice] = useState('')
  const [correctingTicketId, setCorrectingTicketId] = useState(null)
  const [correctionEmail, setCorrectionEmail] = useState('')
  const [correctionReason, setCorrectionReason] = useState('')
  const [submittingCorrection, setSubmittingCorrection] = useState(false)
  // A release-all request whose response was lost may have queued a batch;
  // batch release stays disabled until mail status has been reloaded.
  const [releaseOutcomeUnknown, setReleaseOutcomeUnknown] = useState(false)

  // Bulk commit & door manual-add state (active only when issuanceEnabled && canIssue)
  const commitKeyRef = useRef({ signature: null, key: null })
  const manualKeyRef = useRef({ signature: null, key: null })
  const [commitRun, setCommitRun] = useState(null)
  const [committing, setCommitting] = useState(false)
  const [controllingRun, setControllingRun] = useState(false)
  const [manualForm, setManualForm] = useState(EMPTY_MANUAL_FORM)
  const [manualSubmitting, setManualSubmitting] = useState(false)
  const [manualResult, setManualResult] = useState(null)
  const [manualError, setManualError] = useState('')
  const [participantQuery, setParticipantQuery] = useState('')
  const [participantResults, setParticipantResults] = useState([])
  const [searchingParticipants, setSearchingParticipants] = useState(false)
  const [participantSearchDone, setParticipantSearchDone] = useState(false)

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

  const abortPendingCommitRuns = useCallback(() => {
    commitRunsSeqRef.current += 1
    pendingCommitRunsRef.current?.controller.abort()
    pendingCommitRunsRef.current = null
  }, [])

  const abortPendingMailStatus = useCallback(() => {
    mailStatusSeqRef.current += 1
    pendingMailStatusRef.current?.controller.abort()
    pendingMailStatusRef.current = null
    if (mountedRef.current) setLoadingMailStatus(false)
  }, [])

  const abortImportRequests = useCallback(() => {
    previewEpochRef.current += 1
    pendingLoad.current?.controller.abort()
    pendingLoad.current = null
    abortPendingRowRequests()
    invalidatePendingNoEmailMutation()
    abortPendingSubmit()
    abortPendingDiscard()
    abortPendingCommitRuns()
  }, [abortPendingCommitRuns, abortPendingDiscard, abortPendingRowRequests, abortPendingSubmit, invalidatePendingNoEmailMutation])

  const abortAllPendingRequests = useCallback(() => {
    abortImportRequests()
    abortPendingMailStatus()
  }, [abortImportRequests, abortPendingMailStatus])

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

  // Import-only cleanup: a successful preview discard keeps roster mail (and
  // its pending status request) available without a page reload.
  const clearImportState = useCallback(() => {
    abortImportRequests()
    clearLocalFileState()
    clearPreviewState()
    commitKeyRef.current = { signature: null, key: null }
    manualKeyRef.current = { signature: null, key: null }
    setCommitRun(null)
    setManualForm(EMPTY_MANUAL_FORM)
    setManualResult(null)
    setManualError('')
    setParticipantQuery('')
    setParticipantResults([])
    setParticipantSearchDone(false)
  }, [abortImportRequests, clearLocalFileState, clearPreviewState])

  const clearMailState = useCallback(() => {
    abortPendingMailStatus()
    setMailReleaseEnabled(false)
    setMailStatus(null)
    mailPageRef.current = 1
    setMailPage(1)
    setConfirmingBatchRelease(false)
    setMailError('')
    setMailNotice('')
    setCorrectingTicketId(null)
    setCorrectionEmail('')
    setCorrectionReason('')
    setReleaseOutcomeUnknown(false)
  }, [abortPendingMailStatus])

  // Full cleanup for access loss or disabled intake.
  const clearPrivateState = useCallback(() => {
    clearImportState()
    clearMailState()
  }, [clearImportState, clearMailState])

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
      if (loadedViewRef.current.previewId !== previewId) {
        setPreviewRefreshRequired(true)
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

  const applyCommitRun = useCallback(nextRun => {
    if (nextRun && RETRYABLE_TERMINAL_RUN_STATUSES.includes(nextRun.status)) {
      commitKeyRef.current = { signature: null, key: null }
    }
    setCommitRun(nextRun || null)
  }, [])

  const loadCommitRuns = useCallback(async ({ silent = false, previewId = activePreviewIdRef.current } = {}) => {
    abortPendingCommitRuns()
    const request = beginRequest()
    if (!request) return { status: 'superseded', run: null }
    const seq = commitRunsSeqRef.current
    pendingCommitRunsRef.current = request
    try {
      const response = await apiClient.get(
        `/organizer/events/${eventId}/roster_commit_runs`,
        request.config
      )
      if (!mountedRef.current || !request.current() || seq !== commitRunsSeqRef.current) {
        return { status: 'superseded', run: null }
      }
      const runs = response.data?.commit_runs
      if (Array.isArray(runs)) {
        const selectedRun = selectRelevantCommitRun(runs, previewId)
        applyCommitRun(selectedRun)
        return { status: 'loaded', run: selectedRun }
      }
      return { status: 'loaded', run: null }
    } catch (error) {
      if (!mountedRef.current || !request.current() || seq !== commitRunsSeqRef.current) {
        return { status: 'superseded', run: null }
      }
      if ([401, 403, 404].includes(error.response?.status)) {
        applyCommitRun(null)
        return { status: 'unauthorized', run: null }
      }
      if (!silent) {
        setActionError(errorMessage(error, 'Could not load roster commit runs.'))
      }
      return { status: 'failed', run: null }
    } finally {
      if (pendingCommitRunsRef.current === request) pendingCommitRunsRef.current = null
      request.release()
    }
  }, [abortPendingCommitRuns, applyCommitRun, beginRequest, eventId])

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
      const nextIssuanceEnabled = Boolean(previewsRes.data.issuance_enabled)
      const nextCanIssue = Boolean(previewsRes.data.can_issue)
      const nextMailEnabled = Boolean(previewsRes.data.mail_release_enabled)
      setEvent(eventRes.data)
      setIntakeEnabled(previewsRes.data.intake_enabled !== false)
      setIssuanceEnabled(nextIssuanceEnabled)
      setMailReleaseEnabled(nextMailEnabled)
      setCanIssue(nextCanIssue)
      mailPageRef.current = 1
      setMailPage(1)
      const latestPreview = (previewsRes.data.previews || [])[0]
      const activePreview = latestPreview?.active ? latestPreview : null
      const activeDeadline = computeExpiryDeadline(activePreview, requestSentAt)
      const hasUsablePreview = Boolean(activePreview && !isExpiryDeadlinePassed(activeDeadline))
      const nextEpoch = ++previewEpochRef.current
      const pendingFetches = []
      if (hasUsablePreview) {
        activePreviewIdRef.current = activePreview.id
        outcomeFilterRef.current = 'all'
        pageRef.current = 1
        loadedViewRef.current = { previewId: null, filter: 'all', page: 1 }
        setLoadedView({ previewId: null, filter: 'all', page: 1 })
        setPreview(activePreview)
        setPreviewExpiryDeadline(activeDeadline)
        setOutcomeFilter('all')
        setPage(1)
        pendingFetches.push(loadPreviewRows(activePreview.id, 'all', 1, { expectedEpoch: nextEpoch, isInitialLoad: true }))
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
      if (nextIssuanceEnabled && nextCanIssue) {
        pendingFetches.push(loadCommitRuns({ silent: false, previewId: hasUsablePreview ? activePreview.id : null }))
      } else {
        applyCommitRun(null)
      }
      if (pendingFetches.length > 0) {
        await Promise.all(pendingFetches)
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
  }, [abortAllPendingRequests, applyCommitRun, beginRequest, clearPrivateState, current, eventId, loadCommitRuns, loadPreviewRows])

  useEffect(() => { fetchInitial() }, [fetchInitial])

  const commitRunId = commitRun?.id ?? null
  const commitRunStatus = commitRun?.status ?? null
  const isPollingCommitRun = Boolean(
    issuanceEnabled && canIssue && commitRunId && POLLABLE_COMMIT_RUN_STATUSES.includes(commitRunStatus)
  )

  useEffect(() => {
    if (!isPollingCommitRun) return undefined

    let cancelled = false
    let timeoutId = null

    const clearTimer = () => {
      if (timeoutId !== null) {
        window.clearTimeout(timeoutId)
        timeoutId = null
      }
    }

    const shouldContinuePolling = result =>
      !cancelled &&
      (result.status === 'failed' ||
        (result.status === 'loaded' && POLLABLE_COMMIT_RUN_STATUSES.includes(result.run?.status)))

    const scheduleNext = () => {
      clearTimer()
      if (cancelled || !mountedRef.current || !current()) return
      if (typeof document !== 'undefined' && document.visibilityState === 'hidden') return
      timeoutId = window.setTimeout(async () => {
        timeoutId = null
        if (cancelled || !mountedRef.current || !current()) return
        if (typeof document !== 'undefined' && document.visibilityState === 'hidden') return
        const result = await loadCommitRuns({ silent: true, previewId: activePreviewIdRef.current })
        if (shouldContinuePolling(result)) scheduleNext()
      }, COMMIT_RUN_POLL_INTERVAL_MS)
    }

    const handleVisibilityChange = () => {
      if (cancelled) return
      if (document.visibilityState === 'hidden') {
        clearTimer()
        abortPendingCommitRuns()
      } else if (document.visibilityState === 'visible') {
        clearTimer()
        loadCommitRuns({ silent: true, previewId: activePreviewIdRef.current }).then(result => {
          if (shouldContinuePolling(result)) scheduleNext()
        })
      }
    }

    scheduleNext()
    document.addEventListener('visibilitychange', handleVisibilityChange)
    return () => {
      cancelled = true
      clearTimer()
      document.removeEventListener('visibilitychange', handleVisibilityChange)
      abortPendingCommitRuns()
    }
  }, [abortPendingCommitRuns, commitRunId, commitRunStatus, current, isPollingCommitRun, loadCommitRuns])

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
      clearImportState()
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

  const hasActiveCommitRun = Boolean(commitRun && ACTIVE_COMMIT_RUN_STATUSES.includes(commitRun.status))

  const handleRefreshPreview = () => {
    if (!preview || discarding || loadingRowsRef.current || !current()) return
    setActionError('')
    loadPreviewRows(preview.id, outcomeFilterRef.current, pageRef.current)
    if (issuanceEnabled && canIssue) {
      loadCommitRuns({ silent: false, previewId: preview.id })
    }
  }

  const handleCommitPreview = async () => {
    if (!preview || !issuanceEnabled || !canIssue || committing || previewRefreshRequired || hasActiveCommitRun || !current()) return
    abortPendingCommitRuns()
    const request = beginRequest()
    if (!request) return
    setCommitting(true)
    setActionError('')
    setNotice('')
    try {
      const signature = `${preview.id}:${preview.revision}`
      if (
        commitKeyRef.current.signature !== signature ||
        (commitRun && RETRYABLE_TERMINAL_RUN_STATUSES.includes(commitRun.status))
      ) {
        commitKeyRef.current = { signature, key: generateIdempotencyKey('roster-commit') }
      }
      const response = await apiClient.post(
        `/organizer/events/${eventId}/roster_import_previews/${preview.id}/commit`,
        { expected_revision: preview.revision },
        {
          ...request.config,
          headers: { ...(request.config.headers || {}), 'Idempotency-Key': commitKeyRef.current.key },
        }
      )
      if (!mountedRef.current || !request.current()) return
      applyCommitRun(response.data.commit_run)
      setNotice(
        response.data.replayed
          ? 'Replayed existing roster commit run.'
          : 'Bulk participant issuance queued. Confirmations remain held until explicitly released.'
      )
    } catch (error) {
      if (!mountedRef.current || !request.current()) return
      setActionError(errorMessage(error, 'Could not start roster issuance run.'))
      if (error.response?.status === 409 && error.response?.data?.code === 'active_run_exists') {
        loadCommitRuns({ silent: true, previewId: preview.id })
      }
    } finally {
      if (mountedRef.current) setCommitting(false)
      request.release()
    }
  }

  const handleToggleRunState = async action => {
    if (!commitRun || controllingRun || !current()) return
    abortPendingCommitRuns()
    const request = beginRequest()
    if (!request) return
    setControllingRun(true)
    setActionError('')
    try {
      const response = await apiClient.post(
        `/organizer/events/${eventId}/roster_commit_runs/${commitRun.id}/${action}`,
        {},
        request.config
      )
      if (!mountedRef.current || !request.current()) return
      applyCommitRun(response.data.commit_run)
      const noticeByAction = {
        pause: 'Roster issuance run paused.',
        resume: 'Roster issuance run resumed.',
        cancel: 'Roster issuance run cancelled.',
      }
      setNotice(noticeByAction[action] || 'Roster issuance run updated.')
    } catch (error) {
      if (!mountedRef.current || !request.current()) return
      setActionError(errorMessage(error, `Could not ${action} roster issuance run.`))
    } finally {
      if (mountedRef.current) setControllingRun(false)
      request.release()
    }
  }

  const handleSearchParticipants = async e => {
    e.preventDefault()
    if (!issuanceEnabled || !canIssue || searchingParticipants || !current()) return
    const request = beginRequest()
    if (!request) return
    setSearchingParticipants(true)
    setManualError('')
    try {
      const response = await apiClient.get(
        `/organizer/events/${eventId}/roster_participants`,
        { ...request.config, params: { q: participantQuery.trim(), per_page: 25 } }
      )
      if (!mountedRef.current || !request.current()) return
      setParticipantResults(response.data.participants || [])
      setParticipantSearchDone(true)
    } catch (error) {
      if (!mountedRef.current || !request.current()) return
      setManualError(errorMessage(error, 'Could not search issued participants.'))
    } finally {
      if (mountedRef.current) setSearchingParticipants(false)
      request.release()
    }
  }

  const handleManualFieldChange = (field, value) => {
    manualKeyRef.current = { signature: null, key: null }
    setManualForm(prev => {
      if (field === 'issue_without_email') {
        return { ...prev, issue_without_email: Boolean(value), email: value ? '' : prev.email }
      }
      return { ...prev, [field]: value }
    })
  }

  const handleSubmitManualIssue = async e => {
    e.preventDefault()
    if (!issuanceEnabled || !canIssue || manualSubmitting || !current()) return
    const request = beginRequest()
    if (!request) return
    setManualSubmitting(true)
    setManualError('')
    setManualResult(null)
    try {
      const payload = {
        channel: manualForm.channel,
        display_name: manualForm.display_name.trim(),
        email: manualForm.issue_without_email ? null : (manualForm.email.trim() || null),
        issue_without_email: manualForm.issue_without_email,
        member_id: manualForm.member_id.trim() || null,
        source_scope: manualForm.registration_number.trim() ? (manualForm.source_scope || null) : null,
        registration_number: manualForm.registration_number.trim() || null,
        academy: manualForm.academy.trim() || null,
        division: manualForm.division.trim() || null,
      }
      const signature = JSON.stringify(payload)
      if (manualKeyRef.current.signature !== signature) {
        manualKeyRef.current = { signature, key: generateIdempotencyKey('roster-manual') }
      }
      const response = await apiClient.post(
        `/organizer/events/${eventId}/roster_manual_issues`,
        payload,
        {
          ...request.config,
          headers: { ...(request.config.headers || {}), 'Idempotency-Key': manualKeyRef.current.key },
        }
      )
      if (!mountedRef.current || !request.current()) return
      setManualResult(response.data)
      manualKeyRef.current = { signature: null, key: null }
      setManualForm(prev => ({ ...EMPTY_MANUAL_FORM, channel: prev.channel }))
    } catch (error) {
      if (!mountedRef.current || !request.current()) return
      setManualError(errorMessage(error, 'Could not issue manual participant ticket.'))
    } finally {
      if (mountedRef.current) setManualSubmitting(false)
      request.release()
    }
  }

  const loadMailStatus = useCallback(async (targetPage = mailPageRef.current) => {
    if (!mailReleaseEnabled || !canIssue || !current()) return
    const requestedPage = Number.isInteger(targetPage) && targetPage > 0 ? targetPage : 1
    mailStatusSeqRef.current += 1
    const seq = mailStatusSeqRef.current
    pendingMailStatusRef.current?.controller.abort()
    const request = beginRequest()
    if (!request) return
    pendingMailStatusRef.current = request
    setLoadingMailStatus(true)
    setMailError('')
    try {
      const response = await apiClient.get(`/organizer/events/${eventId}/roster_mail`, {
        ...request.config,
        params: { page: requestedPage, per_page: 50 },
      })
      if (!mountedRef.current || !request.current() || seq !== mailStatusSeqRef.current) return
      const effectivePage = response.data?.pagination?.page || requestedPage
      mailPageRef.current = effectivePage
      setMailPage(effectivePage)
      setMailStatus(response.data)
      setConfirmingBatchRelease(false)
      setReleaseOutcomeUnknown(false)
      return true
    } catch (error) {
      if (!mountedRef.current || !request.current() || seq !== mailStatusSeqRef.current) return
      if ([401, 403, 404].includes(error.response?.status)) {
        // Access was lost: drop loaded names, addresses, and any correction
        // draft, and report outside the (now hidden) mail panel.
        clearPrivateState()
        setActionError(errorMessage(error, 'You no longer have access to roster confirmation mail for this event.'))
        return
      }
      setMailError(errorMessage(error, 'Could not load roster confirmation mail status.'))
    } finally {
      if (pendingMailStatusRef.current === request) pendingMailStatusRef.current = null
      if (mountedRef.current && seq === mailStatusSeqRef.current) setLoadingMailStatus(false)
      request.release()
    }
  }, [beginRequest, canIssue, clearPrivateState, current, eventId, mailReleaseEnabled])

  useEffect(() => {
    if (mailReleaseEnabled && canIssue && !loading && !loadError) {
      loadMailStatus(1)
    }
  }, [canIssue, loadError, loadMailStatus, loading, mailReleaseEnabled])

  const handleMailPageChange = nextPage => {
    if (loadingMailStatus || releasingMail) return
    const clamped = Math.max(1, nextPage)
    mailPageRef.current = clamped
    setMailPage(clamped)
    loadMailStatus(clamped)
  }

  const handleReleaseMail = async (participantTicketIds = null, { limit = null } = {}) => {
    if (!mailReleaseEnabled || !canIssue || releasingMail || !current()) return
    const request = beginRequest()
    if (!request) return
    setReleasingMail(true)
    setConfirmingBatchRelease(false)
    setMailError('')
    setMailNotice('')
    const releaseAllHeld = !(participantTicketIds && participantTicketIds.length > 0)
    try {
      const body = releaseAllHeld
        ? { release_all_held: true, ...(limit ? { limit } : {}) }
        : { participant_ticket_ids: participantTicketIds }
      const response = await apiClient.post(
        `/organizer/events/${eventId}/roster_mail/release`,
        body,
        request.config
      )
      if (!mountedRef.current || !request.current()) return
      const released = response.data?.released_count ?? 0
      const alreadyReleased = response.data?.already_released_count ?? 0
      const rejected = response.data?.rejected_count ?? 0
      const releaseNotice = released > 0
        ? `Released ${released} confirmation email${released === 1 ? '' : 's'} into the paced delivery queue.`
        : alreadyReleased > 0
          ? 'Selected participant confirmation was already released; no duplicate email was created.'
          : 'No eligible held confirmations were released.'
      setMailNotice(
        rejected > 0
          ? `${releaseNotice} ${rejected} participant${rejected === 1 ? ' was' : 's were'} no longer eligible and stayed held.`
          : releaseNotice
      )
      await loadMailStatus(mailPageRef.current)
    } catch (error) {
      if (!mountedRef.current || !request.current()) return
      // A lost response, timeout, or server error leaves the outcome unknown:
      // the server may have committed a batch, and resending release_all_held
      // would release the NEXT held batch. Reload status before allowing more.
      if (releaseAllHeld && (!error.response || error.response.status >= 500)) {
        setReleaseOutcomeUnknown(true)
        const refreshed = await loadMailStatus(mailPageRef.current)
        if (!mountedRef.current || !request.current()) return
        setMailError(refreshed
          ? "We couldn't confirm whether the last release ran, so some confirmations may already be queued. Mail status was refreshed; check the held count before releasing again."
          : "We couldn't confirm whether the last release ran, so some confirmations may already be queued. Refresh mail status before releasing again.")
        return
      }
      setMailError(errorMessage(error, 'Could not release roster confirmation mail.'))
    } finally {
      if (mountedRef.current) setReleasingMail(false)
      request.release()
    }
  }

  const handleStartCorrection = item => {
    // Switching drafts mid-save would let the save's completion discard the new draft.
    if (submittingCorrection) return
    setCorrectingTicketId(item.id)
    setCorrectionEmail(item.recipient_email || '')
    setCorrectionReason('')
    setMailError('')
    setMailNotice('')
  }

  const handleCancelCorrection = () => {
    if (submittingCorrection) return
    setCorrectingTicketId(null)
    setCorrectionEmail('')
    setCorrectionReason('')
  }

  const handleSubmitCorrection = async (e, item) => {
    e.preventDefault()
    if (!mailReleaseEnabled || !canIssue || submittingCorrection || !current()) return
    const trimmedEmail = correctionEmail.trim()
    if (!trimmedEmail) return
    const request = beginRequest()
    if (!request) return
    setSubmittingCorrection(true)
    setMailError('')
    setMailNotice('')
    try {
      const response = await apiClient.post(
        `/organizer/events/${eventId}/roster_mail/correct_recipient`,
        {
          participant_ticket_id: item.id,
          new_email: trimmedEmail,
          // Only request rotation explicitly; when omitted the server still
          // rotates if any earlier delivery exposed the current credentials.
          rotate_credentials: item.requires_credential_rotation_on_correct ? true : undefined,
          reason: correctionReason.trim() || undefined,
        },
        request.config
      )
      if (!mountedRef.current || !request.current()) return
      setCorrectingTicketId(null)
      setCorrectionEmail('')
      setCorrectionReason('')
      const data = response.data || {}
      // A privacy-suppressed replacement has an ID but no scheduled send.
      const replacementQueued = Boolean(data.replacement_delivery_id && data.scheduled_at)
      const replacementSuppressed = Boolean(data.replacement_delivery_id && !data.scheduled_at)
      const suppressedNote = 'The replacement confirmation was not sent because the new address is suppressed.'
      setMailNotice(
        data.credentials_rotated
          ? replacementQueued
            ? 'Recipient updated, previous ticket links and QR codes rotated, and replacement confirmation queued.'
            : replacementSuppressed
              ? `Recipient updated and previous ticket links and QR codes rotated. ${suppressedNote}`
              : 'Recipient updated and previous ticket links and QR codes rotated.'
          : replacementSuppressed
            ? `Recipient updated${data.previous_delivery_id ? ' and previous unsent email cancelled' : ''}. ${suppressedNote}`
            : data.previous_delivery_id && replacementQueued
              ? 'Recipient updated, previous unsent email cancelled, and replacement confirmation queued.'
              : data.previous_delivery_id
                ? 'Recipient updated and previous unsent email cancelled.'
                : replacementQueued
                  ? 'Recipient updated and replacement confirmation queued.'
                  : 'Recipient email updated. Confirmation remains held until released.'
      )
      await loadMailStatus(mailPageRef.current)
    } catch (error) {
      if (!mountedRef.current || !request.current()) return
      setMailError(errorMessage(error, 'Could not correct recipient email.'))
    } finally {
      if (mountedRef.current) setSubmittingCorrection(false)
      request.release()
    }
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
  const heldMailCount = mailStatus?.counts?.held ?? 0
  const mailReleaseBatchLimit = mailStatus?.quota?.max_batch_size ?? 100
  const nextReleaseBatchCount = Math.min(heldMailCount, mailReleaseBatchLimit)
  const hasHeadroomForNextBatch = mailStatus?.quota
    ? (mailStatus.quota.sufficient_headroom_for_next_batch !== false &&
      mailStatus.quota.headroom_status !== 'exhausted' &&
      mailStatus.quota.headroom_status !== 'insufficient')
    : true
  const hasHeadroomForSingle = mailStatus?.quota
    ? (mailStatus.quota.sufficient_headroom_for_single !== false &&
      mailStatus.quota.headroom_status !== 'exhausted')
    : true
  const mailPagination = mailStatus?.pagination || {
    page: mailPage,
    per_page: 50,
    total_count: (mailStatus?.participant_tickets || []).length,
    total_pages: 1,
  }
  const batchReleaseDisabled =
    releasingMail ||
    loadingMailStatus ||
    releaseOutcomeUnknown ||
    mailStatus?.event_mail_expired ||
    nextReleaseBatchCount === 0 ||
    !hasHeadroomForNextBatch
  const headroomLabel = !mailStatus?.quota
    ? 'Available'
    : mailStatus.quota.headroom_status === 'exhausted'
      ? 'Exhausted'
      : !hasHeadroomForNextBatch
        ? 'Insufficient for next batch'
        : mailStatus.quota.headroom_status === 'low'
          ? 'Available for next batch (limited for full backlog)'
          : 'Available'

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

        {/* Standalone Commit Run Banner when no active preview is loaded */}
        {!preview && commitRun && issuanceEnabled && canIssue && (
          <div className="rounded-xl border border-neutral-200 bg-white p-5">
            <div role="status" className="flex flex-wrap items-center justify-between gap-3 rounded-lg border border-sky-200 bg-sky-50 p-3 text-xs text-sky-950">
              <div>
                <span className="font-semibold">Commit run #{commitRun.id}:</span>{' '}
                <span className="uppercase">{commitRun.status}</span> · Issued {commitRun.issued_count} / {commitRun.total_eligible_rows}
                {commitRun.already_issued_count > 0 ? ` · Already issued ${commitRun.already_issued_count}` : ''}
                {commitRun.no_email_count > 0 ? ` · No email ${commitRun.no_email_count}` : ''}
                {commitRun.pause_reason && ['paused_stock', 'paused_operator'].includes(commitRun.status)
                  ? ` · ${commitRun.pause_reason}`
                  : ''}
                {commitRun.failure_message && ['failed', 'cancelled', 'expired'].includes(commitRun.status)
                  ? ` · ${commitRun.failure_message}`
                  : ''}
              </div>
              <div className="flex gap-2">
                {['queued', 'running'].includes(commitRun.status) && (
                  <button
                    type="button"
                    disabled={controllingRun}
                    onClick={() => handleToggleRunState('pause')}
                    className="inline-flex items-center gap-1 rounded border border-sky-300 bg-white px-2.5 py-1 font-medium text-sky-900 hover:bg-sky-100 disabled:opacity-50"
                  >
                    <Pause className="h-3 w-3" />
                    Pause run
                  </button>
                )}
                {['paused_stock', 'paused_operator'].includes(commitRun.status) && (
                  <>
                    <button
                      type="button"
                      disabled={controllingRun}
                      onClick={() => handleToggleRunState('resume')}
                      className="inline-flex items-center gap-1 rounded border border-sky-300 bg-white px-2.5 py-1 font-medium text-sky-900 hover:bg-sky-100 disabled:opacity-50"
                    >
                      <Play className="h-3 w-3" />
                      Resume run
                    </button>
                    <button
                      type="button"
                      disabled={controllingRun}
                      onClick={() => handleToggleRunState('cancel')}
                      className="inline-flex items-center gap-1 rounded border border-rose-300 bg-white px-2.5 py-1 font-medium text-rose-800 hover:bg-rose-50 disabled:opacity-50"
                    >
                      <Trash2 className="h-3 w-3" />
                      Cancel run
                    </button>
                  </>
                )}
              </div>
            </div>
          </div>
        )}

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
              <div className="flex flex-wrap gap-2">
                {issuanceEnabled && canIssue && preview.counts.ready > 0 && (
                  <button
                    type="button"
                    disabled={committing || discarding || previewRefreshRequired || hasActiveCommitRun}
                    onClick={handleCommitPreview}
                    className="inline-flex items-center gap-1.5 rounded-lg bg-emerald-700 px-3 py-1.5 text-xs font-medium text-white hover:bg-emerald-800 disabled:opacity-50"
                  >
                    {committing ? <Loader2 className="h-3.5 w-3.5 animate-spin" /> : <Play className="h-3.5 w-3.5" />}
                    Commit ready rows ({preview.counts.ready})
                  </button>
                )}
                {resolvableInView.length > 0 && (
                  <>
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
                  </>
                )}
              </div>
            </div>

            {commitRun && (
              <div role="status" className="flex flex-wrap items-center justify-between gap-3 rounded-lg border border-sky-200 bg-sky-50 p-3 text-xs text-sky-950">
                <div>
                  <span className="font-semibold">Commit run #{commitRun.id}:</span>{' '}
                  <span className="uppercase">{commitRun.status}</span> · Issued {commitRun.issued_count} / {commitRun.total_eligible_rows}
                  {commitRun.already_issued_count > 0 ? ` · Already issued ${commitRun.already_issued_count}` : ''}
                  {commitRun.no_email_count > 0 ? ` · No email ${commitRun.no_email_count}` : ''}
                  {commitRun.pause_reason && ['paused_stock', 'paused_operator'].includes(commitRun.status)
                    ? ` · ${commitRun.pause_reason}`
                    : ''}
                  {commitRun.failure_message && ['failed', 'cancelled', 'expired'].includes(commitRun.status)
                    ? ` · ${commitRun.failure_message}`
                    : ''}
                </div>
                <div className="flex gap-2">
                  {['queued', 'running'].includes(commitRun.status) && (
                    <button
                      type="button"
                      disabled={controllingRun}
                      onClick={() => handleToggleRunState('pause')}
                      className="inline-flex items-center gap-1 rounded border border-sky-300 bg-white px-2.5 py-1 font-medium text-sky-900 hover:bg-sky-100 disabled:opacity-50"
                    >
                      <Pause className="h-3 w-3" />
                      Pause run
                    </button>
                  )}
                  {['paused_stock', 'paused_operator'].includes(commitRun.status) && (
                    <>
                      <button
                        type="button"
                        disabled={controllingRun}
                        onClick={() => handleToggleRunState('resume')}
                        className="inline-flex items-center gap-1 rounded border border-sky-300 bg-white px-2.5 py-1 font-medium text-sky-900 hover:bg-sky-100 disabled:opacity-50"
                      >
                        <Play className="h-3 w-3" />
                        Resume run
                      </button>
                      <button
                        type="button"
                        disabled={controllingRun}
                        onClick={() => handleToggleRunState('cancel')}
                        className="inline-flex items-center gap-1 rounded border border-rose-300 bg-white px-2.5 py-1 font-medium text-rose-800 hover:bg-rose-50 disabled:opacity-50"
                      >
                        <Trash2 className="h-3 w-3" />
                        Cancel run
                      </button>
                    </>
                  )}
                </div>
              </div>
            )}

            <div className="grid grid-cols-2 gap-3 sm:grid-cols-7">
              {[
                { key: 'ready', label: 'Ready', value: preview.counts.ready },
                { key: 'repeated', label: 'Repeated', value: preview.counts.repeated },
                { key: 'already_issued', label: 'Already issued', value: preview.counts.already_issued ?? 0 },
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
                {['all', 'ready', 'repeated', 'already_issued', 'excluded', 'review', 'invalid'].map(tab => (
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
                    {tab === 'all' ? `All (${preview.counts.total})` : tab === 'already_issued' ? 'Already issued' : tab}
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

        {/* Door Lookup & Unlisted Participant Manual Add (G5) */}
        {issuanceEnabled && canIssue && (
          <div className="rounded-xl border border-neutral-200 bg-white p-5 space-y-5">
            <div>
              <h2 className="text-base font-semibold text-neutral-950">3. Door lookup & unlisted participant add</h2>
              <p className="mt-1 text-sm text-neutral-600">
                Search issued participants or issue one complimentary ticket for an unlisted athlete from the dedicated late/walk-up hold.
              </p>
            </div>

            <form onSubmit={handleSearchParticipants} className="flex flex-wrap gap-2">
              <label htmlFor="roster-participant-search" className="sr-only">Search issued participants</label>
              <input
                id="roster-participant-search"
                type="search"
                value={participantQuery}
                onChange={e => setParticipantQuery(e.target.value)}
                placeholder="Search participant name, academy, or division…"
                className="flex-1 min-w-[220px] rounded-lg border border-neutral-300 bg-white px-3 py-2 text-sm text-neutral-900"
              />
              <button
                type="submit"
                disabled={searchingParticipants}
                className="inline-flex items-center gap-1.5 rounded-lg border border-neutral-300 bg-white px-3.5 py-2 text-sm font-medium text-neutral-800 hover:bg-neutral-50 disabled:opacity-50"
              >
                {searchingParticipants ? <Loader2 className="h-4 w-4 animate-spin" /> : <Search className="h-4 w-4" />}
                Lookup participant
              </button>
            </form>

            {participantSearchDone && (
              <div className="rounded-lg border border-neutral-200 bg-neutral-50 p-3 text-xs">
                {participantResults.length === 0 ? (
                  <p className="text-neutral-600">No issued participants matched this lookup. Use the manual-add form below if eligible.</p>
                ) : (
                  <ul className="divide-y divide-neutral-200">
                    {participantResults.map(p => (
                      <li key={p.id} className="py-1.5 flex flex-wrap items-center justify-between gap-2">
                        <span className="font-medium text-neutral-900">
                          {p.display_name}
                          {p.academy ? ` · ${p.academy}` : ''}
                          {p.division ? ` · ${p.division}` : ''}
                        </span>
                        <span className="text-neutral-600">
                          {p.issuance_status} · {p.email_delivery_intent === 'no_email' ? 'No email' : 'Held confirmation'}
                          {p.active_order_reference ? ` · ${p.active_order_reference}` : ''}
                          {p.admitted_at ? ' · Admitted' : ''}
                        </span>
                      </li>
                    ))}
                  </ul>
                )}
              </div>
            )}

            {manualError && (
              <div role="alert" className="flex items-start gap-2 rounded-lg border border-rose-200 bg-rose-50 p-3 text-sm text-rose-800">
                <AlertCircle className="mt-0.5 h-4 w-4 shrink-0" />
                <span>{manualError}</span>
              </div>
            )}

            {manualResult && (
              <div role="status" className="flex items-start gap-2 rounded-lg border border-emerald-200 bg-emerald-50 p-3 text-sm text-emerald-900">
                <CheckCircle2 className="mt-0.5 h-4 w-4 shrink-0" />
                <span>
                  {manualResult.outcome === 'already_issued'
                    ? `Already issued for ${manualResult.participant?.display_name || 'this participant'} (${manualResult.order?.reference || 'existing ticket'}). No new ticket was drawn.`
                    : `Issued complimentary ticket for ${manualResult.participant?.display_name || 'participant'} (${manualResult.order?.reference || 'order created'}) · ${manualResult.participant?.email_delivery_intent === 'no_email' ? 'No email' : 'Confirmation held'}.`}
                </span>
              </div>
            )}

            <form onSubmit={handleSubmitManualIssue} className="space-y-4 border-t border-neutral-200 pt-4">
              <div className="grid gap-4 sm:grid-cols-2 lg:grid-cols-3">
                <div>
                  <label htmlFor="manual-channel" className="block text-xs font-medium text-neutral-700">Issuance channel</label>
                  <select
                    id="manual-channel"
                    value={manualForm.channel}
                    onChange={e => handleManualFieldChange('channel', e.target.value)}
                    className="mt-1 block w-full rounded-lg border border-neutral-300 bg-white px-2.5 py-2 text-sm"
                  >
                    <option value="door">Door / walk-up add</option>
                    <option value="pre_event">Pre-event manual add</option>
                  </select>
                </div>

                <div>
                  <label htmlFor="manual-display-name" className="block text-xs font-medium text-neutral-700">Participant full name (required)</label>
                  <input
                    id="manual-display-name"
                    type="text"
                    required
                    value={manualForm.display_name}
                    onChange={e => handleManualFieldChange('display_name', e.target.value)}
                    className="mt-1 block w-full rounded-lg border border-neutral-300 bg-white px-2.5 py-2 text-sm"
                  />
                </div>

                <div>
                  <label htmlFor="manual-email" className="block text-xs font-medium text-neutral-700">Participant contact email</label>
                  <input
                    id="manual-email"
                    type="email"
                    disabled={manualForm.issue_without_email}
                    value={manualForm.email}
                    onChange={e => handleManualFieldChange('email', e.target.value)}
                    placeholder={manualForm.issue_without_email ? 'Issuing without email' : 'name@example.com'}
                    className="mt-1 block w-full rounded-lg border border-neutral-300 bg-white px-2.5 py-2 text-sm disabled:bg-neutral-100"
                  />
                </div>

                <div>
                  <label htmlFor="manual-member-id" className="block text-xs font-medium text-neutral-700">ASJJF Member ID (optional)</label>
                  <input
                    id="manual-member-id"
                    type="text"
                    value={manualForm.member_id}
                    onChange={e => handleManualFieldChange('member_id', e.target.value)}
                    className="mt-1 block w-full rounded-lg border border-neutral-300 bg-white px-2.5 py-2 text-sm"
                  />
                </div>

                <div>
                  <label htmlFor="manual-source-scope" className="block text-xs font-medium text-neutral-700">Registration # source (optional)</label>
                  <select
                    id="manual-source-scope"
                    value={manualForm.source_scope}
                    onChange={e => handleManualFieldChange('source_scope', e.target.value)}
                    className="mt-1 block w-full rounded-lg border border-neutral-300 bg-white px-2.5 py-2 text-sm"
                  >
                    <option value="">None</option>
                    <option value="gi">Gi</option>
                    <option value="no_gi">No-Gi</option>
                  </select>
                </div>

                <div>
                  <label htmlFor="manual-reg-num" className="block text-xs font-medium text-neutral-700">Registration # (optional)</label>
                  <input
                    id="manual-reg-num"
                    type="text"
                    value={manualForm.registration_number}
                    onChange={e => handleManualFieldChange('registration_number', e.target.value)}
                    className="mt-1 block w-full rounded-lg border border-neutral-300 bg-white px-2.5 py-2 text-sm"
                  />
                </div>

                <div>
                  <label htmlFor="manual-academy" className="block text-xs font-medium text-neutral-700">Academy (optional)</label>
                  <input
                    id="manual-academy"
                    type="text"
                    value={manualForm.academy}
                    onChange={e => handleManualFieldChange('academy', e.target.value)}
                    className="mt-1 block w-full rounded-lg border border-neutral-300 bg-white px-2.5 py-2 text-sm"
                  />
                </div>

                <div>
                  <label htmlFor="manual-division" className="block text-xs font-medium text-neutral-700">Division (optional)</label>
                  <input
                    id="manual-division"
                    type="text"
                    value={manualForm.division}
                    onChange={e => handleManualFieldChange('division', e.target.value)}
                    className="mt-1 block w-full rounded-lg border border-neutral-300 bg-white px-2.5 py-2 text-sm"
                  />
                </div>
              </div>

              <div className="flex flex-wrap items-center justify-between gap-3">
                <label className="inline-flex items-center gap-2 text-sm text-neutral-800">
                  <input
                    type="checkbox"
                    checked={manualForm.issue_without_email}
                    onChange={e => handleManualFieldChange('issue_without_email', e.target.checked)}
                  />
                  <span>Issue without email (door admission only; no email will ever be sent)</span>
                </label>

                <button
                  type="submit"
                  disabled={manualSubmitting || !manualForm.display_name.trim() || (!manualForm.issue_without_email && !manualForm.email.trim())}
                  className="inline-flex items-center gap-1.5 rounded-lg bg-neutral-900 px-4 py-2 text-sm font-medium text-white hover:bg-neutral-800 disabled:opacity-50"
                >
                  {manualSubmitting ? <Loader2 className="h-4 w-4 animate-spin" /> : <UserPlus className="h-4 w-4" />}
                  Issue manual participant ticket
                </button>
              </div>
            </form>
          </div>
        )}

        {/* Paced Roster Confirmation Mail Release & Delivery Status (a1.03, flag-gated) */}
        {mailReleaseEnabled && canIssue && (
          <div className="rounded-xl border border-neutral-200 bg-white p-5 space-y-4">
            <div className="flex flex-wrap items-start justify-between gap-3">
              <div>
                <h2 className="text-base font-semibold text-neutral-950 flex items-center gap-2">
                  <Mail className="h-4 w-4 text-neutral-700" />
                  4. Paced roster confirmation mail
                </h2>
                <p className="mt-1 text-sm text-neutral-600">
                  Send held participant confirmation emails in paced batches, or keep tickets held for door check-in. Participants without an email keep their named door ticket and never receive email.
                </p>
              </div>
              <div className="flex flex-wrap gap-2">
                <button
                  type="button"
                  onClick={() => loadMailStatus(mailPageRef.current)}
                  disabled={loadingMailStatus || releasingMail}
                  className="inline-flex items-center gap-1.5 rounded-lg border border-neutral-300 bg-white px-3 py-1.5 text-xs font-medium text-neutral-800 hover:bg-neutral-50 disabled:opacity-50"
                >
                  {loadingMailStatus ? <Loader2 className="h-3.5 w-3.5 animate-spin" /> : <RefreshCw className="h-3.5 w-3.5" />}
                  Refresh mail status
                </button>
                <button
                  type="button"
                  onClick={() => setConfirmingBatchRelease(true)}
                  disabled={batchReleaseDisabled}
                  className="inline-flex items-center gap-1.5 rounded-lg bg-neutral-900 px-3.5 py-1.5 text-xs font-medium text-white hover:bg-neutral-800 disabled:opacity-50"
                >
                  {releasingMail ? <Loader2 className="h-3.5 w-3.5 animate-spin" /> : <Send className="h-3.5 w-3.5" />}
                  Release next {nextReleaseBatchCount} confirmation{nextReleaseBatchCount === 1 ? '' : 's'}
                </button>
              </div>
            </div>

            {confirmingBatchRelease && !batchReleaseDisabled && (
              <div role="region" aria-label="Confirm confirmation email release" className="rounded-lg border border-amber-300 bg-amber-50 p-3.5 text-sm text-amber-950 space-y-2.5">
                <p className="font-medium">
                  Send {nextReleaseBatchCount} participant confirmation email{nextReleaseBatchCount === 1 ? '' : 's'} now?
                </p>
                <p className="text-xs text-amber-900">
                  Emails will be sent one by one with at least {mailStatus?.quota?.min_spacing_seconds ?? 1}s between sends.
                  {heldMailCount > nextReleaseBatchCount
                    ? ` ${heldMailCount - nextReleaseBatchCount} additional held confirmation${heldMailCount - nextReleaseBatchCount === 1 ? '' : 's'} will stay held for a later batch.`
                    : ''}
                </p>
                <div className="flex flex-wrap gap-2">
                  <button
                    type="button"
                    disabled={releasingMail}
                    onClick={() => handleReleaseMail(null, { limit: nextReleaseBatchCount })}
                    className="inline-flex items-center gap-1.5 rounded-lg bg-neutral-900 px-3 py-1.5 text-xs font-medium text-white hover:bg-neutral-800 disabled:opacity-50"
                  >
                    {releasingMail ? <Loader2 className="h-3.5 w-3.5 animate-spin" /> : <Send className="h-3.5 w-3.5" />}
                    Confirm release ({nextReleaseBatchCount})
                  </button>
                  <button
                    type="button"
                    disabled={releasingMail}
                    onClick={() => setConfirmingBatchRelease(false)}
                    className="rounded-lg border border-neutral-300 bg-white px-3 py-1.5 text-xs font-medium text-neutral-700 hover:bg-neutral-50"
                  >
                    Cancel
                  </button>
                </div>
              </div>
            )}

            {mailStatus && !mailStatus.event_mail_expired && nextReleaseBatchCount > 0 && !hasHeadroomForNextBatch && (
              <div role="alert" className="flex items-start gap-2 rounded-lg border border-amber-200 bg-amber-50 p-3 text-xs text-amber-900">
                <ShieldAlert className="mt-0.5 h-4 w-4 shrink-0" />
                <span>
                  Daily email headroom is currently insufficient for the next batch of {nextReleaseBatchCount} confirmation email{nextReleaseBatchCount === 1 ? '' : 's'}. Batch release is disabled until sending headroom recovers.
                </span>
              </div>
            )}

            {mailStatus?.event_mail_expired && (
              <div role="status" className="flex items-start gap-2 rounded-lg border border-amber-200 bg-amber-50 p-3 text-xs text-amber-900">
                <ShieldAlert className="mt-0.5 h-4 w-4 shrink-0" />
                <span>Event has ended; confirmation mail release eligibility is closed.</span>
              </div>
            )}

            {mailError && (
              <div role="alert" className="flex items-start gap-2 rounded-lg border border-rose-200 bg-rose-50 p-3 text-sm text-rose-800">
                <AlertCircle className="mt-0.5 h-4 w-4 shrink-0" />
                <span>{mailError}</span>
              </div>
            )}

            {mailNotice && (
              <div role="status" className="flex items-start gap-2 rounded-lg border border-emerald-200 bg-emerald-50 p-3 text-sm text-emerald-900">
                <CheckCircle2 className="mt-0.5 h-4 w-4 shrink-0" />
                <span>{mailNotice}</span>
              </div>
            )}

            {mailStatus && (
              <>
                <div className="grid grid-cols-2 gap-3 sm:grid-cols-6">
                  {[
                    { key: 'held', label: 'Held', value: mailStatus.counts?.held ?? 0 },
                    { key: 'released', label: 'Released', value: mailStatus.counts?.released ?? 0 },
                    { key: 'no_email', label: 'No email (door)', value: mailStatus.counts?.no_email ?? 0 },
                    { key: 'queued', label: 'Queued', value: mailStatus.counts?.deliveries?.queued ?? 0 },
                    {
                      key: 'delivered',
                      label: 'Sent / delivered',
                      value: (mailStatus.counts?.deliveries?.sent ?? 0) + (mailStatus.counts?.deliveries?.delivered ?? 0),
                    },
                    {
                      key: 'attention',
                      label: 'Failed / unknown',
                      value:
                        (mailStatus.counts?.deliveries?.failed ?? 0) +
                        (mailStatus.counts?.deliveries?.bounced ?? 0) +
                        (mailStatus.counts?.deliveries?.suppressed ?? 0) +
                        (mailStatus.counts?.deliveries?.unknown ?? 0),
                    },
                  ].map(card => (
                    <div key={card.key} className="rounded-lg border border-neutral-200 bg-neutral-50 p-3">
                      <div className="text-xs text-neutral-600">{card.label}</div>
                      <div className="mt-0.5 text-lg font-semibold text-neutral-950">{card.value}</div>
                    </div>
                  ))}
                </div>

                {mailStatus.quota && (
                  <p className="text-xs text-neutral-600">
                    Pacing: at least {mailStatus.quota.min_spacing_seconds}s between confirmation emails ·{' '}
                    Your organization (last 24h): {mailStatus.quota.organization_sent_or_queued_last_24h ?? 0} sent or queued ·{' '}
                    Daily sending headroom: {headroomLabel}.
                  </p>
                )}

                <div className="overflow-x-auto rounded-lg border border-neutral-200">
                  <table className="min-w-full divide-y divide-neutral-200 text-sm">
                    <thead className="bg-neutral-50 text-left text-xs font-medium text-neutral-600">
                      <tr>
                        <th className="px-3 py-2">Participant</th>
                        <th className="px-3 py-2">Order</th>
                        <th className="px-3 py-2">Recipient</th>
                        <th className="px-3 py-2">Confirmation</th>
                        <th className="px-3 py-2">Delivery</th>
                        <th className="px-3 py-2">Actions</th>
                      </tr>
                    </thead>
                    <tbody className="divide-y divide-neutral-100 bg-white">
                      {(mailStatus.participant_tickets || []).map(item => (
                        <tr key={item.id}>
                          <td className="px-3 py-2 font-medium text-neutral-900">{item.display_name || 'Erased participant'}</td>
                          <td className="px-3 py-2 font-mono text-xs text-neutral-600">{item.order_reference || `#${item.order_id}`}</td>
                          <td className="px-3 py-2 text-neutral-700">
                            {item.recipient_email || (item.confirmation_state === 'no_email' ? 'No email (door only)' : '—')}
                          </td>
                          <td className="px-3 py-2 text-xs text-neutral-700 capitalize">{item.confirmation_state.replace('_', ' ')}</td>
                          <td className="px-3 py-2 text-xs text-neutral-700">
                            {item.active_delivery ? (
                              <span>
                                {item.active_delivery.status}
                                {item.active_delivery.provider_outcome_unknown ? ' (unknown)' : ''}
                              </span>
                            ) : (
                              '—'
                            )}
                          </td>
                          <td className="px-3 py-2">
                            <div className="flex flex-wrap items-center gap-2">
                              {item.can_release && (
                                <button
                                  type="button"
                                  disabled={releasingMail || !hasHeadroomForSingle}
                                  onClick={() => handleReleaseMail([item.id])}
                                  className="inline-flex items-center gap-1 rounded border border-neutral-300 bg-white px-2 py-1 text-xs font-medium text-neutral-800 hover:bg-neutral-50 disabled:opacity-50"
                                >
                                  <Send className="h-3 w-3" />
                                  Release
                                </button>
                              )}
                              {item.can_correct && correctingTicketId !== item.id && (
                                <button
                                  type="button"
                                  disabled={submittingCorrection}
                                  onClick={() => handleStartCorrection(item)}
                                  className="inline-flex items-center gap-1 rounded border border-neutral-300 bg-white px-2 py-1 text-xs font-medium text-neutral-800 hover:bg-neutral-50 disabled:opacity-50"
                                >
                                  <Pencil className="h-3 w-3" />
                                  Correct email
                                </button>
                              )}
                            </div>
                            {correctingTicketId === item.id && (
                              <form onSubmit={e => handleSubmitCorrection(e, item)} className="mt-2 space-y-2 rounded-lg border border-neutral-200 bg-neutral-50 p-2.5">
                                <label htmlFor={`correct-email-${item.id}`} className="block text-xs font-medium text-neutral-700">
                                  Corrected recipient email
                                </label>
                                <input
                                  id={`correct-email-${item.id}`}
                                  type="email"
                                  required
                                  value={correctionEmail}
                                  onChange={e => setCorrectionEmail(e.target.value)}
                                  className="block w-full rounded border border-neutral-300 bg-white px-2 py-1 text-xs"
                                />
                                <input
                                  type="text"
                                  value={correctionReason}
                                  onChange={e => setCorrectionReason(e.target.value)}
                                  placeholder="Reason (optional)"
                                  aria-label="Correction reason"
                                  className="block w-full rounded border border-neutral-300 bg-white px-2 py-1 text-xs"
                                />
                                {item.requires_credential_rotation_on_correct && (
                                  <p className="text-xs text-amber-800">
                                    The previous email was already sent; saving will rotate the old ticket QR code and guest order link.
                                  </p>
                                )}
                                <div className="flex gap-2">
                                  <button
                                    type="submit"
                                    disabled={submittingCorrection || !correctionEmail.trim()}
                                    className="rounded bg-neutral-900 px-2.5 py-1 text-xs font-medium text-white hover:bg-neutral-800 disabled:opacity-50"
                                  >
                                    {submittingCorrection ? 'Saving…' : 'Save recipient'}
                                  </button>
                                  <button
                                    type="button"
                                    disabled={submittingCorrection}
                                    onClick={handleCancelCorrection}
                                    className="rounded border border-neutral-300 bg-white px-2.5 py-1 text-xs font-medium text-neutral-700 hover:bg-neutral-50 disabled:opacity-50"
                                  >
                                    Cancel
                                  </button>
                                </div>
                              </form>
                            )}
                          </td>
                        </tr>
                      ))}
                      {(mailStatus.participant_tickets || []).length === 0 && (
                        <tr>
                          <td colSpan={6} className="px-3 py-5 text-center text-xs text-neutral-500">
                            No issued participant tickets found for this event yet.
                          </td>
                        </tr>
                      )}
                    </tbody>
                  </table>
                </div>

                {mailPagination.total_pages > 1 && (
                  <nav aria-label="Roster confirmation mail pagination" className="flex items-center justify-between text-xs text-neutral-600">
                    <span>
                      Page {mailPagination.page} of {mailPagination.total_pages} · {mailPagination.total_count} total
                    </span>
                    <div className="flex gap-2">
                      <button
                        type="button"
                        disabled={mailPage <= 1 || loadingMailStatus || releasingMail}
                        onClick={() => handleMailPageChange(mailPage - 1)}
                        className="rounded border border-neutral-300 bg-white px-2.5 py-1 font-medium text-neutral-700 hover:bg-neutral-50 disabled:opacity-50"
                      >
                        Previous
                      </button>
                      <button
                        type="button"
                        disabled={mailPage >= mailPagination.total_pages || loadingMailStatus || releasingMail}
                        onClick={() => handleMailPageChange(mailPage + 1)}
                        className="rounded border border-neutral-300 bg-white px-2.5 py-1 font-medium text-neutral-700 hover:bg-neutral-50 disabled:opacity-50"
                      >
                        Next
                      </button>
                    </div>
                  </nav>
                )}
              </>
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
