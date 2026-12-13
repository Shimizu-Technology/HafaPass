import { useTranslation } from 'react-i18next'
import { CheckCircle2, LogOut } from 'lucide-react'
import { birthDateCutoff } from '../../utils/scannerAgeRules'
import { formatGateTime } from '../../utils/reEntryRules'

export default function DoorScanCard({ ticket, verifying = false, preview = false, exitMode = false, badge = null, titleId, onConfirm, onCancel, onDeny, busy = false }) {
  const { t } = useTranslation()
  const waiverMissing = ticket?.waiver_signed === false
  const scope = ticket?.id_check_scope
  const cutoff = birthDateCutoff(scope)
  const checkId = ticket?.id_check_required === true
  const wristband = ticket?.id_check_covered === true
  const ageStep = checkId || wristband || ticket?.manual_id_check
  const storedAlert = ticket?.stored_door_alert_label ||
    (ticket?.stored_door_check_mode === 'verify' ? 'Verify ticket type at the door' : null)
  const denial = ticket?.last_id_denial
  const denialTime = formatGateTime(denial?.occurred_at, ticket?.id_check?.timezone)
  const base = 'flex w-full flex-col items-center gap-4 text-center [overflow-wrap:anywhere]'
  const action = 'flex min-h-14 w-full items-center justify-center rounded-xl px-4 py-3 text-base font-bold'
  const focus = 'focus-visible:outline focus-visible:outline-4 focus-visible:outline-offset-4 focus-visible:outline-white'
  const confirmClasses = `${action} bg-amber-300 text-neutral-950 ${focus}`
  const cancelClasses = `${action} border-2 border-white text-white ${focus}`
  const confirmText = busy ? 'Checking ticket…' : checkId ? 'ID OK & Admit' : wristband ? 'Wristband OK & Admit' : 'Confirm & Admit'
  const cancelText = checkId ? 'Cancel scan' : 'Do Not Admit / Cancel'
  const AlertBanner = preview ? 'p' : 'h2'
  const surface = verifying ? 'bg-neutral-950 text-white' : exitMode ? 'bg-sky-800 text-white' : 'bg-emerald-800 text-white'
  const pillSurface = verifying ? 'bg-white text-neutral-950' : exitMode ? 'bg-sky-950 text-white' : 'bg-emerald-950 text-white'
  const fieldsSurface = verifying ? 'bg-white/10' : exitMode ? 'bg-sky-950/80' : 'bg-emerald-950/80'
  let primaryAlertText = ticket?.door_alert_label || 'VERIFY AT DOOR'
  if (waiverMissing && !ticket?.door_alert_label) primaryAlertText = t('waivers.scanner.waiverMissingVerify')
  if (ticket?.manual_id_check) primaryAlertText = 'Check photo ID manually'
  if (wristband) primaryAlertText = 'Re-entry · check wristband'
  if (checkId) primaryAlertText = ticket.re_entry ? 'Re-entry · check ID' : `CHECK ID · ${scope.min_age}+`

  return (
    <div className={`${base} ${preview ? 'px-4 py-5' : 'mx-auto max-w-xl px-5 py-6 sm:px-8'} ${surface}`}>
      {verifying ? (
        <>
          <AlertBanner id={titleId} className={`w-full rounded-xl bg-amber-300 px-4 py-3 font-black text-neutral-950 ${preview ? 'text-lg' : 'text-2xl sm:text-4xl'}`}>
            {primaryAlertText}
          </AlertBanner>
          {checkId && cutoff && <p className="text-lg font-extrabold text-amber-200">
            Photo ID · {ticket.re_entry && `${scope.min_age}+ · `}born on or before {cutoff}
          </p>}
          {ageStep && storedAlert && <p className="w-full rounded-xl border border-white px-4 py-2 font-bold">{storedAlert}</p>}
          {waiverMissing && (ageStep || ticket?.door_alert_label) && (
            <p className="w-full rounded-xl border-2 border-amber-300 bg-amber-400/20 px-4 py-2 text-lg font-extrabold text-amber-200">
              {t('waivers.scanner.waiverMissingVerify')}
            </p>
          )}
          {waiverMissing && (
            <p className="text-sm font-medium text-amber-200">{t('waivers.scanner.waiverMissingDetail')}</p>
          )}
        </>
      ) : exitMode ? (
        <p className={`flex items-center gap-2 font-display font-bold ${preview ? 'text-xl' : 'text-3xl sm:text-5xl'}`}>
          <LogOut aria-hidden="true" className={preview ? 'h-6 w-6' : 'h-9 w-9'} /> Exited
        </p>
      ) : (
        <p className={`flex items-center gap-2 font-display font-bold ${preview ? 'text-xl' : 'text-3xl sm:text-5xl'}`}>
          <CheckCircle2 aria-hidden="true" className={preview ? 'h-6 w-6' : 'h-9 w-9'} /> {badge || 'Admitted'}
        </p>
      )}
      {(ticket?.ticket_type_name || ticket?.ticket_type) && (
        <p className={`max-w-full rounded-full px-4 py-2 font-bold ${pillSurface} ${preview ? 'text-base' : 'text-xl sm:text-2xl'}`}>
          {ticket.ticket_type_name || ticket.ticket_type}
        </p>
      )}
      {ticket?.attendee_name && (
        <p className={`font-display font-bold ${preview ? 'text-2xl' : 'text-3xl sm:text-5xl'}`}>
          {verifying && 'For: '}{ticket.attendee_name}
        </p>
      )}
      {ticket?.pass_admission_number && <p className="text-base font-semibold">
        {t('familyPass.scannerAdmission', { number: ticket.pass_admission_number, total: ticket.admissions_per_night })}
      </p>}
      {ticket?.seat && ticket.ticket_type_name && <p className="text-base font-semibold">{ticket.seat}</p>}
      {ticket?.door_fields?.length > 0 && (
        <dl className={`w-full space-y-3 rounded-xl px-4 py-3 ${fieldsSurface}`}>
          {ticket.door_fields.map(({ label, value }, index) => (
            <div key={index} className="min-w-0 break-words [overflow-wrap:anywhere]">
              <dt className="block text-xs font-semibold uppercase tracking-wider text-white/75">
                {label}<span className="sr-only">: </span>
              </dt>
              <dd className={`mt-0.5 break-words font-black leading-tight ${preview ? 'text-xl' : 'text-3xl sm:text-4xl'}`}>
                {value}
              </dd>
            </div>
          ))}
        </dl>
      )}
      {ticket?.sponsor_comp_label && (
        <p className={`w-full rounded-xl px-4 py-2 text-center text-base font-semibold ${pillSurface}`}>
          {ticket.sponsor_comp_label}
        </p>
      )}
      {ticket?.buyer_name && <p className="text-base">Bought by {ticket.buyer_name}</p>}
      {denialTime && <p className="text-base font-semibold">Previous ID denial at {denialTime}{denial.staff ? ` · ${denial.staff}` : ''}</p>}
      {ticket?.door_instructions && <p className="whitespace-pre-line text-base font-semibold sm:text-lg">{ticket.door_instructions}</p>}
      {verifying && (
        <div className="grid w-full gap-3">
          {preview ? <><span className={confirmClasses}>{confirmText}</span><span className={cancelClasses}>{cancelText}</span></> : (
            <>
              <button type="button" onClick={onConfirm} aria-disabled={busy} className={confirmClasses}>{confirmText}</button>
              {checkId && onDeny && <button type="button" onClick={onDeny} aria-disabled={busy}
                className={`${action} bg-red-700 text-white ${focus}`}>Deny ID</button>}
              <button type="button" onClick={onCancel} aria-disabled={busy} className={cancelClasses}>{cancelText}</button>
            </>
          )}
        </div>
      )}
    </div>
  )
}
