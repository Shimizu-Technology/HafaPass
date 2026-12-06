import { describe, expect, it, vi } from 'vitest'
import {
  releaseMetadataPlugin,
  resolveDeployId,
  resolveEnabledLocales,
  resolveReleaseMetadata,
  resolveRevision,
  resolveRolloutId,
} from '../../config/releaseMetadata'

describe('release source metadata', () => {
  it('uses the hosting build commit before a stale manual release', () => {
    expect(resolveRevision({ COMMIT_REF: 'A'.repeat(40), VITE_SENTRY_RELEASE: 'b'.repeat(40) }, 'c'.repeat(40)))
      .toBe('a'.repeat(40))
  })

  it('supports a local checkout and a source archive with an explicit commit', () => {
    expect(resolveRevision({}, 'c'.repeat(40))).toBe('c'.repeat(40))
    expect(resolveRevision({ VITE_APP_REVISION: 'd'.repeat(64) }, null)).toBe('d'.repeat(64))
  })

  it('keeps an unknown or invalid authoritative source explicit', () => {
    expect(resolveRevision({}, null)).toBeNull()
    expect(resolveRevision({ COMMIT_REF: 'not-a-commit', VITE_APP_REVISION: 'a'.repeat(40) }, 'b'.repeat(40))).toBeNull()
  })

  it('resolves enabled_locales, rollout_id, and deploy_id safely with English-only defaults', () => {
    expect(resolveEnabledLocales({})).toEqual(['en'])
    expect(resolveEnabledLocales({ VITE_ENABLED_LOCALES: 'ja, fil, zh-TW, invalid-raw' }))
      .toEqual(['en', 'ja', 'zh-Hant', 'tl'])

    expect(resolveRolloutId({})).toBeNull()
    expect(resolveRolloutId({ HAFAPASS_ROLLOUT_ID: 'rollout-2027-02-01-step1', VITE_HAFAPASS_ROLLOUT_ID: 'stale' }))
      .toBe('rollout-2027-02-01-step1')
    expect(resolveRolloutId({ VITE_HAFAPASS_ROLLOUT_ID: 'rollout-vite-only' })).toBe('rollout-vite-only')
    expect(resolveRolloutId({ HAFAPASS_ROLLOUT_ID: 'invalid with spaces' })).toBeNull()

    expect(resolveDeployId({})).toBeNull()
    expect(resolveDeployId({ DEPLOY_ID: '67a1b2c3d4e5f60008901234' })).toBe('67a1b2c3d4e5f60008901234')
    expect(resolveDeployId({ DEPLOY_ID: 'bad deploy id!' })).toBeNull()
  })

  it('emits revision, enabled_locales, rollout_id, and deploy_id in release.json', () => {
    const emitFile = vi.fn()
    const metadata = resolveReleaseMetadata({
      COMMIT_REF: 'A'.repeat(40),
      VITE_ENABLED_LOCALES: 'en,ja',
      HAFAPASS_ROLLOUT_ID: 'rollout-2027-02-01',
      DEPLOY_ID: '67a1b2c3d4e5f60008901234',
    })
    releaseMetadataPlugin(metadata).generateBundle.call({ emitFile })
    expect(emitFile).toHaveBeenCalledWith({
      type: 'asset',
      fileName: 'release.json',
      source: JSON.stringify({
        revision: 'a'.repeat(40),
        enabled_locales: ['en', 'ja'],
        rollout_id: 'rollout-2027-02-01',
        deploy_id: '67a1b2c3d4e5f60008901234',
      }),
    })
  })

  it('defaults nonsecret rollout fields when invoked with only a revision string', () => {
    const emitFile = vi.fn()
    releaseMetadataPlugin('a'.repeat(40)).generateBundle.call({ emitFile })
    expect(emitFile).toHaveBeenCalledWith({
      type: 'asset',
      fileName: 'release.json',
      source: JSON.stringify({
        revision: 'a'.repeat(40),
        enabled_locales: ['en'],
        rollout_id: null,
        deploy_id: null,
      }),
    })
  })

  it('embeds matching revision, deploy_id, rollout_id, and enabled_locales meta tags in the HTML shell', () => {
    expect(releaseMetadataPlugin('a'.repeat(40)).transformIndexHtml()).toEqual([
      { tag: 'meta', attrs: { name: 'hafapass-revision', content: 'a'.repeat(40) }, injectTo: 'head' },
      { tag: 'meta', attrs: { name: 'hafapass-deploy-id', content: '' }, injectTo: 'head' },
      { tag: 'meta', attrs: { name: 'hafapass-rollout-id', content: '' }, injectTo: 'head' },
      { tag: 'meta', attrs: { name: 'hafapass-enabled-locales', content: 'en' }, injectTo: 'head' },
    ])

    const metadata = resolveReleaseMetadata({
      COMMIT_REF: 'B'.repeat(40),
      VITE_ENABLED_LOCALES: 'en,ja',
      HAFAPASS_ROLLOUT_ID: 'rollout-2027-02-01-step2',
      DEPLOY_ID: '67a1b2c3d4e5f60008901234',
      HAFAPASS_LOCALE_PREVIEW_LOCALES: 'ko',
      HAFAPASS_MACHINE_TRANSLATION_EVENT_IDS: '101,202',
    })
    const htmlTags = releaseMetadataPlugin(metadata).transformIndexHtml()
    expect(htmlTags).toEqual([
      { tag: 'meta', attrs: { name: 'hafapass-revision', content: 'b'.repeat(40) }, injectTo: 'head' },
      { tag: 'meta', attrs: { name: 'hafapass-deploy-id', content: '67a1b2c3d4e5f60008901234' }, injectTo: 'head' },
      { tag: 'meta', attrs: { name: 'hafapass-rollout-id', content: 'rollout-2027-02-01-step2' }, injectTo: 'head' },
      { tag: 'meta', attrs: { name: 'hafapass-enabled-locales', content: 'en,ja' }, injectTo: 'head' },
    ])
    expect(JSON.stringify(htmlTags)).not.toContain('101')
    expect(JSON.stringify(htmlTags)).not.toContain('ko')
  })
})
