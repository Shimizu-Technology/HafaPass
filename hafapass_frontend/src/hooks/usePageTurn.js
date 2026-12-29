import { useLayoutEffect, useRef } from 'react'

/** Turning a page of results starts at the top of the new results, for the eye
 *  and for the keyboard. Put the ref on the results (and on their loading
 *  state); the first view of a place is left where the visitor put it. */
export default function usePageTurn(place, page, loadedPage) {
  const target = useRef(null)
  const seen = useRef({ place, page })
  const loaded = loadedPage === page
  useLayoutEffect(() => {
    if (seen.current.place !== place) seen.current = { place, page }
    if (seen.current.page === page) return
    target.current?.scrollIntoView?.({ block: 'start', behavior: 'instant' })
    if (!loaded) return
    seen.current = { place, page }
    target.current?.focus({ preventScroll: true })
  }, [place, page, loaded])
  return target
}
