import { useTranslation } from 'react-i18next'
import { useEffect, useRef, useState } from 'react'
import { Link, useSearchParams } from 'react-router-dom'
import { CheckCircle, Loader2, AlertTriangle } from 'lucide-react'
import apiClient from '../api/client'
import { apiErrorMessage } from '../api/errors'

export default function TicketTransferAcceptPage() {
  const { t } = useTranslation()
  const translation = useRef(t)
  translation.current = t
  const [searchParams] = useSearchParams()
  const [status, setStatus] = useState('accepting')
  const [messageKey, setMessageKey] = useState('acceptingYourTicket')
  const [errorMessage, setErrorMessage] = useState(null)

  const token = searchParams.get('token')
  const requests = useRef(new Map())

  useEffect(() => {
    setErrorMessage(null)
    if (!token) {
      setStatus('error')
      setMessageKey('thisTransferLinkIsIncomplete')
      return
    }

    setStatus('accepting')
    setMessageKey('acceptingYourTicket')
    // Reuse pending and successful requests. A failed request can be retried
    // on a return visit even if it failed after this effect was disposed.
    if (!requests.current.has(token)) {
      const request = apiClient.post('/me/ticket_transfers/accept', { token }).catch(error => {
        requests.current.delete(token)
        throw error
      })
      requests.current.set(token, request)
    }
    let active = true
    requests.current.get(token)
      .then(() => {
        if (!active) return
        setStatus('accepted')
        setMessageKey('theTicketIsNowInYourHFaPass')
        setErrorMessage(null)
      })
      .catch(err => {
        if (!active) return
        setStatus('error')
        setMessageKey('thisTransferCouldNotBeAccepted')
        setErrorMessage(apiErrorMessage(err, null, translation.current))
      })
    return () => { active = false }
  }, [token])

  return <div translate="no" className="notranslate mx-auto max-w-md px-4 py-20"><div className="card p-8 text-center">
    {status === 'accepting' && <Loader2 className="mx-auto mb-4 h-10 w-10 animate-spin text-brand-500" />}
    {status === 'accepted' && <CheckCircle className="mx-auto mb-4 h-10 w-10 text-emerald-500" />}
    {status === 'error' && <AlertTriangle className="mx-auto mb-4 h-10 w-10 text-red-500" />}
    <h1 className="text-xl font-bold text-neutral-900">{status === 'accepted' ? t('buyerAccount.ticketTransferAcceptPage.ticketAccepted') : status === 'error' ? t('buyerAccount.ticketTransferAcceptPage.transferUnavailable') : t('buyerAccount.ticketTransferAcceptPage.acceptingTicket')}</h1>
    <p className="mt-2 text-sm text-neutral-600">{errorMessage || t(`buyerAccount.ticketTransferAcceptPage.${messageKey}`)}</p>
    {status !== 'accepting' && <Link to="/my-tickets" className="btn-primary mt-6 inline-flex">{t('buyerAccount.ticketTransferAcceptPage.viewMyTickets')}</Link>}
  </div></div>
}
