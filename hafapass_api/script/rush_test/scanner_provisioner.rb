# frozen_string_literal: true

require "json"
require_relative "clerk_dev_client"

module RushTest
  # Provisions and tears down synthetic door-scanner staff users on the isolated
  # rush-test copy, linked to Clerk development-instance users and active sessions.
  class ScannerProvisioner
    class ProvisionError < StandardError; end

    DEFAULT_COUNT = 5
    MAX_COUNT = 25

    def initialize(clerk_client:)
      @clerk_client = clerk_client
    end

    def seed!(count: DEFAULT_COUNT, event_ids: [], run_tag: nil, verify_token_mint: true)
      count = Integer(count)
      raise ProvisionError, "SCANNER_COUNT must be between 1 and #{MAX_COUNT}" unless count.between?(1, MAX_COUNT)

      events = resolve_target_events(event_ids)
      org = events.first.organization
      tag = sanitize_tag(run_tag || Time.now.utc.strftime("%m%d%H%M%S"))

      created = []
      scanners = []

      begin
        count.times do |index|
          slot = index + 1
          email = "load-scanner-#{tag}-#{slot}+clerk_test@example.com"
          clerk_user = @clerk_client.create_user(
            email: email,
            first_name: "Load",
            last_name: "Scanner #{slot}",
            run_tag: tag
          )
          clerk_user_id = clerk_user.fetch("id")
          created << clerk_user_id

          session = @clerk_client.create_session(user_id: clerk_user_id)
          session_id = session.fetch("id")
          @clerk_client.mint_session_token(session_id: session_id) if verify_token_mint

          scanners << {
            index: slot,
            email: email,
            clerk_user_id: clerk_user_id,
            clerk_session_id: session_id
          }
        end

        ActiveRecord::Base.transaction do
          scanners.each do |entry|
            user = User.create!(
              clerk_id: entry[:clerk_user_id],
              email: entry[:email],
              first_name: "Load",
              last_name: "Scanner #{entry[:index]}",
              role: :attendee
            )
            OrganizationMembership.create!(
              organization: org,
              user: user,
              role: :scanner,
              status: :active,
              accepted_at: Time.current
            )
            events.each do |event|
              EventStaffAssignment.create!(
                organization: org,
                event: event,
                user: user,
                role: :scanner,
                status: :active
              )
            end
            entry[:user_id] = user.id
          end
        end
      rescue StandardError
        rollback_clerk_users!(created)
        raise
      end

      primary_event = events.first
      {
        run_tag: tag,
        organization_id: org.id,
        organization_slug: org.slug,
        event_ids: events.map(&:id),
        scanners: scanners,
        k6_env: {
          ORGANIZATION_ID: org.id.to_s,
          SCANNER_EVENT_ID: primary_event.id.to_s,
          SCANNER_EVENT_SLUG: primary_event.slug,
          SCANNER_SESSIONS: scanners.map { |entry| entry[:clerk_session_id] }.join(","),
          SCANNER_VUS: scanners.size.to_s
        },
        teardown_env: {
          CLERK_USER_IDS: scanners.map { |entry| entry[:clerk_user_id] }.join(",")
        }
      }
    end

    def teardown!(clerk_user_ids: [], run_tag: nil)
      ids = Array(clerk_user_ids).map { |value| value.to_s.strip }.reject(&:empty?).uniq
      if ids.empty?
        if run_tag.to_s.strip.empty?
          ids = User.where("email LIKE ?", "load-scanner-%+clerk_test@example.com").pluck(:clerk_id).compact.uniq
        else
          tag = sanitize_tag(run_tag)
          escaped_tag = ActiveRecord::Base.sanitize_sql_like(tag)
          # LIKE narrows the scan; the exact match keeps tag "copa" from also
          # matching "copa-east-1" (only the numeric slot may follow the tag).
          exact = /\Aload-scanner-#{Regexp.escape(tag)}-\d+\+clerk_test@example\.com\z/i
          ids = User.where("email LIKE ?", "load-scanner-#{escaped_tag}-%+clerk_test@example.com")
            .pluck(:email, :clerk_id)
            .select { |email, clerk_id| clerk_id.present? && exact.match?(email) }
            .map(&:last).uniq
        end
      end

      deleted = []
      not_found = []
      refused = []
      errors = []

      ids.each do |clerk_id|
        result = @clerk_client.delete_test_user(user_id: clerk_id)
        if result[:deleted]
          deleted << clerk_id
        else
          not_found << clerk_id
        end
      rescue ClerkDevClient::RefusedError => e
        refused << { clerk_user_id: clerk_id, error: e.message }
      rescue ClerkDevClient::ApiError, Timeout::Error, SocketError, IOError, SystemCallError => e
        errors << { clerk_user_id: clerk_id, error: e.message }
      end

      # Revoke scanner access in the isolated DB while preserving User and
      # append-only AdmissionAction rows so post-run consistency checks stay intact.
      revoked_db_users = 0
      revocable_ids = deleted + not_found
      if revocable_ids.any?
        users = User.where(clerk_id: revocable_ids).where("email LIKE ?", "load-scanner-%+clerk_test@example.com")
        revoked_db_users = users.count
        user_ids = users.pluck(:id)
        if user_ids.any?
          ActiveRecord::Base.transaction do
            OrganizationMembership.where(user_id: user_ids, status: :active).update_all(status: OrganizationMembership.statuses[:revoked])
            EventStaffAssignment.where(user_id: user_ids, status: :active).update_all(status: EventStaffAssignment.statuses[:revoked])
            ScannerDevice.where(user_id: user_ids, status: :active).find_each(&:revoke!)
          end
        end
      end

      {
        deleted: deleted,
        not_found: not_found,
        refused: refused,
        errors: errors,
        revoked_db_users: revoked_db_users
      }
    end

    private

    def resolve_target_events(event_ids)
      ids = Array(event_ids).map { |value| Integer(value.to_s.strip) }.uniq
      events = if ids.any?
        found = Event.includes(:organization).where(id: ids).order(:id).to_a
        missing = ids - found.map(&:id)
        raise ProvisionError, "RUSH_EVENT_IDS not found: #{missing.join(', ')}" if missing.any?
        found
      else
        org = Organization.find_by(slug: "rush-test-org")
        scope = org ? org.events : Event.all
        scope.includes(:organization).where("title LIKE ?", "[LOAD TEST]%").order(:id).to_a
      end

      raise ProvisionError, "No [LOAD TEST] events found; run seed_fixture.rb first" if events.empty?

      non_load = events.reject { |event| event.title.to_s.start_with?("[LOAD TEST]") }
      if non_load.any?
        raise ProvisionError, "Refusing to assign scanners to non-[LOAD TEST] event(s): #{non_load.map(&:id).join(', ')}"
      end

      org_ids = events.map(&:organization_id).uniq
      if org_ids.size > 1
        raise ProvisionError, "Selected events belong to multiple organizations (#{org_ids.join(', ')})"
      end

      events
    end

    def sanitize_tag(value)
      cleaned = value.to_s.downcase.gsub(/[^a-z0-9_-]/, "")[0, 32]
      cleaned.empty? ? Time.now.utc.strftime("%m%d%H%M%S") : cleaned
    end

    def rollback_clerk_users!(clerk_user_ids)
      clerk_user_ids.each do |clerk_id|
        @clerk_client.delete_test_user(user_id: clerk_id)
      rescue StandardError => e
        warn "Warning: failed to clean up Clerk user #{clerk_id} during rollback: #{e.message}"
      end
    end
  end
end
