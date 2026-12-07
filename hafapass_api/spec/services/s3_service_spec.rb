require "rails_helper"
require "stringio"

RSpec.describe S3Service do
  let(:client) { Aws::S3::Client.new(stub_responses: true, region: "us-west-2", credentials: Aws::Credentials.new("fixture", "fixture")) }

  before do
    allow(described_class).to receive(:s3_client).and_return(client)
    allow(described_class).to receive(:bucket_name).and_return("fixture-bucket")
    allow(described_class).to receive(:configured?).and_return(true)
  end

  it "creates independent immutable keys for simultaneous matching filenames" do
    keys = 5.times.map { described_class.send(:build_key, "poster.jpg", event_id: 987) }
    expect(keys.uniq.length).to eq(5)
    expect(keys).to all(match(%r{\Auploads/events/987/[0-9a-f-]{36}\.jpg\z}))
    expect(described_class.send(:build_key, "../../evil.jpg", organization_id: 77)).to start_with("uploads/organizations/77/")
  end

  it "rejects dangerous types, empty files, malformed sizes and files over 5 MB" do
    ["image/svg+xml", "image/gif", "text/html"].each do |type|
      expect { described_class.generate_presigned_post("file", type, byte_size: 100) }.to raise_error(described_class::UploadError)
    end
    [nil, "invalid", 0, -1, 5.megabytes + 1].each do |size|
      expect { described_class.generate_presigned_post("file.jpg", "image/jpeg", byte_size: size) }.to raise_error(described_class::UploadError)
    end
    expect(client.api_requests).to be_empty
  end

  it "signs a bounded upload to a pending key without a prematurely published URL" do
    bucket = instance_double(Aws::S3::Bucket)
    post = double(url: "https://fixture.invalid", fields: { "key" => "pending" })
    allow(described_class).to receive(:s3_bucket).and_return(bucket)
    allow(bucket).to receive(:presigned_post).and_return(post)
    result = described_class.generate_presigned_post("file.jpg", "image/jpeg", byte_size: 100, organization_id: 1)
    expect(result).not_to have_key(:public_url)
    expect(result[:key]).to start_with("pending/organizations/1/")
    expect(bucket).to have_received(:presigned_post).with(hash_including(content_type: "image/jpeg", content_length_range: 1..100))
  end

  it "verifies bytes and atomically copies the validated source to a new immutable key" do
    client.stub_responses(:head_object, content_type: "image/jpeg", content_length: 100, etag: "source-version")
    client.stub_responses(:get_object, body: "\xFF\xD8\xFFfixture".b)
    result = described_class.complete_upload(key: "pending/image.jpg", content_type: "image/jpeg", byte_size: 100, event_id: 1)
    get = client.api_requests.find { |entry| entry[:operation_name] == :get_object }
    copy = client.api_requests.find { |entry| entry[:operation_name] == :copy_object }
    expect(get[:params]).to include(if_match: "source-version", range: "bytes=0-15")
    expect(copy[:params]).to include(copy_source_if_match: "source-version", copy_source: "fixture-bucket/pending/image.jpg", content_type: "image/jpeg")
    expect(result[:key]).to start_with("uploads/events/1/")
    expect(copy[:params][:key]).to eq(result[:key])
  end

  it "rejects mismatched size/type and renamed non-image bytes without publishing" do
    client.stub_responses(:head_object, content_type: "text/html", content_length: 100)
    expect { described_class.complete_upload(key: "pending/image.jpg", content_type: "image/jpeg", byte_size: 100) }.to raise_error(described_class::UploadError)
    client.stub_responses(:head_object, content_type: "image/jpeg", content_length: 101)
    expect { described_class.complete_upload(key: "pending/image.jpg", content_type: "image/jpeg", byte_size: 100) }.to raise_error(described_class::UploadError)
    client.stub_responses(:head_object, content_type: "image/jpeg", content_length: 100)
    client.stub_responses(:get_object, body: "<html>bad</html>")
    expect { described_class.complete_upload(key: "pending/image.jpg", content_type: "image/jpeg", byte_size: 100) }.to raise_error(described_class::UploadError)
    expect(client.api_requests.map { |entry| entry[:operation_name] }).not_to include(:copy_object)
  end

  it "uses the receipt destination on retry and removes only pending objects" do
    client.stub_responses(:head_object, content_type: "image/jpeg", content_length: 100, etag: "source-version")
    client.stub_responses(:get_object, body: "\xFF\xD8\xFFfixture".b)
    2.times do
      described_class.complete_upload(key: "pending/image.jpg", content_type: "image/jpeg", byte_size: 100,
        final_key: "uploads/events/1/receipt.jpg")
    end
    copies = client.api_requests.select { |entry| entry[:operation_name] == :copy_object }
    expect(copies.map { |entry| entry[:params][:key] }).to eq(["uploads/events/1/receipt.jpg"] * 2)
    described_class.delete_pending_upload("uploads/events/1/receipt.jpg")
    expect(client.api_requests.map { |entry| entry[:operation_name] }).not_to include(:delete_object)
    described_class.delete_pending_upload("pending/image.jpg")
    expect(client.api_requests.last[:params]).to include(key: "pending/image.jpg")
  end

  it "does not fail the completed upload when pending cleanup is unavailable" do
    client.stub_responses(:delete_object, "AccessDenied")
    expect { described_class.delete_pending_upload("pending/image.jpg") }.not_to raise_error
  end

  %i[head_object get_object copy_object].each do |operation|
    it "returns a retryable error when #{operation} has a network failure" do
      client.stub_responses(:head_object, content_type: "image/jpeg", content_length: 100, etag: "source-version")
      client.stub_responses(:get_object, body: "\xFF\xD8\xFFfixture".b)
      client.stub_responses(operation, Seahorse::Client::NetworkingError.new(Net::ReadTimeout.new))
      expect {
        described_class.complete_upload(key: "pending/image.jpg", content_type: "image/jpeg", byte_size: 100,
          final_key: "uploads/events/1/receipt.jpg")
      }.to raise_error(described_class::UploadUnavailable, /retry/)
      expect(client.api_requests.map { |entry| entry[:operation_name] }).not_to include(:delete_object)
    end
  end

  it "fails closed if the verified source is replaced before copy" do
    client.stub_responses(:head_object, content_type: "image/png", content_length: 100, etag: "old")
    client.stub_responses(:get_object, body: "\x89PNG\r\n\x1A\nfixture".b)
    client.stub_responses(:copy_object, "PreconditionFailed")
    expect { described_class.complete_upload(key: "pending/image.png", content_type: "image/png", byte_size: 100) }.to raise_error(described_class::UploadError, /could not be verified/)
  end

  describe ".with_deletion_context and .delete_upload!" do
    let(:valid_key) { "uploads/events/42/11111111-2222-3333-4444-555555555555.jpg" }
    let(:captured_client_options) { [] }
    let(:captured_clients) { [] }

    before do
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with("AWS_ACCESS_KEY_ID").and_return("fixture-access-key")
      allow(ENV).to receive(:[]).with("AWS_SECRET_ACCESS_KEY").and_return("fixture-secret-key")
      allow(ENV).to receive(:[]).with("AWS_SESSION_TOKEN").and_return(nil)
    end

    def stub_deletion_s3_responses(delete_response, **other_responses)
      allow(Aws::S3::Client).to receive(:new).and_wrap_original do |orig, **kwargs|
        captured_client_options << kwargs
        stubbed = orig.call(**kwargs, stub_responses: { delete_object: delete_response, **other_responses })
        captured_clients << stubbed
        stubbed
      end
    end

    it "extracts bucket names from S3 public URLs and rejects invalid URLs" do
      expect(described_class.bucket_from_public_url("https://fixture-bucket.s3.us-west-2.amazonaws.com/#{valid_key}"))
        .to eq("fixture-bucket")
      expect(described_class.bucket_from_public_url("https://fixture-bucket.s3.amazonaws.com/#{valid_key}"))
        .to eq("fixture-bucket")
      expect(described_class.bucket_from_public_url("http://fixture-bucket.s3.us-west-2.amazonaws.com/#{valid_key}"))
        .to be_nil
      expect(described_class.bucket_from_public_url("https://cdn.example.com/#{valid_key}")).to be_nil
    end

    it "handles 204 delete success, splits timeouts inside total budget, and enforces retry_limit 0" do
      stub_deletion_s3_responses({})
      outcome_code = nil

      described_class.with_deletion_context(timeout: 8.0, expected_bucket: "fixture-bucket") do |ctx|
        described_class.delete_upload!(valid_key)
        outcome_code = ctx[:outcome_code]
      end

      expect(outcome_code).to eq("verified_deleted")
      expect(captured_client_options.size).to eq(1)
      opts = captured_client_options.first
      expect(opts[:http_open_timeout]).to eq(2.0)
      expect(opts[:http_read_timeout]).to eq(6.0)
      expect(opts[:http_open_timeout] + opts[:http_read_timeout]).to be <= 8.0
      expect(opts[:retry_limit]).to eq(0)
      expect(captured_clients.first.api_requests.last[:params]).to include(bucket: "fixture-bucket", key: valid_key)
      expect(Thread.current[:s3_deletion_context]).to be_nil
    end

    it "raises VersionRetainedError instead of reporting verified_deleted when a delete marker hides a retained version" do
      stub_deletion_s3_responses(
        { delete_marker: true, version_id: "marker-version" },
        list_object_versions: {
          versions: [{ key: valid_key, version_id: "data-version" }],
          delete_markers: [{ key: valid_key, version_id: "marker-version" }],
          is_truncated: false
        }
      )
      outcome_code = nil

      expect do
        described_class.with_deletion_context(timeout: 4.0, expected_bucket: "fixture-bucket") do |ctx|
          begin
            described_class.delete_upload!(valid_key)
          ensure
            outcome_code = ctx[:outcome_code]
          end
        end
      end.to raise_error(described_class::VersionRetainedError, /delete marker/i)

      expect(outcome_code).to eq("storage_error")
      requests = captured_clients.first.api_requests
      expect(requests.map { |r| r[:operation_name] }).to eq([:delete_object, :list_object_versions])
      expect(requests.first[:params]).to include(bucket: "fixture-bucket", key: valid_key)
      expect(Thread.current[:s3_deletion_context]).to be_nil
    end

    it "fails closed with VersionRetainedError when listing object versions after a delete marker is denied" do
      stub_deletion_s3_responses({ delete_marker: true, version_id: "marker-version" }, list_object_versions: "AccessDenied")
      outcome_code = nil

      expect do
        described_class.with_deletion_context(timeout: 4.0, expected_bucket: "fixture-bucket") do |ctx|
          begin
            described_class.delete_upload!(valid_key)
          ensure
            outcome_code = ctx[:outcome_code]
          end
        end
      end.to raise_error(described_class::VersionRetainedError)

      expect(outcome_code).to eq("storage_error")
      expect(captured_clients.first.api_requests.map { |r| r[:operation_name] }).to eq([:delete_object, :list_object_versions])
    end

    it "settles a delete marker once no data version of the exact key remains and removes the markers" do
      stub_deletion_s3_responses(
        { delete_marker: true, version_id: "marker-version" },
        list_object_versions: {
          versions: [{ key: "#{valid_key}.bak", version_id: "other-key-version" }],
          delete_markers: [{ key: valid_key, version_id: "older-marker" }],
          is_truncated: false
        }
      )
      outcome_code = nil

      described_class.with_deletion_context(timeout: 4.0, expected_bucket: "fixture-bucket") do |ctx|
        described_class.delete_upload!(valid_key)
        outcome_code = ctx[:outcome_code]
      end

      expect(outcome_code).to eq("verified_deleted")
      requests = captured_clients.first.api_requests
      marker_deletes = requests.select { |r| r[:operation_name] == :delete_object && r[:params][:version_id] }
      expect(marker_deletes.map { |r| r[:params] }).to contain_exactly(
        { bucket: "fixture-bucket", key: valid_key, version_id: "older-marker" },
        { bucket: "fixture-bucket", key: valid_key, version_id: "marker-version" }
      )
      expect(requests.last[:operation_name]).to eq(:list_object_versions)
    end

    it "maps NoSuchKey and NotFound (404) responses to verified_absent when bucket matches" do
      ["NoSuchKey", "NotFound"].each do |error_code|
        stub_deletion_s3_responses(error_code)
        outcome_code = nil
        described_class.with_deletion_context(timeout: 4.0, expected_bucket: "fixture-bucket") do |ctx|
          expect { described_class.delete_upload!(valid_key) }.not_to raise_error
          outcome_code = ctx[:outcome_code]
        end
        expect(outcome_code).to eq("verified_absent")
      end
    end

    it "propagates AccessDenied, 500 InternalError, and transport timeout errors without swallowing them as absent" do
      stub_deletion_s3_responses("AccessDenied")
      expect do
        described_class.with_deletion_context(timeout: 4.0, expected_bucket: "fixture-bucket") do
          described_class.delete_upload!(valid_key)
        end
      end.to raise_error(Aws::S3::Errors::AccessDenied)

      stub_deletion_s3_responses("InternalError")
      expect do
        described_class.with_deletion_context(timeout: 4.0, expected_bucket: "fixture-bucket") do
          described_class.delete_upload!(valid_key)
        end
      end.to raise_error(Aws::S3::Errors::ServiceError)

      stub_deletion_s3_responses(Seahorse::Client::NetworkingError.new(Net::ReadTimeout.new))
      expect do
        described_class.with_deletion_context(timeout: 4.0, expected_bucket: "fixture-bucket") do
          described_class.delete_upload!(valid_key)
        end
      end.to raise_error(Seahorse::Client::NetworkingError)
      expect(Thread.current[:s3_deletion_context]).to be_nil
    end

    it "refuses deletion with BucketMismatchError before contacting S3 even when the configured bucket would return NoSuchKey" do
      stub_deletion_s3_responses("NoSuchKey")
      outcome_code = nil

      expect do
        described_class.with_deletion_context(timeout: 4.0, expected_bucket: "original-bucket") do |ctx|
          begin
            described_class.delete_upload!(valid_key)
          ensure
            outcome_code = ctx[:outcome_code]
          end
        end
      end.to raise_error(described_class::BucketMismatchError, /original upload bucket/i)

      expect(outcome_code).to eq("bucket_mismatch")
      expect(captured_clients).to be_empty
      expect(Thread.current[:s3_deletion_context]).to be_nil
    end
  end
end
