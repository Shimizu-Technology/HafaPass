import { lazy, Suspense } from 'react'
import { useTranslation } from 'react-i18next'
import SEO from '../components/SEO'
import useAuthReturnPath from '../hooks/useAuthReturnPath'
import { SignIn } from '@clerk/clerk-react'
import { clerkPublishableKey } from '../utils/demoMode'

const DemoAccountNotice = import.meta.env.VITE_HAFAPASS_DEMO_DATA === '1' ? lazy(() => import('../demo/DemoAccountNotice')) : null

const clerkPubKey = clerkPublishableKey()

export default function SignInPage() {
  const { t } = useTranslation()
  if (import.meta.env.VITE_HAFAPASS_DEMO_DATA === '1') return <Suspense><DemoAccountNotice /></Suspense>
  return <>
    <SEO title={t('buyerDiscovery.signIn.documentTitle')} noIndex />
    {!clerkPubKey ? (
      <section translate="no" aria-label={t('auth.signInRegion')} className="notranslate min-h-[calc(100dvh-4rem)] flex items-center justify-center bg-neutral-50 px-4 py-8">
        <div className="text-center p-8 bg-white rounded-xl shadow-soft max-w-md">
          <h1 className="text-2xl font-bold text-neutral-800 mb-2">{t('buyerDiscovery.signIn.signIn')}</h1>
          <p role="alert" className="text-neutral-600">{t('buyerDiscovery.signIn.signInIsTemporarilyUnavailablePleaseTry')}</p>
        </div>
      </section>
    ) : <SignInJourney />}
  </>
}

function SignInJourney() {
  const { t } = useTranslation()
  const returnTo = useAuthReturnPath('/sign-in')
  return (
    <section translate="no" aria-label={t('auth.signInRegion')} className="notranslate min-h-[calc(100dvh-4rem)] flex flex-col items-center justify-center bg-surface px-4 py-8">
      <SignIn
        routing="path"
        path="/sign-in"
        signUpUrl={`/sign-up?returnTo=${encodeURIComponent(returnTo)}`}
        forceRedirectUrl={returnTo}
      />
    </section>
  )
}
