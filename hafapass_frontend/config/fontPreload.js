// Preload the two Latin variable fonts the first screen always uses, so text
// does not swap from the system font after the stylesheet arrives. Other
// subsets (Latin Extended, Vietnamese, italic) still load on demand.
export const PRELOADED_FONTS = [
  /^plus-jakarta-sans-latin-wght-normal-[\w-]+\.woff2$/,
  /^space-grotesk-latin-wght-normal-[\w-]+\.woff2$/,
]

export function fontPreloadTags(fileNames, base = '/') {
  return PRELOADED_FONTS.map(pattern => fileNames.find(fileName => pattern.test(fileName.split('/').pop())))
    .filter(Boolean)
    .map(fileName => ({
      tag: 'link',
      attrs: { rel: 'preload', as: 'font', type: 'font/woff2', href: `${base}${fileName}`, crossorigin: '', referrerpolicy: 'no-referrer' },
      injectTo: 'head',
    }))
}

export function fontPreloadPlugin() {
  let base = '/'
  return {
    name: 'hafapass-font-preload',
    apply: 'build',
    configResolved(config) { base = config.base },
    transformIndexHtml: {
      order: 'post',
      handler: (_html, context) => {
        const files = Object.keys(context.bundle || {})
        const fonts = fontPreloadTags(files, base)
        const poster = files.find(file => /(?:^|\/)bricolage-public-latin-[\w-]+\.woff2$/.test(file))
        if (!poster || fonts.length !== 2) return fonts
        const [body, display] = fonts
        // The SPA serves one index for every route. Choose the startup display
        // font before CSS loads so a public page never preloads both faces.
        return [{ ...body, injectTo: 'head-prepend' }, {
          tag: 'script',
          injectTo: 'head-prepend',
          children: `{
            const isPublic = /^\\/(?:(?:events|collections|organizers|venues|policies|tickets)(?:\\/[^/]+)?|discover|host|my-tickets|saved|orders\\/(?:recover|[^/]+\\/confirmation))?\\/?$/i.test(location.pathname);
            const font = document.createElement('link');
            font.rel = 'preload';
            font.as = 'font';
            font.type = 'font/woff2';
            font.crossOrigin = '';
            font.setAttribute('referrerpolicy', 'no-referrer');
            font.href = isPublic ? ${JSON.stringify(base + poster)} : ${JSON.stringify(display.attrs.href)};
            if (isPublic) document.documentElement.classList.add('public-ticket-stock-startup');
            document.head.append(font);
          }`,
        }]
      },
    },
  }
}
