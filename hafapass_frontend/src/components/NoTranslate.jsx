// Protects private buyer surfaces and authoritative English legal bodies from
// browser auto-translation, while allowing public discovery pages to remain
// browser-translatable for unenabled locales.
export default function NoTranslate({ as: Component = 'div', className = '', children, ...props }) {
  return (
    <Component
      translate="no"
      className={`notranslate ${className}`.trim()}
      {...props}
    >
      {children}
    </Component>
  )
}
