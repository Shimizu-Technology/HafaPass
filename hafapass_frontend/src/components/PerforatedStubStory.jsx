import { useEffect, useRef } from 'react'
import { useTranslation } from 'react-i18next'
import { CheckCircle2 } from 'lucide-react'
import useMotionOk from '../hooks/useMotionOk'
import { formatEventDate } from '../utils/eventTime'

// Deterministic 21x21 non-scannable QR pattern (three finder squares + data).
// Used both as a crisp vector SVG when settled and as scatter tiles on canvas.
const QR_SIZE = 21
const { QR_PATH, QR_TILES } = (() => {
  const tiles = []
  let path = ''
  const finder = (x, y) => [[0, 0], [14, 0], [0, 14]].find(([fx, fy]) => x >= fx && x < fx + 7 && y >= fy && y < fy + 7)
  let seed = 4219
  const rand = () => {
    seed = (seed * 1664525 + 1013904223) >>> 0
    return seed / 4294967296
  }
  for (let y = 0; y < QR_SIZE; y += 1) {
    for (let x = 0; x < QR_SIZE; x += 1) {
      const c = finder(x, y)
      const isFinder = Boolean(c)
      const on = c
        ? (x - c[0] === 0 || y - c[1] === 0 || x - c[0] === 6 || y - c[1] === 6 || (x - c[0] >= 2 && x - c[0] <= 4 && y - c[1] >= 2 && y - c[1] <= 4))
        : ((x * 7 + y * 13 + x * y) % 5 < 2)
      if (!on) continue
      path += `M${x} ${y}h1v1h-1z`
      const order = isFinder ? 0.05 + rand() * 0.15 : 0.18 + ((x + y) / (2 * QR_SIZE)) * 0.55 + rand() * 0.12
      tiles.push({
        gx: x,
        gy: y,
        isFinder,
        sx: x + (rand() - 0.5) * 14,
        sy: y + (rand() - 0.5) * 14,
        rot: (rand() - 0.5) * 2.4,
        start: Math.min(0.75, order),
        end: Math.min(0.98, order + 0.22),
      })
    }
  }
  return { QR_PATH: path, QR_TILES: tiles }
})()

const FOLLOW_MS = 80
const clamp01 = value => Math.min(1, Math.max(0, value))
const easeOut = t => 1 - Math.pow(1 - t, 3)
const easeInOut = t => (t < 0.5 ? 4 * t * t * t : 1 - Math.pow(-2 * t + 2, 3) / 2)

function sizeQrCanvas(canvas) {
  if (!canvas) return
  const rect = canvas.getBoundingClientRect()
  const dpr = Math.min(window.devicePixelRatio || 1, 3)
  const target = rect.width > 0 ? Math.round(rect.width * dpr) : 280
  if (canvas.width !== target || canvas.height !== target) {
    canvas.width = target
    canvas.height = target
  }
}

function drawQrCanvas(canvas, progress) {
  if (!canvas) return
  let ctx
  try { ctx = canvas.getContext('2d') } catch { return }
  if (!ctx) return
  const w = canvas.width
  const pad = Math.round(w * (1 / 23))
  const cell = (w - pad * 2) / QR_SIZE
  ctx.clearRect(0, 0, w, w)
  for (const tile of QR_TILES) {
    const t = clamp01((progress - tile.start) / (tile.end - tile.start))
    const e = easeInOut(t)
    const cx = pad + (tile.sx + (tile.gx - tile.sx) * e + 0.5) * cell
    const cy = pad + (tile.sy + (tile.gy - tile.sy) * e + 0.5) * cell
    const rot = tile.rot * (1 - easeOut(t))
    const scale = 0.65 + 0.35 * e
    const alpha = 0.18 + 0.82 * Math.min(1, t * 1.6)
    ctx.save()
    ctx.globalAlpha = alpha
    ctx.translate(cx, cy)
    if (rot !== 0) ctx.rotate(rot)
    ctx.fillStyle = t < 0.85 ? (tile.isFinder ? '#0b6563' : '#0d9e96') : '#0f172a'
    const s = cell * scale * 0.96
    ctx.fillRect(-s / 2, -s / 2, s, s)
    ctx.restore()
  }
}

/**
 * Scroll-scrubbed "Tear → Assemble QR → Admitted" story. It never pins: the
 * visitor's scroll drives it while the pass crosses the viewport (progress 0
 * as the pass's top enters, 1 once it sits in the upper half) and it reverses
 * on the way back. Live only on tall viewports (>= 680px) with motion allowed;
 * settles dead straight (0 deg) with a crisp vector SVG QR and zero lingering
 * will-change. The still version (reduced motion, short screens, first render)
 * is the finished pass.
 */
