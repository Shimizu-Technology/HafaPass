Rails.application.routes.draw do
  get "up" => "rails/health#show", as: :rails_health_check

  # Dynamic sitemap for search engines
  get "sitemap.xml", to: "sitemaps#show", defaults: { format: :xml }

  # OG meta tags for social media crawlers (serves HTML with OG tags + JS redirect)
  get "og/events/:slug", to: "og#event", as: :og_event
  get "og/policies/:slug", to: "og#policy", as: :og_policy

  # Stripe webhooks (outside API namespace, no auth)
  post "webhooks/stripe", to: "webhooks#stripe"
  post "webhooks/resend", to: "resend_webhooks#create"

  namespace :api do
    namespace :v1 do
      post "platform_subscriptions", to: "platform_subscriptions#create"
      post "platform_subscriptions/confirm/:token", to: "platform_subscriptions#confirm"
      post "platform_subscriptions/unsubscribe/:token", to: "platform_subscriptions#unsubscribe"
      get "email_preferences/account", to: "email_preferences#account"
      get "email_preferences/:token", to: "email_preferences#show"
      patch "email_preferences/:token", to: "email_preferences#update"
      get "audience_mailings/audience", to: "audience_mailings#audience"
      post "audience_mailings/preview", to: "audience_mailings#preview"
      post "audience_mailings/suppress/:id", to: "audience_mailings#suppress"
      resources :audience_mailings, only: [:index, :create] do
        member do
          post :test_send
          post :cancel
          post :send_now
        end
      end
      get "health", to: "health#show"
      get "readiness", to: "health#readiness"
      # Read-only sales and health summary for the morning brief; a scoped
      # bearer token (OPS_SUMMARY_TOKEN), never a user session.
      get "ops/summary", to: "ops/summaries#show"
      get "config", to: "config#show"
      get "marketing/unsubscribe/:token", to: "marketing_unsubscribes#show", as: :marketing_unsubscribe
      post "marketing/unsubscribe/:token", to: "marketing_unsubscribes#create"
      get "me", to: "me#show"
      post "users/sync", to: "users#sync"

      # Organizer profile (singular resource - one per user)
      get "organizer_profile", to: "organizer_profiles#show"
      post "organizer_profile", to: "organizer_profiles#create_or_update"
      put "organizer_profile", to: "organizer_profiles#create_or_update"
      post "organizer_profile/accept_policy", to: "organizer_profiles#accept_policy"
      post "organizer_profile/submit_verification", to: "organizer_profiles#submit_verification"
      post "organization_invitations/accept", to: "organization_invitations#accept"
      post "platform_invitations/accept", to: "platform_invitations#accept"
      post "scanner_invites/join", to: "scanner_invites#join", format: false
      post "waiver_signing_links/lookup", to: "waiver_signing_links#lookup", format: false
      post "waiver_signing_links/sign", to: "waiver_signing_links#sign", format: false
      post "sponsor_claims/lookup", to: "sponsor_claims#lookup", format: false
      post "sponsor_claims", to: "sponsor_claims#create", format: false

      # Presigned upload URL (authenticated) - works in simulate mode too
      post "uploads/presign", to: "uploads#presign"
      post "uploads/complete", to: "uploads#complete"

      # Orders (public create for guest checkout)
      resources :orders, only: [:create, :show] do
        member do
          get :receipt
          post :payment_resume
          post :cancel
          post :resend
          post :event_change_response
          post "tickets/:ticket_id/rotate_scan", to: "orders#rotate_scan", as: :rotate_ticket_scan
          post "tickets/:ticket_id/cancel", to: "orders#cancel_ticket", as: :cancel_ticket
          post "tickets/:ticket_id/transfer", to: "orders#create_transfer", as: :create_ticket_transfer
          delete "tickets/:ticket_id/transfer", to: "orders#cancel_transfer", as: :cancel_ticket_transfer
          post "tickets/:ticket_id/exchange_seat", to: "orders#exchange_seat", as: :exchange_ticket_seat
        end
      end
      post "order_lookup", to: "order_recovery#create", format: false
      get "waitlist_offers/:token", to: "waitlist_offers#show"

      # Promo code validation (public, for checkout)
      post "promo_codes/validate", to: "promo_codes#validate"

      # Public ticket display (by QR code)
      get "tickets/:credential", to: "tickets#show", as: :ticket
      get "tickets/:credential/download", to: "tickets#download", as: :ticket_download
      get "tickets/:credential/wallet/apple", to: "tickets#apple_wallet", as: :ticket_apple_wallet
      get "tickets/:credential/wallet/google", to: "tickets#google_wallet", as: :ticket_google_wallet

      # Ticket PDFs fetched by the email provider when it sends a ticket email.
      get "ticket_email_attachments/:token", to: "ticket_email_attachments#show", format: false,
        constraints: { token: /[A-Za-z0-9_\-=]+--[A-Za-z0-9_\-=]+/ }

      # Apple PassKit web service (Apple appends /v1/... to the pass's webServiceURL).
      scope "wallet/apple/v1", controller: "apple_wallet_web_service", format: false,
        constraints: { pass_type_identifier: /[A-Za-z0-9.\-]+/, serial_number: /[A-Za-z0-9.\-]+/,
          device_library_identifier: /[A-Za-z0-9.\-_]+/ } do
        post "devices/:device_library_identifier/registrations/:pass_type_identifier/:serial_number", action: :register
        delete "devices/:device_library_identifier/registrations/:pass_type_identifier/:serial_number", action: :unregister
        get "devices/:device_library_identifier/registrations/:pass_type_identifier", action: :serial_numbers
        get "passes/:pass_type_identifier/:serial_number", action: :latest_pass
        post "log", action: :log
      end

      # Ticket check-in

      # Authenticated user endpoints
      namespace :me do
        resources :privacy_requests, only: [:index, :create]
        resources :orders, only: [:index, :show] do
          collection { post :recover_guest }
        end
        resources :tickets, only: [:index]
        post "ticket_transfers/accept", to: "ticket_transfers#accept"
        post "tickets/:ticket_id/transfer", to: "ticket_transfers#create"
        delete "tickets/:ticket_id/transfer", to: "ticket_transfers#destroy"
        resources :event_favorites, only: [:index, :create] do
          collection { delete ":event_id", action: :destroy }
        end
        resources :organizer_follows, only: [:index, :create] do
          collection { delete ":organization_id", action: :destroy }
        end
        resources :event_reminders, only: [:index, :create] do
          collection { delete ":event_id", action: :destroy }
        end
        resources :event_referrals, only: [:index, :create]
      end
      post "guest_privacy_requests", to: "guest_privacy_requests#create"
      post "guest_privacy_requests/:id/verify", to: "guest_privacy_requests#verify"
      get "privacy_export", to: "privacy_exports#show"

      # Public events
      resources :events, only: [:index], param: :slug do
        member do
          post "waitlist", to: "waitlist#create"
          get "waitlist/status", to: "waitlist#status"
          delete "waitlist", to: "waitlist#destroy"
        end
      end
      get "event_categories", to: "events#categories"
      get "events/:slug", to: "events#show", as: :event
      get "events/:slug/map_preview", to: "event_map_previews#show", as: :event_map_preview
      get "events/:slug/private_preview", to: "events#private_preview"
      get "events/:slug/waiting_room", to: "checkout_waiting_rooms#show"
      post "events/:slug/waiting_room", to: "checkout_waiting_rooms#create"
      get "events/:slug/seating", to: "event_seating#show"
      post "events/:slug/seat_holds", to: "event_seating#create_hold"
      delete "events/:slug/seat_holds", to: "event_seating#destroy_hold"
      resources :marketplace_collections, only: [:index, :show], param: :slug
      resources :venues, only: [:index, :show], param: :slug
      resources :organizers, only: [:index, :show], param: :slug
      get "distribution_links/:code", to: "distribution_links#show"
      get "event_referrals/:code", to: "event_referrals#show"
      post "partner_landings", to: "partner_landings#create"
      post "partner_stats/lookup", to: "partner_stats#lookup"
      resources :marketplace_funnel_events, only: [:create]
      post "map_locations/parse", to: "map_locations#parse"

      # Organizer events (protected)
      namespace :organizer do
        resources :activity_logs, only: [:index]
        resources :activity_log_exports, only: [:create, :show] do
          get :download, on: :member
        end
        post "fee_change_notices/:id/acknowledge", to: "fee_change_notices#acknowledge"
        get "refund_reconciliation", to: "refund_reconciliations#index"
        post "refund_reconciliation/:type/:id/:operation", to: "refund_reconciliations#action"
        resource :tax_information, only: [:show, :update]
        get "annual_statements/:year", to: "annual_statements#show"
        resource :organization, only: [:show, :update], controller: "organizations"
        resource :finances, only: [:show], controller: "organization_finances" do
          get :orders_export
          get :payouts_export
        end
        resources :organizations, only: [:index]
        resources :memberships, only: [:index, :create, :update, :destroy] do
          member do
            post :resend
            post :invitation_link
            post :transfer_ownership
          end
        end
        resources :connected_accounts, only: [:index, :create, :update]
        resources :venue_layouts, only: [:index, :show, :create, :update]
        resources :sponsors, only: %i[index create update] do
          member do
            get :report
          end
        end
        resources :sponsor_packages, only: %i[show create] do
          member do
            post :open
            post :close
            patch :deadline, action: :extend
            post :lines, action: :link
            delete "lines/:allocation_id", action: :unlink
            post "lines/:allocation_id/release", action: :release
            post "lines/:allocation_id/assignments", action: :assign
            patch "lines/:allocation_id/assignments/:entry_id", action: :update_assignment
            delete "lines/:allocation_id/assignments/:entry_id", action: :cancel_assignment
            post :comps, action: :issue_comps
            post :claim_link, action: :create_claim_link
            post "claim_link/rotate", action: :rotate_claim_link
            delete :claim_link, action: :revoke_claim_link
            get :claim_link, action: :reveal_claim_link
            post "comps/:ticket_id/correct", action: :correct_comp
            get :report
          end
        end
        resources :event_series, only: [:index, :show, :create, :update, :destroy] do
          member do
            get :report
            get :report_export
            post :events, action: :add_event
            patch "events/:event_id", action: :update_event
            delete "events/:event_id", action: :remove_event
          end
        end
        resource :card_present_account, only: [:show]
        resources :events, only: [:index, :show, :create, :update, :destroy] do
          resources :event_updates, only: [:index, :create] do
            post :preview, on: :collection
          end
          member do
            get :preview_link
            post :rotate_preview_link
          end
          collection do
            get :summary
          end
          member do
            post :publish
            post :postpone
            post :resume
            post :cancel
            get :cancellation_refunds
            post :retry_cancellation_refunds
            post "cancellation_refunds/:order_id/mark_cash_refunded", to: "events#mark_cash_refunded"
            post :complete
            post :archive
            post :clone
            post :bulk_clone
            post :generate_recurrences
            get :stats
            get :attendees
            get :slug_availability
            post :retranslate
          end
          resources :inventory_allocations, only: %i[index create update destroy] do
            post :release, on: :member
            post :issue_comp, on: :member
          end

          resources :ticket_types, only: [:index, :show, :create, :update, :destroy] do
            post :sync_pass_holders, on: :member
            post :resume_sales, on: :member
            resources :pricing_tiers, only: [:index, :create, :update, :destroy] do
              patch :move, on: :member
            end
          end
          resources :promo_codes, only: [:index, :show, :create, :update, :destroy] do
            collection do
              post :bulk
              get :export
            end
          end
          resources :staff_assignments, only: [:index, :create, :update, :destroy],
                    controller: "event_staff_assignments"
          resources :scanner_invite_links, only: [:index, :create, :destroy] do
            delete "volunteers/:redemption_id", action: :revoke_volunteer, on: :member
          end
          post "staff_invitations/:membership_id/resend", to: "event_staff_assignments#resend_invitation"
          delete "staff_invitations/:membership_id", to: "event_staff_assignments#revoke_invitation"
          resources :scanner_devices, only: [:index, :create, :update, :destroy] do
            member do
              get :manifest
              post :scan
              post :sync
              post :recover
            end
          end
          resource :admissions, only: [:show], controller: "admissions" do
            get :search
            get :door_list
            post :override
          end
          resource :finance, only: [:show], controller: "finances" do
            post :finalize
            post :payout
            get :orders_export
            get :statement_export
            get :payout_statement
            get :payout_statement_export
          end
          # Box Office (door sales)
          resource :box_office, only: [:create], controller: "box_office" do
            get :admission_context
            get :summary
            get :drawer_report
            post :issue_offline_pack
            post :sync_offline_cash
            post :close_offline_pack
            post :handoff_offline_pack
            post :offline_pack_status
            post "offline_packs/:pack_id/void", action: :void_offline_pack
            get "offline_packs/blocking", action: :blocking_offline_packs
            get "offline_cash/manager_review", action: :manager_review_offline_cash
            get :drawer_report_export
            get :recover
            get "orders", to: "box_office_receipts#index", as: :orders
            get "orders/:order_id", to: "box_office_receipts#show", as: :order
            post "orders/:order_id/email", to: "box_office_receipts#email", as: :order_email
          end
          resources :box_office_card_sales, only: [:index, :create, :show, :destroy] do
            post :email, on: :member
          end
          # Door kit: undo last cash sale, walk-up sign data, end-of-night summary.
          resource :box_office_undo, only: [:show, :create], controller: "box_office_undos"
          resource :door_kit, only: [:show], controller: "door_kits"
          resource :night_summary, only: [:show], controller: "night_summaries" do
            get :export
          end
          resource :seating, only: [:show, :create], controller: "event_seating" do
            post :suspend
            post :resume
            post :release_accessible
            post :update_seat_statuses
          end
          resources :guest_list, only: [:index, :create, :update, :destroy],
                    controller: "guest_list_entries" do
            member do
              post :redeem
            end
          end
          resource :roster_configuration, only: [:show, :update], controller: "roster_configurations", format: false do
            post :pause
            post :resume
          end
          resources :roster_import_previews, only: [:index, :show, :create, :destroy], format: false do
            member do
              patch :resolve_no_email
              post :commit, to: "roster_commit_runs#create"
            end
          end
          resources :roster_commit_runs, only: [:index, :show, :create], format: false do
            member do
              post :pause
              post :resume
              post :cancel
            end
          end
          resources :roster_manual_issues, only: [:create], format: false
          resources :roster_participants, only: [:index], format: false
          resource :roster_mail, only: [:show], controller: "roster_mail", format: false do
            post :release
            post :correct_recipient
            post :reconcile
            post :replay_unknown
            post :authorize_replacement
          end
          # Waitlist management
          resources :waitlist, only: [:index, :destroy], controller: "waitlist" do
            get :export, on: :collection
            member do
              post :notify
              post :retry_unconfirmed
              post :offer
            end
            collection do
              post :notify_next
            end
          end
          resources :catalog_items, except: [:show]
          resources :registration_questions, except: [:show] do
            collection { post :apply_template }
          end
          resources :event_waivers, except: [:show]
          get "waiver_acceptances/export", to: "waiver_acceptances#export"
          get "waiver_acceptances/:id/pdf", to: "waiver_acceptances#pdf"
          resources :promoters, except: [:show]
          resources :communication_campaigns, only: [:index, :create, :update, :destroy] do
            member { post :send_now }
          end
          post "attendees/:ticket_id/resend", to: "attendee_deliveries#create", as: :resend_attendee_ticket
          post "attendees/:ticket_id/resend_waiver", to: "waiver_acceptances#resend", as: :resend_attendee_waiver
          get "reports", to: "reports#show"
          get "reports/export", to: "reports#export", defaults: { format: :csv }
          get "partner_sales_report", to: "partner_sales_reports#show"
          get "partner_sales_report/export", to: "partner_sales_reports#export", defaults: { format: :csv }
          # p1.15. Shareable aggregate partner stats link (scoped :view_finance).
          post "partner_stats_links", to: "partner_stats_links#create"
          get "partner_stats_links", to: "partner_stats_links#show"
          post "partner_stats_links/reveal", to: "partner_stats_links#reveal"
          post "partner_stats_links/rotate", to: "partner_stats_links#rotate"
          post "partner_stats_links/revoke", to: "partner_stats_links#revoke"
          # p1.14. Finance-authorized reversal credits (scoped :manage_finance).
          post "partner_commission_credits", to: "partner_commission_credits#create"
          post "sales_exports", to: "sales_exports#create"
          get "sales_exports", to: "sales_exports#index"
          get "sales_exports/door_list", to: "sales_exports#door_list"
          get "sales_exports/:id", to: "sales_exports#show"
          get "crm/export", to: "crm#export"
          get "crm/segments", to: "crm#segments"
          post "catalog_fulfillments/:order_item_id", to: "catalog_fulfillments#create"
          # Refunds for specific orders
          resources :orders, only: [:index] do
            member do
              get :refund_options, to: "refunds#options"
              post :refund, to: "refunds#create"
            end
          end
        end
      end

      # Admin endpoints
      namespace :admin do
        resources :legal_holds, only: [:index, :create] do
          post :release, on: :member
        end
        resources :privacy_requests, only: [:index, :show] do
          member do
            post :verify
            post :execute
            post :retry_external_cleanup
            get :export
          end
        end
        get "refund_reconciliation", to: "refund_reconciliations#index"
        post "refund_reconciliation/:type/:id/:operation", to: "refund_reconciliations#action"
        resource :tax_reports, only: [:show] do
          get :organizers_export
          get :receipts_export
          get :bpt_events_export
          get :cpa_monthly
          get :cpa_monthly_export
          post :preparation_export
        end
        get "tin_matching", to: "tin_matching#index"
        post "tin_matching/export", to: "tin_matching#export"
        post "tin_matching/import", to: "tin_matching#import"
        patch "organizations/:organization_id/tax_information/withholding_flag", to: "tin_matching#flag"
        post "organizations/:organization_id/tax_information/b_notice_pdf", to: "tin_matching#notice_pdf"
        post "organizations/:organization_id/tax_information/notice_received", to: "tin_matching#notice_received"
        post "organizations/:organization_id/tax_information/b_notice_sent", to: "tin_matching#notice_sent"
        post "organizations/:organization_id/tax_information/validate_second_notice", to: "tin_matching#validate_second_notice"
        get "annual_tax_reports", to: "annual_tax_reports#index"
        post "annual_tax_reports/export", to: "annual_tax_reports#export"
        patch "annual_tax_reports/:organization_id", to: "annual_tax_reports#update"
        resource :settings, only: [:show, :update]
        get "settings/fee_change_preview", to: "settings#fee_change_preview"
        resources :operations, only: [:index]
        resources :event_updates, only: [] do
          patch :redact, on: :member
        end
        get "monitoring", to: "monitoring#show"
        post "monitoring/test_alert", to: "monitoring#test_alert"
        get "translations/rollout_status", to: "translations#rollout_status"
        resource :dashboard, only: [:show], controller: "dashboard"
        resources :events, only: [:index, :update] do
          member do
            get :cancellation_refunds
            post :cancel_and_refund
            post :start_cancellation_refunds
            post :retry_cancellation_refunds
            post "cancellation_refunds/:order_id/mark_cash_refunded", to: "events#mark_cash_refunded"
            post "cancellation_refunds/:order_id/mark_card_refunded", to: "events#mark_card_refunded"
          end
          resource :policy_hold, only: [:create, :destroy], controller: "event_policy_holds"
          resource :sales_suspension, only: [:destroy], controller: "event_sales_suspensions"
          post :retranslate, on: :member
          post :unarchive, on: :member
        end
        get "events/:event_id/waiting_room", to: "checkout_waiting_rooms#show"
        patch "events/:event_id/waiting_room", to: "checkout_waiting_rooms#update"
        get "events/:event_id/pilot_readiness", to: "pilot_readiness_reviews#show"
        post "events/:event_id/pilot_readiness_reviews", to: "pilot_readiness_reviews#create"
        resources :pilot_readiness_reviews, only: [] do
          member do
            post :approve
            post :revoke
            post :reject
          end
        end
        get "events/:event_id/pilot_validation", to: "pilot_validation_reviews#show"
        post "events/:event_id/pilot_validation_reviews", to: "pilot_validation_reviews#create"
        resources :pilot_validation_reviews, only: [] do
          member do
            post :approve
            post :revoke
            post :reject
          end
        end
        get "events/:event_id/event_day_rehearsal", to: "event_day_rehearsal_reviews#show"
        post "events/:event_id/event_day_rehearsal_reviews", to: "event_day_rehearsal_reviews#create"
        post "events/:event_id/roster_import_erasures", to: "roster_import_erasures#create", format: false
        resources :event_day_rehearsal_reviews, only: [] do
          member do
            post :approve
            post :revoke
            post :reject
          end
        end
        get "events/:event_id/live_money_proof", to: "live_money_proof_reviews#show"
        post "events/:event_id/live_money_proof_authorizations", to: "live_money_proof_authorizations#create"
        resources :live_money_proof_authorizations, only: [] do
          member do
            post :approve
            post :revoke
          end
        end
        post "events/:event_id/live_money_proof_reviews", to: "live_money_proof_reviews#create"
        resources :live_money_proof_reviews, only: [] do
          member do
            post :approve
            post :revoke
            post :reject
          end
        end
        get "events/:event_id/live_pilot", to: "live_pilot_reviews#show"
        post "events/:event_id/live_pilot_reviews", to: "live_pilot_reviews#create"
        resources :live_pilot_reviews, only: [] do
          member do
            post :approve
            post :revoke
            post :reject
            post :start, to: "live_pilot_runs#start"
          end
        end
        resources :live_pilot_runs, only: [] do
          member do
            post :pause
            post :resume
            post :complete
            post :abort
            post :checkpoint
            post :incidents, to: "live_pilot_incidents#create"
          end
        end
        resources :live_pilot_incidents, only: [] do
          member { post :resolve }
        end
        get "events/:event_id/pilot_closeout", to: "pilot_closeout_reviews#show"
        post "events/:event_id/pilot_closeout_reviews", to: "pilot_closeout_reviews#create"
        resources :pilot_closeout_reviews, only: [] do
          member do
            post :approve
            post :revoke
            post :reject
          end
        end
        resources :users, only: [:index, :update]
        resources :platform_invitations, only: [:index, :create, :destroy] do
          member { post :resend }
        end
        resources :organizations, only: [:index, :show, :create] do
          resources :memberships, only: [:index, :create, :update, :destroy], controller: "organization_memberships" do
            member do
              post :resend
              post :invitation_link
              post :transfer_ownership
            end
          end
        end
        resources :organizer_profiles, only: [:update]
        resources :orders, only: [:index] do
          # Stripe early fraud warning: cancel the tickets and refund as fraudulent.
          post :fraud_refund, on: :member
          # An administrator's refund decision, including after an event paid out.
          get :refund_options, on: :member
          post :refund, on: :member
        end
        resources :connected_accounts, only: [:update] do
          member do
            post :approve_payout_method
            post :request_payout_changes
          end
          resources :payment_readiness_reviews, only: [:create]
        end
        resources :payment_readiness_reviews, only: [] do
          member do
            patch :approve
            post :revoke
            post :reject
          end
        end
        resources :platform_capabilities, only: [:index]
        post "platform_capabilities/:capability/reviews", to: "platform_capability_reviews#create"
        post "platform_capabilities/:capability/quick_approve", to: "platform_capability_reviews#quick_approve"
        resources :platform_capability_reviews, only: [] do
          member do
            post :approve
            post :revoke
            post :reject
          end
        end
        resources :card_present_accounts, only: [:create, :update]
        resources :balance_adjustments, only: [:index, :create, :destroy]
        resources :payouts, only: [:index, :create, :update] do
          post :check_amount_adjustment, on: :member
          post :release_hold, on: :member
        end
        # Bank-transfer schedule: what is due, the 10% reserve and its release.
        get "payout_schedule", to: "payout_schedules#index"
        post "payout_schedule/:event_id/reserve", to: "payout_schedules#hold_reserve"
        post "payout_schedule/:event_id/release", to: "payout_schedules#release_reserve"
        post "payout_schedule/:event_id/finalize", to: "payout_schedules#finalize"
        resources :disputes, only: [:index] do
          member do
            get :evidence_packet
          end
        end
        resources :reconciliation_exceptions, only: [:index, :show] do
          member do
            post :resolve
            post :refund_buyer
          end
        end
        resources :audit_logs, only: [:index]
        resources :activity_log_exports, only: [:create, :show] do
          get :download, on: :member
        end
        resource :marketplace, only: [:show], controller: "marketplace"
        resources :marketplace_collections, except: [:show]
        resources :distribution_partners, except: [:show]
        resources :distribution_links, except: [:show]
        resources :venues, except: [:show]

        # Maintenance
        post "maintenance/complete_past_events", to: "maintenance#complete_past_events"
      end

      namespace :support do
        get "search", to: "search#index"
        resources :message_deliveries, only: [:index] do
          member { post :resend }
          collection do
            post "orders/:order_id/fulfill", to: "message_deliveries#fulfill"
            post :bulk_resend
          end
        end
        resources :notes, only: [:index, :create]
      end
    end
  end
end
