import { useRef, useState } from 'react'
import { useTranslation } from 'react-i18next'
import { QRCodeSVG } from 'qrcode.react'
import HafaPassMark from './HafaPassMark'
import './TearTicket.css'

const RIP_AT = 46 // px of pull before the stub gives

/**
 * A paper ticket over a phone. Tap the stub, or pull it, and the ticket lands
 * on the phone as the QR you show at the door. The QR is a sample: it opens
 * the public events page and is never an entry code.
 */
export default function TearTicket({ cover, paper, stock, title, date, time, place, ticketType, qrValue, after = null, loading = false }) {
  const { t } = useTranslation()
  const label = key => t(`public.tear.${key}`)
  const [state, setState] = useState('paper')
  const root = useRef(null)
  const drag = useRef(null)
  const next = useRef(null)

  // Pulled or tapped, the page stays where it is. From the keyboard the next
  // action has to be on screen, because that is where the focus goes.
  const tear = (byKeyboard = false) => {
    setState('torn')
    requestAnimationFrame(() => next.current?.querySelector('a, button')?.focus({ preventScroll: !byKeyboard }))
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
    <div className="min-w-0">
      <div ref={root} className="tt" style={stock} data-stock={stock ? 'solid' : 'dyed'} data-state={state} data-loading={loading || undefined} data-testid="tear-ticket">
        <div className="tt-phone" aria-hidden="true">
          <div className="tt-screen">
            <div className="tt-bar"><HafaPassMark /> HåfaPass</div>
            <p className="tt-wait">{label('wait')}</p>
            <div className="tt-app">
              {paper}
              <div className="tt-art">{cover}</div>
              <div className="tt-valid">{label('ready')}</div>
              <div className="tt-qr"><QRCodeSVG value={qrValue} level="M" marginSize={0} fgColor="#032827" /></div>
              <p className="tt-type font-display">{ticketType}</p>
              <div className="tt-event"><b>{title}</b>{[date, time].filter(Boolean).join(' · ')}</div>
            </div>
          </div>
        </div>
        <p className="tt-sample">{label('sample')}</p>
        <div className="tt-paper" inert={state === 'torn' ? '' : undefined}>
          <div className="tt-face">
            {paper}
            <div className="tt-art">{cover}</div>
            <div className="tt-body">
              <p className="tt-title font-display">{title}</p>
              <p className="tt-facts"><span>{date}{time && <><br />{time}</>}</span><span>{place}</span></p>
            </div>
          </div>
          <button type="button" className="tt-stub font-display" aria-label={label('label')}
            onClick={event => tear(event.detail === 0)} onPointerDown={onPointerDown} onPointerMove={onPointerMove} onPointerUp={onPointerEnd} onPointerCancel={onPointerEnd}>
            {label('tear')}<small aria-hidden="true" className="font-sans">{label('note')}</small>
          </button>
        </div>
      </div>
      <p role="status" className="sr-only">{state === 'torn' ? label('done') : ''}</p>
      <div ref={next} className={`tt-next ${state === 'torn' ? '' : 'invisible'}`}>
        {after}
        <button type="button" onClick={() => { setPull(0); setState('paper') }} className="pp-link">{label('again')}</button>
      </div>
    </div>
  )
}
