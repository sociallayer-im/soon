require "test_helper"
class Api::V1::EventTeamAgendaTest < ActionDispatch::IntegrationTest
  setup do
    @owner=create_user
    @guest=create_user
    @group=create_group(owner:@owner)
    @event=create_event(group:@group,owner:@owner,status:"published",visibility:"normal",start_time:1.day.from_now,end_time:1.day.from_now+2.hours,notes:"嘉宾集合说明")
  end

  test "all linked guest roles count but plain names and group membership do not" do
    %w[co_host speaker judge custom_host].each do |kind|
      role=EventRole.create!(event:@event,item_type:"User",item_id:@guest.id,role:kind,display_name:"嘉宾")
      get "/api/v1/events/#{@event.id}",headers:auth_headers(@guest)
      assert_equal true,json_response["is_event_team"],kind
      role.destroy!
    end
    EventRole.create!(event:@event,item_type:"User",role:"speaker",display_name:@guest.nickname || @guest.name)
    create_membership(user:@guest,group:@group)
    get "/api/v1/events/#{@event.id}",headers:auth_headers(@guest)
    assert_equal false,json_response["is_event_team"]
  end

end