export default function PerforatedStubStory({ event }) {
  const { t } = useTranslation()
  const motionOk = useMotionOk({ shortScreen: 680 })
  const sectionRef = useRef(null)
  const visualRef = useRef(null)
  const stubRef = useRef(null)
  const perfRipRef = useRef(null)
  const scanBeamRef = useRef(null)
  const admitRef = useRef(null)
  const canvasRef = useRef(null)
  const svgRef = useRef(null)

  useEffect(() => {
    const section = sectionRef.current
    const visual = visualRef.current
    if (!section || !visual) return undefined

    const stepNodes = Array.from(section.querySelectorAll('.stub-story-step'))

    const renderAt = p => {
      const settled = p >= 0.98
      const rip = clamp01((p - 0.22) / 0.34)
      const tear = easeOut(clamp01((p - 0.28) / 0.42))
      const qrP = clamp01((p - 0.14) / 0.56)
      const scan = clamp01((p - 0.66) / 0.22)
      const admit = easeOut(clamp01((p - 0.80) / 0.16))

      if (perfRipRef.current) perfRipRef.current.style.transform = `scaleX(${rip.toFixed(3)})`
      if (stubRef.current) {
        const lift = Math.round(tear * 16)
        const tilt = (Math.sin(Math.PI * tear) * 2).toFixed(2)
        stubRef.current.style.transform = tear >= 1
          ? 'translate3d(0, 16px, 0)'
          : `translate3d(0, ${lift}px, 0) rotate(${tilt}deg)`
        stubRef.current.style.willChange = settled || !motionOk ? 'auto' : 'transform'
      }

      if (canvasRef.current && svgRef.current) {
        if (settled || !motionOk) {
          canvasRef.current.style.opacity = '0'
          svgRef.current.style.opacity = '1'
        } else {
          canvasRef.current.style.opacity = '1'
          svgRef.current.style.opacity = '0'
          drawQrCanvas(canvasRef.current, qrP)
        }
      }

      if (scanBeamRef.current) {
        if (!settled && scan > 0 && scan < 1) {
          scanBeamRef.current.style.opacity = String((Math.sin(scan * Math.PI) * 0.95).toFixed(3))
          scanBeamRef.current.style.transform = `translate3d(0, ${Math.round(scan * 128)}px, 0)`
          scanBeamRef.current.style.willChange = 'transform, opacity'
        } else {
          scanBeamRef.current.style.opacity = '0'
          scanBeamRef.current.style.willChange = 'auto'
        }
      }

      if (admitRef.current) {
        admitRef.current.style.opacity = String(admit.toFixed(3))
        admitRef.current.style.transform = admit >= 1
          ? 'none'
          : `translate3d(0, ${Math.round((1 - admit) * 8)}px, 0)`
      }

      const activeIdx = p < 0.34 ? 0 : p < 0.74 ? 1 : 2
      const stepVal = !motionOk ? 'done' : String(activeIdx + 1)
      if (section.dataset.step !== stepVal) section.dataset.step = stepVal
      stepNodes.forEach((el, idx) => {
        el.dataset.active = String(idx === activeIdx)
        el.dataset.done = String(!motionOk || idx < activeIdx || p >= 0.96)
      })
    }

    if (!motionOk) {
      section.dataset.mode = 'still'
      section.dataset.step = 'done'
      renderAt(1)
      return undefined
    }

    section.dataset.mode = 'live'
    sizeQrCanvas(canvasRef.current)

    // Finish once the whole pass is in view, or after half a viewport of
    // travel on short screens where the pass may be taller than that.
    const measureProgress = () => {
      const viewport = window.innerHeight || 1
      const { top, height } = visual.getBoundingClientRect()
      const travel = Math.min(viewport * 0.5, Math.max(viewport * 0.25, height + 32 - viewport * 0.08))
      return clamp01((viewport * 0.92 - top) / travel)
    }

    let target = measureProgress()
    let shown = target
    let raf = 0
    let last = 0
    renderAt(shown)

    const tick = now => {
      const step = 1 - Math.exp(-(now - last) / FOLLOW_MS)
      last = now
      shown += (target - shown) * step
      if (Math.abs(target - shown) < 0.0008) shown = target
      renderAt(shown)
      raf = shown === target ? 0 : requestAnimationFrame(tick)
    }

    const onScroll = () => {
      const next = measureProgress()
      if (next === target) return
      target = next
      if (!raf) {
        last = performance.now()
        raf = requestAnimationFrame(tick)
      }
    }

    const onResize = () => {
      sizeQrCanvas(canvasRef.current)
      renderAt(shown)
      onScroll()
    }

    window.addEventListener('scroll', onScroll, { passive: true })
    window.addEventListener('resize', onResize)
    return () => {
      cancelAnimationFrame(raf)
      window.removeEventListener('scroll', onScroll)
      window.removeEventListener('resize', onResize)
      section.dataset.mode = 'still'
      section.dataset.step = 'done'
    }
  }, [motionOk])

  const steps = [
    [t('pass.home.storyPickTitle'), t('pass.home.storyPickBody')],
    [t('pass.home.storyPassTitle'), t('pass.home.storyPassBody')],
    [t('pass.home.storyDoorTitle'), t('pass.home.storyDoorBody')],
  ]

  return (
    <section
      ref={sectionRef}
      data-testid="perforated-stub-story"
      data-photo-slot="home-door"
      data-mode={motionOk ? 'live' : 'still'}
      data-step="done"
      data-motion={motionOk ? 'on' : 'off'}
      aria-labelledby="stub-story-heading"
      className="stub-story mt-14 sm:mt-20"
    >
      <div className="stub-story-inner grid w-full items-center gap-10 md:grid-cols-[minmax(0,6fr)_minmax(0,5fr)] md:gap-16">
        <div>
          <p className="pass-label">{t('pass.home.storyKicker')}</p>
          <h2 id="stub-story-heading" className="pass-section-title mt-2 font-display">
            {t('pass.home.storyTitle')}
          </h2>
          <ol className="stub-story-steps mt-6 sm:mt-8">
            {steps.map(([title, body], index) => (
              <li
                key={title}
                className="stub-story-step flex gap-4 pb-4 pt-3.5"
                data-active={index === 2 ? 'true' : 'false'}
                data-done="true"
              >
                <span aria-hidden="true" className="stub-story-marker w-6 shrink-0 font-display text-3xl font-bold leading-none tabular-nums">
                  {index + 1}
                </span>
                <div className="min-w-0">
                  <h3 className="font-display text-xl font-bold leading-snug text-ink">{title}</h3>
                  <p className="stub-story-body mt-1 text-sm leading-relaxed text-ink-muted">{body}</p>
                </div>
              </li>
            ))}
          </ol>
        </div>

        <div ref={visualRef} data-testid="stub-story-visual" aria-hidden="true" className="mx-auto w-full max-w-[19rem] select-none pb-4">
          <div className="ticket stub-story-ticket ticket-shadow-light">
            <div className="ticket-notch ticket-top relative z-[2] !bg-brand-950 px-5 pb-4 pt-4 text-white sm:pb-5 sm:pt-5">
              <p className="text-xs font-semibold uppercase tracking-[0.12em] text-brand-200">{t('pass.home.storyDigitalPass')}</p>
              <p className="mt-1.5 font-display text-2xl font-bold leading-tight [overflow-wrap:anywhere]">
                {event?.title || t('pass.home.storyExampleEvent')}
              </p>
              {event?.starts_at && (
                <p className="mt-1 text-xs text-brand-100">
                  {formatEventDate(event.starts_at, event.timezone, { weekday: 'short', year: undefined })}
                </p>
              )}
              <div className="stub-perf-track">
                <div ref={perfRipRef} className="stub-perf-rip" style={{ transform: 'scaleX(1)' }} />
              </div>
            </div>
            <div
              ref={stubRef}
              data-testid="stub-story-stub"
              className="stub-story-stub-live ticket-notch ticket-stub relative z-[1] bg-white px-5 pb-4 pt-4 text-center sm:pb-5 sm:pt-5"
              style={{ transform: 'translate3d(0, 16px, 0)' }}
            >
              <div className="relative mx-auto h-32 w-32 overflow-hidden rounded-xl border border-perforation bg-white p-2 sm:h-40 sm:w-40">
                <canvas ref={canvasRef} width={280} height={280} className="block h-full w-full" style={{ opacity: 0 }} />
                <svg
                  ref={svgRef}
                  viewBox="-1 -1 23 23"
                  shapeRendering="crispEdges"
                  className="pointer-events-none absolute inset-2 h-[calc(100%-1rem)] w-[calc(100%-1rem)]"
                  style={{ opacity: 1 }}
                >
                  <path d={QR_PATH} fill="#032827" />
                </svg>
                <div ref={scanBeamRef} className="stub-scan-beam" style={{ opacity: 0 }} />
              </div>
              <p
                ref={admitRef}
                data-testid="stub-story-admitted"
                className="mx-auto mt-3 inline-flex items-center gap-2 rounded-md border-2 border-emerald-700 px-3 py-1 text-sm font-bold uppercase tracking-[0.12em] text-emerald-800"
                style={{ opacity: 1, transform: 'none' }}
              >
                <CheckCircle2 className="h-4 w-4" />
                {t('pass.home.storyAdmitted')}
              </p>
              <p className="mt-1.5 text-xs tabular-nums text-ink-muted">{t('pass.home.examplePass')}</p>
            </div>
          </div>
        </div>
      </div>
    </section>
  )
}
