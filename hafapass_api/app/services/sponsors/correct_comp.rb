# frozen_string_literal: true

module Sponsors
  # Replace an unadmitted sponsor comp in the same slot. The original
  # committed slot is consumed — no allocation availability lookup, new
  # inventory reservation, normal stock increment or free-cancellation
  # release. Only corrected_quantity is bumped.
  class CorrectComp
    Result = Data.define(:replacement_order, :correction, :replayed)

    MAX_KEY_BYTES = 255

    def self.call(**)
      new(**).call
    end

    def self.key_digest(package, key)
      OpenSSL::HMAC.hexdigest("SHA256", secret, "sponsor-comp-correction/#{package.id}/#{key}")
    end

    def self.secret
      Rails.application.key_generator.generate_key("sponsor-comp-correction", 32)
    end
    private_class_method :secret

    def initialize(package:, ticket:, actor:, idempotency_key:, recipient:)
      @package = package
      @ticket = ticket
      @actor = actor
      @idempotency_key = idempotency_key.to_s
      @recipient = recipient
    end

    def call
      raise PackageManager::Invalid, "Idempotency-Key header is required." if @idempotency_key.blank?
      raise PackageManager::Invalid, "Idempotency-Key is too long." if @idempotency_key.bytesize > MAX_KEY_BYTES

      validate_recipient!
      key_digest = self.class.key_digest(@package, @idempotency_key)
      request_digest = CheckoutAttempt.fingerprint(
        package_id: @package.id, old_ticket_id: @ticket.id,
        name: @name, email: @email, phone: @phone
      )
      claim = CheckoutAttempt.claim!(key_digest: key_digest, request_digest: request_digest)

      if claim.attempt.order_id
        replay!(claim, key_digest)
      else
        correct!(claim, key_digest, request_digest)
      end
    rescue PackageManager::Invalid, PackageManager::Forbidden, Commerce::OrderCreator::CheckoutError
      claim&.attempt&.reject!(claim.lease_token)
      raise
    rescue StandardError
      claim&.attempt&.release!(claim.lease_token)
      raise
    end

    private

    def replay!(claim, key_digest)
      Passes::Locking.with_lock_retry do
        SponsorPackage.transaction do
          org = @package.organization
          org.lock!("FOR NO KEY UPDATE")
          allocation = @ticket.inventory_allocation
          raise PackageManager::Invalid, "Select an active sponsor comp ticket from this hold." unless allocation
          event = TicketType.find(allocation.ticket_type_id).event
          event.lock!("FOR NO KEY UPDATE")
          verify_replay_permissions!(org, event)
        end
      end
      correction = SponsorCompCorrection.find_by!(
        sponsor_package_id: @package.id, old_ticket_id: @ticket.id, request_key_digest: key_digest
      )
      Result.new(
        replacement_order: Order.find(claim.attempt.order_id),
        correction: correction, replayed: true
      )
    end

    def correct!(claim, key_digest, request_digest)
      raise PackageManager::Invalid, "Sponsor comp correction is currently unavailable." unless PackageManager.linking_enabled?

      SiteSetting.instance
      replacement_order = nil
      correction = nil

      manager = PackageManager.new(@package, actor: @actor)
      manager.lock_correction!(@ticket, claim.attempt, claim.lease_token) do |events, types, hold, tiers_by_type_id, root, children|
        ticket_type = types.fetch(hold.ticket_type_id)
        event = events.fetch(ticket_type.event_id)
        at = Time.current

        raise PackageManager::Invalid, "Cannot correct a comp for a cancelled event." if event.cancelled_or_archived_from_cancelled?

        all_members = [root, *children]

        verify_no_admission!(all_members)
        verify_active_comp!(root, hold)

        old_face_value = root.face_value_cents
        original_pass_basis = root.pass_night_event_ids
        original_pass_child_slots = if root.pass_parent?
          eligible_children = children.select { |child| events.fetch(child.event_id).eligible_pass_night? }
          active_eligible_children = eligible_children.reject(&:cancelled?)
          if active_eligible_children.empty?
            raise PackageManager::Invalid, "Cannot correct a pass with no active nights."
          end

          eligible_children.map do |child|
            {
              event_id: child.event_id,
              pass_admission_number: child.pass_admission_number,
              cancelled: child.cancelled?,
              cancelled_at: child.cancelled_at,
              cancellation_reason: child.cancellation_reason
            }.freeze
          end
        end

        cancel_original!(root, children, at)

        order_key = CompIssuer.order_key_digest(key_digest, 0, event.id)
        context = CompContext.build(
          correction: true,
          package: @package, events_by_id: events, ticket_types_by_id: types,
          allocations_by_type_id: { ticket_type.id => hold },
          tiers_by_type_id: tiers_by_type_id,
          order_key_digest: order_key, request_digest: request_digest,
          correction_pass_basis: original_pass_basis,
          correction_pass_child_slots: original_pass_child_slots
        )

        replacement_order = Commerce::OrderCreator.call(
          event: event,
          line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }],
          buyer_email: @email, buyer_name: @name, buyer_phone: @phone, sold_by: @actor,
          payment_required: false, service_fee: false, complimentary: true,
          source: Commerce::OrderCreator::SPONSOR_COMP_SOURCE, sponsor_comp_context: context
        ).order

        hold.increment!(:corrected_quantity)

        replacement_root = replacement_order.tickets.where(parent_ticket_id: nil).sole
        replacement_children = replacement_root.child_tickets.to_a
        manifest_event_ids = (
          [root.event_id, *children.map(&:event_id), replacement_root.event_id, *replacement_children.map(&:event_id)]
        ).uniq.sort
        Event.where(id: manifest_event_ids).order(:id)
          .update_all("admission_manifest_generation = admission_manifest_generation + 1")
        correction = SponsorCompCorrection.create!(
          sponsor_package: @package, inventory_allocation: hold,
          old_ticket: root, replacement_ticket: replacement_root,
          actor: @actor, request_key_digest: key_digest, request_digest: request_digest,
          old_face_value_cents: old_face_value,
          replacement_face_value_cents: replacement_root.face_value_cents
        )

        claim.attempt.reserve!(replacement_order)

        AuditLogger.record!(
          action: "sponsor_package.comp_corrected", auditable: @package, actor: @actor,
          organization: @package.organization,
          deduplication_key: "sponsor-comp-correction/#{claim.attempt.id}",
          metadata: {
            old_ticket_id: root.id, old_order_id: root.order_id,
            replacement_order_id: replacement_order.id,
            replacement_ticket_id: correction.replacement_ticket_id,
            allocation_id: hold.id
          }
        )
      end

      Result.new(replacement_order: replacement_order, correction: correction, replayed: false)
    end

    def verify_no_admission!(members)
      members.each do |ticket|
        if ticket.previously_admitted?
          raise PackageManager::Invalid,
            "Cannot correct a comp that has been admitted. Ticket #{ticket.id} has an admission record."
        end
      end
    end

    def verify_active_comp!(root, hold)
      unless root.issued? && root.inventory_allocation_id == hold.id &&
          root.order&.source == "sponsor_comp" && !root.cancelled?
        raise PackageManager::Invalid, "Select an active sponsor comp ticket from this hold."
      end
    end

    def cancel_original!(root, children, at)
      children.each do |child|
        attrs = {
          scan_credential_version: child.scan_credential_version + 1,
          display_credential_version: child.display_credential_version + 1
        }
        unless child.cancelled?
          attrs.merge!(status: :cancelled, cancelled_at: at, cancellation_reason: "comp_corrected")
        end
        child.update!(attrs)
      end
      root.update!(
        status: :cancelled,
        cancelled_at: at,
        cancellation_reason: "comp_corrected",
        scan_credential_version: root.scan_credential_version + 1,
        display_credential_version: root.display_credential_version + 1
      )

      order = root.order
      if order.user_id.nil? && order.guest_access_expires_at.present? &&
          !order.tickets.where.not(status: :cancelled).exists?
        GuestOrderAccess.revoke!(order)
      end

      root.waiver_signing_links.where(used_at: nil, revoked_at: nil).update_all(revoked_at: at, updated_at: at)
      children.each do |child|
        child.waiver_signing_links.where(used_at: nil, revoked_at: nil).update_all(revoked_at: at, updated_at: at)
      end
    end

    def verify_replay_permissions!(org, event)
      %i[manage_inventory manage_attendees].each do |permission|
        unless OrganizationAuthorization.allowed?(user: @actor, organization: org, permission: permission, event: event)
          raise PackageManager::Forbidden, "You do not have permission to manage this sponsor package."
        end
      end
    end

    def validate_recipient!
      raise PackageManager::Invalid, "Each recipient must be an object." unless @recipient.respond_to?(:key?)

      @name = clean_text(@recipient, :name, 160, required: true)
      @email = clean_text(@recipient, :email, 255, required: true).downcase
      unless URI::MailTo::EMAIL_REGEXP.match?(@email) && !MessageDelivery.placeholder_email?(@email)
        raise PackageManager::Invalid, "Replacement recipient needs a valid email address."
      end
      @phone = clean_text(@recipient, :phone, 40, required: false)
    end

    CONTROL_CHARACTERS = /[[:cntrl:]]/

    def clean_text(raw, key, limit, required:)
      value = raw[key] || raw[key.to_s]
      raise PackageManager::Invalid, "Replacement recipient has an invalid #{key}." unless value.nil? || value.is_a?(String)

      value = value.to_s.strip
      raise PackageManager::Invalid, "Replacement recipient needs a #{key}." if required && value.empty?
      if value.length > limit || CONTROL_CHARACTERS.match?(value)
        raise PackageManager::Invalid, "Replacement recipient has an invalid #{key}."
      end

      value.presence
    end
  end
end
