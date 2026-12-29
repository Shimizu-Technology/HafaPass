// A plain message on a public page: nothing here, couldn't load, nothing found.
// Big words, one line of help, then what to do next. Never a box.
export default function PublicMessage({ title, children, actions, role, as: Heading = 'h2', className = '' }) {
  return <div role={role} className={`py-10 md:py-16 ${className}`}>
    <Heading className="pp-h2 font-display max-w-2xl text-ink">{title}</Heading>
    {children && <div className="pp-lede mt-3 max-w-xl text-ink-muted">{children}</div>}
    {actions && <div className="mt-6 flex flex-wrap items-center gap-x-6 gap-y-3">{actions}</div>}
  </div>
}
