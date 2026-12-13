# frozen_string_literal: true

module Api
  module V1
    class SponsorClaimsController < ApplicationController
      skip_before_action :authenticate_user!, only: %i[lookup create]
      before_action :enforce_body_limit!, only: %i[lookup create]

      def lookup
        result = Sponsors::ClaimService.lookup(token_param, idempotency_key: body_params[:idempotency_key])
        set_claim_response_headers
        payload = {
          package: result.package,
          lines: result.lines,
          deadline: result.deadline,
          caps: result.caps,
          age_requirements: result.age_requirements,
          waiver_requirements: result.waiver_requirements
        }
        payload[:pending_attempt] = result.pending_attempt if result.pending_attempt
        render json: payload
      rescue Sponsors::PackageManager::Invalid => e
        render json: { error: e.message }, status: :unprocessable_entity
      end

      def create
        validate_raw_claim_input!
        age_ack = permitted_age_acknowledgement
        return if performed?

        result = Sponsors::ClaimService.claim(
          raw_token: token_param,
          idempotency_key: claim_params[:idempotency_key],
          recipients: claim_params[:recipients],
          lines: claim_params[:lines],
          age_acknowledgement: age_ack
        )
        set_claim_response_headers
        render json: { receipt: result.blind_receipt, replayed: result.replayed },
          status: result.replayed ? :ok : :created
      rescue Sponsors::ClaimService::ClaimConflict => e
        render json: { error: e.message, code: "claim_conflict" }, status: :conflict
      rescue Sponsors::ClaimService::ClaimInProgress => e
        render json: { error: e.message, code: "claim_in_progress" }, status: :conflict
      rescue Sponsors::PackageManager::Invalid => e
        payload = { error: e.message }
        if e.respond_to?(:attempt_not_issued?) && e.attempt_not_issued?
          payload[:attempt_not_issued] = true
          payload[:code] = e.code if e.respond_to?(:code) && e.code.present?
        end
        render json: payload, status: :unprocessable_entity
      rescue Commerce::OrderCreator::TransientCheckoutError => e
        render json: { error: e.message }, status: :unprocessable_entity
      rescue Commerce::OrderCreator::AgeConfirmationRefreshRequired
        render json: {
          error: "Please refresh to confirm age",
          code: "age_confirmation_refresh_required",
          attempt_not_issued: true
        }, status: :unprocessable_entity
      rescue Commerce::OrderCreator::CheckoutError => e
        payload = { error: e.message }
        unless e.respond_to?(:retryable?) && e.retryable?
          payload[:attempt_not_issued] = true
          payload[:code] = "availability_changed" if e.is_a?(Commerce::OrderCreator::StockUnavailable)
        end
        render json: payload, status: :unprocessable_entity
      end

      private

      def set_claim_response_headers
        response.cache_control = "no-store"
        response.set_header("Referrer-Policy", "no-referrer")
      end

      def enforce_body_limit!
        max_bytes = SponsorClaimBodyLimit.max_bytes_for(request)
        return unless max_bytes

        if SponsorClaimBodyLimit.content_length_too_large?(request.env, max_bytes: max_bytes) ||
            request.raw_post.bytesize > max_bytes
          set_claim_response_headers
          render json: { error: "Request body is too large." }, status: :content_too_large
        end
      end

      def body_params
        @body_params ||= ActionController::Parameters.new(request.request_parameters)
      end

      def token_param
        raw = request.request_parameters["token"]
        token = raw.is_a?(String) ? raw.strip : ""
        raise Sponsors::PackageManager::Invalid, "This claim link is not valid." if token.blank?

        token
      end

      def validate_raw_claim_input!
        raw_recipients = body_params[:recipients]
        return unless raw_recipients.is_a?(Array)

        raw_recipients.each do |entry|
          unless entry.is_a?(ActionController::Parameters)
            raise Sponsors::PackageManager::Invalid, "Each recipient must be an object."
          end
          next unless entry[:lines].is_a?(Array)

          entry[:lines].each do |line|
            unless line.is_a?(ActionController::Parameters)
              raise Sponsors::PackageManager::Invalid, "Each ticket line must be an object."
            end
          end
        end
      end

      def permitted_age_acknowledgement
        raw_age = body_params[:age_acknowledgement]
        return nil if raw_age.nil? || raw_age == ""

        unless raw_age.is_a?(ActionController::Parameters) || raw_age.is_a?(Hash)
          render json: {
            error: "Age acknowledgement must be an object.",
            code: "invalid_age_acknowledgement"
          }, status: :unprocessable_entity
          return nil
        end

        permitted = claim_params[:age_acknowledgement]
        if permitted.is_a?(ActionController::Parameters)
          permitted.to_unsafe_h
        elsif permitted.is_a?(Hash)
          permitted
        else
          render json: {
            error: "Age acknowledgement must be an object.",
            code: "invalid_age_acknowledgement"
          }, status: :unprocessable_entity
          nil
        end
      end

      def claim_params
        body_params.permit(:token, :idempotency_key,
          age_acknowledgement: [:confirmed, { scope: [:admission_event_id, :selling_ticket_type_id, :min_age, :rule_version, :disclosure_version] }],
          lines: [:allocation_id, :quantity],
          recipients: [:name, :email, :phone, { lines: [:allocation_id, :quantity] }])
      end
    end
  end
end
