import { demoSampleSize } from '../utils/demoMode'

// Read `?sample=` before a page rewrites its own query.
if (import.meta.env.VITE_HAFAPASS_DEMO_DATA === '1') demoSampleSize()

const LINKS = [
  ['/?sample=0', 'No events'], ['/?sample=1', 'One event'], ['/?sample=20', 'Twenty events'],
  ['/orders/demo-reef-cup-2027/confirmation', 'Sample confirmation'],
  ['/tickets/demo-ticket-reef-cup-adult-1?order=demo-reef-cup-2027', 'Sample ticket'],
  ['/email-preferences/demo-email-preferences', 'Sample email preferences'],
]

// One line above every route, only when preview-only demo mode
// (VITE_HAFAPASS_DEMO_DATA=1) is active. Links reload so the choice applies.
export default function DemoPreviewBanner() {
  return (
    <details role="status" data-testid="demo-preview-banner" className="border-b border-amber-300/80 bg-amber-50 px-3 text-center text-sm text-amber-950">
      <summary className="mx-auto min-h-11 cursor-pointer py-2.5 font-semibold">Demo preview · made-up events, nothing is saved</summary>
      <div className="mx-auto flex max-w-6xl flex-wrap items-center justify-center gap-x-4 pb-1">
        {LINKS.map(([href, label]) => <a key={href} href={href} className="inline-flex min-h-11 items-center underline underline-offset-2">{label}</a>)}
      </div>
    </details>
  )
}
