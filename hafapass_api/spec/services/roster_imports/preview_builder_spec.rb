# frozen_string_literal: true

require "rails_helper"
require "tempfile"
require "fileutils"
require "stringio"

RSpec.describe RosterImports::PreviewBuilder do
  let(:organization) { create(:organization) }
  let(:owner) { create(:user) }
  let!(:membership) { create(:organization_membership, organization: organization, user: owner, role: :owner, status: :active) }
  let(:event) { create(:event, organization: organization, title: "Copa Secret Event Name", starts_at: 10.days.from_now, ends_at: 10.days.from_now + 8.hours) }

  def build_upload(content, filename: "synthetic_roster.csv")
    tf = Tempfile.new(["roster-spec", ".csv"])
    tf.binmode
    tf.write(content)
    tf.rewind
    ActionDispatch::Http::UploadedFile.new(tempfile: tf, filename: filename, type: "text/csv")
  end

  describe "UTF-8 BOM, Unicode, split names, leading-zero IDs, and encrypted allowlist staging" do
    it "parses BOM + accents + Japanese + split names + leading-zero IDs and persists only encrypted allowlisted fields" do
      csv = "\xEF\xBB\xBF".b + <<~CSV.b
        Given Name,Family Name,Email,Member ID,Reg #,Status,Phone,DOB,Academy
        José María,Pérez-Gómez,jose@example.test,00012345,0007,Confirmed,671-555-0100,1995-01-01,Guam BJJ
        太郎,田中,taro@example.test,12345,0008,Confirmed,671-555-0101,1998-02-02,Tokyo BJJ
        José María,Pérez-Gómez,jose@example.test,00012345,0007,Confirmed,671-555-0100,1995-01-01,Guam BJJ
        Kenji,Sato,not-an-email,00055555,0010,Confirmed,671-555-0102,1999-03-03,Osaka BJJ
        NoMail,Athlete,,00066666,0011,Confirmed,671-555-0103,2000-04-04,Guam BJJ
        Withdrawn,Player,out@example.test,00077777,0012,Cancelled,671-555-0104,1990-05-05,Guam BJJ
        "","",bad@example.test,00088888,0013,Confirmed,671-555-0105,1991-06-06,Guam BJJ
      CSV

      upload = build_upload(csv, filename: "PRIVATE_ASJJF_EXPORT_2027.csv")
      tempfile_path = upload.tempfile.path

      expect {
        @preview = described_class.call(
          organization: organization,
          event: event,
          actor: owner,
          uploaded_file: upload,
          source_scope: "gi",
          mapping: {
            name_mode: "split",
            name_order: "family_first",
            given_name_column: "0",
            family_name_column: "1",
            email_column: "2",
            member_id_column: "3",
            registration_number_column: "4",
            status_column: "5"
          },
          accepted_statuses: ["Confirmed"]
        )
      }.to change(RosterImportPreview, :count).by(1)
        .and change(RosterImportRow, :count).by(7)
        .and change(Order, :count).by(0)
        .and change(Ticket, :count).by(0)
        .and change(InventoryHold, :count).by(0)
        .and change(MessageDelivery, :count).by(0)

      expect(File.exist?(tempfile_path)).to be(false)

      expect(@preview.total_rows).to eq(7)
      expect(@preview.ready_count).to eq(2)
      expect(@preview.repeated_count).to eq(1)
      expect(@preview.review_count).to eq(2)
      expect(@preview.excluded_count).to eq(1)
      expect(@preview.invalid_count).to eq(1)

      rows = @preview.rows.order(:row_number).to_a
      expect(rows[0].display_name).to eq("Pérez-Gómez José María")
      expect(rows[1].display_name).to eq("田中 太郎")

      # Leading zeros preserved distinctly in keyed HMAC digest (00012345 != 12345)
      expect(rows[0].member_id_digest).not_to eq(rows[1].member_id_digest)
      expect(rows[0].member_id_digest).to eq(RosterImports::AliasDigest.member_id(event_id: event.id, raw_value: "00012345"))
      expect(rows[0].member_id_digest).not_to include("00012345")

      # Repeated within file detected by matching Member ID & agreeing Reg #
      expect(rows[2].outcome).to eq("repeated")
      expect(rows[2].reason_code).to eq("duplicate_member_id")
      expect(rows[2].duplicate_of_row_number).to eq(1)

      # Invalid raw email is discarded (not persisted), stays in review
      expect(rows[3].outcome).to eq("review")
      expect(rows[3].reason_code).to eq("invalid_email")
      expect(rows[3].email).to be_nil

      # Blank email stays in review
      expect(rows[4].outcome).to eq("review")
      expect(rows[4].reason_code).to eq("missing_email")
      expect(rows[4].email).to be_nil

      # Excluded status does not persist email or literal status text
      expect(rows[5].outcome).to eq("excluded")
      expect(rows[5].reason_code).to eq("status_excluded")
      expect(rows[5].email).to be_nil

      # Invalid missing name
      expect(rows[6].outcome).to eq("invalid")
      expect(rows[6].reason_code).to eq("missing_name")

      # Active Record Encryption at rest
      raw_row = ActiveRecord::Base.connection.select_one(
        "SELECT display_name, email FROM roster_import_rows WHERE id = #{rows[0].id}"
      )
      expect(raw_row["display_name"]).not_to include("Pérez-Gómez")
      expect(raw_row["email"]).not_to include("jose@example.test")

      # Count-only audit payload with zero PII, no filename, and no free-text event_title
      audit = AuditLog.where(action: "roster_import.preview_created").last
      expect(audit).to be_present
      expect(audit.metadata).not_to have_key("event_title")
      expect(audit.metadata.to_s).not_to include("PRIVATE_ASJJF_EXPORT_2027", "jose@example.test", "00012345", "Copa Secret Event Name")
      expect(audit.metadata["total_rows"]).to eq(7)
    end
  end

  describe "conflicting independent aliases, same-source duplicates, and cross-source Member IDs" do
    let(:mapping) do
      {
        name_mode: "full",
        full_name_column: "0",
        email_column: "1",
        member_id_column: "2",
        registration_number_column: "3"
      }
    end

    it "holds both rows for review on matching registration with different Member ID without attaching unseen IDs" do
      csv = <<~CSV
        Full Name,Email,Member ID,Reg #
        Athlete One,one@example.test,0001,R100
        Athlete Two,two@example.test,0002,R100
        Athlete Three,three@example.test,0002,R200
      CSV

      preview = described_class.call(
        organization: organization, event: event, actor: owner,
        uploaded_file: build_upload(csv), source_scope: "gi",
        mapping: mapping, eligible_only_confirmed: true
      )

      rows = preview.rows.order(:row_number).to_a
      # Both row 1 and row 2 are held for review
      expect(rows[0].outcome).to eq("review")
      expect(rows[0].reason_code).to eq("conflicting_aliases")
      expect(rows[1].outcome).to eq("review")
      expect(rows[1].reason_code).to eq("conflicting_aliases")
      # Row 1 still carries ONLY Member ID 0001 (never attached 0002)
      expect(rows[0].member_id_digest).to eq(RosterImports::AliasDigest.member_id(event_id: event.id, raw_value: "0001"))
      # Row 3 colliding with row 2's Member ID 0002 and different Reg # R200 is also held, never silently repeated
      expect(rows[2].outcome).to eq("review")
      expect(rows[2].reason_code).to eq("conflicting_aliases")
      expect(preview.ready_count).to eq(0)
      expect(preview.review_count).to eq(3)
    end

    it "holds both rows for review in the opposite direction (matching Member ID with different same-source Reg #)" do
      csv = <<~CSV
        Full Name,Email,Member ID,Reg #
        Athlete One,one@example.test,0001,R100
        Athlete One Alt,one@example.test,0001,R200
      CSV

      preview = described_class.call(
        organization: organization, event: event, actor: owner,
        uploaded_file: build_upload(csv), source_scope: "gi",
        mapping: mapping, eligible_only_confirmed: true
      )

      rows = preview.rows.order(:row_number).to_a
      expect(rows[0].outcome).to eq("review")
      expect(rows[0].reason_code).to eq("conflicting_aliases")
      expect(rows[1].outcome).to eq("review")
      expect(rows[1].reason_code).to eq("conflicting_aliases")
      expect(rows[0].registration_number_digest).to eq(
        RosterImports::AliasDigest.registration_number(event_id: event.id, source_scope: "gi", raw_value: "R100")
      )
      expect(preview.ready_count).to eq(0)
      expect(preview.repeated_count).to eq(0)
      expect(preview.review_count).to eq(2)
    end

    it "holds all involved rows on split owner collisions" do
      csv = <<~CSV
        Full Name,Email,Member ID,Reg #
        Owner M,m@example.test,0001,
        Owner R,r@example.test,,R100
        Collision Row,c@example.test,0001,R100
      CSV

      preview = described_class.call(
        organization: organization, event: event, actor: owner,
        uploaded_file: build_upload(csv), source_scope: "gi",
        mapping: mapping, eligible_only_confirmed: true
      )

      rows = preview.rows.order(:row_number).to_a
      expect(rows.map(&:outcome)).to eq(%w[review review review])
      expect(rows.map(&:reason_code)).to eq(%w[conflicting_aliases conflicting_aliases conflicting_aliases])
      expect(rows[0].registration_number_digest).to be_nil
      expect(rows[1].member_id_digest).to be_nil
    end

    it "propagates a conflict through both aliases to earlier and later rows" do
      csv = <<~CSV
        Full Name,Email,Member ID,Reg #
        Original,one@example.test,0001,
        First Link,one@example.test,0001,R100
        Earlier Registration,one@example.test,,R100
        Conflict,two@example.test,0001,R200
        Later Registration,one@example.test,,R100
      CSV
      preview = described_class.call(organization: organization, event: event, actor: owner,
        uploaded_file: build_upload(csv), source_scope: "gi", mapping: mapping, eligible_only_confirmed: true)

      rows = preview.rows.order(:row_number)
      expect(rows.pluck(:reason_code)).to eq(["conflicting_aliases"] * 5)
      expect(rows.first.registration_number_digest).to be_nil
      expect(preview.repeated_count).to eq(0)
    end

    it "preserves same-source genuine duplicates and cross-source Member IDs without relying on names/emails as authority" do
      gi_csv = <<~CSV
        Full Name,Email,Member ID,Reg #
        Taro Tanaka,taro@example.test,0001,G100
        Taro Tanaka,different@example.test,0001,G100
        Member Only,mo@example.test,0002,
        Member Only Repeat,mo2@example.test,0002,
        Reg Only,ro@example.test,,G300
        Reg Only Repeat,ro2@example.test,,G300
      CSV

      no_gi_csv = <<~CSV
        Full Name,Email,Member ID,Reg #
        田中 太郎,taro-alt@example.test,0001,G100
      CSV

      gi_preview = described_class.call(
        organization: organization, event: event, actor: owner,
        uploaded_file: build_upload(gi_csv), source_scope: "gi",
        mapping: mapping, eligible_only_confirmed: true
      )
      no_gi_preview = described_class.call(
        organization: organization, event: event, actor: owner,
        uploaded_file: build_upload(no_gi_csv), source_scope: "no_gi",
        mapping: mapping, eligible_only_confirmed: true
      )

      expect(gi_preview.ready_count).to eq(3)
      expect(gi_preview.repeated_count).to eq(3)
      expect(gi_preview.review_count).to eq(0)

      gi_row = gi_preview.rows.find_by!(row_number: 1)
      no_gi_row = no_gi_preview.rows.find_by!(row_number: 1)
      # Cross-source Member ID digest matches identically despite different script/email
      expect(no_gi_row.member_id_digest).to eq(gi_row.member_id_digest)
      # Same raw Reg # "G100" across Gi vs No-Gi is strictly source-scoped (distinct digests)
      expect(no_gi_row.registration_number_digest).not_to eq(gi_row.registration_number_digest)
    end
  end

  describe "validation, strict booleans, deadlines under lock, and clock/race checks" do
    it "accepts only explicit true or 'true' for eligible_only_confirmed when no status column is mapped" do
      %w[1 yes on TRUE nope false].each do |invalid_val|
        upload = build_upload("Full Name,Email\nAlex Cruz,alex@example.test\n")
        tempfile_path = upload.tempfile.path

        expect {
          described_class.call(
            organization: organization,
            event: event,
            actor: owner,
            uploaded_file: upload,
            source_scope: "gi",
            mapping: { name_mode: "full", full_name_column: "0", email_column: "1" },
            eligible_only_confirmed: invalid_val
          )
        }.to raise_error(described_class::ValidationError) { |e| expect(e.code).to eq("eligible_only_confirmation_required") }

        expect(File.exist?(tempfile_path)).to be(false)
      end
    end

    it "prevents already-expired preview creation when the event has ended" do
      ended_event = create(:event, organization: organization, starts_at: 2.days.ago, ends_at: 1.hour.ago)

      expect {
        described_class.call(
          organization: organization,
          event: ended_event,
          actor: owner,
          uploaded_file: build_upload("Full Name,Email\nLate Athlete,late@example.test\n"),
          source_scope: "gi",
          mapping: { name_mode: "full", full_name_column: "0", email_column: "1" },
          eligible_only_confirmed: true
        )
      }.to raise_error(described_class::ValidationError) { |e| expect(e.code).to eq("event_ended") }

      expect(RosterImportPreview.where(event_id: ended_event.id).count).to eq(0)
    end

    it "rejects invalid UTF-8 encoding, excessive columns, and malformed CSV with temp cleanup" do
      shift_jis_bytes = "Name,Email\n\x8E\x81\x96\xBC,sjis@example.test\n".b
      upload = build_upload(shift_jis_bytes)
      tempfile_path = upload.tempfile.path

      expect {
        described_class.call(
          organization: organization, event: event, actor: owner,
          uploaded_file: upload, source_scope: "no_gi",
          mapping: { name_mode: "full", full_name_column: "0", email_column: "1" },
          eligible_only_confirmed: true
        )
      }.to raise_error(described_class::ValidationError) { |e| expect(e.code).to eq("invalid_encoding") }
      expect(File.exist?(tempfile_path)).to be(false)

      wide_header = (1..61).map { |i| "c#{i}" }.join(",")
      wide_row = (1..61).map { |i| "v#{i}" }.join(",")
      expect {
        described_class.call(
          organization: organization, event: event, actor: owner,
          uploaded_file: build_upload("#{wide_header}\n#{wide_row}\n"),
          source_scope: "gi", mapping: { name_mode: "full", full_name_column: "0" }, eligible_only_confirmed: true
        )
      }.to raise_error(described_class::ValidationError) { |e| expect(e.code).to eq("too_many_columns") }

      malformed = build_upload("Name,Email\n\"Unclosed quote,a@example.test\n")
      tf_path = malformed.tempfile.path
      expect {
        described_class.call(
          organization: organization, event: event, actor: owner,
          uploaded_file: malformed, source_scope: "gi",
          mapping: { name_mode: "full", full_name_column: "0" }, eligible_only_confirmed: true
        )
      }.to raise_error(described_class::ValidationError) { |e| expect(e.code).to eq("malformed_csv") }
      expect(File.exist?(tf_path)).to be(false)
    end

    it "rejects malformed mapping objects and missing required name columns" do
      [
        [[], "invalid_mapping"], [false, "invalid_mapping"], [nil, "invalid_mapping"],
        [{}, "missing_name_mapping"],
        [{ name_mode: "split", given_name_column: 0 }, "missing_name_mapping"],
        [{ name_mode: "split", family_name_column: 1 }, "missing_name_mapping"]
      ].each do |mapping, code|
        expect do
          described_class.call(organization: organization, event: event, actor: owner,
            uploaded_file: build_upload("Given,Family\nTest,Person\n"), source_scope: "gi",
            mapping: mapping, eligible_only_confirmed: true)
        end.to raise_error(described_class::ValidationError) { |error| expect(error.code).to eq(code) }
      end
      expect(event.roster_import_previews).to be_empty
    end

    it "stages valid tagged emails and leaves malformed domain labels and local parts in review" do
      preview = described_class.call(organization: organization, event: event, actor: owner,
        uploaded_file: build_upload(<<~CSV), source_scope: "gi",
          Name,Email
          Valid,ana+roster@my-club.example
          Hyphen Start,ana@-club.example
          Hyphen End,ana@club-.example
          Double Dot,a..na@club.example
        CSV
        mapping: { full_name_column: 0, email_column: 1 }, eligible_only_confirmed: true)

      expect(preview.rows.order(:row_number).map { |row| [row.email, row.reason_code] }).to eq(
        [["ana+roster@my-club.example", nil], [nil, "invalid_email"], [nil, "invalid_email"], [nil, "invalid_email"]]
      )
    end
  end

  describe "Rack multipart factory, chunked streaming bound, and orphan temp reaper" do
    it "bounds chunked/no-length transfers in RosterImportBodyLimit and cleans up Rack multipart tempfiles" do
      tmp_root = Dir.mktmpdir("roster-mw-test")
      observed_factory_paths = []
      events = []
      subscriber = ActiveSupport::Notifications.subscribe("roster_import.upload_request") do |*, payload|
        events << payload
      end

      # App that invokes Rack::Multipart.parse_multipart using the middleware's official factory
      parsing_app = lambda do |env|
        parsed = Rack::Multipart.parse_multipart(env)
        tf = parsed.dig("csv_file", :tempfile)
        observed_factory_paths << tf.path if tf
        [201, { "content-type" => "application/json" }, ['{"ok":true}']]
      end

      mw = RosterImportBodyLimit.new(parsing_app, max_bytes: 2048, root_dir: tmp_root)

      # 1. Valid upload with no CONTENT_LENGTH (chunked/streamed) -> tempfiles created in private 0700 dir with opaque name, cleaned on exit
      boundary = "----TestBoundary123"
      body = "--#{boundary}\r\n" \
        "Content-Disposition: form-data; name=\"csv_file\"; filename=\"CONFIDENTIAL_NAMES.csv\"\r\n" \
        "Content-Type: text/csv\r\n\r\n" \
        "Full Name,Email\nTaro,taro@example.test\n" \
        "\r\n--#{boundary}--\r\n"

      env = {
        "REQUEST_METHOD" => "POST",
        "PATH_INFO" => "/api/v1/organizer/events/11/roster_import_previews",
        "CONTENT_TYPE" => "multipart/form-data; boundary=#{boundary}",
        "HTTP_TRANSFER_ENCODING" => "chunked",
        "rack.input" => StringIO.new(body)
      }

      status, headers, = mw.call(env)
      expect(status).to eq(201)
      expect(headers["cache-control"]).to include("no-store")
      expect(observed_factory_paths.size).to eq(1)
      expect(observed_factory_paths.first).to start_with(tmp_root)
      expect(observed_factory_paths.first).not_to include("CONFIDENTIAL_NAMES")
      expect(File.exist?(observed_factory_paths.first)).to be(false)
      expect(Dir.children(tmp_root)).to be_empty
      expect(events.last).to include(status: 201, tempfiles_created: 1, tempfiles_cleaned: 1, request_dir_cleaned: true)

      # 2. Oversized chunked transfer (NO CONTENT_LENGTH header) aborts during read with 413 no-store and cleans up partial tempfiles
      oversized_body = "--#{boundary}\r\n" \
        "Content-Disposition: form-data; name=\"csv_file\"; filename=\"HUGE_PRIVATE.csv\"\r\n" \
        "Content-Type: text/csv\r\n\r\n" \
        "#{'A' * 4096}\r\n--#{boundary}--\r\n"

      oversized_env = {
        "REQUEST_METHOD" => "POST",
        "PATH_INFO" => "/api/v1/organizer/events/11/roster_import_previews",
        "CONTENT_TYPE" => "multipart/form-data; boundary=#{boundary}",
        "HTTP_TRANSFER_ENCODING" => "chunked",
        Rack::RACK_MULTIPART_BUFFER_SIZE => 512,
        "rack.input" => StringIO.new(oversized_body)
      }

      status2, headers2, body2 = mw.call(oversized_env)
      expect(status2).to eq(413)
      expect(headers2["cache-control"]).to include("no-store")
      expect(body2.join).to include("file_too_large")
      expect(Dir.children(tmp_root)).to be_empty
      expect(events.last).to include(status: 413, outcome_code: "stream_limit_exceeded",
        tempfiles_created: 1, tempfiles_cleaned: 1, request_dir_cleaned: true)
    ensure
      ActiveSupport::Notifications.unsubscribe(subscriber) if subscriber
      FileUtils.rm_rf(tmp_root) if tmp_root
    end

    it "reaps Rack/app orphan temp directories within the 1-hour ceiling while sparing active flocked uploads and other dirs" do
      tmp_root = Dir.mktmpdir("roster-orphan-test")
      now = Time.current
      old_time = (now - 50.minutes).to_time

      # 1. Crashed orphan dir containing a Rack multipart tempfile (no active flock)
      orphan_dir = File.join(tmp_root, "req-1000-123-abcdef01")
      FileUtils.mkdir_p(orphan_dir)
      rack_part = File.join(orphan_dir, "part-orphan.bin")
      File.write(rack_part, "synthetic rack orphan")
      File.utime(old_time, old_time, rack_part)
      File.utime(old_time, old_time, orphan_dir)

      # 2. Active upload dir holding an active OS flock (must NEVER be reaped even if mtime is old)
      active_dir, active_lock = RosterImports::TempSpool.create_request_dir(root_dir: tmp_root)
      File.utime(old_time, old_time, File.join(active_dir, RosterImports::TempSpool::LOCK_FILENAME))
      File.utime(old_time, old_time, active_dir)

      # 3. Fresh dir under 45-minute conservative window
      fresh_dir = File.join(tmp_root, "req-2000-123-abcdef02")
      FileUtils.mkdir_p(fresh_dir)
      File.write(File.join(fresh_dir, "part-fresh.bin"), "synthetic fresh")

      # 4. Unrelated non-req directory in same root (must not be touched)
      other_dir = File.join(tmp_root, "other-route-dir")
      FileUtils.mkdir_p(other_dir)
      File.utime(old_time, old_time, other_dir)

      result = RosterImports::OrphanTempReaper.call(at: now, max_age: RosterImports::Config::ORPHAN_TEMP_MAX_AGE, root_dir: tmp_root)
      expect(result.scanned).to eq(3)
      expect(result.reaped).to eq(1)
      expect(result.skipped_active).to eq(2)
      expect(Dir.exist?(orphan_dir)).to be(false)
      expect(Dir.exist?(active_dir)).to be(true)
      expect(Dir.exist?(fresh_dir)).to be(true)
      expect(Dir.exist?(other_dir)).to be(true)
    ensure
      RosterImports::TempSpool.release_request_dir(active_dir, active_lock) if active_dir
      FileUtils.rm_rf(tmp_root) if tmp_root
    end
  end

  describe "secret custody and default-off production flags" do
    it "defaults intake and purge off in production/staging without requiring HMAC secret at boot" do
      expect(RosterImports::Config.intake_enabled?(env: {}, environment: "production")).to be(false)
      expect(RosterImports::Config.intake_enabled?(env: {}, environment: "staging")).to be(false)
      expect(RosterImports::Config.purge_enabled?(env: {})).to be(false)

      expect {
        RosterImports::Config.alias_secret!(env: {}, environment: "production")
      }.to raise_error(RosterImports::Config::MissingSecretError)

      expect {
        RosterImports::Config.alias_secret!(env: { "ROSTER_ALIAS_HMAC_SECRET" => "too-short" }, environment: "production")
      }.to raise_error(RosterImports::Config::MissingSecretError)

      valid_secret = "a" * 32
      expect(RosterImports::Config.alias_secret!(env: { "ROSTER_ALIAS_HMAC_SECRET" => valid_secret }, environment: "production")).to eq(valid_secret)
    end
  end

  describe "1,000-row synthetic mapper acceptance benchmark" do
    it "maps 1,000 synthetic rows with BOM, leading zeros, accents, and Japanese text (920 ready incl. 20 no-email, 60 repeats, 10 excluded, 10 review) with zero downstream writes" do
      lines = ["Full Name,Email,Member ID,Registration Number,Status"]

      # 900 eligible distinct with valid email (mix of accented, Japanese, and leading-zero IDs)
      (1..900).each do |i|
        id_str = format("%06d", i)
        name = case i % 3
        when 0 then "田中 太郎 #{id_str}"
        when 1 then "José María #{id_str}"
        else "Athlete #{id_str}"
        end
        lines << "#{name},athlete#{i}@example.test,#{id_str},G#{id_str},Confirmed"
      end

      # 20 eligible distinct with blank email (will explicitly choose issue_without_email -> 920 ready)
      (901..920).each do |i|
        id_str = format("%06d", i)
        lines << "佐藤 花子 #{id_str},,#{id_str},G#{id_str},Confirmed"
      end

      # 60 genuine same-source repeats within file (matching Member ID & agreeing Reg #)
      (1..60).each do |i|
        id_str = format("%06d", i)
        lines << "Athlete #{id_str},athlete#{i}@example.test,#{id_str},G#{id_str},Confirmed"
      end

      # 10 excluded (non-accepted status)
      (1..10).each do |i|
        id_str = format("%06d", 3000 + i)
        lines << "Excluded #{id_str},ex#{i}@example.test,#{id_str},G#{id_str},Withdrawn"
      end

      # 10 unresolved review rows:
      # - 5 invalid emails
      (1..5).each do |i|
        id_str = format("%06d", 4000 + i)
        lines << "BadEmail #{id_str},bad-email-#{i},#{id_str},G#{id_str},Confirmed"
      end
      # - 3 possible duplicate name + email clues (distinct Member IDs, shared name+email)
      (1..3).each do |i|
        orig_id = format("%06d", 800 + i)
        new_id = format("%06d", 5000 + i)
        orig_name = case (800 + i) % 3
        when 0 then "田中 太郎 #{orig_id}"
        when 1 then "José María #{orig_id}"
        else "Athlete #{orig_id}"
        end
        lines << "#{orig_name},athlete#{800 + i}@example.test,#{new_id},G#{new_id},Confirmed"
      end
      # - 1 conflicting alias pair (2 rows: both held for review -> 5 + 3 + 2 = 10 review!)
      lines << "Conflict A,conflicta@example.test,009001,G009001,Confirmed"
      lines << "Conflict B,conflictb@example.test,009002,G009001,Confirmed"

      expect(lines.size - 1).to eq(1000)

      bom_csv = "\xEF\xBB\xBF".b + lines.join("\n").b
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      preview = described_class.call(
        organization: organization,
        event: event,
        actor: owner,
        uploaded_file: build_upload(bom_csv),
        source_scope: "gi",
        mapping: {
          name_mode: "full",
          full_name_column: "0",
          email_column: "1",
          member_id_column: "2",
          registration_number_column: "3",
          status_column: "4"
        },
        accepted_statuses: ["Confirmed"]
      )
      elapsed_ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).round(1)

      expect(preview.total_rows).to eq(1000)
      expect(preview.ready_count).to eq(900)
      expect(preview.repeated_count).to eq(60)
      expect(preview.excluded_count).to eq(10)
      expect(preview.review_count).to eq(30) # 20 missing_email + 5 invalid_email + 3 name/email clue + 2 conflicting_aliases
      expect(preview.invalid_count).to eq(0)

      # Verify leading zero preserved on 000001 and Japanese preserved on row 3
      row1 = preview.rows.find_by!(row_number: 1)
      row3 = preview.rows.find_by!(row_number: 3)
      expect(row1.display_name).to eq("José María 000001")
      expect(row1.member_id_digest).to eq(RosterImports::AliasDigest.member_id(event_id: event.id, raw_value: "000001"))
      expect(row3.display_name).to eq("田中 太郎 000003")

      # Organizer explicitly marks the 20 missing-email eligible rows as issue_without_email
      no_email_ids = preview.rows.where(reason_code: "missing_email").pluck(:id)
      expect(no_email_ids.size).to eq(20)

      updated = RosterImports::EmailChoiceUpdater.call(
        organization: organization,
        event: event,
        preview: preview,
        actor: owner,
        row_ids: no_email_ids,
        choice: "issue_without_email"
      )

      expect(updated.ready_count).to eq(920)
      expect(updated.no_email_count).to eq(20)
      expect(updated.repeated_count).to eq(60)
      expect(updated.excluded_count).to eq(10)
      expect(updated.review_count).to eq(10)
      expect(updated.invalid_count).to eq(0)
      expect(Order.count).to eq(0)
      expect(Ticket.count).to eq(0)
      expect(InventoryHold.count).to eq(0)
      expect(MessageDelivery.count).to eq(0)
      expect(elapsed_ms).to be < 15_000
    end

    it "rejects an over-wide blank record after a valid participant row with too_many_columns" do
      wide_blank = "," * RosterImports::Config::MAX_COLUMNS
      csv = "Full Name,Email\nAna Cruz,ana@example.test\n#{wide_blank}\n"

      expect do
        described_class.call(
          organization: organization,
          event: event,
          actor: owner,
          uploaded_file: build_upload(csv),
          source_scope: "gi",
          mapping: { name_mode: "full", full_name_column: "0", email_column: "1" },
          eligible_only_confirmed: true
        )
      end.to raise_error(described_class::ValidationError) { |err| expect(err.code).to eq("too_many_columns") }
    end

    it "normalizes status once before control-character and selection checks while still rejecting embedded controls" do
      csv = "Full Name,Email,Status\n" \
        "Ana Cruz,ana@example.test,\"Confirmed\t\"\n" \
        "Ben Cruz,ben@example.test,\"Con\tfirmed\"\n"

      preview = described_class.call(
        organization: organization,
        event: event,
        actor: owner,
        uploaded_file: build_upload(csv),
        source_scope: "gi",
        mapping: { name_mode: "full", full_name_column: "0", email_column: "1", status_column: "2" },
        accepted_statuses: ["Confirmed"]
      )

      rows = preview.rows.order(:row_number).to_a
      expect(rows[0]).to have_attributes(outcome: "ready", reason_code: nil, email: "ana@example.test")
      expect(rows[1]).to have_attributes(outcome: "invalid", reason_code: "control_characters", email: nil)
    end

    it "rejects unsupported characters in email domain labels while allowing tagged valid addresses" do
      csv = "Full Name,Email\n" \
        "Underscore Domain,ana@my_club.example\n" \
        "Tagged Valid,ana+roster@my-club.example\n"

      preview = described_class.call(
        organization: organization,
        event: event,
        actor: owner,
        uploaded_file: build_upload(csv),
        source_scope: "gi",
        mapping: { name_mode: "full", full_name_column: "0", email_column: "1" },
        eligible_only_confirmed: true
      )

      rows = preview.rows.order(:row_number).to_a
      expect(rows[0]).to have_attributes(outcome: "review", reason_code: "invalid_email", email: nil)
      expect(rows[1]).to have_attributes(outcome: "ready", reason_code: nil, email: "ana+roster@my-club.example")
    end

    it "rejects mixed malformed row_ids in EmailChoiceUpdater without modifying rows, revision, or audit logs" do
      csv = "Full Name,Email\nNo Email Athlete,\nSecond Athlete,\n"
      preview = described_class.call(
        organization: organization,
        event: event,
        actor: owner,
        uploaded_file: build_upload(csv),
        source_scope: "gi",
        mapping: { name_mode: "full", full_name_column: "0", email_column: "1" },
        eligible_only_confirmed: true
      )
      first_row, second_row = preview.rows.order(:row_number).to_a
      audit_count_before = AuditLog.where(action: "roster_import.no_email_resolved").count

      expect do
        RosterImports::EmailChoiceUpdater.call(
          organization: organization,
          event: event,
          preview: preview,
          actor: owner,
          row_ids: [first_row.id.to_s, "abc"],
          choice: "issue_without_email"
        )
      end.to raise_error(RosterImports::EmailChoiceUpdater::Error) { |err| expect(err.code).to eq("invalid_row_ids") }

      expect(first_row.reload).to have_attributes(outcome: "review", email_choice: "needs_resolution")
      expect(preview.reload.revision).to eq(1)
      expect(AuditLog.where(action: "roster_import.no_email_resolved").count).to eq(audit_count_before)

      # Integer IDs and numeric string IDs still succeed
      updated = RosterImports::EmailChoiceUpdater.call(
        organization: organization,
        event: event,
        preview: preview,
        actor: owner,
        row_ids: [first_row.id, second_row.id.to_s],
        choice: "issue_without_email"
      )
      expect(updated.revision).to eq(2)
      expect(updated.ready_count).to eq(2)
    end

    it "rejects a lengthless multipart body whose trailing epilogue exceeds max_bytes in RosterImportBodyLimit" do
      boundary = "----EpilogueTestBoundary"
      multipart_part = "--#{boundary}\r\n" \
        "Content-Disposition: form-data; name=\"csv_file\"; filename=\"small.csv\"\r\n" \
        "Content-Type: text/csv\r\n\r\n" \
        "Full Name,Email\nAna,ana@example.test\n\r\n" \
        "--#{boundary}--\r\n"
      epilogue = "X" * 2_048
      full_body = multipart_part + epilogue

      parsed_multipart = nil
      inner_status = nil
      inner_app = lambda do |env|
        parsed_multipart = Rack::Multipart.parse_multipart(env)
        inner_status = 201
        [inner_status, { "content-type" => "application/json" }, ["{}"]]
      end
      middleware = RosterImportBodyLimit.new(inner_app, max_bytes: multipart_part.bytesize + 128)
      env = {
        "REQUEST_METHOD" => "POST",
        "SCRIPT_NAME" => "",
        "PATH_INFO" => "/api/v1/organizer/events/#{event.id}/roster_import_previews",
        "CONTENT_TYPE" => "multipart/form-data; boundary=#{boundary}",
        Rack::RACK_MULTIPART_BUFFER_SIZE => 64,
        "rack.input" => StringIO.new(full_body)
      }

      status, headers, body = middleware.call(env)
      expect(parsed_multipart).to be_a(Hash)
      expect(inner_status).to eq(201)
      expect(status).to eq(413)
      expect(headers["cache-control"]).to include("no-store")
      expect(JSON.parse(body.join)["code"]).to eq("file_too_large")
    end

    it "rejects invalid unquoted email local-part characters like colons while preserving tagged addresses" do
      csv = <<~CSV
        Full Name,Email
        Tagged Ready,ana+roster@my-club.example
        Colon Invalid,ana:roster@example.test
      CSV

      preview = described_class.call(
        organization: organization,
        event: event,
        actor: owner,
        uploaded_file: build_upload(csv),
        source_scope: "gi",
        mapping: { name_mode: "full", full_name_column: "0", email_column: "1" },
        eligible_only_confirmed: true
      )

      rows = preview.rows.order(:row_number).to_a
      expect(rows[0].outcome).to eq("ready")
      expect(rows[0].email).to eq("ana+roster@my-club.example")
      expect(rows[0].email_choice).to eq("use_email")

      expect(rows[1].outcome).to eq("review")
      expect(rows[1].reason_code).to eq("invalid_email")
      expect(rows[1].email).to be_nil
      expect(rows[1].contact_hold_state).to eq("suppressed")
    end

    it "retains valid official reference digests independently on invalid rows that keep a display name" do
      csv = "Full Name,Member ID,Registration Number,Status\n" \
            "Tab Status Athlete,M-9001,G-9001,\"Con\tfirmed\"\n" \
            "Bad Member Good Reg,\"M-90\t02\",G-9002,Confirmed\n"

      preview = described_class.call(
        organization: organization,
        event: event,
        actor: owner,
        uploaded_file: build_upload(csv),
        source_scope: "gi",
        mapping: {
          name_mode: "full",
          full_name_column: "0",
          member_id_column: "1",
          registration_number_column: "2",
          status_column: "3"
        },
        accepted_statuses: ["Confirmed"]
      )

      rows = preview.rows.order(:row_number).to_a
      expect(rows[0].outcome).to eq("invalid")
      expect(rows[0].reason_code).to eq("control_characters")
      expect(rows[0].display_name).to eq("Tab Status Athlete")
      expect(rows[0].member_id_digest).to eq(RosterImports::AliasDigest.member_id(event_id: event.id, raw_value: "M-9001"))
      expect(rows[0].registration_number_digest).to eq(
        RosterImports::AliasDigest.registration_number(event_id: event.id, source_scope: "gi", raw_value: "G-9001")
      )

      expect(rows[1].outcome).to eq("invalid")
      expect(rows[1].reason_code).to eq("control_characters")
      expect(rows[1].display_name).to eq("Bad Member Good Reg")
      expect(rows[1].member_id_digest).to be_nil
      expect(rows[1].registration_number_digest).to eq(
        RosterImports::AliasDigest.registration_number(event_id: event.id, source_scope: "gi", raw_value: "G-9002")
      )
    end

    it "records contact_hold_state unknown when email column is unmapped and absent when email column is mapped and blank" do
      unmapped_preview = described_class.call(
        organization: organization,
        event: event,
        actor: owner,
        uploaded_file: build_upload("Full Name,Email,Member ID\nUnmapped Athlete,hidden@example.test,M-UNMAP-1\n"),
        source_scope: "gi",
        mapping: { name_mode: "full", full_name_column: "0", member_id_column: "2" },
        eligible_only_confirmed: true
      )
      unmapped_row = unmapped_preview.rows.first
      expect(unmapped_row).to have_attributes(
        outcome: "review",
        reason_code: "missing_email",
        email: nil,
        contact_hold_state: "unknown",
        contact_hold_digest: nil
      )

      mapped_blank_preview = described_class.call(
        organization: organization,
        event: event,
        actor: owner,
        uploaded_file: build_upload("Full Name,Email,Member ID\nBlank Email Athlete,,M-BLANK-1\n"),
        source_scope: "gi",
        mapping: { name_mode: "full", full_name_column: "0", email_column: "1", member_id_column: "2" },
        eligible_only_confirmed: true
      )
      mapped_blank_row = mapped_blank_preview.rows.first
      expect(mapped_blank_row).to have_attributes(
        outcome: "review",
        reason_code: "missing_email",
        email: nil,
        contact_hold_state: "absent",
        contact_hold_digest: nil
      )
    end
  end
end
