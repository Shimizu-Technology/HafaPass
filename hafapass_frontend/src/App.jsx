import { Routes, Route } from 'react-router-dom'
import Layout from './components/Layout'
import { APP_ROUTES } from './appRoutes'
import { useAuthReturnIntentCleanup } from './hooks/useAuthReturnPath'

function App() {
  useAuthReturnIntentCleanup()
  return (
    <Routes>
      <Route element={<Layout />}>
        {APP_ROUTES.map(route => (
          <Route key={route.path} path={route.path} element={route.element} />
        ))}
      </Route>
    </Routes>
  )
}

export default App
