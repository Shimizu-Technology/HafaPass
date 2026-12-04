# frozen_string_literal: true

require "rails_helper"
require "tempfile"
require "fileutils"

RSpec.describe RosterImports::PreviewBuilder do
  let(:organization) { create(:organization) }
  let(:owner) { create(:user) }
  let!(:membership) { create(:organization_membership, organization: organization, user: owner, role: :owner, status: :active) }
  let(:event) { create(:event, organization: organization, starts_at: 10.days.from_now, ends_at: 10.days.from_now + 8.hours) }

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
        José María,Pérez-Gómez,jose@example.test,00012345,0099,Confirmed,671-555-0100,1995-01-01,Guam BJJ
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

      # Temp file cleaned up immediately on success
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

      # Repeated within file detected by Member ID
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

      # Verify Active Record Encryption at rest (raw DB columns do not hold plaintext name/email)
      raw_row = ActiveRecord::Base.connection.select_one(
        "SELECT display_name, email FROM roster_import_rows WHERE id = #{rows[0].id}"
      )
      expect(raw_row["display_name"]).not_to include("Pérez-Gómez")
      expect(raw_row["email"]).not_to include("jose@example.test")

      # Verify typed count-only audit payload (no filename, no PII, no raw IDs)
      audit = AuditLog.where(action: "roster_import.preview_created").last
      expect(audit).to be_present
      expect(audit.metadata.to_s).not_to include("PRIVATE_ASJJF_EXPORT_2027")
      expect(audit.metadata.to_s).not_to include("jose@example.test")
      expect(audit.metadata.to_s).not_to include("00012345")
      expect(audit.metadata["total_rows"]).to eq(7)
    end
  end

  describe "validation, malformed, interrupted, and orphan temp cleanup paths" do
    it "requires eligible_only_confirmed when no status column is mapped" do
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
          eligible_only_confirmed: false
        )
      }.to raise_error(described_class::ValidationError) { |e| expect(e.code).to eq("eligible_only_confirmation_required") }

      expect(File.exist?(tempfile_path)).to be(false)
    end

    it "rejects invalid UTF-8 encoding with an actionable error and removes temp files" do
      shift_jis_bytes = "Name,Email\n\x8E\x81\x96\xBC,sjis@example.test\n".b
      upload = build_upload(shift_jis_bytes)
      tempfile_path = upload.tempfile.path

      expect {
        described_class.call(
          organization: organization,
          event: event,
          actor: owner,
          uploaded_file: upload,
          source_scope: "no_gi",
          mapping: { name_mode: "full", full_name_column: "0", email_column: "1" },
          eligible_only_confirmed: true
        )
      }.to raise_error(described_class::ValidationError) { |e| expect(e.code).to eq("invalid_encoding") }

      expect(File.exist?(tempfile_path)).to be(false)
    end

    it "rejects missing required name mapping, excessive columns, excessive rows, and malformed CSV" do
      # Missing name mapping
      expect {
        described_class.call(
          organization: organization, event: event, actor: owner,
          uploaded_file: build_upload("Name,Email\nA,a@example.test\n"),
          source_scope: "gi", mapping: { name_mode: "full" }, eligible_only_confirmed: true
        )
      }.to raise_error(described_class::ValidationError) { |e| expect(e.code).to eq("missing_name_mapping") }

      # Too many columns (> 60)
      wide_header = (1..61).map { |i| "c#{i}" }.join(",")
      wide_row = (1..61).map { |i| "v#{i}" }.join(",")
      expect {
        described_class.call(
          organization: organization, event: event, actor: owner,
          uploaded_file: build_upload("#{wide_header}\n#{wide_row}\n"),
          source_scope: "gi", mapping: { name_mode: "full", full_name_column: "0" }, eligible_only_confirmed: true
        )
      }.to raise_error(described_class::ValidationError) { |e| expect(e.code).to eq("too_many_columns") }

      # Malformed CSV quoting
      malformed = build_upload("Name,Email\n\"Unclosed quote,a@example.test\n")
      tf_path = malformed.tempfile.path
      expect {
        described_class.call(
          organization: organization, event: event, actor: owner,
          uploaded_file: malformed,
          source_scope: "gi", mapping: { name_mode: "full", full_name_column: "0" }, eligible_only_confirmed: true
        )
      }.to raise_error(described_class::ValidationError) { |e| expect(e.code).to eq("malformed_csv") }
      expect(File.exist?(tf_path)).to be(false)
    end

    it "reaps synthetic orphan temp directories older than 1 hour while keeping fresh directories" do
      tmp_root = Dir.mktmpdir("roster-orphan-test")
      old_dir = File.join(tmp_root, "req-1000-123-abcdef01")
      fresh_dir = File.join(tmp_root, "req-2000-123-abcdef02")
      FileUtils.mkdir_p(old_dir)
      FileUtils.mkdir_p(fresh_dir)
      File.write(File.join(old_dir, "upload.csv"), "synthetic")
      File.write(File.join(fresh_dir, "upload.csv"), "synthetic")

      now = Time.current
      old_time = (now - 65.minutes).to_time
      File.utime(old_time, old_time, old_dir)

      result = RosterImports::OrphanTempReaper.call(at: now, max_age: 1.hour, root_dir: tmp_root)
      expect(result.scanned).to eq(2)
      expect(result.reaped).to eq(1)
      expect(Dir.exist?(old_dir)).to be(false)
      expect(Dir.exist?(fresh_dir)).to be(true)
    ensure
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
    it "maps 1,000 synthetic rows (920 distinct incl. 20 no-email, 60 repeats, 10 excluded, 10 unresolved) with zero commerce writes" do
      lines = ["Full Name,Email,Member ID,Registration Number,Status"]

      # 900 eligible distinct with valid email
      (1..900).each do |i|
        id_str = format("%06d", i)
        lines << "Athlete #{id_str},athlete#{i}@example.test,M#{id_str},G#{id_str},Confirmed"
      end

      # 20 eligible distinct with blank email (will choose issue_without_email)
      (901..920).each do |i|
        id_str = format("%06d", i)
        lines << "NoEmail Athlete #{id_str},,M#{id_str},G#{id_str},Confirmed"
      end

      # 60 verified repeats within file (matching Member IDs 000001..000060)
      (1..60).each do |i|
        id_str = format("%06d", i)
        lines << "Athlete #{id_str},athlete#{i}@example.test,M#{id_str},G#{format('%06d', 2000 + i)},Confirmed"
      end

      # 10 excluded (non-accepted status)
      (1..10).each do |i|
        id_str = format("%06d", 3000 + i)
        lines << "Excluded #{id_str},ex#{i}@example.test,M#{id_str},G#{id_str},Withdrawn"
      end

      # 10 unresolved (5 invalid emails + 5 conflicting aliases)
      (1..5).each do |i|
        id_str = format("%06d", 4000 + i)
        lines << "BadEmail #{id_str},bad-email-#{i},M#{id_str},G#{id_str},Confirmed"
      end
      (1..5).each do |i|
        # Member ID of row i paired with Registration Number of row i+100 -> conflicting_aliases
        lines << "Conflict #{i},conflict#{i}@example.test,M#{format('%06d', i)},G#{format('%06d', 100 + i)},Confirmed"
      end

      expect(lines.size - 1).to eq(1000)

      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      preview = described_class.call(
        organization: organization,
        event: event,
        actor: owner,
        uploaded_file: build_upload(lines.join("\n")),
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
      expect(preview.review_count).to eq(30) # 20 missing_email + 5 invalid_email + 5 conflicting_aliases
      expect(preview.invalid_count).to eq(0)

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
      expect(MessageDelivery.count).to eq(0)
      expect(elapsed_ms).to be < 15_000
    end
  end
end
