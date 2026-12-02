// The walk-up sign's link: the event's public page, with ?code= when the sign
// carries an access code for hidden door prices.
export function signUrl(publicUrl, code) {
  if (!publicUrl) return ''
  if (!code) return publicUrl
  const url = new URL(publicUrl)
  url.searchParams.set('code', code)
  return url.toString()
}
