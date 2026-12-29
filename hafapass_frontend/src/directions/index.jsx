import { useParams } from 'react-router-dom'
import DirectionA from './A'
import DirectionB from './B'
import DirectionC from './C'

export default function Directions() {
  const { id } = useParams()
  const Page = { a: DirectionA, b: DirectionB, c: DirectionC }[id] || DirectionA
  return <Page />
}
