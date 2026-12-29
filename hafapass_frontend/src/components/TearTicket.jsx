import { useRef, useState } from 'react'
import { QRCodeSVG } from 'qrcode.react'
import HafaPassMark from './HafaPassMark'
import './TearTicket.css'

const RIP_AT = 46 // px of pull before the stub gives

/**
 * A paper ticket over a phone. Tap the stub, or pull it, and the ticket lands
 * on the phone as the QR you show at the door. The QR is a sample: it opens
 * the public events page and is never an entry code.
 */
export default function TearTicket({ art, title, date, time, place, ticketType, sample = true, qrValue, labels, className = '' }) {
  const [state, setState] = useState('paper')
  const root = useRef(null)
  const drag = useRef(null)
  const again = useRef(null)

  const tear = () => {
    setState('torn')
    requestAnimationFrame(() => again.current?.focus({ preventScroll: true }))
  }
  const setPull = degrees => root.current?.style.setProperty('--pull', `${degrees}deg`)

  const onPointerDown = event => {
    if (event.pointerType === 'mouse' && event.button !== 0) return
    drag.current = { x: event.clientX, y: event.clientY, moved: false }
    event.currentTarget.setPointerCapture?.(event.pointerId)
  }
  const onPointerMove = event => {
    if (!drag.current) return
    const pull = Math.hypot(event.clientX - drag.current.x, event.clientY - drag.current.y)
    if (pull > 6) { drag.current.moved = true; root.current.dataset.dragging = 'true' }
    setPull(Math.min(12, pull * 0.2))
    if (pull > RIP_AT) { drag.current = null; delete root.current.dataset.dragging; tear() }
  }
  const onPointerEnd = () => {
    if (!drag.current) return
    drag.current = null
    delete root.current.dataset.dragging
    setPull(0)
  }

  return (
    <div className={className}>
      <div ref={root} className="tt" data-state={state} data-testid="tear-ticket">
        <div className="tt-phone" aria-hidden="true">
          <div className="tt-screen">
            <div className="tt-bar"><HafaPassMark /> HåfaPass <span>{sample ? labels.sample : ''}</span></div>
            <p className="tt-wait">{labels.wait}</p>
            <div className="tt-app">
              <img className="tt-art" src={art} alt="" width="1120" height="630" />
              <div className="tt-valid">{labels.valid}</div>
              <div className="tt-qr"><QRCodeSVG value={qrValue} level="M" marginSize={0} fgColor="#032827" /></div>
              <p className="tt-type font-display">{ticketType}</p>
              <div className="tt-event"><b>{title}</b>{[date, time].filter(Boolean).join(' · ')}</div>
            </div>
          </div>
        </div>
        <div className="tt-paper" inert={state === 'torn' ? '' : undefined}>
          <div className="tt-face">
            <img className="tt-art" src={art} alt="" width="1120" height="630" />
            <div className="tt-body">
              <p className="tt-title font-display">{title}</p>
              <p className="tt-facts"><span>{date}{time && <><br />{time}</>}</span><span>{place}</span></p>
            </div>
          </div>
          <button type="button" className="tt-stub font-display" aria-label={labels.tearLabel}
            onClick={tear} onPointerDown={onPointerDown} onPointerMove={onPointerMove} onPointerUp={onPointerEnd} onPointerCancel={onPointerEnd}>
            {labels.tear}<small aria-hidden="true" className="font-sans">{labels.stubNote}</small>
          </button>
        </div>
      </div>
      <p role="status" className="sr-only">{state === 'torn' ? labels.done : ''}</p>
      <div className="flex min-h-11 items-center justify-center">
        <button ref={again} type="button" onClick={() => { setPull(0); setState('paper') }}
          className={`tt-again inline-flex min-h-11 items-center rounded-lg px-3 text-[0.9375rem] font-semibold underline underline-offset-4 ${state === 'torn' ? '' : 'invisible'}`}>{labels.again}</button>
      </div>
    </div>
  )
}
