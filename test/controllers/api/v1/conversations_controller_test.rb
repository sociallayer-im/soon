require "test_helper"

# Direct messages (design/DIRECT_MESSAGES.md): who may write to whom, requests,
# read state, clearing, muting, blocking, reports, limits and the switch.
class Api::V1::ConversationsControllerTest < ActionDispatch::IntegrationTest
  def setup
    ENV["MESSAGES_ENABLED"] = "true"
    @alice = person
    @bob   = person
    @group = create_group(owner: @alice)
    create_membership(user: @bob, group: @group)
    @stranger = person
  end

  def teardown
    ENV.delete("MESSAGES_ENABLED")
  end

  def person(**attrs) = create_user(created_at: 2.days.ago, **attrs)

  def send_to(sender, recipient, body = "hello")
    post "/api/v1/conversations", params: { to: recipient.name, body: body }, headers: auth_headers(sender), as: :json
  end

  def reply(sender, conversation_id, body = "reply")
    post "/api/v1/conversations/#{conversation_id}/messages", params: { body: body }, headers: auth_headers(sender), as: :json
  end

  def unread(user)
    get "/api/v1/conversations/unread_count", headers: auth_headers(user)
    response.parsed_body
  end

  def list(user, box = "inbox")
    get "/api/v1/conversations", params: { box: box }, headers: auth_headers(user)
    response.parsed_body["data"]
  end

  test "everything 404s with the switch off" do
    ENV.delete("MESSAGES_ENABLED")
    send_to(@alice, @bob)
    assert_response :not_found
    get "/api/v1/conversations/unread_count", headers: auth_headers(@alice)
    assert_response :not_found
  end

  test "members of one community talk; one conversation per pair; unread and read" do
    send_to(@alice, @bob, "hi bob")
    assert_response :created
    id = response.parsed_body["conversation_id"]

    send_to(@alice, @bob, "again")
    assert_equal id, response.parsed_body["conversation_id"]
    assert_equal 1, Conversation.count

    assert_equal({ "inbox" => 2, "requests" => 0 }, unread(@bob))
    assert_equal({ "inbox" => 0, "requests" => 0 }, unread(@alice))

    rows = list(@bob)
    assert_equal 1, rows.size
    assert_equal @alice.id, rows[0]["other_user"]["id"]
    assert_equal "again", rows[0]["last_message"]["body"]
    assert_equal 2, rows[0]["unread_count"]
    assert_nil rows[0]["other_user"]["email"], "no PII in the list"

    get "/api/v1/conversations/#{id}/messages", headers: auth_headers(@bob)
    assert_equal %w[hi\ bob again], response.parsed_body["data"].map { |m| m["body"] }

    post "/api/v1/conversations/#{id}/read", headers: auth_headers(@bob)
    assert_equal 0, unread(@bob)["inbox"]

    reply(@bob, id, "hey")
    assert_response :created
    assert_equal 1, unread(@alice)["inbox"]
  end

  test "outsiders cannot read or write someone else's conversation" do
    send_to(@alice, @bob)
    id = response.parsed_body["conversation_id"]
    get "/api/v1/conversations/#{id}/messages", headers: auth_headers(@stranger)
    assert_response :not_found
    reply(@stranger, id)
    assert_response :not_found
  end

  test "the default policy refuses strangers; following lets them in" do
    send_to(@stranger, @alice)
    assert_response :forbidden
    assert_equal "policy", response.parsed_body["code"]

    get "/api/v1/users/#{@alice.name}/dm_permission", headers: auth_headers(@stranger)
    assert_equal false, response.parsed_body["can_send"]

    Follow.create!(user: @alice, target_type: "User", target_id: @stranger.id)
    send_to(@stranger, @alice)
    assert_response :created
    assert_equal 1, list(@alice).size, "someone I follow lands in the inbox"
  end

  test "everyone policy: strangers land in requests, capped at three until accepted" do
    @alice.update!(dm_policy: "everyone")
    send_to(@stranger, @alice, "1")
    id = response.parsed_body["conversation_id"]
    reply(@stranger, id, "2")
    reply(@stranger, id, "3")
    reply(@stranger, id, "4")
    assert_response :forbidden
    assert_equal "awaiting_reply", response.parsed_body["code"]

    assert_empty list(@alice)
    assert_equal 1, list(@alice, "requests").size
    assert_equal({ "inbox" => 0, "requests" => 1 }, unread(@alice))

    post "/api/v1/conversations/#{id}/accept", headers: auth_headers(@alice)
    assert_equal 1, list(@alice).size
    assert_equal 3, unread(@alice)["inbox"]
  end

  test "replying accepts a request and lifts the cap" do
    @alice.update!(dm_policy: "everyone")
    send_to(@stranger, @alice, "1")
    id = response.parsed_body["conversation_id"]
    3.times { reply(@stranger, id) }
    reply(@alice, id, "hi")
    assert_response :created
    assert_equal "inbox", ConversationMember.find_by(conversation_id: id, user: @alice).status
    reply(@stranger, id, "thanks")
    assert_response :created
  end

  test "nobody and following policies" do
    @bob.update!(dm_policy: "nobody")
    send_to(@alice, @bob)
    assert_response :forbidden

    @bob.update!(dm_policy: "following")
    send_to(@alice, @bob)
    assert_response :forbidden, "sharing a community is not enough"
    Follow.create!(user: @bob, target_type: "User", target_id: @alice.id)
    send_to(@alice, @bob)
    assert_response :created

    @bob.update!(dm_policy: "nobody")
    reply(@alice, response.parsed_body["conversation_id"], "an existing conversation continues")
    assert_response :created
  end

  test "a block either way stops sending and hides the request" do
    send_to(@alice, @bob)
    id = response.parsed_body["conversation_id"]
    Block.create!(user: @bob, target_user: @alice)
    reply(@alice, id)
    assert_response :forbidden
    assert_equal "unavailable", response.parsed_body["code"]
    reply(@bob, id)
    assert_response :forbidden

    get "/api/v1/conversations/#{id}", headers: auth_headers(@bob)
    assert_equal true, response.parsed_body["blocked"]
    assert_equal false, response.parsed_body["can_send"]
  end

  test "clearing hides history for me only, and a new message brings it back" do
    send_to(@alice, @bob, "old")
    id = response.parsed_body["conversation_id"]
    delete "/api/v1/conversations/#{id}", headers: auth_headers(@bob)
    assert_response :no_content
    assert_empty list(@bob)
    assert_equal 1, list(@alice).size

    travel 1.second do
      send_to(@alice, @bob, "new")
      get "/api/v1/conversations/#{id}/messages", headers: auth_headers(@bob)
      assert_equal [ "new" ], response.parsed_body["data"].map { |m| m["body"] }
      get "/api/v1/conversations/#{id}/messages", headers: auth_headers(@alice)
      assert_equal %w[old new], response.parsed_body["data"].map { |m| m["body"] }
    end
  end

  test "muted conversations stay out of the badge" do
    send_to(@alice, @bob)
    id = response.parsed_body["conversation_id"]
    post "/api/v1/conversations/#{id}/mute", headers: auth_headers(@bob)
    assert_equal 0, unread(@bob)["inbox"]
    assert_equal 1, list(@bob)[0]["unread_count"]
    post "/api/v1/conversations/#{id}/unmute", headers: auth_headers(@bob)
    assert_equal 1, unread(@bob)["inbox"]
  end

  test "paging back and polling forward" do
    send_to(@alice, @bob, "m0")
    id = response.parsed_body["conversation_id"]
    conversation = Conversation.find(id)
    base = 1.hour.ago
    35.times { |i| conversation.messages.create!(sender: @alice, body: "x#{i}", created_at: base + i.seconds) }
    conversation.update!(last_message_at: Time.current)

    get "/api/v1/conversations/#{id}/messages", headers: auth_headers(@bob)
    page = response.parsed_body
    assert_equal 30, page["data"].size
    assert page["has_more"]
    get "/api/v1/conversations/#{id}/messages", params: { before: page["data"][0]["id"] }, headers: auth_headers(@bob)
    assert_equal 6, response.parsed_body["data"].size
    assert_not response.parsed_body["has_more"]

    last_id = page["data"][-1]["id"]
    reply(@alice, id, "newest")
    get "/api/v1/conversations/#{id}/messages", params: { after: last_id }, headers: auth_headers(@bob)
    assert_equal [ "newest" ], response.parsed_body["data"].map { |m| m["body"] }
  end

  test "new accounts and accounts without email or phone can only reply" do
    fresh = create_user
    create_membership(user: fresh, group: @group)
    send_to(fresh, @alice)
    assert_response :forbidden
    assert_equal "new_account", response.parsed_body["code"]

    send_to(@alice, fresh)
    reply(fresh, response.parsed_body["conversation_id"])
    assert_response :created
  end

  test "rate limits" do
    stub_const(DirectMessaging, :NEW_CONVERSATIONS_PER_DAY, 1) do
      send_to(@alice, @bob)
      other = person
      create_membership(user: other, group: @group)
      send_to(@alice, other)
      assert_response :too_many_requests
    end
  end

  test "reports, and admins read only reported messages" do
    send_to(@alice, @bob, "spam")
    message_id = response.parsed_body["message"]["id"]
    admin = person(admin: true)

    get "/api/v1/messages/#{message_id}/context", headers: auth_headers(admin)
    assert_response :not_found, "nobody reported it"

    post "/api/v1/messages/#{message_id}/report", params: { reason: "spam" }, headers: auth_headers(@alice), as: :json
    assert_response :unprocessable_entity, "not your own message"
    post "/api/v1/messages/#{message_id}/report", params: { reason: "spam" }, headers: auth_headers(@stranger), as: :json
    assert_response :not_found
    post "/api/v1/messages/#{message_id}/report", params: { reason: "spam" }, headers: auth_headers(@bob), as: :json
    assert_response :created

    get "/api/v1/messages/#{message_id}/context", headers: auth_headers(@bob)
    assert_response :forbidden
    get "/api/v1/messages/#{message_id}/context", headers: auth_headers(admin)
    assert_response :success
    assert_equal "spam", response.parsed_body["message"]["body"]
  end

  test "an OAuth token is refused" do
    client, = create_oauth_application
    token = OauthAccessToken.issue(user: @alice, application: client, scopes: %w[openid profile])
    get "/api/v1/conversations", headers: { "Authorization" => "Bearer #{token.plaintext_token}" }
    assert_response :unauthorized
  end

  test "settings are saved through the profile update" do
    patch "/api/v1/users/#{@alice.id}", params: { user: { dm_policy: "following", dm_email: false } },
                                        headers: auth_headers(@alice), as: :json
    assert_response :success
    assert_equal "following", @alice.reload.dm_policy
    assert_equal false, @alice.dm_email
    patch "/api/v1/users/#{@alice.id}", params: { user: { dm_policy: "bogus" } }, headers: auth_headers(@alice), as: :json
    assert_response :unprocessable_entity
  end

  test "deleting an account keeps what they sent for the other side" do
    send_to(@alice, @bob, "keep me")
    id = response.parsed_body["conversation_id"]
    @alice.destroy!
    get "/api/v1/conversations/#{id}/messages", headers: auth_headers(@bob)
    assert_equal [ "keep me" ], response.parsed_body["data"].map { |m| m["body"] }
    reply(@bob, id)
    assert_response :forbidden
  end

  private

  def stub_const(klass, name, value)
    old = klass.const_get(name)
    klass.send(:remove_const, name)
    klass.const_set(name, value)
    yield
  ensure
    klass.send(:remove_const, name)
    klass.const_set(name, old)
  end
end
