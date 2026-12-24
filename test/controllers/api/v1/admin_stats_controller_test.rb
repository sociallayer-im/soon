require "test_helper"

class Api::V1::AdminStatsControllerTest < ActionDispatch::IntegrationTest
  PATH = "/api/v1/admin/stats/weekly"

  test "requires a platform administrator even for group owners" do
    get PATH
    assert_response :unauthorized

    owner = create_user
    create_group(owner: owner)
    [ owner, create_user ].each do |user|
      get PATH, headers: auth_headers(user)
      assert_response :forbidden
      assert_not json_response.key?("days")
    end
  end

  test "legacy admin gets seven empty days when no rows were created in the window" do
    travel_to Time.iso8601("2027-01-01T00:05:00+08:00") do
      admin = create_user(permissions: [ "admin" ], created_at: 10.days.ago)
      get PATH, headers: auth_headers(admin)
      assert_response :success
      assert_equal 7, json_response.fetch("days").length
      json_response.fetch("days").each do |day|
        assert_equal [ 0, 0, 0 ], day.values_at("users", "events", "registrations")
      end
    end
  end

  test "counts creations once across Shanghai midnight and year end without exposing identities" do
    travel_to Time.iso8601("2027-01-01T00:05:00+08:00") do
      first = Time.iso8601("2026-12-26T00:00:00+08:00")
      midnight = Time.iso8601("2027-01-01T00:00:00+08:00")
      admin = create_user(admin: true, created_at: first - 1.second)
      author = create_user(created_at: first)
      reader = create_user(created_at: midnight - 1.second)
      create_user(created_at: midnight)
      create_user(created_at: Time.current)
      group = create_group(owner: author)
      a = create_event(group: group, owner: author, status: "draft", created_at: first)
      a.update!(status: "published")
      b = create_event(group: group, owner: author, status: "pending", created_at: midnight)
      create_event(group: group, owner: author, status: "draft", created_at: midnight)
      create_participant(event: a, user: reader, created_at: midnight - 1.second).update!(status: "cancelled")
      create_participant(event: b, user: reader, status: "pending", created_at: midnight)

      get PATH, headers: auth_headers(admin)
      assert_response :success
      assert_includes response.headers["Cache-Control"], "no-store"
      assert_equal %w[as_of days], json_response.keys.sort
      assert_equal Time.current, Time.iso8601(json_response.fetch("as_of"))
      days = json_response.fetch("days")
      assert_equal 7, days.length
      counts = [ [ 1, 1, 0 ], [ 0, 0, 0 ], [ 0, 0, 0 ], [ 0, 0, 0 ], [ 0, 0, 0 ], [ 1, 0, 1 ], [ 1, 2, 1 ] ]
      days.each_with_index do |row, i|
        assert_equal %w[date events registrations users], row.keys.sort
        assert_equal (first.to_date + i).iso8601, row.fetch("date")
        assert_equal counts[i], row.values_at("users", "events", "registrations")
      end
    end
  end
end
