# frozen_string_literal: true

require "digest"

class EventWaiver < ApplicationRecord
  include OperationalAuditable

  MINOR_AGE_MODES = %w[none age dob].freeze

  audits_operations :event_waiver,
    fields: %w[event_id active required content_digest collect_minor_age_mode],
    observe: %w[title body version ticket_type_ids]

  belongs_to :event
  has_many :waiver_acceptances, dependent: :restrict_with_error

  before_validation :normalize_ticket_type_ids
  before_validation :assign_content_digest
  before_destroy :ensure_not_awaiting_payment, prepend: true

  validates :title, :body, :version, :content_digest, presence: true
  validates :version, uniqueness: { scope: :event_id }
  validates :collect_minor_age_mode, inclusion: { in: MINOR_AGE_MODES }
  validate :accepted_content_is_immutable
  validate :ticket_types_belong_to_event
  validate :does_not_conflict_with_roster_ticket_type

  scope :published, -> { where(active: true).order(:id) }

  # Empty ticket_type_ids means the waiver applies to every ticket type.
  def applies_to_ticket_type?(ticket_type_id)
    ticket_type_ids.blank? || ticket_type_ids.include?(ticket_type_id.to_i)
  end

  def applies_to_any_ticket_type?(ids)
    Array(ids).any? { |id| applies_to_ticket_type?(id) }
  end

  def referenced_by_pending_checkout?
    return false unless persisted?

    pending_status = Order.statuses.fetch("pending")
    waiver_acceptances.joins(:order).where(orders: { event_id: event_id, status: pending_status }).exists? ||
      OrderItem.joins(:order).where(orders: { event_id: event_id, status: pending_status })
        .where("order_items.metadata @> ?", { "waiver_plans" => [{ "waivers" => [{ "event_waiver_id" => id }] }] }.to_json)
        .exists?
  end

  private

  def assign_content_digest
    self.content_digest = Digest::SHA256.hexdigest(JSON.generate({ title: title.to_s, body: body.to_s, version: version.to_s }))
  end

  def accepted_content_is_immutable
    return unless persisted? && (will_save_change_to_title? || will_save_change_to_body? || will_save_change_to_version?)
    return unless waiver_acceptances.exists?

    errors.add(:base, "Accepted waiver content is immutable; create a new version")
  end

  def ensure_not_awaiting_payment
    return unless referenced_by_pending_checkout?

    errors.add(:base, "Buyers have accepted or requested this waiver on an order waiting for payment. Deactivate the waiver instead of deleting it.")
    throw(:abort)
  end

  def normalize_ticket_type_ids
    return unless ticket_type_ids.is_a?(Array)

    ids = ticket_type_ids.map { |id| id.is_a?(Integer) ? id : (id.is_a?(String) && id.match?(/\A\d+\z/) ? id.to_i : id) }
    self.ticket_type_ids = ids.all? { |id| id.is_a?(Integer) && id.positive? } ? ids.uniq.sort : ids
  end

  def ticket_types_belong_to_event
    unless ticket_type_ids.is_a?(Array) && ticket_type_ids.all? { |id| id.is_a?(Integer) && id.positive? }
      errors.add(:ticket_type_ids, "must be a list of ticket types")
      return
    end
    added = ticket_type_ids - Array(ticket_type_ids_in_database)
    return if added.empty?

    known = event ? event.ticket_types.where(id: added).pluck(:id) : []
    errors.add(:ticket_type_ids, "must belong to this event") unless (added - known).empty?
  end

  def does_not_conflict_with_roster_ticket_type
    return unless active? && required? && event_id.present?

    config = RosterEventConfiguration.find_by(event_id: event_id)
    return unless config

    if applies_to_ticket_type?(config.ticket_type_id)
      errors.add(
        :ticket_type_ids,
        "cannot apply a required waiver to the reserved participant roster ticket type; limit scope to non-roster ticket types"
      )
    end
  end
end
