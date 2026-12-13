# frozen_string_literal: true

# Rate limiting configuration using Rack::Attack
# https://github.com/rack/rack-attack

class Rack::Attack
  # Parses a positive integer rate limit from ENV, falling back safely to default
  # when unset, blank, zero, negative, or non-numeric.
  def self.env_limit(key, default)
    raw = ENV[key]
    return default if raw.nil?

    value = Integer(raw.to_s.strip, 10, exception: false)
    value&.positive? ? value : default
  end

  # SQL profiles persist atomic counters in PostgreSQL; legacy profiles use Redis.
  if RuntimeConfiguration.solid_queue?
    require Rails.root.join("app/services/operations/postgres_throttle_store").to_s
    Rack::Attack.cache.store = Operations::PostgresThrottleStore.new
  elsif ENV["REDIS_URL"].present?
    Rack::Attack.cache.store = ActiveSupport::Cache::RedisCacheStore.new(url: ENV["REDIS_URL"])
  else
    Rails.logger.warn("[Rack::Attack] REDIS_URL not set — falling back to in-memory store (not suitable for multi-process)")
  end

  throttle("platform-subscription/ip", limit: env_limit("RACK_ATTACK_PLATFORM_SUBSCRIBE_PER_IP_1H", 30), period: 1.hour) do |req|
    req.ip if req.post? && req.path.match?(%r{\A/+api/+v1/+platform_subscriptions/*(?:\.[a-zA-Z0-9]+)?/*\z})
  end

  # ─── Safelist ─────────────────────────────────────────────────────────────
  safelist("boot-liveness") do |req|
    req.get? && req.path == "/up"
  end
  # Allow all requests from localhost in development
  safelist("allow-localhost") do |req|
    req.ip == "127.0.0.1" || req.ip == "::1" if Rails.env.development?
  end

  # Only verified existing accounts receive a separate venue-scanner budget.
  # Caller-supplied user/device IDs and forwarded identity headers are not proof.
  scanner_request = lambda do |req|
    path = req.path.to_s.downcase
    base = %r{\A/api/v1/organizer/events/[^/]+/}
    path.match?(base) && (
      (req.post? && path.match?(%r{(?:/scanner_devices/[^/]+/(?:scan|sync)|/admissions/override)(?:\.[a-z0-9]+)?/*\z})) ||
      (req.get? && path.match?(%r{/(?:scanner_devices/[^/]+/manifest|admissions(?:/search)?)(?:\.[a-z0-9]+)?/*\z}))
    )
  end
  scanner_user = lambda do |req|
    next unless scanner_request.call(req)
    next req.env["hafapass.scanner_rate_user"] if req.env.key?("hafapass.scanner_rate_user")

    token = req.get_header("HTTP_AUTHORIZATION").to_s.match(/\ABearer (\S+)\z/i)&.captures&.first
    payload = ClerkAuthenticator.verify(token) if token
    req.env["hafapass.scanner_rate_user"] = User.where(clerk_id: payload["sub"]).pick(:id) if payload&.dig("sub").present?
    req.env["hafapass.scanner_rate_user"] ||= nil
  end
  throttle("scanner/ip", limit: 2400, period: 1.minute) do |req|
    req.ip if scanner_request.call(req)
  end
  throttle("scanner/unverified-ip", limit: 60, period: 1.minute) do |req|
    req.ip if scanner_request.call(req) && !scanner_user.call(req)
  end
  throttle("scanner/user", limit: 180, period: 1.minute) do |req|
    scanner_user.call(req)
  end
  throttle("scanner-manifest/user", limit: 12, period: 1.minute) do |req|
    scanner_user.call(req) if req.get? && req.path.to_s.downcase.match?(%r{/scanner_devices/[^/]+/manifest(?:\.[a-z0-9]+)?/*\z})
  end

  # Volunteer scanner invite joins happen in bursts at briefings on shared venue
  # Wi-Fi / carrier CGNAT. Keep a tight per-user limit to prevent token guessing
  # while keeping the shared IP ceiling NAT-friendly.
  scanner_invite_join_request = lambda do |req|
    req.post? && Rack::Utils.unescape_path(req.path.to_s).downcase.match?(
      %r{\A/+api/+v1/+scanner_invites/+join(?:\.[^/]+)?/*\z}
    )
  end
  scanner_invite_join_user = lambda do |req|
    next unless scanner_invite_join_request.call(req)
    next req.env["hafapass.scanner_invite_join_user"] if req.env.key?("hafapass.scanner_invite_join_user")

    token = req.get_header("HTTP_AUTHORIZATION").to_s.match(/\ABearer (\S+)\z/i)&.captures&.first
    payload = ClerkAuthenticator.verify(token) if token
    req.env["hafapass.scanner_invite_join_user"] = payload&.dig("sub").presence
  end
  throttle("scanner-invite-join/ip",
    limit: proc { |_req| env_limit("RACK_ATTACK_SCANNER_INVITE_JOIN_PER_IP_10M", 120) },
    period: 10.minutes) do |req|
    req.ip if scanner_invite_join_request.call(req)
  end
  throttle("scanner-invite-join/user",
    limit: proc { |_req| env_limit("RACK_ATTACK_SCANNER_INVITE_JOIN_PER_USER_10M", 10) },
    period: 10.minutes) do |req|
    scanner_invite_join_user.call(req)
  end
  throttle("scanner-invite-join/unverified-ip",
    limit: proc { |_req| env_limit("RACK_ATTACK_SCANNER_INVITE_JOIN_UNVERIFIED_PER_IP_10M", 20) },
    period: 10.minutes) do |req|
    req.ip if scanner_invite_join_request.call(req) && !scanner_invite_join_user.call(req)
  end

  # Public sign-later waiver link lookup and signature submission (no account
  # required). Keep a CGNAT-safe IP ceiling (matching scanner invite joins at
  # 120/10 min) plus a tight per-token-digest limit (never storing raw tokens).
  waiver_signing_request = lambda do |req|
    req.post? && Rack::Utils.unescape_path(req.path.to_s).downcase.match?(
      %r{\A/+api/+v1/+waiver_signing_links/+(?:lookup|sign)(?:\.[^/]+)?/*\z}
    )
  end
  waiver_signing_token_digest = lambda do |req|
    next unless waiver_signing_request.call(req)
    next req.env["hafapass.waiver_signing_token_digest"] if req.env.key?("hafapass.waiver_signing_token_digest")

    token = begin
      if req.media_type == "application/json"
        raw = req.body.read(16_385)
        req.body.rewind
        body = raw && raw.bytesize <= 16_384 ? JSON.parse(raw) : {}
        body.is_a?(Hash) ? body["token"].to_s.strip : ""
      else
        req.params["token"].to_s.strip
      end
    rescue JSON::ParserError, IOError, ActionController::BadRequest, Rack::QueryParser::ParserError
      ""
    end
    req.env["hafapass.waiver_signing_token_digest"] = token.present? ? Digest::SHA256.hexdigest(token) : nil
  end
  throttle("waiver-signing-link/ip",
    limit: proc { |_req| env_limit("RACK_ATTACK_WAIVER_SIGN_PER_IP_10M", 120) },
    period: 10.minutes) do |req|
    req.ip if waiver_signing_request.call(req)
  end
  throttle("waiver-signing-link/sign-ip",
    limit: proc { |_req| env_limit("RACK_ATTACK_WAIVER_SIGN_SUBMIT_PER_IP_10M", 120) },
    period: 10.minutes) do |req|
    req.ip if req.post? && Rack::Utils.unescape_path(req.path.to_s).downcase.match?(
      %r{\A/+api/+v1/+waiver_signing_links/+sign(?:\.[^/]+)?/*\z}
    )
  end
  throttle("waiver-signing-link/token",
    limit: proc { |_req| env_limit("RACK_ATTACK_WAIVER_SIGN_PER_TOKEN_10M", 20) },
    period: 10.minutes) do |req|
    waiver_signing_token_digest.call(req)
  end

  # ─── Partner Stats Lookup ─────────────────────────────────────────────────
  # Public partner stats lookup (no account required). Credential arrives in
  # JSON body, never in query params. Rate-limit by both IP and token digest.
  partner_stats_lookup_request = lambda do |req|
    req.post? && Rack::Utils.unescape_path(req.path.to_s).downcase.match?(
      %r{\A/+api/+v1/+partner_stats/+lookup(?:\.[^/]+)?/*\z}
    )
  end
  partner_stats_token_digest = lambda do |req|
    next unless partner_stats_lookup_request.call(req)
    next req.env["hafapass.partner_stats_token_digest"] if req.env.key?("hafapass.partner_stats_token_digest")

    credential = begin
      if req.media_type == "application/json"
        raw = req.body.read(16_385)
        req.body.rewind
        body = raw && raw.bytesize <= 16_384 ? JSON.parse(raw) : {}
        body.is_a?(Hash) ? body["credential"].to_s.strip : ""
      else
        ""
      end
    rescue JSON::ParserError, IOError, ActionController::BadRequest, Rack::QueryParser::ParserError
      ""
    end
    req.env["hafapass.partner_stats_token_digest"] = credential.present? ? Digest::SHA256.hexdigest(credential) : nil
  end
  throttle("partner-stats-lookup/ip",
    limit: proc { |_req| env_limit("RACK_ATTACK_PARTNER_STATS_PER_IP_10M", 60) },
    period: 10.minutes) do |req|
    req.ip if partner_stats_lookup_request.call(req)
  end
  throttle("partner-stats-lookup/token",
    limit: proc { |_req| env_limit("RACK_ATTACK_PARTNER_STATS_PER_TOKEN_10M", 20) },
    period: 10.minutes) do |req|
    partner_stats_token_digest.call(req)
  end

  # ─── Public Sponsor Claims ────────────────────────────────────────────────
  # Public sponsor claim lookup and submission (no account required). Tokens
  # arrive in JSON/form body, never in query params. Throttle both endpoints by
  # IP and by SHA-256 token digest ahead of controller / tombstone writes.
  sponsor_claim_lookup_request = lambda do |req|
    req.post? && Rack::Utils.unescape_path(req.path.to_s).b.downcase.match?(
      %r{\A/+api/+v1/+sponsor_claims/+lookup(?:\.[^/]+)?/*\z}
    )
  end
  sponsor_claim_submit_request = lambda do |req|
    req.post? && Rack::Utils.unescape_path(req.path.to_s).b.downcase.match?(
      %r{\A/+api/+v1/+sponsor_claims(?:\.[^/]+)?/*\z}
    )
  end
  sponsor_claim_token_digest = lambda do |req|
    next unless sponsor_claim_lookup_request.call(req) || sponsor_claim_submit_request.call(req)
    next req.env["hafapass.sponsor_claim_token_digest"] if req.env.key?("hafapass.sponsor_claim_token_digest")

    token = begin
      if req.media_type == "application/json" && req.body
        raw = req.body.read(1_048_577)
        body = raw && raw.bytesize <= 1_048_576 ? JSON.parse(raw) : {}
        raw_token = body.is_a?(Hash) ? body["token"] : nil
        raw_token.is_a?(String) ? raw_token.strip : ""
      else
        raw_token = req.params["token"]
        raw_token.is_a?(String) ? raw_token.strip : ""
      end
    rescue JSON::ParserError, IOError, ActionController::BadRequest, Rack::QueryParser::ParserError,
           Rack::QueryParser::ParameterTypeError, Rack::QueryParser::InvalidParameterError
      ""
    ensure
      req.body.rewind if req.media_type == "application/json" && req.body.respond_to?(:rewind)
    end
    req.env["hafapass.sponsor_claim_token_digest"] = token.present? ? Digest::SHA256.hexdigest(token) : nil
  end
  throttle("sponsor-claims-lookup/ip",
    limit: proc { |_req| env_limit("RACK_ATTACK_SPONSOR_CLAIM_LOOKUP_PER_IP_10M", 120) },
    period: 10.minutes) do |req|
    req.ip if sponsor_claim_lookup_request.call(req)
  end
  throttle("sponsor-claims-lookup/token",
    limit: proc { |_req| env_limit("RACK_ATTACK_SPONSOR_CLAIM_LOOKUP_PER_TOKEN_10M", 30) },
    period: 10.minutes) do |req|
    sponsor_claim_token_digest.call(req) if sponsor_claim_lookup_request.call(req)
  end
  throttle("sponsor-claims-submit/ip",
    limit: proc { |_req| env_limit("RACK_ATTACK_SPONSOR_CLAIM_SUBMIT_PER_IP_10M", 60) },
    period: 10.minutes) do |req|
    req.ip if sponsor_claim_submit_request.call(req)
  end
  throttle("sponsor-claims-submit/token",
    limit: proc { |_req| env_limit("RACK_ATTACK_SPONSOR_CLAIM_SUBMIT_PER_TOKEN_10M", 20) },
    period: 10.minutes) do |req|
    sponsor_claim_token_digest.call(req) if sponsor_claim_submit_request.call(req)
  end

  # ─── General Throttles ────────────────────────────────────────────────────

  throttle("box-office-card-status/user-order", limit: 6, period: 1.minute) do |req|
    next unless req.get? || req.head?

    order_id = Rack::Utils.unescape_path(req.path).b.downcase[
      %r{\A/+api/+v1/+organizer/+events/+[^/]+/+box_office_card_sales/+([^/.]+)(?:\.[^/]+)?/*\z}, 1
    ].to_i
    next unless order_id.positive? && req.GET["check_provider"] == "1"

    token = req.get_header("HTTP_AUTHORIZATION").to_s.match(/\ABearer (\S+)\z/i)&.captures&.first
    subject = ClerkAuthenticator.verify(token)&.dig("sub") if token
    "#{subject}:#{order_id}" if subject.present?
  end

  # Provider webhooks arrive from a small pool of provider addresses, and a
  # rejected delivery is retried later, so they never share the visitor budget.
  provider_webhook = lambda do |req|
    req.post? && req.path.to_s.downcase.match?(%r{\A/webhooks/(?:stripe|resend)(?:\.[a-z0-9]+)?/*\z})
  end
  # A buyer's ticket page is opened at the door by a whole crowd on one venue
  # Wi-Fi or carrier NAT address, so it is limited per ticket instead.
  # The credential is the path segment as Rails routes it: percent-decoded,
  # without trailing slashes or a ".format" suffix, so /tickets/X, /X/, /X//
  # and /X.json share one bucket. Display credentials are url-safe signed
  # tokens (base64url + "--" + hex digest) and never contain ".", and the
  # route's :credential segment stops at "." anyway.
  ticket_view_credential = lambda do |req|
    segment = req.path[%r{\A/api/v1/tickets/([^/]+)/*\z}, 1]
    segment && Rack::Utils.unescape_path(segment).split(".", 2).first.presence
  end
  ticket_view = lambda do |req|
    req.get? && ticket_view_credential.call(req).present?
  end

  # Match repeated slashes before Rails normalizes the path. Both throttles
  # and the generic IP budget exclusion use this same predicate.
  waiting_room_request = lambda do |req|
    (req.get? || req.head? || req.post?) &&
      Rack::Utils.unescape_path(req.path).b.downcase.match?(%r{\A/+api/+v1/+events/+[^/]+/+waiting_room(?:\.[a-z0-9]+)?/*\z})
  end

  throttle("checkout-waiting-room/join-ip", period: 10.minutes,
    limit: proc { |_req| env_limit("RACK_ATTACK_WAITING_ROOM_JOINS_PER_IP_10M", 3_000) }) do |req|
    req.ip if req.post? && waiting_room_request.call(req)
  end

  # Up to 32,000 requests/minute per shared address for a busy venue. Split
  # the counter into 16 buckets so one NAT does not contend on one SQL row.
  throttle("checkout-waiting-room/ip-bucket", limit: 2_000, period: 1.minute) do |req|
    if !req.post? && waiting_room_request.call(req)
      bucket = req.get_header("HTTP_X_WAITING_ROOM_ID").to_s[/\A[0-9a-f](?=[0-9a-f]{63}\z)/] || "invalid"
      "#{req.ip}:#{bucket}"
    end
  end

  # Throttle all requests by IP (CGNAT-safe default: 3000 requests per 5 minutes;
  # tunable via RACK_ATTACK_REQ_PER_IP_5M). Wallet devices and the email provider's
  # PDF fetches share venue/carrier NAT or a small provider IP pool, so they have
  # their own limits below.
  throttle("req/ip", limit: proc { |_req| env_limit("RACK_ATTACK_REQ_PER_IP_5M", 3000) }, period: 5.minutes) do |req|
    req.ip unless req.path.start_with?("/assets", "/api/v1/wallet/apple/", "/api/v1/ticket_email_attachments/") ||
      provider_webhook.call(req) || ticket_view.call(req) || scanner_user.call(req) || waiting_room_request.call(req)
  end

  throttle("webhooks/ip", limit: 600, period: 1.minute) do |req|
    req.ip if provider_webhook.call(req)
  end

  # The morning brief reads this once a day. The limit exists to stop token
  # guessing, so it counts every request, valid or not.
  throttle("ops-summary/ip", limit: 10, period: 1.minute) do |req|
    req.ip if (req.get? || req.head?) && req.path.to_s.downcase.match?(%r{\A/api/v1/ops/summary(?:\.[a-z0-9]+)?/*\z})
  end

  throttle("ticket-view/credential", limit: 60, period: 1.minute) do |req|
    Digest::SHA256.hexdigest(ticket_view_credential.call(req)) if ticket_view.call(req)
  end

  throttle("ticket-view/ip", limit: 600, period: 1.minute) do |req|
    req.ip if ticket_view.call(req)
  end

  # Record once per process which header supplied req.ip (never the address
  # itself), so production confirms the IP throttles key on the visitor.
  track("client-ip-source") do |req|
    Operations::ClientIpSource.log_once(req)
    false
  end

  # ─── Authentication Throttles ─────────────────────────────────────────────

  # Throttle user sync/auth endpoints (CGNAT-safe default: 120 per minute;
  # tunable via RACK_ATTACK_USERS_SYNC_PER_IP_1M)
  throttle("users/ip", limit: proc { |_req| env_limit("RACK_ATTACK_USERS_SYNC_PER_IP_1M", 120) }, period: 1.minute) do |req|
    req.ip if req.path == "/api/v1/users/sync" && req.post?
  end

  throttle("sales-exports/ip", limit: 20, period: 1.hour) do |req|
    req.ip if (req.post? && req.path.to_s.downcase.match?(%r{\A/api/v1/organizer/events/[^/]+/sales_exports(?:\.[a-z0-9]+)?/*\z})) ||
      (req.get? && req.path.to_s.downcase.match?(%r{\A/api/v1/organizer/events/[^/]+/crm/export(?:\.[a-z0-9]+)?/*\z}))
  end
  throttle("door-lists/ip", limit: 60, period: 1.hour) do |req|
    req.ip if req.get? && req.path.to_s.downcase.match?(%r{\A/api/v1/organizer/events/[^/]+/(?:sales_exports/door_list|admissions/door_list)(?:\.[a-z0-9]+)?/*\z})
  end

  # Full-TIN actions have a separate, tighter budget. Resolve a verified
  # Clerk subject before using an admin ID; unverified requests only consume
  # the IP budget and never create a user during rate-limit evaluation.
  sensitive_tax_request = lambda do |req|
    # Rails also routes a trailing slash and a format suffix (".json", ".csv")
    # to these actions, so match every accepted form.
    path = req.path.to_s.downcase
    req.post? && (path.match?(%r{\A/api/v1/admin/tax_reports/preparation_export(?:\.[a-z0-9]+)?/*\z}) ||
      path.match?(%r{\A/api/v1/admin/(?:tin_matching/export|annual_tax_reports/export)(?:\.[a-z0-9]+)?/*\z}))
  end
  throttle("tax-sensitive/ip", limit: 10, period: 1.hour) do |req|
    req.ip if sensitive_tax_request.call(req)
  end
  throttle("tax-sensitive/admin", limit: 10, period: 1.hour) do |req|
    next unless sensitive_tax_request.call(req)

    token = req.get_header("HTTP_AUTHORIZATION").to_s.match(/\ABearer (\S+)\z/i)&.captures&.first
    payload = ClerkAuthenticator.verify(token) if token
    User.where(clerk_id: payload["sub"], role: User.roles[:admin]).pick(:id) if payload&.dig("sub")
  end

  # ─── Order Creation Throttles ─────────────────────────────────────────────

  # Throttle order creation by IP (CGNAT-safe default: 200 orders per minute;
  # tunable via RACK_ATTACK_ORDERS_PER_IP_1M). Checkout itself caps live holds
  # and free tickets per IP digest and allows one live unpaid order per buyer,
  # so this ceiling can stay above carrier-NAT and venue Wi-Fi peaks while
  # orders/email stays strictly at 5/min.
  throttle("orders/ip", limit: proc { |_req| env_limit("RACK_ATTACK_ORDERS_PER_IP_1M", 200) }, period: 1.minute) do |req|
    req.ip if req.path == "/api/v1/orders" && req.post?
  end

  # Throttle order creation by email (5 orders per minute per email)
  throttle("orders/email", limit: 5, period: 1.minute) do |req|
    if req.path == "/api/v1/orders" && req.post?
      # Extract email from request body
      begin
        raw = req.body.read
        req.body.rewind
        body = JSON.parse(raw)
        email = body["buyer_email"] if body.is_a?(Hash)
        email.strip.downcase.presence if email.is_a?(String)
      rescue JSON::ParserError, IOError
        nil
      end
    end
  end

  # Recovery is intentionally enumeration-safe, but still expensive because it may queue email.
  # Key on IP + normalized email under a generous NAT/venue-Wi-Fi IP ceiling so a queue of
  # buyers behind shared Wi-Fi or Guam carrier NAT isn't blocked, while keeping a tight
  # per-email ceiling so one inbox cannot be spammed across IPs.
  order_recovery_request = lambda do |req|
    OrderRecoveryBodyLimit.match?(req)
  end
  order_recovery_email = lambda do |req|
    next unless order_recovery_request.call(req)

    OrderRecoveryParams.email(req)
  end

  throttle("order-recovery/ip", limit: proc { |_req| env_limit("RACK_ATTACK_ORDER_RECOVERY_PER_IP_10M", 120) }, period: 10.minutes) do |req|
    req.ip if order_recovery_request.call(req)
  end

  throttle("order-recovery/ip-email", limit: 5, period: 10.minutes) do |req|
    email = order_recovery_email.call(req)
    "#{req.ip}:#{email}" if email
  end

  throttle("order-recovery/email", limit: 3, period: 10.minutes) do |req|
    order_recovery_email.call(req)
  end

  guest_privacy_create = lambda do |req|
    req.post? && req.path.match?(%r{\A/api/v1/guest_privacy_requests(?:\.[a-z0-9]+)?/*\z})
  end
  throttle("guest-privacy-challenge/ip", limit: 5, period: 15.minutes) do |req|
    req.ip if guest_privacy_create.call(req)
  end
  throttle("guest-privacy-challenge/email-order", limit: 3, period: 15.minutes) do |req|
    next unless guest_privacy_create.call(req)

    begin
      body = if req.media_type == "application/json"
        raw = req.body.read(16_385)
        req.body.rewind
        raw.bytesize <= 16_384 ? JSON.parse(raw) : {}
      else
        req.params
      end
      order_id = body.is_a?(Hash) ? body["order_id"].to_s : ""
      email = Order.where(id: order_id).pick(:buyer_email).to_s.strip.downcase
      Digest::SHA256.hexdigest("#{order_id}/#{email}") if order_id.present? && email.present?
    rescue JSON::ParserError, IOError, ActionController::BadRequest, Rack::QueryParser::ParserError
      nil
    end
  end

  throttle("order-resend/ip", limit: 10, period: 10.minutes) do |req|
    req.ip if req.path.match?(%r{\A/api/v1/orders/\d+/resend\z}) && req.post?
  end

  # Requesting organizer verification emails every admin.
  throttle("organizer-verification/ip", limit: 5, period: 1.hour) do |req|
    req.ip if req.post? && req.path == "/api/v1/organizer_profile/submit_verification"
  end

  throttle("payment-resume/ip", limit: proc { |_req| env_limit("RACK_ATTACK_PAYMENT_RESUME_PER_IP_1M", 120) }, period: 1.minute) do |req|
    req.ip if req.path.match?(%r{\A/api/v1/orders/\d+/payment_resume\z}) && req.post?
  end

  # ─── Wallet Throttles ─────────────────────────────────────────────────────

  # Apple Wallet devices poll and register for pass updates. One event edit
  # pushes every device at a venue, often behind one shared Wi-Fi or carrier
  # NAT address, so limits are per device and per pass with a high IP ceiling.
  APPLE_WALLET_PREFIX = "/api/v1/wallet/apple/v1/"
  throttle("apple-wallet/device", limit: 30, period: 1.minute) do |req|
    req.path[%r{\A#{APPLE_WALLET_PREFIX}devices/([^/]+)/}, 1] if req.path.start_with?(APPLE_WALLET_PREFIX)
  end

  throttle("apple-wallet/pass", limit: 60, period: 1.minute) do |req|
    req.path[%r{\A#{APPLE_WALLET_PREFIX}(?:passes/[^/]+|devices/[^/]+/registrations/[^/]+)/([^/]+)\z}, 1] if
      req.path.start_with?(APPLE_WALLET_PREFIX)
  end

  throttle("apple-wallet/ip", limit: 1200, period: 1.minute) do |req|
    req.ip if req.path.start_with?("/api/v1/wallet/apple/")
  end

  # The email provider fetches ticket PDFs from a small pool of addresses, so
  # each signed link is limited on its own under a high IP ceiling.
  throttle("ticket-email-attachment/token", limit: 10, period: 10.minutes) do |req|
    Digest::SHA256.hexdigest(req.path) if req.path.start_with?("/api/v1/ticket_email_attachments/") && (req.get? || req.head?)
  end

  throttle("ticket-email-attachment/ip", limit: 1200, period: 1.minute) do |req|
    req.ip if req.path.start_with?("/api/v1/ticket_email_attachments/") && (req.get? || req.head?)
  end

  # ─── Promo Code Validation Throttles ──────────────────────────────────────

  # Throttle promo code validation (30 per minute per IP)
  throttle("promo/ip", limit: 30, period: 1.minute) do |req|
    req.ip if req.post? &&
      Rack::Utils.unescape_path(req.path).b.downcase.match?(%r{\A/+api/+v1/+promo_codes/+validate(?:\.[a-z0-9]+)?/*\z})
  end

  # An event page or seat map opened with ?code= reveals hidden ticket types
  # for a valid access code. A shared presale link is opened by many buyers
  # behind one Guam carrier address at once, so the default is CGNAT-safe
  # (300/min, RACK_ATTACK_EVENT_CODE_PER_IP_1M); generated codes are too long
  # to guess at that rate. Matches repeated slashes before Rails normalizes
  # the path.
  EVENT_CODE_PATH = %r{\A/+api/+v1/+events/+[^/]+(?:/+seating)?(?:\.[a-z0-9]+)?/*\z}
  throttle("event-code/ip", limit: proc { |_req| env_limit("RACK_ATTACK_EVENT_CODE_PER_IP_1M", 300) }, period: 1.minute) do |req|
    req.ip if (req.get? || req.head?) && req.GET.key?("code") &&
      Rack::Utils.unescape_path(req.path).b.downcase.match?(EVENT_CODE_PATH)
  rescue Rack::QueryParser::ParameterTypeError, Rack::QueryParser::InvalidParameterError
    nil
  end
  CODE_THROTTLES = %w[promo/ip event-code/ip].freeze
  CODE_RATE_LIMITED = "code_rate_limited"

  # ─── Upload Presign Throttles ─────────────────────────────────────────────

  # Throttle presign requests (20 per minute per IP)
  throttle("uploads/ip", limit: 20, period: 1.minute) do |req|
    req.ip if req.path.start_with?("/api/v1/uploads/presign") && req.post?
  end

  # Server-side map location parsing may resolve outbound short-link redirects.
  # Limit per verified user and per IP to protect Puma threads and egress IP reputation.
  map_location_parse_request = lambda do |req|
    req.post? && Rack::Utils.unescape_path(req.path.to_s).b.downcase.match?(
      %r{\A/+api/+v1/+map_locations/+parse(?:\.[^/]+)?/*\z}
    )
  end
  map_location_parse_user = lambda do |req|
    next unless map_location_parse_request.call(req)
    next req.env["hafapass.map_location_parse_user"] if req.env.key?("hafapass.map_location_parse_user")

    token = req.get_header("HTTP_AUTHORIZATION").to_s.match(/\ABearer (\S+)\z/i)&.captures&.first
    payload = ClerkAuthenticator.verify(token) if token
    req.env["hafapass.map_location_parse_user"] = payload&.dig("sub").presence
  end
  throttle("map-locations-parse/user-1m",
    limit: proc { |_req| env_limit("RACK_ATTACK_MAP_LOCATIONS_PARSE_PER_USER_1M", 10) },
    period: 1.minute) do |req|
    map_location_parse_user.call(req)
  end
  throttle("map-locations-parse/user-1h",
    limit: proc { |_req| env_limit("RACK_ATTACK_MAP_LOCATIONS_PARSE_PER_USER_1H", 60) },
    period: 1.hour) do |req|
    map_location_parse_user.call(req)
  end
  throttle("map-locations-parse/ip-1m",
    limit: proc { |_req| env_limit("RACK_ATTACK_MAP_LOCATIONS_PARSE_PER_IP_1M", 20) },
    period: 1.minute) do |req|
    req.ip if map_location_parse_request.call(req)
  end
  throttle("map-locations-parse/ip-1h",
    limit: proc { |_req| env_limit("RACK_ATTACK_MAP_LOCATIONS_PARSE_PER_IP_1H", 120) },
    period: 1.hour) do |req|
    req.ip if map_location_parse_request.call(req)
  end

  # Public static venue map preview images are cached durably per venue coordinate,
  # but cold misses contact Geoapify. Keep a CGNAT-safe per-IP budget across path variants.
  event_map_preview_request = lambda do |req|
    (req.get? || req.head?) && Rack::Utils.unescape_path(req.path.to_s).b.downcase.match?(
      %r{\A/+api/+v1/+events/+[^/]+/+map_preview(?:\.[^/]+)?/*\z}
    )
  end
  throttle("event-map-preview/ip-1m",
    limit: proc { |_req| env_limit("RACK_ATTACK_MAP_PREVIEW_PER_IP_1M", 120) },
    period: 1.minute) do |req|
    req.ip if event_map_preview_request.call(req)
  end
  throttle("event-map-preview/ip-1h",
    limit: proc { |_req| env_limit("RACK_ATTACK_MAP_PREVIEW_PER_IP_1H", 1200) },
    period: 1.hour) do |req|
    req.ip if event_map_preview_request.call(req)
  end

  # Funnel telemetry is intentionally anonymous but still write-heavy
  # (CGNAT-safe default: 600/min; tunable via RACK_ATTACK_MARKETPLACE_FUNNEL_PER_IP_1M).
  throttle("marketplace-funnel/ip", limit: proc { |_req| env_limit("RACK_ATTACK_MARKETPLACE_FUNNEL_PER_IP_1M", 600) }, period: 1.minute) do |req|
    req.ip if req.path == "/api/v1/marketplace_funnel_events" && req.post?
  end

  throttle("marketplace-landing/ip", limit: proc { |_req| env_limit("RACK_ATTACK_MARKETPLACE_LANDING_PER_IP_1M", 600) }, period: 1.minute) do |req|
    marketplace_landing =
      (req.get? && req.path.start_with?("/api/v1/distribution_links/", "/api/v1/event_referrals/")) ||
      (req.post? && Rack::Utils.unescape_path(req.path.to_s).b.downcase.match?(%r{\A/+api/+v1/+partner_landings(?:\.[a-z0-9]+)?/*\z}))
    req.ip if marketplace_landing
  end

  # Seat holds lock scarce, named inventory before checkout.
  throttle("seat-holds/ip", limit: 20, period: 1.minute) do |req|
    seat_hold_path = req.path.match?(%r{\A/api/v1/events/[^/]+/seat_holds\z})
    req.ip if seat_hold_path && req.post?
  end

  # ─── Blocklist ────────────────────────────────────────────────────────────

  # Block requests from known bad IPs (configured via environment)
  blocklist("block-bad-ips") do |req|
    blocked_ips = ENV.fetch("BLOCKED_IPS", "").split(",").map(&:strip)
    blocked_ips.include?(req.ip)
  end

  # ─── Throttle Response ────────────────────────────────────────────────────

  # Customize throttled response
  self.throttled_responder = lambda do |req|
    match_data = req.env["rack.attack.match_data"]
    now = match_data[:epoch_time]

    headers = {
      "Content-Type" => "application/json",
      "Retry-After" => (match_data[:period] - (now % match_data[:period])).to_s
    }

    matched = req.env["rack.attack.matched"].to_s
    body = {
      error: matched.start_with?("tax-sensitive/") ?
        "Too many full-TIN requests. Please try again later." : "Rate limit exceeded",
      retry_after: headers["Retry-After"].to_i
    }
    if CODE_THROTTLES.include?(matched)
      body[:code] = CODE_RATE_LIMITED
      body[:error] = "Too many code attempts. Wait a minute and try again."
    end
    if matched.start_with?("checkout-waiting-room/")
      code = CheckoutWaitingRooms::Queue::NETWORK_LIMIT_CODE
      Rails.logger.warn({ event: code, limit: matched }.to_json)
      body[:code] = code
    end

    [429, headers, [body.to_json]]
  end
end

# Log throttled requests
ActiveSupport::Notifications.subscribe("throttle.rack_attack") do |_name, _start, _finish, _id, payload|
  req = payload[:request]
  Rails.logger.warn(
    "[Rack::Attack] Throttled #{req.ip} on #{req.path} - #{payload[:match_type]}: #{payload[:match_key]}"
  )
end
