import CloneWarnings from '../../components/CloneWarnings'
import { validEventCapacity } from '../../utils/eventCapacity'
import EventWorkspace from '../../components/EventWorkspace'
import { Loader2 } from 'lucide-react'
import { useState, useEffect, useCallback, useRef } from 'react'
import { useParams, Link, useNavigate, useLocation } from 'react-router-dom'
import { AlertTriangle, Clock3, Trash2, XCircle, CheckCircle2, Eye, Copy, RefreshCw, PauseCircle, Archive, Link2 } from 'lucide-react'
import EventAccessNotice from '../../components/EventAccessNotice'
import apiClient from '../../api/client'
import PageDesignEditor, { DescriptionToolbar } from '../../components/PageDesignEditor'
import InventoryHolds from '../../components/InventoryHolds'
import TicketTypeCRUD from '../../components/TicketTypeCRUD'
import FeePolicyPanel from '../../components/FeePolicyPanel'
import ReEntrySettings from '../../components/admissions/ReEntrySettings'
import SalesLocationsSettings from '../../components/boxOffice/SalesLocationsSettings'
import { normalizeLocationEntries } from '../../utils/cashTender'
import useEventCategories from '../../hooks/useEventCategories'
import Dialog from '../../components/Dialog'
import CancellationRefundProgress from '../../components/CancellationRefundProgress'
import FormErrorSummary from '../../components/FormErrorSummary'
import MapLocationField from '../../components/MapLocationField'
import { blocksPublishing, organizerChecklist } from '../../utils/organizerChecklist'
import VerificationNotice from '../../components/VerificationNotice'
import useLaunchCapabilities from '../../hooks/useLaunchCapabilities'
import { compareLocalDateTimes, formatEventDate, toEventLocalInput } from '../../utils/eventTime'
import { eventLinkFormatError, eventLinkUrl, normalizeEventLinkInput } from '../../utils/eventLink'
import { useOrganizerIdentity, useOrganizerPageVisit, useOrganizerRequests } from '../../hooks/useOrganizerContext'
import { useTranslation } from 'react-i18next'

const AGE_RESTRICTIONS = [
  { value: 'all_ages', label: 'All ages' },
  { value: 'eighteen_plus', label: '18+' },
  { value: 'twenty_one_plus', label: '21+' }
]

const eventForm = e => ({
  title: e.title || '',
  slug: e.slug || '',
  short_description: e.short_description || '',
  description: e.description || '',
  category: e.category || 'other',
  age_restriction: e.age_restriction || 'all_ages',
  venue_name: e.venue_name || '',
  venue_address: e.venue_address || '',
  venue_city: e.venue_city || '',
  latitude: e.latitude != null ? Number(e.latitude) : null,
  longitude: e.longitude != null ? Number(e.longitude) : null,
  getting_there_notes: e.getting_there_notes || '',
  starts_at: toEventLocalInput(e.starts_at, e.timezone),
  ends_at: toEventLocalInput(e.ends_at, e.timezone),
  doors_open_at: toEventLocalInput(e.doors_open_at, e.timezone),
  max_capacity: e.max_capacity ? String(e.max_capacity) : '',
  cover_image_url: e.cover_image_url || '',
  page_customization: e.page_customization || {},
  recurrence_rule: e.recurrence_rule || '',
  recurrence_end_date: e.recurrence_end_date || '',
  show_attendees: e.show_attendees === true,
  transfers_enabled: e.transfers_enabled === true,
  re_entry_mode: e.re_entry_mode || 'off',
  re_entry_max_count: e.re_entry_max_count != null ? String(e.re_entry_max_count) : '',
  re_entry_cutoff_time: e.re_entry_cutoff_time || '',
  re_entry_cooldown_minutes: e.re_entry_cooldown_minutes != null ? String(e.re_entry_cooldown_minutes) : '',
  box_office_locations: normalizeLocationEntries(e.box_office_locations),
})

function ConfirmModal({ title, message, confirmLabel, confirmClass, onConfirm, onCancel, loading, reason, onReasonChange, requireReason = false, children }) {
  return (
    <Dialog labelledBy="event-confirm-title" onClose={onCancel} busy={loading} className="max-w-md">
        <h3 id="event-confirm-title" className="text-lg font-semibold text-neutral-900 mb-2">{title}</h3>
        <p className="text-sm text-neutral-600 mb-4">{message}</p>
        {requireReason && (
          <div className="mb-4">
            <label htmlFor="lifecycle-reason" className="block text-sm font-medium text-neutral-700 mb-1">Reason <span className="text-red-500">*</span></label>
            <textarea id="lifecycle-reason" value={reason} onChange={event => onReasonChange(event.target.value)} className="input" rows={3} placeholder="Explain this change for attendees and the audit record" />
          </div>
        )}
        {children}
        <div className="flex gap-3 justify-end">
          <button onClick={onCancel} disabled={loading} className="px-4 py-2 text-sm font-medium text-neutral-700 hover:text-neutral-900 disabled:opacity-50">Cancel</button>
          <button onClick={onConfirm} disabled={loading || (requireReason && !reason?.trim())} className={`px-4 py-2 text-sm font-medium rounded-xl text-white ${confirmClass || 'bg-action-danger hover:bg-action-danger-hover'} disabled:opacity-50`}>
            {loading ? 'Processing...' : confirmLabel}
          </button>
        </div>
    </Dialog>
  )
}

function UrgentNoticeCheckbox({ checked, onChange, disabled }) {
  const { t } = useTranslation()
  return <label className="my-3 flex min-h-11 items-center gap-2 text-sm font-medium text-neutral-900">
    <input type="checkbox" checked={checked} onChange={event => onChange(event.target.checked)} disabled={disabled} />
    {t('eventUpdates.urgent')}
  </label>
}

