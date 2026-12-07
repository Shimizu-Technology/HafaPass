# frozen_string_literal: true

class DisputeEvidencePacket
  SCHEMA_VERSION = "1.0"

  def initialize(dispute, generated_at: Time.current)
    @dispute = dispute
    @order = dispute.order
    @event = @order.event
    @organization = @event.organization
    @generated_at = generated_at.utc
  end

  def to_h
    @packet ||= build_packet
  end
  alias_method :as_json, :to_h

  def to_pdf
    DisputeEvidencePacketPdf.new(to_h).generate
  end

  private

  attr_reader :dispute, :order, :event, :organization, :generated_at

  def build_packet
    tickets = load_tickets
    ticket_ids = tickets.map(&:id)

    {
      "schema_version" => SCHEMA_VERSION,
      "generated_at" => iso8601(generated_at),
      "platform" => {
        "name" => seller_identity.ticketing_service,
        "operator_name" => seller_identity.operator_name
      },
      "dispute" => dispute_section,
      "order" => order_section(tickets),
      "buyer_terms" => buyer_terms_section,
      "age_acknowledgement" => age_acknowledgement_section,
      "refund_policy" => refund_policy_section,
      "message_deliveries" => message_deliveries_section(ticket_ids),
      "admission_actions" => admission_actions_section(ticket_ids),
      "waiver_acceptances" => waiver_acceptances_section(ticket_ids),
      "checkout_ip_digest" => order.checkout_ip_digest
    }
  end

  def seller_identity
    @seller_identity ||= SellerIdentity.for_event(event)
  end

  def dispute_section
    provider_status = dispute.provider_payload.is_a?(Hash) ? dispute.provider_payload["status"] : nil

    {
      "id" => dispute.id,
      "provider" => dispute.provider,
      "provider_dispute_id" => dispute.provider_dispute_id,
      "status" => dispute.status,
      "provider_status" => provider_status,
      "reason" => dispute.reason,
      "amount_cents" => dispute.amount_cents,
      "currency" => dispute.currency,
      "opened_at" => iso8601(dispute.opened_at),
      "closed_at" => iso8601(dispute.closed_at),
      "evidence_due_at" => evidence_due_at,
      "payment_id" => dispute.payment_id,
      "provider_payment_id" => dispute.payment&.provider_payment_id || order.stripe_payment_intent_id,
      "created_at" => iso8601(dispute.created_at),
      "updated_at" => iso8601(dispute.updated_at)
    }
  end

  def order_section(tickets)
    {
      "id" => order.id,
      "reference" => order.reference,
      "status" => order.status,
      "buyer_status" => order.buyer_status,
      "source" => order.source,
      "payment_method" => order.payment_method,
      "payment_environment" => order.payment_environment,
      "locale" => order.locale,
      "guest_checkout" => order.user_id.nil?,
      "buyer" => {
        "name" => order.buyer_name,
        "email" => order.buyer_email,
        "phone" => order.buyer_phone
      },
      "totals" => {
        "currency" => order.currency,
        "subtotal_cents" => order.subtotal_cents,
        "service_fee_cents" => order.service_fee_cents,
        "discount_cents" => order.discount_cents,
        "total_cents" => order.total_cents,
        "refunded_cents" => order.refunded_cents,
        "net_cents" => order.net_cents
      },
      "timestamps" => {
        "created_at" => iso8601(order.created_at),
        "completed_at" => iso8601(order.completed_at),
        "refunded_at" => iso8601(order.refunded_at),
        "cancelled_at" => iso8601(order.cancelled_at)
      },
      "event" => {
        "id" => event.id,
        "title" => event.title,
        "slug" => event.slug,
        "status" => event.status,
        "starts_at" => iso8601(event.starts_at),
        "ends_at" => iso8601(event.ends_at),
        "doors_open_at" => iso8601(event.doors_open_at),
        "timezone" => event.timezone,
        "venue_name" => event.venue_name,
        "venue_address" => event.venue_address,
        "venue_city" => event.venue_city,
        "age_restriction" => event.age_restriction,
        "age_rule_version" => event.age_rule_version
      },
      "organization" => {
        "id" => organization.id,
        "name" => organization.name,
        "slug" => organization.slug,
        "seller_name" => seller_identity.seller_name,
        "seller_disclosure_line" => seller_identity.line
      },
      "payments" => payments_summary,
      "refunds" => refunds_summary,
      "line_items" => line_items_summary,
      "tickets" => tickets.map { |ticket| serialize_ticket(ticket) }
    }
  end

  def payments_summary
    order.payments.order(:created_at, :id).map do |payment|
      card = payment.card_summary
      {
        "id" => payment.id,
        "provider" => payment.provider,
        "provider_payment_id" => payment.provider_payment_id,
        "provider_environment" => payment.provider_environment,
        "status" => payment.status,
        "amount_cents" => payment.amount_cents,
        "currency" => payment.currency,
        "card_brand" => card[:brand],
        "card_last4" => card[:last4],
        "succeeded_at" => iso8601(payment.succeeded_at),
        "capture_recorded_at" => iso8601(payment.capture_recorded_at),
        "created_at" => iso8601(payment.created_at)
      }
    end
  end

  def refunds_summary
    order.refunds.order(:created_at, :id).map do |refund|
      {
        "id" => refund.id,
        "provider" => refund.provider,
        "provider_refund_id" => refund.provider_refund_id,
        "status" => refund.status,
        "amount_cents" => refund.amount_cents,
        "currency" => refund.currency,
        "reason" => refund.reason,
        "succeeded_at" => iso8601(refund.succeeded_at),
        "failed_at" => iso8601(refund.failed_at),
        "created_at" => iso8601(refund.created_at)
      }
    end
  end

  def line_items_summary
    order.order_items.order(:id).map do |item|
      {
        "id" => item.id,
        "item_kind" => item.item_kind,
        "name" => item.name,
        "tier_name" => item.tier_name,
        "quantity" => item.quantity,
        "unit_price_cents" => item.unit_price_cents,
        "subtotal_cents" => item.subtotal_cents,
        "fee_cents" => item.fee_cents,
        "tax_cents" => item.tax_cents,
        "discount_cents" => item.discount_cents,
        "currency" => item.currency
      }
    end
  end

  def load_tickets
    order.tickets
      .includes(:ticket_type, event_seat: { venue_seat: { seating_row: :seating_section } })
      .order(:id)
      .to_a
  end

  # Deliberately omits qr_code, scan_credential, display_credential, and credential versions.
  def serialize_ticket(ticket)
    transferred = ticket.transferred? || ticket.transferred_away_from?(order)
    {
      "id" => ticket.id,
      "reference" => "HP-T#{ticket.id}",
      "ticket_type_name" => ticket.ticket_type&.name,
      "seat_label" => ticket.seat_label,
      "status" => ticket.status,
      "attendee_name" => transferred ? nil : ticket.attendee_name,
      "attendee_email" => transferred ? nil : mask_email_if_other_person(ticket.attendee_email),
      "checked_in_at" => iso8601(ticket.checked_in_at),
      "first_admitted_at" => iso8601(ticket.first_admitted_at),
      "cancelled_at" => iso8601(ticket.cancelled_at),
      "cancellation_reason" => ticket.cancellation_reason,
      "occupancy_state" => ticket.occupancy_state,
      "re_entry_count" => ticket.re_entry_count,
      "pass_child" => ticket.pass_child?,
      "transferred" => transferred
    }
  end

  def buyer_terms_section
    {
      "accepted" => order.buyer_terms_accepted_at.present?,
      "version" => order.buyer_terms_version,
      "digest" => order.buyer_terms_digest,
      "accepted_at" => iso8601(order.buyer_terms_accepted_at),
      "checkout_ip_digest" => order.checkout_ip_digest
    }
  end

  def age_acknowledgement_section
    raw_scope = order.age_acknowledgement_scope.is_a?(Array) ? order.age_acknowledgement_scope : []
    ticket_type_ids = raw_scope.filter_map { |entry| entry["selling_ticket_type_id"] if entry.is_a?(Hash) }.uniq
    event_ids = raw_scope.filter_map { |entry| entry["admission_event_id"] if entry.is_a?(Hash) }.uniq

    ticket_type_names = ticket_type_ids.any? ? TicketType.where(id: ticket_type_ids).pluck(:id, :name).to_h : {}
    event_titles = event_ids.any? ? Event.where(id: event_ids).pluck(:id, :title).to_h : {}

    scope = raw_scope.filter_map do |entry|
      next unless entry.is_a?(Hash)

      selling_ticket_type_id = entry["selling_ticket_type_id"]
      admission_event_id = entry["admission_event_id"]
      {
        "selling_ticket_type_id" => selling_ticket_type_id,
        "selling_ticket_type_name" => ticket_type_names[selling_ticket_type_id],
        "admission_event_id" => admission_event_id,
        "admission_event_title" => event_titles[admission_event_id],
        "min_age" => entry["min_age"],
        "rule_version" => entry["rule_version"],
        "disclosure_version" => entry["disclosure_version"],
        "no_refund_disclosed" => entry["no_refund_disclosed"],
        "timezone" => entry["timezone"]
      }
    end.sort_by { |entry| [entry["selling_ticket_type_id"].to_i, entry["admission_event_id"].to_i] }

    {
      "status" => order.age_acknowledgement_status,
      "acknowledged" => order.age_acknowledgement_status == "acknowledged",
      "acknowledged_at" => iso8601(order.age_acknowledged_at),
      "event_age_restriction" => event.age_restriction,
      "event_age_rule_version" => event.age_rule_version,
      "no_refund_disclosed" => scope.any? { |entry| entry["no_refund_disclosed"] == true },
      "scope" => scope
    }
  end

  # The registry only holds the current policy text and no archive of earlier versions exists.
  # Clauses are therefore included only when the order's accepted version is the current registry
  # version. Otherwise the packet records that the accepted document is unavailable and omits the
  # clauses entirely, so newer policy text is never presented as what the buyer accepted.
  def refund_policy_section
    accepted_version = order.buyer_terms_version.presence
    matches_current = accepted_version.present? && accepted_version == PolicyRegistry.version
    refunds_doc = matches_current ? (PolicyRegistry.public_documents["refunds"] || {}) : {}
    sections = Array(refunds_doc["sections"])
    default_rule = sections.find { |sec| sec["heading"] == "Who sets the refund rules" }&.dig("body")
    chargeback_clause = sections.find { |sec| sec["heading"] == "Chargebacks" }&.dig("body")

    {
      "policy_version" => order.buyer_terms_version,
      "current_registry_version" => PolicyRegistry.version,
      "matches_current_registry" => matches_current,
      "accepted_document_available" => matches_current,
      "accepted_document_note" => (accepted_version_note(accepted_version) unless matches_current),
      "title" => refunds_doc["title"],
      "summary" => refunds_doc["summary"],
      "default_rule" => default_rule,
      "chargeback_clause" => chargeback_clause,
      "event_status" => event.status,
      "fee_policy_snapshot" => order.fee_policy_snapshot,
      "buyer_fee_percent_snapshot" => order.buyer_fee_percent_snapshot
    }
  end

  def accepted_version_note(accepted_version)
    if accepted_version.blank?
      "No accepted policy version is recorded for this order. The refund policy text is omitted."
    else
      "The document accepted at version #{accepted_version} is unavailable. The current registry version " \
        "(#{PolicyRegistry.version}) differs, so its refund clauses are omitted rather than shown as the buyer's accepted policy."
    end
  end

  # Deliberately omits outbound_payload, encrypted_outbound_payload, outbound_wire_body,
  # encrypted_outbound_wire_body, send_lease_token, metadata, and raw provider event payloads.
  # Third-party recipient addresses (e.g. transfer recipients) are redacted to nil so neither
  # local-part prefixes nor email domains leak into the original buyer's dispute packet.
  def message_deliveries_section(ticket_ids)
    scope = MessageDelivery.where(order_id: order.id)
    scope = scope.or(MessageDelivery.where(ticket_id: ticket_ids)) if ticket_ids.any?

    buyer_email_norm = order.buyer_email.to_s.strip.downcase
    scope.includes(:message_provider_events).order(:created_at, :id).map do |delivery|
      recipient_norm = delivery.recipient.to_s.strip.downcase
      recipient_matches_buyer = buyer_email_norm.present? && recipient_norm == buyer_email_norm
      {
        "id" => delivery.id,
        "channel" => delivery.channel,
        "template" => delivery.template,
        "provider" => delivery.provider,
        "provider_message_id" => delivery.provider_id,
        "status" => delivery.status,
        "recipient_masked" => recipient_matches_buyer ? mask_email(delivery.recipient) : nil,
        "recipient_matches_buyer" => recipient_matches_buyer,
        "attempts" => delivery.attempts,
        "wire_body_digest" => delivery.wire_body_digest,
        "sent_at" => iso8601(delivery.sent_at),
        "delivered_at" => iso8601(delivery.delivered_at),
        "bounced_at" => iso8601(delivery.bounced_at),
        "complained_at" => iso8601(delivery.complained_at),
        "failed_at" => iso8601(delivery.failed_at),
        "suppressed_at" => iso8601(delivery.suppressed_at),
        "created_at" => iso8601(delivery.created_at),
        "provider_events" => delivery.message_provider_events.sort_by { |ev| [ev.occurred_at || Time.at(0), ev.id] }.map do |ev|
          {
            "event_type" => ev.event_type,
            "provider_event_id" => ev.provider_event_id,
            "occurred_at" => iso8601(ev.occurred_at)
          }
        end
      }
    end
  end

  # Deliberately omits credential_hash, raw scan credentials, and arbitrary metadata.
  def admission_actions_section(ticket_ids)
    return [] if ticket_ids.empty?

    AdmissionAction.where(ticket_id: ticket_ids)
      .includes(:scanner_device, :actor_user)
      .order(:occurred_at, :id)
      .map do |action|
        gate_label = action.scanner_device&.name.presence ||
          (action.metadata.is_a?(Hash) ? action.metadata["gate_name"].presence : nil)
        staff_name = [action.actor_user&.first_name, action.actor_user&.last_name].compact_blank.join(" ").presence
        {
          "id" => action.id,
          "action_uuid" => action.action_uuid,
          "ticket_id" => action.ticket_id,
          "ticket_reference" => action.ticket_id ? "HP-T#{action.ticket_id}" : nil,
          "kind" => action.kind,
          "result" => action.result,
          "reason_code" => action.reason_code,
          "source" => action.source,
          "occurred_at" => iso8601(action.occurred_at),
          "received_at" => iso8601(action.received_at),
          "occupancy_day" => action.occupancy_day&.iso8601,
          "reverses_action_id" => action.reverses_action_id,
          "gate_label" => gate_label,
          "scanner_device_id" => action.scanner_device_id,
          "staff_user_id" => action.actor_user_id,
          "staff_name" => staff_name
        }
      end
  end

  # Deliberately omits raw ip_address, user_agent, minor_date_of_birth, and signing link tokens.
  # Excludes post-transfer waiver acceptances (holder_generation > 0 or signed after an accepted
  # transfer) so transfer recipients' participant and guardian PII never leaks into the original
  # buyer's dispute evidence packet — even if the ticket is later transferred back.
  def waiver_acceptances_section(ticket_ids)
    earliest_transfer_by_ticket = if ticket_ids.any?
      TicketTransfer.accepted.where(ticket_id: ticket_ids).group(:ticket_id).minimum(:accepted_at)
    else
      {}
    end

    order.waiver_acceptances
      .where(holder_generation: 0)
      .includes(:event_waiver)
      .order(:accepted_at, :id)
      .filter_map do |acceptance|
        if acceptance.ticket_id.present?
          transferred_at = earliest_transfer_by_ticket[acceptance.ticket_id]
          next if transferred_at.present? && acceptance.accepted_at > transferred_at
        end

        {
          "id" => acceptance.id,
          "event_waiver_id" => acceptance.event_waiver_id,
          "waiver_title" => acceptance.event_waiver&.title,
          "version" => acceptance.version,
          "content_digest" => acceptance.content_digest,
          "ticket_id" => acceptance.ticket_id,
          "ticket_reference" => acceptance.ticket_id ? "HP-T#{acceptance.ticket_id}" : nil,
          "accepted_at" => iso8601(acceptance.accepted_at),
          "signing_method" => acceptance.signing_method,
          "participant_name" => acceptance.participant_name,
          "signed_name" => acceptance.signed_name,
          "is_minor" => acceptance.is_minor?,
          "guardian_name" => acceptance.is_minor? ? acceptance.guardian_name : nil,
          "guardian_relationship" => acceptance.is_minor? ? acceptance.guardian_relationship : nil,
          "guardian_signed_name" => acceptance.is_minor? ? acceptance.guardian_signed_name : nil
        }
      end
  end

  def evidence_due_at
    raw_due = extract_due_by(dispute.provider_payload)
    if raw_due.nil? && dispute.provider_dispute_id.present?
      WebhookEvent.where(provider: dispute.provider, provider_object_id: dispute.provider_dispute_id)
        .order(provider_created_at: :desc, id: :desc)
        .limit(10)
        .each do |receipt|
          raw_due = extract_due_by(receipt.payload.is_a?(Hash) ? receipt.payload.dig("data", "object") : nil)
          break if raw_due.present?
        end
    end

    parse_timestamp(raw_due)
  end

  def extract_due_by(payload)
    return nil unless payload.is_a?(Hash)

    payload["evidence_due_at"] || payload["evidence_due_by"] || payload.dig("evidence_details", "due_by")
  end

  def parse_timestamp(raw)
    case raw
    when Time, ActiveSupport::TimeWithZone
      raw.utc.iso8601
    when Integer
      Time.at(raw).utc.iso8601
    when String
      stripped = raw.strip
      return nil if stripped.empty?
      return Time.at(stripped.to_i).utc.iso8601 if stripped.match?(/\A\d+\z/)

      Time.iso8601(stripped).utc.iso8601
    else
      nil
    end
  rescue ArgumentError, RangeError
    nil
  end

  def mask_email_if_other_person(email)
    return nil if email.blank?
    return email if email.to_s.strip.downcase == order.buyer_email.to_s.strip.downcase

    mask_email(email)
  end

  def mask_email(email)
    raw = email.to_s.strip
    return nil if raw.empty?

    local, domain = raw.split("@", 2)
    return "***" if domain.blank?

    prefix = local.length <= 2 ? local[0].to_s : local[0, 2]
    "#{prefix}***@#{domain}"
  end

  def iso8601(time)
    time&.utc&.iso8601
  end
end
