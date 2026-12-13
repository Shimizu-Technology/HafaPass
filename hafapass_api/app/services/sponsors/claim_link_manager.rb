# frozen_string_literal: true

module Sponsors
  class ClaimLinkManager
    def self.create!(package, actor:)
      raise PackageManager::Invalid, "Sponsor claim link secrets are not configured." unless SponsorClaimLink.configured?
      raise PackageManager::Invalid, "Public claims are not available." unless ClaimService.policy_enabled?(package.organization_id)

      manager = PackageManager.new(package, actor: actor)
      manager.send(:with_context, candidate: nil) do
        manager.send(:authorize_inventory!)
        raise PackageManager::Invalid, "This package already has an active claim link." if package.sponsor_claim_links.active.exists?
        raise PackageManager::Invalid, "Open the package before creating a claim link." unless package.open?
        raise PackageManager::Invalid, "The claim deadline has passed." if package.cutoff?

        link = package.sponsor_claim_links.create!(
          generation: next_generation(package),
          expires_at: package.claim_deadline_at,
          created_by_user: actor
        )
        AuditLogger.record!(action: "sponsor_claim_link.created", auditable: package,
          actor: actor, organization: package.organization,
          deduplication_key: "sponsor-claim-link-created/#{link.id}")
        link
      end
    end

    def self.rotate!(package, actor:)
      raise PackageManager::Invalid, "Sponsor claim link secrets are not configured." unless SponsorClaimLink.configured?
      raise PackageManager::Invalid, "Public claims are not available." unless ClaimService.policy_enabled?(package.organization_id)

      manager = PackageManager.new(package, actor: actor)
      manager.send(:with_context, candidate: nil) do
        manager.send(:authorize_inventory!)

        raise PackageManager::Invalid, "Open the package before rotating a claim link." unless package.open?
        raise PackageManager::Invalid, "The claim deadline has passed." if package.cutoff?

        old_link = package.sponsor_claim_links.active.first
        raise PackageManager::Invalid, "There is no active claim link to rotate." unless old_link

        old_link.lock!
        old_link.revoke!

        new_link = package.sponsor_claim_links.create!(
          generation: next_generation(package),
          expires_at: package.claim_deadline_at,
          created_by_user: actor
        )
        AuditLogger.record!(action: "sponsor_claim_link.rotated", auditable: package,
          actor: actor, organization: package.organization,
          deduplication_key: "sponsor-claim-link-rotated/#{new_link.id}",
          metadata: { previous_link_id: old_link.id })
        new_link
      end
    end

    def self.revoke!(package, actor:)
      manager = PackageManager.new(package, actor: actor)
      manager.send(:with_context, candidate: nil) do
        manager.send(:authorize_inventory!)

        link = package.sponsor_claim_links.active.first
        raise PackageManager::Invalid, "There is no active claim link to revoke." unless link

        link.lock!
        link.revoke!

        AuditLogger.record!(action: "sponsor_claim_link.revoked", auditable: package,
          actor: actor, organization: package.organization,
          deduplication_key: "sponsor-claim-link-revoked/#{link.id}")
        link
      end
    end

    def self.reveal(package, actor:)
      manager = PackageManager.new(package, actor: actor)
      manager.send(:with_context, candidate: nil) do
        manager.send(:authorize_inventory!)
        unless ClaimService.policy_enabled?(package.organization_id)
          raise PackageManager::Invalid, "Public sponsor claims are currently disabled."
        end

        link = package.sponsor_claim_links.active.first
        raise PackageManager::Invalid, "There is no active claim link." unless link
        unless link.usable?
          raise PackageManager::Invalid, "This claim link has expired. Extend the package deadline before sharing."
        end
        raise PackageManager::Invalid, "Sponsor claim link secrets are not configured." unless SponsorClaimLink.configured?

        begin
          link.claim_url
        rescue SponsorClaimLink::MissingSecretError, SponsorClaimLink::TokenVerificationError
          raise PackageManager::Invalid,
            "Unable to reveal this claim link because its signing key is missing or mismatched. Rotate the link to issue a new one."
        end
      end
    end

    def self.sync_deadline!(package, link)
      return unless link

      link.update!(expires_at: package.claim_deadline_at) if link.expires_at != package.claim_deadline_at
    end

    def self.sync_close!(package)
      link = package.sponsor_claim_links.active.first
      return unless link

      link.lock!
      link.revoke!
    end

    def self.next_generation(package)
      (package.sponsor_claim_links.maximum(:generation) || 0) + 1
    end
  end
end
