require "test_helper"

# surf-mini#5: image_url plus trailing "Surf 帖子附件" Markdown images come
# back in the same order everywhere, and an edit that replaces the first
# image leaves no trace of it.
class Api::V1::TopicImagesTest < ActionDispatch::IntegrationTest
  include ContentSafetyTestGateway
  setup do
    @previous = ENV["DISCUSSION_ENABLED"]
    ENV["DISCUSSION_ENABLED"] = "true"
    @user = create_user
    @group = create_group(owner: @user, discussion_enabled: true)
    @category = create_category(group: @group)
    @event = create_event(group: @group, owner: @user)
  end

  teardown { ENV["DISCUSSION_ENABLED"] = @previous }

  def attachments(*urls) = urls.map { |u| "![Surf 帖子附件](#{u})" }.join("\n")

  def listed_images(topic_id)
    get "/api/v1/topics", params: {group_id: @group.id}
    assert_response :success
    json_response.fetch("data").find { |t| t["id"] == topic_id }.fetch("image_urls")
  end

  test "three images keep their order in lists, detail and the event discussion; replacing the first drops it" do
    a, b, c, d = %w[a b c d].map { |x| "https://assets.juluo.xyz/#{x}.jpg" }
    post "/api/v1/topics", params: {topic: {category_id: @category.id, title: "三张图", image_url: a,
      content: "正文\n\n#{attachments(b, c)}"}}, headers: auth_headers(@user), as: :json
    assert_response :created
    id = json_response["id"]
    assert_equal [a, b, c], listed_images(id)

    get "/api/v1/topics/#{id}", headers: auth_headers(@user)
    assert_equal "正文", json_response["excerpt"]
    assert_equal [a, b, c], json_response["image_urls"]

    post "/api/v1/events/#{@event.id}/discussion", params: {discussion: {content: "活动里\n\n#{attachments(c, b)}", image_url: a}},
      headers: auth_headers(@user), as: :json
    assert_response :created
    assert_equal false, json_response["sync_to_community"]
    get "/api/v1/events/#{@event.id}/discussion"
    assert_equal [a, c, b], json_response.fetch("data").first.fetch("image_urls")

    patch "/api/v1/topics/#{id}", params: {topic: {image_url: d, content: "正文\n\n#{attachments(c)}"}}, headers: auth_headers(@user), as: :json
    assert_response :success
    assert_equal [d, c], listed_images(id)
    refute_includes listed_images(id), a

    post "/api/v1/topics", params: {topic: {category_id: @category.id, title: "纯图", image_url: "", content: attachments(b, a)}},
      headers: auth_headers(@user), as: :json
    assert_response :created
    assert_equal [b, a], listed_images(json_response["id"])
    assert_equal "", json_response["excerpt"].to_s
  end
end
