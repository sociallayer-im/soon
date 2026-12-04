require "test_helper"

# events:read / events:write on /api/v1 (design/SOCIAL_PROFILE.md §8.5): a
# third-party token acts as its user through the same policies, only on the
# endpoints that opted in, and never on tickets or payments.
class Api::V1::OauthEventsWriteTest < ActionDispatch::IntegrationTest
  include ContentSafetyTestGateway
  def setup
    @owner = create_user
    @group = create_group(owner: @owner)
    @client, = create_oauth_application
    @write = OauthAccessToken.issue(user: @owner, application: @client, scopes: %w[openid events:write])
    @read  = OauthAccessToken.issue(user: @owner, application: @client, scopes: %w[openid events:read])
  end

  def bearer(token) = { "Authorization" => "Bearer #{token.plaintext_token}" }

  def event_body(**attrs)
    { event: { title: "From an app", group_id: @group.id, start_time: 2.days.from_now.iso8601,
               end_time: (2.days.from_now + 1.hour).iso8601, timezone: "Asia/Shanghai" }.merge(attrs) }
  end

  test "events:write creates, edits and cancels an event as the user" do
    post "/api/v1/events", params: event_body, headers: bearer(@write), as: :json
    assert_response :created
    event = Event.find(json_response["id"])
    assert_equal @owner.id, event.owner_id

    patch "/api/v1/events/#{event.id}", params: { event: { title: "Renamed" } }, headers: bearer(@write), as: :json
    assert_response :ok
    assert_equal "Renamed", event.reload.title
    assert EventActivity.where(event_id: event.id).where("source LIKE ?", "oauth:%").exists?,
           "history records the app"

    delete "/api/v1/events/#{event.id}", headers: bearer(@write)
    assert_includes [ 204, 202 ], response.status
  end

  test "without events:write the token is refused with the scope it lacks" do
    post "/api/v1/events", params: event_body, headers: bearer(@read), as: :json
    assert_response :forbidden
    assert_equal "events:write", json_response["scope"]
  end

  test "the token cannot do what its user cannot" do
    other_group = create_group(owner: create_user, can_publish_event: "manager")
    post "/api/v1/events", params: event_body(group_id: other_group.id), headers: bearer(@write), as: :json
    assert_response :forbidden
  end

  test "tickets and payments stay on sola.day" do
    post "/api/v1/events", params: event_body.merge(tickets: [ { title: "VIP" } ]), headers: bearer(@write), as: :json
    assert_response :forbidden
    assert_equal 0, Event.where(title: "From an app").count

    event = create_event(group: @group, owner: @owner)
    create_ticket(event: event)
    delete "/api/v1/events/#{event.id}", headers: bearer(@write)
    assert_response :forbidden
  end

  test "registration, approval and check-in work with events:write" do
    attendee = create_user
    token = OauthAccessToken.issue(user: attendee, application: @client, scopes: %w[events:write])
    event = create_event(group: @group, owner: @owner, require_approval: true)

    post "/api/v1/events/#{event.id}/participants", params: {}, headers: bearer(token), as: :json
    assert_response :success
    participant = event.participants.find_by!(user_id: attendee.id)
    assert_equal "pending", participant.status

    post "/api/v1/events/#{event.id}/participants/#{participant.id}/approve", headers: bearer(@write)
    assert_response :success
    assert_equal "attending", participant.reload.status
  end

  test "events:read personalises the public reads; a bad token falls back to anonymous" do
    event = create_event(group: @group, owner: @owner)
    get "/api/v1/events/#{event.id}", headers: bearer(@read)
    assert_response :ok
    get "/api/v1/events/#{event.id}", headers: { "Authorization" => "Bearer nope" }
    assert_response :ok
  end

  test "revoked tokens, disabled apps and Wi-Fi admission tokens are refused" do
    @write.revoke!
    post "/api/v1/events", params: event_body, headers: bearer(@write), as: :json
    assert_response :unauthorized

    fresh = OauthAccessToken.issue(user: @owner, application: @client, scopes: %w[events:write])
    @client.update!(status: "disabled")
    post "/api/v1/events", params: event_body, headers: bearer(fresh), as: :json
    assert_response :unauthorized

    app2, = create_oauth_application
    wifi = OauthAccessToken.issue(user: @owner, application: app2, scopes: [ "wifi:admission", "events:write" ])
    post "/api/v1/events", params: event_body, headers: bearer(wifi), as: :json
    assert_response :unauthorized
  end

  test "new apps may request every scope by default" do
    app = OauthApplication.new(name: "x", redirect_uris: [ "https://x.example/cb" ])
    assert_equal OauthApplication::VALID_SCOPES, app.allowed_scopes
    narrowed = OauthApplication.new(allowed_scopes: %w[openid])
    assert_equal %w[openid], narrowed.allowed_scopes
  end
end
