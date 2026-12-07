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
          packages = current_organization.sponsor_packages.where(sponsor: sponsor)
            .includes(lines: [:event, :ticket_type]).order(:name, :id)

          all_lines = []
          package_reports = packages.filter_map do |pkg|
            selling = pkg.selling_events.to_a
            next unless selling.all? { |e| allowed?(:manage_inventory, e) }

            report_lines = Sponsors::PackageReport.new(pkg).call
            alloc_ids = report_lines.map { |l| l[:allocation_id] }
            recipients_by_alloc = Sponsors::PackageReport.batch_recipients(alloc_ids)
            events_by_id = selling.index_by(&:id)

            report_lines = report_lines.map do |line|
              evt = events_by_id[line[:event_id]]
              can_view = evt ? allowed?(:view_attendees, evt) : false
              enriched = line.merge(can_view_recipients: can_view)
              enriched[:recipients] = recipients_by_alloc.fetch(line[:allocation_id], []) if can_view
              enriched
            end
            all_lines.concat(report_lines)

            { package: pkg.as_json(only: %i[id name state claim_deadline_at event_id event_series_id]),
              lines: report_lines }
          end

          totals = Sponsors::PackageReport.build_totals(all_lines)
          response.headers["Cache-Control"] = "private, no-store"
          render json: {
            sponsor: sponsor.as_json(only: %i[id name]),
            packages: package_reports,
            totals: totals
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

        def allowed?(permission, event)
          OrganizationAuthorization.allowed?(user: current_user, organization: current_organization, permission: permission, event: event)
        end
      end
    end
  end
end
