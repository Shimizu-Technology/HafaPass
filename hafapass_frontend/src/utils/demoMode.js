// Preview-only demo-data mode gate.
// Keep this module free of fixture imports so production builds (where
// VITE_HAFAPASS_DEMO_DATA is unset) tree-shake all demo data out of dist/.
export function isDemoDataEnabled() {
  return import.meta.env.VITE_HAFAPASS_DEMO_DATA === '1'
}

export function clerkPublishableKey() {
  return import.meta.env.VITE_HAFAPASS_DEMO_DATA === '1'
    ? ''
    : (import.meta.env.VITE_CLERK_PUBLISHABLE_KEY || '')
}

export function isClerkEnabled() {
  return Boolean(clerkPublishableKey())
}

// Which sample calendar the demo lists: 0, 1, 3 or 20 events, or the five longer
// `classic` ones. `?sample=` sets it for the tab.
const SAMPLE_KEY = 'hafapass_demo_sample'
export function demoSampleSize() {
  if (import.meta.env.VITE_HAFAPASS_DEMO_DATA !== '1') return null
  try {
    const asked = new URLSearchParams(window.location.search).get('sample')
    if (['0', '1', '3', '20', 'classic'].includes(asked)) window.sessionStorage.setItem(SAMPLE_KEY, asked)
    return window.sessionStorage.getItem(SAMPLE_KEY) || '20'
  } catch { return '20' }
}
