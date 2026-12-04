# frozen_string_literal: true

# HAFAPASS_LAUNCH_SCOPE and HAFAPASS_LAUNCH_CAPABILITIES control legacy features.
# Policy switches have separate revision and organization allowlist settings.
class LaunchCapabilities
  class ConfigurationError < StandardError; end

  FEATURES = %w[assigned_seating recurring_events advanced_sales_tools ticket_transfers door_card].freeze
  SCOPES = %w[general_admission full].freeze
  POLICY_SWITCHES = %w[age_no_refund_disclosure sponsor_public_claims captain_entered_player_lists].freeze

  def self.scope
    ENV["HAFAPASS_LAUNCH_SCOPE"].presence || ((Rails.env.production? || Rails.env.staging?) ? "general_admission" : "full")
  end

  def self.requested_capabilities
    ENV["HAFAPASS_LAUNCH_CAPABILITIES"].to_s.split(",").map { |name| name.strip.downcase }.reject(&:blank?).uniq
  end

  def self.unknown_capabilities
    requested_capabilities - FEATURES - POLICY_SWITCHES
  end

  # Extra capabilities only count when every requested name is known, so a typo
  # never half-applies a list.
  def self.additional_capabilities
    unknown_capabilities.empty? ? requested_capabilities : []
  end

  def self.configured?(allow_policy_activation: !Rails.env.staging?)
    SCOPES.include?(scope) && unknown_capabilities.empty? &&
      policy_configuration_error(allow_activation: allow_policy_activation).nil?
  end

  # Deployed environments refuse to boot with a misspelled scope or capability.
  def self.validate!
    raise ConfigurationError, "HAFAPASS_LAUNCH_SCOPE must be one of: #{SCOPES.join(', ')}" unless SCOPES.include?(scope)
    if unknown_capabilities.any?
      raise ConfigurationError, "HAFAPASS_LAUNCH_CAPABILITIES has unknown capabilities: #{unknown_capabilities.join(', ')} " \
        "(known: #{(FEATURES + POLICY_SWITCHES).join(', ')})"
    end

    error = policy_configuration_error(allow_activation: !Rails.env.staging?)
    raise ConfigurationError, error if error
  end

  def self.enabled?(feature, organization_id: nil)
    feature = feature.to_s
    return false unless SCOPES.include?(scope)
    return policy_enabled?(feature, organization_id) if POLICY_SWITCHES.include?(feature)
    return false unless FEATURES.include?(feature)

    scope == "full" || additional_capabilities.include?(feature)
  end

  def self.public_configuration
    configuration
  end

  def self.configuration(organization_id: nil)
    (FEATURES + POLICY_SWITCHES).index_with { |feature| enabled?(feature, organization_id: organization_id) }
  end

  def self.policy_enabled?(feature, organization_id)
    revision = ENV["HAFAPASS_POLICY_REVISION_#{feature.upcase}"].to_s
    allowlist = policy_allowlist("HAFAPASS_ALLOWLIST_#{feature.upcase}")
    return false unless allowlist && valid_policy_revision?(revision, allow_activation: !Rails.env.staging?)

    !revision.empty? || allowlist.include?(organization_id)
  end

  def self.policy_configuration_error(allow_activation:)
    POLICY_SWITCHES.each do |feature|
      revision_key = "HAFAPASS_POLICY_REVISION_#{feature.upcase}"
      unless valid_policy_revision?(ENV[revision_key].to_s, allow_activation: allow_activation)
        return "#{revision_key} must be unset or match the deployed approved policy revision where activation is allowed"
      end

      allowlist_key = "HAFAPASS_ALLOWLIST_#{feature.upcase}"
      return "#{allowlist_key} must contain comma-separated positive organization IDs" unless policy_allowlist(allowlist_key)
    end
    nil
  end

  def self.valid_policy_revision?(revision, allow_activation:)
    revision.empty? || (allow_activation && !PolicyRegistry.draft? && revision == PolicyRegistry.version)
  end

  def self.policy_allowlist(key)
    value = ENV[key].to_s
    return [] if value.empty?

    value.split(",", -1).map do |entry|
      id = entry.strip
      return unless id.match?(/\A[1-9][0-9]{0,18}\z/) && id.to_i <= (2**63 - 1)

      id.to_i
    end
  end

  private_class_method :policy_enabled?, :policy_configuration_error, :valid_policy_revision?, :policy_allowlist

  def self.event_supported?(event)
    return false if !enabled?(:assigned_seating) && event.event_seating_configuration.present?
    return false if !enabled?(:recurring_events) && (event.recurrence_rule.present? || event.recurrence_parent_id.present?)
    return true if enabled?(:advanced_sales_tools)

    !event.catalog_items.where(active: true).exists?
  end

  def self.required_for(controller:, action:, params:)
    case controller
    when "api/v1/event_seating"
      :assigned_seating unless action == "destroy_hold"
    when "api/v1/organizer/event_seating", "api/v1/organizer/venue_layouts"
      :assigned_seating unless %w[index show].include?(action)
    when "api/v1/organizer/events"
      return :ticket_transfers if %w[create update].include?(action) &&
        ActiveModel::Type::Boolean.new.cast(params[:transfers_enabled])

      :recurring_events if action == "generate_recurrences" ||
        (%w[create update].include?(action) && params[:recurrence_rule].present?)
    when "api/v1/organizer/catalog_items", "api/v1/organizer/promoters", "api/v1/organizer/communication_campaigns"
      :advanced_sales_tools unless %w[index show].include?(action)
    when "api/v1/ticket_transfers"
      :ticket_transfers unless action == "destroy"
    when "api/v1/me/ticket_transfers"
      :ticket_transfers unless action == "destroy"
    when "api/v1/orders"
      return :ticket_transfers if action == "create_transfer"
      return :assigned_seating if action == "exchange_seat"
      return unless action == "create"

      return :assigned_seating if params[:seat_hold_token].present?
      :advanced_sales_tools if params[:catalog_items].present?
    when "api/v1/organizer/box_office"
      :door_card if action == "create" && params[:payment_method] == "door_card"
    end
  end
end
