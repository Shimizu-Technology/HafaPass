import { useCallback, useEffect, useRef, useState } from 'react'
import {
  capturePromoterRef,
  isExpiredPartnerRefCarry,
  isMatchingUnresolvedPartnerRefCarry,
  parsePromoterRef,
  rememberEventPartnerSlugs,
  validationMatchesTarget,
} from '../utils/marketplaceAttribution'

// Shared partner referral validation lifecycle for EventDetailPage,
// CheckoutWaitingRoomPage, and CheckoutPage.
// Keeps one reusable in-flight/settled validation operation per active
// (routeSlug, urlRef) visit across StrictMode effect cleanup/replay and
// asynchronous event_id or slug-alias resolution, while isolating stale
// responses and continuations across navigations.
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
  const currentTarget = {
    slug: resolvedSlug,
    eventId,
    previousSlugs,
    redirectedFrom,
  }
  const expiredCarry = Boolean(urlRef && isExpiredPartnerRefCarry(carried, currentTarget, urlRef))
  const waitingForCarryEventId = Boolean(
    urlRef && !expiredCarry && isMatchingUnresolvedPartnerRefCarry(carried, currentTarget, urlRef),
  )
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

  const mountedRef = useRef(true)
  useEffect(() => {
    mountedRef.current = true
    return () => {
      mountedRef.current = false
    }
  }, [])

  const [validationState, setValidationState] = useState({ seq: 0, outcome: null })
  const validationRef = useRef({ seq: 0, outcome: null })
  const operationRef = useRef(null)

  useEffect(() => {
    if (validationRef.current.seq !== sessionSeq) {
      validationRef.current = { seq: sessionSeq, outcome: null }
    }
    if (!visitKey) {
      if (operationRef.current?.seq !== sessionSeq) operationRef.current = null
      setValidationState(prev => (prev.seq === sessionSeq && prev.outcome === null ? prev : { seq: sessionSeq, outcome: null }))
      return undefined
    }

    let op = operationRef.current
    if (!op || op.seq !== sessionSeq) {
      const meta = metaRef.current
      const created = {
        seq: sessionSeq,
        visitKey,
        ref: meta.urlRef,
        eventId: meta.eventId,
        promise: null,
        settled: false,
        outcome: null,
      }
      const rawPromise = capturePromoterRef(`?ref=${encodeURIComponent(meta.urlRef)}`, meta.eventSlug, {
        eventId: meta.eventId,
        previousSlugs: meta.previousSlugs,
        redirectedFrom: meta.redirectedFrom,
        carried: meta.carried,
        apiClient,
        onValidated: outcome => {
          created.settled = true
          created.outcome = outcome
        },
      })
      created.promise = Promise.resolve(rawPromise).then(outcome => {
        created.settled = true
        created.outcome = outcome
        return outcome
      })
      operationRef.current = created
      op = created
    }

    let attached = true
    if (op.settled) {
      validationRef.current = { seq: sessionSeq, outcome: op.outcome }
      setValidationState(prev => (prev.seq === sessionSeq && prev.outcome === op.outcome ? prev : { seq: sessionSeq, outcome: op.outcome }))
    } else {
      setValidationState(prev => (prev.seq === sessionSeq ? prev : { seq: sessionSeq, outcome: null }))
      op.promise.then(outcome => {
        if (!attached || activeSessionRef.current.seq !== sessionSeq || operationRef.current !== op) return
        validationRef.current = { seq: sessionSeq, outcome }
        setValidationState({ seq: sessionSeq, outcome })
      })
    }

    return () => {
      attached = false
    }
  }, [visitKey, sessionSeq, apiClient])

  const currentOutcome = validationState.seq === sessionSeq ? validationState.outcome : null
  const activeValidation = validationMatchesTarget(currentOutcome, currentTarget, urlRef) ? currentOutcome : null

  const getLatestValidation = useCallback(() => {
    const seq = activeSessionRef.current.seq
    if (validationRef.current.seq === seq && validationRef.current.outcome) {
      return validationRef.current.outcome
    }
    if (operationRef.current?.seq === seq && operationRef.current.settled) {
      return operationRef.current.outcome
    }
    return null
  }, [])

  const awaitPendingValidation = useCallback(async (target = null, expectedRef = null) => {
    const seq = activeSessionRef.current.seq
    const op = operationRef.current
    const refToMatch = expectedRef ?? metaRef.current?.urlRef
    if (
      op
      && op.seq === seq
      && refToMatch
      && op.ref === refToMatch
      && (op.eventId == null || target?.eventId == null || String(op.eventId) === String(target.eventId))
    ) {
      const outcome = op.settled ? op.outcome : await op.promise
      if (activeSessionRef.current.seq !== seq || operationRef.current !== op) return null
      validationRef.current = { seq, outcome }
      if (mountedRef.current) {
        setValidationState(prev => (prev.seq === seq && prev.outcome === outcome ? prev : { seq, outcome }))
      }
      return outcome
    }
    return validationRef.current.seq === seq ? validationRef.current.outcome : null
  }, [])

  const ensureValidation = useCallback(async (target = null, expectedRef = null) => {
    const startSeq = activeSessionRef.current.seq
    const startMeta = metaRef.current
    const startRouteSlug = startMeta?.routeSlug || null
    const startUrlRef = startMeta?.urlRef || null
    const refToMatch = expectedRef ?? startUrlRef
    if (!refToMatch) return null
    if (expectedRef && startUrlRef && expectedRef !== startUrlRef) return null

    const isStillCurrent = () => (
      mountedRef.current
      && activeSessionRef.current.seq === startSeq
      && metaRef.current?.routeSlug === startRouteSlug
      && metaRef.current?.urlRef === startUrlRef
      && (
        target?.eventId == null
        || activeSessionRef.current.eventKey == null
        || activeSessionRef.current.eventKey === String(target.eventId)
      )
    )

    const existing = await awaitPendingValidation(target, refToMatch)
    if (!isStillCurrent()) return null

    const meta = metaRef.current
    const matchTarget = target || {
      slug: meta?.eventSlug,
      eventId: meta?.eventId,
      previousSlugs: meta?.previousSlugs,
      redirectedFrom: meta?.redirectedFrom,
    }
    if (validationMatchesTarget(existing, matchTarget, refToMatch)) {
      return existing
    }

    const nextEventId = target?.eventId ?? meta?.eventId ?? null
    const nextSlug = target?.slug || meta?.eventSlug || meta?.routeSlug || null
    const nextEventKey = nextEventId == null ? null : String(nextEventId)
    const nextVisitKey = `${meta?.routeSlug || ''}|${refToMatch}`

    if (!isStillCurrent()) return null

    const existingOp = operationRef.current
    const reuseSeq = !existingOp || existingOp.seq !== startSeq
    const runSeq = reuseSeq ? startSeq : startSeq + 1
    activeSessionRef.current = {
      visitKey: activeSessionRef.current.visitKey || nextVisitKey,
      eventKey: nextEventKey ?? activeSessionRef.current.eventKey,
      seq: runSeq,
    }

    const op = {
      seq: runSeq,
      visitKey: activeSessionRef.current.visitKey,
      ref: refToMatch,
      eventId: nextEventId,
      promise: null,
      settled: false,
      outcome: null,
    }
    const rawPromise = capturePromoterRef(`?ref=${encodeURIComponent(refToMatch)}`, nextSlug, {
      eventId: nextEventId,
      previousSlugs: target?.previousSlugs ?? meta?.previousSlugs ?? null,
      redirectedFrom: target?.redirectedFrom ?? meta?.redirectedFrom ?? null,
      carried: meta?.carried ?? null,
      apiClient,
      onValidated: outcome => {
        op.settled = true
        op.outcome = outcome
      },
    })
    op.promise = Promise.resolve(rawPromise).then(outcome => {
      op.settled = true
      op.outcome = outcome
      return outcome
    })
    operationRef.current = op

    const outcome = await op.promise
    if (
      !mountedRef.current
      || activeSessionRef.current.seq !== runSeq
      || operationRef.current !== op
      || metaRef.current?.routeSlug !== startRouteSlug
      || metaRef.current?.urlRef !== startUrlRef
    ) {
      return null
    }
    validationRef.current = { seq: runSeq, outcome }
    setValidationState({ seq: runSeq, outcome })
    return outcome
  }, [apiClient, awaitPendingValidation])

  return {
    urlRef,
    validation: activeValidation,
    getLatestValidation,
    awaitPendingValidation,
    ensureValidation,
  }
}
