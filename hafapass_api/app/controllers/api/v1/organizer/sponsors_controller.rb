# frozen_string_literal: true

module Api
  module V1
    module Organizer
      class SponsorsController < BaseController
        before_action -> { authorize_organization!(:manage_inventory) }
        before_action -> { response.headers["Cache-Control"] = "no-store" }

        rescue_from ActiveRecord::RecordInvalid do |error|
          render json: { error: error.record.errors.full_messages.to_sentence }, status: :unprocessable_entity
        end

        rescue_from ActiveRecord::RecordNotFound do
          render json: { error: "Sponsor not found." }, status: :not_found
        end

        def index
          render json: {
            linking_enabled: Sponsors::PackageManager.linking_enabled?,
            sponsors: current_organization.sponsors.order(:name, :id).map { |sponsor| sponsor_json(sponsor) },
            packages: current_organization.sponsor_packages.order(:name, :id).as_json(only: %i[id sponsor_id name state]),
            events: current_organization.events.order(:title, :id).pluck(:id, :title, :timezone)
              .map { |id, title, timezone| { id: id, name: title, timezone: timezone } },
            series: current_organization.event_series.order(:name, :id).as_json(only: %i[id name])
          }
        end

        def create
          unless Sponsors::PackageManager.linking_enabled?
            return render json: { error: "Sponsor packages are currently unavailable." }, status: :unprocessable_entity
          end

          sponsor = current_organization.sponsors.create!(sponsor_attributes)
          render json: sponsor_json(sponsor), status: :created
        end

        def update
          sponsor = current_organization.sponsors.find(params[:id])
          sponsor.update!(sponsor_attributes)
          render json: sponsor_json(sponsor)
        end

        private

        def sponsor_attributes
          params.permit(:name, :contact_name, :contact_email, :contact_phone, :tier, :agreement_reference)
        end

        def sponsor_json(sponsor)
          sponsor.as_json(only: %i[id name contact_name contact_email contact_phone tier agreement_reference archived_at])
        end
      end
    end
  end
end
