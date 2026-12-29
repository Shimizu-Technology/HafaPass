import { Link } from 'react-router-dom'
import BuyerTicketPass from '../components/BuyerTicketPass'
import BuyerTitleBand from '../components/BuyerTitleBand'
import { SAMPLE_TICKETS } from './sampleEvents'

const badge = text => <span>{text}</span>

/** Sign-in is off in the demo, so account pages show what a buyer's tickets
 *  look like with fictional ones. */
export default function DemoAccountNotice() {
  return <div className="public-listing-min-height pass-public bg-paper">
    <BuyerTitleBand compact title="My tickets" description="Sign-in is off in this preview. These are sample tickets." />
    <div className="pp-wrap pp-narrow space-y-6 pb-16 pt-8">
      {['demo-ticket-lantern-market-1', 'demo-ticket-lantern-market-2', 'demo-ticket-open-mic-used'].map(key => {
        const ticket = SAMPLE_TICKETS[key]
        const used = ticket.status === 'checked_in'
        return <BuyerTicketPass key={key} event={ticket.event} ticket={ticket} isPast={used} status={badge(used ? 'Used' : 'Valid')} orderId={used ? undefined : 'demo-lantern-market'} />
      })}
      <Link className="pp-link text-ink" to="/orders/recover">Find my tickets</Link>
    </div>
  </div>
}
