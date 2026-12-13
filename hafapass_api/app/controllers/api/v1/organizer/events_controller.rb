module Api
  module V1
    module Organizer
      class EventsController < BaseController
        include CancellationRefundActions
        include Paginatable

        SCANNER_LEVEL_PERMISSIONS = %i[view_events scan override_re_entry manage_scanner_invites].freeze

        before_action :set_event, only: [
          :show, :update, :destroy, :publish, :postpone, :resume, :cancel, :complete, :archive,
          :clone, :bulk_clone, :generate_recurrences, :stats, :attendees, :slug_availability, :retranslate,
          :cancellation_refunds, :retry_cancellation_refunds, :mark_cash_refunded,
          :preview_link, :rotate_preview_link
        ]

        def index
          events = OrganizationAuthorization.accessible_events(user: current_user, organization: current_organization)
            .includes(:organization, :organizer_profile, :event_seating_configuration, :pass_inclusions,
              ticket_types: [:waitlist_offers, { ticket_type_included_events: :included_event },
                { pricing_tiers: [:inventory_holds, :waitlist_offers,
                :active_precheckout_seat_holds] }, { inventory_holds: :order }, { tickets: :order },
                { event_seats: :active_precheckout_seat_holds }])
            .order(created_at: :desc, id: :desc)
          if params[:purpose] == "scan" && !OrganizationAuthorization.allowed?(user: current_user, organization: current_organization, permission: :scan)
            link_ids = current_organization.event_scanner_invite_redemptions.effective.where(user: current_user).select(:event_id)
            if effective_organization_member?
              assigned_ids = current_organization.event_staff_assignments.effective.where(user: current_user, role: [:manager, :box_office, :scanner, :scanner_lead]).select(:event_id)
              events = events.where(id: assigned_ids).or(events.where(id: link_ids))
            else
              events = events.where(id: link_ids)
            end
          end
          query = params[:q].to_s.strip.first(200)
          if query.present?
            matches = events.accent_insensitive_search(query, :title, :venue_name, :slug)
            events = query.match?(/\A\d+\z/) ? matches.or(events.where(id: query.to_i)) : matches
          end
          events = filter_and_order_index(events)
          pagy, paginated_events = paginate(events, items: params.fetch(:per_page, 20).to_i.clamp(1, 100))

          @inventory_snapshot_at = Time.current
          @allocated_by_type = EventCapacity.direct_allocations_by_type(paginated_events.map(&:id), at: @inventory_snapshot_at)
          @event_permission_maps = OrganizationAuthorization.permissions_for_events(
            user: current_user, organization: current_organization, events: paginated_events.to_a
          )
          full_events = paginated_events.reject { |event| scanner_only_event_view?(event) }
          if full_events.any?
            pass_included_ids = full_events.select { |ev| ev.pass_inclusions.any? }.map(&:id)
            @pass_committed_by_event_id = EventCapacity.pass_committed_by_event_ids(pass_included_ids)
            archived_pass_night_ids = full_events.flat_map do |ev|
              ev.preloaded_pass_included_events.to_a.select(&:archived?).map(&:id)
            end.uniq
            @sales_context = Event.sales_context.merge(
              archive_from_statuses: Event.latest_archive_from_statuses_by_event_id(archived_pass_night_ids)
            )
            @partner_links_counts_by_event_id = Promoter.where(event_id: full_events.map(&:id)).group(:event_id).count
            preload_accessible_included_event_ids(full_events)
          end
          render json: {
            events: paginated_events.map do |event|
              scanner_only_event_view?(event) ? scanner_event_json(event) : event_json(event, include_ticket_types: true)
            end,
            meta: pagination_meta(pagy)
          }
        end

        def show
          return render json: scanner_event_json(@event) if scanner_only_event_view?(@event)

          json = event_json(@event, include_ticket_types: true)
          json[:can_manage_event_updates] = OrganizationAuthorization.manage_event_updates?(
            user: current_user, organization: current_organization
          )
          json[:checkout_waiting_room_enabled] = @event.checkout_waiting_room_enabled?
          if @event.checkout_waiting_room_enabled?
            json[:checkout_waiting_room_rate] = CheckoutWaitingRoom.find_by(event: @event)&.admissions_per_second
          end
          if json[:permissions][:box_office]
            json[:box_office_held_inventory] = box_office_held_inventory
            json[:box_office_server_now] = Time.current.iso8601(3)
            add_box_office_ticket_limits(json)
          end
          if json[:permissions][:manage_inventory]
            json[:inventory_allocations] = @event.inventory_allocations.order(:id).map(&:report)
            json[:scanner_questions] = @event.registration_questions.where(show_on_scanner: true).order(:position, :id).map do |question|
              question.as_json(only: %i[id prompt kind scope position options ticket_type_ids validation_rules show_on_scanner])
            end
          end
          render json: json
        end

        def preview_link
          return unless authorize_organization!(:manage_events, event: @event)
          return head :not_found unless @event.private_preview_eligible?

          render json: { url: "#{PublicSiteUrl.base}/events/#{@event.slug}/preview#t=#{@event.preview_token}" }
        end

        def rotate_preview_link
          return unless authorize_organization!(:manage_events, event: @event)
          return head :not_found unless @event.private_preview_eligible?

          token = @event.rotate_preview_token!
          AuditLogger.record!(action: "event.preview_link_rotated", auditable: @event, actor: current_user,
            organization: current_organization, request: request)
          render json: { url: "#{PublicSiteUrl.base}/events/#{@event.slug}/preview#t=#{token}" }
        end

        # Organization-wide home totals, scoped to the events this user may see.
        # Money stays hidden unless the membership itself grants view_finance.
        def summary
          events = OrganizationAuthorization.accessible_events(user: current_user, organization: current_organization)
          # An event that has started but not ended still counts, so it stays
          # on the home summary through show night (or through the latest live
          # included night for a multi-night pass).
          upcoming = events.published.effectively_ending_after(Time.current)
          next_event = upcoming.order(:starts_at, :id).first
          json = {
            upcoming_events_count: upcoming.count,
            tickets_sold: Ticket.where(event_id: events.select(:id), parent_ticket_id: nil).where.not(status: :cancelled).count,
            next_event: next_event && {
              id: next_event.id, title: next_event.title, starts_at: next_event.starts_at, timezone: next_event.timezone
            }
          }
          if OrganizationAuthorization.allowed?(user: current_user, organization: current_organization, permission: :view_finance)
            json[:revenue_cents] = Commerce::LedgerTotals.call(Order.where(event_id: events.select(:id)))[:net_cents]
          end
          render json: json
        end

        def create
          return unless authorize_organization!(:manage_events)

          event = current_organization.events.build(parsed_event_params)
          event.transfers_enabled = false unless LaunchCapabilities.enabled?(:ticket_transfers)
          event.organizer_profile = current_organizer_profile
          if event.save
            render json: event_json(event), status: :created
          else
            render json: { errors: event.errors.full_messages }, status: :unprocessable_entity
          end
        rescue ActiveRecord::RecordNotUnique => e
          render_link_conflict(e)
        end

        def update
          can_manage_before_lock = OrganizationAuthorization.allowed?(
            user: current_user, organization: current_organization, permission: :manage_events, event: @event
          )
          base_attributes = parsed_event_params(parse_times: false, resolve_map_location: can_manage_before_lock)

          updated = false
          age_warnings = []
          Passes::Locking.with_lock_retry do
            updated = false
            age_warnings = []
            ActiveRecord::Base.transaction do
              current_organization.lock!("FOR KEY SHARE")
              attributes = base_attributes.deep_dup

              # Cast age_restriction exactly once, before the pack fence and
              # before @event.update, so both see the same enum value (a JSON
              # 1.0 casts to eighteen_plus in the model). Anything the enum
              # cannot cast is rejected rather than guessed at.
              if attributes.key?("age_restriction")
                normalized_age = normalize_age_restriction(attributes["age_restriction"])
                if normalized_age.nil?
                  return render json: { error: "age_restriction is invalid", code: "age_restriction_invalid" },
                    status: :unprocessable_entity
                end
                attributes["age_restriction"] = normalized_age
              end

              schedule_edit = attributes.key?("starts_at") || attributes.key?("ends_at")
              # Any request carrying `age_restriction` locks every pass selling
              # event that includes this night. We defer the real tightening
              # check until after the lock + event reload so a concurrent
              # relaxation or stale form never bypasses the fence.
              age_present = attributes.key?("age_restriction")
              roster_pass_event_ids = schedule_edit ? RosterImportPreview.including_pass_event_ids_for(@event.id) : []
              age_pass_event_ids = age_present ? AgeRuleCutoffs::PackFence.pass_selling_event_ids_for(@event.id) : []
              pass_event_ids = (roster_pass_event_ids + age_pass_event_ids).uniq
              locked_events = if pass_event_ids.any?
                events_to_lock = current_organization.events.where(id: [@event.id, *pass_event_ids]).to_a
                locked = Passes::Locking.lock_events!(events_to_lock)
                locked_ids = locked.map(&:id)
                current_pass_ids = (
                  (schedule_edit ? RosterImportPreview.including_pass_event_ids_for(@event.id) : []) +
                  (age_present ? AgeRuleCutoffs::PackFence.pass_selling_event_ids_for(@event.id) : [])
                ).uniq
                if (current_pass_ids - locked_ids).any?
                  raise Passes::Locking::LockSetChanged, "Pass events including this night changed while acquiring event locks"
                end

                @event = locked.find { |ev| ev.id == @event.id } || @event
                locked
              else
                @event.lock!("FOR NO KEY UPDATE")
                if schedule_edit && RosterImportPreview.including_pass_event_ids_for(@event.id).any?
                  raise Passes::Locking::LockSetChanged, "Pass events including this night changed while acquiring event locks"
                end
                if age_present && AgeRuleCutoffs::PackFence.pass_selling_event_ids_for(@event.id).any?
                  raise Passes::Locking::LockSetChanged, "Pass selling events referencing this night changed while acquiring event locks"
                end

                [@event]
              end

              can_manage = OrganizationAuthorization.allowed?(
                user: current_user, organization: current_organization, permission: :manage_events, event: @event
              )
              unless can_manage
                attributes.slice!("title", "slug", "description", "short_description", "cover_image_url", "category", "page_customization")
              end

              parse_schedule_times!(attributes, timezone: attributes["timezone"].presence || @event.timezone || "Pacific/Guam")

              # Rank 5: direct AND referencing pass ticket types in ascending
              # id order (design-p1.md:118, LOCKING.md:174). Load even for a
              # non-age edit so the existing lifecycle paths see the same
              # types the fence does. For age edits we additionally pull in
              # pass ticket types that include this night.
              affected_ticket_type_ids = age_present ? AgeRuleCutoffs::PackFence.affected_ticket_type_ids_for(@event.id).sort : nil
              if affected_ticket_type_ids
                TicketType.where(id: affected_ticket_type_ids).order(:id).lock.load
              else
                @event.ticket_types.order(:id).lock.load
              end
              attributes["transfers_enabled"] = false if can_manage && !LaunchCapabilities.enabled?(:ticket_transfers)
              change_type = buyer_visible_change(attributes)
              change_reason = params[:change_reason].to_s.strip.presence
              if change_type && change_reason.blank?
                return render json: { error: "A reason is required when changing the schedule or venue of a published or postponed event" },
                  status: :unprocessable_entity
              end

              before_data = event_change_snapshot(@event) if change_type
              previous_design = @event.page_customization.deep_dup if attributes.key?("page_customization")

              # Compare under the locked, freshly reloaded event. The lock
              # happened via Passes::Locking.lock_events! or @event.lock! above,
              # so this is the authoritative current state.
              @event.reload if age_present
              previous_enum = @event.age_restriction_before_type_cast.to_i
              requested_enum = if attributes.key?("age_restriction")
                Event.age_restrictions.fetch(attributes["age_restriction"])
              else
                previous_enum
              end
              is_tightening = requested_enum > previous_enum
              if is_tightening
                blocking = AgeRuleCutoffs::PackFence.blocking_packs(event: @event, affected_ticket_type_ids: affected_ticket_type_ids)
                if blocking.any?
                  return render json: {
                    error: "Signed cash packs must be stopped and handed off before tightening the age rule.",
                    code: "offline_cash_pack_blocking",
                    blocking_pack_ids: blocking
                  }, status: :unprocessable_entity
                end
              end

              updated = @event.update(attributes)
              age_warnings = []
              if updated && @event.saved_change_to_age_rule_version? && @event.ever_published?
                current_enum = @event.age_restriction_before_type_cast.to_i
                all_type_ids = AgeRuleCutoffs::PackFence.affected_ticket_type_ids_for(@event.id)
                type_overrides = TicketType.where(id: all_type_ids).pluck(:id, :age_restriction_override).to_h

                actually_changed_ids = all_type_ids.select do |type_id|
                  override = type_overrides[type_id]
                  prev_eff = AgeRuleCutoffs::TypeOverrideTightening.effective_min_age_for_enum(previous_enum, override)
                  curr_eff = AgeRuleCutoffs::TypeOverrideTightening.effective_min_age_for(@event, override)
                  prev_eff != curr_eff
                end

                if actually_changed_ids.any?
                  now_cutoff = Time.current
                  actually_changed_ids.each do |type_id|
                    override = type_overrides[type_id]
                    AgeRuleCutoff.create!(
                      admission_event_id: @event.id,
                      selling_ticket_type_id: type_id,
                      revision: @event.age_rule_version,
                      previous_min_age: AgeRuleCutoffs::TypeOverrideTightening.effective_min_age_for_enum(previous_enum, override),
                      current_min_age: AgeRuleCutoffs::TypeOverrideTightening.effective_min_age_for(@event, override),
                      provenance: "locked_edit",
                      effective_at: now_cutoff,
                      observed_at: now_cutoff
                    )
                  end
                end

                tightened_ids = actually_changed_ids.select do |type_id|
                  override = type_overrides[type_id]
                  prev_eff = AgeRuleCutoffs::TypeOverrideTightening.effective_min_age_for_enum(previous_enum, override)
                  curr_eff = AgeRuleCutoffs::TypeOverrideTightening.effective_min_age_for(@event, override)
                  curr_eff > prev_eff
                end

                if tightened_ids.any?
                  now = Time.current
                  tightened_rules_before = tightened_ids.map do |tid|
                    override = type_overrides[tid]
                    { "selling_ticket_type_id" => tid, "admission_event_id" => @event.id,
                      "min_age" => AgeRuleCutoffs::TypeOverrideTightening.effective_min_age_for_enum(previous_enum, override),
                      "rule_version" => @event.age_rule_version - 1 }
                  end.sort_by { |r| [r["selling_ticket_type_id"], r["admission_event_id"]] }

                  tightened_rules_after = tightened_ids.map do |tid|
                    override = type_overrides[tid]
                    { "selling_ticket_type_id" => tid, "admission_event_id" => @event.id,
                      "min_age" => AgeRuleCutoffs::TypeOverrideTightening.effective_min_age_for(@event, override),
                      "rule_version" => @event.age_rule_version }
                  end.sort_by { |r| [r["selling_ticket_type_id"], r["admission_event_id"]] }

                  age_change = @event.event_changes.create!(
                    actor_user: current_user,
                    change_type: "age_restriction_changed",
                    reason: params[:change_reason].to_s.strip.presence || "Event age rule tightened",
                    urgent: true,
                    before_data: { "rules" => tightened_rules_before },
                    after_data: { "rules" => tightened_rules_after, "effective_at" => now.iso8601 },
                    occurred_at: now
                  )
                  age_change.dispatch_notice!

                  Event.where(id: @event.id).update_all("admission_manifest_generation = admission_manifest_generation + 1")

                  opens_at = @event.doors_open_at || @event.starts_at
                  if opens_at
                    hours = (opens_at - now) / 1.hour
                    if hours <= 0
                      age_warnings << "doors_open:#{@event.id}"
                    elsif hours <= 24
                      age_warnings << "doors_near:#{@event.id}"
                    end
                  end
                end
              end
              if updated && (@event.saved_change_to_ends_at? || @event.saved_change_to_starts_at?)
                RosterImportPreview.shorten_deadlines_for!(*locked_events)
              end
              if updated && previous_design && previous_design != @event.page_customization
                AuditLogger.record!(action: "event.page_customized", auditable: @event, actor: current_user,
                  before_data: { page_customization: previous_design },
                  after_data: { page_customization: @event.page_customization }, request: request)
              end
              if updated && change_type
                event_change = @event.event_changes.create!(
                  actor_user: current_user,
                  change_type: change_type,
                  reason: change_reason,
                  urgent: urgent_notice?,
                  before_data: before_data,
                  after_data: event_change_snapshot(@event),
                  occurred_at: Time.current
                )
                event_change.dispatch_notice!
              end
            end
          end
          if updated
            json = event_json(@event)
            json[:age_warnings] = age_warnings if age_warnings.any?
            render json: json
          else
            render json: { errors: @event.errors.full_messages }, status: :unprocessable_entity
          end
        rescue ActiveRecord::RecordNotUnique => e
          # The rollback already happened; report the lost link race like the
          # availability check would have, so the form shows it on the field.
          render_link_conflict(e)
        end

        # Re-runs machine translation for the event and its ticket types, for
        # example after General Translation was first configured.
        def retranslate
          outcome = Event.retranslate_with_ticket_types(@event)
          unless outcome == :queued
            message, status = Event::RETRANSLATE_REFUSALS.fetch(outcome)
            return render json: { error: message, code: outcome.to_s }, status: status
          end

          render json: { translation_status: @event.reload.translation_status }, status: :accepted
        end

        def destroy
          outcome = ActiveRecord::Base.transaction(requires_new: true) do
            Organization.lock("FOR NO KEY UPDATE").find(current_organization.id)
            locked_event = current_organization.events.lock("FOR UPDATE").find(@event.id)
            next :not_draft unless locked_event.draft?

            if locked_event.roster_import_previews.exists? || locked_event.roster_import_rows.exists?
              next :has_roster_data
            end

            locked_event.destroy!
            :destroyed
          end

          case outcome
          when :destroyed
            head :no_content
          when :not_draft
            render json: { error: "Only draft events can be deleted; archive or cancel this event instead" },
              status: :unprocessable_entity
          when :has_roster_data
            render json: {
              error: "This event has private participant import staging or retention records and cannot be deleted. Archive it instead so retention and legal holds remain enforced.",
              code: "roster_import_records_present"
            }, status: :unprocessable_entity
          end
        rescue ActiveRecord::RecordNotDestroyed, ActiveRecord::InvalidForeignKey
          render json: { error: "This event has saved history or related records and cannot be deleted. Archive it instead to keep those records." }, status: :unprocessable_entity
        end

        def publish
          transition_event(:publish)
        end

        def postpone
          transition_event(:postpone)
        end

        def resume
          transition_event(:resume)
        end

        def cancel
          preview = EventCancellationRefunds.preview(@event)
          if !params.key?(:refund_count) || !params.key?(:refund_total_cents) ||
              params[:refund_count].to_i != preview[:count] || params[:refund_total_cents].to_i != preview[:total_cents]
            return render json: { error: "Refund total changed. Review the current count and amount before cancelling.",
              preview: preview }, status: :conflict
          end
          transition_event(:cancel)
        end

        def complete
          transition_event(:complete)
        end

        def archive
          transition_event(:archive)
        end

        def clone
          return unless authorize_organization!(:manage_events)

          return render_policy_hold_refusal("copied") if @event.policy_hold?

          copy = Events::SetupCopy.new(@event)
          cloned = copy.call(title: "#{@event.title} (Copy)")
          if cloned.persisted?
            render json: event_json(cloned, include_ticket_types: true).merge(warnings: copy.warnings), status: :created
          else
            render json: { errors: cloned.errors.full_messages }, status: :unprocessable_entity
          end
        rescue ActiveRecord::RecordInvalid => e
          render json: { errors: e.record.errors.full_messages }, status: :unprocessable_content
        end

        MAX_BULK_CLONE_OCCURRENCES = 25

        def bulk_clone
          return unless authorize_organization!(:manage_events)
          return render_policy_hold_refusal("copied") if @event.policy_hold?

          raw_occurrences = params[:occurrences]
          unless raw_occurrences.is_a?(Array) && raw_occurrences.any?
            return render json: { error: "occurrences must be a non-empty array" }, status: :unprocessable_entity
          end
          if raw_occurrences.size > MAX_BULK_CLONE_OCCURRENCES
            return render json: { error: "Cannot bulk clone more than #{MAX_BULK_CLONE_OCCURRENCES} occurrences at once" },
              status: :unprocessable_entity
          end

          series = nil
          if params[:event_series_id].present?
            series = current_organization.event_series.find_by(id: params[:event_series_id])
            return render json: { error: "Event series not found" }, status: :not_found unless series
          end

          series_role = params[:series_role].presence || "regular_night"
          unless EventSeriesMembership.roles.key?(series_role.to_s)
            return render json: { error: "Invalid series_role" }, status: :unprocessable_entity
          end

          # The route event remains the default template for existing callers.
          sources = current_organization.events.where(id: raw_occurrences.filter_map do |occ|
            occ[:source_event_id].to_s if (occ.is_a?(ActionController::Parameters) || occ.is_a?(Hash)) &&
              occ[:source_event_id].to_s.match?(/\A[1-9]\d{0,18}\z/)
          end).index_by { |event| event.id.to_s }
          parsed_occurrences = []
          raw_occurrences.each_with_index do |occ, index|
            unless occ.is_a?(ActionController::Parameters) || occ.is_a?(Hash)
              return render json: { error: "Occurrence #{index + 1} must be an object" }, status: :unprocessable_entity
            end
            occ_hash = occ.respond_to?(:to_unsafe_h) ? occ.to_unsafe_h : occ.to_h
            occ_hash = occ_hash.stringify_keys
            source = occ_hash.key?("source_event_id") ? sources[occ_hash["source_event_id"].to_s] : @event
            return render json: { error: "Occurrence #{index + 1}: Event template not found" }, status: :not_found unless source
            return render_policy_hold_refusal("copied") if source.policy_hold?

            role = occ_hash.fetch("series_role", series_role).to_s
            unless EventSeriesMembership.roles.key?(role)
              return render json: { error: "Occurrence #{index + 1}: Invalid series_role" }, status: :unprocessable_entity
            end
            timezone = source.timezone.presence || "Pacific/Guam"
            parsed_occurrences << [source, role, {
              title: occ_hash["title"],
              starts_at: EventTimeParser.call(occ_hash["starts_at"], timezone: timezone),
              ends_at: EventTimeParser.call(occ_hash["ends_at"], timezone: timezone),
              doors_open_at: occ_hash["doors_open_at"].present? ? EventTimeParser.call(occ_hash["doors_open_at"], timezone: timezone) : nil
            }]
          rescue EventTimeParser::ParseError => e
            return render json: { error: "Occurrence #{index + 1}: #{e.message}" }, status: :unprocessable_entity
          end

          created = []
          copies = []
          destinations_by_source = Hash.new { |hash, id| hash[id] = [] }
          validation_errors = []

          Event.transaction do
            next_position = series ? ((series.event_series_memberships.maximum(:position) || -1) + 1) : 0
            parsed_occurrences.each_with_index do |(source, role, occurrence), index|
              copy = Events::SetupCopy.new(source)
              cloned = copy.call(occurrence)
              unless cloned.persisted?
                validation_errors << "Occurrence #{index + 1}: #{cloned.errors.full_messages.join(', ')}"
                raise ActiveRecord::Rollback
              end

              if series
                membership = series.event_series_memberships.build(
                  event: cloned,
                  role: role,
                  position: next_position
                )
                unless membership.save
                  validation_errors << "Occurrence #{index + 1}: #{membership.errors.full_messages.join(', ')}"
                  raise ActiveRecord::Rollback
                end
                next_position += 1
              end

              created << cloned
              copies << copy
              destinations_by_source[source.id] << cloned
            end
            # Every destination is still private to this transaction. Link only
            # those rows, through the normal pass association validations.
            copies.each { |copy| copy.link_pass_nights!(destinations_by_source) }
          end

          if validation_errors.any?
            return render json: { error: validation_errors.first, errors: validation_errors },
              status: :unprocessable_entity
          end

          render json: {
            created_count: created.size,
            warnings: copies.flat_map(&:warnings).uniq,
            events: created.map { |e| event_json(e, include_ticket_types: true) }
          }, status: :created
        rescue ActiveRecord::RecordNotUnique => e
          if PublicSlug.conflict?(e)
            render_link_conflict(e)
          else
            render json: { error: "Duplicate event or series membership conflict" }, status: :unprocessable_entity
          end
        rescue ActiveRecord::RecordInvalid => e
          render json: { error: e.record.errors.full_messages.first, errors: e.record.errors.full_messages },
            status: :unprocessable_entity
        end

        def generate_recurrences
          return unless authorize_organization!(:manage_events)

          count = [params[:count].to_i.clamp(1, 12), 1].max
          generated = []
          warnings = []
          validation_error = nil
          policy_hold = false

          Event.transaction do
            @event.lock!
            if @event.policy_hold?
              policy_hold = true
              next
            end
            unless @event.recurrence_rule.present?
              validation_error = "Event must have a recurrence rule"
              next
            end
            unless @event.starts_at.present? && @event.ends_at.present?
              validation_error = "Event must have start and end dates"
              next
            end

            timezone = ActiveSupport::TimeZone[@event.timezone] || ActiveSupport::TimeZone["Pacific/Guam"]
            local_start = @event.starts_at.in_time_zone(timezone)
            local_end = @event.ends_at.in_time_zone(timezone)
            local_doors = @event.doors_open_at&.in_time_zone(timezone)
            existing_starts = Event.where(recurrence_parent_id: @event.id).pluck(:starts_at)
              .compact.to_set { |ts| ts.utc.to_i }

            count.times do |i|
              occurrence_number = i + 1
              new_starts_at = advance_local_time(local_start, occurrence_number)
              new_ends_at = advance_local_time(local_end, occurrence_number)
              new_doors = local_doors ? advance_local_time(local_doors, occurrence_number) : nil

              break if @event.recurrence_end_date && new_starts_at.to_date > @event.recurrence_end_date
              next if existing_starts.include?(new_starts_at.utc.to_i)

              copy = Events::SetupCopy.new(@event)
              cloned = copy.call(
                starts_at: new_starts_at,
                ends_at: new_ends_at,
                doors_open_at: new_doors,
                recurrence_parent_id: @event.id,
                recurrence_rule: @event.recurrence_rule
              )
              raise ActiveRecord::RecordInvalid, cloned unless cloned.persisted?

              generated << cloned
              warnings.concat(copy.warnings)
              existing_starts.add(new_starts_at.utc.to_i)
            end
          end

          return render_policy_hold_refusal("repeated") if policy_hold
          return render json: { error: validation_error }, status: :unprocessable_entity if validation_error

          render json: {
            generated_count: generated.size,
            warnings: warnings.uniq,
            events: generated.map { |e| event_json(e) }
          }, status: :created
        rescue ActiveRecord::RecordInvalid => e
          render json: { error: e.record.errors.full_messages.to_sentence }, status: :unprocessable_entity
        end

        # Lets the edit form check a link name as the organizer types, using the
        # same rules the save applies (format, reserved words, current and
        # retired links of other events).
        def slug_availability
          candidate = Event.normalize_public_slug(params[:slug])
          problem = candidate == @event.slug ? nil : Event.public_slug_problem(candidate, record: @event)
          render json: {
            slug: candidate,
            available: problem.nil?,
            message: problem && "#{Event.human_attribute_name(:slug)} #{problem}"
          }
        end

        def stats
          tickets = @event.tickets
          orders = @event.orders.excluding_test_payments.where(status: [:completed, :partially_refunded, :refunded])
          financials = Commerce::LedgerTotals.call(orders)

          total_tickets_sold = tickets.where(parent_ticket_id: nil).where.not(status: :cancelled).count
          total_revenue_cents = financials[:net_cents]
          tickets_checked_in = tickets.where(status: :checked_in).count

          held_by_type = EventCapacity.direct_allocations_by_type(@event.id)
          tickets_by_type = @event.ticket_types.order(:sort_order, :id).map do |tt|
            type_tickets = tickets.where(ticket_type_id: tt.id, parent_ticket_id: nil).where.not(status: :cancelled)
            {
              name: tt.name,
              sold: type_tickets.count,
              available: tt.available_quantity,
              held: held_by_type.fetch(tt.id, 0),
              revenue_cents: ticket_type_net_revenue(tt, orders)
            }
          end

          pass_tickets = pass_tickets_summary(tickets)

          recent_orders = orders.order(created_at: :desc).limit(10).map do |order|
            {
              id: order.id,
              buyer_name: order.buyer_name,
              buyer_email: order.public_buyer_email,
              ticket_count: order.tickets.where(parent_ticket_id: nil).count,
              total_cents: order.total_cents,
              status: order.status,
              refunded_cents: order.refunded_cents,
              refundable_cents: order.refundable_cents,
              created_at: order.created_at
            }
          end

          analytics = EventSalesAnalytics.call(@event)
          admission_counts = @event.re_entry_enabled? ? Admissions::Counts.call(event: @event) : {}
          render json: {
            total_tickets_sold: total_tickets_sold,
            total_revenue_cents: total_revenue_cents,
            financials: financials,
            tickets_checked_in: tickets_checked_in,
            live_headcount: admission_counts[:live_headcount],
            currently_inside: admission_counts[:currently_inside],
            exits_count: admission_counts[:exits],
            re_entries_count: admission_counts[:re_entries],
            untracked_pre_re_entry_admits: admission_counts[:untracked_pre_re_entry_admits] || 0,
            headcount_by_day: admission_counts[:headcount_by_day] || [],
            tickets_by_type: tickets_by_type,
            inventory_allocations: OrganizationAuthorization.allowed?(user: current_user, organization: current_organization,
              permission: :manage_inventory, event: @event) ? @event.inventory_allocations.order(:id).map(&:report) : [],
            pass_tickets: pass_tickets,
            recent_orders: recent_orders,
            marketplace_funnel: @event.marketplace_funnel_events.group(:stage).count,
            acquisition_sources: @event.orders.joins(:acquisition_attribution)
              .group("acquisition_attributions.source", "acquisition_attributions.medium", "acquisition_attributions.campaign")
              .count.map { |(source, medium, campaign), count|
                { source: source, medium: medium, campaign: campaign, orders: count }
              }
          }.merge(analytics)
        end

        def ticket_type_net_revenue(ticket_type, settled_orders)
          items = OrderItem.where(order_id: settled_orders.select(:id), ticket_type_id: ticket_type.id)
          charged = items.sum(:subtotal_cents) + items.sum(:fee_cents) + items.sum(:tax_cents) - items.sum(:discount_cents)
          refunded = RefundItem.joins(:refund)
            .where(order_item_id: items.select(:id), refunds: { status: Refund.statuses[:succeeded] })
            .sum(:amount_cents)
          charged - refunded
        end

        def pass_tickets_summary(tickets)
          payment_mode = SiteSetting.instance.payment_mode
          children = tickets.where.not(parent_ticket_id: nil)
            .includes(:ticket_type, :inventory_retention, :pending_refund_tickets,
              { parent_ticket: [:pending_refund_tickets, :inventory_retention] }, { order: [:disputes, :refunds, :payments] })
            .to_a
          by_type = children.group_by(&:ticket_type)
            .sort_by { |tt, _| [tt.sort_order || 0, tt.id] }
            .map do |tt, type_children|
              {
                name: tt.name,
                eligible: type_children.count { |t| pass_child_eligible?(t, payment_mode: payment_mode) },
                checked_in: type_children.count(&:checked_in?),
                revenue_cents: 0
              }
            end
          {
            eligible: children.count { |t| pass_child_eligible?(t, payment_mode: payment_mode) },
            checked_in: children.count(&:checked_in?),
            by_type: by_type
          }
        end

        def pass_child_eligible?(ticket, payment_mode:)
          !ticket.cancelled? && !ticket.transferred? && !ticket.inventory_retained? &&
            !ticket.parent_ticket&.inventory_retained? && !ticket.parent_ticket&.cancelled? &&
            !ticket.order.ticket_access_blocked? && !ticket.refund_pending? &&
            ticket.order.ticket_fulfilled?(payment_mode: payment_mode)
        end

        def attendees
          active_only = params[:active_only] == "true"
          return unless !active_only || @can_view_attendees || authorize_organization!(:view_attendees, event: @event)

          query = OrganizerSalesQuery.new(event: @event, params: params, attendee_access: @can_view_attendees, active_only: active_only)
          pagy, records = paginate(query.relation, items: params.fetch(:per_page, 25).to_i.clamp(1, 100))
          can_view_finance = OrganizationAuthorization.allowed?(user: current_user, organization: current_organization,
            permission: :view_finance, event: @event)
          can_manage_events = OrganizationAuthorization.allowed?(user: current_user, organization: current_organization,
            permission: :manage_events, event: @event)
          records = records.includes(*attendee_preloads(query.view)).to_a
          answers = EventReportRegistrations::Inline.new(records) if @can_view_attendees
          required_waivers_by_event = @can_view_attendees ? Waivers::TicketStatus.required_waivers_by_event_for_event(@event) : {}
          has_any_waivers = @can_view_attendees && (
            required_waivers_by_event.any? ||
            @event.event_waivers.exists? ||
            WaiverAcceptance.joins(:order, :event_waiver)
              .where("orders.event_id = :event_id OR event_waivers.event_id = :event_id", event_id: @event.id).exists?
          )
          rows = records.map do |record|
            if record.is_a?(Order)
              attendee_order_row(record, can_view_finance, answers)
            else
              attendee_ticket_row(record, answers, required_waivers_by_event: required_waivers_by_event,
                can_export_waivers: can_manage_events)
            end
          end
          payload = { attendees: rows, meta: pagination_meta(pagy), has_waivers: has_any_waivers }
          if active_only
            questions = EventReportRegistrations.new(event: @event, tickets: query.relation).questions
            payload[:registration_questions] = questions.map { |question| { question_id: question.id, prompt: question.prompt, kind: question.kind } }
          end
          response.headers["Cache-Control"] = "no-store"
          render json: payload
        rescue OrganizerSalesQuery::InvalidFilter => error
          render json: { error: error.message }, status: :unprocessable_entity
        end

        private

        def allow_scanner_link_context?
          action_name == "show" || (action_name == "index" && params[:purpose] == "scan")
        end

        def event_permissions_for(event)
          (@event_permission_maps ||= {})[event.id] ||= OrganizationAuthorization.permissions_for(
            user: current_user, organization: current_organization, event: event
          )
        end

        def scanner_only_event_view?(event)
          event_permissions_for(event).none? do |permission, allowed|
            allowed && !SCANNER_LEVEL_PERMISSIONS.include?(permission)
          end
        end

        def org_wide_event_viewer?
          return @org_wide_event_viewer if defined?(@org_wide_event_viewer)

          @org_wide_event_viewer = OrganizationAuthorization.org_wide_event_viewer?(
            user: current_user, organization: current_organization
          )
        end

        def preload_accessible_included_event_ids(events)
          return if org_wide_event_viewer?

          candidate_ids = events.flat_map do |ev|
            ev.ticket_types.flat_map { |tt| tt.ticket_type_included_events.map(&:included_event_id) }
          end.uniq
          @accessible_included_event_ids = candidate_ids.empty? ? Set.new :
            OrganizationAuthorization.accessible_events(user: current_user, organization: current_organization)
              .where(id: candidate_ids).pluck(:id).to_set
        end

        # The pause reason names the cancelled night; a member who cannot see
        # every night in the pass gets the generic reason instead.
        # The stored reason names the cancelled night, which may no longer be
        # one of the pass's included nights, so only members who can see every
        # event in the organization get it; everyone else gets a generic one.
        def visible_pause_reason(ticket_type)
          reason = ticket_type.sales_pause_reason
          return reason if reason.blank? || org_wide_event_viewer?

          Passes::NightRefunds::GENERIC_PAUSE_REASON
        end

        def visible_included_event_links(sorted_links)
          return sorted_links if sorted_links.empty? || org_wide_event_viewer?

          visible_ids = if defined?(@accessible_included_event_ids)
            @accessible_included_event_ids
          else
            candidate_ids = sorted_links.map(&:included_event_id).uniq
            OrganizationAuthorization.accessible_events(user: current_user, organization: current_organization)
              .where(id: candidate_ids).pluck(:id).to_set
          end
          sorted_links.select { |link| visible_ids.include?(link.included_event_id) }
        end

        def scanner_event_json(event)
          {
            id: event.id,
            organization_id: event.organization_id,
            organization_name: event.organization&.name,
            permissions: event_permissions_for(event),
            title: event.title,
            slug: event.slug,
            venue_name: event.venue_name,
            starts_at: event.starts_at,
            ends_at: event.ends_at,
            doors_open_at: event.doors_open_at,
            timezone: event.timezone,
            status: event.status,
            re_entry_mode: event.re_entry_mode,
            re_entry_max_count: event.re_entry_max_count,
            re_entry_cutoff_time: event.re_entry_cutoff_time,
            re_entry_cooldown_minutes: event.re_entry_cooldown_minutes,
            re_entry_rollover_hour: event.re_entry_rollover_hour
          }
        end

        def attendee_preloads(view)
          if view == "orders"
            [:order_items, { tickets: :ticket_type }]
          else
            [:ticket_type, { order: [:payments, *(@can_view_attendees ? [:waiver_acceptances] : [])] },
              *(@can_view_attendees ? [
                :pricing_tier, :order_item, :waiver_acceptances, :waiver_signing_links, :child_tickets,
                { parent_ticket: [:waiver_acceptances, :waiver_signing_links] }
              ] : [])]
          end
        end

        def attendee_order_row(order, can_view_finance, answers)
          item_label = if order.tickets.any?
            order.tickets.map { |ticket| ticket.ticket_type.name }.uniq.join(", ")
          else
            order.order_items.map(&:name).uniq.join(", ")
          end
          row = { id: order.id, order_number: order.reference,
            ticket_type: item_label,
            status: order.status, sales_status_label: OrganizerTicketSalesStatus.label(order.status),
            purchase_date: order.completed_at || order.created_at, channel: FinanceExports.channel(order),
            ticket_count: order.tickets.size, checked_in_count: order.tickets.count(&:checked_in?) }
          if @can_view_attendees
            row.merge!(attendee_name: order.buyer_name, attendee_email: order.public_buyer_email,
              checked_in_at: order.tickets.filter_map(&:checked_in_at).max,
              registration_answers: answers.for_order(order))
          end
          row[:amount_cents] = order.total_cents if can_view_finance
          row
        end

        def attendee_ticket_row(ticket, answers, required_waivers_by_event: {}, can_export_waivers: false)
          order = ticket.order
          sales_status = OrganizerTicketSalesStatus.for(ticket, event_cancelled: @event.cancelled?)
          row = { id: ticket.id, ticket_type: ticket.ticket_type.name, status: ticket.status, sales_status: sales_status,
            sales_status_label: OrganizerTicketSalesStatus.label(sales_status), order_id: order.id, order_number: order.reference,
            purchase_date: order.completed_at || order.created_at, channel: FinanceExports.channel(order), test_payment: order.test_payment? }
          if @can_view_attendees
            waiver_info = Waivers::TicketStatus.for(
              ticket,
              required_waivers_by_event: required_waivers_by_event,
              include_active_link: true
            )
            row.merge!(attendee_name: ticket.attendee_name,
              attendee_email: [ticket.holder_email, ticket.attendee_email].find { |email| email.present? && !MessageDelivery.roster_placeholder_email?(email) },
              buyer_name: order.buyer_name, checked_in_at: ticket.checked_in_at,
              pricing_tier: ticket.order_item&.tier_name.presence || ticket.pricing_tier&.name,
              order_status_label: OrganizerTicketSalesStatus.label(order.status),
              registration_answers: answers.for_ticket(ticket),
              waiver_status: waiver_info.status,
              waiver_acceptance_ids: can_export_waivers ? waiver_info.acceptances.map(&:id) : [],
              waiver_signed_at: waiver_info.acceptances.filter_map(&:accepted_at).max,
              waiver_link_recipient: waiver_info.active_link&.recipient_email ||
                ticket.attendee_email.presence ||
                order.public_buyer_email)
          end
          row
        end

        # Optional narrowing used by the door scanner to find its default event
        # across pages. Filters apply after access scoping, so they never widen
        # what the caller may see; unknown values are ignored.
        def filter_and_order_index(events)
          events = events.where(status: params[:status]) if Event.statuses.key?(params[:status].to_s)
          ends_after = index_time_param(:ends_after)
          events = events.where("COALESCE(events.ends_at, events.starts_at) >= ?", ends_after) if ends_after
          case params[:order]
          when "starts_at" then events.reorder(Arel.sql("events.starts_at ASC NULLS LAST, events.id ASC"))
          when "-starts_at" then events.reorder(Arel.sql("events.starts_at DESC NULLS LAST, events.id DESC"))
          else events
          end
        end

        def index_time_param(key)
          Time.zone.iso8601(params[key].to_s) if params[key].present?
        rescue ArgumentError
          nil
        end

        def transition_event(action)
          EventLifecycle.call(event: @event, action: action, actor: current_user, reason: params[:reason],
            urgent_notice: urgent_notice?,
            expected_refund_count: action == :cancel ? params[:refund_count].to_i : nil,
            expected_refund_total_cents: action == :cancel ? params[:refund_total_cents].to_i : nil)
          render json: event_json(@event.reload, include_ticket_types: true)
        rescue EventLifecycle::TransitionError => e
          render json: { error: e.message, publish_checklist: e.checklist }, status: :unprocessable_entity
        end

        def render_link_conflict(error)
          raise error unless PublicSlug.conflict?(error)

          render json: { errors: [Event.public_slug_taken_message] }, status: :unprocessable_entity
        end

        def set_event
          @event = find_organization_event(params[:id])
          return unless @event

          if action_name == "cancellation_refunds"
            allowed = [:manage_events, :view_finance].any? do |permission|
              OrganizationAuthorization.allowed?(user: current_user, organization: current_organization,
                permission: permission, event: @event)
            end
            render json: { error: "You do not have permission to perform this action" }, status: :forbidden unless allowed
          else
            permissions_for_action.each do |permission|
              return unless authorize_organization!(permission, event: @event)
            end
          end
        end

        def permissions_for_action
          case action_name
          when "show" then [:view_events]
          when "stats" then [:view_finance]
          when "cancel" then [:manage_events, :refund]
          when "retry_cancellation_refunds", "mark_cash_refunded" then [:refund]
          when "attendees" then
            @can_view_attendees = OrganizationAuthorization.allowed?(user: current_user,
              organization: current_organization, permission: :view_attendees, event: @event)
            [@can_view_attendees ? :view_attendees : :view_finance]
          when "update", "slug_availability", "retranslate" then [:edit_event_content]
          else [:manage_events]
          end
        end

        def urgent_notice?
          ActiveModel::Type::Boolean.new.cast(params[:urgent_notice]) == true
        end

        AGE_RESTRICTION_DIGITS = /\A\d+\z/

        # Returns the enum key ("all_ages", ...) the model would store, or nil.
        def normalize_age_restriction(raw)
          value = raw.is_a?(String) && raw.match?(AGE_RESTRICTION_DIGITS) ? raw.to_i : raw
          cast = Event.type_for_attribute("age_restriction").cast(value).to_s
          Event.age_restrictions.key?(cast) ? cast : nil
        end

        def event_params
          permitted = params.permit(
            :title, :slug, :description, :short_description, :cover_image_url,
            :venue_id, :venue_name, :venue_address, :venue_city,
            :latitude, :longitude, :getting_there_notes, :map_location,
            :starts_at, :ends_at, :doors_open_at, :timezone,
            :category, :age_restriction, :max_capacity,
            :recurrence_rule, :recurrence_end_date, :show_attendees,
            :fee_policy, :buyer_fee_percent, :transfers_enabled,
            :re_entry_mode, :re_entry_max_count, :re_entry_cutoff_time, :re_entry_cooldown_minutes,
            supported_locales: [],
            localized_content: AppLocale::ORGANIZER_CONTENT_LOCALES.index_with { Event::CONTENT_FIELDS },
            page_customization: {}
          )
          if params.key?(:box_office_locations)
            raw_locations = params[:box_office_locations]
            permitted[:box_office_locations] = if raw_locations.is_a?(Array)
              raw_locations.map do |entry|
                if entry.is_a?(ActionController::Parameters) || entry.is_a?(Hash)
                  entry_hash = entry.is_a?(ActionController::Parameters) ? entry.permit(:name, :admits_at_door).to_h : entry.slice("name", :name, "admits_at_door", :admits_at_door)
                  entry_hash.stringify_keys
                else
                  entry
                end
              end
            elsif raw_locations.is_a?(ActionController::Parameters)
              {} # Preserve the invalid object shape for model validation.
            else
              raw_locations
            end
          end
          permitted
        end

        def parsed_event_params(parse_times: true, resolve_map_location: true)
          attributes = event_params.to_h
          # An empty link field keeps the current link instead of clearing it.
          attributes.delete("slug") if attributes.key?("slug") && attributes["slug"].blank?
          if parse_times
            parse_schedule_times!(attributes, timezone: attributes["timezone"].presence || @event&.timezone || "Pacific/Guam")
          end
          %w[re_entry_max_count re_entry_cooldown_minutes re_entry_cutoff_time].each do |key|
            attributes[key] = nil if attributes.key?(key) && attributes[key].blank?
          end
          if attributes.key?("re_entry_cutoff_time") && attributes["re_entry_cutoff_time"].present?
            attributes["re_entry_cutoff_time"] = attributes["re_entry_cutoff_time"].to_s.strip
          end
          map_location = attributes.delete("map_location")
          if resolve_map_location && map_location.present?
            parsed = MapLocationParser.call(map_location)
            raise ActionController::BadRequest, parsed.error unless parsed.success?

            attributes["latitude"] = parsed.latitude
            attributes["longitude"] = parsed.longitude
          end
          %w[latitude longitude getting_there_notes].each do |key|
            attributes[key] = nil if attributes.key?(key) && attributes[key].is_a?(String) && attributes[key].strip.empty?
          end
          attributes
        end

        def parse_schedule_times!(attributes, timezone:)
          %w[starts_at ends_at doors_open_at].each do |key|
            attributes[key] = EventTimeParser.call(attributes[key], timezone: timezone) if attributes.key?(key)
          end
        rescue EventTimeParser::ParseError => e
          raise ActionController::BadRequest, e.message
        end

        # Buyers hear about schedule and venue edits to a published or
        # postponed event. A schedule edit (which may also move the venue) is
        # "rescheduled"; a venue-only edit is "venue_changed".
        def buyer_visible_change(attributes)
          return unless @event.published? || @event.postponed?
          return "rescheduled" if schedule_change?(attributes)

          "venue_changed" if venue_change?(attributes)
        end

        def schedule_change?(attributes)
          %w[starts_at ends_at doors_open_at].any? do |attribute|
            attributes.key?(attribute) && @event.public_send(attribute) != attributes[attribute]
          end
        end

        # Compare what buyers see. Choosing a saved venue copies its details
        # (Event#copy_venue_details) and clears any old event-level pin unless
        # new coordinates are explicitly provided. Adding a first pin or first
        # getting-there notes when none existed does not trigger a venue-changed notice.
        def venue_change?(attributes)
          venue_keys = %w[venue_id venue_name venue_address venue_city latitude longitude getting_there_notes]
          return false unless (attributes.keys & venue_keys).any?

          venue_switched = attributes["venue_id"].present? && attributes["venue_id"].to_s != @event.venue_id.to_s
          venue = Venue.find_by(id: attributes["venue_id"]) if venue_switched

          explicit_lat = attributes.key?("latitude") &&
            VenueDirections.format_coord(attributes["latitude"]) != VenueDirections.format_coord(@event.latitude)
          explicit_lng = attributes.key?("longitude") &&
            VenueDirections.format_coord(attributes["longitude"]) != VenueDirections.format_coord(@event.longitude)

          proposed_lat, proposed_lng = if venue && !explicit_lat && !explicit_lng
            [nil, nil]
          else
            [
              attributes.key?("latitude") ? attributes["latitude"] : @event.latitude,
              attributes.key?("longitude") ? attributes["longitude"] : @event.longitude
            ]
          end

          proposed_venue = venue || @event.venue
          proposed_name = venue ? venue.name : attributes.fetch("venue_name", @event.venue_name)
          proposed_address = venue ? venue.address : attributes.fetch("venue_address", @event.venue_address)
          proposed_city = venue ? venue.village : attributes.fetch("venue_city", @event.venue_city)
          proposed_notes = attributes.key?("getting_there_notes") ? attributes["getting_there_notes"] : @event.getting_there_notes

          proposed_event = Event.new(
            venue: proposed_venue,
            venue_name: proposed_name,
            venue_address: proposed_address,
            venue_city: proposed_city,
            latitude: proposed_lat,
            longitude: proposed_lng,
            getting_there_notes: proposed_notes
          )
          proposed_public = VenueDirections.public_location(proposed_event)
          current_public = VenueDirections.public_location(@event)

          before_snapshot = {
            "venue_name" => @event.venue_name,
            "venue_address" => @event.venue_address,
            "venue_city" => @event.venue_city,
            "latitude" => current_public&.latitude,
            "longitude" => current_public&.longitude,
            "getting_there_notes" => current_public&.getting_there_notes
          }
          after_snapshot = {
            "venue_name" => proposed_name,
            "venue_address" => proposed_address,
            "venue_city" => proposed_city,
            "latitude" => proposed_public&.latitude,
            "longitude" => proposed_public&.longitude,
            "getting_there_notes" => proposed_public&.getting_there_notes
          }

          EventChange.changed_snapshot_keys(before_snapshot, after_snapshot).include?("venue")
        end

        def event_change_snapshot(event)
          public_loc = VenueDirections.public_location(event)
          {
            status: event.status,
            publicly_visible: event.publicly_visible?,
            starts_at: event.starts_at&.iso8601,
            ends_at: event.ends_at&.iso8601,
            doors_open_at: event.doors_open_at&.iso8601,
            venue_name: event.venue_name,
            venue_address: event.venue_address,
            venue_city: event.venue_city,
            latitude: public_loc&.latitude,
            longitude: public_loc&.longitude,
            getting_there_notes: public_loc&.getting_there_notes
          }
        end

        # A copy would not carry the hold, so it could be published and sold.
        def render_policy_hold_refusal(verb)
          render json: { error: "HåfaPass has placed a policy hold on this event, so it cannot be #{verb}. " \
            "Contact HåfaPass support to resolve the hold first." }, status: :unprocessable_entity
        end

        def advance_local_time(value, occurrence_number)
          case @event.recurrence_rule
          when "weekly" then value.advance(weeks: occurrence_number)
          when "biweekly" then value.advance(weeks: occurrence_number * 2)
          when "monthly" then value.advance(months: occurrence_number)
          else raise ActionController::BadRequest, "Unsupported recurrence rule"
          end
        end

        def event_json(event, include_ticket_types: false)
          json = {
            id: event.id,
            organization_id: event.organization_id,
            organization_name: event.organization&.name,
            permissions: event_permissions_for(event),
            title: event.title,
            slug: event.slug,
            custom_slug: event.custom_slug,
            slug_follows_title: event.slug_follows_title?,
            ever_published: event.ever_published?,
            partner_links_count: partner_links_count_for(event),
            description: event.description,
            short_description: event.short_description,
            cover_image_url: event.cover_image_url,
            page_customization: event.page_customization,
            image_asset_host: S3Service.public_asset_host,
            seller: SellerIdentity.for_event(event, platform_name: listing_settings.platform_name).as_json,
            service_fee_includes_processing: listing_settings.platform_bears_processing?,
            venue_name: event.venue_name,
            venue_address: event.venue_address,
            venue_city: event.venue_city,
            venue_id: event.venue_id,
            latitude: event.latitude&.to_f,
            longitude: event.longitude&.to_f,
            effective_latitude: event.effective_latitude&.to_f,
            effective_longitude: event.effective_longitude&.to_f,
            getting_there_notes: event.getting_there_notes,
            starts_at: event.starts_at,
            ends_at: event.ends_at,
            doors_open_at: event.doors_open_at,
            timezone: event.timezone,
            status: event.status,
            publicly_visible: event.publicly_visible?,
            organizer_verification_status: event.organizer_profile.verification_status,
            policy_hold_scope: event.policy_hold_scope,
            category: event.category,
            category_label: event.category_label,
            age_restriction: event.age_restriction,
            max_capacity: event.max_capacity,
            is_featured: event.is_featured,
            published_at: event.published_at,
            can_create_events: OrganizationAuthorization.allowed?(user: current_user,
              organization: current_organization, permission: :manage_events),
            recurrence_rule: event.recurrence_rule,
            recurrence_parent_id: event.recurrence_parent_id,
            recurrence_end_date: event.recurrence_end_date,
            show_attendees: event.show_attendees,
            fee_policy: event.fee_policy,
            buyer_fee_percent: event.buyer_fee_percent,
            transfers_enabled: event.transfers_available?,
            re_entry_mode: event.re_entry_mode,
            re_entry_max_count: event.re_entry_max_count,
            re_entry_cutoff_time: event.re_entry_cutoff_time,
            re_entry_cooldown_minutes: event.re_entry_cooldown_minutes,
            re_entry_rollover_hour: event.re_entry_rollover_hour,
            assigned_seating: event.assigned_seating?,
            live_money_proof_candidate: event.live_money_proof_candidate?,
            online_door_card_enabled: event.online_door_card_available?,
            box_office_locations: event.effective_box_office_locations,
            box_office_admit_window: event.admit_now_window&.then { |window|
              now = Time.current
              {
                opens_at: window[:opens_at].iso8601,
                closes_at: window[:closes_at].iso8601,
                server_now: now.iso8601(3),
                open: event.admit_now_open?(at: now)
              }
            },
            policy_hold: event.policy_hold_summary,
            sales_status: event.sales_status(context: (@sales_context ||= Event.sales_context)),
            supported_locales: event.supported_locales,
            localized_content: event.localized_content,
            translation_status: event.translation_status,
            automatic_translation_available: GtTranslationService.enabled?,
            localized_content_stale: event.stale_localized_content,
            created_at: event.created_at,
            updated_at: event.updated_at
          }

          json[:publish_checklist] = event.publish_checklist(
            organizer_agreement: listing_organizer_agreement,
            pass_committed: @pass_committed_by_event_id ? @pass_committed_by_event_id.fetch(event.id, 0) : nil
          )
          json[:state_history] = event.event_state_changes.order(occurred_at: :desc).limit(20).map do |change|
            {
              action: change.action,
              from_status: change.from_status,
              to_status: change.to_status,
              reason: change.reason,
              occurred_at: change.occurred_at
            }
          end

          if include_ticket_types
            ticket_types = event.ticket_types.loaded? ? event.ticket_types.sort_by { |type| [type.sort_order || 0, type.id] } :
              event.ticket_types.includes(:pricing_tiers, ticket_type_included_events: :included_event).order(:sort_order, :id)
            if !org_wide_event_viewer? && !defined?(@accessible_included_event_ids)
              candidate_ids = ticket_types.flat_map { |tt| tt.ticket_type_included_events.map(&:included_event_id) }.uniq
              @accessible_included_event_ids = candidate_ids.empty? ? Set.new :
                OrganizationAuthorization.accessible_events(user: current_user, organization: current_organization)
                  .where(id: candidate_ids).pluck(:id).to_set
            end
            json[:ticket_types] = ticket_types.map do |tt|
              price = tt.current_price_cents
              fee = Commerce::ServiceFee.for_event(event, price, terms: listing_fee_terms)
              available = if @allocated_by_type
                tt.available_quantity(at: @inventory_snapshot_at, allocated_quantity: @allocated_by_type.fetch(tt.id, 0))
              else
                tt.available_quantity
              end
              sorted_links = visible_included_event_links(tt.ticket_type_included_events.sort_by { |link| [link.position, link.id] })
              {
                id: tt.id,
                name: tt.name,
                description: tt.description,
                price_cents: tt.price_cents,
                current_price_cents: price,
                all_in_price_cents: fee.all_in_price_cents,
                service_fee_cents: fee.buyer_fee_cents,
                regular_all_in_price_cents: Commerce::ServiceFee.for_event(event, tt.price_cents, terms: listing_fee_terms).all_in_price_cents,
                quantity_remaining: available,
                on_sale: tt.on_sale?,
                sales_paused_at: tt.sales_paused_at,
                sales_pause_reason: visible_pause_reason(tt),
                quantity_available: tt.quantity_available,
                quantity_sold: tt.quantity_sold,
                door_allocation: tt.door_allocation,
                door_sold_quantity: tt.door_sold_quantity,
                door_held_quantity: tt.door_held_quantity,
                door_available_quantity: tt.door_available_quantity(public_quantity: available),
                max_per_order: tt.max_per_order,
                max_per_buyer: tt.max_per_buyer,
                visibility: tt.visibility,
                attendee_info_mode: tt.attendee_info_mode,
                age_restriction_override: tt.age_restriction_override,
                admissions_per_night: tt.admissions_for_pass,
                pass_transfer_cap: tt.pass_transfer_cap,
                door_check_mode: tt.door_check_mode,
                door_alert_label: tt.door_alert_label,
                door_instructions: tt.door_instructions,
                scanner_show_buyer: tt.scanner_show_buyer,
                sales_start_at: tt.sales_start_at,
                sales_end_at: tt.sales_end_at,
                is_pass: tt.is_pass?,
                included_event_ids: sorted_links.map(&:included_event_id),
                included_events: sorted_links.filter_map do |link|
                  link.included_event && Passes::TicketPayload.included_event_json(
                    link.included_event,
                    ticket_type: tt,
                    policy_approval: age_policy_approval
                  )
                end
              }
            end
          end

          json
        end

        def age_policy_approval
          @age_policy_approval ||= AgeRestrictions::Resolver.read_only_policy_approval
        end

        def add_box_office_ticket_limits(json)
          passes = json[:ticket_types].select { |type| type[:is_pass] }
          links_by_type = TicketTypeIncludedEvent.where(ticket_type_id: passes.pluck(:id)).pluck(:ticket_type_id, :included_event_id)
            .group_by(&:first)
          nights = Event.where(id: links_by_type.values.flatten(1).map(&:last)).includes(:organization).to_a
          eligible_nights = nights.select(&:eligible_pass_night?)
          remaining = EventCapacity.remaining_for_events([@event, *eligible_nights])
          waivers = EventWaiver.published.where(required: true, event_id: [@event.id, *eligible_nights.map(&:id)])
            .group_by(&:event_id)
          json[:box_office_capacity_remaining] = remaining[@event.id]

          windows = nights.each_with_object({}) do |night, result|
            next unless Admissions::BoxOfficeAdmitter.eligible_night?(night, actor: current_user)

            window = night.admit_now_window
            next unless window

            result[night.id] = { event_id: night.id, title: night.title, **window.transform_values { |time| time.iso8601 } }
          end
          type_ids_by_night = Hash.new { |hash, id| hash[id] = [] }
          json[:ticket_types].each do |type|
            night_ids = links_by_type.fetch(type[:id], []).map(&:last)
            waiver_events = [@event.id, *night_ids]
            type[:box_office_waiver_required] = waiver_events.any? do |id|
              Array(waivers[id]).any? { |waiver| waiver.applies_to_ticket_type?(type[:id]) }
            end
            next unless type[:is_pass]

            type[:box_office_admit_windows] = type[:included_event_ids].filter_map { |id| windows[id] }
            night_limits = night_ids.filter_map do |id|
              next unless remaining.key?(id)

              type_ids_by_night[id] << type[:id]
              remaining.fetch(id) / type[:admissions_per_night]
            end
            type[:box_office_pass_capacity_remaining] = night_limits.min
          end
          # Report shared stock without exposing IDs or details of nights the seller can't view.
          json[:box_office_pass_capacity_groups] = type_ids_by_night.map do |id, type_ids|
            { ticket_type_ids: type_ids, remaining: remaining.fetch(id) }
          end
        end

        def box_office_held_inventory
          @event.inventory_allocations.box_office.group(:ticket_type_id, :sales_location)
            .sum(Arel.sql(InventoryAllocation.unassigned_sql(Time.current)))
            .each_with_object({}) do |((type_id, location), remaining), by_type|
              (by_type[type_id] ||= []) << { sales_location: location, remaining_quantity: remaining.to_i }
            end
        end

        def partner_links_count_for(event)
          return @partner_links_counts_by_event_id.fetch(event.id, 0) if @partner_links_counts_by_event_id

          event.promoters.count
        end

        def listing_settings
          @listing_settings ||= SiteSetting.instance
        end

        def listing_fee_terms
          @listing_fee_terms ||= Commerce::ServiceFee.terms(listing_settings)
        end

        def listing_organizer_agreement
          @listing_organizer_agreement ||= PolicyRegistry.organizer_agreement
        end
      end
    end
  end
end
