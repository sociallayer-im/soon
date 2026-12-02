require "test_helper"

class Api::V1::EventActivitiesTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_user
    @group = create_group(owner: @owner)
    @event = create_event(group: @group, owner: @owner, status: "published")
    @history = EventActivity.where(event_id: @event.id)
    @path = "/api/v1/events/#{@event.id}"
  end

  test "direct registration and editing have a history without tickets" do
    user = create_user
    patch @path, params: { event: { max_participant: 8 } }, headers: auth_headers(@owner)
    assert_response :success
    edit = @history.where(action: "events.update").last
    assert_equal [@owner.id, @owner.name, 8], [edit.actor_id, edit.actor_name, edit.after_values["max_participant"]]
    post "#{@path}/participants", headers: auth_headers(user)
    assert_response :success
    registration = @history.where(category: "registration").last
    assert_equal user.id, registration.actor_id
    assert_equal user.id, registration.after_values["user_id"]

    get "#{@path}/activities", headers: auth_headers(user)
    assert_response :forbidden
    get "#{@path}/activities", params: { category: "registration" }, headers: auth_headers(@owner)
    assert_response :success
    assert_equal [registration.id], json_response.fetch("data").pluck("id")
  end

  test "deleting last payment method via SQL and checking out points to the exact free version" do
    ticket = create_ticket(event: @event)
    method = create_payment_method(item: ticket)
    initial_version = ticket.reload.pricing_version
    PaymentMethod.where(id: method.id).delete_all
    change = @history.find_by!(action: "payment_methods.delete")
    version = change.after_values.fetch("pricing_version")
    assert_not_equal initial_version, version
    EventActivity.connection.execute("SET CONSTRAINTS event_history_free_price IMMEDIATE")
    free = @history.find_by!(action: "pricing.became_free")
    assert_equal({ "pricing_mode" => "free", "pricing_version" => version }, free.after_values)
    assert_equal method.price, change.before_values.fetch("price")
    buyer = create_user
    post "#{@path}/tickets/#{ticket.id}/rsvp", headers: auth_headers(buyer)
    assert_response :success
    order = TicketItem.find(json_response.fetch("ticket_item").fetch("id"))
    assert_equal [version, "no_payment_method"], [order.pricing_version, order.pricing_reason]
    assert_equal buyer.id, @history.find_by!(action: "ticket_items.insert", order_id: order.id).actor_id
  end

  test "replacing a payment method in one save never records a switch to free" do
    ticket = create_ticket(event: @event)
    method = create_payment_method(item: ticket)
    ticket.update!(payment_methods_attributes: [
      { id: method.id, _destroy: true },
      { chain: "stripe", kind: "fiat", price: 2000, stripe_setting_id: method.stripe_setting_id }
    ])
    EventActivity.connection.execute("SET CONSTRAINTS event_history_free_price IMMEDIATE")

    assert_equal [2000], ticket.payment_methods.reload.pluck(:price)
    assert @history.exists?(action: "payment_methods.delete", ticket_id: ticket.id)
    assert_not @history.exists?(action: "pricing.became_free", ticket_id: ticket.id)
  end

  test "role, coupon and form changes are attributed without exposing private values" do
    editor = create_user
    form = Form.create!(title: "Registration", slug: "audit-registration", created_by_id: @owner.id)
    @event.update!(form: form)
    EventActivity.with_actor(source: "api", actor: @owner) do
      role = create_event_role(event: @event, item: editor, role: "co_host")
      role.update!(role: "speaker")
      role.destroy!
      coupon = @event.coupons.create!(selector_type: "code", discount_type: "ratio", discount: 500, code: "secret-discount")
      coupon.update!(removed: true)
      field = form.form_fields.create!(label: "Private question", field_type: "text")
      field.update!(required: true)
      field.destroy!
    end
    entries = @history.where(actor_id: @owner.id)
    assert_equal %w[event_roles.delete event_roles.insert event_roles.update], entries.where(action: %w[event_roles.insert event_roles.update event_roles.delete]).pluck(:action).sort
    assert_equal true, entries.find_by!(action: "coupons.update").after_values["removed"]
    assert_not_includes entries.find_by!(action: "coupons.insert").to_json, "secret-discount"
    assert_equal true, entries.find_by!(action: "form_fields.update").after_values["required"]
    assert_equal true, entries.find_by!(action: "form_fields.delete").before_values["label_present"]
    assert_not_includes entries.find_by!(action: "form_fields.insert").to_json, "Private question"
  end

  test "event creation and deletion record presence of sensitive fields without their values" do
    event = create_event(group: @group, owner: @owner, notes: "restricted-note", image_note: "https://example.test/secret", meeting_url: "https://example.test/meeting")
    event.destroy!
    records = EventActivity.where(event_id: event.id)
    values = %w[notes_present image_note_present meeting_url_present]
    [records.find_by!(action: "events.insert").after_values, records.find_by!(action: "events.delete").before_values].each do |payload|
      assert_equal [true, true, true], payload.values_at(*values)
      assert_not_includes payload.to_json, "example.test"
      assert_not_includes payload.to_json, "restricted-note"
    end
  end

  test "deleting an unsold ticket does not record it becoming free" do
    ticket = create_ticket(event: @event)
    method = create_payment_method(item: ticket)

    delete "#{@path}/tickets/#{ticket.id}", headers: auth_headers(@owner)

    assert_response :no_content
    assert_not PaymentMethod.exists?(method.id)
    assert @history.exists?(action: "tickets.delete", ticket_id: ticket.id)
    assert_not @history.exists?(action: "payment_methods.delete", ticket_id: ticket.id)
  end

  test "restricted event fields and receiving addresses leave redacted change markers" do
    ticket = create_ticket(event: @event)
    method = create_payment_method(item: ticket)
    @event.update!(notes: "attendee-only", meeting_url: "https://example.test/private")
    method.update_column(:receiver_address, "new-receiver")

    event_change = @history.find_by!(action: "events.update")
    assert_equal({ "notes_changed" => true, "meeting_url_changed" => true }, event_change.after_values)
    price_change = @history.find_by!(action: "payment_methods.update")
    assert price_change.after_values.fetch("receiver_address_changed")
    assert_not_includes price_change.to_json, "new-receiver"
  end

  test "deleting an event preserves history for its group manager" do
    @event.destroy!
    get "#{@path}/activities", headers: auth_headers(@owner)
    assert_response :success
    assert_includes json_response.fetch("data").pluck("action"), "events.delete"
    get "#{@path}/activities", headers: auth_headers(create_user)
    assert_response :forbidden
  end

  test "deleted event directory is group scoped and requires current management access" do
    manager = create_user
    membership = create_membership(group: @group, user: manager, role: "manager")
    other_owner = create_user
    other_group = create_group(owner: other_owner)
    other_event = create_event(group: other_group, owner: other_owner)
    other_event.destroy!
    create_event(group: @group, owner: @owner)
    title = @event.title
    @event.destroy!
    path = "/api/v1/groups/#{@group.id}/deleted_event_history"
    headers = auth_headers(manager)

    get path, headers: headers
    assert_response :ok
    assert_equal [[@event.id, title]], json_response.fetch("data").map { |row| row.values_at("event_id", "title") }
    assert_includes response.headers.fetch("Cache-Control"), "no-store"
    get path, params: { event: other_event.id }, headers: headers
    assert_response :ok
    assert_empty json_response.fetch("data")

    membership.update!(role: "member")
    get path, headers: headers
    assert_response :forbidden
    get "#{@path}/activities", headers: headers
    assert_response :forbidden
  end

  test "key rotation records both versions without credential material" do
    ticket = create_ticket(event: @event)
    setting = create_payment_method(item: ticket).stripe_setting
    old_version = setting.credential_version
    replacement = "sk_test_#{SecureRandom.hex(16)}"
    EventActivity.with_actor(source: "api", actor: @owner) { setting.update_column(:secret_key, replacement) }
    entry = @history.find_by!(action: "stripe_settings.update")
    assert_equal @owner.id, entry.actor_id
    assert_equal old_version, entry.before_values.fetch("credential_version")
    assert_equal setting.reload.credential_version, entry.after_values.fetch("credential_version")
    assert_not_equal old_version, setting.credential_version
    assert entry.after_values.fetch("secret_key_changed")
    assert_not_includes entry.to_json, replacement
  end

  test "speaker with event edit access cannot read payment or pricing records" do
    editor = create_user
    create_event_role(event: @event, item: editor, role: "speaker")
    create_payment_method(item: create_ticket(event: @event))
    get "#{@path}/activities", headers: auth_headers(editor)
    assert_response :success
    assert_equal ["event"], json_response.fetch("data").pluck("category").uniq
    get "#{@path}/activities", params: { category: "pricing" }, headers: auth_headers(editor)
    assert_empty json_response.fetch("data")
  end

  test "event detail and history enforce the same permissions for each viewer" do
    manager = create_user
    create_membership(group: @group, user: manager, role: "manager")
    editor = create_user
    create_event_role(event: @event, item: editor, role: "co_host")
    member = create_user
    create_membership(group: @group, user: member, role: "member")
    create_payment_method(item: create_ticket(event: @event))

    full_access = %w[event registration ticket pricing order payment]
    {
      @owner => [full_access, :ok],
      manager => [full_access, :ok],
      editor => [%w[event registration], :ok],
      member => [[], :forbidden],
      nil => [[], :unauthorized]
    }.each do |viewer, (categories, status)|
      headers = viewer ? auth_headers(viewer) : {}
      get @path, headers: headers
      assert_response :ok
      assert_equal categories, json_response.fetch("activity_history_categories")

      get "#{@path}/activities", headers: headers
      assert_response status
      next unless status == :ok

      visible_categories = json_response.fetch("data").pluck("category").uniq
      assert_empty visible_categories - categories
      assert_equal categories.include?("pricing"), visible_categories.include?("pricing")
    end
  end

  test "private track editor without an eligible pass cannot read history by direct link" do
    editor = create_user
    track = create_track(group: @group, is_private: true)
    @event.update!(track: track)
    create_event_role(event: @event, item: editor, role: "co_host")

    get "#{@path}/activities", headers: auth_headers(editor)
    assert_response :forbidden
    get "#{@path}/activities", headers: auth_headers(@owner)
    assert_response :ok
  end

  test "failed audit rolls back the order transition" do
    ticket = create_ticket(event: @event)
    order = TicketItem.create!(user: @owner, ticket: ticket, event: @event, ticket_type: "event", status: "pending")
    assert_raises(ActiveRecord::RecordInvalid) { order.transition!("timeout", action: "invalid-audit-action") }
    assert_equal "pending", order.reload.status
    assert_empty @history.where(action: "ticket_items.update", order_id: order.id)
  end
end
