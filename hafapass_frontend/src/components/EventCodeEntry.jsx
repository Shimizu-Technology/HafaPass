import { useState } from 'react'
import { useTranslation } from 'react-i18next'
import { Check, Tag, X } from 'lucide-react'
import { MAX_LOOKUP_CODE_LENGTH } from '../utils/marketplaceAttribution'

const ERROR_KEYS = {
  not_found: 'eventCodes.notFound',
  inactive: 'eventCodes.inactive',
  not_started: 'eventCodes.notStarted',
  expired: 'eventCodes.expired',
  used_up: 'eventCodes.usedUp',
}

// Shows the code from an /events/:slug?code=X link (or one typed here):
// what it unlocked or why it can't be used. The event page stays usable
// either way; applying or removing a code only changes the ?code= query.
export default function EventCodeEntry({ appliedCode, acceptsCodes, ticketTypes, onApply, onRemove, onRetry, throttled = false, failedCode = null }) {
  const { t } = useTranslation()
  const [open, setOpen] = useState(false)
  const [value, setValue] = useState('')

  // The lookup itself failed (slow network or a server error): the public
  // tickets stay on the page and the buyer can ask again.
  if (failedCode && !throttled) {
    return (
      <div role="alert" className="mt-3 rounded-xl border border-danger-200 bg-danger-50 p-3 text-sm text-danger-800">
        <p className="[overflow-wrap:anywhere]">{t('eventCodes.lookupFailed', { code: failedCode })}</p>
        <div className="mt-1 flex flex-wrap gap-x-4">
          <button type="button" onClick={onRetry} className="min-h-11 font-semibold underline">{t('eventCodes.retry')}</button>
          <button type="button" onClick={onRemove} className="min-h-11 font-semibold underline">{t('eventCodes.remove')}</button>
        </div>
      </div>
    )
  }

  if (appliedCode?.valid && !throttled) {
    const unlocked = (ticketTypes || []).filter(type => appliedCode.unlocked_ticket_type_ids?.includes(type.id)).map(type => type.name)
    return (
      <div role="status" className="mb-3 flex min-w-0 items-start justify-between gap-3 rounded-xl border border-success-200 bg-success-50 p-3">
        <div className="flex min-w-0 items-start gap-2">
          <Check aria-hidden="true" className="mt-0.5 h-4 w-4 shrink-0 text-success-700" />
          <div className="min-w-0 text-sm">
            <p className="font-semibold text-success-900 [overflow-wrap:anywhere]">{t('eventCodes.applied', { code: appliedCode.code })}</p>
            {unlocked.length > 0 && <p className="text-success-800 [overflow-wrap:anywhere]">{t('eventCodes.unlocked', { names: unlocked.join(', ') })}</p>}
            {appliedCode.description && <p className="text-success-800">{t('eventCodes.discountAtCheckout', { discount: appliedCode.description })}</p>}
          </div>
        </div>
        <button type="button" onClick={onRemove} aria-label={t('eventCodes.remove')} className="inline-flex min-h-11 min-w-11 shrink-0 items-center justify-center rounded-lg text-success-800 hover:text-success-950">
          <X aria-hidden="true" className="h-4 w-4" />
        </button>
      </div>
    )
  }

  const error = throttled ? t('eventCodes.tooManyAttempts')
    : appliedCode && !appliedCode.valid ? t(ERROR_KEYS[appliedCode.error_code] || 'eventCodes.notFound', { code: appliedCode.code })
      : null
  if (!acceptsCodes && !error) return null

  const submit = submitEvent => {
    submitEvent.preventDefault()
    const code = value.trim().toUpperCase()
    if (code) onApply(code)
  }

  return (
    <div className="mt-3">
      {error && <p role="alert" className="mb-2 rounded-xl border border-danger-200 bg-danger-50 p-3 text-sm text-danger-800 [overflow-wrap:anywhere]">{error}</p>}
      {open || error ? (
        <form onSubmit={submit} className="flex min-w-0 gap-2">
          <label htmlFor="event-code" className="sr-only">{t('eventCodes.label')}</label>
          <input id="event-code" value={value} onChange={changeEvent => setValue(changeEvent.target.value.toUpperCase())}
            autoComplete="off" autoCapitalize="characters" spellCheck="false" maxLength={MAX_LOOKUP_CODE_LENGTH}
            placeholder={t('checkout.enterCode')} className="input min-w-0 flex-1 !py-2.5 text-base uppercase" />
          <button type="submit" disabled={!value.trim()} className="btn-primary shrink-0 !px-4 !py-2.5 text-sm">{t('checkout.apply')}</button>
        </form>
      ) : (
        <button type="button" onClick={() => setOpen(true)} className="inline-flex min-h-11 items-center gap-1.5 text-sm font-medium text-brand-800 hover:text-brand-900">
          <Tag aria-hidden="true" className="h-3.5 w-3.5" /> {t('eventCodes.haveCode')}
        </button>
      )}
    </div>
  )
}
