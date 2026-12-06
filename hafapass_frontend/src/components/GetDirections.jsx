import { useEffect, useId, useRef, useState } from 'react'
import { createPortal } from 'react-dom'
import { useTranslation } from 'react-i18next'
import { Check, ChevronDown, Copy, ExternalLink, MapPin, Navigation, X } from 'lucide-react'
import { buildDirectionsOptions, buildDirectionsUrls, extractVenueFields, hasDirections } from '../utils/directions'

async function copyTextToClipboard(text) {
  if (typeof navigator !== 'undefined' && navigator.clipboard?.writeText) {
    await navigator.clipboard.writeText(text)
    return true
  }
  if (typeof document === 'undefined') return false
  const area = document.createElement('textarea')
  area.value = text
  area.setAttribute('readonly', '')
  area.style.position = 'fixed'
  area.style.opacity = '0'
  document.body.appendChild(area)
  area.select()
  try {
    return document.execCommand('copy')
  } finally {
    area.remove()
  }
}

export default function GetDirections({
  event,
  location,
  compact = false,
  tone = 'light',
  className = '',
  open: controlledOpen,
  onOpenChange,
  returnFocusRef,
}) {
  const { t, i18n } = useTranslation()
  const target = location || event
  const locale = i18n?.resolvedLanguage || i18n?.language
  const [uncontrolledOpen, setUncontrolledOpen] = useState(false)
  const isControlled = controlledOpen !== undefined
  const open = isControlled ? Boolean(controlledOpen) : uncontrolledOpen
  const setOpen = (next) => {
    if (!isControlled) setUncontrolledOpen(next)
    onOpenChange?.(next)
  }
  const [copyStatus, setCopyStatus] = useState('idle') // 'idle' | 'copied' | 'error'
  const titleId = useId()
  const triggerRef = useRef(null)
  const panelRef = useRef(null)
  const firstItemRef = useRef(null)
  const wasOpenRef = useRef(false)
  const setOpenRef = useRef(setOpen)
  useEffect(() => {
    setOpenRef.current = setOpen
  })

  useEffect(() => {
    if (wasOpenRef.current && !open) {
      const returnTarget = returnFocusRef?.current?.isConnected
        ? returnFocusRef.current
        : triggerRef.current
      if (returnTarget?.isConnected) returnTarget.focus()
    }
    wasOpenRef.current = open
  }, [open, returnFocusRef])

  const eligible = hasDirections(target)
  const urls = eligible ? buildDirectionsUrls(target, { locale }) : null
  const options = eligible ? buildDirectionsOptions(target, undefined, { locale }) : []
  const { name, address } = extractVenueFields(target)

  useEffect(() => {
    if (!open) return undefined
    const previousOverflow = document.body.style.overflow
    document.body.style.overflow = 'hidden'
    const focusTimer = requestAnimationFrame(() => {
      ;(firstItemRef.current || panelRef.current)?.focus()
    })

    const getFocusables = () => {
      if (!panelRef.current) return []
      return [...panelRef.current.querySelectorAll('a[href], button:not([disabled])')]
    }

    const onKeyDown = (e) => {
      if (e.key === 'Escape') {
        e.preventDefault()
        setOpenRef.current(false)
        return
      }
      const items = getFocusables()
      if (!items.length) return
      const index = items.indexOf(document.activeElement)
      if (e.key === 'Tab') {
        if (e.shiftKey && (index <= 0)) {
          e.preventDefault()
          items.at(-1).focus()
        } else if (!e.shiftKey && index === items.length - 1) {
          e.preventDefault()
          items[0].focus()
        }
      } else if (e.key === 'ArrowDown') {
        e.preventDefault()
        items[(index + 1 + items.length) % items.length].focus()
      } else if (e.key === 'ArrowUp') {
        e.preventDefault()
        items[(index - 1 + items.length) % items.length].focus()
      }
    }

    document.addEventListener('keydown', onKeyDown)
    return () => {
      cancelAnimationFrame(focusTimer)
      document.removeEventListener('keydown', onKeyDown)
      document.body.style.overflow = previousOverflow
      setCopyStatus('idle')
    }
  }, [open])

  if (!eligible || !urls) return null

  const handleCopy = async () => {
    try {
      const ok = await copyTextToClipboard(urls.copyText)
      setCopyStatus(ok ? 'copied' : 'error')
    } catch {
      setCopyStatus('error')
    }
  }

  const triggerStyles = tone === 'dark'
    ? 'inline-flex min-h-11 items-center gap-2 rounded-xl border border-white/20 bg-white/10 px-4 py-2 text-sm font-semibold text-white transition-colors hover:bg-white/20 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-white focus-visible:ring-offset-2 focus-visible:ring-offset-neutral-950'
    : compact
      ? 'inline-flex min-h-11 items-center gap-1.5 rounded-lg px-2 py-2 text-sm font-semibold text-brand-800 transition-colors hover:bg-brand-50 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-focus focus-visible:ring-offset-2'
      : 'inline-flex min-h-11 items-center gap-2 rounded-xl border border-brand-200 bg-brand-50/70 px-3.5 py-2 text-sm font-semibold text-brand-900 transition-colors hover:bg-brand-100 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-focus focus-visible:ring-offset-2'

  const sheet = open ? (
    <div
      className="fixed inset-0 z-[80] flex items-end justify-center bg-black/50 sm:items-center sm:p-4"
      onClick={(e) => { if (e.target === e.currentTarget) setOpen(false) }}
    >
      <div
        ref={panelRef}
        role="dialog"
        aria-modal="true"
        aria-labelledby={titleId}
        tabIndex={-1}
        className="w-full max-w-md rounded-t-2xl bg-white p-5 pb-6 shadow-float sm:rounded-2xl sm:p-6"
      >
        <div className="flex items-start justify-between gap-3">
          <div className="min-w-0">
            <h2 id={titleId} className="font-display text-lg font-bold text-neutral-950">
              {t('directions.getDirections')}
            </h2>
            {(name || address || urls.copyText) && (
              <p className="mt-1 flex items-start gap-1.5 text-sm text-neutral-600 [overflow-wrap:anywhere]">
                <MapPin aria-hidden="true" className="mt-0.5 h-4 w-4 shrink-0 text-brand-700" />
                <span>{urls.copyText}</span>
              </p>
            )}
          </div>
          <button
            type="button"
            onClick={() => setOpen(false)}
            aria-label={t('directions.close')}
            className="inline-flex min-h-11 min-w-11 shrink-0 items-center justify-center rounded-xl text-neutral-500 transition-colors hover:bg-neutral-100 hover:text-neutral-900 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-focus"
          >
            <X aria-hidden="true" className="h-5 w-5" />
          </button>
        </div>

        <p className="mt-4 text-xs font-semibold uppercase tracking-wide text-neutral-500">
          {t('directions.chooseMapApp')}
        </p>

        <div className="mt-2 space-y-2">
          {options.map((option, index) => (
            <a
              key={option.id}
              ref={index === 0 ? firstItemRef : undefined}
              href={option.href}
              target="_blank"
              rel="noopener noreferrer"
              onClick={() => setOpen(false)}
              className="flex min-h-12 w-full items-center justify-between gap-3 rounded-xl border border-neutral-200 bg-white px-4 py-3 text-base font-semibold text-neutral-900 transition-colors hover:border-brand-300 hover:bg-brand-50/50 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-focus focus-visible:ring-offset-2"
            >
              <span className="flex items-center gap-2.5">
                <Navigation aria-hidden="true" className="h-4 w-4 shrink-0 text-brand-700" />
                <span>{t(option.labelKey)}</span>
                <span className="sr-only"> ({t('directions.opensInNewTab')})</span>
              </span>
              <ExternalLink aria-hidden="true" className="h-4 w-4 shrink-0 text-neutral-400" />
            </a>
          ))}

          {urls.copyText && (
            <button
              type="button"
              onClick={handleCopy}
              className="flex min-h-12 w-full items-center justify-between gap-3 rounded-xl border border-neutral-200 bg-neutral-50 px-4 py-3 text-left text-base font-semibold text-neutral-900 transition-colors hover:bg-neutral-100 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-focus focus-visible:ring-offset-2"
            >
              <span className="flex items-center gap-2.5">
                {copyStatus === 'copied'
                  ? <Check aria-hidden="true" className="h-4 w-4 shrink-0 text-emerald-700" />
                  : <Copy aria-hidden="true" className="h-4 w-4 shrink-0 text-neutral-600" />}
                <span>
                  {copyStatus === 'copied'
                    ? t('directions.addressCopied')
                    : t('directions.copyAddress')}
                </span>
              </span>
            </button>
          )}
        </div>

        <div role="status" aria-live="polite" className="sr-only">
          {copyStatus === 'copied' ? t('directions.addressCopied') : copyStatus === 'error' ? t('directions.copyFailed') : ''}
        </div>
        {copyStatus === 'error' && (
          <p role="alert" className="mt-2 text-sm text-red-700">{t('directions.copyFailed')}</p>
        )}
      </div>
    </div>
  ) : null

  return (
    <>
      <button
        ref={triggerRef}
        type="button"
        aria-haspopup="dialog"
        aria-expanded={open}
        onClick={() => setOpen(true)}
        className={`${triggerStyles} ${className}`.trim()}
      >
        <Navigation aria-hidden="true" className="h-4 w-4 shrink-0" />
        <span>{t('directions.getDirections')}</span>
        <ChevronDown aria-hidden="true" className="h-3.5 w-3.5 shrink-0 opacity-75" />
      </button>
      {sheet && createPortal(sheet, document.body)}
    </>
  )
}
