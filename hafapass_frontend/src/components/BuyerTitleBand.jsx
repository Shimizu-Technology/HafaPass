// The dark band every inner public page opens with. `children` sit inside it.
export default function BuyerTitleBand({ title, description, logo, compact = false, children }) {
  return <div data-header-band="dark" className="pp-band pass-public surface-dark">
    <div className={`pp-wrap pp-band-in ${compact ? 'pp-narrow' : ''}`}>
      {logo && <img src={logo} alt="" width="96" height="96" className="mb-4 h-20 w-20 rounded-2xl bg-white object-cover md:h-24 md:w-24" />}
      <h1 className="pp-h1 font-display">{title}</h1>
      {description && <p className="pp-lede mt-3 max-w-xl">{description}</p>}
      {children}
    </div>
  </div>
}
