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
          previous_name = sponsor.name
          Sponsor.transaction do
            sponsor.update!(sponsor_attributes)
            bump_sponsor_manifest_generations!(sponsor) if sponsor.name != previous_name
          end
          render json: sponsor_json(sponsor)
        end

        def report
          sponsor = current_organization.sponsors.find(params[:id])
          packages = current_organization.sponsor_packages.where(sponsor: sponsor).order(:name, :id).to_a

          authorized_packages = filter_authorized_packages(packages)
          total_packages_count = packages.size
          included_packages_count = authorized_packages.size
          omitted_packages_count = total_packages_count - included_packages_count

          result = Sponsors::PackageReport.for_sponsor(authorized_packages, include_recipients: false)
          response.headers["Cache-Control"] = "private, no-store"
          render json: {
            sponsor: sponsor.as_json(only: %i[id name]),
            packages: result[:packages],
            totals: result[:totals],
            total_packages_count: total_packages_count,
            included_packages_count: included_packages_count,
            omitted_packages_count: omitted_packages_count,
            partial: omitted_packages_count.positive?
          }
        end

        private

        def bump_sponsor_manifest_generations!(sponsor)
          type_ids = SponsorPackageLine
            .joins(sponsor_package: :sponsor)
            .where(sponsor_packages: { sponsor_id: sponsor.id })
            .distinct.pluck(:ticket_type_id)
          return if type_ids.empty?

          direct_ids = TicketType.where(id: type_ids).distinct.pluck(:event_id)
          pass_ids   = TicketTypeIncludedEvent.where(ticket_type_id: type_ids).distinct.pluck(:included_event_id)
          Event.where(id: direct_ids + pass_ids).order(:id)
            .update_all("admission_manifest_generation = admission_manifest_generation + 1")
        end

        def sponsor_attributes
          params.permit(:name, :contact_name, :contact_email, :contact_phone, :tier, :agreement_reference)
        end

        def sponsor_json(sponsor)
          sponsor.as_json(only: %i[id name contact_name contact_email contact_phone tier agreement_reference archived_at])
        end

        def filter_authorized_packages(packages)
          return [] if packages.empty?

          direct_event_ids = packages.filter_map(&:event_id).uniq
          series_ids = packages.filter_map(&:event_series_id).uniq
          series_event_ids_by_series = if series_ids.empty?
            {}
          else
            EventSeriesMembership.where(event_series_id: series_ids)
              .pluck(:event_series_id, :event_id)
              .group_by(&:first)
              .transform_values { |rows| rows.map(&:last) }
          end

          all_event_ids = (direct_event_ids + series_event_ids_by_series.values.flatten).uniq
          events_by_id = all_event_ids.empty? ? {} : current_organization.events.where(id: all_event_ids).index_by(&:id)
          perms_by_event_id = events_by_id.empty? ? {} : OrganizationAuthorization.permissions_for_events(
            user: current_user, organization: current_organization, events: events_by_id.values
          )

          packages.select do |pkg|
            selling_ids = pkg.event_id ? [pkg.event_id] : series_event_ids_by_series.fetch(pkg.event_series_id, [])
            selling = selling_ids.filter_map { |eid| events_by_id[eid] }
            selling.all? { |evt| perms_by_event_id.dig(evt.id, :manage_inventory) }
          end
        end
      end
    end
  end
end
