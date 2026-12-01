# frozen_string_literal: true

class EventUpdate < ApplicationRecord
  include AppendOnlyRecord

  REDACTED_BODY = "[removed]"
  MAX_LENGTH = 500
  DAILY_LIMIT = 5
  # Mail clients detect raw URLs, domains, and addresses in plain text. The
  # template supplies the event link itself, so the composer takes no links.
  LINK_PATTERN = %r{(?:\b[a-z][a-z0-9+.-]*://|\b(?:mailto|tel):|\b[\p{L}\p{N}-]+(?:[.。．｡][\p{L}\p{N}-]+)*[.。．｡]\p{L}{2,}\b|\b(?:\d{1,3}\.){3}\d{1,3}\b)}i

  belongs_to :event
  belongs_to :actor_user, class_name: "User"
  has_one :notice_dispatch, class_name: "EventNoticeDispatch", dependent: :restrict_with_error

  validates :body, presence: true, length: { maximum: MAX_LENGTH }
  validate :plain_text_without_links

  scope :newest_first, -> { order(created_at: :desc, id: :desc) }

  def self.eligible_event?(event, at: Time.current)
    (event.published? || event.postponed?) && event.published_at? &&
      !event.policy_hold? && !event.sales_suspended? && event.effective_ends_at&.>(at)
  end

  def self.latest_for(event_id, included_event_ids: [])
    # A redacted update says nothing to buyers, so the latest readable one shows instead.
    where(event_id: [event_id, *included_event_ids]).where.not(body: REDACTED_BODY)
      .newest_first.includes(:event).first&.buyer_json
  end

  def buyer_json
    { id: id, body: body, organizer_name: organizer_name, event_title: event.title, created_at: created_at }
  end

  def redacted?
    body == REDACTED_BODY
  end

  # Keep the original record and actor/timing metadata. The outbox lock
  # serializes removing the text with creating delivery rows.
  def redact_body!(actor:, request: nil)
    raise ArgumentError, "Admin required" unless actor.admin?

    self.class.transaction do
      notice_dispatch&.lock!("FOR NO KEY UPDATE")
      lock!("FOR NO KEY UPDATE")
      next if redacted?

      update_columns(body: REDACTED_BODY)
      AuditLog.where(auditable: self, action: "event.update_queued").find_each do |entry|
        AuditLog.redact!(AuditLog.where(id: entry.id), after_data: entry.after_data.merge("body" => REDACTED_BODY))
      end
      AuditLogger.record!(action: "event.update_body_redacted", auditable: self, actor: actor,
        event: event, request: request)
    end
  end

  private

  def plain_text_without_links
    return if body.blank?

    errors.add(:body, :reserved) if redacted?
    errors.add(:body, :links) if LINK_PATTERN.match?(body.unicode_normalize(:nfkc))
    if AuditSanitizer.call(body, key: :body) != body || body.match?(/[\x00-\x08\x0b-\x1f\x7f]/)
      errors.add(:body, :sensitive)
    end
  end
end
