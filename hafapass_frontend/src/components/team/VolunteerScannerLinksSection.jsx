import { Check, Copy, Link2, Maximize2, QrCode, Smartphone, Trash2, Users } from 'lucide-react'
import { QRCodeSVG } from 'qrcode.react'
import { useEffect, useId, useState } from 'react'
import { useTranslation } from 'react-i18next'
import Dialog from '../Dialog'
import { DEFAULT_EVENT_TIME_ZONE, formatEventDateTime } from '../../utils/eventTime'

const STATUS_TONE = {
  active: 'bg-emerald-50 text-emerald-800',
  revoked: 'bg-neutral-100 text-neutral-700',
  expired: 'bg-amber-50 text-amber-900',
  full: 'bg-amber-50 text-amber-900',
}

function toDatetimeLocalValue(isoString) {
  if (!isoString) return ''
  const date = new Date(isoString)
  if (Number.isNaN(date.getTime())) return ''
  const pad = value => String(value).padStart(2, '0')
  return `${date.getFullYear()}-${pad(date.getMonth() + 1)}-${pad(date.getDate())}T${pad(date.getHours())}:${pad(date.getMinutes())}`
}

export default function VolunteerScannerLinksSection({
  event,
  links = [],
  defaultExpiresAt,
  maxExpiresAt,
  locked = false,
  onCreateLink,
  onRevokeLink,
  onRevokeVolunteer,
}) {
  const { t } = useTranslation()
  const headingId = useId()
  const qrDialogTitleId = useId()
  const [label, setLabel] = useState('')
  const [maxUses, setMaxUses] = useState('')
  const [expiresAt, setExpiresAt] = useState('')
  const [creating, setCreating] = useState(false)
  const [sharedLink, setSharedLink] = useState(null)
  const [copied, setCopied] = useState(false)
  const [qrDialogOpen, setQrDialogOpen] = useState(false)
  const [sectionNotice, setSectionNotice] = useState(null)
  const [sectionError, setSectionError] = useState(null)
  const [now, setNow] = useState(Date.now)

  useEffect(() => {
    const currentNow = Date.now()
    const timestamps = []
    for (const link of links) {
      if (link.status !== 'revoked' && link.state !== 'revoked' && link.expires_at) {
        timestamps.push(Date.parse(link.expires_at))
      }
      for (const volunteer of link.volunteers || []) {
        const status = volunteer.status ?? volunteer.assignment_status
        if (status !== 'revoked' && volunteer.expires_at) timestamps.push(Date.parse(volunteer.expires_at))
      }
    }
    const nextExpiry = Math.min(...timestamps.filter(time => Number.isFinite(time) && time > currentNow))
    if (!Number.isFinite(nextExpiry)) return
    const timer = setTimeout(() => setNow(Date.now()), Math.min(nextExpiry - currentNow, 2_147_483_647))
    return () => clearTimeout(timer)
  }, [links, now])

  const effectiveLinkState = link => {
    if (link.status === 'revoked' || link.state === 'revoked') return 'revoked'
    const expiresMs = link.expires_at ? Date.parse(link.expires_at) : NaN
    if (Number.isFinite(expiresMs) && expiresMs <= now) return 'expired'
    if (link.state === 'full' || (link.max_uses != null && link.uses_count >= link.max_uses)) return 'full'
    return link.state || 'active'
  }

  const timezone = event?.timezone || DEFAULT_EVENT_TIME_ZONE
  const defaultExpiryText = defaultExpiresAt ? formatEventDateTime(defaultExpiresAt, timezone) : null
  const maxLocalInput = toDatetimeLocalValue(maxExpiresAt)

  const statusLabel = state => {
    switch (state) {
      case 'active': return t('scannerInvites.statusActive')
      case 'revoked': return t('scannerInvites.statusRevoked')
      case 'expired': return t('scannerInvites.statusExpired')
      case 'full': return t('scannerInvites.statusFull')
      default: return state
    }
  }

  const volunteerStatusMeta = volunteer => {
    const status = volunteer.status ?? volunteer.assignment_status
    const expiresMs = volunteer.expires_at ? Date.parse(volunteer.expires_at) : NaN
    const expired = Number.isFinite(expiresMs) && expiresMs <= now
    const isEffective = (volunteer.effective ?? volunteer.assignment_effective) && !expired
    if (status === 'revoked') {
      return { label: t('scannerInvites.volunteerRevoked'), tone: 'bg-neutral-100 text-neutral-700' }
    }
    if (!isEffective) {
      return { label: t('scannerInvites.volunteerEnded'), tone: 'bg-amber-50 text-amber-900' }
    }
    return { label: t('scannerInvites.volunteerActive'), tone: 'bg-emerald-50 text-emerald-800' }
  }

  const handleCreate = async submitEvent => {
    submitEvent.preventDefault()
    if (locked || creating) return
    setCreating(true)
    setSectionError(null)
    setSectionNotice(null)
    try {
      const payload = {}
      if (label.trim()) payload.label = label.trim()
      if (maxUses.trim()) payload.max_uses = Number(maxUses.trim())
      if (expiresAt) {
        const parsed = new Date(expiresAt)
        if (!Number.isNaN(parsed.getTime())) payload.expires_at = parsed.toISOString()
      }
      const created = await onCreateLink(payload)
      if (!created) return
      setLabel('')
      setMaxUses('')
      setExpiresAt('')
      setCopied(false)
      setSharedLink({
        id: created.id,
        label: created.label,
        joinUrl: created.join_url,
        expiresAt: created.expires_at,
        maxUses: created.max_uses,
      })
      setSectionNotice(t('scannerInvites.createdNotice'))
    } catch (requestError) {
      setSectionError(requestError?.response?.data?.error || requestError?.response?.data?.errors?.[0] || t('scannerInvites.createError'))
    } finally {
      setCreating(false)
    }
  }

  const handleCopy = async url => {
    try {
      await navigator.clipboard.writeText(url)
      setCopied(true)
    } catch {
      setCopied(false)
    }
  }

  const handleRevokeLink = async link => {
    setSectionError(null)
    setSectionNotice(null)
    try {
      const updated = await onRevokeLink(link)
      if (!updated) return
      if (sharedLink?.id === link.id) {
        setSharedLink(null)
        setQrDialogOpen(false)
      }
      setSectionNotice(t('scannerInvites.revokedLinkNotice'))
    } catch (requestError) {
      setSectionError(requestError?.response?.data?.error || t('scannerInvites.revokeError'))
    }
  }

  const handleRevokeVolunteer = async (link, volunteer) => {
    setSectionError(null)
    setSectionNotice(null)
    try {
      const outcome = await onRevokeVolunteer(link, volunteer)
      if (!outcome) return
      const revokedDevices = Number(outcome.revoked_devices_count || 0)
      setSectionNotice(
        revokedDevices > 0
          ? t('scannerInvites.volunteerRevokedWithDevicesNotice', { count: revokedDevices, name: volunteer.name })
          : t('scannerInvites.volunteerRevokedNotice', { name: volunteer.name }),
      )
    } catch (requestError) {
      setSectionError(requestError?.response?.data?.error || t('scannerInvites.revokeVolunteerError'))
    }
  }

  const disabled = locked || creating

  return (
    <section className="mt-6 rounded-2xl border border-neutral-200 bg-white p-5" aria-labelledby={headingId}>
      <div className="flex items-start gap-2.5">
        <QrCode aria-hidden="true" className="mt-0.5 h-5 w-5 shrink-0 text-brand-600" />
        <div className="min-w-0">
          <h2 id={headingId} className="font-semibold text-neutral-900">{t('scannerInvites.sectionTitle')}</h2>
          <p className="mt-1 text-sm text-content-muted">{t('scannerInvites.sectionSubtitle')}</p>
        </div>
      </div>

      {sectionError && (
        <p role="alert" className="mt-4 rounded-xl border border-red-200 bg-red-50 p-3 text-sm text-red-800">{sectionError}</p>
      )}
      {sectionNotice && (
        <p role="status" className="mt-4 rounded-xl border border-emerald-200 bg-emerald-50 p-3 text-sm text-emerald-900">{sectionNotice}</p>
      )}

      <form onSubmit={handleCreate} className="mt-4 space-y-4">
        <div className="grid gap-3 sm:grid-cols-2">
          <label className="block text-sm font-medium text-neutral-900">
            {t('scannerInvites.labelField')}
            <input
              type="text"
              maxLength={120}
              disabled={disabled}
              value={label}
              onChange={e => setLabel(e.target.value)}
              placeholder={t('scannerInvites.labelPlaceholder')}
              className="input mt-1"
              autoComplete="off"
            />
          </label>
          <label className="block text-sm font-medium text-neutral-900">
            {t('scannerInvites.maxUsesField')}
            <input
              type="number"
              min={1}
              max={500}
              step={1}
              inputMode="numeric"
              disabled={disabled}
              value={maxUses}
              onChange={e => setMaxUses(e.target.value)}
              placeholder={t('scannerInvites.maxUsesPlaceholder')}
              className="input mt-1"
            />
          </label>
        </div>

        <label className="block text-sm font-medium text-neutral-900">
          {t('scannerInvites.expiresAtField')}
          <input
            type="datetime-local"
            max={maxLocalInput || undefined}
            disabled={disabled}
            value={expiresAt}
            onChange={e => setExpiresAt(e.target.value)}
            className="input mt-1"
          />
          {defaultExpiryText && (
            <span className="mt-1 block text-xs font-normal text-content-muted">
              {t('scannerInvites.defaultExpiryHint', { time: defaultExpiryText })}
            </span>
          )}
        </label>

        <button type="submit" disabled={disabled} className="btn-primary w-full gap-2 sm:w-auto">
          <Link2 aria-hidden="true" className="h-4 w-4" />
          {creating ? t('scannerInvites.creatingButton') : t('scannerInvites.createButton')}
        </button>
      </form>

      {sharedLink?.joinUrl && (
        <div className="ph-no-capture mt-5 rounded-xl border border-emerald-200 bg-emerald-50/70 p-4">
          <div className="flex flex-col gap-4 sm:flex-row sm:items-start">
            <div className="flex w-full max-w-[216px] flex-col items-center self-center rounded-xl border border-neutral-200 bg-white p-3 shadow-xs sm:w-auto sm:self-start">
              <QRCodeSVG
                value={sharedLink.joinUrl}
                size={180}
                level="M"
                marginSize={3}
                bgColor="#ffffff"
                fgColor="#000000"
                className="h-auto w-full max-w-[180px]"
                role="img"
                aria-label={t('scannerInvites.qrAriaLabel', { event: event?.title || '' })}
              />
              <p className="mt-2 max-w-[12rem] text-center text-xs text-neutral-600">
                {t('scannerInvites.qrCaption')}
              </p>
              <button
                type="button"
                onClick={() => setQrDialogOpen(true)}
                className="btn-secondary mt-2 min-h-11 w-full gap-1.5 !px-3 !py-2 text-xs"
              >
                <Maximize2 aria-hidden="true" className="h-3.5 w-3.5" />
                {t('scannerInvites.enlargeQr')}
              </button>
            </div>

            <div className="min-w-0 flex-1 space-y-2.5">
              <div>
                <h3 className="text-sm font-semibold text-emerald-950">
                  {sharedLink.label || t('scannerInvites.sharePanelTitle')}
                </h3>
                <p className="mt-1 text-sm text-emerald-900">{t('scannerInvites.sharePanelSubtitle')}</p>
              </div>
              <div className="flex flex-col gap-2 sm:flex-row">
                <input
                  readOnly
                  value={sharedLink.joinUrl}
                  onFocus={e => e.target.select()}
                  aria-label={t('scannerInvites.linkInputLabel')}
                  className="input min-w-0 bg-white text-xs"
                />
                <button
                  type="button"
                  onClick={() => handleCopy(sharedLink.joinUrl)}
                  className="btn-secondary min-h-11 shrink-0 gap-2 !px-3 text-sm"
                >
                  {copied ? <Check aria-hidden="true" className="h-4 w-4 text-emerald-700" /> : <Copy aria-hidden="true" className="h-4 w-4" />}
                  {copied ? t('scannerInvites.copied') : t('scannerInvites.copyLink')}
                </button>
              </div>
              <p className="text-xs text-emerald-900/90">{t('scannerInvites.shareOnceNote')}</p>
              <button
                type="button"
                onClick={() => setSharedLink(null)}
                className="min-h-11 text-sm font-semibold text-emerald-900 underline"
              >
                {t('scannerInvites.dismiss')}
              </button>
            </div>
          </div>
        </div>
      )}

      <div className="mt-6 border-t border-neutral-100 pt-5">
        <h3 className="text-sm font-semibold text-neutral-900">{t('scannerInvites.activeLinksHeading')}</h3>
        {links.length === 0 ? (
          <p className="mt-2 text-sm text-content-muted">{t('scannerInvites.noLinksYet')}</p>
        ) : (
          <ul className="mt-3 space-y-3">
            {links.map(link => {
              const displayLabel = link.label || t('scannerInvites.untitledLink')
              const linkState = effectiveLinkState(link)
              const volunteers = link.volunteers || []
              const usesText = link.max_uses
                ? t('scannerInvites.usesCapped', { count: link.uses_count, max: link.max_uses })
                : t('scannerInvites.usesUnlimited', { count: link.uses_count })

              return (
                <li key={link.id} className="rounded-xl border border-neutral-200 p-4">
                  <div className="flex flex-col gap-3 sm:flex-row sm:items-start sm:justify-between">
                    <div className="min-w-0">
                      <div className="flex flex-wrap items-center gap-2">
                        <p className="font-medium text-neutral-900 [overflow-wrap:anywhere]">{displayLabel}</p>
                        <span className={`inline-flex shrink-0 items-center rounded-full px-2.5 py-0.5 text-xs font-semibold ${STATUS_TONE[linkState] || STATUS_TONE.revoked}`}>
                          {statusLabel(linkState)}
                        </span>
                      </div>
                      <p className="mt-1 text-sm text-content-muted">
                        <Users aria-hidden="true" className="mr-1 inline h-3.5 w-3.5" />
                        {usesText}
                      </p>
                      {link.expires_at && (
                        <p className="mt-0.5 text-xs text-content-muted">
                          {t('scannerInvites.expiresLabel', { time: formatEventDateTime(link.expires_at, timezone) })}
                        </p>
                      )}
                    </div>

                    {link.status === 'active' && (
                      <button
                        type="button"
                        disabled={disabled}
                        onClick={() => handleRevokeLink(link)}
                        aria-label={t('scannerInvites.revokeLinkAria', { label: displayLabel })}
                        className="btn-secondary min-h-11 shrink-0 gap-1.5 border-red-200 text-sm text-red-700 [@media(hover:hover)]:hover:bg-red-50"
                      >
                        <Trash2 aria-hidden="true" className="h-4 w-4" />
                        {t('scannerInvites.revokeLink')}
                      </button>
                    )}
                  </div>

                  <div className="mt-3 border-t border-neutral-100 pt-3">
                    <p className="text-xs font-semibold uppercase tracking-wide text-neutral-500">
                      {t('scannerInvites.joinedVolunteersHeading', { count: volunteers.length })}
                    </p>
                    {volunteers.length === 0 ? (
                      <p className="mt-1.5 text-sm text-content-muted">{t('scannerInvites.noVolunteersYet')}</p>
                    ) : (
                      <ul className="mt-2 divide-y divide-neutral-100">
                        {volunteers.map(volunteer => {
                          const meta = volunteerStatusMeta(volunteer)
                          const canRevoke = (volunteer.status ?? volunteer.assignment_status) !== 'revoked'
                          return (
                            <li
                              key={volunteer.redemption_id || volunteer.user_id}
                              className="flex flex-wrap items-center justify-between gap-2 py-2.5"
                            >
                              <div className="min-w-0 [overflow-wrap:anywhere]">
                                <div className="flex flex-wrap items-center gap-2">
                                  <span className="text-sm font-medium text-neutral-900">{volunteer.name}</span>
                                  <span className={`inline-flex items-center rounded-full px-2 py-0.5 text-xs font-semibold ${meta.tone}`}>
                                    {meta.label}
                                  </span>
                                  {volunteer.active_devices_count > 0 && (
                                    <span className="inline-flex items-center gap-1 rounded-full bg-brand-50 px-2 py-0.5 text-xs font-medium text-brand-800">
                                      <Smartphone aria-hidden="true" className="h-3 w-3" />
                                      {t('scannerInvites.activeDevices', { count: volunteer.active_devices_count })}
                                    </span>
                                  )}
                                </div>
                                {volunteer.email && volunteer.email !== volunteer.name && (
                                  <p className="text-xs text-content-muted">{volunteer.email}</p>
                                )}
                              </div>
                              {canRevoke && (
                                <button
                                  type="button"
                                  disabled={disabled}
                                  onClick={() => handleRevokeVolunteer(link, volunteer)}
                                  aria-label={t('scannerInvites.revokeVolunteerAria', { name: volunteer.name })}
                                  className="inline-flex min-h-11 items-center gap-1.5 rounded-lg px-3 text-sm font-medium text-red-700 [@media(hover:hover)]:hover:bg-red-50"
                                >
                                  <Trash2 aria-hidden="true" className="h-4 w-4" />
                                  {t('scannerInvites.revokeVolunteer')}
                                </button>
                              )}
                            </li>
                          )
                        })}
                      </ul>
                    )}
                  </div>
                </li>
              )
            })}
          </ul>
        )}
      </div>

      {qrDialogOpen && sharedLink?.joinUrl && (
        <Dialog labelledBy={qrDialogTitleId} onClose={() => setQrDialogOpen(false)} className="ph-no-capture max-w-sm text-center">
          <h2 id={qrDialogTitleId} className="text-lg font-bold text-neutral-950">
            {sharedLink.label || t('scannerInvites.qrDialogTitle')}
          </h2>
          <p className="mt-1 text-sm text-content-muted">
            {t('scannerInvites.qrDialogSubtitle', { event: event?.title || '' })}
          </p>
          <div className="ph-no-capture my-5 flex justify-center rounded-2xl border border-neutral-200 bg-white p-4">
            <QRCodeSVG
              value={sharedLink.joinUrl}
              size={260}
              level="M"
              marginSize={3}
              bgColor="#ffffff"
              fgColor="#000000"
              className="h-auto w-full max-w-[260px]"
              role="img"
              aria-label={t('scannerInvites.qrAriaLabel', { event: event?.title || '' })}
            />
          </div>
          <button
            type="button"
            onClick={() => setQrDialogOpen(false)}
            className="btn-primary min-h-11 w-full"
          >
            {t('scannerInvites.close')}
          </button>
        </Dialog>
      )}
    </section>
  )
}
