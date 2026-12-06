# frozen_string_literal: true

class PrivacyExternalCleanupSettler
  MIN_PROVIDER_BUDGET_SECONDS = 1.0
  MAX_PROVIDER_TIMEOUT_SECONDS = 10.0
  MAX_PROVIDER_OPEN_TIMEOUT_SECONDS = 3.0
  PROVIDER_BUDGET_SAFETY_MARGIN_SECONDS = 0.1
  TRANSPORT_UNCERTAIN_ERRORS = [
    Timeout::Error,
    Net::OpenTimeout,
    Net::ReadTimeout,
    SocketError,
    IOError,
    EOFError,
    Errno::ECONNRESET,
    Errno::ECONNREFUSED,
    Errno::ETIMEDOUT,
    Errno::EPIPE,
    Seahorse::Client::NetworkingError
  ].freeze

  def self.settle_initial!(privacy_request:, actor:)
    new(privacy_request, mode: :initial, actor: actor).call
  end

  def self.retry!(privacy_request:, actor:, request: nil)
    new(privacy_request, mode: :manual_retry, actor: actor, request: request).call
  end

  def self.external_manual_steps_for(targets)
    steps = []
    s3_targets = targets.select { |t| t.target_kind == "s3_upload" }
    clerk_targets = targets.select { |t| t.target_kind == "clerk_user" }

    steps << PrivacyRequest::EXTERNAL_CLEANUP_PROTECTED_S3_STEP if s3_targets.any? { |t| t.status == "held" }
    steps << PrivacyRequest::EXTERNAL_CLEANUP_S3_STEP if s3_targets.any? { |t| t.unresolved? && t.status != "held" }
    steps << PrivacyRequest::EXTERNAL_CLEANUP_CLERK_STEP if clerk_targets.any?(&:unresolved?)
    steps
  end

  def self.recompute_manual_steps(current_result:, targets:)
    existing = Array(current_result.is_a?(Hash) ? current_result["manual_steps"] : nil).map(&:to_s).reject(&:blank?).uniq
    active_external = external_manual_steps_for(targets)
    stale_external = removable_external_steps_for(targets) - active_external

    ((existing - stale_external) | active_external).uniq
  end

  def self.recompute_pending_external_steps(current_result:, targets:)
    return [] unless current_result.is_a?(Hash) && current_result.key?("pending_external_cleanup_steps")

    existing_pending = Array(current_result["pending_external_cleanup_steps"]).map(&:to_s).reject(&:blank?).uniq
    active_external = external_manual_steps_for(targets)
    stale_external = removable_external_steps_for(targets) - active_external
    ((existing_pending - stale_external) | active_external).uniq
  end

  def self.sync_pending_external_steps(result_hash, targets:)
    return result_hash unless result_hash.is_a?(Hash) && result_hash.key?("pending_external_cleanup_steps")

    synced = recompute_pending_external_steps(current_result: result_hash, targets: targets)
    if synced.any?
      result_hash.merge("pending_external_cleanup_steps" => synced)
    else
      result_hash.except("pending_external_cleanup_steps")
    end
  end

  def self.removable_external_steps_for(targets)
    removable = []
    removable << PrivacyRequest::EXTERNAL_CLEANUP_CLERK_STEP if targets.any? { |t| t.target_kind == "clerk_user" }
    if targets.any? { |t| t.target_kind == "s3_upload" }
      removable << PrivacyRequest::EXTERNAL_CLEANUP_S3_STEP
      removable << PrivacyRequest::EXTERNAL_CLEANUP_PROTECTED_S3_STEP
    end
    removable
  end
  private_class_method :removable_external_steps_for

  def initialize(privacy_request, mode:, actor:, request: nil)
    @request = privacy_request
    @mode = mode
    @actor = actor
    @http_request = request
  end

  def call
    claim = claim_lease!
    return claim unless claim[:claimed]

    lease_token = claim.fetch(:lease_token)
    deadline = claim.fetch(:deadline)
    target_ids = claim.fetch(:target_ids)
    attempted_summaries = []
    aborted_reason = nil
    lease_lost = false
    active_target_id = nil

    begin
      target_ids.each do |target_id|
        active_target_id = target_id
        prep = prepare_target_attempt!(target_id: target_id, lease_token: lease_token, deadline: deadline)
        case prep[:action]
        when :lease_lost
          lease_lost = true
          break
        when :aborted
          aborted_reason = prep[:reason]
          break
        when :skip
          attempted_summaries << prep[:summary] if prep[:summary]
          next
        when :execute
          outcome = execute_provider_io!(prep.fetch(:work_item), deadline: deadline)
          settlement = settle_target_outcome!(
            target_id: target_id,
            lease_token: lease_token,
            work_item: prep.fetch(:work_item),
            outcome: outcome
          )
          case settlement[:action]
          when :lease_lost
            lease_lost = true
            break
          when :aborted
            aborted_reason = settlement[:reason]
            break
          when :recorded
            attempted_summaries << settlement[:summary] if settlement[:summary]
          end
        end
      end
    rescue StandardError
      release_lease_on_error!(
        lease_token: lease_token,
        interrupted_target_id: active_target_id,
        attempted_summaries: attempted_summaries
      )
      raise
    end

    finalize_run!(
      lease_token: lease_token,
      attempted_summaries: attempted_summaries,
      aborted_reason: aborted_reason,
      lease_lost: lease_lost
    )
  end

  private

  def initial_mode?
    @mode == :initial
  end

  def manual_retry_mode?
    @mode == :manual_retry
  end

  def claim_lease!
    result = nil
    LegalHold.with_retention_lock do
      @request.with_lock("FOR UPDATE") do
        now = Time.current
        targets = @request.external_cleanup_targets.order(:id).lock("FOR UPDATE").to_a
        unresolved = targets.select(&:unresolved?)

        validate_case_authorization!(targets: targets, unresolved: unresolved, now: now)

        if unresolved.empty?
          result = { claimed: false, post_commit_state: :ok, deleted_uploads: targets.count { |t| t.target_kind == "s3_upload" && t.settled? },
            manual_steps: [] }
          next
        end

        if DataRetention.dry_run?
          raise PrivacyRequestProcessor::Blocked, "Deletion is disabled on this server" if manual_retry_mode?

          result = persist_initial_aborted_state!(targets: targets, now: now, post_state: :ok, clear_lease: false)
          next
        end

        if @request.external_cleanup_lease_active?(now: now)
          raise PrivacyRequestProcessor::Blocked, "External cleanup is already in progress for this request; try again shortly" if manual_retry_mode?

          result = { claimed: false, post_commit_state: :handoff_lost, deleted_uploads: 0, manual_steps: [] }
          next
        end

        if case_blocked_by_hold?(unresolved)
          if manual_retry_mode?
            raise PrivacyRequestProcessor::Blocked, "A legal hold currently blocks external cleanup for this request"
          end

          result = persist_initial_aborted_state!(targets: targets, now: now, post_state: :protected, clear_lease: false)
          next
        end

        if manual_retry_mode? && all_unresolved_targets_held?(unresolved)
          raise PrivacyRequestProcessor::Blocked, "A legal hold currently blocks external cleanup for this request"
        end

        lease_duration = PrivacyRequest::EXTERNAL_CLEANUP_LEASE_DURATION
        lease_token = SecureRandom.hex(24)
        lease_expires_at = now + lease_duration
        @request.update_columns(
          external_cleanup_lease_token: lease_token,
          external_cleanup_lease_expires_at: lease_expires_at,
          updated_at: now
        )
        result = {
          claimed: true,
          lease_token: lease_token,
          deadline: Process.clock_gettime(Process::CLOCK_MONOTONIC) + lease_duration.to_f,
          target_ids: unresolved.map(&:id)
        }
      end
    end
    result
  end

  def validate_case_authorization!(targets:, unresolved:, now:)
    unless @request.kind == "deletion" && @request.executed_at.present?
      raise PrivacyRequestProcessor::Blocked, "Only executed deletion requests support external cleanup retry"
    end
    unless @request.verified_at.present?
      raise PrivacyRequestProcessor::Blocked, "Only verified deletion requests support external cleanup retry"
    end

    return unless manual_retry_mode?

    unless @actor&.admin?
      raise PrivacyRequestProcessor::Blocked, "Admin authorization is required to retry external cleanup"
    end
    if handoff_actively_leased?(now: now)
      raise PrivacyRequestProcessor::Blocked, "Initial deletion processing is still in progress; try again shortly"
    end
    return if unresolved.any?

    if @request.legacy_external_cleanup_steps(targets: targets).any?
      raise PrivacyRequestProcessor::Blocked,
        "This older case has no stored encrypted cleanup reference; complete external cleanup manually"
    end
    raise PrivacyRequestProcessor::Blocked, "No outstanding external cleanup remains for this request"
  end

  def prepare_target_attempt!(target_id:, lease_token:, deadline:)
    prep = nil
    LegalHold.with_retention_lock do
      @request.with_lock("FOR UPDATE") do
        now = Time.current
        unless lease_valid?(lease_token: lease_token, now: now)
          prep = { action: :lease_lost }
          next
        end

        remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        if remaining <= MIN_PROVIDER_BUDGET_SECONDS
          prep = { action: :lease_lost }
          next
        end

        target = @request.external_cleanup_targets.lock("FOR UPDATE").find_by(id: target_id)
        if target.nil? || target.settled?
          prep = { action: :skip }
          next
        end

        if DataRetention.dry_run?
          prep = { action: :aborted, reason: :deletion_disabled }
          next
        end

        ref = target.decrypted_reference
        scope = target.decrypted_hold_scope
        unless target_authorized_for_case?(target: target, ref: ref, scope: scope)
          raise PrivacyRequestProcessor::Blocked, "Stored cleanup target does not match this privacy request"
        end

        if RetentionGuard.protected?(@request) || case_hold_active?(scope) ||
            (target.target_kind == "clerk_user" && clerk_scope_hold_active?(scope))
          prep = { action: :aborted, reason: :legal_hold }
          next
        end

        if target.target_kind == "s3_upload"
          upload = ref["image_upload_receipt_id"] ? ImageUploadReceipt.find_by(id: ref["image_upload_receipt_id"]) : nil
          if upload && !upload_matches_reference?(upload, ref)
            raise PrivacyRequestProcessor::Blocked, "Stored upload target no longer matches the authorized upload receipt"
          end
          if upload_hold_active?(ref: ref, scope: scope, upload: upload)
            target.update!(
              status: "held",
              last_outcome_code: "legal_hold",
              last_attempted_at: now,
              attempt_count: target.attempt_count + 1
            )
            stamp_review_at!(now)
            prep = {
              action: :skip,
              summary: { target_kind: target.target_kind, status: "held", outcome_code: "legal_hold" }
            }
            next
          end
        end

        # Record durable write-ahead uncertain state before releasing DB locks for provider I/O.
        target.update!(
          status: "uncertain",
          last_outcome_code: "attempt_started",
          last_attempted_at: now,
          attempt_count: target.attempt_count + 1
        )
        stamp_review_at!(now)

        prep = {
          action: :execute,
          work_item: {
            target_id: target.id,
            target_kind: target.target_kind,
            ref: ref,
            scope: scope
          }
        }
      end
    end
    prep
  rescue PrivacyExternalCleanupTarget::EncryptionUnavailable
    raise PrivacyRequestProcessor::Blocked, "Encrypted cleanup references are currently unavailable"
  end

  def execute_provider_io!(work_item, deadline:)
    case work_item[:target_kind]
    when "clerk_user"
      execute_clerk_deletion(work_item[:ref], deadline: deadline)
    when "s3_upload"
      execute_s3_deletion(work_item[:ref], deadline: deadline)
    else
      { status: :failed, outcome_code: "provider_rejected" }
    end
  end

  def provider_timeout_budget(deadline:, max_total: MAX_PROVIDER_TIMEOUT_SECONDS)
    remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
    return nil if remaining <= MIN_PROVIDER_BUDGET_SECONDS

    total = [remaining - PROVIDER_BUDGET_SAFETY_MARGIN_SECONDS, max_total.to_f].min
    return nil if total <= 0.2

    open_timeout = [total * 0.25, MAX_PROVIDER_OPEN_TIMEOUT_SECONDS].min
    read_timeout = [total - open_timeout, 0.1].max
    if open_timeout + read_timeout > total
      open_timeout = [total * 0.25, 0.1].max
      read_timeout = [total - open_timeout, 0.1].max
    end
    { total: total, open_timeout: open_timeout, read_timeout: read_timeout }
  end

  def execute_clerk_deletion(ref, deadline:)
    clerk_id = ref["clerk_id"].to_s
    return { status: :failed, outcome_code: "provider_rejected" } if clerk_id.blank? || clerk_id.start_with?("deleted-user-")

    budget = provider_timeout_budget(deadline: deadline, max_total: ClerkIdentity::DEFAULT_TIMEOUT)
    return { status: :uncertain, outcome_code: "transport_timeout" } if budget.nil?

    ClerkIdentity.with_deletion_context(
      timeout: budget[:total],
      open_timeout: budget[:open_timeout],
      read_timeout: budget[:read_timeout]
    ) do |ctx|
      deleted = ClerkIdentity.delete_user(clerk_id)
      if ctx[:outcome]
        ctx[:outcome]
      elsif deleted
        { status: :settled, outcome_code: "verified_deleted" }
      else
        { status: :failed, outcome_code: "provider_rejected" }
      end
    end
  rescue *TRANSPORT_UNCERTAIN_ERRORS => error
    Rails.logger.warn("[PrivacyExternalCleanup] Clerk cleanup transport uncertain (#{error.class})")
    { status: :uncertain, outcome_code: "transport_timeout" }
  rescue StandardError => error
    raise if initial_mode?

    Rails.logger.warn("[PrivacyExternalCleanup] Clerk cleanup unexpected error (#{error.class})")
    { status: :uncertain, outcome_code: "provider_uncertain" }
  end

  def execute_s3_deletion(ref, deadline:)
    keys = [ref["final_key"], ref["source_key"]].compact.map(&:to_s).reject(&:blank?).uniq
    return { status: :failed, outcome_code: "storage_error" } if keys.empty?

    expected_bucket = ref["bucket"].to_s.strip.presence || S3Service.bucket_from_public_url(ref["public_url"])
    configured_bucket = S3Service.bucket
    if configured_bucket.present? && expected_bucket != configured_bucket
      Rails.logger.warn("[PrivacyExternalCleanup] S3 cleanup refused due to bucket mismatch")
      return { status: :failed, outcome_code: "bucket_mismatch" }
    end

    absent_seen = false
    keys.each do |key|
      budget = provider_timeout_budget(deadline: deadline, max_total: MAX_PROVIDER_TIMEOUT_SECONDS)
      return { status: :uncertain, outcome_code: "transport_timeout" } if budget.nil?

      S3Service.with_deletion_context(
        timeout: budget[:total],
        open_timeout: budget[:open_timeout],
        read_timeout: budget[:read_timeout],
        expected_bucket: expected_bucket
      ) do |ctx|
        begin
          S3Service.delete_upload!(key)
          absent_seen = true if ctx[:outcome_code] == "verified_absent"
        rescue Aws::S3::Errors::NoSuchKey, Aws::S3::Errors::NotFound
          absent_seen = true
        end
      end
    end
    { status: :settled, outcome_code: absent_seen ? "verified_absent" : "verified_deleted" }
  rescue S3Service::BucketMismatchError => error
    Rails.logger.warn("[PrivacyExternalCleanup] S3 cleanup bucket mismatch (#{error.class})")
    { status: :failed, outcome_code: "bucket_mismatch" }
  rescue Aws::S3::Errors::AccessDenied, Aws::S3::Errors::Forbidden => error
    Rails.logger.warn("[PrivacyExternalCleanup] S3 cleanup permission denied (#{error.class})")
    { status: :failed, outcome_code: "permission_denied" }
  rescue S3Service::UploadError => error
    Rails.logger.warn("[PrivacyExternalCleanup] S3 cleanup storage error (#{error.class})")
    { status: :failed, outcome_code: "storage_error" }
  rescue *TRANSPORT_UNCERTAIN_ERRORS => error
    Rails.logger.warn("[PrivacyExternalCleanup] S3 cleanup transport uncertain (#{error.class})")
    { status: :uncertain, outcome_code: "transport_timeout" }
  rescue Aws::S3::Errors::RequestTimeout, Aws::S3::Errors::ServiceError => error
    Rails.logger.warn("[PrivacyExternalCleanup] S3 cleanup service uncertain (#{error.class})")
    { status: :uncertain, outcome_code: "storage_uncertain" }
  rescue StandardError => error
    raise if initial_mode?

    Rails.logger.warn("[PrivacyExternalCleanup] S3 cleanup unexpected error (#{error.class})")
    { status: :uncertain, outcome_code: "storage_uncertain" }
  end

  def settle_target_outcome!(target_id:, lease_token:, work_item:, outcome:)
    ref = work_item.fetch(:ref)
    scope = work_item.fetch(:scope)
    org_id = ref["organization_id"]
    settlement = nil

    LegalHold.with_retention_lock(organization_id: org_id) do
      @request.with_lock("FOR UPDATE") do
        now = Time.current
        unless lease_valid?(lease_token: lease_token, now: now)
          settlement = { action: :lease_lost }
          next
        end

        target = @request.external_cleanup_targets.lock("FOR UPDATE").find_by(id: target_id)
        if target.nil? || target.settled?
          settlement = { action: :recorded }
          next
        end

        if DataRetention.dry_run?
          settlement = { action: :aborted, reason: :deletion_disabled }
          next
        end

        if RetentionGuard.protected?(@request) || case_hold_active?(scope) ||
            (target.target_kind == "clerk_user" && clerk_scope_hold_active?(scope))
          settlement = { action: :aborted, reason: :legal_hold }
          next
        end

        if target.target_kind == "s3_upload"
          Organization.where(id: org_id).lock("FOR KEY SHARE").load if org_id
          locked_event = ref["event_id"] ? Event.lock("FOR NO KEY UPDATE").find_by(id: ref["event_id"]) : nil
          locked_upload = ref["image_upload_receipt_id"] ?
            ImageUploadReceipt.lock("FOR UPDATE").find_by(id: ref["image_upload_receipt_id"]) : nil

          if upload_hold_active?(ref: ref, scope: scope, upload: locked_upload)
            settlement = { action: :aborted, reason: :legal_hold }
            next
          end

          if outcome[:status] == :settled
            if locked_event && ref["public_url"].present? &&
                locked_event.cover_image_url == ref["public_url"] &&
                !RetentionGuard.protected?(locked_event)
              Event.where(id: locked_event.id, cover_image_url: ref["public_url"])
                .update_all(cover_image_url: nil, updated_at: now)
            end
            if locked_upload && upload_matches_reference?(locked_upload, ref) && !RetentionGuard.protected?(locked_upload)
              locked_upload.destroy!
            end
          end
        end

        if outcome[:status] == :settled
          target.update!(
            status: "settled",
            encrypted_reference: nil,
            encrypted_hold_scope: nil,
            settled_at: now,
            last_outcome_code: outcome[:outcome_code]
          )
        else
          target.update!(
            status: outcome[:status].to_s,
            last_outcome_code: outcome[:outcome_code]
          )
        end

        settlement = {
          action: :recorded,
          summary: {
            target_kind: target.target_kind,
            status: target.status,
            outcome_code: target.last_outcome_code
          }
        }
      end
    end

    settlement
  end

  def finalize_run!(lease_token:, attempted_summaries:, aborted_reason:, lease_lost:)
    output = nil
    blocked_message = nil
    LegalHold.with_retention_lock do
      @request.with_lock("FOR UPDATE") do
        now = Time.current
        targets = @request.external_cleanup_targets.order(:id).lock("FOR UPDATE").to_a
        owns_token = @request.external_cleanup_lease_token == lease_token

        unless owns_token
          if manual_retry_mode?
            reconcile_and_audit_aborted_manual_retry!(
              targets: targets,
              now: now,
              attempted_summaries: attempted_summaries,
              aborted_reason: :lease_superseded,
              owns_token: false
            )
            blocked_message = "External cleanup lease was superseded; refresh and retry to verify"
          else
            output = { post_commit_state: :handoff_lost, deleted_uploads: 0, manual_steps: [] }
          end
          next
        end

        if lease_lost
          if manual_retry_mode?
            reconcile_and_audit_aborted_manual_retry!(
              targets: targets,
              now: now,
              attempted_summaries: attempted_summaries,
              aborted_reason: :lease_expired,
              owns_token: true
            )
            blocked_message = "External cleanup lease expired before settlement; refresh and retry to verify"
          else
            output = persist_initial_aborted_state!(targets: targets, now: now, post_state: :handoff_lost, clear_lease: true)
          end
          next
        end

        if aborted_reason.present? || DataRetention.dry_run? || RetentionGuard.protected?(@request)
          effective_reason = aborted_reason || (DataRetention.dry_run? ? :deletion_disabled : :legal_hold)
          if manual_retry_mode?
            reconcile_and_audit_aborted_manual_retry!(
              targets: targets,
              now: now,
              attempted_summaries: attempted_summaries,
              aborted_reason: effective_reason,
              owns_token: true
            )
            blocked_message = if effective_reason == :deletion_disabled
              "Deletion was disabled while external cleanup was in flight; the case remains unresolved for later verification"
            else
              "A legal hold now blocks external cleanup settlement; the case remains unresolved for later verification"
            end
          else
            post_state = effective_reason == :legal_hold ? :protected : :ok
            output = persist_initial_aborted_state!(targets: targets, now: now, post_state: post_state, clear_lease: true)
          end
          next
        end

        current_result = @request.result.is_a?(Hash) ? @request.result.deep_dup : {}
        has_unresolved = targets.any?(&:unresolved?)
        review_at = has_unresolved ? (@request.external_cleanup_review_at || (now + PrivacyRequest::EXTERNAL_CLEANUP_REVIEW_WINDOW)) : nil
        deleted_uploads_count = targets.count { |t| t.target_kind == "s3_upload" && t.settled? }
        merged_manual = recompute_manual_steps(current_result: current_result, targets: targets)

        if initial_mode?
          unless current_result["confirmation_handoff_pending"] == true
            clear_lease_columns!(now)
            output = { post_commit_state: :handoff_lost, deleted_uploads: deleted_uploads_count, manual_steps: merged_manual }
            next
          end

          updated_result = current_result.except("pending_external_cleanup_steps").merge(
            "deleted_uploads" => deleted_uploads_count
          )
          if merged_manual.any?
            updated_result["manual_steps"] = merged_manual
          else
            updated_result = updated_result.except("manual_steps")
          end
          @request.update!(
            status: "partially_completed",
            result: updated_result,
            external_cleanup_review_at: review_at,
            external_cleanup_lease_token: nil,
            external_cleanup_lease_expires_at: nil
          )
          output = { post_commit_state: :ok, deleted_uploads: deleted_uploads_count, manual_steps: merged_manual }
        else
          updated_result = self.class.sync_pending_external_steps(current_result.dup, targets: targets)
          if merged_manual.any?
            updated_result["manual_steps"] = merged_manual
          else
            updated_result = updated_result.except("manual_steps")
          end

          confirmation_pending = confirmation_work_pending?(updated_result)
          unreadable_ids = Array(updated_result["unreadable_recipient_delivery_ids"]).map(&:to_i).select(&:positive?)
          new_status = (has_unresolved || merged_manual.any? || confirmation_pending || unreadable_ids.any?) ?
            "partially_completed" : "completed"

          @request.update!(
            status: new_status,
            result: updated_result,
            external_cleanup_review_at: review_at,
            external_cleanup_lease_token: nil,
            external_cleanup_lease_expires_at: nil
          )

          audit_metadata = {
            kind: @request.kind,
            status: new_status,
            settled_count: targets.count(&:settled?),
            remaining_count: targets.count(&:unresolved?),
            attempted_targets: attempted_summaries
          }
          audit_metadata[:review_at] = review_at.iso8601 if review_at
          audit_metadata[:manual_steps] = merged_manual if merged_manual.any?

          AuditLogger.record!(
            action: "privacy_request.external_cleanup_retried",
            auditable: @request,
            actor: @actor,
            metadata: audit_metadata,
            request: @http_request
          )
          output = @request
        end
      end
    end
    raise PrivacyRequestProcessor::Blocked, blocked_message if blocked_message

    output
  end

  def persist_initial_aborted_state!(targets:, now:, post_state:, clear_lease:)
    deleted_uploads_count = targets.count { |t| t.target_kind == "s3_upload" && t.settled? }
    current_result = @request.result.is_a?(Hash) ? @request.result.deep_dup : {}
    merged_manual = recompute_manual_steps(current_result: current_result, targets: targets)

    if RetentionGuard.protected?(@request)
      clear_lease_columns!(now) if clear_lease
      return {
        claimed: false,
        post_commit_state: post_state,
        deleted_uploads: deleted_uploads_count,
        manual_steps: merged_manual
      }
    end

    unless current_result["confirmation_handoff_pending"] == true
      clear_lease_columns!(now) if clear_lease
      return {
        claimed: false,
        post_commit_state: :handoff_lost,
        deleted_uploads: deleted_uploads_count,
        manual_steps: merged_manual
      }
    end

    has_unresolved = targets.any?(&:unresolved?)
    review_at = has_unresolved ? (@request.external_cleanup_review_at || (now + PrivacyRequest::EXTERNAL_CLEANUP_REVIEW_WINDOW)) : nil
    updated_result = if post_state == :ok
      current_result.except("pending_external_cleanup_steps").merge("deleted_uploads" => deleted_uploads_count)
    else
      self.class.sync_pending_external_steps(current_result, targets: targets).merge("deleted_uploads" => deleted_uploads_count)
    end
    if merged_manual.any?
      updated_result["manual_steps"] = merged_manual
    else
      updated_result = updated_result.except("manual_steps")
    end

    attrs = {
      status: "partially_completed",
      result: updated_result,
      external_cleanup_review_at: review_at
    }
    if clear_lease
      attrs[:external_cleanup_lease_token] = nil
      attrs[:external_cleanup_lease_expires_at] = nil
    end
    @request.update!(attrs)

    {
      claimed: false,
      post_commit_state: post_state,
      deleted_uploads: deleted_uploads_count,
      manual_steps: merged_manual
    }
  end

  def reconcile_and_audit_aborted_manual_retry!(targets:, now:, attempted_summaries:, aborted_reason:, owns_token:)
    current_result = @request.result.is_a?(Hash) ? @request.result.deep_dup : {}
    has_unresolved = targets.any?(&:unresolved?)
    review_at = has_unresolved ? (@request.external_cleanup_review_at || (now + PrivacyRequest::EXTERNAL_CLEANUP_REVIEW_WINDOW)) : nil
    merged_manual = recompute_manual_steps(current_result: current_result, targets: targets)
    settled_in_run = attempted_summaries.any? { |summary| summary[:status] == "settled" }

    if settled_in_run || owns_token
      updated_result = self.class.sync_pending_external_steps(current_result.dup, targets: targets)
      if merged_manual.any?
        updated_result["manual_steps"] = merged_manual
      else
        updated_result = updated_result.except("manual_steps")
      end

      confirmation_pending = confirmation_work_pending?(updated_result)
      unreadable_ids = Array(updated_result["unreadable_recipient_delivery_ids"]).map(&:to_i).select(&:positive?)
      new_status = (has_unresolved || merged_manual.any? || confirmation_pending || unreadable_ids.any?) ?
        "partially_completed" : "completed"

      attrs = {
        status: new_status,
        result: updated_result,
        external_cleanup_review_at: review_at
      }
      if owns_token
        attrs[:external_cleanup_lease_token] = nil
        attrs[:external_cleanup_lease_expires_at] = nil
      end
      @request.update!(attrs)
    end

    audit_metadata = {
      kind: @request.kind,
      status: @request.status,
      settled_count: targets.count(&:settled?),
      remaining_count: targets.count(&:unresolved?),
      attempted_targets: attempted_summaries,
      aborted: true,
      aborted_reason: aborted_reason.to_s
    }
    audit_metadata[:review_at] = review_at.iso8601 if review_at
    audit_metadata[:manual_steps] = merged_manual if merged_manual.any?

    AuditLogger.record!(
      action: "privacy_request.external_cleanup_retried",
      auditable: @request,
      actor: @actor,
      metadata: audit_metadata,
      request: @http_request
    )
  end

  def release_lease_on_error!(lease_token:, interrupted_target_id: nil, attempted_summaries: [])
    return if lease_token.blank?

    LegalHold.with_retention_lock do
      @request.with_lock("FOR UPDATE") do
        now = Time.current
        owns_token = @request.external_cleanup_lease_token == lease_token
        targets = @request.external_cleanup_targets.order(:id).lock("FOR UPDATE").to_a

        if owns_token && interrupted_target_id
          target = targets.find { |t| t.id == interrupted_target_id }
          if target && target.status == "uncertain" && target.last_outcome_code == "attempt_started"
            target.update!(last_outcome_code: "interrupted")
          end
        end

        if manual_retry_mode?
          reconcile_and_audit_aborted_manual_retry!(
            targets: targets,
            now: now,
            attempted_summaries: attempted_summaries,
            aborted_reason: owns_token ? :unexpected_error : :lease_superseded,
            owns_token: owns_token
          )
        elsif owns_token
          clear_lease_columns!(now)
        end
      end
    end
  rescue StandardError => error
    Rails.logger.error("[PrivacyExternalCleanup] Failed to release cleanup lease request=#{@request.id}: #{error.class}")
  end

  def clear_lease_columns!(now)
    @request.update_columns(
      external_cleanup_lease_token: nil,
      external_cleanup_lease_expires_at: nil,
      updated_at: now
    )
  end

  def stamp_review_at!(now)
    return if @request.external_cleanup_review_at.present?

    @request.update_columns(
      external_cleanup_review_at: now + PrivacyRequest::EXTERNAL_CLEANUP_REVIEW_WINDOW,
      updated_at: now
    )
  end

  def lease_valid?(lease_token:, now:)
    @request.external_cleanup_lease_token == lease_token &&
      @request.external_cleanup_lease_expires_at.present? &&
      @request.external_cleanup_lease_expires_at > now
  end

  def handoff_actively_leased?(now:)
    current_result = @request.result.is_a?(Hash) ? @request.result : {}
    return false unless current_result["confirmation_handoff_pending"] == true

    raw_expires_at = current_result["confirmation_handoff_lease_expires_at"]
    return false if raw_expires_at.blank?

    Time.iso8601(raw_expires_at.to_s) > now
  rescue ArgumentError
    false
  end

  def case_blocked_by_hold?(unresolved_targets)
    return true if RetentionGuard.protected?(@request)

    unresolved_targets.any? do |target|
      scope = target.decrypted_hold_scope
      case_hold_active?(scope)
    end
  rescue PrivacyExternalCleanupTarget::EncryptionUnavailable
    raise PrivacyRequestProcessor::Blocked, "Encrypted cleanup references are currently unavailable" if manual_retry_mode?

    true
  end

  def all_unresolved_targets_held?(unresolved_targets)
    return false if unresolved_targets.empty?

    unresolved_targets.all? do |target|
      ref = target.decrypted_reference
      scope = target.decrypted_hold_scope
      if target.target_kind == "s3_upload"
        upload = ref["image_upload_receipt_id"] ? ImageUploadReceipt.find_by(id: ref["image_upload_receipt_id"]) : nil
        upload_hold_active?(ref: ref, scope: scope, upload: upload)
      else
        clerk_scope_hold_active?(scope)
      end
    end
  rescue PrivacyExternalCleanupTarget::EncryptionUnavailable
    raise PrivacyRequestProcessor::Blocked, "Encrypted cleanup references are currently unavailable"
  end

  def case_hold_active?(scope)
    checks = []
    checks << ["user", scope["user_id"].to_s] if scope["user_id"].present?
    Array(scope["order_ids"]).each { |id| checks << ["order", id.to_s] }
    Array(scope["buyer_emails"]).each { |email| checks << ["buyer_email", email.to_s.downcase] }
    return false if checks.empty?

    checks.any? { |type, value| LegalHold.active.exists?(scope_type: type, scope_value: value) }
  end

  def clerk_scope_hold_active?(scope)
    checks = []
    Array(scope["organization_ids"]).each { |id| checks << ["organization", id.to_s] }
    Array(scope["event_ids"]).each { |id| checks << ["event", id.to_s] }
    return false if checks.empty?

    checks.any? { |type, value| LegalHold.active.exists?(scope_type: type, scope_value: value) }
  end

  def upload_hold_active?(ref:, scope:, upload:)
    return true if upload && RetentionGuard.protected?(upload)

    checks = []
    checks << ["organization", ref["organization_id"].to_s] if ref["organization_id"].present?
    checks << ["event", ref["event_id"].to_s] if ref["event_id"].present?
    Array(scope["organization_ids"]).each { |id| checks << ["organization", id.to_s] }
    Array(scope["event_ids"]).each { |id| checks << ["event", id.to_s] }
    checks.uniq.any? { |type, value| LegalHold.active.exists?(scope_type: type, scope_value: value) }
  end

  def target_authorized_for_case?(target:, ref:, scope:)
    return false unless scope["privacy_request_id"].to_i == @request.id
    return false if @request.user_id.present? && ref["user_id"].present? && ref["user_id"].to_i != @request.user_id

    if target.target_kind == "clerk_user"
      ref["clerk_id"].present?
    elsif target.target_kind == "s3_upload"
      ref["final_key"].present? && ref["source_key"].present?
    else
      false
    end
  end

  def upload_matches_reference?(upload, ref)
    upload.id == ref["image_upload_receipt_id"].to_i &&
      upload.user_id == ref["user_id"].to_i &&
      upload.organization_id == ref["organization_id"].to_i &&
      upload.event_id == ref["event_id"] &&
      upload.final_key == ref["final_key"] &&
      upload.source_key == ref["source_key"] &&
      upload.public_url == ref["public_url"]
  end

  def external_manual_steps_for(targets)
    self.class.external_manual_steps_for(targets)
  end

  def recompute_manual_steps(current_result:, targets:)
    self.class.recompute_manual_steps(current_result: current_result, targets: targets)
  end

  def confirmation_work_pending?(result)
    result["confirmation_handoff_pending"] == true ||
      result["confirmation_cleanup_pending"] == true ||
      result["execution_audit_pending"] == true ||
      Array(result["pending_confirmation_redaction_delivery_ids"]).any?
  end
end