function EditEventSession({ id, identity }) {
  const { state } = useLocation()
  const [recurrenceWarnings, setRecurrenceWarnings] = useState([])
  const { current, beginRequest } = useOrganizerRequests(identity, `/dashboard/events/${id}/edit`)
  const loadGeneration = useRef(0)
  const pendingLoad = useRef(null)
  const inventoryGeneration = useRef(0)
  const eventSaveGeneration = useRef(0)
  const pendingInventoryLoad = useRef(null)
  const [inventoryRefreshing, setInventoryRefreshing] = useState(false)
  const [inventoryError, setInventoryError] = useState(null)
  const navigate = useNavigate()
  const categories = useEventCategories()
  const capabilities = useLaunchCapabilities()
  const [loading, setLoading] = useState(true)
  const [error, setError] = useState(null)
  const [event, setEvent] = useState(null)
  const permissions = event?.permissions || {}
  const [feeChoiceDirty, setFeeChoiceDirty] = useState(false)
  const canManage = permissions.manage_events === true
  const [submitting, setSubmitting] = useState(false)
  const [submitError, setSubmitError] = useState(null)
  const [successMessage, setSuccessMessage] = useState(null)
  const [ageWarning, setAgeWarning] = useState(null)
  const [formErrors, setFormErrors] = useState({})
  const [showPublishConfirm, setShowPublishConfirm] = useState(false)
  const [publishing, setPublishing] = useState(false)

  // Danger zone modals
  const [showDeleteConfirm, setShowDeleteConfirm] = useState(false)
  const [showCompleteConfirm, setShowCompleteConfirm] = useState(false)
  const [showPostponeConfirm, setShowPostponeConfirm] = useState(false)
  const [showArchiveConfirm, setShowArchiveConfirm] = useState(false)
  const [lifecycleReason, setLifecycleReason] = useState('')
  const [dangerLoading, setDangerLoading] = useState(false)
  const [cloning, setCloning] = useState(false)
  const [recurrenceCount, setRecurrenceCount] = useState(4)
  const [generatingRecurrences, setGeneratingRecurrences] = useState(false)
  const [recurrenceChildren, setRecurrenceChildren] = useState([])
  const [changeReason, setChangeReason] = useState('')
  const [urgentEdit, setUrgentEdit] = useState(false)
  const [urgentPostpone, setUrgentPostpone] = useState(false)
  const [organizerProfile, setOrganizerProfile] = useState(null)

  const [form, setForm] = useState({
    title: '',
    slug: '',
    short_description: '',
    description: '',
    category: 'other',
    age_restriction: 'all_ages',
    venue_name: '',
    venue_address: '',
    venue_city: '',
    latitude: null,
    longitude: null,
    getting_there_notes: '',
    starts_at: '',
    ends_at: '',
    doors_open_at: '',
    max_capacity: '',
    cover_image_url: '',
    page_customization: {},
    recurrence_rule: '',
    recurrence_end_date: '',
    show_attendees: false,
    transfers_enabled: false,
    re_entry_mode: 'off',
    re_entry_max_count: '',
    re_entry_cutoff_time: '',
    re_entry_cooldown_minutes: '',
    box_office_locations: [{ name: 'Door', admits_at_door: true }],
  })

  const savedForm = eventForm(event || {})
  const hasUnsavedChanges = Object.keys(form).some(field => {
    const jsonField = field === 'page_customization' || field === 'box_office_locations'
    const value = jsonField ? JSON.stringify(form[field]) : typeof form[field] === 'string' ? form[field].trim() : form[field]
    const savedValue = jsonField ? JSON.stringify(savedForm[field]) : typeof savedForm[field] === 'string' ? savedForm[field].trim() : savedForm[field]
    return value !== savedValue
  })


  const fetchEvent = useCallback(async () => {
    const request = beginRequest()
    if (!request) return
    pendingLoad.current?.controller.abort()
    pendingLoad.current = request
    const generation = ++loadGeneration.current
    const canApply = () => request.current() && generation === loadGeneration.current
    setLoading(true)
    setError(null)
    try {
      const res = await apiClient.get(`/organizer/events/${id}`, request.config)
      if (!canApply()) return false
      const e = res.data
      setEvent(e)
      setForm(eventForm(e))
      return true
    } catch (err) {
      if (!canApply()) return false
      if (err.response?.status === 401) {
        setError('Please sign in to access this page.')
      } else if (err.response?.status === 404) {
        setError('Event not found.')
      } else {
        setError('Failed to load event.')
      }
      return false
    } finally {
      request.release()
      if (canApply()) setLoading(false)
    }
  }, [id, beginRequest])

  // Ticket mutations refresh saved inventory, not the event draft or its
  // schedule baseline. Keep the editor mounted while this request is pending.
  const refreshInventory = useCallback(async () => {
    const request = beginRequest()
    if (!request) return
    pendingInventoryLoad.current?.controller.abort()
    pendingInventoryLoad.current = request
    const generation = ++inventoryGeneration.current
    const savedGeneration = eventSaveGeneration.current
    const canApply = () => request.current() && generation === inventoryGeneration.current
    setInventoryRefreshing(true)
    setInventoryError(null)
    try {
      const res = await apiClient.get(`/organizer/events/${id}`, request.config)
      if (!canApply()) return
      setEvent(saved => ({ ...saved, ticket_types: res.data.ticket_types || [], scanner_questions: res.data.scanner_questions || [],
        inventory_allocations: res.data.inventory_allocations || [],
        // A successful event save owns newer readiness and access metadata.
        // Still apply ticket data without reviving its pre-save checklist.
        ...(savedGeneration === eventSaveGeneration.current ? {
          publish_checklist: res.data.publish_checklist || [],
          permissions: res.data.permissions || saved.permissions,
        } : {}) }))
    } catch {
      if (canApply()) setInventoryError('Ticket changes were saved, but the latest ticket list could not be loaded. Retry to update the list. Your event draft is still here.')
    } finally {
      if (canApply()) setInventoryRefreshing(false)
      request.release()
    }
  }, [id, beginRequest])

  useEffect(() => {
    fetchEvent()
  }, [fetchEvent])

  const updateField = (field, value) => {
    if (!current()) return
    setForm(prev => ({ ...prev, [field]: typeof value === 'function' ? value(prev[field]) : value }))
    if (formErrors[field]) {
      setFormErrors(prev => ({ ...prev, [field]: null }))
    }
    setSuccessMessage(null)
  }

  // The link name is checked against the API (reserved words and links other
  // events use now or used before) shortly after the organizer stops typing.
  const [linkCheck, setLinkCheck] = useState(null)
  const linkSlug = form.slug.trim()
  const linkChanged = Boolean(event) && linkSlug !== (event.slug || '')
  const linkFormatError = linkChanged ? eventLinkFormatError(linkSlug) : null
  useEffect(() => {
    if (!linkChanged || linkFormatError) return undefined
    const request = beginRequest()
    if (!request) return undefined
    const timer = setTimeout(async () => {
      setLinkCheck({ slug: linkSlug, status: 'checking' })
      try {
        const res = await apiClient.get(`/organizer/events/${id}/slug_availability`, { ...request.config, params: { slug: linkSlug } })
        if (request.current()) setLinkCheck({ slug: linkSlug, status: res.data.available ? 'available' : 'taken', message: res.data.message })
      } catch {
        if (request.current()) setLinkCheck({ slug: linkSlug, status: 'unknown' })
      } finally {
        request.release()
      }
    }, 400)
    return () => { clearTimeout(timer); request.controller.abort(); request.release() }
  }, [id, linkSlug, linkChanged, linkFormatError, beginRequest])
  const currentLinkCheck = linkCheck?.slug === linkSlug ? linkCheck : null
  const linkError = formErrors.slug || linkFormatError || (currentLinkCheck?.status === 'taken' ? currentLinkCheck.message : null)

  // Keep seconds in untouched API timestamps instead of rewriting them from
  // minute-precision inputs. Null explicitly clears an edited optional time.
  const scheduleChanges = Object.fromEntries(
    ['starts_at', 'ends_at', 'doors_open_at']
      .filter(field => event && form[field] !== toEventLocalInput(event[field], event.timezone))
      .map(field => [field, form[field] || null]),
  )
  const scheduleChanged = Object.keys(scheduleChanges).length > 0
  // Ticket holders are told about schedule and venue edits to a live event.
  // Adding a first pin or first getting-there notes is not treated as a venue change.
  const hadCoordinates = event?.effective_latitude != null && event?.effective_longitude != null
  const ownPinChanged = (form.latitude ?? null) !== (event?.latitude != null ? Number(event.latitude) : null)
    || (form.longitude ?? null) !== (event?.longitude != null ? Number(event.longitude) : null)
  const hadNotes = Boolean((event?.getting_there_notes || '').trim())
  const notesChanged = form.getting_there_notes.trim() !== (event?.getting_there_notes || '').trim()
  const venueChanged = Boolean(event) && (
    ['venue_name', 'venue_address', 'venue_city']
      .some(field => form[field].trim() !== (event[field] || '').trim())
    || (hadNotes && notesChanged)
    || (hadCoordinates && ownPinChanged)
  )
  const buyerVisibleChange = (scheduleChanged || venueChanged) && ['published', 'postponed'].includes(event?.status)
  const changeReasonLabel = scheduleChanged && venueChanged ? 'Reason for schedule and venue change'
    : scheduleChanged ? 'Reason for schedule change' : 'Reason for venue change'

  const validate = () => {
    const errors = {}
    if (!form.title.trim()) errors.title = 'Title is required'
    if (linkChanged) {
      const linkProblem = linkFormatError || (currentLinkCheck?.status === 'taken' ? currentLinkCheck.message : null)
      if (linkProblem) errors.slug = linkProblem
    }
    if (canManage) {
      if (!form.venue_name.trim()) errors.venue_name = 'Venue name is required'
      if (!form.starts_at) errors.starts_at = 'Start date/time is required'
      if (form.ends_at && form.starts_at) {
        if (compareLocalDateTimes(form.ends_at, form.starts_at) <= 0) {
          errors.ends_at = 'End time must be after the start time'
        }
      }
      if (form.doors_open_at && form.starts_at) {
        if (compareLocalDateTimes(form.doors_open_at, form.starts_at) > 0) {
          errors.doors_open_at = 'Doors open time must be before the start time'
        }
      }
      if (form.max_capacity) {
        if (!validEventCapacity(form.max_capacity)) {
          errors.max_capacity = 'Max capacity must be a positive integer'
        }
      }
      if (form.re_entry_mode === 'cooldown') {
        const mins = Number(form.re_entry_cooldown_minutes)
        if (!form.re_entry_cooldown_minutes || !Number.isInteger(mins) || mins < 1 || mins > 1440) {
          errors.re_entry_cooldown_minutes = 'Cool-down minutes must be a whole number between 1 and 1440'
        }
      }
      if (form.re_entry_max_count) {
        const cap = Number(form.re_entry_max_count)
        if (!Number.isInteger(cap) || cap < 1 || cap > 1000) {
          errors.re_entry_max_count = 'Max re-entries must be a whole number between 1 and 1000'
        }
      }
      if (form.re_entry_cutoff_time && !/^([01]\d|2[0-3]):[0-5]\d$/.test(form.re_entry_cutoff_time.trim())) {
        errors.re_entry_cutoff_time = 'Enter a valid 24-hour cutoff time (HH:MM)'
      }
      if (buyerVisibleChange && !changeReason.trim()) {
        errors.change_reason = scheduleChanged ? 'Explain the schedule change for ticket holders' : 'Explain the venue change for ticket holders'
      }
    }
    setFormErrors(errors)
    if (Object.keys(errors).length) requestAnimationFrame(() => { if (current()) document.getElementById(Object.keys(errors)[0])?.focus() })
    return Object.keys(errors).length === 0
  }

  const handleSubmit = async (e) => {
    e.preventDefault()
    if (!current() || submitting || !permissions.edit_event_content || !validate()) return
    const request = beginRequest()
    if (!request) return
    const submittedForm = form
    setSubmitting(true)
    setSubmitError(null)
    setSuccessMessage(null)
    try {
      const payload = {
        title: form.title.trim(),
        ...(linkChanged ? { slug: linkSlug } : {}),
        short_description: form.short_description.trim() || null,
        description: form.description.trim() || null,
        category: form.category,
        age_restriction: form.age_restriction,
        venue_name: form.venue_name.trim(),
        venue_address: form.venue_address.trim() || null,
        venue_city: form.venue_city.trim(),
        latitude: form.latitude,
        longitude: form.longitude,
        getting_there_notes: form.getting_there_notes.trim() || null,
        timezone: event?.timezone || 'Pacific/Guam',
        ...scheduleChanges,
        max_capacity: form.max_capacity ? Number(form.max_capacity) : null,
        cover_image_url: form.cover_image_url.trim() || null,
        ...(JSON.stringify(form.page_customization) !== JSON.stringify(savedForm.page_customization) ? { page_customization: form.page_customization } : {}),
        recurrence_rule: form.recurrence_rule || null,
        recurrence_end_date: form.recurrence_end_date || null,
        show_attendees: form.show_attendees,
        ...(capabilities.ticket_transfers === true ? { transfers_enabled: form.transfers_enabled } : {}),
        re_entry_mode: form.re_entry_mode || 'off',
        re_entry_max_count: form.re_entry_max_count ? Number(form.re_entry_max_count) : null,
        re_entry_cooldown_minutes: form.re_entry_mode === 'cooldown' && form.re_entry_cooldown_minutes
          ? Number(form.re_entry_cooldown_minutes) : null,
        re_entry_cutoff_time: form.re_entry_cutoff_time ? form.re_entry_cutoff_time.trim() : null,
        ...(JSON.stringify(form.box_office_locations) !== JSON.stringify(savedForm.box_office_locations)
          ? { box_office_locations: normalizeLocationEntries(form.box_office_locations) } : {}),
      }
      if (!canManage) {
        const presentationFields = ['title', 'slug', 'short_description', 'description', 'category', 'cover_image_url', 'page_customization']
        Object.keys(payload).forEach(key => { if (!presentationFields.includes(key)) delete payload[key] })
      }
      if (canManage && (scheduleChanged || venueChanged)) payload.change_reason = changeReason.trim() || undefined
      if (canManage && buyerVisibleChange && urgentEdit) payload.urgent_notice = true
      const res = await apiClient.put(`/organizer/events/${id}`, payload, request.config)
      if (!request.current()) return
      eventSaveGeneration.current += 1
      setEvent(current => ({ ...current, ...res.data }))
      const canonicalForm = eventForm({ ...event, ...res.data })
      // Reconcile only fields the server returned, and only if they still
      // match the submitted snapshot. Partial responses and a later upload
      // callback must not erase the organizer's remaining draft.
      setForm(latest => Object.fromEntries(Object.entries(latest).map(([field, value]) => [field,
        Object.hasOwn(res.data, field) && value === submittedForm[field] ? canonicalForm[field] : value,
      ])))
      setChangeReason('')
      setUrgentEdit(false)
      setAgeWarning(null)
      if (res.data?.age_warnings?.length) {
        const doorsOpen = res.data.age_warnings.some(w => w.startsWith('doors_open:'))
        setAgeWarning(doorsOpen
          ? 'Age rule tightened. Refresh every online scanner device now. Follow the manual outgoing re-entry ID check procedure for the rest of the service day.'
          : 'Age rule tightened. Refresh every online scanner device before the next scan.')
      }
      setSuccessMessage('Event updated successfully.')
    } catch (err) {
      if (!request.current()) return
      const errors = err.response?.data?.errors || []
      const linkMessage = errors.find(message => message.startsWith('Event link'))
      if (linkMessage) {
        setFormErrors(prev => ({ ...prev, slug: linkMessage }))
        requestAnimationFrame(() => { if (current()) document.getElementById('slug')?.focus() })
      }
      const otherErrors = errors.filter(message => message !== linkMessage)
      if (!linkMessage || otherErrors.length) {
        setSubmitError(otherErrors.join(', ') || err.response?.data?.error || 'Failed to update event')
      }
    } finally {
      request.release()
      if (request.current()) setSubmitting(false)
    }
  }

  const handlePublish = async () => {
    if (!current() || publishing || submitting || hasUnsavedChanges || !canManage) return
    const request = beginRequest()
    if (!request) return
    setPublishing(true)
    setSubmitError(null)
    try {
      const res = await apiClient.post(`/organizer/events/${id}/publish`, {}, request.config)
      if (!request.current()) return
      setEvent(current => ({ ...current, ...res.data }))
      setShowPublishConfirm(false)
      setSuccessMessage(res.data.publicly_visible === false && ['unverified', 'pending', 'rejected'].includes(res.data.organizer_verification_status)
        ? "Published as a private preview — share your preview link. It goes public automatically once you're verified."
        : 'Event published successfully!')
    } catch (err) {
      if (!request.current()) return
      const msg = err.response?.data?.error || 'Failed to publish event'
      setSubmitError(msg)
      setShowPublishConfirm(false)
    } finally {
      request.release()
      if (request.current()) setPublishing(false)
    }
  }

  // Danger zone actions
  const handleLifecycle = async (action, success) => {
    if (dangerLoading) return
    const request = beginRequest()
    if (!request) return
    setDangerLoading(true)
    setSubmitError(null)
    try {
      const payload = { reason: lifecycleReason.trim() || undefined }
      if (action === 'postpone' && urgentPostpone) payload.urgent_notice = true
      const res = await apiClient.post(`/organizer/events/${id}/${action}`, payload, request.config)
      if (!request.current()) return
      setEvent(current => ({ ...current, ...res.data }))
      setShowCompleteConfirm(false)
      setShowPostponeConfirm(false)
      setShowArchiveConfirm(false)
      setLifecycleReason('')
      setSuccessMessage(success)
    } catch (err) {
      if (!request.current()) return
      setSubmitError(err.response?.data?.error || `Failed to ${action} event`)
      setShowCompleteConfirm(false)
      setShowPostponeConfirm(false)
      setShowArchiveConfirm(false)
    } finally {
      request.release()
      if (request.current()) setDangerLoading(false)
    }
  }

  const handleDeleteEvent = async () => {
    if (dangerLoading) return
    const request = beginRequest()
    if (!request) return
    setDangerLoading(true)
    try {
      await apiClient.delete(`/organizer/events/${id}`, request.config)
      if (request.current()) navigate('/dashboard')
    } catch (err) {
      if (!request.current()) return
      setSubmitError(err.response?.data?.error || 'Failed to delete event')
      setShowDeleteConfirm(false)
    } finally {
      request.release()
      if (request.current()) setDangerLoading(false)
    }
  }

  // Only drafts waiting for organizer verification need the organizer profile.
  const needsVerification = event?.status === 'draft' && (event?.publish_checklist || []).some(item => item.code === 'organizer_verified' && !item.complete)
  useEffect(() => {
    if (!needsVerification) return
    const request = beginRequest()
    if (!request) return
    let lookup
    try { lookup = apiClient.get('/organizer_profile', request.config) } catch { request.release(); return }
    Promise.resolve(lookup).then(response => {
      if (request.current() && response?.data?.verification_status) setOrganizerProfile(response.data)
    }).catch(() => {}).finally(() => request.release())
    return () => request.controller.abort()
  }, [needsVerification, beginRequest])

  const eventEndedInPast = event?.ends_at && new Date(event.ends_at) < new Date()
  const publishChecklist = event?.publish_checklist || []
  const remainingTicketCapacity = event?.max_capacity == null ? null : Math.max(0,
    Number(event.max_capacity) - (event.ticket_types || []).reduce((sum, ticket) => sum + Number(ticket.quantity_available || 0), 0))
  const organizerSteps = organizerChecklist(publishChecklist)
  const readyToPublish = publishChecklist.length > 0 && publishChecklist.filter(blocksPublishing).every(item => item.complete)
  // Verification that only holds back ticket sales, not publishing.
  const salesWaitOnVerification = publishChecklist.some(item => item.code === 'organizer_verified' && !item.complete && !blocksPublishing(item))
  const hiddenPublished = ['published', 'completed'].includes(event?.status) && event?.publicly_visible === false
  const privatePreviewPublished = hiddenPublished && ['unverified', 'pending', 'rejected'].includes(event?.organizer_verification_status)

  if (loading) {
    return (
      <div className="flex justify-center items-center py-20">
        <Loader2 className="w-8 h-8 text-brand-500 animate-spin" />
      </div>
    )
  }

  if (error) {
    return (
      <div className="max-w-2xl mx-auto px-4 py-8">
        <div className="p-4 bg-red-50 border border-red-200 rounded-xl text-red-700 text-sm">{error}</div>
        <Link to="/dashboard" className="mt-4 inline-block text-action-teal hover:text-action-teal-hover text-sm font-medium">Back to dashboard</Link>
      </div>
    )
  }

  if (!permissions.edit_event_content) return <EventWorkspace eventId={id} event={event}><EventAccessNotice event={{ ...event, title: 'Your event tools' }} /></EventWorkspace>


  return (
    <EventWorkspace eventId={id} event={event} hasUnsavedChanges={hasUnsavedChanges || feeChoiceDirty}><div className="mx-auto max-w-3xl">
      {event.status === 'cancelled' && <div className="mb-6"><CancellationRefundProgress eventId={id} status={event.status} eventTimeZone={event.timezone} prominent canRefund={permissions.refund === true} canMarkCash={permissions.refund === true} /></div>}
      <div className="mb-6 flex flex-col gap-4 sm:flex-row sm:items-start sm:justify-between">
        <div className="flex flex-wrap items-center gap-x-4 gap-y-3 sm:justify-end">
          {event?.slug && !hiddenPublished && (
            <a
              href={`/events/${event.slug}${event.status === 'published' || event.status === 'completed' ? '' : '?preview=true'}`}
              target="_blank"
              rel="noopener noreferrer"
              className="min-h-11 rounded text-action-teal hover:text-action-teal-hover text-sm font-medium flex items-center gap-1"
            >
              <Eye className="w-4 h-4" /> Preview saved event
            </a>
          )}
          {event.can_create_events === true && <button
            onClick={async () => {
              if (cloning) return
              const request = beginRequest()
              if (!request) return
              setCloning(true)
              try {
                const res = await apiClient.post(`/organizer/events/${id}/clone`, {}, request.config)
                if (!request.current()) return
                navigate(`/dashboard/events/${res.data.id}/edit`, {
                  state: { cloneWarnings: res.data.warnings, cloneOrganizationId: identity.organizationId },
                })
              } catch (err) {
                if (!request.current()) return
                setSubmitError(err.response?.data?.errors?.join(', ') || 'Failed to clone event')
              } finally {
                request.release()
                if (request.current()) setCloning(false)
              }
            }}
            disabled={cloning}
            className="min-h-11 rounded text-action-teal hover:text-action-teal-hover text-sm font-medium flex items-center gap-1 disabled:opacity-50"
          >
            <Copy className="w-4 h-4" /> {cloning ? 'Cloning...' : 'Clone'}
          </button>}
        </div>
      </div>

      <h2 className="mb-6 text-xl font-semibold text-neutral-950">Event details</h2>

      {hasUnsavedChanges && <p role="status" className="mb-4 rounded-xl border border-amber-300 bg-amber-50 p-4 text-sm text-amber-900">You have unsaved changes. Save changes before publishing. Preview shows the last saved event in a new tab; the live preview below shows your draft.</p>}

      <CloneWarnings warnings={state?.cloneOrganizationId === identity.organizationId ? state?.cloneWarnings?.filter(code => code !== 'pass_nights_unlinked') : undefined} />
      <CloneWarnings warnings={recurrenceWarnings} />

      {/* Publish Button for Draft Events */}
      {canManage && event?.status === 'draft' && (
        <div className="mb-6 p-4 bg-brand-50 border border-brand-200 rounded-xl">
          <div className="flex flex-col items-start justify-between gap-3 sm:flex-row sm:items-center">
            <div>
              <p className="text-sm font-medium text-brand-800">Prepare your event for publishing</p>
              <p className="text-xs text-brand-600 mt-0.5">Complete the steps below, save your changes, and preview your event before publishing.</p>
            </div>
            <button onClick={() => setShowPublishConfirm(true)} disabled={!readyToPublish || hasUnsavedChanges || submitting || publishing} className="btn-primary text-sm px-4 py-2 disabled:opacity-50">Publish event</button>
          </div>
          <ul className="grid sm:grid-cols-2 gap-2 mt-4" aria-label="Publishing checklist">
            {organizerSteps.map(item => (
              <li key={item.code} className={`flex items-center gap-2 text-xs ${item.complete ? 'text-emerald-700' : 'text-neutral-600'}`}>
                {item.complete ? <CheckCircle2 className="w-4 h-4 shrink-0" /> : blocksPublishing(item) ? <XCircle className="w-4 h-4 shrink-0" /> : <Clock3 aria-hidden="true" className="w-4 h-4 shrink-0 text-amber-700" />}
                <div className="min-w-0">{item.href && !item.complete ? <a href={item.href} className="underline underline-offset-2">{item.label}</a> : item.label}
                  {item.detail && <p className="mt-1 text-xs font-normal text-neutral-600">{item.detail}</p>}
                  {item.requestVerification && !blocksPublishing(item) && <p className="mt-1 text-xs font-normal text-neutral-700">Your event will be visible through a private preview link now, and goes public automatically once you're verified.</p>}
                  {item.requestVerification && <VerificationNotice profile={organizerProfile} beginRequest={beginRequest} showSummary={false} className="mt-2" />}
                </div>
              </li>
            ))}
          </ul>
        </div>
      )}

      {/* Publish Confirmation Dialog */}
      {showPublishConfirm && (
        <ConfirmModal
          title="Publish event?"
          message={salesWaitOnVerification
            ? `Publish the saved event “${event.title}”? Your event will be visible through a private preview link now, and goes public automatically once you're verified.`
            : `Publish the saved event “${event.title}”? Attendees will be able to browse and purchase tickets.`}
          confirmLabel={publishing ? 'Publishing...' : 'Yes, publish'}
          confirmClass="bg-action-teal hover:bg-action-teal-hover"
          onConfirm={handlePublish}
          onCancel={() => setShowPublishConfirm(false)}
          loading={publishing}
        />
      )}

      {/* Danger zone modals */}
      {showDeleteConfirm && (
        <ConfirmModal
          title="Delete event?"
          message="This will permanently delete this draft event and all its data. This cannot be undone."
          confirmLabel="Yes, delete"
          onConfirm={handleDeleteEvent}
          onCancel={() => setShowDeleteConfirm(false)}
          loading={dangerLoading}
        />
      )}
      {showCompleteConfirm && (
        <ConfirmModal
          title="Mark as completed?"
          message="This will mark the event as completed. No more ticket sales will be allowed."
          confirmLabel="Yes, complete"
          confirmClass="bg-neutral-700 hover:bg-neutral-800"
          onConfirm={() => handleLifecycle('complete', 'Event marked as completed.')}
          onCancel={() => setShowCompleteConfirm(false)}
          loading={dangerLoading}
        />
      )}
      {showPostponeConfirm && (
        <ConfirmModal
          title="Postpone event?"
          message="Ticket sales will stop immediately. Update the schedule before resuming the event."
          confirmLabel="Yes, postpone"
          confirmClass="bg-action-danger hover:bg-action-danger-hover"
          onConfirm={() => handleLifecycle('postpone', 'Event has been postponed and sales are paused.')}
          onCancel={() => { setShowPostponeConfirm(false); setLifecycleReason('') }}
          loading={dangerLoading}
          reason={lifecycleReason}
          onReasonChange={setLifecycleReason}
          requireReason
        >
          <UrgentNoticeCheckbox checked={urgentPostpone} onChange={setUrgentPostpone} disabled={dangerLoading} />
        </ConfirmModal>
      )}

      {showArchiveConfirm && (
        <ConfirmModal
          title="Archive this event?"
          message={event.status === 'draft'
            ? 'The draft leaves your active events and keeps its history. Archived events cannot be edited or published.'
            : 'Archived events cannot be finalized or paid out. HåfaPass archives a sold event only after its latest statement is finalized, matches every sale, refund and payout, and nothing more is owed to you. If money is still owed, finalize the statement and request the payout first.'}
          confirmLabel="Yes, archive"
          confirmClass="bg-neutral-700 hover:bg-neutral-800"
          onConfirm={() => handleLifecycle('archive', 'Event archived.')}
          onCancel={() => setShowArchiveConfirm(false)}
          loading={dangerLoading}
        />
      )}

      {successMessage && (
        <div className="mb-6 rounded-xl border border-green-200 bg-green-50 p-4 text-sm text-green-700" role="status">{successMessage}{privatePreviewPublished && <p className="mt-2"><Link to={`/dashboard/events/${id}`} className="inline-flex min-h-11 items-center font-semibold underline">Open Overview to copy or share your preview link</Link></p>}</div>
      )}
      {ageWarning && (
        <div role="alert" data-testid="age-warning-banner" className="mb-6 p-4 bg-amber-50 border border-amber-300 rounded-xl text-amber-900 text-sm font-medium">{ageWarning}</div>
      )}

      {submitError && (
        <div className="mb-6 p-4 bg-red-50 border border-red-200 rounded-xl text-red-700 text-sm" role="alert">{submitError}</div>
      )}

      <FormErrorSummary errors={formErrors} />
      <form noValidate onSubmit={handleSubmit} className="space-y-8">
        {/* Basic Info Section */}
        <section>
          <h2 className="text-lg font-semibold text-neutral-900 mb-4 pb-2 border-b border-neutral-200">Basic info</h2>
          <div className="space-y-4">
            <div>
              <label htmlFor="title" className="block text-sm font-medium text-neutral-700 mb-1">
                Event title <span className="text-red-500">*</span>
              </label>
              <input id="title" aria-invalid={Boolean(formErrors.title)} aria-describedby={formErrors.title ? 'title-error' : undefined} required type="text" value={form.title} onChange={(e) => updateField('title', e.target.value)} className={`input ${formErrors.title ? 'input-error' : ''}`} placeholder="e.g., Full Moon Beach Party" disabled={submitting} />
              {formErrors.title && <p id="title-error" className="mt-1 text-sm text-red-600">{formErrors.title}</p>}
            </div>
            <div>
              <label htmlFor="short_description" className="block text-sm font-medium text-neutral-700 mb-1">Short description</label>
              <input id="short_description" type="text" value={form.short_description} onChange={(e) => updateField('short_description', e.target.value)} className="input" placeholder="A brief tagline for your event" maxLength={200} disabled={submitting} />
            </div>
            <div>
              <label htmlFor="description" className="block text-sm font-medium text-neutral-700 mb-1">Description</label>
              <DescriptionToolbar description={form.description} onDescriptionChange={value => updateField('description', value)} onFormatChange={format => updateField('page_customization', { ...form.page_customization, description_format: format })} />
              <textarea id="description" value={form.description} onChange={(e) => updateField('description', e.target.value)} rows={4} className="input" placeholder="Full event description..." disabled={submitting} />
              <p className="mt-1 text-xs text-neutral-600">Formatting is optional. Existing plain text stays as written.</p>
            </div>
            <div className="grid grid-cols-1 sm:grid-cols-2 gap-4">
              <div>
                <label htmlFor="category" className="block text-sm font-medium text-neutral-700 mb-1">Category</label>
                <select id="category" value={form.category} onChange={(e) => updateField('category', e.target.value)} className="input" disabled={submitting}>
                  {categories.map(cat => <option key={cat.value} value={cat.value}>{cat.label}</option>)}
                </select>
              </div>
              {canManage && <div>
                <label htmlFor="age_restriction" className="block text-sm font-medium text-neutral-700 mb-1">Age restriction</label>
                <select id="age_restriction" value={form.age_restriction} onChange={(e) => updateField('age_restriction', e.target.value)} className="input" disabled={submitting}>
                  {AGE_RESTRICTIONS.map(ar => <option key={ar.value} value={ar.value}>{ar.label}</option>)}
                </select>
              </div>}
            </div>
          </div>
        </section>

        {/* Event Link Section */}
        <section aria-labelledby="event-link-heading">
          <h2 id="event-link-heading" className="text-lg font-semibold text-neutral-900 mb-4 pb-2 border-b border-neutral-200">Event link</h2>
          <label htmlFor="slug" className="block text-sm font-medium text-neutral-700 mb-1">Link name</label>
          <input
            id="slug"
            type="text"
            inputMode="url"
            autoCapitalize="none"
            autoCorrect="off"
            spellCheck={false}
            maxLength={80}
            value={form.slug}
            onChange={(e) => updateField('slug', normalizeEventLinkInput(e.target.value))}
            aria-invalid={Boolean(linkError)}
            aria-describedby={`slug-preview${linkError ? ' slug-error' : ''} slug-help`}
            className={`input ${linkError ? 'input-error' : ''}`}
            placeholder="e.g., full-moon-beach-party"
            disabled={submitting}
          />
          <p id="slug-preview" className="mt-2 flex min-w-0 items-start gap-2 text-sm text-neutral-700">
            <Link2 aria-hidden="true" className="mt-0.5 h-4 w-4 shrink-0 text-neutral-400" />
            <span className="min-w-0 break-all"><span className="sr-only">{hiddenPublished ? privatePreviewPublished ? 'Public link (works after verification): ' : 'Public link (currently hidden): ' : 'Full link: '}</span>{eventLinkUrl(linkSlug || event?.slug || '')}</span>
          </p>
          {hiddenPublished && <p className="mt-1 text-sm text-amber-900">{privatePreviewPublished ? 'Public link (works after verification). Share the private preview link from Overview for now.' : 'This event is hidden right now. The public link will work when it becomes visible.'}</p>}
          <div aria-live="polite">
            {linkError ? <p id="slug-error" className="mt-1 text-sm text-red-600">{linkError}</p>
              : linkChanged && currentLinkCheck?.status === 'checking' ? <p className="mt-1 text-sm text-neutral-500">Checking this link…</p>
              : linkChanged && currentLinkCheck?.status === 'available' ? <p className="mt-1 text-sm text-emerald-700">This link is available.</p>
              : linkChanged && currentLinkCheck?.status === 'unknown' ? <p className="mt-1 text-sm text-neutral-500">We couldn’t check this link yet. It will be checked when you save.</p>
              : null}
          </div>
          <p id="slug-help" className="mt-1 text-xs text-neutral-500">
            Lowercase letters, numbers, and hyphens. {event?.slug_follows_title
              ? 'Until you publish or change it, the link updates to match the title when you save.'
              : 'Renaming the event keeps this link.'}
          </p>
          {linkChanged && event?.ever_published && (
            <p role="status" className="mt-3 flex gap-2 rounded-xl border border-amber-300 bg-amber-50 p-3 text-sm text-amber-900">
              <AlertTriangle aria-hidden="true" className="mt-0.5 h-4 w-4 shrink-0" />
              <span className="min-w-0">This event is already public. After you save, the old link (<span className="break-all">{eventLinkUrl(event.slug)}</span>) keeps working and sends people to the new one. Update the link anywhere you can, like posters and social posts.</span>
            </p>
          )}
          {(linkChanged || (event?.slug_follows_title && form.title.trim() !== (event.title || '').trim())) && Number(event?.partner_links_count || 0) > 0 && (
            <p role="status" className="mt-3 flex gap-2 rounded-xl border border-amber-300 bg-amber-50 p-3 text-sm text-amber-900">
              <AlertTriangle aria-hidden="true" className="mt-0.5 h-4 w-4 shrink-0" />
              <span className="min-w-0">
                This event has {event.partner_links_count} {Number(event.partner_links_count) === 1 ? 'partner link' : 'partner links'}. Printed partner URLs and QR codes still use the old link (<span className="break-all">{eventLinkUrl(event.slug)}</span>). {event?.ever_published
                  ? 'Old published links redirect to the new link, but re-download partner QR codes and update flyers where you can.'
                  : 'Because this event has not been published yet, printed links using the old address will stop working after you save. Re-download partner QR codes and update flyers.'}
              </span>
            </p>
          )}
        </section>

        {canManage && <>
        {/* Venue Section */}
        <section>
          <h2 className="text-lg font-semibold text-neutral-900 mb-4 pb-2 border-b border-neutral-200">Venue</h2>
          <div className="space-y-4">
            <div>
              <label htmlFor="venue_name" className="block text-sm font-medium text-neutral-700 mb-1">
                Venue name <span className="text-red-500">*</span>
              </label>
              <input id="venue_name" aria-invalid={Boolean(formErrors.venue_name)} aria-describedby={formErrors.venue_name ? 'venue_name-error' : undefined} required type="text" value={form.venue_name} onChange={(e) => updateField('venue_name', e.target.value)} className={`input ${formErrors.venue_name ? 'input-error' : ''}`} placeholder="e.g., Tumon Beach Club" disabled={submitting} />
              {formErrors.venue_name && <p id="venue_name-error" className="mt-1 text-sm text-red-600">{formErrors.venue_name}</p>}
            </div>
            <div>
              <label htmlFor="venue_address" className="block text-sm font-medium text-neutral-700 mb-1">Venue address</label>
              <input id="venue_address" type="text" value={form.venue_address} onChange={(e) => updateField('venue_address', e.target.value)} className="input" placeholder="123 Pale San Vitores Rd, Tumon" disabled={submitting} />
            </div>
            <div>
              <label htmlFor="venue_city" className="block text-sm font-medium text-neutral-700 mb-1">Village or city</label>
              <input id="venue_city" type="text" value={form.venue_city} onChange={(e) => updateField('venue_city', e.target.value)} className="input" placeholder="Tamuning" disabled={submitting} />
            </div>
            <MapLocationField
              latitude={form.latitude}
              longitude={form.longitude}
              inheritedLatitude={event?.effective_latitude}
              inheritedLongitude={event?.effective_longitude}
              onChange={({ latitude, longitude }) => {
                updateField('latitude', latitude)
                updateField('longitude', longitude)
              }}
              disabled={submitting}
            />
            <div>
              <label htmlFor="getting_there_notes" className="block text-sm font-medium text-neutral-700 mb-1">Getting there notes</label>
              <textarea id="getting_there_notes" value={form.getting_there_notes} onChange={(e) => updateField('getting_there_notes', e.target.value)} rows={3} maxLength={500} className="input" placeholder="e.g. Free parking in the north lot. Enter through Gate B." disabled={submitting} />
              <p className="mt-1 text-xs text-neutral-500">Optional parking, entrance, or landmark notes shown under the address on the event page, tickets, and emails ({form.getting_there_notes.length}/500).</p>
            </div>
          </div>
        </section>

        {/* Date/Time Section */}
        <section>
          <h2 className="text-lg font-semibold text-neutral-900 mb-4 pb-2 border-b border-neutral-200">Date & time</h2>
          <p className="text-sm text-neutral-500 mb-4">All event times are entered and displayed in Guam time (Pacific/Guam).</p>
          <div className="space-y-4">
            <div>
              <label htmlFor="starts_at" className="block text-sm font-medium text-neutral-700 mb-1">
                Start date & time <span className="text-red-500">*</span>
              </label>
              <input id="starts_at" aria-invalid={Boolean(formErrors.starts_at)} aria-describedby={formErrors.starts_at ? 'starts_at-error' : undefined} required type="datetime-local" value={form.starts_at} onChange={(e) => updateField('starts_at', e.target.value)} className={`input ${formErrors.starts_at ? 'input-error' : ''}`} disabled={submitting} />
              {formErrors.starts_at && <p id="starts_at-error" className="mt-1 text-sm text-red-600">{formErrors.starts_at}</p>}
            </div>
            <div>
              <label htmlFor="ends_at" className="block text-sm font-medium text-neutral-700 mb-1">End date & time</label>
              <input id="ends_at" aria-invalid={Boolean(formErrors.ends_at)} aria-describedby={formErrors.ends_at ? 'ends_at-error' : undefined} type="datetime-local" value={form.ends_at} onChange={(e) => updateField('ends_at', e.target.value)} className={`input ${formErrors.ends_at ? 'input-error' : ''}`} disabled={submitting} />
              {formErrors.ends_at && <p id="ends_at-error" className="mt-1 text-sm text-red-600">{formErrors.ends_at}</p>}
            </div>
            <div>
              <label htmlFor="doors_open_at" className="block text-sm font-medium text-neutral-700 mb-1">Doors open at</label>
              <input id="doors_open_at" aria-invalid={Boolean(formErrors.doors_open_at)} aria-describedby={formErrors.doors_open_at ? 'doors_open_at-error' : undefined} type="datetime-local" value={form.doors_open_at} onChange={(e) => updateField('doors_open_at', e.target.value)} className={`input ${formErrors.doors_open_at ? 'input-error' : ''}`} disabled={submitting} />
              {formErrors.doors_open_at && <p id="doors_open_at-error" className="mt-1 text-sm text-red-600">{formErrors.doors_open_at}</p>}
            </div>
            {buyerVisibleChange && (
              <div className="rounded-xl border border-amber-200 bg-amber-50 p-4">
                <label htmlFor="change_reason" className="block text-sm font-semibold text-amber-950">{changeReasonLabel} <span className="text-red-500">*</span></label>
                <p className="mb-2 mt-1 text-xs text-amber-800">{'starts_at' in scheduleChanges
                  ? 'Ticket holders will see this explanation and can keep their tickets or request a refund.'
                  : 'Ticket holders will see this explanation in an email about the change.'}</p>
                <textarea id="change_reason" aria-invalid={Boolean(formErrors.change_reason)} aria-describedby={formErrors.change_reason ? 'change_reason-error' : undefined} rows="3" value={changeReason} onChange={(e) => { setChangeReason(e.target.value); setFormErrors(prev => ({ ...prev, change_reason: null })) }} className={`input ${formErrors.change_reason ? 'input-error' : ''}`} placeholder="Explain what changed and why" disabled={submitting} />
                {formErrors.change_reason && <p id="change_reason-error" className="mt-1 text-sm text-red-600">{formErrors.change_reason}</p>}
                <UrgentNoticeCheckbox checked={urgentEdit} onChange={setUrgentEdit} disabled={submitting} />
              </div>
            )}
          </div>
        </section>

        {/* Settings Section */}
        <section>
          <h2 className="text-lg font-semibold text-neutral-900 mb-4 pb-2 border-b border-neutral-200">Settings</h2>
          <div className="space-y-4">
            <div>
              <label htmlFor="max_capacity" className="block text-sm font-medium text-neutral-700 mb-1">Max capacity</label>
              <input id="max_capacity" aria-invalid={Boolean(formErrors.max_capacity)} aria-describedby={`max_capacity-help${formErrors.max_capacity ? ' max_capacity-error' : ''}`} type="number" min="1" value={form.max_capacity} onChange={(e) => updateField('max_capacity', e.target.value)} className={`input ${formErrors.max_capacity ? 'input-error' : ''}`} placeholder="Maximum number of attendees" disabled={submitting} />
              <p id="max_capacity-help" className="mt-1 text-sm text-neutral-600">Required before publishing.</p>
              {formErrors.max_capacity && <p id="max_capacity-error" className="mt-1 text-sm text-red-600">{formErrors.max_capacity}</p>}
            </div>
            <div className="flex items-start gap-3">
              <input
                id="show_attendees"
                type="checkbox"
                checked={form.show_attendees}
                onChange={(e) => updateField('show_attendees', e.target.checked)}
                className="mt-0.5 w-4 h-4 rounded border-neutral-300 text-brand-500 focus:ring-brand-500"
                aria-describedby="show_attendees-help"
                disabled={submitting}
              />
              <div>
                <label htmlFor="show_attendees" className="text-sm font-medium text-neutral-700">
                  Show attendees on event page
                </label>
                <p id="show_attendees-help" className="text-sm text-neutral-500">
                  Displays a public preview of attendee names on the event page. Leave off for youth, school, or private events.
                </p>
              </div>
            </div>
            {capabilities.ticket_transfers === true && (
              <div className="flex items-start gap-3">
                <input
                  id="transfers_enabled"
                  type="checkbox"
                  checked={form.transfers_enabled}
                  onChange={(e) => updateField('transfers_enabled', e.target.checked)}
                  className="mt-0.5 w-4 h-4 rounded border-neutral-300 text-brand-500 focus:ring-brand-500"
                  aria-describedby="transfers_enabled-help"
                  disabled={submitting}
                />
                <div>
                  <label htmlFor="transfers_enabled" className="text-sm font-medium text-neutral-700">Allow ticket transfers</label>
                  <p id="transfers_enabled-help" className="text-sm text-neutral-500">Ticket holders can send a ticket to someone else until the event starts. Accepting a transfer replaces the QR code, so the sender’s copy stops working.</p>
                </div>
              </div>
            )}
            <ReEntrySettings
              form={form}
              updateField={updateField}
              formErrors={formErrors}
              disabled={submitting}
              timezone={event?.timezone || 'Pacific/Guam'}
              savedMode={event?.re_entry_mode || 'off'}
              isLiveEvent={['published', 'postponed'].includes(event?.status)}
              startsAt={form.starts_at}
              endsAt={form.ends_at}
              doorsOpenAt={form.doors_open_at}
            />
            <SalesLocationsSettings
              locations={form.box_office_locations}
              onChange={locations => updateField('box_office_locations', locations)}
              disabled={submitting}
            />
          </div>
        </section>

        {/* Recurring Event Section */}
        <section hidden={!capabilities.recurring_events || event?.can_create_events !== true}>
          <h2 className="text-lg font-semibold text-neutral-900 mb-4 pb-2 border-b border-neutral-200">Recurring event</h2>
          <div className="space-y-4">
            <div>
              <label htmlFor="recurrence_rule" className="block text-sm font-medium text-neutral-700 mb-1">Recurrence pattern</label>
              <select id="recurrence_rule" value={form.recurrence_rule} onChange={(e) => updateField('recurrence_rule', e.target.value)} className="input" disabled={submitting}>
                <option value="">None (one-time event)</option>
                <option value="weekly">Weekly</option>
                <option value="biweekly">Bi-weekly</option>
                <option value="monthly">Monthly</option>
              </select>
            </div>
            {form.recurrence_rule && (
              <>
                <div>
                  <label htmlFor="recurrence_end_date" className="block text-sm font-medium text-neutral-700 mb-1">Recurrence end date (optional)</label>
                  <input id="recurrence_end_date" type="date" value={form.recurrence_end_date} onChange={(e) => updateField('recurrence_end_date', e.target.value)} className="input" disabled={submitting} />
                </div>
                <div>
                  <label htmlFor="recurrence_count" className="block text-sm font-medium text-neutral-700 mb-1">Number of instances to generate</label>
                  <input id="recurrence_count" type="number" min="1" max="12" value={recurrenceCount} onChange={(e) => setRecurrenceCount(Math.min(12, Math.max(1, parseInt(e.target.value) || 1)))} className="input" disabled={submitting} />
                </div>
                <button
                  type="button"
                  onClick={async () => {
                    if (generatingRecurrences) return
                    const request = beginRequest()
                    if (!request) return
                    setGeneratingRecurrences(true)
                    setSubmitError(null)
                    try {
                      const res = await apiClient.post(`/organizer/events/${id}/generate_recurrences`, { count: recurrenceCount }, request.config)
                      if (!request.current()) return
                      setSuccessMessage(`Generated ${res.data.generated_count} recurring event(s).`)
                      setRecurrenceChildren(res.data.events || [])
                      setRecurrenceWarnings(res.data.warnings || [])
                    } catch (err) {
                      if (!request.current()) return
                      setSubmitError(err.response?.data?.error || 'Failed to generate recurring events')
                    } finally {
                      request.release()
                      if (request.current()) setGeneratingRecurrences(false)
                    }
                  }}
                  disabled={generatingRecurrences || !form.starts_at}
                  className="btn-primary text-sm px-4 py-2 flex items-center gap-2 disabled:opacity-50"
                >
                  <RefreshCw className={`w-4 h-4 ${generatingRecurrences ? 'animate-spin' : ''}`} />
                  {generatingRecurrences ? 'Generating...' : 'Generate upcoming events'}
                </button>
                {!form.starts_at && (
                  <p className="text-xs text-amber-600">Save the event with start/end dates first before generating recurring instances.</p>
                )}
              </>
            )}
            {/* Show linked recurring events */}
            {(recurrenceChildren.length > 0 || (event?.recurrence_parent_id)) && (
              <div className="mt-4">
                <h3 className="text-sm font-medium text-neutral-700 mb-2">Linked recurring events</h3>
                <div className="space-y-2">
                  {event?.recurrence_parent_id && (
                    <Link to={`/dashboard/events/${event.recurrence_parent_id}/edit`} className="block text-sm text-action-teal hover:text-action-teal-hover">
                      ← View parent event
                    </Link>
                  )}
                  {recurrenceChildren.map(child => (
                    <Link key={child.id} to={`/dashboard/events/${child.id}/edit`} className="block p-2 rounded-lg bg-neutral-50 hover:bg-neutral-100 text-sm text-neutral-700 transition-colors">
                      {child.title} — {child.starts_at ? formatEventDate(child.starts_at, child.timezone) : 'No date set'}
                    </Link>
                  ))}
                </div>
              </div>
            )}
          </div>
        </section>

        </>}

        <PageDesignEditor event={{ ...event, title: form.title }} eventId={id} design={form.page_customization}
          onChange={value => updateField('page_customization', value)} description={form.description}
          coverUrl={form.cover_image_url}
          onCoverUploaded={url => updateField('cover_image_url', url)} disabled={submitting} />

        {/* Event-details save bar: sticks to the viewport bottom while the long
            form scrolls and stops at the form's end, above independently saved
            ticket types. */}
        <div data-testid="event-details-save-bar" className="sticky bottom-0 z-20 rounded-t-xl border border-b-0 border-neutral-200 bg-white px-4 pt-3 pb-[max(0.75rem,env(safe-area-inset-bottom))] shadow-[0_-4px_12px_rgba(0,0,0,0.06)] sm:px-5">
          <div className="flex flex-col gap-2 sm:flex-row sm:items-center sm:justify-between">
            <p id="event-details-save-state" className={`text-sm ${hasUnsavedChanges ? 'font-medium text-amber-800' : 'text-neutral-500'}`} aria-live="polite">
              {submitting ? 'Saving event details…' : hasUnsavedChanges ? 'Unsaved event detail changes' : 'Event details are saved'}
            </p>
            <button type="submit" disabled={submitting} aria-describedby="event-details-save-state" className="btn-primary w-full sm:w-auto">
              {submitting ? 'Saving...' : 'Save changes'}
            </button>
          </div>
        </div>
      </form>

      {/* Fee policy sits next to pricing so every organizer who can edit the
          event can choose it, whatever the launch scope. */}
      {event && <FeePolicyPanel eventId={id} event={event} canEdit={permissions.edit_event_content === true && permissions.manage_events === true}
        beginRequest={beginRequest} onDirtyChange={setFeeChoiceDirty}
        onSaved={saved => setEvent(currentEvent => ({ ...currentEvent, fee_policy: saved.fee_policy, buyer_fee_percent: saved.buyer_fee_percent }))} />}

      {/* Ticket Types CRUD */}
      {permissions.manage_inventory && <section id="ticket-types" tabIndex={-1} aria-label="Ticket types" className="mt-10 scroll-mt-24 border-t border-neutral-200 pt-6 focus-visible:outline focus-visible:outline-2 focus-visible:outline-focus" aria-busy={inventoryRefreshing}>
        <p className="rounded-xl bg-neutral-50 px-4 py-3 text-sm text-neutral-600"><span className="font-semibold text-neutral-800">Saved separately.</span> Ticket type changes save as soon as you add, edit or remove one. They are not part of Save changes above.</p>
        {inventoryRefreshing && <p role="status" className="mt-6 text-sm text-neutral-600">Updating ticket list…</p>}
        {inventoryError && <div role="alert" className="mt-6 rounded-xl border border-red-200 bg-red-50 p-4 text-sm text-red-700">
          <p>{inventoryError}</p>
          <button type="button" onClick={refreshInventory} className="mt-2 min-h-11 font-semibold underline underline-offset-2">Retry ticket list</button>
        </div>}
        <TicketTypeCRUD beginRequest={beginRequest} remainingCapacity={remainingTicketCapacity} eventId={id} ticketTypes={event?.ticket_types || []} scannerQuestions={event?.scanner_questions || []} onRefresh={refreshInventory} eventTimezone={event?.timezone} assignedSeating={Boolean(event?.assigned_seating)} />
        {event && !event.assigned_seating && <InventoryHolds event={event} ticketTypes={event.ticket_types || []}
          beginRequest={beginRequest} onRefresh={refreshInventory} />}
      </section>}

      {/* Danger Zone — HP-28 */}
      {canManage && event && event.status !== 'archived' && (
        <div className="mt-8 border border-neutral-200 rounded-xl p-5 sm:p-6">
          <h2 className="text-lg font-semibold text-red-700 mb-1 flex items-center gap-2">
            <AlertTriangle className="w-5 h-5" /> Event actions
          </h2>
          <p className="text-sm text-neutral-500 mb-4">These actions affect sales and public visibility and are recorded in event history.</p>
          <div className="space-y-3">
            {(event.status === 'published' || event.status === 'postponed') && (
              <div className="flex items-center justify-between p-3 bg-red-50 rounded-xl">
                <div>
                  <p className="text-sm font-medium text-neutral-900">Cancel event and refund all buyers</p>
                  <p className="text-xs text-neutral-600">Stop sales and refund card orders. Cash orders need a manual return.</p>
                </div>
                <CancellationRefundProgress eventId={id} status={event.status} eventTimeZone={event.timezone} canRefund={permissions.refund === true} canMarkCash={permissions.refund === true} onCancelled={async () => { if (await fetchEvent()) setSuccessMessage('Event cancelled. Refunds are processing.') }} />
              </div>
            )}
            {event.status === 'published' && (
              <div className="flex items-center justify-between p-3 bg-orange-50 rounded-xl">
                <div>
                  <p className="text-sm font-medium text-neutral-900">Postpone event</p>
                  <p className="text-xs text-neutral-600">Pause sales while a new date is arranged.</p>
                </div>
                <button onClick={() => { setUrgentPostpone(false); setShowPostponeConfirm(true) }} className="min-h-11 px-3 py-1.5 text-sm font-medium text-orange-700 border border-orange-300 rounded-lg hover:bg-orange-100 transition-colors flex items-center gap-1.5">
                  <PauseCircle className="w-4 h-4" /> Postpone
                </button>
              </div>
            )}
            {event.status === 'postponed' && (
              <div className="flex items-center justify-between p-3 bg-brand-50 rounded-xl">
                <div>
                  <p className="text-sm font-medium text-neutral-900">Resume event</p>
                  <p className="text-xs text-neutral-500">Restore public visibility and ticket sales using the updated schedule.</p>
                </div>
                <button onClick={() => handleLifecycle('resume', 'Event resumed and ticket sales restored.')} className="btn-primary text-sm px-3 py-1.5">Resume</button>
              </div>
            )}
            {event.status === 'published' && eventEndedInPast && (
              <div className="flex items-center justify-between p-3 bg-neutral-50 rounded-xl">
                <div>
                  <p className="text-sm font-medium text-neutral-900">Mark completed</p>
                  <p className="text-xs text-neutral-500">Mark this past event as completed.</p>
                </div>
                <button onClick={() => setShowCompleteConfirm(true)} className="px-3 py-1.5 text-sm font-medium text-neutral-700 border border-neutral-300 rounded-lg hover:bg-neutral-200 transition-colors flex items-center gap-1.5">
                  <CheckCircle2 className="w-4 h-4" /> Complete
                </button>
              </div>
            )}
            {event.status === 'draft' && (
              <div className="flex items-center justify-between p-3 bg-red-50 rounded-xl">
                <div>
                  <p className="text-sm font-medium text-neutral-900">Delete event</p>
                  <p className="text-xs text-neutral-600">Permanently delete this draft event.</p>
                </div>
                <button onClick={() => setShowDeleteConfirm(true)} className="inline-flex min-h-11 items-center gap-1.5 rounded-lg border border-red-300 px-3 py-1.5 text-sm font-medium text-red-700 transition-colors hover:bg-red-100">
                  <Trash2 className="w-4 h-4" /> Delete
                </button>
              </div>
            )}
            {['draft', 'cancelled', 'completed'].includes(event.status) && (
              <div className="flex items-center justify-between p-3 bg-neutral-50 rounded-xl">
                <div>
                  <p className="text-sm font-medium text-neutral-900">Archive event</p>
                  <p className="text-xs text-neutral-500">Keep its record while removing it from active work.</p>
                </div>
                <button onClick={() => setShowArchiveConfirm(true)} className="px-3 py-1.5 text-sm font-medium text-neutral-700 border border-neutral-300 rounded-lg hover:bg-neutral-100 transition-colors flex items-center gap-1.5">
                  <Archive className="w-4 h-4" /> Archive
                </button>
              </div>
            )}
          </div>
        </div>
      )}
    </div></EventWorkspace>
  )
}

export default function EditEventPage() {
  const { id } = useParams()
  const identity = useOrganizerIdentity()
  const visit = useOrganizerPageVisit(`/dashboard/events/${id}/edit`)
  if (!visit.active) return null
  if (!identity.ready) return <div className="grid min-h-screen place-items-center" role="status">Preparing your account…</div>
  return <EditEventSession key={`${identity.accountKey}:${identity.organizationId}:${id}:${visit.generation}`} id={id} identity={identity} />
}
