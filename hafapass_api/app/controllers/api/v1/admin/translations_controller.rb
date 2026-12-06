# frozen_string_literal: true

class Api::V1::Admin::TranslationsController < Api::V1::Admin::BaseController
  # GET /api/v1/admin/translations/rollout_status
  def rollout_status
    response.headers["Cache-Control"] = "private, no-store"
    render json: TranslationRolloutStatus.operator_payload
  end
end
