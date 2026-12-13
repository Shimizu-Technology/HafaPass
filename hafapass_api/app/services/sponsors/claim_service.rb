# frozen_string_literal: true

module Sponsors
  class ClaimService
    MAX_RECIPIENTS = 25
    MAX_LINES_PER_RECIPIENT = 20
    MAX_TICKETS_PER_LINE = 10
    MAX_KEY_BYTES = 255
    MAX_CLAIM_AGE_SCOPE_ENTRIES =
      MAX_RECIPIENTS * MAX_LINES_PER_RECIPIENT * AgeRestrictions::Acknowledgement::MAX_SCOPE_ENTRIES
    CONTROL_CHARACTERS = /[[:cntrl:]]/
    SPONSOR_CLAIM_SOURCE = "sponsor_claim"

    LookupResult = Data.define(:package, :lines, :deadline, :caps, :age_requirements, :waiver_requirements, :pending_attempt)
    ClaimResult = Data.define(:blind_receipt, :replayed)

    class ClaimConflict < StandardError; end
    class ClaimInProgress < StandardError; end
    class NotIssuedInvalid < PackageManager::Invalid
      attr_reader :code

      def initialize(message = nil, code: nil)
        @code = code
        super(message)
      end

      def attempt_not_issued?
        true
      end
    end

    class << self
      def lookup(raw_token, idempotency_key: nil)
        link = SponsorClaimLink.find_by_token(raw_token)
        raise PackageManager::Invalid, "This claim link is not valid." unless link
        raise PackageManager::Invalid, "This claim link has expired." if link.expired?
        raise PackageManager::Invalid, "This claim link has been revoked." unless link.active?

        package = link.sponsor_package
        raise PackageManager::Invalid, "This package is not accepting claims." unless package.open?
        raise PackageManager::Invalid, "The claim deadline has passed." if package.cutoff?

        unless policy_enabled?(package.organization_id)
          raise PackageManager::Invalid, "Public claims are not available for this organization."
        end

        pending_attempt = resolve_pending_attempt(package, link, idempotency_key)
        build_lookup_result(package, pending_attempt: pending_attempt)
      end

      def claim_key_digest_for(package, idempotency_key)
        OpenSSL::HMAC.hexdigest("SHA256", claim_secret,
          "sponsor-claim-attempt/#{package.id}/#{idempotency_key}")
      end

      def claim_secret
        Rails.application.key_generator.generate_key("sponsor-claim-issuance", 32)
      end

      def claim(raw_token:, idempotency_key:, recipients:, lines:, age_acknowledgement: nil)
        new(raw_token: raw_token, idempotency_key: idempotency_key,
          recipients: recipients, lines: lines, age_acknowledgement: age_acknowledgement).call
      end

      def policy_enabled?(organization_id)
        return false unless LaunchCapabilities.enabled?(:sponsor_public_claims, organization_id: organization_id)
        return false if (Rails.env.production? || Rails.env.staging?) && !EncryptionConfiguration.encrypted_delivery_writes_enabled?

        true
      end

      def delivery_eligible?(order)
        return false unless order.source == SPONSOR_CLAIM_SOURCE
        return false unless order.sponsor_claim_id

        claim = SponsorClaim.find_by(id: order.sponsor_claim_id)
        return false unless claim

        link = claim.sponsor_claim_link
        return false unless link&.active?

        package = claim.sponsor_package
        return false unless policy_enabled?(package.organization_id)

        true
      end

      def recheck_credential!(link, package)
        raise PackageManager::Invalid, "This claim link has expired." if link.expired?
        raise PackageManager::Invalid, "This claim link has been revoked." unless link.active?
        raise PackageManager::Invalid, "This package is not accepting claims." unless package.open?
        raise PackageManager::Invalid, "The claim deadline has passed." if package.cutoff?

        unless policy_enabled?(package.organization_id)
          raise PackageManager::Invalid, "Public claims are not available for this organization."
        end
      end

      private

      def resolve_pending_attempt(package, link, raw_key)
        key = raw_key.to_s
        return nil if key.blank?
        return { "status" => "unknown" } if key.bytesize > MAX_KEY_BYTES

        key_digest = claim_key_digest_for(package, key)
        claim = SponsorClaim.find_by(sponsor_package_id: package.id, claim_key_digest: key_digest)

        if claim.nil?
          begin
            return insert_unseen_tombstone(package, link, key_digest)
          rescue ActiveRecord::RecordNotUnique
            claim = SponsorClaim.find_by!(sponsor_package_id: package.id, claim_key_digest: key_digest)
          end
        end

        resolve_existing_pending_attempt(claim, package, link)
      end

      def insert_unseen_tombstone(package, link, key_digest)
        Passes::Locking.with_lock_retry do
          SponsorPackage.transaction(requires_new: true) do
            package.organization.lock!("FOR KEY SHARE")
            locked_package = SponsorPackage.lock("FOR KEY SHARE").find(package.id)
            locked_link = SponsorClaimLink.lock("FOR SHARE").find(link.id)

            recheck_credential!(locked_link, locked_package)

            SponsorClaim.create!(
              sponsor_package: locked_package,
              sponsor_claim_link: locked_link,
              claim_key_digest: key_digest,
              request_digest: Digest::SHA256.hexdigest("tombstone/#{locked_package.id}/#{key_digest}"),
              status: :rejected,
              recipient_count: 0
            )
            { "status" => "not_issued" }
          end
        end
      end

      def resolve_existing_pending_attempt(claim, package, link)
        Passes::Locking.with_lock_retry do
          SponsorPackage.transaction do
            locked_claim = SponsorClaim.lock.find_by(id: claim.id)
            return { "status" => "unknown" } unless locked_claim

            package.organization.lock!("FOR KEY SHARE")
            locked_package = SponsorPackage.lock("FOR KEY SHARE").find(package.id)
            locked_link = SponsorClaimLink.lock.find(link.id)

            recheck_credential!(locked_link, locked_package)

            if locked_claim.status_completed?
              return { "status" => "unknown" } unless locked_claim.sponsor_claim_link_id == locked_link.id

              { "status" => "completed", "receipt" => locked_claim.blind_receipt }
            elsif locked_claim.status_rejected?
              locked_claim.orders.none? ? { "status" => "not_issued" } : { "status" => "unknown" }
            else
              now = Time.current
              if locked_claim.orders.none? &&
                  (locked_claim.lease_owner_digest.blank? || locked_claim.lease_expired?(at: now))
                locked_claim.reject!
                { "status" => "not_issued" }
              elsif locked_claim.orders.any?
                { "status" => "unknown" }
              else
                { "status" => "processing" }
              end
            end
          end
        end
      end

      def build_lookup_result(package, pending_attempt: nil)
        lines_data = package.lines.includes(inventory_allocation: { ticket_type: :event }).map do |line|
          allocation = line.inventory_allocation
          tt = allocation.ticket_type
          at = Time.current
          available = allocation.remaining_quantity(at: at)
          next nil if available <= 0

          { allocation_id: allocation.id, ticket_type_id: tt.id, ticket_type_name: tt.name,
            event_id: tt.event_id, event_title: tt.event.title,
            event_starts_at: tt.event.starts_at&.iso8601,
            event_timezone: tt.event.timezone.presence || "Pacific/Guam",
            quantity_available: available, per_type_cap: line.per_type_cap }
        end.compact

        age_reqs = resolve_age_requirements(package)
        waiver_reqs = resolve_waiver_requirements(package)

        LookupResult.new(
          package: { id: package.id, name: package.name, sponsor_name: package.sponsor.name },
          lines: lines_data,
          deadline: package.claim_deadline_at.iso8601,
          caps: { per_claim: package.per_claim_cap },
          age_requirements: age_reqs,
          waiver_requirements: waiver_reqs,
          pending_attempt: pending_attempt
        )
      end

      def resolve_age_requirements(package)
        type_ids = package.lines.pluck(:ticket_type_id)
        types = TicketType.where(id: type_ids).includes(:event, :included_events).to_a
        types.flat_map do |ticket_type|
          event = ticket_type.event
          AgeRestrictions::Resolver.resolve_scope(event: event, ticket_types: [ticket_type])
        end.uniq { |entry| [entry["selling_ticket_type_id"], entry["admission_event_id"]] }
      end

      def resolve_waiver_requirements(package)
        type_ids = package.lines.pluck(:ticket_type_id).uniq
        ticket_types = TicketType.where(id: type_ids)
          .includes(ticket_type_included_events: :included_event)
          .to_a

        covered_event_ids_by_type_id = ticket_types.each_with_object({}) do |ticket_type, map|
          covered = [ticket_type.event_id]
          if ticket_type.pass?
            eligible_nights = ticket_type.ticket_type_included_events
              .filter_map(&:included_event)
              .select(&:eligible_pass_night?)
            covered.concat(eligible_nights.map(&:id))
          end
          map[ticket_type.id] = covered.compact.uniq
        end

        event_ids = (package.selling_events.pluck(:id) + covered_event_ids_by_type_id.values.flatten).compact.uniq
        EventWaiver.published.where(event_id: event_ids, required: true).map do |waiver|
          applicable_ticket_type_ids = ticket_types.select do |ticket_type|
            covered_event_ids_by_type_id.fetch(ticket_type.id).include?(waiver.event_id) &&
              waiver.applies_to_ticket_type?(ticket_type.id)
          end.map(&:id).uniq.sort

          { event_id: waiver.event_id, waiver_id: waiver.id, title: waiver.title,
            ticket_type_ids: Array(waiver.ticket_type_ids),
            applicable_ticket_type_ids: applicable_ticket_type_ids }
        end
      end
    end

    def initialize(raw_token:, idempotency_key:, recipients:, lines:, age_acknowledgement: nil)
      @raw_token = raw_token
      @idempotency_key = idempotency_key.to_s
      @recipients_input = recipients
      @lines_input = lines
      @age_acknowledgement = normalize_age_acknowledgement(age_acknowledgement)
    end

    def call
      validate_inputs!

      link = SponsorClaimLink.find_by_token(@raw_token)
      raise PackageManager::Invalid, "This claim link is not valid." unless link

      package = link.sponsor_package
      self.class.recheck_credential!(link, package)

      entries = normalized_recipients
      line_requests = normalized_lines

      key_digest = claim_key_digest(package)
      request_digest = compute_request_digest(package, entries, line_requests)

      claim = find_or_create_claim!(package, link, key_digest, request_digest)

      if claim.status_completed?
        replay_under_lock!(claim, package, link)
        return ClaimResult.new(blind_receipt: @claim.blind_receipt, replayed: true)
      end

      if claim.status_rejected?
        reject_under_lock!(claim, package, link)
      end

      SiteSetting.instance
      issue!(claim, package, link, entries, line_requests, key_digest, request_digest)
    rescue NotIssuedInvalid => e
      if @claim&.status_rejected? && @claim.orders.none?
        raise
      elsif fence_as_rejected!(@claim)
        raise
      else
        release_or_reject_lease(@claim, reject: false)
        raise PackageManager::Invalid, e.message
      end
    rescue Commerce::OrderCreator::TransientCheckoutError
      release_or_reject_lease(@claim, reject: false)
      raise
    rescue Commerce::OrderCreator::AgeConfirmationRefreshRequired, Commerce::OrderCreator::CheckoutError => e
      if e.respond_to?(:retryable?) && e.retryable?
        release_or_reject_lease(@claim, reject: false)
        raise
      elsif fence_as_rejected!(@claim)
        raise
      else
        release_or_reject_lease(@claim, reject: false)
        raise PackageManager::Invalid, e.message
      end
    rescue PackageManager::Invalid, PackageManager::Forbidden
      release_or_reject_lease(@claim, reject: false)
      raise
    rescue ClaimConflict, ClaimInProgress
      raise
    rescue StandardError
      release_or_reject_lease(@claim, reject: false)
      raise
    end

    private

    def normalize_age_acknowledgement(input)
      return nil if input.nil? || input == ""
      return nil unless input.is_a?(Hash) && input.any?

      normalized = input.transform_keys(&:to_s)
      if normalized["scope"].is_a?(Array)
        normalized["scope"] = normalized["scope"].map { |s| s.is_a?(Hash) ? s.transform_keys(&:to_s) : s }
      end
      normalized
    end

    def validate_inputs!
      raise PackageManager::Invalid, "A claim key is required." if @idempotency_key.blank?
      raise PackageManager::Invalid, "The claim key is too long." if @idempotency_key.bytesize > MAX_KEY_BYTES
    end

    def claim_key_digest(package)
      self.class.claim_key_digest_for(package, @idempotency_key)
    end

    def order_key_digest(key_digest, ordinal, event_id)
      OpenSSL::HMAC.hexdigest("SHA256", claim_secret,
        "sponsor-claim-order/#{key_digest}/#{ordinal}/#{event_id}")
    end

    def claim_secret
      @claim_secret ||= self.class.claim_secret
    end

    def compute_request_digest(package, entries, line_requests)
      Digest::SHA256.hexdigest(
        JSON.generate(CheckoutAttempt.send(:canonical,
          { package_id: package.id, recipients: entries, lines: line_requests,
            age: @age_acknowledgement&.slice("confirmed", "scope") }))
      )
    end

    def find_or_create_claim!(package, link, key_digest, request_digest)
      owner_digest = Digest::SHA256.hexdigest(SecureRandom.hex(32))

      claim = SponsorClaim.find_by(sponsor_package_id: package.id, claim_key_digest: key_digest)
      if claim.nil?
        claim = begin
          create_claim_attempt!(package, link, key_digest, request_digest, owner_digest)
        rescue ActiveRecord::RecordNotUnique
          SponsorClaim.find_by!(sponsor_package_id: package.id, claim_key_digest: key_digest)
        end
      end
      @claim = claim

      unless claim.request_digest == request_digest
        raise ClaimConflict, "This claim key was used with different details. Use a new key."
      end

      return claim if claim.status_completed? || claim.status_rejected?

      claim.with_lock do
        return claim if claim.status_completed? || claim.status_rejected?

        unless claim.acquire_lease!(owner_digest)
          raise ClaimInProgress, "This claim is being processed. Please wait and retry."
        end
      end

      @lease_owner_digest = owner_digest
      claim
    end

    def create_claim_attempt!(package, link, key_digest, request_digest, owner_digest)
      Passes::Locking.with_lock_retry do
        SponsorPackage.transaction(requires_new: true) do
          package.organization.lock!("FOR KEY SHARE")
          locked_package = SponsorPackage.lock("FOR KEY SHARE").find(package.id)
          locked_link = SponsorClaimLink.lock("FOR SHARE").find(link.id)

          self.class.recheck_credential!(locked_link, locked_package)

          SponsorClaim.create!(
            sponsor_package: locked_package,
            sponsor_claim_link: locked_link,
            claim_key_digest: key_digest,
            request_digest: request_digest,
            lease_owner_digest: owner_digest,
            lease_expires_at: SponsorClaim::LEASE_DURATION.from_now
          )
        end
      end
    end

    def replay_under_lock!(claim, package, link)
      Passes::Locking.with_lock_retry do
        SponsorClaim.transaction do
          locked_claim = SponsorClaim.lock.find_by(id: claim.id)
          raise PackageManager::Invalid, "This claim is no longer available." unless locked_claim

          package.organization.lock!("FOR KEY SHARE")
          locked_package = SponsorPackage.lock("FOR KEY SHARE").find(package.id)
          locked_link = SponsorClaimLink.lock.find(link.id)

          unless locked_claim.sponsor_claim_link_id == locked_link.id
            raise PackageManager::Invalid, "This claim link has been rotated. Use the new link."
          end

          self.class.recheck_credential!(locked_link, locked_package)
          @claim = locked_claim
        end
      end
    end

    def reject_under_lock!(claim, package, link)
      Passes::Locking.with_lock_retry do
        SponsorPackage.transaction do
          locked_claim = SponsorClaim.lock.find(claim.id)
          package.organization.lock!("FOR KEY SHARE")
          locked_package = SponsorPackage.lock("FOR KEY SHARE").find(package.id)
          locked_link = SponsorClaimLink.lock.find(link.id)

          self.class.recheck_credential!(locked_link, locked_package)
          @claim = locked_claim

          if locked_claim.status_rejected? && locked_claim.orders.none?
            raise NotIssuedInvalid, "This claim was rejected; review the details and try again."
          end

          raise PackageManager::Invalid, "This claim was rejected; review the details and try again."
        end
      end
    end

    def issue!(claim, package, link, entries, line_requests, key_digest, request_digest)
      requested = Hash.new(0)
      entries.each do |entry|
        entry[:lines].each { |allocation_id, quantity| requested[allocation_id] += quantity }
      end

      orders = []
      manager = PackageManager.new(package)

      lock_claim_issuance!(manager, claim, package, link, requested.keys.sort) do |events, types, holds, package_lines|
        at = Time.current

        holds.each_value do |hold|
          if requested.fetch(hold.id) > hold.remaining_quantity(at: at)
            raise NotIssuedInvalid.new(
              "There are not enough tickets available in #{hold.name}.",
              code: "availability_changed"
            )
          end
        end

        check_package_caps!(package, entries, holds, types, package_lines)
        validated_age_ack = validate_claim_age_acknowledgement!(entries, requested, holds, types, events)
        allocations_by_type_id = holds.values.index_by(&:ticket_type_id)
        tiers_by_type_id = lock_active_tiers!(allocations_by_type_id.keys.map { |id| types.fetch(id) }, at: at)

        entries.each_with_index do |entry, _idx|
          entry[:lines]
            .group_by { |allocation_id, _qty| types.fetch(holds.fetch(allocation_id).ticket_type_id).event_id }
            .sort.each do |event_id, event_lines|
              context = CompContext.build(
                package: package, events_by_id: events, ticket_types_by_id: types,
                allocations_by_type_id: allocations_by_type_id, tiers_by_type_id: tiers_by_type_id,
                order_key_digest: order_key_digest(key_digest, entry[:ordinal], event_id),
                request_digest: request_digest
              )

              order_ticket_type_ids = event_lines.map { |alloc_id, _qty| holds.fetch(alloc_id).ticket_type_id }.uniq
              order_age_ack = project_age_acknowledgement(validated_age_ack, order_ticket_type_ids)

              order = Commerce::OrderCreator.call(
                event: events.fetch(event_id),
                line_items: event_lines.map { |alloc_id, qty|
                  { ticket_type_id: holds.fetch(alloc_id).ticket_type_id, quantity: qty }
                },
                buyer_email: entry[:email], buyer_name: entry[:name], buyer_phone: entry[:phone],
                payment_required: false, service_fee: false, complimentary: true,
                source: SPONSOR_CLAIM_SOURCE, sponsor_comp_context: context,
                age_acknowledgement: order_age_ack
              ).order

              expected_ticket_count = event_lines.sum(&:last)
              unless order.completed? && order.tickets.where(parent_ticket_id: nil).count == expected_ticket_count
                raise Commerce::OrderCreator::TransientCheckoutError,
                  "Order did not complete ticket issuance. Please try again."
              end

              order.update_columns(sponsor_claim_id: claim.id,
                sponsor_claim_recipient_ordinal: entry[:ordinal] + 1)
              orders << order
            end
        end

        receipt = build_blind_receipt(entries, orders)
        @claim.complete!(receipt: receipt, count: entries.size)

        AuditLogger.record!(action: "sponsor_package.claim_issued", auditable: package,
          organization: package.organization, deduplication_key: "sponsor-claim/#{@claim.id}",
          metadata: { issued_order_count: orders.size, recipient_count: entries.size,
            claim_id: @claim.id, allocation_ids: requested.keys.sort })
      end

      ClaimResult.new(blind_receipt: @claim.blind_receipt, replayed: false)
    end

    def lock_claim_issuance!(manager, claim, package, link, allocation_ids)
      Passes::Locking.with_lock_retry do
        SponsorClaim.transaction(requires_new: true) do
          locked_claim = SponsorClaim.lock.find_by(id: claim.id)
          raise PackageManager::Invalid, "Claim lease expired." unless locked_claim&.owns_lease?(@lease_owner_digest)

          @claim = locked_claim

          package.organization.lock!("FOR KEY SHARE")
          events, types, all_allocations, package_lines = manager.lock_context_for_claim!

          locked_link = SponsorClaimLink.lock.find(link.id)
          package.reload
          self.class.recheck_credential!(locked_link, package)

          holds = allocation_ids.each_with_object({}) do |id, acc|
            unless package_lines.key?(id)
              raise NotIssuedInvalid.new("This hold is not linked to the package.", code: "availability_changed")
            end

            acc[id] = all_allocations.fetch(id)
          end

          if locked_claim.status_processing? && locked_claim.sponsor_claim_link_id != locked_link.id
            locked_claim.update!(sponsor_claim_link_id: locked_link.id)
          end

          yield events, types, holds, package_lines
        end
      end
    end

    def check_package_caps!(package, entries, holds, types, package_lines)
      if package.per_claim_cap
        total_tickets = entries.sum { |e| e[:lines].sum(&:last) }
        if total_tickets > package.per_claim_cap
          raise NotIssuedInvalid.new(
            "This claim exceeds the per-claim cap of #{package.per_claim_cap} tickets.",
            code: "availability_changed"
          )
        end
      end

      entries.each do |entry|
        entry[:lines].each do |allocation_id, quantity|
          line = package_lines[allocation_id]
          next unless line&.per_type_cap

          if quantity > line.per_type_cap
            raise NotIssuedInvalid.new(
              "Recipient #{entry[:ordinal] + 1} exceeds the per-type cap of #{line.per_type_cap} for #{types.fetch(holds.fetch(allocation_id).ticket_type_id).name}.",
              code: "availability_changed"
            )
          end
        end
      end
    end

    def lock_active_tiers!(ticket_types, at:)
      locked = PricingTier.where(ticket_type_id: ticket_types.map(&:id)).order(:id).lock("FOR SHARE").to_a
      by_type = locked.group_by(&:ticket_type_id)
      ticket_types.to_h do |type|
        tiers = by_type.fetch(type.id, []).sort_by { |tier| [tier.position, tier.id] }
        [type.id, tiers.find { |tier| tier.active?(at: at) }]
      end
    end

    def build_blind_receipt(entries, orders)
      entries.map do |entry|
        entry_orders = orders.select { |o| o.sponsor_claim_recipient_ordinal == entry[:ordinal] + 1 }
        {
          "ordinal" => entry[:ordinal] + 1,
          "order_count" => entry_orders.size,
          "ticket_count" => entry_orders.sum { |o| o.order_items.sum(&:quantity) }
        }
      end
    end

    def validate_claim_age_acknowledgement!(entries, requested, holds, types, events)
      order_group_count = entries.sum do |entry|
        entry[:lines].map { |alloc_id, _qty| types.fetch(holds.fetch(alloc_id).ticket_type_id).event_id }.uniq.size
      end
      max_scope_entries = [
        [order_group_count, 1].max * AgeRestrictions::Acknowledgement::MAX_SCOPE_ENTRIES,
        MAX_CLAIM_AGE_SCOPE_ENTRIES
      ].min

      normalized = begin
        AgeRestrictions::Acknowledgement.normalize(
          @age_acknowledgement,
          max_scope_entries: max_scope_entries
        )
      rescue AgeRestrictions::Acknowledgement::InvalidError => e
        raise Commerce::OrderCreator::CheckoutError, e.message
      end
      return nil unless normalized

      selected_type_ids = requested.keys.map { |alloc_id| holds.fetch(alloc_id).ticket_type_id }.uniq
      current_entries = selected_type_ids.flat_map do |tt_id|
        ticket_type = types.fetch(tt_id)
        AgeRestrictions::Resolver.resolve_scope(
          event: events.fetch(ticket_type.event_id),
          ticket_types: [ticket_type],
          events_by_id: events
        )
      end.uniq { |entry| [entry["selling_ticket_type_id"], entry["admission_event_id"]] }

      if normalized.fetch("scope") != AgeRestrictions::Resolver.comparable_scope(current_entries)
        raise Commerce::OrderCreator::AgeConfirmationRefreshRequired,
          AgeRestrictions::Resolver::REFRESH_REQUIRED_MESSAGE
      end

      normalized
    end

    def project_age_acknowledgement(validated_age_ack, ticket_type_ids)
      return nil unless validated_age_ack

      projected_scope = validated_age_ack.fetch("scope").select do |entry|
        ticket_type_ids.include?(entry["selling_ticket_type_id"])
      end
      return nil if projected_scope.empty?

      { "confirmed" => true, "scope" => projected_scope }
    end

    def fence_as_rejected!(claim)
      return false unless claim && @lease_owner_digest

      fenced = false
      Passes::Locking.with_lock_retry do
        SponsorClaim.transaction do
          locked_claim = SponsorClaim.lock.find_by(id: claim.id)
          next unless locked_claim

          if locked_claim.status_processing? && locked_claim.owns_lease?(@lease_owner_digest) && locked_claim.orders.none?
            locked_claim.reject!
            @claim = locked_claim
            fenced = true
          elsif locked_claim.status_rejected? && locked_claim.orders.none?
            @claim = locked_claim
            fenced = true
          end
        end
      end
      fenced
    rescue StandardError
      false
    end

    def release_or_reject_lease(claim, reject:)
      return unless claim && @lease_owner_digest

      Passes::Locking.with_lock_retry do
        SponsorClaim.transaction do
          locked_claim = SponsorClaim.lock.find_by(id: claim.id)
          next unless locked_claim&.status_processing?
          next unless locked_claim.owns_lease?(@lease_owner_digest)
          next unless locked_claim.orders.none?

          if reject
            locked_claim.reject!
          else
            locked_claim.release_lease!(@lease_owner_digest)
          end
          @claim = locked_claim
        end
      end
    rescue StandardError
      nil
    end

    def normalized_recipients
      unless @recipients_input.is_a?(Array) && @recipients_input.size.between?(1, MAX_RECIPIENTS)
        raise PackageManager::Invalid, "Add between 1 and #{MAX_RECIPIENTS} recipients."
      end

      @recipients_input.each_with_index.map do |raw, ordinal|
        raise PackageManager::Invalid, "Each recipient must be an object." unless raw.respond_to?(:key?)

        label = "Recipient #{ordinal + 1}"
        name = text(raw, :name, 160, label, required: true)
        email = text(raw, :email, 255, label, required: true).downcase
        unless URI::MailTo::EMAIL_REGEXP.match?(email) && !MessageDelivery.placeholder_email?(email)
          raise PackageManager::Invalid, "#{label} needs a valid email address."
        end

        recipient_lines = match_lines_to_recipient(raw, ordinal, label)
        { ordinal: ordinal, name: name, email: email, phone: text(raw, :phone, 40, label, required: false),
          lines: recipient_lines }
      end
    end

    def match_lines_to_recipient(raw, _ordinal, label)
      lines = param(raw, :lines)
      unless lines.is_a?(Array) && lines.size.between?(1, MAX_LINES_PER_RECIPIENT)
        raise PackageManager::Invalid, "#{label} needs between 1 and #{MAX_LINES_PER_RECIPIENT} ticket lines."
      end

      normalized = lines.map do |line|
        raise PackageManager::Invalid, "#{label} has an invalid ticket line." unless line.respond_to?(:key?)

        allocation_id = Integer(param(line, :allocation_id).to_s, 10, exception: false)
        quantity = Integer(param(line, :quantity).to_s, 10, exception: false)
        raise PackageManager::Invalid, "#{label} has an invalid hold." unless allocation_id&.positive?
        unless quantity&.between?(1, MAX_TICKETS_PER_LINE)
          raise PackageManager::Invalid, "Enter a whole number of tickets between 1 and #{MAX_TICKETS_PER_LINE}."
        end

        [allocation_id, quantity]
      end

      if normalized.map(&:first).uniq.size != normalized.size
        raise PackageManager::Invalid, "#{label} lists the same hold more than once."
      end

      normalized.sort
    end

    def normalized_lines
      return [] unless @lines_input.is_a?(Array)

      @lines_input.map do |line|
        next nil unless line.respond_to?(:key?)

        allocation_id = Integer(param(line, :allocation_id).to_s, 10, exception: false)
        quantity = Integer(param(line, :quantity).to_s, 10, exception: false)
        next nil unless allocation_id&.positive? && quantity&.positive?

        [allocation_id, quantity]
      end.compact
    end

    def text(raw, key, limit, label, required:)
      value = param(raw, key)
      raise PackageManager::Invalid, "#{label} has an invalid #{key}." unless value.nil? || value.is_a?(String)

      value = value.to_s.strip
      raise PackageManager::Invalid, "#{label} needs a #{key}." if required && value.empty?
      if value.length > limit || CONTROL_CHARACTERS.match?(value)
        raise PackageManager::Invalid, "#{label} has an invalid #{key}."
      end

      value.presence
    end

    def param(hash, key)
      hash[key] || hash[key.to_s]
    end
  end
end
