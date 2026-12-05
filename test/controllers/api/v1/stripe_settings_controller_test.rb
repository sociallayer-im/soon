require "test_helper"

class Api::V1::StripeSettingsControllerTest < ActionDispatch::IntegrationTest
  include FactoryHelpers

  setup do
    @user = create_user
    ENV["STRIPE_ENABLED"] = "true"
  end

  teardown do
    ENV.delete("STRIPE_ENABLED")
  end

  test "the whole controller 404s when STRIPE_ENABLED is not set (CN deployments)" do
    ENV.delete("STRIPE_ENABLED")
    get "/api/v1/stripe_settings", headers: auth_headers(@user)
    assert_response :not_found
  end

  test "create validates the key against Stripe, stores the account id, and never echoes the key" do
    StripeGateway.stub :validate_key, "acct_123" do
      StripeGateway.stub :create_webhook_endpoint, [ "we_1", "whsec_abc" ] do
        post "/api/v1/stripe_settings",
          params: { stripe_setting: { name: "My key", secret_key: "sk_live_verysecret1234" } },
          headers: auth_headers(@user)
      end
    end
    assert_response :created

    assert_equal "acct_123", json_response["account_id"]
    assert_equal "live", json_response["mode"]
    assert_equal "…1234", json_response["masked_key"]
    assert_equal false, json_response["delayed_confirmation"]
    assert_not response.body.include?("verysecret"), "the secret key must never appear in a response"

    setting = StripeSetting.find(json_response["id"])
    assert_equal "whsec_abc", setting.webhook_secret
    assert_equal "we_1", setting.webhook_endpoint_id
  end

  test "a key Stripe rejects is not saved" do
    raises = ->(_key) { raise StripeGateway::InvalidKey }
    StripeGateway.stub :validate_key, raises do
      post "/api/v1/stripe_settings",
        params: { stripe_setting: { name: "Bad", secret_key: "sk_live_nope" } },
        headers: auth_headers(@user)
    end
    assert_response :unprocessable_entity
    assert_equal 0, @user.stripe_settings.count
  end

  test "failed webhook provisioning still saves the key, flagged delayed_confirmation" do
    StripeGateway.stub :validate_key, "acct_123" do
      StripeGateway.stub :create_webhook_endpoint, nil do
        post "/api/v1/stripe_settings",
          params: { stripe_setting: { name: "RK", secret_key: "rk_test_limited123" } },
          headers: auth_headers(@user)
      end
    end
    assert_response :created
    assert_equal true, json_response["delayed_confirmation"]
    assert_equal "test", json_response["mode"], "rk_test_ prefix must be detected as test mode"
  end

  test "index lists only the caller's keys" do
    other = create_user
    StripeSetting.create!(user: @user, name: "Mine", secret_key: "sk_live_a")
    StripeSetting.create!(user: other, name: "Theirs", secret_key: "sk_live_b")

    get "/api/v1/stripe_settings", headers: auth_headers(@user)
    assert_response :success
    assert_equal [ "Mine" ], json_response.map { |s| s["name"] }
  end

  test "update can rename without re-validating; another user's setting 404s" do
    setting = StripeSetting.create!(user: @user, name: "Old", secret_key: "sk_live_a")

    patch "/api/v1/stripe_settings/#{setting.id}",
      params: { stripe_setting: { name: "New" } }, headers: auth_headers(@user)
    assert_response :success
    assert_equal "New", setting.reload.name

    other = create_user
    patch "/api/v1/stripe_settings/#{setting.id}",
      params: { stripe_setting: { name: "Hijack" } }, headers: auth_headers(other)
    assert_response :not_found
  end

  test "for_event lists the EVENT OWNER's active keys to anyone who can edit the event" do
    owner = create_user
    group = create_group(owner: owner)
    event = create_event(group: group, owner: owner)
    StripeSetting.create!(user: owner, name: "Owner key", secret_key: "sk_live_o")
    StripeSetting.create!(user: owner, name: "Broken", secret_key: "sk_live_b", status: "invalid")
    manager = create_user
    create_membership(user: manager, group: group, role: "manager")

    # A manager (can update the event) sees the owner's active keys — masked.
    get "/api/v1/stripe_settings/for_event", params: { event_id: event.id }, headers: auth_headers(manager)
    assert_response :success
    assert_equal [ "Owner key" ], json_response.map { |s| s["name"] }
    assert_not response.body.include?("sk_live_o")

    # An outsider with no edit rights gets nothing.
    get "/api/v1/stripe_settings/for_event", params: { event_id: event.id }, headers: auth_headers(create_user)
    assert_response :forbidden
  end

  test "key rotation is blocked while orders are in flight (rename stays allowed)" do
    setting = StripeSetting.create!(user: @user, name: "K", secret_key: "sk_live_a")
    group = create_group(owner: @user)
    event = create_event(group: group, owner: @user)
    ticket = create_ticket(event: event)
    TicketItem.create!(ticket: ticket, event: event, user: create_user, ticket_type: "event",
      status: "pending", amount: 1000, stripe_setting_id: setting.id)

    patch "/api/v1/stripe_settings/#{setting.id}",
      params: { stripe_setting: { secret_key: "sk_live_other_account" } }, headers: auth_headers(@user)
    assert_response :unprocessable_entity
    assert_match "cannot be rotated", json_response["error"]
    assert_equal "sk_live_a", setting.reload.secret_key

    patch "/api/v1/stripe_settings/#{setting.id}",
      params: { stripe_setting: { name: "Renamed" } }, headers: auth_headers(@user)
    assert_response :success
    assert_equal "Renamed", setting.reload.name
  end

  test "destroy is blocked while the key has pending or recently paid orders" do
    setting = StripeSetting.create!(user: @user, name: "K", secret_key: "sk_live_a")
    group = create_group(owner: @user)
    event = create_event(group: group, owner: @user)
    ticket = create_ticket(event: event)
    item = TicketItem.create!(ticket: ticket, event: event, user: create_user, ticket_type: "event",
      status: "pending", amount: 1000, stripe_setting_id: setting.id)

    delete "/api/v1/stripe_settings/#{setting.id}", headers: auth_headers(@user)
    assert_response :unprocessable_entity
    assert StripeSetting.exists?(setting.id)

    # Terminal order → deletable.
    item.update!(status: "cancelled")
    StripeGateway.stub :delete_webhook_endpoint, nil do
      delete "/api/v1/stripe_settings/#{setting.id}", headers: auth_headers(@user)
    end
    assert_response :no_content
    assert_not StripeSetting.exists?(setting.id)
  end

  test "a key can be saved without a name" do
    StripeGateway.stub :validate_key, "acct_123" do
      StripeGateway.stub :create_webhook_endpoint, [ "we_1", "whsec_abc" ] do
        post "/api/v1/stripe_settings", params: { stripe_setting: { secret_key: "sk_test_abcd1234" } },
          headers: auth_headers(@user)
        assert_response :created
        assert_equal "Stripe (test)", json_response["name"]

        post "/api/v1/stripe_settings", params: { stripe_setting: { name: " ", secret_key: "rk_live_abcd5678" } },
          headers: auth_headers(@user)
        assert_response :created
        assert_equal "Stripe", json_response["name"]
      end
    end
  end

  test "retry_webhook provisions the endpoint a key was saved without, and only then" do
    setting = StripeSetting.create!(user: @user, name: "k", secret_key: "rk_live_abcd1234")
    other = create_user

    post "/api/v1/stripe_settings/#{setting.id}/retry_webhook", headers: auth_headers(other)
    assert_response :not_found

    StripeGateway.stub :create_webhook_endpoint, nil do
      post "/api/v1/stripe_settings/#{setting.id}/retry_webhook", headers: auth_headers(@user)
    end
    assert_response :unprocessable_entity
    assert_nil setting.reload.webhook_secret

    StripeGateway.stub :create_webhook_endpoint, [ "we_9", "whsec_new" ] do
      post "/api/v1/stripe_settings/#{setting.id}/retry_webhook", headers: auth_headers(@user)
    end
    assert_response :success
    assert_equal false, json_response["delayed_confirmation"]
    assert_equal "whsec_new", setting.reload.webhook_secret

    # Already provisioned: must not create a second endpoint.
    StripeGateway.stub :create_webhook_endpoint, ->(_) { flunk "must not provision twice" } do
      post "/api/v1/stripe_settings/#{setting.id}/retry_webhook", headers: auth_headers(@user)
    end
    assert_response :success
    assert_not response.body.include?("whsec"), "the signing secret must never appear in a response"
  end

  test "the list says how many ticket prices charge to each key" do
    setting = StripeSetting.create!(user: @user, name: "k", secret_key: "sk_live_abcd1234")
    event = create_event(group: create_group(owner: @user), owner: @user)
    create_payment_method(item: create_ticket(event: event), stripe_setting_id: setting.id)

    get "/api/v1/stripe_settings", headers: auth_headers(@user)
    assert_response :success
    assert_equal 1, json_response.find { |s| s["id"] == setting.id }["tickets_count"]
  end

  test "the same Stripe account cannot be connected twice in one mode" do
    StripeGateway.stub :validate_key, "acct_same" do
      StripeGateway.stub :create_webhook_endpoint, [ "we_1", "whsec_abc" ] do
        post "/api/v1/stripe_settings", params: { stripe_setting: { name: "First", secret_key: "sk_live_aaaa1111" } },
          headers: auth_headers(@user)
        assert_response :created

        post "/api/v1/stripe_settings", params: { stripe_setting: { name: "Again", secret_key: "rk_live_bbbb2222" } },
          headers: auth_headers(@user)
        assert_response :unprocessable_entity
        assert_match "already connected as \"First\"", json_response["error"]
        assert_not response.body.include?("aaaa1111".first(4)), "only the masked tail may be named"

        # The account's test key is a different stream of events — allowed.
        post "/api/v1/stripe_settings", params: { stripe_setting: { secret_key: "sk_test_cccc3333" } },
          headers: auth_headers(@user)
        assert_response :created

        # Renaming the existing one is not "connecting it again".
        first = @user.stripe_settings.find_by!(name: "First")
        patch "/api/v1/stripe_settings/#{first.id}", params: { stripe_setting: { name: "Renamed" } },
          headers: auth_headers(@user)
        assert_response :success
      end
    end
    assert_equal 2, @user.stripe_settings.count
  end

  test "a key with a partially refunded or disputed order cannot be removed" do
    setting = StripeSetting.create!(user: @user, name: "k", secret_key: "sk_live_abcd1234")
    event = create_event(group: create_group(owner: @user), owner: @user)
    item = TicketItem.create!(ticket: create_ticket(event: event), event: event, user: create_user,
      ticket_type: "event", status: "partially_refunded", amount: 1000, currency: "usd",
      payment_provider: "stripe", stripe_setting_id: setting.id, paid_at: 1.day.ago)

    delete "/api/v1/stripe_settings/#{setting.id}", headers: auth_headers(@user)
    assert_response :unprocessable_entity

    item.update_columns(status: "disputed", paid_at: 1.year.ago)
    delete "/api/v1/stripe_settings/#{setting.id}", headers: auth_headers(@user)
    assert_response :unprocessable_entity
    assert StripeSetting.exists?(setting.id)
  end
end
