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
  it('renders a lazy-loaded, aspect-stable first-party map image that opens directions on click', async () => {
    const user = userEvent.setup()
    const onOpenDirections = vi.fn()

    render(<VenueMapPreview event={eventWithPreview} onOpenDirections={onOpenDirections} />)

    const image = screen.getByAltText('Map showing Tumon Bay Pavilion — open directions')
    expect(image).toHaveAttribute('src', 'https://hafapass-api.onrender.com/api/v1/events/reef-night/map_preview?v=0123456789abcdef')
    expect(image).toHaveAttribute('width', '1200')
    expect(image).toHaveAttribute('height', '600')
    expect(image).toHaveAttribute('loading', 'lazy')
    expect(image.getAttribute('src')).not.toContain('geoapify')

    const button = screen.getByRole('button', { name: /Map showing Tumon Bay Pavilion/i })
    expect(button).toHaveAttribute('aria-haspopup', 'dialog')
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

  it('hides gracefully when the image fails to load and recovers if a new preview URL arrives', () => {
    const { rerender, container } = render(<VenueMapPreview event={eventWithPreview} />)
    const image = screen.getByAltText(/Tumon Bay Pavilion/)

    fireEvent.error(image)
    expect(container).toBeEmptyDOMElement()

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
    expect(screen.getByAltText(/Tumon Bay Pavilion/)).toHaveAttribute(
      'src',
      'https://hafapass-api.onrender.com/api/v1/events/reef-night/map_preview?v=fedcba9876543210',
    )
  })
})
