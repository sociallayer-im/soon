require "test_helper"

class Api::V1::RegistrationEntryPointsTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_user
    @user = create_user
    @group = create_group(owner: @owner)
    @event = create_event(group: @group, owner: @owner, status: "published")
    @base = "/api/v1/events/#{@event.id}/participants"
  end

  test "legacy patch cancellation closes pending orders and returns inventory once" do
    p = create_participant(event: @event, user: @user, status: "awaiting_payment")
    ticket = create_ticket(event: @event, quantity: 0)
    item = TicketItem.create!(ticket: ticket, event: @event, user: @user, participant: p,
      status: "pending", amount: 100, ticket_type: "event", inventory_reserved: true)
    2.times do
      patch "#{@base}/#{p.id}", params: {participant: {status: "cancelled"}}, headers: auth_headers(@user)
      assert_response :success
    end
    assert_equal "cancelled", item.reload.status
    assert_equal 1, ticket.reload.quantity
    assert_equal "cancelled", p.reload.status
  end

  test "patch withdrawal refuses to release a remotely payable order when status is unknown" do
    p = create_participant(event: @event, user: @user, status: "awaiting_payment")
    ticket = create_ticket(event: @event, quantity: 0)
    item = TicketItem.create!(ticket: ticket, event: @event, user: @user, participant: p,
      status: "pending", amount: 100, ticket_type: "event", inventory_reserved: true,
      payment_provider: "wechat", provider_ref: "attempted")
    patch "#{@base}/#{p.id}", params: {participant: {status: "cancelled"}}, headers: auth_headers(@user)
    assert_response :unprocessable_entity
    assert_equal "awaiting_payment", p.reload.status
    assert_equal "pending", item.reload.status
    assert_equal 0, ticket.reload.quantity
  end

end
