import { useCallback, useEffect, useRef, useState } from 'react'
import {
  capturePromoterRef,
  createPartnerRefHandoff,
  isExpiredPartnerRefCarry,
  isMatchingUnresolvedPartnerRefCarry,
  parsePromoterRef,
  registerPartnerRefOperation,
  rememberEventPartnerSlugs,
  resolvePartnerRefHandoff,
  validationMatchesTarget,
} from '../utils/marketplaceAttribution'

// Shared partner referral validation lifecycle for EventDetailPage,
// CheckoutWaitingRoomPage, and CheckoutPage.
// Keeps one reusable in-flight/settled validation operation per active
// (routeSlug, urlRef) visit across StrictMode effect cleanup/replay,
// internal Reserve/waiting-room handoffs, and asynchronous event_id or
// slug-alias resolution, while isolating stale responses and continuations
// across navigations.
export default function usePartnerRefValidation({
  search,
  routeSlug,
  eventSlug = null,
  eventId = null,
  previousSlugs = null,
  redirectedFrom = null,
  carried = null,
  handoff = null,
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
    handoff,
  }

  const mountedRef = useRef(true)
  useEffect(() => {
    mountedRef.current = true
    return () => {
      mountedRef.current = false
    }
  }, [])

  const [validationState, setValidationState] = useState({ seq: 0, outcome: null, handoff: null })
  const validationRef = useRef({ seq: 0, outcome: null })
  const operationRef = useRef(null)

  const createOperation = useCallback((seq, opVisitKey, target, refToMatch, incomingCarried, incomingHandoff) => {
    const opTarget = {
      slug: target.slug,
      eventId: target.eventId,
      previousSlugs: target.previousSlugs,
      redirectedFrom: target.redirectedFrom,
    }
    const adoptableRecord = !incomingCarried || !isExpiredPartnerRefCarry(incomingCarried, opTarget, refToMatch)
      ? resolvePartnerRefHandoff(incomingHandoff, opTarget, refToMatch)
      : null

    if (adoptableRecord) {
      const adoptedEventId = adoptableRecord.eventId ?? target.eventId ?? null
      const created = {
        seq,
        visitKey: opVisitKey,
        ref: refToMatch,
        eventId: adoptedEventId,
        handoff: createPartnerRefHandoff({
          id: adoptableRecord.id,
          ref: adoptableRecord.ref,
          eventId: adoptedEventId,
          slug: adoptableRecord.eventSlug || target.slug || target.routeSlug,
        }),
        record: adoptableRecord,
        promise: null,
        settled: adoptableRecord.settled,
        outcome: adoptableRecord.outcome,
      }
      created.promise = adoptableRecord.promise.then(outcome => {
        created.settled = true
        created.outcome = outcome
        return outcome
      })
      return created
    }

    const created = {
      seq,
      visitKey: opVisitKey,
      ref: refToMatch,
      eventId: target.eventId ?? null,
      handoff: null,
      record: null,
      promise: null,
      settled: false,
      outcome: null,
    }
    const rawPromise = capturePromoterRef(`?ref=${encodeURIComponent(refToMatch)}`, target.slug, {
      eventId: target.eventId ?? null,
      previousSlugs: target.previousSlugs ?? null,
      redirectedFrom: target.redirectedFrom ?? null,
      carried: incomingCarried ?? null,
      handoff: incomingHandoff ?? null,
      apiClient,
      onValidated: outcome => {
        created.settled = true
        created.outcome = outcome
      },
    })
    const settledPromise = Promise.resolve(rawPromise).then(outcome => {
      created.settled = true
      created.outcome = outcome
      return outcome
    })
    created.promise = settledPromise
    if (apiClient && !created.settled) {
      const registered = registerPartnerRefOperation({
        ref: refToMatch,
        eventId: target.eventId ?? null,
        eventSlug: target.slug,
        routeSlug: target.routeSlug,
        previousSlugs: target.previousSlugs ?? null,
        redirectedFrom: target.redirectedFrom ?? null,
        promise: settledPromise,
      })
      if (registered) {
        created.record = registered
        created.handoff = createPartnerRefHandoff({
          id: registered.id,
          ref: registered.ref,
          eventId: registered.eventId,
          slug: registered.eventSlug,
        })
      }
    }
    return created
  }, [apiClient])

  useEffect(() => {
    if (validationRef.current.seq !== sessionSeq) {
      validationRef.current = { seq: sessionSeq, outcome: null }
    }
    if (!visitKey) {
      if (operationRef.current?.seq !== sessionSeq) operationRef.current = null
      setValidationState(prev => (
        prev.seq === sessionSeq && prev.outcome === null && prev.handoff === null
          ? prev
          : { seq: sessionSeq, outcome: null, handoff: null }
      ))
      return undefined
    }

    let op = operationRef.current
    if (!op || op.seq !== sessionSeq) {
      const meta = metaRef.current
      const created = createOperation(
        sessionSeq,
        visitKey,
        {
          slug: meta.eventSlug,
          routeSlug: meta.routeSlug,
          eventId: meta.eventId,
          previousSlugs: meta.previousSlugs,
          redirectedFrom: meta.redirectedFrom,
        },
        meta.urlRef,
        meta.carried,
        meta.handoff,
      )
      if (
        activeSessionRef.current.seq === sessionSeq
        && activeSessionRef.current.eventKey === null
        && created.eventId != null
      ) {
        activeSessionRef.current.eventKey = String(created.eventId)
      }
      operationRef.current = created
      op = created
    }

    const opHandoff = op.handoff || null
    const isSettled = op.settled || Boolean(op.record?.settled)
    const settledOutcome = op.settled ? op.outcome : op.record?.outcome
    let attached = true
    if (isSettled) {
      op.settled = true
      op.outcome = settledOutcome
      validationRef.current = { seq: sessionSeq, outcome: settledOutcome }
      setValidationState(prev => (
        prev.seq === sessionSeq && prev.outcome === settledOutcome && prev.handoff === opHandoff
          ? prev
          : { seq: sessionSeq, outcome: settledOutcome, handoff: opHandoff }
      ))
    } else {
      setValidationState(prev => (
        prev.seq === sessionSeq && prev.outcome === null && prev.handoff === opHandoff
          ? prev
          : { seq: sessionSeq, outcome: null, handoff: opHandoff }
      ))
      op.promise.then(outcome => {
        if (!attached || activeSessionRef.current.seq !== sessionSeq || operationRef.current !== op) return
        validationRef.current = { seq: sessionSeq, outcome }
        setValidationState({ seq: sessionSeq, outcome, handoff: opHandoff })
      })
    }

    return () => {
      attached = false
    }
  }, [visitKey, sessionSeq, createOperation])

  const currentOutcome = validationState.seq === sessionSeq ? validationState.outcome : null
  const activeValidation = validationMatchesTarget(currentOutcome, currentTarget, urlRef) ? currentOutcome : null
  const currentHandoff = validationState.seq === sessionSeq ? validationState.handoff : null
  const activeHandoff = currentHandoff && urlRef && resolvePartnerRefHandoff(currentHandoff, currentTarget, urlRef)
    ? createPartnerRefHandoff({
      id: currentHandoff.id,
      ref: urlRef,
      eventId: currentTarget.eventId ?? currentHandoff.eventId,
      slug: currentTarget.slug || currentHandoff.slug,
    })
    : null

  const getLatestValidation = useCallback(() => {
    const seq = activeSessionRef.current.seq
    if (validationRef.current.seq === seq && validationRef.current.outcome) {
      return validationRef.current.outcome
    }
    const op = operationRef.current
    if (op?.seq === seq) {
      if (op.settled) return op.outcome
      if (op.record?.settled) {
        op.settled = true
        op.outcome = op.record.outcome
        return op.outcome
      }
    }
    return null
  }, [])

  const getActiveHandoff = useCallback((target = null, expectedRef = null) => {
    const seq = activeSessionRef.current.seq
    const op = operationRef.current
    if (!op || op.seq !== seq || !op.handoff) return null
    const refToMatch = expectedRef ?? metaRef.current?.urlRef
    if (!refToMatch || op.ref !== refToMatch) return null
    const matchTarget = target || {
      slug: metaRef.current?.eventSlug,
      eventId: metaRef.current?.eventId,
      previousSlugs: metaRef.current?.previousSlugs,
      redirectedFrom: metaRef.current?.redirectedFrom,
    }
    const resolved = resolvePartnerRefHandoff(op.handoff, matchTarget, refToMatch)
    if (!resolved) return null
    return createPartnerRefHandoff({
      id: resolved.id,
      ref: resolved.ref,
      eventId: matchTarget.eventId ?? resolved.eventId,
      slug: matchTarget.slug || resolved.eventSlug,
    })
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
      const outcome = op.settled
        ? op.outcome
        : op.record?.settled
          ? op.record.outcome
          : await op.promise
      if (activeSessionRef.current.seq !== seq || operationRef.current !== op) return null
      op.settled = true
      op.outcome = outcome
      validationRef.current = { seq, outcome }
      if (mountedRef.current) {
        const opHandoff = op.handoff || null
        setValidationState(prev => (
          prev.seq === seq && prev.outcome === outcome && prev.handoff === opHandoff
            ? prev
            : { seq, outcome, handoff: opHandoff }
        ))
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

    const op = createOperation(
      runSeq,
      activeSessionRef.current.visitKey,
      {
        slug: nextSlug,
        routeSlug: meta?.routeSlug || null,
        eventId: nextEventId,
        previousSlugs: target?.previousSlugs ?? meta?.previousSlugs ?? null,
        redirectedFrom: target?.redirectedFrom ?? meta?.redirectedFrom ?? null,
      },
      refToMatch,
      meta?.carried ?? null,
      meta?.handoff ?? null,
    )
    operationRef.current = op

    const outcome = op.settled ? op.outcome : await op.promise
    if (
      !mountedRef.current
      || activeSessionRef.current.seq !== runSeq
      || operationRef.current !== op
      || metaRef.current?.routeSlug !== startRouteSlug
      || metaRef.current?.urlRef !== startUrlRef
    ) {
      return null
    }
    op.settled = true
    op.outcome = outcome
    validationRef.current = { seq: runSeq, outcome }
    setValidationState({ seq: runSeq, outcome, handoff: op.handoff || null })
    return outcome
  }, [awaitPendingValidation, createOperation])

  return {
    urlRef,
    validation: activeValidation,
    handoff: activeHandoff,
    getLatestValidation,
    getActiveHandoff,
    awaitPendingValidation,
    ensureValidation,
  }
}
