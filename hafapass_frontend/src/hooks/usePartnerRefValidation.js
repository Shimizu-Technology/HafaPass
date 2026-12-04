import { useCallback, useEffect, useRef, useState } from 'react'
import {
  capturePromoterRef,
  parsePromoterRef,
  rememberEventPartnerSlugs,
  validationMatchesTarget,
} from '../utils/marketplaceAttribution'

// Shared partner referral validation lifecycle for EventDetailPage,
// CheckoutWaitingRoomPage, and CheckoutPage.
// Keeps one in-flight request per active (routeSlug, urlRef) visit even when
// event_id or slug aliases resolve asynchronously during waiting-room polls or
// event refreshes, while isolating stale responses across navigations.
export default function usePartnerRefValidation({
  search,
  routeSlug,
  eventSlug = null,
  eventId = null,
  previousSlugs = null,
  redirectedFrom = null,
  carried = null,
  enabled = true,
  apiClient,
}) {
  const urlRef = parsePromoterRef(search)
  const resolvedSlug = eventSlug || routeSlug || null
  const resolvedEventKey = eventId == null ? null : String(eventId)
  const waitingForCarryEventId = carried != null && eventId == null
  const canStart = Boolean(enabled && urlRef && (routeSlug || eventId != null) && !waitingForCarryEventId)
  const visitKey = canStart ? `${routeSlug || ''}|${urlRef}` : null

  if (eventId != null) {
    rememberEventPartnerSlugs({
      eventId,
      slug: resolvedSlug,
      previousSlugs,
      redirectedFrom,
    })
  }

  const activeSessionRef = useRef({ visitKey: null, eventKey: null, seq: 0 })
  if (activeSessionRef.current.visitKey !== visitKey) {
    activeSessionRef.current = {
      visitKey,
      eventKey: resolvedEventKey,
      seq: activeSessionRef.current.seq + 1,
    }
  } else if (
    resolvedEventKey !== null
    && activeSessionRef.current.eventKey !== null
    && activeSessionRef.current.eventKey !== resolvedEventKey
  ) {
    activeSessionRef.current = {
      visitKey,
      eventKey: resolvedEventKey,
      seq: activeSessionRef.current.seq + 1,
    }
  } else if (resolvedEventKey !== null && activeSessionRef.current.eventKey === null) {
    // Poll/fetch resolved the event ID for the same active visit; preserve the
    // active session sequence so the single in-flight validation stays attached.
    activeSessionRef.current.eventKey = resolvedEventKey
  }
  const sessionSeq = activeSessionRef.current.seq

  const metaRef = useRef(null)
  metaRef.current = {
    urlRef,
    routeSlug,
    eventSlug: resolvedSlug,
    eventId,
    previousSlugs,
    redirectedFrom,
    carried,
  }

  const [validationState, setValidationState] = useState({ seq: 0, outcome: null })
  const validationRef = useRef({ seq: 0, outcome: null })
  const pendingRef = useRef(null)
  const startedSessionRef = useRef(0)

  useEffect(() => {
    if (validationRef.current.seq !== sessionSeq) {
      validationRef.current = { seq: sessionSeq, outcome: null }
    }
    setValidationState(prev => (prev.seq === sessionSeq ? prev : { seq: sessionSeq, outcome: null }))
    if (!visitKey) {
      pendingRef.current = null
      return undefined
    }
    if (startedSessionRef.current === sessionSeq) {
      return undefined
    }
    startedSessionRef.current = sessionSeq

    const meta = metaRef.current
    let active = true
    let settled = false
    const pendingEntry = {
      seq: sessionSeq,
      promise: null,
      eventId: meta.eventId,
      ref: meta.urlRef,
    }

    const promise = capturePromoterRef(`?ref=${encodeURIComponent(meta.urlRef)}`, meta.eventSlug, {
      eventId: meta.eventId,
      previousSlugs: meta.previousSlugs,
      redirectedFrom: meta.redirectedFrom,
      carried: meta.carried,
      apiClient,
      onValidated: outcome => {
        settled = true
        if (!active) return
        if (pendingRef.current === pendingEntry) pendingRef.current = null
        validationRef.current = { seq: sessionSeq, outcome }
        setValidationState({ seq: sessionSeq, outcome })
      },
    })

    if (!settled) {
      pendingEntry.promise = promise
      pendingRef.current = pendingEntry
    }

    return () => {
      active = false
      if (pendingRef.current === pendingEntry) pendingRef.current = null
    }
  }, [visitKey, sessionSeq, apiClient])

  const currentTarget = {
    slug: resolvedSlug,
    eventId,
    previousSlugs,
    redirectedFrom,
  }
  const currentOutcome = validationState.seq === sessionSeq ? validationState.outcome : null
  const activeValidation = validationMatchesTarget(currentOutcome, currentTarget, urlRef) ? currentOutcome : null

  const getLatestValidation = useCallback(() => {
    return validationRef.current.seq === activeSessionRef.current.seq ? validationRef.current.outcome : null
  }, [])

  const awaitPendingValidation = useCallback(async (target = null, expectedRef = null) => {
    const seq = activeSessionRef.current.seq
    const pending = pendingRef.current
    const refToMatch = expectedRef ?? metaRef.current?.urlRef
    if (
      pending
      && pending.seq === seq
      && refToMatch
      && pending.ref === refToMatch
      && (pending.eventId == null || target?.eventId == null || String(pending.eventId) === String(target.eventId))
    ) {
      const outcome = await pending.promise
      return activeSessionRef.current.seq === seq ? outcome : null
    }
    return validationRef.current.seq === seq ? validationRef.current.outcome : null
  }, [])

  const ensureValidation = useCallback(async (target = null, expectedRef = null) => {
    const refToMatch = expectedRef ?? metaRef.current?.urlRef
    if (!refToMatch) return null
    const existing = await awaitPendingValidation(target, refToMatch)
    if (validationMatchesTarget(existing, target || {
      slug: metaRef.current?.eventSlug,
      eventId: metaRef.current?.eventId,
      previousSlugs: metaRef.current?.previousSlugs,
      redirectedFrom: metaRef.current?.redirectedFrom,
    }, refToMatch)) {
      return existing
    }
    const meta = metaRef.current
    const nextEventId = target?.eventId ?? meta?.eventId ?? null
    const nextSlug = target?.slug || meta?.eventSlug || meta?.routeSlug || null
    const nextVisitKey = `${meta?.routeSlug || ''}|${refToMatch}`
    const nextEventKey = nextEventId == null ? null : String(nextEventId)
    const nextSeq = activeSessionRef.current.seq + 1
    activeSessionRef.current = { visitKey: nextVisitKey, eventKey: nextEventKey, seq: nextSeq }
    startedSessionRef.current = nextSeq
    const pendingEntry = { seq: nextSeq, promise: null, eventId: nextEventId, ref: refToMatch }
    let settled = false
    const promise = capturePromoterRef(`?ref=${encodeURIComponent(refToMatch)}`, nextSlug, {
      eventId: nextEventId,
      previousSlugs: target?.previousSlugs ?? meta?.previousSlugs ?? null,
      redirectedFrom: target?.redirectedFrom ?? meta?.redirectedFrom ?? null,
      carried: meta?.carried ?? null,
      apiClient,
      onValidated: outcome => {
        settled = true
        if (pendingRef.current === pendingEntry) pendingRef.current = null
        if (activeSessionRef.current.seq !== nextSeq) return
        validationRef.current = { seq: nextSeq, outcome }
        setValidationState({ seq: nextSeq, outcome })
      },
    })
    if (!settled) {
      pendingEntry.promise = promise
      pendingRef.current = pendingEntry
    }
    const outcome = await promise
    return activeSessionRef.current.seq === nextSeq ? outcome : null
  }, [apiClient, awaitPendingValidation])

  return {
    urlRef,
    validation: activeValidation,
    getLatestValidation,
    awaitPendingValidation,
    ensureValidation,
  }
}
