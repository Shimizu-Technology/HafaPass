# frozen_string_literal: true

module Api
  module V1
    class EventMapPreviewsController < ApplicationController
      IMMUTABLE_MAX_AGE = 30.days.to_i
      UNVERSIONED_MAX_AGE = 5.minutes.to_i

      skip_before_action :authenticate_user!

      def show
        unless VenueMapPreviewService.available?
          response.headers["Cache-Control"] = "no-store"
          return head :not_found
        end

        event = Event.find_by_public_slug!(params[:slug], scope: Event.publicly_showable)
        location = VenueDirections.public_location(event)
        key = VenueMapPreviewService.cache_key_for_location(location)

        if key.blank?
          response.headers["Cache-Control"] = "no-store"
          return head :not_found
        end

        version = VenueMapPreviewService.version_token(key)
        etag = %("#{version}")

        if request.headers["If-None-Match"].to_s.split(",").map(&:strip).include?(etag) &&
            VenueMapPreview.exists?(lookup_key: key)
          apply_image_headers(version: version)
          return head :not_modified
        end

        result = VenueMapPreviewService.fetch_for_event(event)
        if result.nil?
          response.headers["Cache-Control"] = "no-store"
          return head :service_unavailable
        end

        apply_image_headers(version: result.version)
        send_data result.data, type: result.content_type, disposition: "inline"
      rescue ActiveRecord::RecordNotFound
        response.headers["Cache-Control"] = "no-store"
        head :not_found
      end

      private

      def apply_image_headers(version:)
        response.headers["X-Content-Type-Options"] = "nosniff"
        response.headers["Cross-Origin-Resource-Policy"] = "cross-origin"
        response.headers["ETag"] = %("#{version}")

        version_matches = params[:v].present? &&
          params[:v].to_s.bytesize == version.bytesize &&
          ActiveSupport::SecurityUtils.secure_compare(params[:v].to_s, version)

        response.headers["Cache-Control"] = if version_matches
          "public, max-age=#{IMMUTABLE_MAX_AGE}, immutable"
        else
          "public, max-age=#{UNVERSIONED_MAX_AGE}"
        end
      end
    end
  end
end
