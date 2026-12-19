require "test_helper"

class GroupEventsCountTest < ActiveSupport::TestCase
  test "events_count follows the events an anonymous visitor can list" do
    owner = create_user
    group = create_group(owner: owner)
    other = create_group(owner: owner)

    event = create_event(group: group, owner: owner)
    closed = create_event(group: group, owner: owner, status: "closed")
    create_event(group: group, owner: owner, visibility: "unlisted")
    create_event(group: group, owner: owner, status: "draft")
    assert_equal 2, group.reload.events_count
    assert_equal Event.visible_to(nil).where(group_id: group.id).count, group.events_count

    event.update!(status: "cancelled")
    assert_equal 1, group.reload.events_count

    closed.update!(group: other)
    assert_equal 0, group.reload.events_count
    assert_equal 1, other.reload.events_count

    closed.update!(visibility: "unlisted")
    assert_equal 0, other.reload.events_count

    closed.update!(visibility: "normal")
    closed.destroy!
    assert_equal 0, other.reload.events_count
  end
end
