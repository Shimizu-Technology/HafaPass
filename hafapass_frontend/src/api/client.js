import axios from 'axios'
import { syncServerClock } from '../utils/serverClock'
import { Sentry } from '../monitoring'
import { monitoringPath } from '../utils/telemetryPrivacy'
import { getActiveLanguage } from '../utils/locale'
export { monitoringPath } from '../utils/telemetryPrivacy'
import { DEFAULT_TIMEOUT_MS, DOWNLOAD_TIMEOUT_MS, SLOW_WRITE_TIMEOUT_MS, UPLOAD_TIMEOUT_MS, slowConnectionMessage } from './errors'

const apiClient = axios.create({
  baseURL: import.meta.env.VITE_API_URL || 'http://localhost:3000/api/v1',
  timeout: DEFAULT_TIMEOUT_MS,
  headers: {
    'Content-Type': 'application/json',
  },
})

// Preview-only demo-data mode. Guarded by the literal Vite env check so Rollup
// eliminates the dynamic import and all demo fixtures when the flag is off.
if (import.meta.env.VITE_HAFAPASS_DEMO_DATA === '1') {
  let demoAdapterPromise = null
  apiClient.defaults.adapter = async (config) => {
    demoAdapterPromise ||= import('../demo/demoApiAdapter').then(module => module.createDemoAdapter())
    const adapter = await demoAdapterPromise
    return adapter(config)
  }
}

let authContext = null
let authGeneration = 0
const authSubscribers = new Set()

export const getApiAuthContext = () => authContext
export function subscribeApiAuthContext(callback) {
  authSubscribers.add(callback)
  return () => authSubscribers.delete(callback)
}

function assertCurrentAuth(expected) {
  // Axios copies custom configuration objects when merging request options.
  if (expected && (!authContext?.ready || !expected.ready
    || expected.generation !== authContext.generation || expected.userId !== authContext.userId
    || expected.sessionId !== authContext.sessionId)) {
    throw new axios.CanceledError('Account authorization changed')
  }
}

// Browsers with site data blocked throw on any storage access. A public
// request must still go out, so an unreadable selection counts as none.
function storedOrganizationId() {
  try {
    return window.localStorage.getItem('hafapass_organization_id')
  } catch {
    return null
  }
}

function assertCurrentOrganization(config) {
  if (Object.hasOwn(config, 'organizationId') && config.organizationId !== storedOrganizationId()) {
    throw new axios.CanceledError('Organization selection changed')
  }
}

// Writes to an existing order (payment resume, cancel, transfer, resend) and
// other buyer writes without an idempotency key (ticket transfer and accept,
// seat holds) wait longer before giving up. Order creation is keyed by
// checkout_key and keeps the default. File uploads get the longest wait.
const SLOW_WRITES = [
  /^\/?orders\/[^/?]+\//,
  /^\/?me\/tickets\/[^/?]+\/transfer(?:[/?]|$)/,
  /^\/?me\/ticket_transfers\/accept(?:[/?]|$)/,
  /^\/?events\/[^/?]+\/seat_holds(?:[/?]|$)/,
]
export function requestTimeout(config) {
  if (config.responseType === 'blob') return DOWNLOAD_TIMEOUT_MS
  if (typeof FormData !== 'undefined' && config.data instanceof FormData) return UPLOAD_TIMEOUT_MS
  const keyed = config.headers?.['Idempotency-Key'] || config.headers?.get?.('Idempotency-Key')
  const url = config.url || ''
  if (String(config.method).toLowerCase() === 'post' && !keyed && SLOW_WRITES.some(pattern => pattern.test(url))) return SLOW_WRITE_TIMEOUT_MS
  return config.timeout
}

// Request interceptor to attach auth token when available
apiClient.interceptors.request.use(async (config) => {
  if (config.timeout === DEFAULT_TIMEOUT_MS) config.timeout = requestTimeout(config)
  // The API answers in the language chosen in the app (event text, and the
  // language saved on orders for their emails), not the browser default.
  if (!config.headers['Accept-Language']) config.headers['Accept-Language'] = getActiveLanguage()
  // Account-sensitive callers can bind a request to the installed Clerk session.
  // A token that resolves after a session change must never reach the transport.
  assertCurrentAuth(config.authContext)
  assertCurrentOrganization(config)
  const organizationBound = Object.hasOwn(config, 'organizationId')
  const organizationId = organizationBound
    ? config.organizationId
    : storedOrganizationId()
  if (organizationId) config.headers['X-Organization-Id'] = organizationId
  else if (organizationBound) config.headers.delete('X-Organization-Id')

  if (apiClient._authTokenGetter) {
    try {
      const token = await apiClient._authTokenGetter()
      assertCurrentAuth(config.authContext)
      assertCurrentOrganization(config)
      if (config.authContext && !token) throw new Error('Account authorization is not ready')
      if (token) {
        config.headers.Authorization = `Bearer ${token}`
      }
    } catch (error) {
      if (config.authContext || Object.hasOwn(config, 'organizationId')) throw error
    }
  } else if (config.authContext) {
    throw new Error('Account authorization is not ready')
  }
  return config
})

apiClient.interceptors.response.use(
  response => {
    syncServerClock(response.data?.server_now)
    return response
  },
  (error) => {
    syncServerClock(error.response?.data?.server_now)
    // Axios reports a timeout as ECONNABORTED ("timeout of …ms exceeded"), or
    // ETIMEDOUT with clarifyTimeoutError. A browser-aborted request is not one.
    if (error.code === 'ETIMEDOUT' || (error.code === 'ECONNABORTED' && /timeout/i.test(error.message || ''))) {
      error.isTimeout = true
      error.message = slowConnectionMessage()
    }
    if (error.response?.status >= 500) {
      const monitoringError = new Error(`API request failed with status ${error.response.status}`)
      monitoringError.name = 'ApiRequestError'

      Sentry.captureException(monitoringError, {
        tags: {
          api_method: error.config?.method,
          api_path: monitoringPath(error.config?.url),
          api_status: error.response.status,
        },
      })
    }
    return Promise.reject(error)
  },
)

// Helper to set the auth token getter (called from ClerkProvider wrapper)
export function setAuthTokenGetter(getter, identity = {}) {
  apiClient._authTokenGetter = getter
  const installed = Object.freeze({
    generation: ++authGeneration,
    userId: identity.userId || null,
    sessionId: identity.sessionId || null,
    ready: Boolean(getter && identity.ready && identity.userId && identity.sessionId),
  })
  authContext = installed
  authSubscribers.forEach(callback => callback())
  return () => {
    if (authContext !== installed) return
    apiClient._authTokenGetter = null
    authContext = null
    authSubscribers.forEach(callback => callback())
  }
}

export default apiClient
