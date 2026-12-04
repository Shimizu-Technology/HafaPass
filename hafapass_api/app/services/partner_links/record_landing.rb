# frozen_string_literal: true

module PartnerLinks
  class RecordLanding
    class EventUnavailable < StandardError; end
    class InvalidPartner < StandardError; end

    Result = Data.define(:event, :promoter, :event_local_date, :recorded)

    def self.call(event_id: nil, event_slug: nil, referral_code:, anonymous_id:, at: Time.current)
      new(
        event_id: event_id,
        event_slug: event_slug,
        referral_code: referral_code,
        anonymous_id: anonymous_id,
        at: at
      ).call
    end

    def initialize(event_id:, event_slug:, referral_code:, anonymous_id:, at:)
      @event_id = event_id
      @event_slug = event_slug
      @referral_code = referral_code.to_s.strip.upcase
      @anonymous_id = anonymous_id
      @at = at
    end

    def call
      visitor_hash = Marketplace::VisitorIdentity.hash(@anonymous_id)
      event = resolve_discoverable_event!
      raise InvalidPartner, "Partner link is not valid for this event" if @referral_code.blank?

      promoter = event.promoters.find_by(code: @referral_code, active: true)
      raise InvalidPartner, "Partner link is not valid for this event" unless promoter

      local_date = @at.in_time_zone(event.event_time_zone).to_date
      recorded = insert_idempotently!(
        event: event,
        promoter: promoter,
        visitor_hash: visitor_hash,
        event_local_date: local_date
      )

      Result.new(event: event, promoter: promoter, event_local_date: local_date, recorded: recorded)
    rescue ActiveRecord::InvalidForeignKey
      raise InvalidPartner, "Partner link is not valid for this event"
    end

    private

    def resolve_discoverable_event!
      if @event_id.present?
        id = Integer(@event_id.to_s, 10, exception: false)
        raise EventUnavailable, "Event not found" unless id&.positive?

        Event.discoverable(@at).find(id)
      elsif @event_slug.present?
        Event.find_by_public_slug!(@event_slug.to_s, scope: Event.discoverable(@at))
      else
        raise EventUnavailable, "Event not found"
      end
    rescue ActiveRecord::RecordNotFound
      raise EventUnavailable, "Event not found"
    end

    def insert_idempotently!(event:, promoter:, visitor_hash:, event_local_date:)
      now = @at
      sql = ActiveRecord::Base.sanitize_sql_array([
        <<~SQL.squish,
          INSERT INTO marketplace_funnel_events
            (event_id, promoter_id, visitor_hash, stage, event_local_date, source, medium, campaign, occurred_at, created_at, updated_at)
          VALUES
            (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
          ON CONFLICT (promoter_id, visitor_hash, event_local_date)
          WHERE promoter_id IS NOT NULL AND stage = 0
          DO NOTHING
          RETURNING id
        SQL
        event.id,
        promoter.id,
        visitor_hash,
        MarketplaceFunnelEvent.stages.fetch("landing"),
        event_local_date,
        "partner_link",
        "partner_link",
        promoter.code.first(255),
        now,
        now,
        now
      ])
      MarketplaceFunnelEvent.connection.select_value(sql).present?
    end
  end
end
