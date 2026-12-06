const SUPPORTED_LOCALES = ['en', 'ko', 'pt', 'ja', 'zh-Hant', 'zh', 'tl']
const TRADITIONAL_CHINESE_REGIONS = ['tw', 'hk', 'mo']
const ROLLOUT_ID_PATTERN = /^[A-Za-z0-9._:@/-]{1,128}$/
const DEPLOY_ID_PATTERN = /^[A-Za-z0-9._-]{1,128}$/

function normalizeLocale(tag) {
  const parts = String(tag || '').trim().replace(/_/g, '-').toLowerCase().split('-')
  switch (parts[0]) {
    case 'en':
    case 'ko':
    case 'ja':
    case 'pt':
      return parts[0]
    case 'tl':
    case 'fil':
      return 'tl'
    case 'zh': {
      const rest = parts.slice(1)
      if (rest.includes('hans')) return 'zh'
      if (rest.includes('hant') || rest.some(part => TRADITIONAL_CHINESE_REGIONS.includes(part))) return 'zh-Hant'
      return 'zh'
    }
    default:
      return null
  }
}

export function resolveRevision(env, gitRevision) {
  // Netlify's build identity takes precedence over manually supplied values.
  const candidate = env.COMMIT_REF || env.VITE_APP_REVISION || env.VITE_SENTRY_RELEASE || gitRevision
  return /^(?:[a-f0-9]{40}|[a-f0-9]{64})$/i.test(candidate || '') ? candidate.toLowerCase() : null
}

export function resolveEnabledLocales(env = {}) {
  const listed = String(env.VITE_ENABLED_LOCALES || 'en')
    .split(',')
    .map(normalizeLocale)
    .filter(Boolean)
  return SUPPORTED_LOCALES.filter(code => code === 'en' || listed.includes(code))
}

export function resolveRolloutId(env = {}) {
  const raw = String(env.HAFAPASS_ROLLOUT_ID || env.VITE_HAFAPASS_ROLLOUT_ID || '').trim()
  return ROLLOUT_ID_PATTERN.test(raw) ? raw : null
}

export function resolveDeployId(env = {}) {
  const raw = String(env.DEPLOY_ID || '').trim()
  return DEPLOY_ID_PATTERN.test(raw) ? raw : null
}

export function resolveReleaseMetadata(env = {}, gitRevision = null) {
  return {
    revision: resolveRevision(env, gitRevision),
    enabled_locales: resolveEnabledLocales(env),
    rollout_id: resolveRolloutId(env),
    deploy_id: resolveDeployId(env),
  }
}

export function releaseMetadataPlugin(revisionOrMetadata, extra = {}) {
  const metadata = revisionOrMetadata && typeof revisionOrMetadata === 'object'
    ? {
        revision: revisionOrMetadata.revision ?? null,
        enabled_locales: Array.isArray(revisionOrMetadata.enabled_locales)
          ? revisionOrMetadata.enabled_locales
          : ['en'],
        rollout_id: revisionOrMetadata.rollout_id ?? null,
        deploy_id: revisionOrMetadata.deploy_id ?? null,
      }
    : {
        revision: revisionOrMetadata ?? null,
        enabled_locales: Array.isArray(extra.enabled_locales)
          ? extra.enabled_locales
          : (Array.isArray(extra.enabledLocales) ? extra.enabledLocales : ['en']),
        rollout_id: extra.rollout_id ?? extra.rolloutId ?? null,
        deploy_id: extra.deploy_id ?? extra.deployId ?? null,
      }

  return {
    name: 'hafapass-release-metadata',
    transformIndexHtml() {
      return [
        { tag: 'meta', attrs: { name: 'hafapass-revision', content: metadata.revision || '' }, injectTo: 'head' },
        { tag: 'meta', attrs: { name: 'hafapass-deploy-id', content: metadata.deploy_id || '' }, injectTo: 'head' },
        { tag: 'meta', attrs: { name: 'hafapass-rollout-id', content: metadata.rollout_id || '' }, injectTo: 'head' },
        { tag: 'meta', attrs: { name: 'hafapass-enabled-locales', content: metadata.enabled_locales.join(',') }, injectTo: 'head' },
      ]
    },
    generateBundle() {
      this.emitFile({ type: 'asset', fileName: 'release.json', source: JSON.stringify(metadata) })
    },
  }
}
