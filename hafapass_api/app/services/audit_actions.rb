# frozen_string_literal: true

# The organization history is a projection of the private audit record. Keep
# visibility, required scope, and safe fields explicit; never infer them from
# an action prefix or from a caller's permissions.
class AuditActions
  AREAS = %w[organization team event_staff verification events tickets promotions attendees door scanning orders refunds disputes payouts payout_settings tax fees exports messaging marketing_partners privacy platform].freeze
  DISPLAY_FIELDS = %w[event_title subject_label team_member_label team_role ticket_type_label order_reference].freeze
  AUDIENCES = %w[org_owner org_manager org_finance admin_only].freeze

  class << self
    def fetch(action)
      DEFINITIONS.fetch(action.to_s, UNKNOWN)
    end

    def registered?(action)
      DEFINITIONS.key?(action.to_s)
    end

    def keys
      DEFINITIONS.keys
    end

    def tenant?(action)
      fetch(action).fetch(:tenant)
    end

    def event_required?(action)
      fetch(action).fetch(:event_required)
    end

    def visible_to?(action, audience)
      fetch(action).fetch(:audience).include?(audience.to_s)
    end

    # Input/output keys are the AuditLog JSON columns. Unknown/admin-only
    # actions produce empty projections. Nested objects and arrays are dropped,
    # even under allowed keys, so a new caller cannot smuggle private payloads.
    # This does not alter the private before_data/after_data/metadata record.
    def organization_definition(action, audience: :org_owner)
      definition = fetch(action)
      definition.merge(definition.fetch(:audience_variants, {}).fetch(audience.to_s, {}))
    end

    def organization_payload(action, audience: :org_owner, before_data: {}, after_data: {}, metadata: {})
      definition = organization_definition(action, audience: audience)
      inputs = { before_data: before_data, after_data: after_data, metadata: metadata }
      inputs.to_h do |column, data|
        allowed = definition.fetch(:organization_fields).fetch(column)
        filtered = data.is_a?(Hash) ? data.each_with_object({}) do |(key, value), result|
          next unless allowed.include?(key.to_s) && scalar?(value)

          result[key.to_s] = value
        end : {}
        [column, filtered]
      end
    end

    private

    def scalar?(value)
      value.nil? || value.is_a?(String) || value.is_a?(Numeric) || value == true || value == false
    end

    def deep_freeze(value)
      case value
      when Hash then value.each { |key, item| deep_freeze(key); deep_freeze(item) }
      when Array then value.each { |item| deep_freeze(item) }
      end
      value.freeze
    end

    def define(registry, area:, audience:, tenant:, event_required:, snapshots: [], metadata: [], manager_snapshots: nil, variants: {}, include_event_title: true, actions:)
      audiences = Array(audience).map(&:to_s)
      raise ArgumentError, "Invalid audit area" unless AREAS.include?(area)
      raise ArgumentError, "Invalid audit audience" unless (audiences - AUDIENCES).empty? && audiences.any?
      raise ArgumentError, "Admin history cannot be organization-visible" if audiences.include?("admin_only") && audiences.size > 1
      raise ArgumentError, "Organization owners must see organization-visible history" unless audiences == ["admin_only"] || audiences.include?("org_owner")
      raise ArgumentError, "Event scope requires a tenant" if event_required && !tenant
      fields = audiences == ["admin_only"] ? { before_data: [], after_data: [], metadata: [] } :
        { before_data: snapshots, after_data: snapshots, metadata: metadata }
      actions.each do |action, template|
        # Display context is captured once by AuditLogger; projection still
        # allows only the context appropriate to this action's audience.
        display_fields = (audiences == ["admin_only"] || !include_event_title) ? [] : ["event_title"]
        display_fields += %w[subject_label] if %w[ticket_type pricing_tier promo_code catalog_item campaign].include?(action.split(".").first)
        display_fields += %w[ticket_type_label quantity] if action.start_with?("guest_list.")
        display_fields += %w[team_member_label team_role] if %w[team event_staff].include?(area)
        display_fields += %w[order_reference amount_cents currency] if %w[refunds disputes payouts orders door].include?(area)
        fields_for_action = fields.merge(metadata: audiences == ["admin_only"] ? [] : (fields[:metadata] + display_fields).uniq)
        raise ArgumentError, "Duplicate audit action: #{action}" if registry.key?(action)

        registry[action] = deep_freeze({ area: area, audience: audiences.dup, tenant: tenant,
          event_required: event_required, organization_fields: fields_for_action, template: template,
          audience_variants: (audiences.include?("org_manager") ? { "org_manager" => {
            organization_fields: fields_for_action.merge(before_data: manager_snapshots || snapshots, after_data: manager_snapshots || snapshots)
          } } : {}).merge(variants.to_h do |audience, variant|
            [audience.to_s, { organization_fields: { before_data: variant.fetch(:snapshots), after_data: variant.fetch(:snapshots),
              metadata: variant.fetch(:metadata) }, sentence_template: variant.fetch(:templates).fetch(action) }]
          end) })
      end
    end
  end

  UNKNOWN = deep_freeze({ area: "platform", audience: ["admin_only"], tenant: false,
    event_required: false, organization_fields: { before_data: [], after_data: [], metadata: [] },
    template: "Recorded an unrecognized administrative action." })

  DEFINITIONS = begin
    registry = {}
    define registry, area: "messaging", audience: %w[admin_only], tenant: false, event_required: false,
      metadata: %w[scope count], actions: {
        "email.audience_exported" => "Exported an email audience.",
        "email.subscriber_suppressed" => "Unsubscribed a platform subscriber."
      }
    define registry, area: "exports", audience: %w[org_owner org_manager],
      tenant: true, event_required: true, metadata: %w[row_count], actions: {
        "waitlist.exported" => "Exported an event waitlist."
      }
    # Platform-wide admin exports have no organization; organizer exports always
    # pass an explicit tenant and are projected only inside that tenant.
    define registry, area: "exports", audience: %w[org_owner org_manager org_finance],
      tenant: false, event_required: false, metadata: %w[export_request_id row_count], actions: {
        "activity_log.export_requested" => "Requested an activity log export.",
        "activity_log.export_generated" => "Generated an activity log export.",
        "activity_log.export_downloaded" => "Downloaded an activity log export.",
        "activity_log.export_failed" => "Failed to export the activity log."
      }
    define registry, area: "organization", audience: %w[org_owner],
      tenant: true, event_required: false,
      snapshots: %w[name business_name business_description], metadata: %w[], actions: {
        "organization.created" => "Created the organization.",
        "organization.updated" => "Updated organization details.",
        "organization.created_by_admin" => "Created the organization on behalf of its owner.",
        "organization.marketing_postal_address_updated" => "Updated the organization marketing postal address."
      }

    define registry, area: "organization", audience: %w[org_owner],
      tenant: true, event_required: false,
      snapshots: %w[policy_version policy_accepted_at accepted_at], metadata: %w[], actions: {
        "organizer.policy_accepted" => "Accepted the organizer agreement."
      }

    define registry, area: "team", audience: %w[org_owner],
      tenant: true, event_required: false,
      snapshots: %w[role status accepted_at revoked_at expires_at target_user_id target_name], metadata: %w[membership_id], actions: {
        "organization.invitation_created" => "Invited a team member.",
        "organization.invitation_resent" => "Resent a team invitation.",
        "organization.invitation_accepted" => "Accepted a team invitation.",
        "organization.membership_revoked" => "Revoked team access.",
        "organization.membership_updated" => "Updated team access.",
        "organization.ownership_transferred" => "Transferred organization ownership."
      }

    define registry, area: "event_staff", audience: %w[org_owner org_manager],
      tenant: true, event_required: true,
      snapshots: %w[event_id role status expires_at target_user_id target_name], metadata: %w[], actions: {
        "event_staff.assigned" => "Assigned event staff.",
        "event_staff.updated" => "Updated an event staff assignment.",
        "event_staff.revoked" => "Revoked an event staff assignment.",
        "event_staff.invitation_revoked" => "Revoked an event staff invitation."
      }

    define registry, area: "event_staff", audience: %w[org_owner org_manager],
      tenant: true, event_required: true,
      snapshots: %w[event_id label role status max_uses uses_count expires_at revoked_at target_user_id target_name],
      metadata: %w[event_scanner_invite_link_id event_scanner_invite_redemption_id revoked_devices_count], actions: {
        "scanner_invite_link.created" => "Created a volunteer scanner invite link.",
        "scanner_invite_link.revoked" => "Revoked a volunteer scanner invite link.",
        "scanner_invite_link.joined" => "Joined as a door scanner via invite link.",
        "scanner_invite_link.volunteer_revoked" => "Revoked a volunteer scanner joined via invite link."
      }

    define registry, area: "verification", audience: %w[org_owner],
      tenant: true, event_required: false,
      snapshots: %w[verification_status verification_requested_at verification_request_version verified_at suspension_lifted_at], metadata: %w[], actions: {
        "organizer.verification_requested" => "Requested organizer verification.",
        "organizer.verification_request_updated" => "Updated an organizer verification request.",
        "organizer.verification_updated" => "Updated organizer verification status."
      }

    define registry, area: "events", audience: %w[org_owner org_manager],
      tenant: true, event_required: true,
      snapshots: %w[sales_suspended_at], metadata: %w[], actions: {
        "event.sales_resumed" => "Resumed event ticket sales.",
        "event.sales_suspended" => "Paused event ticket sales.",
        "event.preview_link_rotated" => "Replaced the event preview link.",
        "event.page_customized" => "Updated the event page design."
      }

    define registry, area: "events", audience: %w[org_owner org_manager],
      tenant: true, event_required: true,
      snapshots: %w[body recipient_count], metadata: %w[], actions: {
        "event.update_queued" => "Queued an operational event update."
      }

    define registry, area: "events", audience: %w[org_owner org_manager],
      tenant: true, event_required: true,
      snapshots: %w[organizer_sales_suspended_at], metadata: %w[], actions: {
        "seating.organizer_sales_suspended" => "Paused assigned-seat sales for the organizer.",
        "seating.organizer_sales_resumed" => "Resumed assigned-seat sales for the organizer."
      }

    define registry, area: "events", audience: %w[org_owner org_manager],
      tenant: true, event_required: true,
      snapshots: %w[enabled admissions_per_second], metadata: %w[], actions: {
        "event.checkout_waiting_room_updated" => "Updated the checkout waiting room."
      }

    define registry, area: "events", audience: %w[admin_only],
      tenant: true, event_required: true,
      snapshots: %w[], metadata: %w[], actions: {
        "event.update_body_redacted" => "Removed the text of an operational event update.",
        "event.policy_hold_placed" => "Placed an event policy hold.",
        "event.policy_hold_lifted" => "Released an event policy hold."
      }

    define registry, area: "refunds", audience: %w[org_owner org_finance],
      tenant: true, event_required: true,
      snapshots: %w[status amount_cents refunded_cents], metadata: %w[order_id refund_id run_id amount_cents], actions: {
        "event.cancellation_cash_refunded" => "Recorded a cash refund for a cancelled event.",
        "event.cancellation_card_refunded" => "Requested a card refund for a cancelled event.",
        "event.cancellation_refund_amount_changed" => "Updated the cancellation refund amount.",
        "event.cancellation_refunds_started" => "Started cancellation refunds.",
        "event.cancellation_refunds_completed" => "Completed cancellation refunds.",
        "event.legacy_cancellation_refunds_started" => "Started cancellation refunds for legacy orders."
      }

    define registry, area: "refunds", audience: %w[org_owner org_finance],
      tenant: true, event_required: true,
      snapshots: %w[], metadata: %w[run_id holder_count total_cents withheld_holder_count withheld_ticket_count], actions: {
        "event.pass_night_refunds_prepared" => "Prepared pro-rated pass refunds for a cancelled night."
      }

    define registry, area: "refunds", audience: %w[org_owner org_finance],
      tenant: true, event_required: true,
      snapshots: %w[status amount_cents], metadata: %w[order_id amount_cents], actions: {
        "refund.created" => "Requested a refund."
      }

    # Payment reconciliation and fraud review are platform finance work.
    define registry, area: "refunds", audience: %w[admin_only],
      tenant: true, event_required: true,
      snapshots: %w[], metadata: %w[], actions: {
        "reconciliation_exception.resolved" => "Resolved a payment reconciliation exception.",
        "order.fraud_refund_requested" => "Requested a fraud refund after a Stripe early fraud warning.",
        "order.admin_refund_requested" => "Requested an administrator refund for an order."
      }

    # Never-fulfilled capture classification (docs/design/never-fulfilled-captures.md §4.6).
    define registry, area: "orders", audience: %w[admin_only],
      tenant: true, event_required: true,
      snapshots: %w[], metadata: %w[], actions: {
        "never_fulfilled_capture.classified" => "Recorded a captured payment that HåfaPass did not fulfil.",
        "order.fulfilling_payment_recovered" => "Recorded which payment fulfilled a legacy order.",
        "buyer_return_posting.recorded" => "Recorded money returned to the buyer of an unfulfilled payment.",
        "dispute.loss_receipt_after_win" => "Kept a dispute loss notice that arrived after the dispute was won.",
        "repayment_operation.reserved" => "Reserved a payment's return to its buyer.",
        "repayment_operation.submission_requested" => "Sent a payment's return to its buyer to the card processor.",
        "repayment_operation.succeeded" => "Recorded that a payment's return to its buyer succeeded.",
        "repayment_operation.failed_terminal" => "Recorded that a payment's return to its buyer did not move money.",
        "repayment_operation.unknown" => "Recorded that a payment's return to its buyer has an unknown result.",
        "repayment_operation.adopted" => "Linked an earlier automatic refund to the payment's return workflow.",
        "reconciliation_exception.reopened" => "Reopened a payment's return to its buyer after money came back.",
        "never_fulfilled_capture.buyer_overpaid" => "Recorded that a buyer was repaid more than an unfulfilled payment.",
        "webhook_event.replayed" => "Applied a stored Stripe notice to the payment it describes.",
        "never_fulfilled_capture.sale_effects_held" => "Recorded a refund or lost dispute without changing a sale it is not proven to belong to.",
        "never_fulfilled_capture.sale_effects_released" => "Applied or closed the held sale changes of a refund or lost dispute."
      }

    # A paid late completion used a promo code past max_uses (see
    # OrderLifecycle#finalize_promo!). Platform review only.
    define registry, area: "promotions", audience: %w[admin_only],
      tenant: true, event_required: true,
      snapshots: %w[], metadata: %w[], actions: {
        "promo_code.over_redeemed" => "Completed a late-paid order over its code's use or per-buyer limit."
      }

    define registry, area: "refunds", audience: %w[org_owner org_finance],
      tenant: true, event_required: true,
      snapshots: %w[status amount_cents], metadata: %w[operation retry_refund_id amount_cents order_id refund_id provider_status], actions: {
        "refund_reconciliation.action_attempted" => "Attempted a refund reconciliation action.",
        "refund_reconciliation.unable" => "Could not complete refund reconciliation.",
        "refund_reconciliation.retry" => "Retried a refund.",
        "refund_reconciliation.cancellation_retry" => "Retried a cancellation refund.",
        "refund_reconciliation.request_executed" => "Executed an approved refund request.",
        "refund_reconciliation.resynced" => "Refreshed the refund provider status.",
        "refund_reconciliation.manual_return" => "Recorded a manual refund return.",
        "refund_reconciliation.overdue" => "Flagged an overdue refund."
      }

    define registry, area: "scanning", audience: %w[org_owner org_manager],
      tenant: true, event_required: true,
      snapshots: %w[result reason_code ticket_id], metadata: %w[event_id], actions: {
        "ticket.checked_in" => "Checked in a ticket.",
        "ticket.admission_reconciled" => "Reconciled a ticket admission.",
        "ticket.check_in_reversed" => "Reversed a ticket check-in.",
        "ticket.re_entry_exited" => "Recorded a ticket exit scan."
      }

    define registry, area: "scanning", audience: %w[org_owner org_manager],
      tenant: true, event_required: true,
      snapshots: %w[result reason_code ticket_id], metadata: %w[event_id override_action override_justification], actions: {
        "ticket.re_entry_overridden" => "Overrode a ticket re-entry status."
      }

    define registry, area: "scanning", audience: %w[org_owner org_manager],
      tenant: true, event_required: true,
      snapshots: %w[status], metadata: %w[event_id], actions: {
        "scanner_device.authorized" => "Authorized an event scanner device.",
        "scanner_device.revoked" => "Revoked an event scanner device."
      }

    define registry, area: "scanning", audience: %w[org_owner org_manager],
      tenant: true, event_required: true,
      snapshots: %w[], metadata: %w[entry_count window_start window_end], actions: {
        "scanner_device.journal_recovered" => "Recovered a reviewed offline admission journal."
      }

    define registry, area: "orders", audience: %w[org_owner org_finance],
      tenant: true, event_required: true,
      snapshots: %w[], metadata: %w[recovered_tickets], actions: {
        "guest_purchase.recovered" => "Linked a guest purchase to its buyer account."
      }

    define registry, area: "messaging", audience: %w[org_owner org_manager],
      tenant: true, event_required: true,
      snapshots: %w[], metadata: %w[message_delivery_id], actions: {
        "order.fulfillment_resent" => "Resent ticket fulfillment."
      }

    define registry, area: "messaging", audience: %w[admin_only],
      tenant: false, event_required: false,
      snapshots: %w[], metadata: %w[], actions: {
        "message_delivery.replayed" => "Replayed a message delivery.",
        "message_provider_event.external_confirmed" => "Confirmed an external email receipt using reviewed evidence.",
        "message_provider_event.external_source_confirmed" => "Confirmed an external email receipt from signed application provenance."
      }

    define registry, area: "exports", audience: %w[org_owner org_manager],
      tenant: true, event_required: true,
      snapshots: %w[], metadata: %w[row_count export_request_id outcome view], actions: {
        "sales.exported" => "Exported an event sales summary.",
        "sales.export_requested" => "Requested an event sales export.",
        "sales.export_generated" => "Generated an event sales export.",
        "sales.export_downloaded" => "Downloaded an event sales export.",
        "sales.export_failed" => "Failed to generate an event sales export.",
        "sales.export_download_failed" => "Failed to download an event sales export.",
        "sales.door_list_exported" => "Exported an event door list.",
        "sales.emergency_door_list_exported" => "Exported an emergency event door list."
      }

    define registry, area: "exports", audience: %w[org_owner org_finance],
      tenant: true, event_required: false,
      snapshots: %w[], metadata: %w[row_count format scope event_id export], actions: {
        "finance.exported" => "Exported a finance summary."
      }

    define registry, area: "tax", audience: %w[org_owner org_finance],
      tenant: true, event_required: false,
      snapshots: %w[], metadata: %w[year], actions: {
        "annual_tax_report.statement_downloaded" => "Downloaded an annual tax statement."
      }

    define registry, area: "tax", audience: %w[org_owner],
      tenant: true, event_required: false,
      snapshots: %w[], metadata: %w[certification_version], actions: {
        "organizer_tax_information.updated" => "Updated organizer tax information."
      }

    define registry, area: "tax", audience: %w[org_owner],
      tenant: true, event_required: false,
      snapshots: %w[backup_withholding_required tin_matching_status], metadata: %w[], actions: {
        "tax_information.withholding_flag_changed" => "Updated tax withholding status."
      }

    define registry, area: "tax", audience: %w[admin_only],
      tenant: true, event_required: false,
      snapshots: %w[], metadata: %w[], actions: {
        "tax_information.b_notice_generated" => "Generated a tax B notice.",
        "tax_information.b_notice_sent" => "Sent a tax B notice.",
        "tax_information.irs_notice_received" => "Recorded receipt of a tax notice.",
        "tax_information.second_b_notice_validated" => "Validated a second tax B notice."
      }

    define registry, area: "tax", audience: %w[admin_only],
      tenant: false, event_required: false,
      snapshots: %w[], metadata: %w[], actions: {
        "annual_tax_report.setting_updated" => "Updated annual tax report settings.",
        "annual_tax_report.exported" => "Exported platform annual tax reports.",
        "annual_tax_thresholds.updated" => "Updated annual tax thresholds.",
        "tax_report.exported" => "Exported platform tax reports.",
        "tin_matching.exported" => "Exported a taxpayer identification matching batch.",
        "tin_matching.imported" => "Imported taxpayer identification matching results.",
        "tin_matching.import_failed" => "Failed to import taxpayer identification matching results."
      }

    define registry, area: "payout_settings", audience: %w[org_owner],
      tenant: true, event_required: false,
      snapshots: %w[provider status charges_enabled payouts_enabled details_submitted last_synced_at], metadata: %w[], actions: {
        "connected_account.onboarding_started" => "Started payout account setup.",
        "connected_account.payout_details_updated" => "Updated payout account details."
      }

    define registry, area: "payout_settings", audience: %w[org_owner org_finance],
      tenant: true, event_required: false,
      snapshots: %w[payout_connected_account_id], actions: {
        "connected_account.destination_selected" => "Selected the payout destination."
      }

    define registry, area: "payout_settings", audience: %w[org_owner org_finance],
      tenant: true, event_required: false,
      snapshots: %w[provider organization_name review_by], actions: {
        "payout_method.approved" => "Approved the payout method.",
        "payout_method.changes_requested" => "Asked for changes to the payout method."
      }

    define registry, area: "payout_settings", audience: %w[admin_only],
      tenant: true, event_required: false,
      snapshots: %w[], metadata: %w[], actions: {
        "connected_account.synced" => "Synchronized payout account provider data.",
        "connected_account.readiness_recomputed" => "Recomputed payout account readiness.",
        "connected_account.readiness_approved" => "Approved payout account readiness.",
        "connected_account.readiness_revoked" => "Revoked payout account readiness approval."
      }

    define registry, area: "payouts", audience: %w[org_owner org_finance],
      tenant: true, event_required: true,
      snapshots: %w[status paid_at check_amount_cents under_withheld_cents withheld_cents withholding_rate_bps carried_withholding_cents], metadata: %w[amount_cents settlement_id adjustment_id delta_cents], actions: {
        "payout.pending" => "Marked a payout pending.",
        "payout.processing" => "Marked a payout processing.",
        "payout.paid" => "Marked a payout paid.",
        "payout.failed" => "Marked a payout failed.",
        "payout.reversed" => "Marked a payout reversed.",
        "payout.held" => "Marked a payout held.",
        "payout.withholding_review_required" => "Flagged a payout for withholding review.",
        "payout.provider_result_conflict" => "Flagged conflicting payout provider results.",
        "payout.late_result_held" => "Kept a late payout result on hold.",
        "payout.late_result_ignored" => "Ignored a late payout result.",
        "payout.under_withholding_carried" => "Carried a payout withholding shortfall.",
        "payout.under_withholding_collected" => "Collected a payout withholding shortfall.",
        "payout.held_for_cancellation" => "Held a payout for event cancellation.",
        "payout.released_from_cancellation_hold" => "Released a payout cancellation hold.",
        "payout.check_amount_adjusted" => "Adjusted a payout check amount.",
        "payout.reconciled" => "Reconciled a payout.",
        "payout.backup_withholding_overridden" => "Overrode payout backup withholding.",
        "payout.backup_withholding_recalculated" => "Recalculated payout backup withholding."
      }

    define registry, area: "payouts", audience: %w[org_owner org_finance],
      tenant: true, event_required: true,
      snapshots: %w[gross_cents discount_cents refund_cents net_cents platform_fee_cents processing_fee_cents platform_processing_fee_cents organizer_proceeds_cents reserve_cents adjustment_cents payable_cents paid_cents negative_balance_cents version], metadata: %w[settlement_id], actions: {
        "settlement.finalized" => "Finalized an event settlement."
      }

    define registry, area: "payouts", audience: %w[org_owner org_finance],
      tenant: true, event_required: true,
      snapshots: %w[], metadata: %w[settlement_id], actions: {
        "payout_reserve.skipped" => "Finalized an event statement without the standard chargeback reserve."
      }

    define registry, area: "fees", audience: %w[org_owner org_finance],
      tenant: true, event_required: false,
      snapshots: %w[id kind amount_cents currency status effective_at event_id], metadata: %w[original_adjustment_id], actions: {
        "balance_adjustment.posted" => "Posted an organization balance adjustment.",
        "balance_adjustment.reversed" => "Reversed an organization balance adjustment."
      }

    define registry, area: "fees", audience: %w[org_owner org_finance],
      tenant: true, event_required: false,
      snapshots: %w[], metadata: %w[fee_change_id], actions: {
        "site_settings.fee_change_acknowledged" => "Acknowledged an upcoming fee change."
      }

    # Admin reconciliation review (Admin -> Reconciliation). Some exceptions
    # (payment_not_found and similar) have no order, so a manual resolution
    # does not require an organization; when one exists the logger infers it.
    define registry, area: "refunds", audience: %w[admin_only],
      tenant: false, event_required: false,
      snapshots: %w[], metadata: %w[], actions: {
        "reconciliation_exception.manually_resolved" => "Resolved a payment reconciliation exception with a review note.",
        "reconciliation_exception.resolved_without_ledger_change" =>
          "Resolved a payment reconciliation exception after verifying no refund or payment record needed to change.",
        "reconciliation_exception.reviewed_no_action" => "Resolved a Stripe early fraud warning without refunding the order."
      }

    define registry, area: "refunds", audience: %w[admin_only],
      tenant: true, event_required: true,
      snapshots: %w[], metadata: %w[], actions: {
        "reconciliation_exception.buyer_refund_requested" => "Requested a refund of a card payment that arrived after its order was released."
      }

    define registry, area: "fees", audience: %w[admin_only],
      tenant: true, event_required: false,
      snapshots: %w[], metadata: %w[], actions: {
        "site_settings.fee_change_notice_skipped" => "Skipped a fee change notice delivery."
      }

    define registry, area: "platform", audience: %w[admin_only],
      tenant: false, event_required: false,
      snapshots: %w[], metadata: %w[], actions: {
        "site_settings.updated" => "Updated platform settings.",
        "site_settings.payment_mode_changed" => "Changed the platform payment mode.",
        "site_settings.retention_purge_changed" => "Changed platform retention purge settings.",
        "site_settings.fee_terms_updated" => "Updated platform fee terms.",
        "site_settings.fee_terms_scheduled" => "Scheduled platform fee terms.",
        "site_settings.fee_terms_activated" => "Activated platform fee terms.",
        "site_settings.fee_terms_activation_blocked" => "Blocked platform fee term activation."
      }

    define registry, area: "door", audience: %w[org_owner org_manager org_finance],
      tenant: true, event_required: true,
      snapshots: %w[status amount_cents], metadata: %w[lifecycle_result],
      variants: { org_manager: { snapshots: [], metadata: %w[event_title], templates: {
        "card_present.payment_succeeded" => "%{actor} recorded a door sale for %{event}.",
        "card_present.payment_failed" => "A card payment at the door failed.",
        "card_present.payment_result_unknown" => "A card payment at the door needs review."
      } } }, actions: {
        "card_present.payment_succeeded" => "Completed a card-present payment.",
        "card_present.payment_failed" => "Failed a card-present payment.",
        "card_present.payment_result_unknown" => "Flagged an unknown card-present payment result."
      }

    define registry, area: "payout_settings", audience: %w[admin_only],
      tenant: true, event_required: false,
      snapshots: %w[], metadata: %w[], actions: {
        "card_present.account_updated" => "Updated a card-present merchant account."
      }

    define registry, area: "privacy", audience: %w[admin_only],
      tenant: false, event_required: false,
      snapshots: %w[], metadata: %w[], actions: {
        "privacy_request.submitted" => "Submitted a privacy request.",
        "privacy_request.verified" => "Verified a privacy request.",
        "privacy_request.executed" => "Executed a privacy request.",
        "privacy_request.external_cleanup_retried" => "Retried external privacy cleanup."
      }

    define registry, area: "privacy", audience: %w[admin_only],
      tenant: false, event_required: false,
      snapshots: %w[], metadata: %w[], actions: {
        "legal_hold.placed" => "Placed a legal hold.",
        "legal_hold.released" => "Released a legal hold."
      }

    define registry, area: "platform", audience: %w[admin_only],
      tenant: false, event_required: false,
      snapshots: %w[], metadata: %w[], actions: {
        "monitoring.test_alert_sent" => "Sent a labelled test alert to error monitoring.",
        "support.lookup" => "Looked up a support subject.",
        "user.role_updated" => "Updated a platform user role.",
        "operations.synthetic_data_purged" => "Purged synthetic platform data."
      }

    define registry, area: "platform", audience: %w[admin_only],
      tenant: true, event_required: false,
      snapshots: %w[], metadata: %w[], actions: {
        "support.note_created" => "Added an internal support note."
      }

    define registry, area: "platform", audience: %w[admin_only],
      tenant: false, event_required: false,
      snapshots: %w[], metadata: %w[], actions: {
        "platform.invitation_created" => "Created a platform invitation.",
        "platform.invitation_resent" => "Resent a platform invitation.",
        "platform.invitation_revoked" => "Revoked a platform invitation.",
        "platform.invitation_accepted" => "Accepted a platform invitation."
      }

    define registry, area: "platform", audience: %w[admin_only],
      tenant: false, event_required: false,
      snapshots: %w[], metadata: %w[], actions: {
        "platform_capability.submitted" => "Submitted platform capability evidence.",
        "platform_capability.approved" => "Approved platform capability evidence.",
        "platform_capability.rejected" => "Rejected platform capability evidence.",
        "platform_capability.revoked" => "Revoked platform capability approval."
      }

    define registry, area: "platform", audience: %w[admin_only],
      tenant: true, event_required: false,
      snapshots: %w[], metadata: %w[], actions: {
        "payment_readiness.submitted" => "Submitted payment readiness evidence.",
        "payment_readiness.approved" => "Approved payment readiness evidence.",
        "payment_readiness.rejected" => "Rejected payment readiness evidence.",
        "payment_readiness.revoked" => "Revoked payment readiness approval."
      }

    define registry, area: "platform", audience: %w[admin_only],
      tenant: true, event_required: true,
      snapshots: %w[], metadata: %w[], actions: {
        "pilot_readiness.submitted" => "Submitted pilot readiness evidence.",
        "pilot_readiness.approved" => "Approved pilot readiness evidence.",
        "pilot_readiness.rejected" => "Rejected pilot readiness evidence.",
        "pilot_readiness.revoked" => "Revoked pilot readiness approval."
      }

    define registry, area: "platform", audience: %w[admin_only],
      tenant: true, event_required: true,
      snapshots: %w[], metadata: %w[], actions: {
        "pilot_validation.submitted" => "Submitted pilot validation evidence.",
        "pilot_validation.approved" => "Approved pilot validation evidence.",
        "pilot_validation.rejected" => "Rejected pilot validation evidence.",
        "pilot_validation.revoked" => "Revoked pilot validation approval."
      }

    define registry, area: "platform", audience: %w[admin_only],
      tenant: true, event_required: true,
      snapshots: %w[], metadata: %w[], actions: {
        "event_day_rehearsal.submitted" => "Submitted event-day rehearsal evidence.",
        "event_day_rehearsal.approved" => "Approved event-day rehearsal evidence.",
        "event_day_rehearsal.rejected" => "Rejected event-day rehearsal evidence.",
        "event_day_rehearsal.revoked" => "Revoked event-day rehearsal approval."
      }

    define registry, area: "platform", audience: %w[admin_only],
      tenant: true, event_required: true,
      snapshots: %w[], metadata: %w[], actions: {
        "live_money_proof.submitted" => "Submitted live-money proof evidence.",
        "live_money_proof.approved" => "Approved live-money proof evidence.",
        "live_money_proof.rejected" => "Rejected live-money proof evidence.",
        "live_money_proof.revoked" => "Revoked live-money proof approval."
      }

    define registry, area: "platform", audience: %w[admin_only],
      tenant: true, event_required: true,
      snapshots: %w[], metadata: %w[], actions: {
        "live_pilot.submitted" => "Submitted live pilot evidence.",
        "live_pilot.approved" => "Approved live pilot evidence.",
        "live_pilot.rejected" => "Rejected live pilot evidence.",
        "live_pilot.revoked" => "Revoked live pilot approval."
      }

    define registry, area: "platform", audience: %w[admin_only],
      tenant: true, event_required: true,
      snapshots: %w[], metadata: %w[], actions: {
        "pilot_closeout.submitted" => "Submitted pilot closeout evidence.",
        "pilot_closeout.approved" => "Approved pilot closeout evidence.",
        "pilot_closeout.rejected" => "Rejected pilot closeout evidence.",
        "pilot_closeout.revoked" => "Revoked pilot closeout approval."
      }

    define registry, area: "platform", audience: %w[admin_only],
      tenant: true, event_required: true,
      snapshots: %w[], metadata: %w[], actions: {
        "live_money_proof.authorization_requested" => "Requested live-money proof authorization.",
        "live_money_proof.authorization_approved" => "Approved live-money proof authorization.",
        "live_money_proof.authorization_revoked" => "Revoked live-money proof authorization.",
        "live_money_proof.authorization_consumed" => "Used live-money proof authorization."
      }

    define registry, area: "platform", audience: %w[admin_only],
      tenant: true, event_required: true,
      snapshots: %w[], metadata: %w[], actions: {
        "live_pilot_run.started" => "Started a live pilot run.",
        "live_pilot_run.paused" => "Paused a live pilot run.",
        "live_pilot_run.resumed" => "Resumed a live pilot run.",
        "live_pilot_run.completed" => "Completed a live pilot run.",
        "live_pilot_run.aborted" => "Aborted a live pilot run."
      }

    define registry, area: "platform", audience: %w[admin_only],
      tenant: true, event_required: true,
      snapshots: %w[], metadata: %w[], actions: {
        "live_pilot_incident.reported" => "Reported a live pilot incident.",
        "live_pilot_incident.resolved" => "Resolved a live pilot incident.",
        "live_pilot_metrics.recorded" => "Recorded live pilot metrics."
      }

    define registry, area: "platform", audience: %w[admin_only],
      tenant: false, event_required: false, actions: {
        "platform.activity_logging_started" => "Started platform activity logging."
      }

    define registry, area: "platform", audience: %w[admin_only], tenant: false, event_required: false, actions: {
      "platform.demo_seed_completed" => "Created the local demo fixture set."
    }

    define registry, area: "events", audience: %w[org_owner org_manager], tenant: true, event_required: true,
      snapshots: %w[operational_status], metadata: %w[event_seat_id ticket_id venue_layout_id event_seat_count previous_event_seat_id target_event_seat_id], actions: {
        "seating.configuration_activated" => "Activated event seating.",
        "seat.status_changed" => "Changed a seat's availability.",
        "accessible_seat.released" => "Released an accessible seat.",
        "seat.exchanged" => "Exchanged a ticket's seat.",
        "seat.released_from_ticket" => "Released a cancelled ticket's seat."
      }

    define registry, area: "messaging", audience: %w[org_owner org_manager],
      tenant: true, event_required: true,
      snapshots: %w[status scheduled_at], metadata: %w[campaign_id recipient_count], actions: {
        "campaign.created" => "Created a campaign.",
        "campaign.updated" => "Updated a campaign.",
        "campaign.deleted" => "Deleted a campaign.",
        "campaign.scheduled" => "Scheduled a campaign.",
        "campaign.send_requested" => "Requested a campaign send.",
        "campaign.send_completed" => "Queued a campaign for delivery.",
        "campaign.reauthorization_failed" => "Blocked a campaign because the sender lost permission.",
        "campaign.recovered" => "Retried a campaign after authorized review.",
        "campaign.send_failed" => "Failed to queue a campaign for delivery."
      }

    define registry, area: "scanning", audience: %w[org_owner org_manager],
      tenant: true, event_required: true,
      snapshots: %w[status lease_expires_at], metadata: %w[event_id manifest_version entry_count], actions: {
        "scanner_device.lease_updated" => "Updated an event scanner authorization lease.",
        "scanner_device.renamed" => "Renamed an event scanner device.",
        "scanner_device.manifest_downloaded" => "Downloaded an event scanner manifest."
      }

    define registry, area: "events", audience: %w[org_owner org_manager],
      tenant: true, event_required: true,
      snapshots: %w[status organization_id organizer_profile_id venue_id starts_at ends_at doors_open_at timezone category age_restriction max_capacity fee_policy buyer_fee_percent is_featured show_attendees transfers_enabled re_entry_mode re_entry_max_count re_entry_cutoff_time re_entry_cooldown_minutes recurrence_parent_id recurrence_rule recurrence_end_date], metadata: %w[source_event_id event_state_change_id ticket_count], actions: {
        "event.created" => "Created an event.",
        "event.updated" => "Updated an event.",
        "event.deleted" => "Deleted an event.",
        "event.cloned" => "Cloned event.",
        "event.recurrence_created" => "Created a recurring event.",
        "event.published" => "Published event.",
        "event.postponed" => "Postponed event.",
        "event.resumed" => "Resumed event.",
        "event.cancelled" => "Cancelled event.",
        "event.completed" => "Completed event.",
        "event.archived" => "Archived event.",
        "event.unarchived" => "Restored an archived event."
      }

    define registry, area: "tickets", audience: %w[org_owner org_manager],
      tenant: true, event_required: true,
      snapshots: %w[ticket_type_id quantity purpose auto_release_at issued_quantity released_quantity corrected_quantity sponsor_package_id], metadata: %w[], actions: {
        "inventory_allocation.created" => "Created an inventory hold.",
        "inventory_allocation.updated" => "Updated an inventory hold.",
        "inventory_allocation.deleted" => "Deleted an inventory hold.",
        "inventory_allocation.issued" => "Issued tickets from an inventory hold.",
        "inventory_allocation.released" => "Released tickets from an inventory hold.",
        "inventory_allocation.corrected" => "Recorded a comp correction on an inventory hold."
      }

    define registry, area: "tickets", audience: %w[org_owner org_manager],
      tenant: true, event_required: false, snapshots: %w[organization_id archived_at], metadata: %w[], actions: {
        "sponsor.created" => "Created a sponsor.",
        "sponsor.updated" => "Updated a sponsor.",
        "sponsor.deleted" => "Deleted a sponsor."
      }

    define registry, area: "tickets", audience: %w[org_owner org_manager],
      tenant: true, event_required: false, snapshots: %w[sponsor_id organization_id event_id event_series_id state claim_deadline_at per_claim_cap closed_at],
      metadata: %w[], actions: {
        "sponsor_package.created" => "Created a sponsor package.",
        "sponsor_package.updated" => "Updated a sponsor package.",
        "sponsor_package.deleted" => "Deleted a sponsor package."
      }

    define registry, area: "tickets", audience: %w[org_owner org_manager],
      tenant: true, event_required: false, snapshots: %w[claim_deadline_at], metadata: %w[message_delivery_id event_id], actions: {
        "sponsor_package.deadline_reminder_queued" => "Queued a sponsor deadline reminder."
      }

    define registry, area: "tickets", audience: %w[org_owner org_manager],
      tenant: true, event_required: false, snapshots: %w[],
      metadata: %w[issued_order_count issued_ticket_count order_ids allocation_ids], actions: {
        "sponsor_package.comps_issued" => "Issued named sponsor comps."
      }

    define registry, area: "tickets", audience: %w[org_owner org_manager],
      tenant: true, event_required: false, snapshots: %w[],
      metadata: %w[issued_order_count recipient_count claim_id allocation_ids], actions: {
        "sponsor_package.claim_issued" => "Issued tickets via a public sponsor claim link."
      }

    define registry, area: "tickets", audience: %w[org_owner org_manager],
      tenant: true, event_required: false, snapshots: %w[],
      metadata: %w[previous_link_id], actions: {
        "sponsor_claim_link.created" => "Created a sponsor claim link.",
        "sponsor_claim_link.rotated" => "Rotated a sponsor claim link.",
        "sponsor_claim_link.revoked" => "Revoked a sponsor claim link."
      }

    define registry, area: "tickets", audience: %w[org_owner org_manager],
      tenant: true, event_required: false, snapshots: %w[],
      metadata: %w[old_ticket_id old_order_id replacement_order_id replacement_ticket_id allocation_id], actions: {
        "sponsor_package.comp_corrected" => "Corrected a named sponsor comp."
      }

    define registry, area: "tickets", audience: %w[org_owner org_manager],
      tenant: true, event_required: true, snapshots: %w[sponsor_package_id event_id ticket_type_id inventory_allocation_id per_type_cap],
      metadata: %w[], actions: {
        "sponsor_package_line.created" => "Linked a sponsor hold.",
        "sponsor_package_line.updated" => "Updated a sponsor hold link.",
        "sponsor_package_line.deleted" => "Unlinked a sponsor hold."
      }

    define registry, area: "tickets", audience: %w[org_owner org_manager],
      tenant: true, event_required: true,
      snapshots: %w[event_id price_cents quantity_available max_per_order max_per_buyer door_allocation sort_order sales_start_at sales_end_at
        attendee_info_mode door_check_mode scanner_show_buyer visibility admissions_per_night pass_transfer_cap], metadata: %w[source_event_id event_state_change_id ticket_count], actions: {
        "ticket_type.created" => "Created a ticket type.",
        "ticket_type.updated" => "Updated a ticket type.",
        "ticket_type.deleted" => "Deleted a ticket type."
      }

    define registry, area: "tickets", audience: %w[org_owner org_manager],
      tenant: true, event_required: true,
      snapshots: %w[], metadata: %w[ticket_type_id parent_ticket_count issued_ticket_count included_event_count], actions: {
        "ticket_type.pass_holders_synced" => "Synced multi-night pass holder tickets."
      }

    define registry, area: "tickets", audience: %w[org_owner org_manager],
      tenant: true, event_required: true,
      snapshots: %w[sales_paused_at], metadata: %w[ticket_type_id cancelled_event_id], actions: {
        "ticket_type.pass_sales_paused" => "Paused pass sales after an included night was cancelled.",
        "ticket_type.pass_sales_resumed" => "Resumed pass sales."
      }

    define registry, area: "tickets", audience: %w[org_owner org_manager],
      tenant: true, event_required: true,
      snapshots: %w[age_restriction_override], metadata: %w[ticket_type_id admission_event_ids previous_override new_override], actions: {
        "ticket_type.age_rule_tightened" => "Tightened the age restriction override on a ticket type."
      }

    define registry, area: "tickets", audience: %w[org_owner org_manager],
      tenant: true, event_required: true,
      snapshots: %w[ticket_type_id price_cents tier_type quantity_limit starts_at ends_at position], metadata: %w[source_event_id event_state_change_id ticket_count], actions: {
        "pricing_tier.created" => "Created a pricing tier.",
        "pricing_tier.updated" => "Updated a pricing tier.",
        "pricing_tier.deleted" => "Deleted a pricing tier."
      }

    define registry, area: "promotions", audience: %w[org_owner org_manager],
      tenant: true, event_required: true,
      snapshots: %w[event_id kind discount_type discount_value discount_scope max_uses usage_unit max_per_buyer active starts_at expires_at batch_id],
      metadata: %w[source_event_id event_state_change_id ticket_count ticket_type_ids code_count], actions: {
        "promo_code.created" => "Created a promo code.",
        "promo_code.updated" => "Updated a promo code.",
        "promo_code.deleted" => "Deleted a promo code.",
        "promo_code.bulk_generated" => "Generated a batch of single-use codes."
      }

    define registry, area: "attendees", audience: %w[org_owner org_manager],
      tenant: true, event_required: true,
      snapshots: %w[event_id ticket_type_id inventory_allocation_id quantity redeemed order_id],
      manager_snapshots: %w[event_id ticket_type_id inventory_allocation_id quantity redeemed], metadata: %w[source_event_id event_state_change_id ticket_count], actions: {
        "guest_list.created" => "Created a guest list entry.",
        "guest_list.updated" => "Updated a guest list entry.",
        "guest_list.deleted" => "Deleted a guest list entry.",
        "guest_list.redeemed" => "Redeemed guest list."
      }

    define registry, area: "attendees", audience: %w[org_owner org_manager],
      tenant: true, event_required: true,
      snapshots: %w[event_id ticket_type_id quantity position status notified_at expires_at], metadata: %w[source_event_id event_state_change_id ticket_count], actions: {
        "waitlist.joined" => "Joined the waitlist.",
        "waitlist.updated" => "Updated a waitlist entry.",
        "waitlist.deleted" => "Deleted a waitlist entry.",
        "waitlist.rejoined" => "Rejoined the waitlist.",
        "waitlist.requeued" => "Returned a waitlist entry to the queue.",
        "waitlist.notification_requested" => "Requested a waitlist notification.",
        "waitlist.offered" => "Offered waitlist.",
        "waitlist.converted" => "Converted waitlist.",
        "waitlist.expired" => "Expired waitlist.",
        "waitlist.cancelled" => "Cancelled waitlist."
      }

    define registry, area: "attendees", audience: %w[org_owner org_manager],
      tenant: true, event_required: true,
      snapshots: %w[waitlist_entry_id event_id ticket_type_id pricing_tier_id quantity unit_price_cents status expires_at claimed_at converted_at order_id],
      manager_snapshots: %w[waitlist_entry_id event_id ticket_type_id pricing_tier_id quantity unit_price_cents status expires_at claimed_at converted_at], metadata: %w[source_event_id event_state_change_id ticket_count], actions: {
        "waitlist_offer.created" => "Created a waitlist offer.",
        "waitlist_offer.updated" => "Updated a waitlist offer.",
        "waitlist_offer.deleted" => "Deleted a waitlist offer.",
        "waitlist_offer.offered" => "Offered waitlist offer.",
        "waitlist_offer.claimed" => "Claimed waitlist offer.",
        "waitlist_offer.converted" => "Converted waitlist offer.",
        "waitlist_offer.expired" => "Expired waitlist offer.",
        "waitlist_offer.cancelled" => "Cancelled waitlist offer."
      }

    define registry, area: "tickets", audience: %w[org_owner org_manager],
      tenant: true, event_required: true,
      snapshots: %w[status cancelled_at], metadata: %w[source_event_id event_state_change_id ticket_count], actions: {
        "ticket.cancelled" => "Cancelled ticket.",
        "ticket.scan_credential_rotated" => "Rotated a ticket scan code.",
        "ticket.display_credential_revoked" => "Revoked a ticket display credential."
      }

    define registry, area: "tickets", audience: %w[org_owner org_manager],
      tenant: true, event_required: true,
      snapshots: %w[ticket_id status expires_at accepted_at cancelled_at], metadata: %w[source_event_id event_state_change_id ticket_count], actions: {
        "ticket_transfer.created" => "Created a ticket transfer.",
        "ticket_transfer.updated" => "Updated a ticket transfer.",
        "ticket_transfer.deleted" => "Deleted a ticket transfer.",
        "ticket_transfer.pending" => "Pending ticket transfer.",
        "ticket_transfer.accepted" => "Accepted ticket transfer.",
        "ticket_transfer.declined" => "Declined ticket transfer.",
        "ticket_transfer.cancelled" => "Cancelled ticket transfer.",
        "ticket_transfer.expired" => "Expired ticket transfer."
      }

    define registry, area: "events", audience: %w[org_owner org_manager],
      tenant: true, event_required: false,
      snapshots: %w[organization_id venue_id version status renderer], metadata: %w[source_event_id event_state_change_id ticket_count], actions: {
        "venue_layout.created" => "Created a venue layout.",
        "venue_layout.updated" => "Updated a venue layout.",
        "venue_layout.deleted" => "Deleted a venue layout."
      }

    define registry, area: "promotions", audience: %w[org_owner org_manager],
      tenant: true, event_required: true,
      snapshots: %w[event_id category commission_bps active], metadata: %w[source_event_id event_state_change_id ticket_count], actions: {
        "promoter.created" => "Created a promoter.",
        "promoter.updated" => "Updated a promoter.",
        "promoter.deleted" => "Deleted a promoter."
      }

    # p1.14. Finance-authorized commission reversal credit (scoped `:manage_finance`).
    define registry, area: "refunds", audience: %w[org_owner org_finance],
      tenant: true, event_required: true,
      snapshots: %w[authorized_credit_cents credit_cents], metadata: %w[order_id promoter_id dispute_id request_key], actions: {
        "commission_credit.approved" => "Approved a finance credit against an over-reversed commission balance."
      }

    # p1.15. Partner stats link lifecycle (scoped `:view_finance`).
    define registry, area: "promotions", audience: %w[org_owner org_finance],
      tenant: true, event_required: true,
      snapshots: %w[promoter_id expires_at old_link_id], metadata: %w[promoter_id old_link_id], actions: {
        "partner_stats_link.created" => "Created a shareable partner stats link.",
        "partner_stats_link.revealed" => "Revealed a partner stats link credential.",
        "partner_stats_link.rotated" => "Rotated a partner stats link credential.",
        "partner_stats_link.revoked" => "Revoked a partner stats link."
      }

    define registry, area: "marketing_partners", audience: %w[org_owner org_manager],
      tenant: true, event_required: true,
      snapshots: %w[event_id distribution_partner_id active expires_at], metadata: %w[source_event_id event_state_change_id ticket_count], actions: {
        "distribution_link.created" => "Created a distribution link.",
        "distribution_link.updated" => "Updated a distribution link.",
        "distribution_link.deleted" => "Deleted a distribution link."
      }

    define registry, area: "tickets", audience: %w[org_owner org_manager],
      tenant: true, event_required: true,
      snapshots: %w[event_id kind price_cents minimum_price_cents maximum_price_cents inventory_quantity active position], metadata: %w[source_event_id event_state_change_id ticket_count], actions: {
        "catalog_item.created" => "Created a catalog item.",
        "catalog_item.updated" => "Updated a catalog item.",
        "catalog_item.deleted" => "Deleted a catalog item."
      }

    define registry, area: "attendees", audience: %w[org_owner org_manager],
      tenant: true, event_required: true,
      snapshots: %w[order_item_id status fulfilled_at],
      manager_snapshots: %w[status fulfilled_at], metadata: %w[source_event_id event_state_change_id ticket_count], actions: {
        "catalog_fulfillment.created" => "Created a catalog fulfillment.",
        "catalog_fulfillment.updated" => "Updated a catalog fulfillment.",
        "catalog_fulfillment.deleted" => "Deleted a catalog fulfillment.",
        "catalog_fulfillment.pending" => "Pending catalog fulfillment.",
        "catalog_fulfillment.fulfilled" => "Fulfilled catalog fulfillment.",
        "catalog_fulfillment.cancelled" => "Cancelled catalog fulfillment."
      }

    define registry, area: "attendees", audience: %w[org_owner org_manager],
      tenant: true, event_required: true,
      snapshots: %w[event_id kind required active position scope show_on_scanner], metadata: %w[source_event_id event_state_change_id ticket_count], actions: {
        "registration_question.created" => "Created a registration question.",
        "registration_question.updated" => "Updated a registration question.",
        "registration_question.deleted" => "Deleted a registration question."
      }

    define registry, area: "attendees", audience: %w[org_owner org_manager],
      tenant: true, event_required: true,
      snapshots: %w[event_id active required], metadata: %w[source_event_id event_state_change_id ticket_count], actions: {
        "event_waiver.created" => "Created an event waiver.",
        "event_waiver.updated" => "Updated an event waiver.",
        "event_waiver.deleted" => "Deleted an event waiver."
      }

    define registry, area: "door", audience: %w[org_owner org_manager org_finance],
      tenant: true, event_required: true,
      snapshots: %w[order_id amount_cents currency ticket_count], metadata: %w[source_event_id event_state_change_id ticket_count sales_location admitted_count],
      variants: { org_manager: { snapshots: %w[ticket_count], metadata: %w[event_title ticket_count sales_location admitted_count], templates: {
        "box_office.cash_sale_created" => "%{actor} recorded a door sale%{tickets} for %{event}."
      } } }, actions: {
        "box_office.cash_sale_created" => "Recorded a box office cash sale."
      }

    define registry, area: "door", audience: %w[org_owner org_manager org_finance],
      tenant: true, event_required: true,
      snapshots: %w[status amount_cents total_cents refund_amount_cents currency], metadata: %w[ticket_count sales_location reversed_admission_count refund_id],
      variants: { org_manager: { snapshots: %w[status], metadata: %w[event_title ticket_count sales_location reversed_admission_count], templates: {
        "box_office.cash_sale_voided" => "%{actor} undid a door sale%{tickets} for %{event}."
      } } }, actions: {
        "box_office.cash_sale_voided" => "Undid a box office cash sale."
      }

    define registry, area: "door", audience: %w[org_owner org_manager org_finance],
      tenant: true, event_required: true,
      snapshots: %w[order_id amount_cents currency ticket_count],
      metadata: %w[ticket_count sales_location over_allotment_quantity capacity_extended_quantity after_void after_cancellation entry_count],
      variants: { org_manager: { snapshots: %w[ticket_count],
        metadata: %w[event_title ticket_count sales_location over_allotment_quantity capacity_extended_quantity after_void after_cancellation entry_count], templates: {
          "box_office.offline_pack_issued" => "%{actor} prepared a device for offline cash sales at %{event}.",
          "box_office.offline_pack_voided" => "%{actor} voided an offline cash pack at %{event}.",
          "box_office.offline_pack_closed" => "%{actor} ended an offline cash shift at %{event}.",
          "box_office.offline_cash_synced" => "%{actor} synced an offline cash sale at %{event}.",
          "box_office.offline_pack_handoff_confirmed" => "%{actor} confirmed an offline cash pack stop at %{event}."
        } } }, actions: {
        "box_office.offline_pack_issued" => "Prepared a device for offline cash sales.",
        "box_office.offline_pack_voided" => "Voided a device’s offline cash pack.",
        "box_office.offline_pack_closed" => "Closed a device’s offline cash pack.",
        "box_office.offline_cash_synced" => "Synced an offline cash sale.",
        "box_office.offline_pack_handoff_confirmed" => "Confirmed a device stopped taking cash."
      }

    define registry, area: "exports", audience: %w[org_owner org_manager org_finance],
      tenant: true, event_required: true,
      snapshots: %w[], metadata: %w[scope row_count], actions: {
        "box_office.drawer_report_exported" => "Exported a box office drawer report.",
        "event.night_summary_exported" => "Exported an end-of-night summary."
      }

    define registry, area: "attendees", audience: %w[org_owner org_manager],
      tenant: true, event_required: true,
      snapshots: %w[event_waiver_id ticket_id waiver_signing_link_id version accepted_at signing_method is_minor], actions: {
        "waiver.accepted" => "Accepted an event waiver."
      }

    define registry, area: "attendees", audience: %w[org_owner org_manager],
      tenant: true, event_required: true,
      snapshots: %w[], metadata: %w[ticket_id message_delivery_id], actions: {
        "waiver.link_resent" => "Resent a waiver signing link."
      }

    define registry, area: "privacy", audience: %w[admin_only],
      tenant: true, event_required: true,
      snapshots: %w[], metadata: %w[reason retention_period waiver_acceptance_count waiver_acceptance_ids], actions: {
        "waiver.erasure_exemption_applied" => "Retained signed waiver records during privacy erasure under legal-claims exemption."
      }

    define registry, area: "exports", audience: %w[org_owner org_manager],
      tenant: true, event_required: true,
      snapshots: %w[], metadata: %w[row_count format], actions: {
        "waiver.acceptances_exported" => "Exported signed waivers."
      }

    define registry, area: "exports", audience: %w[org_owner org_manager],
      tenant: true, event_required: true,
      snapshots: %w[], metadata: %w[waiver_acceptance_id ticket_id], actions: {
        "waiver.acceptance_pdf_downloaded" => "Downloaded a signed waiver PDF."
      }

    define registry, area: "orders", audience: %w[org_owner org_finance],
      tenant: true, event_required: true,
      snapshots: %w[policy_version accepted_at], actions: {
        "order.agreement_accepted" => "Accepted the buyer agreement."
      }

    define registry, area: "refunds", audience: %w[org_owner org_finance],
      tenant: true, event_required: true,
      snapshots: %w[status failure_code], metadata: %w[order_id payment_id amount_cents currency manual_record], actions: {
        "refund.buyer_requested" => "Requested a refund through buyer self-service.",
        "refund.requested" => "Reserved a refund request.",
        "refund.submission_requested" => "Requested a provider refund.",
        "refund.pending" => "Recorded a pending provider refund.",
        "refund.succeeded" => "Completed a refund.",
        "refund.failed" => "Recorded a failed refund.",
        "refund.external_observed" => "Recorded a terminal external refund observation.",
        "refund.unknown" => "Flagged an unknown refund result.",
        "refund.provider_result_conflict" => "Flagged conflicting refund provider results."
      }

    define registry, area: "payouts", audience: %w[org_owner org_finance],
      tenant: true, event_required: true,
      snapshots: %w[status amount_cents currency], metadata: %w[amount_cents currency settlement_id], actions: {
        "payout.created" => "Reserved a payout.",
        "payout.submission_requested" => "Requested a provider payout."
      }

    define registry, area: "disputes", audience: %w[org_owner org_finance],
      tenant: true, event_required: true,
      snapshots: %w[status amount_cents currency], metadata: %w[order_id payment_id], actions: {
        "dispute.opened" => "Opened a payment dispute.",
        "dispute.updated" => "Updated a payment dispute.",
        "dispute.won" => "Won a payment dispute.",
        "dispute.lost" => "Lost a payment dispute.",
        "dispute.loss_reversed" => "Recorded that a lost payment dispute was later won."
      }

    define registry, area: "disputes", audience: %w[admin_only],
      tenant: true, event_required: true,
      snapshots: %w[], metadata: %w[], actions: {
        "dispute.evidence_packet_exported" => "Exported a dispute evidence packet."
      }

    define registry, area: "orders", audience: %w[org_owner org_finance],
      tenant: true, event_required: true,
      snapshots: %w[status], metadata: %w[refund_id amount_cents currency], actions: {
        "order.completed" => "Completed an order.",
        "order.cancelled" => "Cancelled an order.",
        "order.expired" => "Expired an unpaid order.",
        "order.refunded" => "Refunded an order.",
        "order.partially_refunded" => "Partially refunded an order."
      }

    define registry, area: "orders", audience: %w[org_owner org_finance],
      tenant: true, event_required: true,
      snapshots: %w[status], metadata: %w[ticket_count], actions: {
        "order.free_tickets_cancelled" => "Cancelled free tickets."
      }

    define registry, area: "events", audience: %w[org_owner org_manager],
      tenant: true, event_required: false,
      snapshots: %w[organization_id status revenue_share_bps revenue_share_base revenue_share_includes_door_cash
        pass_night_refunds_enabled],
      manager_snapshots: %w[organization_id status],
      metadata: %w[event_series_id], actions: {
        "event_series.created" => "Created an event series.",
        "event_series.updated" => "Updated an event series.",
        "event_series.deleted" => "Deleted an event series."
      }

    define registry, area: "events", audience: %w[org_owner org_manager],
      tenant: true, event_required: true,
      snapshots: %w[role position],
      metadata: %w[event_series_id event_id role position], actions: {
        "event_series.event_added" => "Added an event to an event series.",
        "event_series.event_removed" => "Removed an event from an event series."
      }

    define registry, area: "fees", audience: %w[org_owner org_finance],
      tenant: true, event_required: false,
      snapshots: %w[service_fee_percent service_fee_flat_cents], metadata: %w[], actions: {
        "organization.fee_terms_activated" => "Activated fee terms for the organization."
      }

    define registry, area: "attendees", audience: %w[org_owner org_manager],
      tenant: true, event_required: true, include_event_title: false,
      metadata: %w[source_scope total_rows ready_count repeated_count already_issued_count excluded_count review_count invalid_count
        choice updated_count revision without_contact_count cleared_row_count], actions: {
        "roster_import.preview_created" => "Previewed a private participant CSV.",
        "roster_import.no_email_resolved" => "Updated no-email resolution choices on a roster preview.",
        "roster_import.preview_discarded" => "Discarded a roster import preview."
      }

    define registry, area: "attendees", audience: %w[org_owner org_manager],
      tenant: true, event_required: true, include_event_title: false,
      metadata: %w[ticket_type_id bulk_inventory_allocation_id late_inventory_allocation_id
        roster_commit_run_id preview_id preview_revision total_eligible_rows
        processed_count issued_count already_issued_count skipped_count failed_count
        held_confirmation_count without_contact_count channel
        roster_manual_request_id ticket_id], actions: {
        "roster_issuance.configuration_saved" => "Saved participant roster issuance configuration.",
        "roster_issuance.paused" => "Paused participant roster issuance for this event.",
        "roster_issuance.resumed" => "Resumed participant roster issuance for this event.",
        "roster_issuance.commit_queued" => "Queued a bulk participant ticket issuance run.",
        "roster_issuance.commit_paused" => "Paused a bulk participant ticket issuance run.",
        "roster_issuance.commit_resumed" => "Resumed a bulk participant ticket issuance run.",
        "roster_issuance.commit_cancelled" => "Cancelled a paused bulk participant ticket issuance run.",
        "roster_issuance.commit_completed" => "Completed a bulk participant ticket issuance run.",
        "roster_issuance.commit_failed" => "Failed a bulk participant ticket issuance run.",
        "roster_issuance.commit_expired" => "Expired an unfinished bulk participant ticket issuance run.",
        "roster_issuance.manual_issued" => "Issued a complimentary participant ticket manually."
      }

    # Organizer references, reasons, provider IDs, wire digests, and the
    # credential-rotation flag stay in the private record only.
    define registry, area: "attendees", audience: %w[org_owner org_manager],
      tenant: true, event_required: true, include_event_title: false,
      metadata: %w[roster_participant_ticket_id message_delivery_id previous_delivery_id replacement_delivery_id
        reconcile_outcome manifest_generation delivery_lane suppressed], actions: {
        "roster_mail.released" => "Released a held participant confirmation email.",
        "roster_mail.recipient_corrected" => "Corrected a participant confirmation recipient.",
        "roster_mail.unknown_replayed" => "Replayed a participant confirmation with an unknown provider outcome.",
        "roster_mail.delivery_reconciled" => "Reconciled a participant confirmation delivery.",
        "roster_mail.credentials_rotated" => "Rotated a participant's exposed ticket credentials.",
        "roster_mail.replacement_authorized" => "Authorized a replacement participant confirmation."
      }

    define registry, area: "privacy", audience: %w[admin_only],
      tenant: true, event_required: true,
      metadata: %w[purged_expired_previews purged_deadline_previews purged_rows erased_row_count
        invalidated_preview_count erased_participant_count erased_manual_request_count], actions: {
        "roster_import.retention_purged" => "Purged expired roster import staging records.",
        "roster_import.staged_rows_erased" => "Erased verified staged roster import rows for an individual privacy request."
      }

    deep_freeze(registry)
  end
end
