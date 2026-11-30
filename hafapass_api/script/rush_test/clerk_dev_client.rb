# frozen_string_literal: true

require "json"
require "net/http"
require "securerandom"
require "uri"

module RushTest
  # Minimal Clerk Backend API client for load-test scanner staff on a Clerk
  # development instance only. Refuses any live key (sk_live_ / pk_live_) before
  # opening a network connection and refuses to delete any user that does not
  # carry the synthetic load-scanner email and public_metadata marker.
  class ClerkDevClient
    class RefusedError < StandardError; end
    class ApiError < StandardError; end

    DEFAULT_API_BASE = "https://api.clerk.com/v1"
    # Clerk's documented test-mode subaddress on RFC 2606 example.com (Clerk rejects .invalid TLDs).
    SYNTHETIC_EMAIL_RE = /\Aload-scanner-[a-z0-9_-]+\+clerk_test@example\.com\z/i

    def initialize(secret_key:, publishable_key: nil, api_base: DEFAULT_API_BASE, http_requester: nil)
      validate_keys!(secret_key, publishable_key)
      @secret_key = secret_key.to_s.strip
      @api_base = api_base.to_s.delete_suffix("/")
      @http_requester = http_requester
    end

    def create_user(email:, first_name:, last_name:, run_tag:)
      unless email.to_s.match?(SYNTHETIC_EMAIL_RE)
        raise RefusedError, "Refusing to create Clerk user with non-synthetic email #{email.inspect}"
      end

      payload = {
        email_address: [email],
        first_name: first_name,
        last_name: last_name,
        skip_password_requirement: true,
        public_metadata: {
          hafapass_rush_test: true,
          rush_run_tag: run_tag.to_s
        }
      }

      status, body = request(:post, "/users", payload)
      if status == 422 && password_required_error?(body)
        fallback = payload.except(:skip_password_requirement).merge(
          password: "RushTest!#{SecureRandom.hex(16)}",
          skip_password_checks: true
        )
        status, body = request(:post, "/users", fallback)
      end

      ensure_ok!("POST /users", status, body)
      body
    end

    def create_session(user_id:)
      raise ArgumentError, "user_id is required" if user_id.to_s.strip.empty?

      status, body = request(:post, "/sessions", { user_id: user_id.to_s.strip })
      ensure_ok!("POST /sessions", status, body)
      body
    end

    def mint_session_token(session_id:)
      raise ArgumentError, "session_id is required" if session_id.to_s.strip.empty?

      status, body = request(:post, "/sessions/#{URI.encode_uri_component(session_id.to_s.strip)}/tokens", {})
      ensure_ok!("POST /sessions/:id/tokens", status, body)
      jwt = body["jwt"].to_s
      raise ApiError, "Clerk session token response did not include a jwt" if jwt.empty?

      jwt
    end

    def get_user(user_id:)
      raise ArgumentError, "user_id is required" if user_id.to_s.strip.empty?

      status, body = request(:get, "/users/#{URI.encode_uri_component(user_id.to_s.strip)}")
      return nil if status == 404

      ensure_ok!("GET /users/:id", status, body)
      body
    end

    def delete_test_user(user_id:)
      user = get_user(user_id: user_id)
      return { user_id: user_id, deleted: false, reason: "not_found" } if user.nil?

      unless synthetic_test_user?(user)
        raise RefusedError, "Refusing to delete Clerk user #{user_id}: missing load-scanner synthetic marker"
      end

      status, body = request(:delete, "/users/#{URI.encode_uri_component(user_id.to_s.strip)}")
      return { user_id: user_id, deleted: false, reason: "not_found" } if status == 404

      ensure_ok!("DELETE /users/:id", status, body)
      { user_id: user_id, deleted: true }
    end

    private

    def validate_keys!(secret_key, publishable_key)
      sk = secret_key.to_s.strip
      raise RefusedError, "CLERK_SECRET_KEY is required" if sk.empty?
      raise RefusedError, "Refusing live Clerk secret key (sk_live_)" if sk.start_with?("sk_live_")
      unless sk.match?(/\Ask_test_[A-Za-z0-9]+\z/)
        raise RefusedError, "CLERK_SECRET_KEY must be a Clerk development secret key (sk_test_...)"
      end

      pk = publishable_key.to_s.strip
      raise RefusedError, "Refusing live Clerk publishable key (pk_live_)" if pk.start_with?("pk_live_")
    end

    def synthetic_test_user?(user)
      metadata = user["public_metadata"]
      marked = metadata.is_a?(Hash) && metadata["hafapass_rush_test"] == true
      emails = Array(user["email_addresses"]).map { |entry| entry.is_a?(Hash) ? entry["email_address"].to_s : "" }
      marked && emails.any? { |address| address.match?(SYNTHETIC_EMAIL_RE) }
    end

    def password_required_error?(body)
      errors = body.is_a?(Hash) ? Array(body["errors"]) : []
      text = errors.map { |entry| "#{entry['code']} #{entry['message']} #{entry['long_message']}" }.join(" ")
      text.match?(/password/i)
    end

    def ensure_ok!(label, status, body)
      return if (200..299).cover?(status)

      detail = if body.is_a?(Hash) && body["errors"].is_a?(Array)
        body["errors"].map { |err| err["long_message"] || err["message"] || err["code"] }.compact.join("; ")
      elsif body.is_a?(Hash)
        body["message"] || body["error"] || body.to_json
      else
        body.to_s
      end
      raise ApiError, "Clerk #{label} failed with HTTP #{status}: #{detail.to_s[0, 300]}"
    end

    def request(method, path, payload = nil)
      uri = URI.parse("#{@api_base}#{path}")
      headers = {
        "Authorization" => "Bearer #{@secret_key}",
        "Accept" => "application/json"
      }
      body_str = nil
      if payload
        headers["Content-Type"] = "application/json"
        body_str = JSON.generate(payload)
      end

      status, raw = if @http_requester
        @http_requester.call(method: method, uri: uri, headers: headers, body: body_str)
      else
        perform_net_http(method, uri, headers, body_str)
      end

      parsed = raw.to_s.empty? ? {} : JSON.parse(raw)
      [status.to_i, parsed]
    rescue JSON::ParserError
      [status.to_i, { "raw" => raw.to_s[0, 300] }]
    end

    def perform_net_http(method, uri, headers, body_str)
      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = uri.scheme == "https"
      http.open_timeout = 10
      http.read_timeout = 15

      req_class = case method
      when :get then Net::HTTP::Get
      when :post then Net::HTTP::Post
      when :delete then Net::HTTP::Delete
      else raise ArgumentError, "Unsupported HTTP method: #{method}"
      end

      req = req_class.new(uri.request_uri, headers)
      req.body = body_str if body_str
      res = http.request(req)
      [res.code.to_i, res.body.to_s]
    end
  end
end
