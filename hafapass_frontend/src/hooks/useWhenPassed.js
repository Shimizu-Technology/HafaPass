import { useEffect, useRef, useState } from 'react'
import { getServerNow } from '../utils/serverClock'

// Look again at least once a minute, so a laptop that slept is never far off.
const MAX_WAIT_MS = 60_000

/** Renders again, and calls onPassed, each time one of these moments (in
 *  milliseconds) goes by while the page is open. A phone that was asleep
 *  catches up as soon as the page is looked at again. */
export default function useWhenPassed(moments, onPassed) {
  const latest = useRef(onPassed)
  latest.current = onPassed
  const [passed, setPassed] = useState(0)
  const ahead = [...new Set(moments.filter(Number.isFinite))].sort((a, b) => a - b).join()

  useEffect(() => {
    const next = ahead.split(',').filter(Boolean).map(Number).find(at => at > getServerNow())
    if (next === undefined) return undefined
    let timer
    let done = false
    const check = () => {
      if (done) return
      clearTimeout(timer)
      const wait = next - getServerNow()
      if (wait > 0) {
        timer = setTimeout(check, Math.min(Math.ceil(wait), MAX_WAIT_MS))
        return
      }
      done = true
      setPassed(count => count + 1)
      latest.current?.()
    }
    const looked = () => { if (!document.hidden) check() }
    window.addEventListener('focus', looked)
    window.addEventListener('pageshow', looked)
    document.addEventListener('visibilitychange', looked)
    check()
    return () => {
      done = true
      clearTimeout(timer)
      window.removeEventListener('focus', looked)
      window.removeEventListener('pageshow', looked)
      document.removeEventListener('visibilitychange', looked)
    }
  }, [ahead, passed])
}
