export function isCheckoutBusy(error) {
  return error?.response?.status === 503 && error.response.data?.code === 'checkout_busy'
}

// Only an explicit pre-reservation refusal can be retried here. The caller
// keeps the original payload and key, even if a later response is lost.
export async function retryCheckoutBusy(request, { current, onRetry, budgetMs = 60_000, initialBackoffMs = 3_000 }) {
  const deadline = Date.now() + budgetMs
  // Public checkout has a five-request per-email minute limit. Spread those
  // attempts across the retry window without consuming a sixth request.
  let backoff = initialBackoffMs
  let retries = 0
  try {
    for (;;) {
      try {
        return await request()
      } catch (error) {
        if (!isCheckoutBusy(error) || !current() || retries === 4) throw error
        const retryAfter = Number(error.response.headers?.['retry-after']) * 1_000 || 1_000
        const delay = Math.max(retryAfter, backoff) + Math.random() * backoff / 4
        if (Date.now() + delay >= deadline) throw error
        onRetry(true)
        await new Promise(resolve => setTimeout(resolve, delay))
        if (!current() || Date.now() >= deadline) throw error
        retries += 1
        backoff = Math.min(backoff * 2, 24_000)
      }
    }
  } finally {
    if (current()) onRetry(false)
  }
}
