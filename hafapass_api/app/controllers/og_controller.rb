class OgController < ApplicationController
  skip_before_action :authenticate_user!

  # Old links resolve to the event, and every tag points crawlers at the
  # current link so shares consolidate on one URL.
  def event
    scope = Event.publicly_showable.where(organizer_profile_id: OrganizerProfile.verification_status_verified.select(:id))
    event = Event.find_by_public_slug!(params[:slug], scope: scope)
    if event.postponed? || event.cancelled?
      raise ActiveRecord::RecordNotFound unless event.published_at?

      title = I18n.t("event_updates.share.#{event.status}", title: event.title)
    else
      fee_terms = Commerce::ServiceFee.terms
      starting_price = event.ticket_types.select { |ticket_type| ticket_type.on_sale? && ticket_type.available_quantity.positive? }.map do |ticket_type|
        Commerce::ServiceFee.for_event(event, ticket_type.current_price_cents, terms: fee_terms).all_in_price_cents
      end.min
      price_text = starting_price && "From #{UsdMoney.format_cents(starting_price)} (includes fees)"
      title = [event.title, price_text].compact.join(" · ")
    end
    description = [price_text, event.short_description || event.description || "Get tickets on HåfaPass"]
      .compact.join(" · ").truncate(160)
    image_url = event.cover_image_url || "#{PublicSiteUrl.base}/og-default.jpg"
    canonical_url = PublicSiteUrl.event(event)

    render_preview(title: title, description: description, image_url: image_url, canonical_url: canonical_url)
  rescue ActiveRecord::RecordNotFound
    render html: %(<script>window.location.replace("#{PublicSiteUrl.base}/events");</script>).html_safe,
           content_type: "text/html", status: :not_found
  end

  def policy
    document = PolicyRegistry.public_documents[params[:slug]]
    raise ActiveRecord::RecordNotFound unless document

    render_preview(title: document.fetch("title"), description: document.fetch("summary"),
      image_url: "#{PublicSiteUrl.base}/og-default.jpg",
      canonical_url: "#{PublicSiteUrl.base}/policies/#{params[:slug]}")
  rescue ActiveRecord::RecordNotFound
    head :not_found
  end

  private

  def render_preview(title:, description:, image_url:, canonical_url:)
    html = <<~HTML
      <!DOCTYPE html>
      <html lang="en">
      <head>
        <meta charset="UTF-8" />
        <title>#{ERB::Util.html_escape(title)} | HåfaPass</title>
        <meta name="description" content="#{ERB::Util.html_escape(description)}" />
        <link rel="canonical" href="#{ERB::Util.html_escape(canonical_url)}" />

        <meta property="og:title" content="#{ERB::Util.html_escape(title)}" />
        <meta property="og:description" content="#{ERB::Util.html_escape(description)}" />
        <meta property="og:image" content="#{ERB::Util.html_escape(image_url)}" />
        <meta property="og:url" content="#{ERB::Util.html_escape(canonical_url)}" />
        <meta property="og:type" content="website" />
        <meta property="og:site_name" content="HåfaPass" />

        <meta name="twitter:card" content="summary_large_image" />
        <meta name="twitter:title" content="#{ERB::Util.html_escape(title)}" />
        <meta name="twitter:description" content="#{ERB::Util.html_escape(description)}" />
        <meta name="twitter:image" content="#{ERB::Util.html_escape(image_url)}" />

        <script>window.location.replace(#{ERB::Util.json_escape(canonical_url.to_json)});</script>
      </head>
      <body>
        <p>Redirecting to <a href="#{ERB::Util.html_escape(canonical_url)}">#{ERB::Util.html_escape(title)} on HåfaPass</a>...</p>
      </body>
      </html>
    HTML

    render html: html.html_safe, content_type: "text/html"
  end
end
