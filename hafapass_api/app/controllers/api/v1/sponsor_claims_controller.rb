# frozen_string_literal: true

module Api
  module V1
    class SponsorClaimsController < ApplicationController
      skip_before_action :authenticate_user!, only: %i[lookup create]

      def lookup
        result = Sponsors::ClaimService.lookup(token_param)
        response.cache_control = "no-store"
        render json: {
          package: result.package,
          lines: result.lines,
          deadline: result.deadline,
          caps: result.caps,
          age_requirements: result.age_requirements,
          waiver_requirements: result.waiver_requirements
        }
      rescue Sponsors::PackageManager::Invalid => e
        render json: { error: e.message }, status: :unprocessable_entity
      end

      def create
        result = Sponsors::ClaimService.claim(
          raw_token: token_param,
          idempotency_key: claim_params[:idempotency_key],
          recipients: claim_params[:recipients],
          lines: claim_params[:lines],
          age_acknowledgement: claim_params[:age_acknowledgement]&.to_unsafe_h
        )
        response.cache_control = "no-store"
        render json: { receipt: result.blind_receipt, replayed: result.replayed },
          status: result.replayed ? :ok : :created
      rescue Sponsors::PackageManager::Invalid => e
        render json: { error: e.message }, status: :unprocessable_entity
      rescue Commerce::OrderCreator::AgeRefreshRequired
        render json: { error: "Please refresh to confirm age", code: "age_confirmation_refresh_required" },
          status: :unprocessable_entity
      end

      private

      def token_param
        params.require(:token)
      end

      def claim_params
        params.permit(:token, :idempotency_key, age_acknowledgement: [:confirmed, scope: []],
          lines: [:allocation_id, :quantity],
          recipients: [:name, :email, :phone, lines: [:allocation_id, :quantity]])
      end
    end
  end
end
