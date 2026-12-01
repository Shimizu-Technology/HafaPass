# frozen_string_literal: true

class Api::V1::Admin::EventUpdatesController < Api::V1::Admin::BaseController
  def redact
    update = EventUpdate.find(params[:id])
    update.redact_body!(actor: current_user, request: request)
    head :no_content
  end
end
