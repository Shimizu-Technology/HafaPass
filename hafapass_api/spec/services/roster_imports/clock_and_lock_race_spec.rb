# frozen_string_literal: true

require "rails_helper"
require "tempfile"
require "timeout"

RSpec.describe "RosterImports clock and lock-wait deadline races", :non_transactional do
  self.use_transactional_tests = false

  def build_upload(content)
    tf = Tempfile.new(["roster-race", ".csv"])
    tf.binmode
    tf.write(content)
    tf.rewind
    ActionDispatch::Http::UploadedFile.new(tempfile: tf, filename: "race.csv", type: "text/csv")
  end

  it "rechecks event end time after waiting on the event lock so an ended event never creates an already-expired preview" do
    organization = create(:organization)
    owner = create(:user)
    create(:organization_membership, organization: organization, user: owner, role: :owner, status: :active)
    race_event = create(:event, organization: organization, starts_at: 2.hours.ago, ends_at: 2.hours.from_now)
    clock = Time.current
    allow(Time).to receive(:current) { clock }

    worker_pid = Queue.new
    outcome = Queue.new
    worker = nil

    ActiveRecord::Base.transaction do
      Event.lock("FOR UPDATE").find(race_event.id)

      worker = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do |connection|
          worker_pid << connection.select_value("SELECT pg_backend_pid()")
          RosterImports::PreviewBuilder.call(
            organization: organization,
            event: race_event,
            actor: owner,
            uploaded_file: build_upload("Full Name,Email\nRace Athlete,race@example.test\n"),
            source_scope: "gi",
            mapping: { name_mode: "full", full_name_column: "0", email_column: "1" },
            eligible_only_confirmed: true
          )
          outcome << :created
        rescue StandardError => error
          outcome << error
        end
      end

      pid = Timeout.timeout(10) { worker_pid.pop }
      Timeout.timeout(10) do
        loop do
          waiting = ActiveRecord::Base.connection.select_value(
            "SELECT wait_event_type FROM pg_stat_activity WHERE pid = #{Integer(pid)}"
          )
          break if waiting == "Lock"

          sleep 0.01
        end
      end

      clock = race_event.ends_at + 1.minute
    end

    Timeout.timeout(10) { worker.join }
    result = Timeout.timeout(5) { outcome.pop }

    expect(result).to be_a(RosterImports::PreviewBuilder::ValidationError)
    expect(result.code).to eq("event_ended")
    expect(race_event.reload.ends_at).to eq(clock - 1.minute)
    expect(RosterImportPreview.where(event_id: race_event.id).count).to eq(0)
  end

  ["legal_hold", "preview_not_active"].each do |reason|
    it "refuses discard with #{reason} after the retention lock wait" do
      organization = create(:organization)
      owner = create(:user)
      admin = create(:user, role: :admin)
      create(:organization_membership, organization: organization, user: owner, role: :owner, status: :active)
      event = create(:event, organization: organization, starts_at: 5.days.from_now, ends_at: 5.days.from_now + 6.hours)

      preview = RosterImports::PreviewBuilder.call(
        organization: organization,
        event: event,
        actor: owner,
        uploaded_file: build_upload("Full Name,Email\nHeld Race,heldrace@example.test\n"),
        source_scope: "gi",
        mapping: { name_mode: "full", full_name_column: "0", email_column: "1" },
        eligible_only_confirmed: true
      )

      clock = Time.current
      allow(Time).to receive(:current) { clock }

      worker_pid = Queue.new
      outcome = Queue.new
      worker = nil

      LegalHold.with_retention_lock(organization_id: organization.id) do
        worker = Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do |connection|
            worker_pid << connection.select_value("SELECT pg_backend_pid()")
            RosterImports::PreviewDiscarder.call(
              organization: organization,
              event: event,
              preview: preview,
              actor: owner
            )
            outcome << :discarded
          rescue StandardError => error
            outcome << error
          end
        end

        pid = Timeout.timeout(10) { worker_pid.pop }
        Timeout.timeout(10) do
          loop do
            waiting = ActiveRecord::Base.connection.select_value(
              "SELECT wait_event_type FROM pg_stat_activity WHERE pid = #{Integer(pid)}"
            )
            break if waiting == "Lock"

            sleep 0.01
          end
        end

        if reason == "legal_hold"
          LegalHold.create!(
            scope_type: "event",
            scope_value: event.id.to_s,
            reason: "Synthetic concurrent hold placed during discard lock wait",
            placed_by: admin
          )
        else
          clock = preview.expires_at + 1.minute
        end
      end

      Timeout.timeout(10) { worker.join }
      result = Timeout.timeout(5) { outcome.pop }

      expect(result).to be_a(RosterImports::PreviewDiscarder::Error)
      expect(result.code).to eq(reason)
      expect(preview.reload.rows.count).to eq(1)
    end
  end
end
