# frozen_string_literal: true

class S3Service
  CONTENT_TYPES = { "image/jpeg" => "jpg", "image/png" => "png", "image/webp" => "webp" }.freeze
  MAX_BYTES = 5.megabytes
  MAX_VERSION_LISTING_PAGES = 10
  class UploadError < StandardError; end
  class UploadUnavailable < UploadError; end
  class BucketMismatchError < UploadError; end
  class VersionRetainedError < UploadError; end
  UNSPECIFIED = Object.new.freeze

  class << self
    def configured?
      ENV["AWS_ACCESS_KEY_ID"].present? && ENV["AWS_SECRET_ACCESS_KEY"].present? && ENV["AWS_BUCKET"].present?
    end

    def bucket
      ENV["AWS_BUCKET"].to_s.strip.presence
    end

    def bucket_from_public_url(url)
      return nil if url.blank?

      uri = URI.parse(url.to_s)
      return nil unless uri.scheme == "https" && uri.host.present?

      match = uri.host.match(/\A([a-z0-9][a-z0-9.-]{1,61}[a-z0-9])\.s3(?:[.-][a-z0-9-]+)?\.amazonaws\.com\z/i)
      match ? match[1].downcase : nil
    rescue URI::InvalidURIError
      nil
    end

    def public_asset_host
      return "storage.invalid" if Rails.env.local? && ENV["AWS_BUCKET"].blank?
      return nil if ENV["AWS_BUCKET"].blank?

      URI.parse(public_url("uploads/image.webp")).host
    end

    def generate_presigned_post(filename, content_type, byte_size:, event_id: nil, organization_id: nil)
      validate_upload!(filename, content_type, byte_size)
      raise UploadError, "Image storage is not configured" unless configured?

      key = build_key(filename, event_id: event_id, organization_id: organization_id, prefix: "pending")
      post = s3_bucket.presigned_post(key: key, content_type: content_type,
        content_length_range: 1..Integer(byte_size), expires: Time.now + 15.minutes)
      { url: post.url, fields: post.fields, key: key, simulated: false }
    end

    # Only completion publishes a URL. Check the stored bytes and copy to a new
    # immutable key which the browser's POST policy cannot overwrite. Conditional
    # reads/copy prevent replacement of the pending object during verification.
    def complete_upload(key:, content_type:, byte_size:, event_id: nil, organization_id: nil, final_key: nil)
      validate_upload!(key, content_type, byte_size)
      object = s3_client.head_object(bucket: bucket_name, key: key)
      unless object.content_type == content_type && object.content_length == Integer(byte_size)
        raise UploadError, "The stored image does not match the selected file. Please upload it again."
      end
      bytes = s3_client.get_object(bucket: bucket_name, key: key, range: "bytes=0-15", if_match: object.etag).body.read
      raise UploadError, "Choose a valid JPG, PNG, or WebP image" unless image_signature_matches?(bytes, content_type)

      final_key ||= self.final_key(content_type: content_type, event_id: event_id, organization_id: organization_id)
      s3_client.copy_object(bucket: bucket_name, key: final_key,
        copy_source: "#{bucket_name}/#{key}", copy_source_if_match: object.etag,
        metadata_directive: "REPLACE", content_type: content_type,
        cache_control: "public, max-age=31536000, immutable")
      { key: final_key, public_url: public_url(final_key) }
    rescue Seahorse::Client::NetworkingError => error
      Rails.logger.warn("Image upload verification interrupted (#{error.class})")
      raise UploadUnavailable, "Image verification was interrupted. Please retry the upload completion."
    rescue Aws::S3::Errors::ServiceError => error
      Rails.logger.warn("Image upload verification failed (#{error.class})")
      raise UploadError, "The image could not be verified. Please upload it again."
    end

    def final_key(content_type:, event_id: nil, organization_id: nil)
      build_key("image.#{CONTENT_TYPES.fetch(content_type)}", event_id: event_id, organization_id: organization_id)
    end

    def delete_pending_upload(key)
      return unless key.start_with?("pending/")

      s3_client.delete_object(bucket: bucket_name, key: key)
    rescue Aws::S3::Errors::ServiceError, Seahorse::Client::NetworkingError => error
      Rails.logger.warn("Pending image cleanup deferred to bucket lifecycle (#{error.class})")
    end

    # Bounds S3 deletion timeouts to remaining lease time and optionally verifies
    # the configured bucket without changing the single-argument delete_upload!(key) signature.
    def with_deletion_context(timeout: 10.0, open_timeout: nil, read_timeout: nil, expected_bucket: UNSPECIFIED)
      previous = Thread.current[:s3_deletion_context]
      effective_timeout = [[timeout.to_f, 10.0].min, 0.2].max
      effective_open = if open_timeout
        [[open_timeout.to_f, [effective_timeout - 0.1, 0.1].max].min, 0.1].max
      else
        [effective_timeout * 0.25, 3.0].min
      end
      max_read = [effective_timeout - effective_open, 0.1].max
      effective_read = read_timeout ? [[read_timeout.to_f, max_read].min, 0.1].max : max_read
      ctx = {
        timeout: effective_timeout,
        open_timeout: effective_open,
        read_timeout: effective_read,
        outcome_code: nil
      }
      unless expected_bucket.equal?(UNSPECIFIED)
        ctx[:verify_bucket] = true
        ctx[:expected_bucket] = expected_bucket.to_s.strip.presence
      end
      Thread.current[:s3_deletion_context] = ctx
      yield ctx
    ensure
      Thread.current[:s3_deletion_context] = previous
    end

    # Only keys recorded by our upload flow may be removed by a privacy request.
    def delete_upload!(key)
      raise UploadError, "Image storage is not configured" unless configured?
      raise UploadError, "Invalid upload key" unless key.to_s.match?(%r{\A(?:pending|uploads)/(?:events|organizations)/\d+/[0-9a-f-]+\.(?:jpg|jpeg|png|webp)\z})

      ctx = Thread.current[:s3_deletion_context]
      if ctx && ctx[:verify_bucket]
        if ctx[:expected_bucket].blank? || bucket_name != ctx[:expected_bucket]
          ctx[:outcome_code] = "bucket_mismatch"
          raise BucketMismatchError, "Configured image storage bucket does not match the original upload bucket"
        end
      end

      client = if ctx && ctx[:open_timeout] && ctx[:read_timeout]
        Aws::S3::Client.new(
          region: ENV.fetch("AWS_REGION", "us-west-2"),
          credentials: Aws::Credentials.new(ENV["AWS_ACCESS_KEY_ID"], ENV["AWS_SECRET_ACCESS_KEY"], ENV["AWS_SESSION_TOKEN"]),
          http_open_timeout: ctx[:open_timeout],
          http_read_timeout: ctx[:read_timeout],
          retry_limit: 0
        )
      else
        s3_client
      end
      response = client.delete_object(bucket: bucket_name, key: key)
      # A versioned bucket answers an unversioned DELETE with a delete marker and keeps the object
      # versions. Report the object as still stored unless S3 lists no data version for the key,
      # for example after an operator purged the retained versions.
      if response.respond_to?(:delete_marker) && response.delete_marker &&
          !only_delete_markers_remain?(client, key, marker_version_id: response.version_id)
        ctx[:outcome_code] = "storage_error" if ctx
        raise VersionRetainedError, "Image storage kept prior object versions behind a delete marker"
      end
      ctx[:outcome_code] ||= "verified_deleted" if ctx
      nil
    rescue Aws::S3::Errors::NoSuchKey, Aws::S3::Errors::NotFound
      ctx[:outcome_code] = "verified_absent" if ctx
      nil
    end

    def delete_private_export!(key)
      raise UploadError, "Image storage is not configured" unless configured?
      raise UploadError, "Invalid export key" unless key.to_s.match?(%r{\Aprivate/sales-exports/[0-9a-zA-Z/_-]+\.(?:csv|xlsx)\z})

      Aws::S3::Client.new(region: ENV.fetch("AWS_REGION", "us-west-2"),
        credentials: Aws::Credentials.new(ENV["AWS_ACCESS_KEY_ID"], ENV["AWS_SECRET_ACCESS_KEY"], ENV["AWS_SESSION_TOKEN"]))
        .delete_object(bucket: bucket_name, key: key)
    end

    def generate_presigned_get(key)
      raise UploadError, "Image storage is not configured" unless configured?

      Aws::S3::Presigner.new(client: s3_client).presigned_url(:get_object,
        bucket: bucket_name, key: key, expires_in: 3600)
    end

    private

    # True only when S3 lists no data version of the exact key. Delete markers are then removed
    # best effort, since they hold no image data. Any listing failure (including AccessDenied when
    # the credentials lack ListBucketVersions) fails closed so the cleanup reference is kept.
    def only_delete_markers_remain?(client, key, marker_version_id:)
      listing = exact_key_versions(client, key)
      return false if listing.nil? || listing[:versions].any?

      (listing[:delete_markers] | [marker_version_id]).compact.each do |version_id|
        client.delete_object(bucket: bucket_name, key: key, version_id: version_id)
      rescue Aws::S3::Errors::ServiceError => error
        Rails.logger.warn("Delete marker cleanup skipped (#{error.class})")
      end

      relisted = exact_key_versions(client, key)
      !relisted.nil? && relisted[:versions].empty?
    rescue StandardError => error
      Rails.logger.warn("Object version check failed after delete marker (#{error.class})")
      false
    end

    # Returns nil when the listing does not finish within MAX_VERSION_LISTING_PAGES pages.
    def exact_key_versions(client, key)
      versions = []
      delete_markers = []
      params = { bucket: bucket_name, prefix: key }
      MAX_VERSION_LISTING_PAGES.times do
        page = client.list_object_versions(**params)
        versions.concat(Array(page.versions).select { |v| v.key == key }.map(&:version_id))
        delete_markers.concat(Array(page.delete_markers).select { |m| m.key == key }.map(&:version_id))
        return { versions: versions, delete_markers: delete_markers.compact.uniq } unless page.is_truncated

        params = params.merge(key_marker: page.next_key_marker, version_id_marker: page.next_version_id_marker)
      end
      nil
    end

    def validate_upload!(filename, content_type, byte_size)
      raise UploadError, "Choose an image file" if filename.blank?
      raise UploadError, "Choose a JPG, PNG, or WebP image" unless CONTENT_TYPES.key?(content_type)
      size = Integer(byte_size, exception: false)
      raise UploadError, "Image must be between 1 byte and 5 MB" unless size && size.between?(1, MAX_BYTES)
    end

    def image_signature_matches?(bytes, content_type)
      case content_type
      when "image/jpeg" then bytes.b.start_with?("\xFF\xD8\xFF".b)
      when "image/png" then bytes.b.start_with?("\x89PNG\r\n\x1A\n".b)
      when "image/webp" then bytes[0, 4] == "RIFF" && bytes[8, 4] == "WEBP"
      else false
      end
    end

    def s3_client
      @s3_client ||= Aws::S3::Client.new(region: ENV.fetch("AWS_REGION", "us-west-2"),
        credentials: Aws::Credentials.new(ENV["AWS_ACCESS_KEY_ID"], ENV["AWS_SECRET_ACCESS_KEY"], ENV["AWS_SESSION_TOKEN"]))
    end

    def s3_bucket
      @s3_bucket ||= Aws::S3::Resource.new(client: s3_client).bucket(bucket_name)
    end

    def bucket_name
      ENV.fetch("AWS_BUCKET")
    end

    def public_url(key)
      "https://#{bucket_name}.s3.#{ENV.fetch('AWS_REGION', 'us-west-2')}.amazonaws.com/#{key}"
    end

    def build_key(filename, event_id: nil, organization_id: nil, prefix: "uploads")
      extension = File.extname(filename.to_s).delete_prefix(".").downcase
      extension = "jpg" unless %w[jpg jpeg png webp].include?(extension)
      scope = event_id ? "events/#{event_id}" : "organizations/#{organization_id}"
      "#{prefix}/#{scope}/#{SecureRandom.uuid}.#{extension}"
    end
  end
end
