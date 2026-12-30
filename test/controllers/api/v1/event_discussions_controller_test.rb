require "test_helper"

class Api::V1::EventDiscussionsControllerTest < ActionDispatch::IntegrationTest
  include ContentSafetyTestGateway
  setup do
    @previous_gate = ENV["DISCUSSION_ENABLED"]
    ENV["DISCUSSION_ENABLED"] = "true"
    @owner = create_user
    @group = create_group(owner: @owner, discussion_enabled: true)
    @category = create_category(group: @group)
    @event = create_event(group: @group, owner: @owner, status: "published")
  end

  teardown { ENV["DISCUSSION_ENABLED"] = @previous_gate }

  test "newest discussion sorting precedes pagination and preserves default activity order" do
    older = create_topic(category: @category, user: @owner, event_id: @event.id, created_at: 2.days.ago)
    newer = create_topic(category: @category, user: @owner, event_id: @event.id, created_at: 1.day.ago)
    older.update_columns(last_active_mark: Time.current.to_i)
    newer.update_columns(last_active_mark: 1)
    get "/api/v1/events/#{@event.id}/discussion", params: {sort: "newest", limit: 1}
    assert_response :success
    assert_equal [newer.id], json_response["data"].pluck("id")
    get "/api/v1/events/#{@event.id}/discussion", params: {sort: "newest", limit: 1, page: 2}
    assert_response :success
    assert_equal [older.id], json_response["data"].pluck("id")
    get "/api/v1/events/#{@event.id}/discussion", params: {limit: 1}
    assert_equal [older.id], json_response["data"].pluck("id")
  end

  test "newest cursor excludes newly inserted discussions from subsequent pages" do
    older = create_topic(category: @category, user: @owner, event_id: @event.id, created_at: 2.days.ago)
    newer = create_topic(category: @category, user: @owner, event_id: @event.id, created_at: 1.day.ago)
    get "/api/v1/events/#{@event.id}/discussion", params: {sort: "newest", limit: 1, cursor: "start"}
    assert_response :success
    assert_equal newer.id, json_response["data"].first["id"]
    cursor = json_response["meta"]["next_cursor"]
    create_topic(category: @category, user: @owner, event_id: @event.id)
    get "/api/v1/events/#{@event.id}/discussion", params: {sort: "newest", limit: 1, cursor: cursor}
    assert_response :success
    assert_equal older.id, json_response["data"].first["id"]
    assert_nil json_response["meta"]["next_cursor"]
  end

  test "linked post can be edited and deleted by its author while strangers are denied" do
    post "/api/v1/events/#{@event.id}/discussion",params:{discussion:{content:"原内容",title:"原标题",sync_to_community:true}},headers:auth_headers(@owner),as: :json
    assert_response :created
    id=json_response["id"]
    stranger=create_user
    patch "/api/v1/topics/#{id}",params:{topic:{title:"不允许"}},headers:auth_headers(stranger),as: :json
    assert_response :forbidden
    delete "/api/v1/topics/#{id}",headers:auth_headers(stranger)
    assert_response :forbidden
    patch "/api/v1/topics/#{id}",params:{topic:{title:"新标题",content:"新内容",image_url:""}},headers:auth_headers(@owner),as: :json
    assert_response :success
    assert_equal @event.id,json_response["event_id"]
    assert_equal "新内容",json_response["content"]
    delete "/api/v1/topics/#{id}",headers:auth_headers(@owner)
    assert_response :success
    get "/api/v1/events/#{@event.id}/discussion",headers:auth_headers(@owner)
    assert_response :success
    assert_not_includes json_response["data"].map { |topic| topic["id"] },id
  end

  test "associated posts share a topic and local discussions stay out of community" do
    post "/api/v1/events/#{@event.id}/discussion", params: {discussion: {content: "活动后的分享", sync_to_community: true}}, headers: auth_headers(@owner), as: :json
    assert_response :created
    shared = json_response["id"]
    assert_equal @event.id, json_response["event_id"]
    get "/api/v1/events/#{@event.id}/discussion"
    assert_response :success
    assert_includes json_response["data"].map { |t| t["id"] }, shared
    post "/api/v1/events/#{@event.id}/discussion", params: {discussion: {content: "仅活动内讨论", sync_to_community: false}}, headers: auth_headers(@owner), as: :json
    assert_response :created
    local = json_response["id"]
    get "/api/v1/topics", params: {group_id: @group.id}
    assert_includes json_response["data"].map { |t| t["id"] }, shared
    refute_includes json_response["data"].map { |t| t["id"] }, local
  end

  test "disabled group and posting permissions cannot be bypassed by association" do
    @group.update!(can_post_topic: "manager")
    post "/api/v1/events/#{@event.id}/discussion", params: {discussion: {content: "拒绝发布"}}, headers: auth_headers(create_user), as: :json
    assert_response :unprocessable_entity
    assert_equal 0, Topic.where(event_id: @event.id).count
    @group.update!(discussion_enabled: false)
    get "/api/v1/events/#{@event.id}/discussion"
    assert_response :not_found
  end

  # surf-mini#4: open-and-empty, closed, missing and private are four answers.
  test "an open empty discussion, a closed one, a missing event and a private event answer differently" do
    get "/api/v1/events/#{@event.id}/discussion", params: {sort: "newest", cursor: "start"}
    assert_response :success
    assert_empty json_response.fetch("data")

    get "/api/v1/events/#{@event.id}"
    assert_equal true, json_response["discussion_enabled"]

    @group.update!(discussion_enabled: false)
    get "/api/v1/events/#{@event.id}/discussion"
    assert_response :not_found
    assert_equal "EVENT_DISCUSSION_DISABLED", json_response["code"]
    assert_equal false, json_response["discussion_enabled"]
    post "/api/v1/events/#{@event.id}/discussion", params: {discussion: {content: "关闭后"}}, headers: auth_headers(@owner), as: :json
    assert_equal "EVENT_DISCUSSION_DISABLED", json_response["code"]
    get "/api/v1/events/#{@event.id}"
    assert_equal false, json_response["discussion_enabled"]

    @group.update!(discussion_enabled: true)
    ENV["DISCUSSION_ENABLED"] = "false"
    get "/api/v1/events/#{@event.id}/discussion"
    assert_equal "EVENT_DISCUSSION_DISABLED", json_response["code"]
    ENV["DISCUSSION_ENABLED"] = "true"

    get "/api/v1/events/nope404/discussion"
    assert_response :not_found
    assert_nil json_response["code"]

    draft = create_event(group: @group, owner: @owner, status: "draft")
    @group.update!(discussion_enabled: false)
    get "/api/v1/events/#{draft.id}/discussion"
    refute_equal "EVENT_DISCUSSION_DISABLED", json_response["code"]
  end

  test "explicit title survives identical text and clearing it regenerates clean summaries" do
    post "/api/v1/events/#{@event.id}/discussion", params: { discussion: {
      content: "一样", title: "一样", title_explicit: true, sync_to_community: true
    } }, headers: auth_headers(@owner), as: :json
    assert_response :created
    assert_equal true, json_response["title_explicit"]
    id = json_response.fetch("id")
    patch "/api/v1/topics/#{id}", params: { topic: {
      content: "![Surf 帖子附件](https://example.org/p.jpg)", title: ""
    } }, headers: auth_headers(@owner), as: :json
    assert_response :success
    assert_equal false, json_response["title_explicit"]
    assert_equal "图片分享", json_response["title"]
    get "/api/v1/topics", params: { group_id: @group.id }
    assert_equal false, json_response["data"].first["title_explicit"]
  end

  test "visibility changes filter both public lists before pagination and preserve direct access" do
    plain = create_topic(category: @category, user: @owner)
    linked = create_topic(category: @category, user: @owner, event: @event, sync_to_community: true)
    @event.update!(visibility: "unlisted")
    ["/api/v1/users/#{@owner.id}/topics", "/api/v1/topics?group_id=#{@group.id}"].each do |path|
      get path, params: { limit: 1 }
      assert_response :success
      assert_equal [plain.id], json_response.fetch("data").pluck("id")
      assert_nil json_response.dig("meta", "next_page")
    end
    get "/api/v1/topics/#{linked.id}"
    assert_response :success
    @event.update!(visibility: "normal", start_time: 2.days.ago, end_time: 1.day.ago)
    get "/api/v1/users/#{@owner.id}/topics"
    assert_includes json_response["data"].pluck("id"), linked.id
  end

  test "reply totals are private to each viewer on lists and detail" do
    topic = create_topic(category: @category, user: @owner, event: @event)
    author = create_user
    hidden = create_reply(topic: topic, user: author)
    hidden.flag!(by: @owner)
    outsider = create_user
    [[author, 1], [@owner, 1], [outsider, 0]].each do |viewer, expected|
      get "/api/v1/events/#{@event.id}/discussion", headers: auth_headers(viewer)
      assert_response :success
      assert_equal expected, json_response["data"].first["replies_count"]
      get "/api/v1/topics/#{topic.id}", headers: auth_headers(viewer)
      assert_equal expected, json_response["replies_count"]
    end
    create_reply(topic: topic, user: outsider)
    assert_equal 2, Topic.with_reply_totals(author).find(topic.id)[:viewer_reply_total]
    assert_equal 1, Topic.with_reply_totals(outsider).find(topic.id)[:viewer_reply_total]
    hidden.unflag!
    assert_equal 2, Topic.with_reply_totals(outsider).find(topic.id)[:viewer_reply_total]
    hidden.soft_delete!(by: author)
    assert_equal 1, Topic.with_reply_totals(@owner).find(topic.id)[:viewer_reply_total]
  end

  test "unanswered collection uses the same visibility as the group list" do
    topic = create_topic(category: @category, user: @owner)
    author = create_user
    create_reply(topic: topic, user: author).flag!(by: @owner)
    [author, @owner, create_user].each_with_index do |viewer, index|
      get "/api/v1/topics", params: { group_id: @group.id, collection: "unanswered" }, headers: auth_headers(viewer)
      assert_response :success
      assert_equal(index == 2 ? [topic.id] : [], json_response["data"].pluck("id"))
    end
  end

  test "plain posts and quick discussions without titles are marked generated" do
    post "/api/v1/topics", params: { topic: { category_id: @category.id, content: "短评" } },
      headers: auth_headers(@owner), as: :json
    assert_response :created
    assert_equal false, json_response["title_explicit"]
    post "/api/v1/events/#{@event.id}/discussion", params: { discussion: { content: "活动短评" } },
      headers: auth_headers(@owner), as: :json
    assert_response :created
    assert_equal false, json_response["title_explicit"]
  end
end
