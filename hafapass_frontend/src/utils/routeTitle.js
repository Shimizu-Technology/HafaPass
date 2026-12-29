import { matchPath } from 'react-router-dom'
import { isWorkspacePath } from './workspacePath'

// Every buyer-facing route shares the public type and color. Organizer, admin
// and support tools, and the checkout form, keep their own plain style.
export function usesPublicStyle(pathname) {
  return !isWorkspacePath(pathname) && !/^\/checkout(?:\/|$)/i.test(pathname)
}

// Listing pages end with the event-alerts signup. Home, Host, tickets, orders,
// policies and account pages have their own job, so the footer stays short.
export function offersEventAlerts(pathname) {
  return /^\/(?:events(?:\/[^/]+)?|discover|collections\/[^/]+|organizers\/[^/]+|venues\/[^/]+)\/?$/i.test(pathname)
}

// Single source of truth for private buyer, account, invitation, and auth
// routes. These carry personal details, credentials, checkout forms, waivers,
// or auth screens: they stay out of search indexes and carry explicit
// translate="no" / notranslate protection so browser auto-translation does not
// process or corrupt them.
export const PRIVATE_BUYER_ROUTE_PATTERNS = Object.freeze([
  '/events/:slug/waiting-room',
  '/checkout/:slug',
  '/door-payment',
  '/orders/:id/confirmation',
  '/orders/recover',
  '/tickets/:credential',
  '/waivers/sign',
  '/claim',
  '/email-confirm/:token',
  '/email-preferences/:token',
  '/unsubscribe/:token',
  '/my-tickets',
  '/privacy',
  '/account/settings',
  '/privacy/guest/:orderId',
  '/saved',
  '/ticket-transfers/accept',
  '/organization-invitations/accept',
  '/platform-invitations/accept',
  '/scanner-invites/join',
  '/sign-in/*',
  '/sign-up/*',
])

const PRIVATE_BUYER_ROUTE_SET = new Set(PRIVATE_BUYER_ROUTE_PATTERNS)

export function isPrivateBuyerRoutePattern(pattern) {
  return PRIVATE_BUYER_ROUTE_SET.has(pattern)
}

export function isPrivateBuyerPath(pathname) {
  const path = String(pathname || '')
  return PRIVATE_BUYER_ROUTE_PATTERNS.some(pattern => Boolean(matchPath(pattern, path)))
}

const EVENT_TOOL_TITLES = {
  edit: 'editEvent', analytics: 'eventAnalytics', 'promo-codes': 'promoCodes', 'guest-list': 'guestList',
  'roster-import': 'rosterImport',
  refunds: 'refunds', attendees: 'attendees', 'box-office': 'boxOffice', waitlist: 'waitlist',
  'sales-tools': 'salesTools', seating: 'seating', team: 'eventTeam', 'door-kit': 'doorKit',
  'night-summary': 'nightSummary',
}

const ADMIN_TITLES = {
  events: 'adminEvents', users: 'adminUsers', organizations: 'adminOrganizations', orders: 'adminOrders',
  marketplace: 'adminMarketplace', 'provider-readiness': 'adminProviderReadiness', settings: 'adminSettings',
  privacy: 'adminPrivacy', 'tax-reports': 'adminTaxReports', 'tax-controls': 'adminTaxControls',
  payouts: 'adminPayouts', disputes: 'adminDisputes', refund_reconciliation: 'adminRefundReconciliation',
  'audit-log': 'adminAuditLog', operations: 'adminOperations',
}

const BUYER_TITLES = {
  checkout: 'checkout', 'door-payment': 'checkout', orders: 'order', tickets: 'ticket', 'my-tickets': 'myTickets',
  saved: 'saved', 'email-confirm': 'emailPreferences', 'email-preferences': 'emailPreferences',
  unsubscribe: 'emailPreferences', privacy: 'privacyChoices', account: 'privacyChoices',
  'ticket-transfers': 'ticketTransfer', 'organization-invitations': 'invitation',
  'platform-invitations': 'invitation', 'scanner-invites': 'scannerInvite', waivers: 'waiverSign', 'sign-in': 'signIn', 'sign-up': 'signUp',
}

function workspaceTitle(segments) {
  const [area, second, third, fourth] = segments
  if (area === 'support') return 'support'
  if (area === 'admin') {
    if (second === 'organizations' && third) return 'adminOrganization'
    return second ? ADMIN_TITLES[second] || 'admin' : 'admin'
  }
  if (second === 'events') {
    if (third === 'new') return 'createEvent'
    if (third) return fourth ? EVENT_TOOL_TITLES[fourth] || 'eventOverview' : 'eventOverview'
  }
  if (second === 'scanner') return 'scanner'
  if (second === 'finances') return 'finances'
  if (second === 'settings') return third === 'activity' ? 'activity' : 'settings'
  return 'dashboard'
}

// The default document head for routes whose pages may never set one
// (workspace tools) or must stay out of indexes (buyer account links).
// Returns null for public pages, which set their own title and canonical URL.
export function routeTitleKey(pathname) {
  const segments = pathname.split('/').filter(Boolean)
  if (isWorkspacePath(pathname)) return `pageTitles.${workspaceTitle(segments)}`
  if (isPrivateBuyerPath(pathname)) {
    const key = segments[0] === 'events' && segments[2] === 'waiting-room'
      ? 'checkout'
      : BUYER_TITLES[segments[0]]
    return key ? `pageTitles.${key}` : null
  }
  return null
}
