import { render, screen } from '@testing-library/react'
import { expect, it, vi } from 'vitest'
import usePageTurn from './usePageTurn'

function Results({ place = 'a', page, loadedPage }) {
  const ref = usePageTurn(place, page, loadedPage)
  return <h2 ref={ref} tabIndex={-1}>Upcoming events</h2>
}

it('leaves the first view alone, then brings each new page of results to the top', () => {
  const scroll = vi.fn()
  Element.prototype.scrollIntoView = scroll
  const view = render(<Results page={1} />)
  view.rerender(<Results page={1} loadedPage={1} />)
  expect(scroll).not.toHaveBeenCalled()
  view.rerender(<Results page={2} loadedPage={1} />)
  expect(scroll).toHaveBeenCalledOnce()
  expect(screen.getByRole('heading')).not.toHaveFocus()
  view.rerender(<Results page={2} loadedPage={2} />)
  expect(screen.getByRole('heading')).toHaveFocus()
  // Another organizer is a new place, not a new page.
  scroll.mockClear()
  view.rerender(<Results place="b" page={1} loadedPage={2} />)
  view.rerender(<Results place="b" page={1} loadedPage={1} />)
  expect(scroll).not.toHaveBeenCalled()
  delete Element.prototype.scrollIntoView
})
