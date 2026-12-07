module Api
  module V1
    class WaitlistController < ApplicationController
      skip_before_action :authenticate_user!

      before_action :set_event

      # POST /api/v1/events/:slug/waitlist
      def create
        entry = @event.waitlist_entries.build(waitlist_params)
        if entry.ticket_type_id.present? &&
            (!@event.ticket_types.publicly_listed.exists?(id: entry.ticket_type_id) ||
              RosterEventConfiguration.exists?(ticket_type_id: entry.ticket_type_id))
          return render json: {
            errors: ["Ticket type not found for this event"],
            code: "waitlist_ticket_type_not_found"
          }, status: :unprocessable_entity
        end
        entry.quantity ||= 1
        entry.locale = request_locale
        entry.email = entry.email.to_s.strip.downcase
        entry.requested_at = Time.current
        entry.request_ip = request.remote_ip
        entry.request_user_agent = request.user_agent.to_s.first(512).presence

        # Attach user if authenticated
        if request.headers["Authorization"].present?
          begin
            token = request.headers["Authorization"].split(" ").last
            payload = ClerkAuthenticator.verify(token)
            if payload
              user = User.find_by(clerk_id: payload["sub"])
              entry.user = user if user
            end
          rescue StandardError
            # Ignore auth errors for this optional attachment
          end
        end

        existing = @event.waitlist_entries.find_by(email: entry.email, ticket_type_id: entry.ticket_type_id)
        if existing&.cancelled?
          reactivated = WaitlistLocks.with(entry: existing) do
            existing.update(name: entry.name, phone: entry.phone, quantity: entry.quantity,
              locale: entry.locale, user: entry.user, status: :waiting, requested_at: entry.requested_at,
              request_ip: entry.request_ip, request_user_agent: entry.request_user_agent,
              management_version: existing.management_version + 1, delivery_failure: nil,
              notified_at: nil, expires_at: nil)
          end
          if reactivated
            render json: entry_json(existing), status: :created
          else
            render json: {
              errors: existing.errors.full_messages,
              code: waitlist_validation_code(existing)
            }, status: :unprocessable_entity
          end
        elsif entry.save
          render json: entry_json(entry), status: :created
        else
          render json: {
            errors: entry.errors.full_messages,
            code: waitlist_validation_code(entry)
          }, status: :unprocessable_entity
        end
      rescue ActiveRecord::RecordNotUnique
        render json: {
          errors: ["Email is already on the waitlist for this ticket type"],
          code: "waitlist_already_joined"
        }, status: :unprocessable_entity
      end

      # GET /api/v1/events/:slug/waitlist/status
      def status
        entry = managed_entry
        return unless entry

        render json: { entries: [public_entry_json(entry)] }
      end

      # DELETE /api/v1/events/:slug/waitlist
      def destroy
        entry = managed_entry
        return unless entry
        unless entry.active?
          return render json: {
            error: "No active waitlist entry found",
            code: "waitlist_entry_inactive"
          }, status: :not_found
        end

        WaitlistLocks.with(entry: entry) do
          entry.waitlist_offers.where(status: [:offered, :claimed]).find_each do |offer|
            offer.update!(status: :cancelled, token_version: offer.token_version + 1)
          end
          entry.update!(status: :cancelled, management_version: entry.management_version + 1, expires_at: nil)
        end
        head :no_content
      end

      private

      def set_event
        @event = Event.find_by_public_slug!(params[:slug],
          scope: Event.publicly_visible.published)
      rescue ActiveRecord::RecordNotFound
        render json: { error: "Event not found", code: "event_not_found" }, status: :not_found
      end

      def waitlist_params
        params.permit(:email, :name, :phone, :ticket_type_id, :quantity)
      end

      def entry_json(entry)
        {
          id: entry.id,
          event_id: entry.event_id,
          ticket_type_id: entry.ticket_type_id,
          email: entry.email,
          name: entry.name,
          quantity: entry.quantity,
          position: entry.position,
          status: entry.status,
          availability_email_sent: entry.availability_email_sent?,
          notified_at: entry.notified_at,
          expires_at: entry.expires_at,
          created_at: entry.created_at
        }.merge(management_token: entry.management_credential)
      end

      def managed_entry
        entry = WaitlistCredential.find_management(params[:management_token])
        return entry if entry&.event_id == @event.id

        render json: { error: "Waitlist entry not found", code: "waitlist_entry_not_found" }, status: :not_found
        nil
      end

      def waitlist_validation_code(record)
        details = record.errors.details
        return "waitlist_already_joined" if details[:email].any? { |error| error[:error] == :taken }

        invalid_attributes = record.errors.attribute_names.uniq
        if invalid_attributes == [:email] && details[:email].any? { |error| %i[blank invalid].include?(error[:error]) }
          return "waitlist_invalid_email"
        end
        if invalid_attributes == [:quantity] && details[:quantity].any?
          return "waitlist_invalid_quantity"
        end

        "waitlist_validation_failed"
      end

      # Limited response available only after verifying a signed entry credential.
      def public_entry_json(entry)
        {
          id: entry.id,
          position: entry.position,
          status: entry.status,
          availability_email_sent: entry.availability_email_sent?,
          quantity: entry.quantity,
          ticket_type_id: entry.ticket_type_id,
          created_at: entry.created_at
        }
      end
    end
  end
end
