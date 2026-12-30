import { useEffect, useState } from 'react'
import apiClient from '../api/client'

const RETRY_MS = 3_000
const MAX_RETRIES = 5

// Everyone showing the rule hears a newer answer, such as the one read again
// just before a hold or a paid checkout.
const listeners = new Set()
export function publishPaidCheckoutAdminOnly(value) {
  listeners.forEach(listener => listener(value))
}

// Whether the server currently limits paid checkout to platform admins
// (production while payments are in Stripe test mode). Looks it up only once
// `enabled` (a paid selection exists), so free browsing makes no extra request.
// It is for display: until there is an answer it says false, so whoever starts
// a hold or a paid checkout asks again and waits for the answer.
export default function usePaidCheckoutAdminOnly(enabled = true) {
  const [adminOnly, setAdminOnly] = useState(false)
  useEffect(() => {
    if (!enabled) return
    let active = true
    let timer
    const ask = retriesLeft => Promise.resolve().then(() => apiClient.get('/config'))
      .then(response => { if (active) setAdminOnly(response?.data?.paid_checkout_admin_only === true) })
      .catch(() => { if (active && retriesLeft > 0) timer = setTimeout(() => ask(retriesLeft - 1), RETRY_MS) })
    ask(MAX_RETRIES)
    // A published answer is newer than the one still on its way.
    const listen = value => { active = false; clearTimeout(timer); setAdminOnly(value) }
    listeners.add(listen)
    return () => { active = false; clearTimeout(timer); listeners.delete(listen) }
  }, [enabled])
  return adminOnly
}
