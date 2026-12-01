class User < ApplicationRecord
  has_one :organizer_profile, dependent: :destroy
  has_many :orders, dependent: :nullify
  has_many :organization_memberships, dependent: :restrict_with_error
  has_many :organizations, through: :organization_memberships
  has_many :event_staff_assignments, dependent: :restrict_with_error
  has_many :event_scanner_invite_redemptions, dependent: :restrict_with_error
  has_many :scanner_devices, dependent: :restrict_with_error
  has_many :admission_actions, foreign_key: :actor_user_id, dependent: :restrict_with_error,
    inverse_of: :actor_user
  has_many :verified_card_present_accounts, class_name: "CardPresentAccount", foreign_key: :verified_by_user_id,
    dependent: :restrict_with_error, inverse_of: :verified_by_user
  has_many :card_present_payment_attempts, foreign_key: :initiated_by_user_id,
    dependent: :restrict_with_error, inverse_of: :initiated_by_user
  has_many :support_notes, foreign_key: :author_user_id, dependent: :restrict_with_error, inverse_of: :author_user
  has_many :held_tickets, class_name: "Ticket", foreign_key: :holder_user_id, dependent: :restrict_with_error
  has_many :initiated_ticket_transfers, class_name: "TicketTransfer", foreign_key: :initiated_by_user_id,
    dependent: :restrict_with_error
  has_many :accepted_ticket_transfers, class_name: "TicketTransfer", foreign_key: :accepted_by_user_id,
    dependent: :restrict_with_error
  has_many :communication_campaigns, foreign_key: :created_by_user_id, dependent: :restrict_with_error
  has_many :event_favorites, dependent: :destroy
  has_many :favorite_events, through: :event_favorites, source: :event
  has_many :organizer_follows, dependent: :destroy
  has_many :followed_organizations, through: :organizer_follows, source: :organization
  has_many :event_reminders, dependent: :destroy
  has_many :marketplace_collections, foreign_key: :created_by_user_id, dependent: :restrict_with_error
  has_many :distribution_links, foreign_key: :created_by_user_id, dependent: :restrict_with_error
  has_many :event_referrals, dependent: :destroy
  has_many :seat_hold_sessions, dependent: :nullify
  has_many :seat_audit_events, foreign_key: :actor_user_id, dependent: :nullify
  has_many :accessible_seat_releases, foreign_key: :released_by_user_id, dependent: :restrict_with_error
  has_many :payment_readiness_reviews, foreign_key: :actor_user_id, dependent: :restrict_with_error,
    inverse_of: :actor_user
  has_many :platform_capability_reviews, foreign_key: :actor_user_id, dependent: :restrict_with_error,
    inverse_of: :actor_user
  has_many :pilot_readiness_reviews, foreign_key: :actor_user_id, dependent: :restrict_with_error,
    inverse_of: :actor_user
  has_many :pilot_validation_reviews, foreign_key: :actor_user_id, dependent: :restrict_with_error,
    inverse_of: :actor_user
  has_many :event_day_rehearsal_reviews, foreign_key: :actor_user_id, dependent: :restrict_with_error,
    inverse_of: :actor_user
  has_many :requested_live_money_proof_authorizations, class_name: "LiveMoneyProofAuthorization",
    foreign_key: :requested_by_user_id, dependent: :restrict_with_error, inverse_of: :requested_by_user
  has_many :approved_live_money_proof_authorizations, class_name: "LiveMoneyProofAuthorization",
    foreign_key: :approved_by_user_id, dependent: :restrict_with_error, inverse_of: :approved_by_user
  has_many :live_money_proof_reviews, foreign_key: :actor_user_id, dependent: :restrict_with_error,
    inverse_of: :actor_user
  has_many :live_pilot_reviews, foreign_key: :actor_user_id, dependent: :restrict_with_error,
    inverse_of: :actor_user
  has_many :started_live_pilot_runs, class_name: "LivePilotRun", foreign_key: :started_by_user_id,
    dependent: :restrict_with_error, inverse_of: :started_by_user
  has_many :completed_live_pilot_runs, class_name: "LivePilotRun", foreign_key: :completed_by_user_id,
    dependent: :restrict_with_error, inverse_of: :completed_by_user
  has_many :live_pilot_run_actions, foreign_key: :actor_user_id, dependent: :nullify,
    inverse_of: :actor_user
  has_many :live_pilot_incidents, foreign_key: :actor_user_id, dependent: :restrict_with_error,
    inverse_of: :actor_user
  has_many :live_pilot_metric_snapshots, foreign_key: :recorded_by_user_id,
    dependent: :restrict_with_error, inverse_of: :recorded_by_user
  has_many :pilot_closeout_reviews, foreign_key: :actor_user_id,
    dependent: :restrict_with_error, inverse_of: :actor_user

  has_many :sent_platform_invitations, class_name: "PlatformInvitation", foreign_key: :invited_by_user_id,
    dependent: :restrict_with_error, inverse_of: :invited_by_user
  has_many :accepted_platform_invitations, class_name: "PlatformInvitation", foreign_key: :accepted_by_user_id,
    dependent: :nullify, inverse_of: :accepted_by_user

  enum :role, { attendee: 0, organizer: 1, admin: 2, support: 3 }

  before_save :sync_admin_since

  STAFF_ROLE_RANK = { "attendee" => 0, "organizer" => 0, "support" => 1, "admin" => 2 }.freeze

  def staff?
    admin? || support?
  end

  # "organizer" is a label, not a permission: organization access comes only
  # from an effective OrganizationMembership. Non-staff accounts carry the
  # label that matches their memberships.
  def derived_member_role
    organization_memberships.effective.exists? ? "organizer" : "attendee"
  end

  def sync_member_label!
    return if staff?

    label = derived_member_role
    update!(role: label) unless role == label
  end

  validates :clerk_id, presence: true, uniqueness: true

  private

  def sync_admin_since
    return if will_save_change_to_admin_since?

    now = Time.current
    unless admin?
      self.admin_since = nil
      return
    end

    if new_record?
      self.admin_since = now
    elsif role_in_database != "admin"
      self.admin_since = now
    elsif admin_since.nil?
      self.admin_since = updated_at_in_database || created_at || now
    end
  end
end
