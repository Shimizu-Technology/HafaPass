import { useCallback, useEffect, useRef } from 'react'
import { eventEnd } from '../utils/eventEnd'
import useWhenPassed from './useWhenPassed'

// The API may repeat a public answer for 15 seconds, so asking any sooner
// could bring the ended event straight back.
const SETTLE_MS = 16_000
const RETRY_MS = 30_000
const MAX_RETRIES = 5

// A page that is gone or not allowed stays that way; a timeout, a busy server
// or a lost connection may clear.
const mayClear = error => {
  const status = error?.response?.status
  return !(status >= 400 && status < 500) || [408, 425, 429].includes(status)
}

/** Asks the server again once one of these events has ended while the page is
 *  open, and puts the answer in place without a loading state. `place` names what is
 *  being shown (a page, a filter), so a late answer for another is dropped.
 *  Returns the same refresh, for a caller that finds an event over by itself. */
export default function useEndedRefresh(events, place, load, apply) {
  const latest = useRef({})
  latest.current = { place, load, apply }
  const timer = useRef(null)
  const run = useRef(0)

  // A new place, or leaving the page, drops whatever was still on its way.
  useEffect(() => () => {
    run.current += 1
    clearTimeout(timer.current)
  }, [place])

  const refresh = useCallback(() => {
    clearTimeout(timer.current)
    run.current += 1
    const mine = run.current
    const ask = retriesLeft => Promise.resolve().then(() => latest.current.load())
      .then(response => { if (run.current === mine) latest.current.apply(response.data) })
      // What is shown stays, and it asks again in a while, a few times at most.
      .catch(error => {
        if (run.current === mine && retriesLeft > 0 && mayClear(error)) timer.current = setTimeout(() => ask(retriesLeft - 1), RETRY_MS)
      })
    ask(MAX_RETRIES)
  }, [])

  useWhenPassed(events.map(event => {
    const end = eventEnd(event)
    return end === null ? NaN : end + SETTLE_MS
  }), refresh)
  return refresh
}
