Rails.application.routes.draw do
  # Define your application routes per the DSL in https://guides.rubyonrails.org/routing.html

  # Reveal health status on /up that returns 200 if the app boots with no exceptions, otherwise 500.
  # Can be used by load balancers and uptime monitors to verify that the app is live.
  get "up" => "rails/health#show", as: :rails_health_check

  # Legacy sails path, kept outside the /api/v1 namespace because that is where
  # the URL already sits in subscribers' calendar apps. See
  # Api::V1::CalendarsController#legacy_group.
  get "group/icalendar", to: "api/v1/calendars#legacy_group"

  # OIDC pins these to the root of the issuer origin — a relying party fetches
  # /.well-known/openid-configuration and expects to find everything else from
  # there. They cannot move under /api/v1.
  get ".well-known/openid-configuration", to: "well_known#openid_configuration"
  get ".well-known/jwks.json",            to: "well_known#jwks"
  # The browser entry point a generic OIDC library navigates to; 302s to the
  # consent page in the web app. The JSON authorize endpoints the consent page
  # itself calls are under /api/v1/oauth.
  get "oauth/authorize", to: "well_known#authorize_redirect"

  # Render dynamic PWA files from app/views/pwa/* (remember to link manifest in application.html.erb)
  # get "manifest" => "rails/pwa#manifest", as: :pwa_manifest
  # get "service-worker" => "rails/pwa#service_worker", as: :pwa_service_worker

  # Defines the root path route ("/")
  # root "posts#index"

  namespace :api do
    namespace :v1 do
      # Handle availability while typing (sign-up, group creation). Public.
      get "handles/check", to: "handles#check"

      # Auth (no JWT required, except bind_email)
      post "auth/login_code_status", to: "auth#login_code_status"
      post "auth/request_code",   to: "auth#request_code"
      post "auth/verify_code",    to: "auth#verify_code"
      # CN only — both 404 unless PHONE_LOGIN_ENABLED=true.
      post "auth/request_phone_code", to: "auth#request_phone_code"
      post "auth/verify_phone_code",  to: "auth#verify_phone_code"
      post "auth/bind_phone",         to: "auth#bind_phone"
      get  "auth/nonce",          to: "auth#nonce"
      post "auth/verify_wallet",  to: "auth#verify_wallet"
      post "auth/verify_google",  to: "auth#verify_google"
      post "auth/wechat_miniprogram_phone", to: "auth#wechat_miniprogram_phone"
      post "auth/wechat_miniprogram", to: "auth#wechat_miniprogram"
      get "auth/soda_oauth", to: "auth#soda_oauth_config"
      post "auth/soda_oauth", to: "auth#soda_oauth_signin"
      post "auth/trusted_signin", to: "auth#trusted_signin"
      post "auth/bind_email",     to: "auth#bind_email"
      # Both a session and NEXT_TOKEN — see AuthController#bind_wechat.
      post "auth/bind_wechat",    to: "auth#bind_wechat"

      # OAuth 2.0 / OIDC provider. See design/OAUTH_PROVIDER_PLAN.md.
      # The core endpoints authenticate by client credentials or OAuth bearer
      # token, not by a sola session, so OauthController skips authenticate!.
      get  "oauth/authorize", to: "oauth#authorize_info"
      post "oauth/authorize", to: "oauth#authorize_decision"
      post "oauth/wifi_admission", to: "oauth#wifi_admission"
      post "oauth/token",     to: "oauth#token"
      # OIDC Core §5.3.1 requires UserInfo to answer on both verbs — a client
      # that sends the token in a form body rather than a header needs POST.
      get  "oauth/userinfo",  to: "oauth#userinfo"
      post "oauth/userinfo",  to: "oauth#userinfo"
      post "oauth/revoke",    to: "oauth#revoke"
      get  "oauth/identity",  to: "oauth#identity"

      # Developer portal and the user's own consent management (session JWT).
      resources :oauth_applications, path: "oauth/applications", except: %i[new edit] do
        member do
          post :rotate_secret
        end
      end
      resources :oauth_grants, path: "oauth/grants", only: %i[index destroy]

      post "groups/:id/resubmit", to: "groups#resubmit"
      get "activities/:id/review", to: "activities#review"
      resources :content_reports, only: [:create]
      get "admin/stats/weekly", to: "admin_stats#weekly"
      get "admin/fee_settings", to: "admin_fee_settings#show"
      patch "admin/fee_settings", to: "admin_fee_settings#update"
      get "admin/fee_settings/groups", to: "admin_fee_settings#groups"
      get "admin/content_reports", to: "admin_content_reports#index"
      post "admin/content_reports/:id/review", to: "admin_content_reports#review"
      post "admin/content_reports/:id/restore", to: "admin_content_reports#restore"
      get "admin/campaign_reviews", to: "campaign_reviews#index"
      post "admin/campaign_reviews/:id/review", to: "campaign_reviews#review"
      get "admin/group_reviews", to: "group_reviews#index"
      post "admin/group_reviews/:id/review", to: "group_reviews#review"

      # Platform admins only — gated on users.admin.
      resources :oauth_admin_applications, path: "oauth/admin/applications", only: %i[index show] do
        member do
          post :review
          post :disable
          post :lift_block
        end
      end

      # Uploads to the datastore.sola.day bucket (see ObjectStore). "file" is
      # the document rail used by image/file form fields; "image" is unchanged.
      post "upload/image", to: "uploads#image"
      post "upload/file",  to: "uploads#file"

      # Standalone forms — a form with no event behind it. The event-attached
      # form lives at /events/:event_id/form and is a different controller;
      # these two never address the same URL.
      #
      # `forms/submissions` is declared BEFORE the :slug member routes, or it
      # would be swallowed as a form whose slug is "submissions".
      get  "forms/submissions",              to: "standalone_forms#my_submissions"
      get  "forms",                          to: "standalone_forms#index"
      post "forms",                          to: "standalone_forms#create"
      get    "forms/:slug",                  to: "standalone_forms#show"
      patch  "forms/:slug",                  to: "standalone_forms#update"
      delete "forms/:slug",                  to: "standalone_forms#destroy"
      get  "forms/:slug/submissions",        to: "standalone_forms#submissions"
      post "forms/:slug/submissions",        to: "standalone_forms#submit"
      get  "forms/:slug/my_submission",      to: "standalone_forms#my_submission"

      # Public calendar feeds (subscribable in Apple Calendar / Google via webcal).
      # `.ics` suffix optional so subscription URLs can end in .ics.
      get "events/:id/calendar(.ics)", to: "calendars#event", as: :event_calendar
      get "groups/:id/calendar(.ics)", to: "calendars#group", as: :group_calendar

      # Public discovery (homepage + global search)
      get "discovery/home", to: "discovery#home"
      get "discovery/community", to: "discovery#community"
      get "discovery/feed", to: "discovery#index"
      get "discover", to: "discover#index"
      get "search",         to: "search#index"
      get "search/suggest", to: "search#suggest"
      post "search/click",  to: "search#click"

      # Before `resources :users`, or /users/by_email resolves to #show with
      # id "by_email".
      get "users/:id/topics", to: "topics#user_index"
      get "users/role_candidates", to: "users#role_candidates"
      get "users/suggestions", to: "users#suggestions"
      get "users/by_email", to: "users#by_email"

      # Resources
      get "registrations", to: "participants#mine"
      get "registrations/:id", to: "participants#registration"

      resources :users, only: %i[show update] do
        member do
          get :groups
        end
      end
      resources :platform_admins, only: %i[index create destroy]

      resources :follows, only: %i[index create destroy]
      resources :blocks, only: %i[index create destroy]
      # Direct messages. Off unless MESSAGES_ENABLED is set — design/DIRECT_MESSAGES.md.
      resources :conversations, only: %i[index show create destroy] do
        collection do
          get :unread_count
        end
        member do
          get  :messages
          post :messages, action: :create_message
          post :read
          post :accept
          post :mute
          post :unmute
        end
      end
      get  "users/:user_id/dm_permission", to: "conversations#permission"
      post "messages/:id/report", to: "conversations#report"
      get  "messages/:id/context", to: "conversations#context"
      resources :reports, only: %i[index create] do
        member do
          post :resolve
        end
      end

      get "group_invites/pending", to: "group_invites#pending"
      get "group_invites/:id", to: "group_invites#show"

      # Before `resources :groups`, or /groups/directory resolves to #show with
      # id "directory".
      get "groups/directory", to: "groups#directory"
      get "groups/popup_city_applications", to: "groups#popup_city_applications"

      resources :groups, except: %i[new edit] do
        member do
          post :freeze
          post :send_email
          post :popup_city_review
        end
        get "deleted_event_history", to: "event_activities#deleted_events"
        resources :community_projects, only: %i[index show create update] do
          member do
            post :hide
            post :invite
            post "members/:member_id/accept", action: :accept
            delete "members/:member_id", action: :remove_member
            get :comments
            post :comments, action: :comment
            delete "comments/:comment_id", action: :remove_comment
          end
        end
        patch "members/:user_id/group_passes", to: "tickets#update_group_passes"
        post "group_pass_tracks/lookup", to: "group_pass_tracks#lookup"
        patch "group_pass_tracks", to: "group_pass_tracks#update"
        patch "group_pass_tracks/tickets/:ticket_id", to: "group_pass_tracks#configure"
        resources :memberships, only: %i[index create update destroy] do
          post :lookup_emails, on: :collection
          post :check, on: :collection
        end
        resources :group_invites, only: %i[index create destroy] do
          member do
            post :accept
            post :accept_request
            post :revoke
          end
          collection do
            post :lookup
            post :request_invite
            post :send_with_code
            post :accept_with_code
          end
        end
      end

      get "cities", to: "cities#index"
      resources :campaigns, only: %i[index show create update destroy]

      get "events/:event_id/discussion", to: "event_discussions#index"
      post "events/:event_id/discussion", to: "event_discussions#create"
      resources :events, except: %i[new edit] do
        resources :activities, only: :index, controller: :event_activities
        collection do
          get :pending_approval
          get :tag_suggestions
          get :days
        end
        member do
          post :approve
          post :reject
        end
        resources :participants, only: %i[index create update destroy] do
          member do
            post :approve
            post :reject
          end
          collection do
            post :check_in
            get :ticket_pass
          end
        end
        resources :event_roles,  only: %i[index create update destroy]

        get    "form",             to: "forms#get_event_form"
        post   "form",             to: "forms#save_event_form"
        delete "form",             to: "forms#clear_event_form"
        get    "form/submission",  to: "forms#get_submission"
        get    "form/my_submission", to: "forms#my_submission"
        patch  "form/submission",  to: "forms#update_submission"
        get    "form/submissions", to: "forms#list_submissions"

        get    "ticket_waitlist", to: "tickets#waitlist_roster"
        delete "ticket_waitlist/:entry_id", to: "tickets#remove_waitlist_entry"
        resources :tickets, only: %i[index create]
        patch  "tickets/:ticket_id", to: "tickets#update"
        delete "tickets/:ticket_id", to: "tickets#destroy"
        post "tickets/:ticket_id/rsvp", to: "tickets#rsvp"
        post "tickets/:ticket_id/waitlist", to: "tickets#join_waitlist"
        delete "tickets/:ticket_id/waitlist", to: "tickets#leave_waitlist"
      end

      resources :places,   only: %i[index show create] do
        collection do
          get :search
        end
      end
      resources :venues,   only: %i[index show create update destroy] do
        member do
          post :availability, to: "venues#set_availability"
          get :conflict
        end
      end
      resources :tracks,   only: %i[index show create update destroy]
      resources :markers,  only: %i[index show create update destroy]

      # Teams — named subsets of a group's members. Team is to a group's
      # members what Track is to its events: a grouping that is also an
      # identity, and something later features can hang off.
      resources :teams, only: %i[index create update destroy] do
        member do
          get    :members
          post   "members", to: "teams#add_member"
          delete "members/:user_id", to: "teams#remove_member"
        end
      end

      # Discussion boards. Off unless DISCUSSION_ENABLED is set, and off per
      # group unless groups.discussion_enabled — see design/DISCUSSION_PLAN.md.
      # The model is DiscussionCategory-free on purpose: `Category` reads the
      # same from the URL to the SDK, and this is the only categories resource.
      resources :categories, only: %i[index create update destroy]
      resources :topics, only: %i[index show create update destroy] do
        member do
          post :pin
          post :unpin
          post :close
          post :open
          post :flag
          post :unflag
          post :restore
        end
        resources :replies, only: %i[index create], shallow: false
      end
      resources :replies, only: %i[update destroy] do
        member do
          post :flag
          post :unflag
          post :restore
        end
      end

      # Polls. Off unless POLL_ENABLED is set, and off per group unless
      # groups.poll_enabled — see design/POLL_MODULE.md.
      resources :polls, only: %i[index show create update destroy] do
        member do
          post   :vote
          delete :vote, action: :retract
          post   :close
          post   :flag
          post   :unflag
          post   :restore
          get    :export
        end
      end

      # Community profiles. Off unless SOCIAL_PROFILE_ENABLED is set, and off
      # per group unless groups.social_profile_enabled — design/SOCIAL_PROFILE.md.
      get    "groups/:group_id/social_profiles",      to: "social_profiles#index"
      get    "groups/:group_id/social_profiles/mine", to: "social_profiles#mine"
      put    "groups/:group_id/social_profiles/mine", to: "social_profiles#upsert"
      delete "groups/:group_id/social_profiles/mine", to: "social_profiles#destroy_mine"
      resources :social_profiles, only: %i[show destroy] do
        member do
          post :hide
          post :unhide
        end
      end

      # Hackathons. Same two-switch gate as polls (HACKATHON_ENABLED +
      # groups.hackathon_enabled) — see design/HACKATHON_MODULE.md.
      resources :hackathons, only: %i[index show create update destroy] do
        member do
          post  :publish
          post  :unpublish
          patch :tracks
          post  :judges_team
          post  :flag
          post  :unflag
          post  :restore
          get   :export
        end
      end
      resources :hackathon_projects, only: %i[index show create update destroy] do
        member do
          post   :submit
          delete :submit, action: :unsubmit
          post   :review
          post   :award
          post   :star
          delete :star, action: :unstar
          delete :join, action: :leave
          post   :members, action: :add_member
          delete "members/:user_id", action: :remove_member
          post   :transfer
          post   :flag
          post   :unflag
        end
      end

      # Remember (shared commemorative badge). Static paths before :voucher_id.
      get  "remember/meta",               to: "remember#meta"
      get  "remember/related_groups",     to: "remember#related_groups"
      post "remember",                    to: "remember#create"
      get  "remember/:voucher_id",        to: "remember#show"
      post "remember/:voucher_id/join",   to: "remember#join"
      post "remember/:voucher_id/cancel", to: "remember#cancel"
      post "remember/:voucher_id/mint",   to: "remember#mint"

      post  "recurring",                    to: "recurring#create"
      get   "recurring/:id",                to: "recurring#show"
      patch "recurring/:recurring_id",      to: "recurring#update"
      post  "recurring/:recurring_id/cancel", to: "recurring#cancel"

      resources :badge_classes, only: %i[index show create] do
        collection do
          get :by_user
        end
        member do
          get :invites
        end
      end

      resources :badges, only: %i[index show update] do
        member do
          post :transfer
          post :burn
          post :swap
          post :swap_code
        end
      end

      # Present only when STRIPE_ENABLED (the controller 404s otherwise).
      resources :stripe_settings, only: %i[index create update destroy] do
        collection do
          # The EVENT OWNER's keys (masked), for the ticket-form picker when a
          # co-host/manager edits someone else's event. Read-only — keys are
          # managed exclusively by their owner through the routes above.
          get :for_event
        end
        # Second try at the webhook endpoint for a key saved without it.
        member { post :retry_webhook }
      end

      # Present only when WECHAT_PAY_ENABLED (the controller 404s otherwise).
      get "withdrawals/groups",  to: "withdrawals#groups"
      get "withdrawals/balance", to: "withdrawals#balance"
      resources :withdrawals, only: %i[index create]
      # Platform admins only — gated on users.admin. NOT behind
      # WECHAT_PAY_ENABLED: an SG admin should still be able to see/settle
      # historical CN withdrawals if deployments are ever consolidated.
      resources :admin_withdrawals, path: "admin/withdrawals", only: %i[index show update]
      # Per-group rule for who bears the service fee on a WeChat Pay refund.
      resources :admin_refund_fees, path: "admin/refund_fees", only: %i[index update]

      resources :vouchers, only: %i[index show create] do
        collection do
          post :send_badge
          post :send_badge_by_address
          post :send_badge_by_email
        end
        member do
          get :code, action: :get_code
          post :revoke
          post :use
          post :reject_badge
        end
      end

      post "tickets/verify_payment",         to: "tickets#verify_payment"
      post "tickets/report_crypto_tx",       to: "tickets#report_crypto_tx"
      post "tickets/cancel_unpaid_item",      to: "tickets#cancel_unpaid_item"
      post "tickets/set_payment_status",      to: "tickets#set_payment_status"
      post "tickets/checkout_session",        to: "tickets#checkout_session"
      post "tickets/:ticket_item_id/self_service_cancel", to: "tickets#self_service_cancel"
      post "tickets/:ticket_item_id/refund",  to: "tickets#refund"
      # Surf mini program: an attendee asks the organizer for a refund, who
      # approves it through tickets#refund (refund_request_id) or rejects it.
      post "tickets/:ticket_item_id/refund_requests", to: "refund_requests#create"
      post "refund_requests/:id/reject",              to: "refund_requests#reject"
      # Signed per-setting webhook receiver (provisioned by StripeGateway).
      post "webhooks/stripe/:stripe_setting_id", to: "stripe_webhooks#create"
      post "tickets/wechat_prepay",           to: "tickets#wechat_prepay"
      # WeChat Pay callbacks — payment and refund both land here and are told
      # apart by event_type. The URL is what we send as notify_url, so it must
      # stay stable: WeChat retries against it for 24 hours.
      post "webhooks/wechat/:wechat_pay_setting_id", to: "wechat_pay_webhooks#create"
      post "tickets/add_group_ticket_item",   to: "tickets#add_group_ticket_item"
      post "tickets/invite_group_passes",   to: "tickets#invite_group_passes"
      get  "tickets/list_group_ticket_types", to: "tickets#list_group_ticket_types"
      post "tickets/set_coupon",              to: "tickets#set_coupon"
      get  "tickets/check_coupon",            to: "tickets#check_coupon"
      get  "tickets/get_coupon",              to: "tickets#get_coupon"
      get  "tickets/coupon_price",            to: "tickets#coupon_price"
      get  "tickets/order_summary",           to: "tickets#order_summary"
      get  "tickets/list",                    to: "tickets#list"
      get  "tickets/my_restricted_orders",    to: "tickets#my_restricted_orders"
      get  "tickets/coupons",                 to: "tickets#coupons"
      get  "tickets/coupon",                  to: "tickets#coupon"
      get  "tickets/coupon_usage",            to: "tickets#coupon_usage"


      resources :activities, only: %i[index] do
        collection do
          get :tasks
          get :summary
          post :mark_read
        end
      end

      resources :comments, only: %i[index create] do
        collection do
          post :star
          post :unstar
        end
        member do
          post :remove
        end
      end
    end
  end
  unless ENV["SERVE_WEB_APP"] == "true"
    # Someone opening the API host in a browser gets a short note instead of a 404.
    root to: ->(_env) {
      [200, {"content-type" => "text/plain; charset=utf-8", "cache-control" => "public, max-age=300"},
       ["Surf API 服务运行中。这是后端接口地址，不提供网页。\n" \
        "请访问 https://web.soda.fan 或在微信中打开 Surf 小程序。\n\n" \
        "This is the Surf API. Visit https://web.soda.fan to use Surf.\n"]]
    }
  end
  if ENV["SERVE_WEB_APP"] == "true"
    root "web#index"
    # Static middleware handles existing files first. Missing assets and unknown
    # API / identity paths must stay 404, not receive an HTML SPA fallback.
    get "*path", to: "web#index", constraints: ->(request) {
      request.path !~ %r{\A/(?:api|\.well-known|up|rails|assets|web-assets)(?:/|\z)} &&
        File.extname(request.path).empty? && request.format.html?
    }
  end

end
