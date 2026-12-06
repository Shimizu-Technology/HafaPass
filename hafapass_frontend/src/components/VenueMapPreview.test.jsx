import { fireEvent, render, screen } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { describe, expect, it, vi } from 'vitest'
import VenueMapPreview from './VenueMapPreview'

vi.mock('../api/client', () => ({
  default: { defaults: { baseURL: 'https://hafapass-api.onrender.com/api/v1' } },
}))

const eventWithPreview = {
  slug: 'reef-night',
  venue_name: 'Tumon Bay Pavilion',
  venue_address: '123 Pale San Vitores Rd, Tumon',
  latitude: 13.514321,
  longitude: 144.806543,
  map_preview: {
    url: '/api/v1/events/reef-night/map_preview?v=0123456789abcdef',
    width: 1200,
    height: 600,
  },
}

describe('VenueMapPreview', () => {
  it('renders a lazy-loaded, aspect-stable first-party map image with visible attribution that opens directions on click', async () => {
    const user = userEvent.setup()
    const onOpenDirections = vi.fn()

    render(<VenueMapPreview event={eventWithPreview} expanded={false} onOpenDirections={onOpenDirections} />)

    const image = screen.getByAltText('Map of Tumon Bay Pavilion. Get directions')
    expect(image).toHaveAttribute('src', 'https://hafapass-api.onrender.com/api/v1/events/reef-night/map_preview?v=0123456789abcdef')
    expect(image).toHaveAttribute('width', '1200')
    expect(image).toHaveAttribute('height', '600')
    expect(image).toHaveAttribute('loading', 'lazy')
    expect(image.getAttribute('src')).not.toContain('geoapify')
    expect(screen.getByText('© OpenStreetMap contributors · Powered by Geoapify')).toBeInTheDocument()

    const button = screen.getByRole('button', { name: /Map of Tumon Bay Pavilion\. Get directions/i })
    expect(button).toHaveAttribute('aria-haspopup', 'dialog')
    expect(button).toHaveAttribute('aria-expanded', 'false')
    await user.click(button)
    expect(onOpenDirections).toHaveBeenCalledWith(button)
  })

  it('renders nothing when map_preview is missing, location is withheld, or URL is off-origin', () => {
    const { rerender, container } = render(<VenueMapPreview event={{ ...eventWithPreview, map_preview: null }} />)
    expect(container).toBeEmptyDOMElement()

    rerender(<VenueMapPreview event={{ ...eventWithPreview, venue_name: 'TBA' }} />)
    expect(container).toBeEmptyDOMElement()

    rerender(<VenueMapPreview event={{ ...eventWithPreview, map_preview: { url: 'https://maps.geoapify.com/v1/staticmap?apiKey=x', width: 1200, height: 600 } }} />)
    expect(container).toBeEmptyDOMElement()
  })

  it('keeps a reserved grey placeholder on image error instead of collapsing layout and recovers on a new URL', () => {
    const { rerender } = render(<VenueMapPreview event={eventWithPreview} />)
    const image = screen.getByAltText('Map of Tumon Bay Pavilion. Get directions')

    fireEvent.error(image)
    expect(screen.queryByAltText(/Tumon Bay Pavilion/)).not.toBeInTheDocument()
    expect(screen.queryByText('© OpenStreetMap contributors · Powered by Geoapify')).not.toBeInTheDocument()
    const placeholder = screen.getByTestId('venue-map-preview-placeholder')
    expect(placeholder).toHaveClass('aspect-[2/1]', 'bg-neutral-100')

    rerender(
      <VenueMapPreview
        event={{
          ...eventWithPreview,
          map_preview: {
            url: '/api/v1/events/reef-night/map_preview?v=fedcba9876543210',
            width: 1200,
            height: 600,
          },
        }}
      />,
    )
    expect(screen.getByAltText('Map of Tumon Bay Pavilion. Get directions')).toHaveAttribute(
      'src',
      'https://hafapass-api.onrender.com/api/v1/events/reef-night/map_preview?v=fedcba9876543210',
    )
  })
})
