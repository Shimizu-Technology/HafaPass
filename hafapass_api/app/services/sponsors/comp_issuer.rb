# frozen_string_literal: true

module Sponsors
  # Organizer bulk issuance of named, allocation-backed sponsor comps. One
  # Idempotency-Key covers the whole request: every recipient's orders,
  # tickets, allocation draws, access, waiver links and mail journal commit
  # together or not at all. Mail is enqueued only after that commit.
  class CompIssuer
    MAX_RECIPIENTS = 50
    MAX_LINES_PER_RECIPIENT = 20
    MAX_TICKETS_PER_LINE = 10
    MAX_KEY_BYTES = 255
    CONTROL_CHARACTERS = /[[:cntrl:]]/

    Result = Data.define(:orders, :replayed)

    def self.call(**)
      new(**).call
    end

    # A keyed HMAC, so no public checkout key (stored as a plain SHA-256) can
    # collide with or claim a comp attempt.
    def self.key_digest(package, key)
      OpenSSL::HMAC.hexdigest("SHA256", secret, "sponsor-comp-attempt/#{package.id}/#{key}")
    end

    def self.order_key_digest(key_digest, ordinal, event_id)
      OpenSSL::HMAC.hexdigest("SHA256", secret, "sponsor-comp-order/#{key_digest}/#{ordinal}/#{event_id}")
    end

    def self.secret
      Rails.application.key_generator.generate_key("sponsor-comp-issuance", 32)
    end
    private_class_method :secret

    def initialize(package:, actor:, idempotency_key:, recipients:)
      @package = package
      @actor = actor
      @idempotency_key = idempotency_key.to_s
      @recipients = recipients
    end

    def call
      raise PackageManager::Invalid, "Idempotency-Key header is required." if @idempotency_key.blank?
      raise PackageManager::Invalid, "Idempotency-Key is too long." if @idempotency_key.bytesize > MAX_KEY_BYTES

      entries = normalized_recipients
      key_digest = self.class.key_digest(@package, @idempotency_key)
      request_digest = CheckoutAttempt.fingerprint(package_id: @package.id, recipients: entries)
      claim = CheckoutAttempt.claim!(key_digest: key_digest, request_digest: request_digest)
      return Result.new(orders: replay(entries, key_digest), replayed: true) if claim.attempt.order_id
      raise PackageManager::Invalid, "Sponsor comp issuance is currently unavailable." unless PackageManager.linking_enabled?

      # Activate any due fee change before the package prefix, as checkout does.
      SiteSetting.instance
      orders = issue!(claim, entries, key_digest, request_digest)
      Result.new(orders: orders, replayed: false)
    rescue PackageManager::Invalid, PackageManager::Forbidden, Commerce::OrderCreator::CheckoutError
      claim&.attempt&.reject!(claim.lease_token)
      raise
    rescue StandardError
      # A transient lock or database refusal keeps the fingerprint and lets
      # the same key retry at once.
      claim&.attempt&.release!(claim.lease_token)
      raise
    end

    private

    def issue!(claim, entries, key_digest, request_digest)
      requested = Hash.new(0)
      entries.each { |entry| entry[:lines].each { |allocation_id, quantity| requested[allocation_id] += quantity } }
      orders = []
      manager = PackageManager.new(@package, actor: @actor)
      manager.lock_comp_issuance!(claim.attempt, claim.lease_token, requested.keys.sort) do |events, types, holds|
        orders = []
        at = Time.current
        holds.each_value do |hold|
          if requested.fetch(hold.id) > hold.remaining_quantity(at: at)
            raise PackageManager::Invalid, "There are not enough unassigned tickets in #{hold.name}."
          end
        end
        allocations_by_type_id = holds.values.index_by(&:ticket_type_id)
        tiers_by_type_id = lock_active_tiers!(allocations_by_type_id.keys.map { |id| types.fetch(id) }, at: at)

        entries.each do |entry|
          entry[:lines].group_by { |allocation_id, _quantity| types.fetch(holds.fetch(allocation_id).ticket_type_id).event_id }
            .sort.each do |event_id, lines|
              context = CompContext.build(package: @package, events_by_id: events, ticket_types_by_id: types,
                allocations_by_type_id: allocations_by_type_id, tiers_by_type_id: tiers_by_type_id,
                order_key_digest: self.class.order_key_digest(key_digest, entry[:ordinal], event_id),
                request_digest: request_digest)
              orders << Commerce::OrderCreator.call(
                event: events.fetch(event_id),
                line_items: lines.map { |allocation_id, quantity| { ticket_type_id: holds.fetch(allocation_id).ticket_type_id, quantity: quantity } },
                buyer_email: entry[:email], buyer_name: entry[:name], buyer_phone: entry[:phone], sold_by: @actor,
                payment_required: false, service_fee: false, complimentary: true,
                source: Commerce::OrderCreator::SPONSOR_COMP_SOURCE, sponsor_comp_context: context
              ).order
            end
        end
        claim.attempt.reserve!(orders.first)
        AuditLogger.record!(action: "sponsor_package.comps_issued", auditable: @package, actor: @actor,
          organization: @package.organization, deduplication_key: "sponsor-comps/#{claim.attempt.id}",
          metadata: { issued_order_count: orders.size, issued_ticket_count: requested.values.sum,
            order_ids: orders.map(&:id), allocation_ids: requested.keys.sort })
      end
      orders
    end

    # docs/LOCKING.md: tiers follow the package. Every tier of the issued
    # types is locked first and the active one is chosen from those locked
    # rows, so no checkout can move a tier between the read and the stamp. A
    # comp carries no tier, so it reads the public price without using stock.
    def lock_active_tiers!(ticket_types, at:)
      locked = PricingTier.where(ticket_type_id: ticket_types.map(&:id)).order(:id).lock("FOR SHARE").to_a
      by_type = locked.group_by(&:ticket_type_id)
      ticket_types.to_h do |type|
        tiers = by_type.fetch(type.id, []).sort_by { |tier| [tier.position, tier.id] }
        [type.id, tiers.find { |tier| tier.active?(at: at) }]
      end
    end

    def replay(entries, key_digest)
      allocation_ids = entries.flat_map { |entry| entry[:lines].map(&:first) }.uniq
      event_ids = InventoryAllocation.joins(:ticket_type).where(id: allocation_ids)
        .pluck(:id, "ticket_types.event_id").to_h
      digests = entries.flat_map do |entry|
        entry[:lines].map { |allocation_id, _quantity| event_ids[allocation_id] }.uniq
          .map { |event_id| self.class.order_key_digest(key_digest, entry[:ordinal], event_id) }
      end
      orders = Order.where(checkout_key_digest: digests).includes(:event).order(:id).to_a
      # The same authority fresh issuance needs: inventory on the organization
      # and both inventory and attendees on every issued event.
      checks = [[:manage_inventory, nil]] + orders.map(&:event).uniq(&:id).flat_map do |event|
        [[:manage_inventory, event], [:manage_attendees, event]]
      end
      checks.each do |permission, event|
        unless OrganizationAuthorization.allowed?(user: @actor, organization: @package.organization,
            permission: permission, event: event)
          raise PackageManager::Forbidden, "You do not have permission to manage this sponsor package."
        end
      end
      orders
    end

    def normalized_recipients
      unless @recipients.is_a?(Array) && @recipients.size.between?(1, MAX_RECIPIENTS)
        raise PackageManager::Invalid, "Add between 1 and #{MAX_RECIPIENTS} recipients."
      end

      @recipients.each_with_index.map do |raw, ordinal|
        raise PackageManager::Invalid, "Each recipient must be an object." unless raw.respond_to?(:key?)

        label = "Recipient #{ordinal + 1}"
        name = text(raw, :name, 160, label, required: true)
        email = text(raw, :email, 255, label, required: true).downcase
        unless URI::MailTo::EMAIL_REGEXP.match?(email) && !MessageDelivery.placeholder_email?(email)
          raise PackageManager::Invalid, "#{label} needs a valid email address."
        end

        { ordinal: ordinal, name: name, email: email, phone: text(raw, :phone, 40, label, required: false),
          lines: normalized_lines(raw, label) }
      end
    end

    def normalized_lines(raw, label)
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
