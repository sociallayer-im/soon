require "test_helper"

class Api::V1::FloorPlansControllerTest < ActionDispatch::IntegrationTest
  PLAN = {
    width: 1280, height: 896, art: "M0 0L10 0L10 10Z",
    texts: [ { text: "大舞台", x: 990, y: 640, size: 16.5, rotate: 15, length: 40, cjk: true } ],
    quads: [ [ [ 1, 1 ], [ 5, 1 ], [ 5, 5 ], [ 1, 5 ] ] ],
    circles: [ { cx: 632.5, cy: 560.5, r: 41.5, dashed: true } ],
    zones: [ { id: "A", name: "A 大舞台", points: [ [ 1005, 359 ], [ 1224, 420 ], [ 1224, 827 ], [ 879, 827 ] ] } ],
  }.freeze

  setup do
    @owner = create_user
    @group = create_group(owner: @owner)
  end

  test "a manager saves a plan; anyone reads it with the group's venues" do
    stage = create_venue(group: @group, owner: @owner, floor_plan_zone: "A")
    lounge = create_venue(group: @group, owner: @owner, floor_plan_zone: "M", bookable: false)
    create_venue(group: @group, owner: @owner, archived: true)

    put "/api/v1/groups/#{@group.id}/floor_plan", params: { floor_plan: PLAN }, as: :json, headers: auth_headers(@owner)
    assert_response :success
    assert_equal "A", json_response.dig("floor_plan", "zones", 0, "id")

    get "/api/v1/groups/#{@group.name}/floor_plan"
    assert_response :success
    assert_equal 1280, json_response.dig("floor_plan", "width")
    assert_equal "大舞台", json_response.dig("floor_plan", "texts", 0, "text")
    venues = json_response["venues"].index_by { _1["id"] }
    assert_equal [ stage.id, lounge.id ].sort, venues.keys.sort
    assert_equal false, venues[lounge.id]["bookable"]
    assert_equal "A", venues[stage.id]["floor_plan_zone"]

    get "/api/v1/groups/#{@group.id}"
    assert_equal true, json_response["has_floor_plan"]
  end

  test "unknown keys are dropped and markup is refused" do
    put "/api/v1/groups/#{@group.id}/floor_plan",
        params: { floor_plan: PLAN.merge(extra: "<script>", texts: [ { text: "x", x: 1, y: 2, size: 3, onclick: "alert(1)" } ]) },
        as: :json, headers: auth_headers(@owner)
    assert_response :success
    assert_nil @group.reload.floor_plan["extra"]
    assert_equal %w[outline cjk rotate size text x y].sort, @group.floor_plan["texts"][0].keys.sort

    put "/api/v1/groups/#{@group.id}/floor_plan", params: { floor_plan: PLAN.merge(art: "M0 0<script>") },
        as: :json, headers: auth_headers(@owner)
    assert_response :unprocessable_entity
    assert_equal "art must be path data", json_response["error"]

    put "/api/v1/groups/#{@group.id}/floor_plan",
        params: { floor_plan: PLAN.merge(zones: PLAN[:zones] * 2) }, as: :json, headers: auth_headers(@owner)
    assert_equal "zone ids must be unique", json_response["error"]
  end

  test "only managers write or remove it" do
    member = create_user
    create_membership(user: member, group: @group)
    put "/api/v1/groups/#{@group.id}/floor_plan", params: { floor_plan: PLAN }, as: :json, headers: auth_headers(member)
    assert_response :forbidden

    @group.update!(floor_plan: FloorPlan.normalize(PLAN))
    delete "/api/v1/groups/#{@group.id}/floor_plan", headers: auth_headers(member)
    assert_response :forbidden
    delete "/api/v1/groups/#{@group.id}/floor_plan", headers: auth_headers(@owner)
    assert_response :no_content
    assert_nil @group.reload.floor_plan
    assert_nil @group.floor_plan_svg
  end

  test "the static layer is a cached SVG; compact reads leave it out" do
    @group.update!(floor_plan: FloorPlan.normalize(PLAN.merge(texts: [ { text: "<b>&", x: 1, y: 2, size: 3, rotate: 15 } ])))

    get "/api/v1/groups/#{@group.id}/floor_plan", params: { compact: 1 }
    assert_response :success
    plan = json_response["floor_plan"]
    assert_equal %w[height version width zones], plan.keys.sort
    art_path = json_response["art_path"]
    assert_match %r{\A/api/v1/groups/#{@group.id}/floor_plan/art\?v=\h{16}\z}, art_path

    get art_path
    assert_response :success
    assert_equal "image/svg+xml", response.media_type
    assert_equal "max-age=#{1.year.to_i}, public, immutable", response.headers["Cache-Control"]
    assert_includes response.body, %(<path d="M0 0L10 0L10 10Z")
    assert_includes response.body, "&lt;b&gt;&amp;</text>"
    assert_includes response.body, %(transform="rotate(15 1 2)")
    assert_not_includes response.body, "<b>"

    get "/api/v1/groups/#{@group.id}/floor_plan/art", params: { v: "old" }
    assert_equal "max-age=60, public", response.headers["Cache-Control"]

    # A plan saved before the column existed is drawn on first read.
    @group.update_column(:floor_plan_svg, nil)
    get "/api/v1/groups/#{@group.id}/floor_plan"
    assert_equal art_path, json_response["art_path"]
    assert_equal "M0 0L10 0L10 10Z", json_response.dig("floor_plan", "art")
    assert @group.reload.floor_plan_svg.present?

    put "/api/v1/groups/#{@group.id}/floor_plan", params: { floor_plan: PLAN }, as: :json, headers: auth_headers(@owner)
    assert_not_equal art_path, json_response["art_path"]
  end

  test "venues take bookable and floor_plan_zone" do
    venue = create_venue(group: @group, owner: @owner)
    patch "/api/v1/venues/#{venue.id}", params: { venue: { bookable: false, floor_plan_zone: "E" } }, headers: auth_headers(@owner)
    assert_response :success
    assert_equal [ false, "E" ], [ json_response["bookable"], json_response["floor_plan_zone"] ]

    patch "/api/v1/venues/#{venue.id}", params: { venue: { floor_plan_zone: "bad zone!" } }, headers: auth_headers(@owner)
    assert_response :unprocessable_entity
  end
end
