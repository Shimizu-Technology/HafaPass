# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Organizer refund options — id_denial_refund_exception", type: :request do
  let(:profile) { create(:organizer_profile) }
  let(:owner) { profile.user }
  let(:event) { create(:event, :published, organizer_profile: profile, age_restriction: :eighteen_plus) }
  let(:night) { create(:event, :published, organizer_profile: profile, age_restriction: :eighteen_plus) }
  let(:pass_type) do
    tt = create(:ticket_type, event: event, is_pass: true)
    tt.ticket_type_included_events.create!(included_event: night, position: 0)
    tt
  end
  let(:order) do
    create(:order, event: event, status: :completed, completed_at: 2.days.ago,
      buyer_email: "buyer@example.com")
  end

  def refund_options_path
    "/api/v1/organizer/events/#{event.id}/orders/#{order.id}/refund_options"
  end

  def build_cutoff(admission_event:, ticket_type:, prev_age:, curr_age:, effective_at:)
    admission_event.increment!(:age_rule_version)
    AgeRuleCutoff.create!(
      admission_event_id: admission_event.id,
      selling_ticket_type_id: ticket_type.id,
      revision: admission_event.age_rule_version,
      previous_min_age: prev_age,
      current_min_age: curr_age,
      provenance: "locked_edit",
      effective_at: effective_at,
      observed_at: effective_at
    )
  end

  context "with a pass whose tightened night was id-denied" do
    let(:parent_ticket) do
      create(:ticket, event: event, ticket_type: pass_type, order: order, status: :issued)
    end
    let(:child_ticket) do
      create(:ticket, event: night, ticket_type: pass_type, order: order,
        status: :issued, parent_ticket: parent_ticket)
    end
    let!(:cutoff) do
      build_cutoff(admission_event: night, ticket_type: pass_type,
        prev_age: 18, curr_age: 21, effective_at: 1.day.ago)
    end

    it "returns qualifies: true when id_denied action is result_accepted and not anonymized" do
      create(:admission_action,
        event: night,
        organization: night.organization,
        ticket: child_ticket,
        kind: :id_denied,
        result: :accepted,
        retention_anonymized_at: nil,
        reason_code: "id_denied",
        id_check_outcome: "denied",
        id_check_min_age: 21,
        id_check_rule_version: night.age_rule_version,
        id_check_service_day: Date.today,
        credential_hash: "a" * 64)

      get refund_options_path, headers: auth_headers(owner)

      expect(response).to have_http_status(:ok)
      tickets = response.parsed_body.fetch("tickets")
      parent_data = tickets.find { |t| t["id"] == parent_ticket.id }
      exceptions = parent_data.dig("id_denial_refund_exception")
      expect(exceptions).to be_a(Array)
      night_exception = exceptions.find { |e| e["admission_event_id"] == night.id }
      expect(night_exception).to include("qualifies" => true, "admission_event_id" => night.id)
    end

    it "ignores retention-anonymized id_denied actions" do
      # DB constraint: kind=4 (id_denied) must have result=0 (accepted).
      # The filter that excludes them is retention_anonymized_at being set.
      create(:admission_action,
        event: night,
        organization: night.organization,
        ticket: child_ticket,
        kind: :id_denied,
        result: :accepted,
        retention_anonymized_at: 1.day.ago,
        reason_code: "id_denied",
        id_check_outcome: "denied",
        id_check_min_age: 21,
        id_check_rule_version: night.age_rule_version,
        id_check_service_day: Date.today,
        credential_hash: "b" * 64)

      get refund_options_path, headers: auth_headers(owner)

      expect(response).to have_http_status(:ok)
      tickets = response.parsed_body.fetch("tickets")
      parent_data = tickets.find { |t| t["id"] == parent_ticket.id }
      expect(parent_data["id_denial_refund_exception"]).to be_nil
    end
  end

  context "with a direct ticket sold after the cutoff (exempt box-office sale)" do
    let(:ticket_type) { create(:ticket_type, event: event) }
    let(:late_order) do
      create(:order, event: event, status: :completed, completed_at: 1.hour.ago,
        buyer_email: "late@example.com")
    end
    let(:ticket) do
      create(:ticket, event: event, ticket_type: ticket_type, order: late_order, status: :issued)
    end
    let!(:cutoff) do
      build_cutoff(admission_event: event, ticket_type: ticket_type,
        prev_age: 0, curr_age: 18, effective_at: 2.days.ago)
    end
    let(:late_path) { "/api/v1/organizer/events/#{event.id}/orders/#{late_order.id}/refund_options" }

    it "returns qualifies: false for a sale completed after the tightening effective_at" do
      create(:admission_action,
        event: event,
        organization: event.organization,
        ticket: ticket,
        kind: :id_denied,
        result: :accepted,
        retention_anonymized_at: nil,
        reason_code: "id_denied",
        id_check_outcome: "denied",
        id_check_min_age: 18,
        id_check_rule_version: event.age_rule_version,
        id_check_service_day: Date.today,
        credential_hash: "c" * 64)

      get late_path, headers: auth_headers(owner)

      expect(response).to have_http_status(:ok)
      tickets = response.parsed_body.fetch("tickets")
      ticket_data = tickets.find { |t| t["id"] == ticket.id }
      exception = ticket_data["id_denial_refund_exception"]
      # late_order.completed_at (1.hour.ago) is AFTER cutoff.effective_at (2.days.ago),
      # so RefundException.qualifies? returns false
      expect(exception).to be_nil.or(satisfy { |e| e.nil? || (e.is_a?(Array) && e.all? { |x| x["qualifies"] == false }) })
    end
  end
end
