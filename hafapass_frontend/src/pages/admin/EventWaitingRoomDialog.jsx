import { useEffect, useId, useRef, useState } from 'react'
import { useTranslation } from 'react-i18next'
import apiClient from '../../api/client'
import Dialog from '../../components/Dialog'

export default function EventWaitingRoomDialog({ event, beginRequest, onClose }) {
  const { t } = useTranslation()
  const titleId = useId()
  const path = `/admin/events/${event.id}/waiting_room`
  const [configuration, setConfiguration] = useState(null)
  const [draft, setDraft] = useState(null)
  const [error, setError] = useState('')
  const [notice, setNotice] = useState('')
  const [saving, setSaving] = useState(false)
  const savedRevision = useRef(0)

  useEffect(() => {
    let active = true
    let request, timer
    const refresh = async () => {
      request = beginRequest()
      if (!request) return

      const revision = savedRevision.current
      try {
        const { data } = await apiClient.get(path, request.config)
        if (active && request.current() && revision === savedRevision.current) {
          setConfiguration(data)
          setError(previous => previous === 'loadError' ? '' : previous)
        }
      } catch (failure) {
        if (active && request.current() && !request.handleError(failure)) setError(previous => previous || 'loadError')
      } finally {
        request.release()
        if (active) timer = setTimeout(refresh, 5_000)
      }
    }
    void refresh()
    return () => { active = false; request?.abort(); clearTimeout(timer) }
  }, [beginRequest, path])

  const settings = draft || configuration
  const save = async change => {
    change.preventDefault()
    if (!settings || saving) return
    const request = beginRequest()
    if (!request) return
    setSaving(true)
    setNotice('')
    setError('')
    try {
      const { data } = await apiClient.patch(path, {
        enabled: settings.enabled,
        admissions_per_second: Number(settings.admissions_per_second),
      }, request.config)
      if (!request.current()) return
      savedRevision.current += 1
      setConfiguration(data)
      setDraft(null)
      setNotice('saved')
    } catch (failure) {
      if (request.current() && !request.handleError(failure)) setError('saveError')
    } finally {
      request.release()
      if (request.current()) setSaving(false)
    }
  }

  return <Dialog labelledBy={titleId} busy={saving} onClose={onClose} className="max-w-lg">
    <h2 id={titleId} className="text-xl font-semibold text-neutral-950">{t('checkoutWaitingRoom.title')}</h2>
    <p className="mt-1 break-words text-neutral-700">{event.title}</p>
    {error && <p role="alert" className="mt-3 text-sm text-red-700">{t(`checkoutWaitingRoom.${error}`)}</p>}
    <p role="status" className={notice ? 'mt-3 text-sm text-green-800' : 'sr-only'}>{notice ? t('checkoutWaitingRoom.saved') : ''}</p>
    {settings ? <form onSubmit={save} className="mt-5 space-y-4">
      <fieldset disabled={saving} className="space-y-4">
        <label className="flex min-h-11 items-center gap-3">
          <input type="checkbox" className="h-5 w-5 accent-brand-700" checked={settings.enabled}
            onChange={change => setDraft({ ...settings, enabled: change.target.checked })} />
          {t('checkoutWaitingRoom.enable')}
        </label>
        <p className="text-sm text-neutral-700">{t('checkoutWaitingRoom.enablingEffect')}</p>
        <label className="block text-sm font-semibold">
          {t('checkoutWaitingRoom.rate')}
          <input type="number" min="1" max="30" step="1" required inputMode="numeric"
            className="input mt-1 w-32 text-base tabular-nums" value={settings.admissions_per_second}
            onChange={change => setDraft({ ...settings, admissions_per_second: change.target.value })} />
        </label>
      </fieldset>
      <dl className="grid grid-cols-3 gap-2 rounded-xl bg-neutral-50 p-3 text-sm">
        {['waiting', 'admitted', 'completed'].map(key => <div key={key}>
          <dt className="text-neutral-700">{t(`checkoutWaitingRoom.${key}`)}</dt>
          <dd className="font-semibold tabular-nums">{configuration[key]}</dd>
        </div>)}
      </dl>
      <div className="flex flex-wrap justify-end gap-2">
        <button type="button" className="btn-secondary" disabled={saving} onClick={onClose}>{t('checkoutWaitingRoom.close')}</button>
        <button type="submit" className="btn-primary" disabled={saving || !draft}>
          {t(saving ? 'checkoutWaitingRoom.saving' : 'checkoutWaitingRoom.save')}
        </button>
      </div>
    </form> : !error && <p role="status" className="mt-4 text-sm text-neutral-700">{t('checkoutWaitingRoom.loading')}</p>}
  </Dialog>
}
