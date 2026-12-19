require "test_helper"

# surf-mini#3 P0: the mini program resumes a pending order through
# GET /tickets/list?mine=true&status=pending, without include_refunds, and
# needs the ticket's title and payment provider even once the ticket is off
# sale — and only ever the caller's own orders.
class Api::V1::PendingOrderRecoveryTest < ActionDispatch::IntegrationTest
  test "a pending order survives its ticket going off sale and stays private to its buyer" do
    owner = create_user
    buyer = create_user
    other = create_user
    group = create_group(owner: owner)
    event = create_event(group: group, owner: owner)
    ticket = create_ticket(event: event, title: "早鸟票")
    mine = TicketItem.create!(ticket: ticket, event: event, user: buyer, status: "pending", amount: 9900, currency: "CNY",
      payment_provider: "wechat_pay", ticket_type: "event")
    TicketItem.create!(ticket: ticket, event: event, user: other, status: "pending", amount: 9900, currency: "CNY",
      payment_provider: "wechat_pay", ticket_type: "event")
    ticket.update!(status: "nosale")

    get "/api/v1/tickets/list", params: {event_id: event.id, mine: true, status: "pending"}, headers: auth_headers(buyer)
    assert_response :success
    assert_equal [mine.id], json_response.pluck("id")
    order = json_response.first
    assert_equal "早鸟票", order.dig("ticket", "title")
    assert_equal "wechat_pay", order["payment_provider"]
    assert_equal 9900, order["amount"]
    assert_equal "CNY", order["currency"]
  end
end
