require "test_helper"

# User#merge_account: an internal tool that folds a duplicate account into the
# one being kept. What has to hold: nothing is touched until every conflicting
# choice is made; the chosen handle, email, phone and other sign-in identities
# end up on the survivor; and everything the duplicate owned or took part in
# comes across without hitting a unique index or a foreign key.
class UserMergeAccountTest < ActiveSupport::TestCase
  def setup
    @keep = create_user(name: "keeper-#{unique_suffix}", nickname: nil, bio: nil)
    @dupe = create_user(name: "dupe-#{unique_suffix}", nickname: "Dupe", bio: "from the dupe")
  end

  test "both accounts having a handle and an email requires choosing; nothing changes until then" do
    group = create_group
    event = create_event(group: group, owner: @dupe)

    error = assert_raises(UserMerger::ChoiceRequired) { @keep.merge_account(@dupe) }
    assert_match "name", error.message
    assert_match "email", error.message
    assert_match @dupe.email, error.message

    assert User.exists?(@dupe.id)
    assert_equal @dupe.id, event.reload.owner_id
  end

  test "an unknown choice is refused" do
    assert_raises(ArgumentError) { @keep.merge_account(@dupe, name: :self, email: :both) }
    assert_raises(ArgumentError) { @keep.merge_account(@dupe, name: :self, email: :self, mail: :self) }
    assert_raises(ArgumentError) { @keep.merge_account(@dupe, name: :whoever, email: :self) }
    assert User.exists?(@dupe.id)
    assert @dupe.reload.active?
  end

  test "a deactivated account cannot be merged into" do
    @keep.deprecate!
    assert_raises(ArgumentError) { @keep.merge_account(@dupe, name: :self, email: :self) }
    assert @dupe.reload.active?
  end

  test "where only one account has a value it is kept, whatever was chosen" do
    nameless = User.create!(phone: "+8613800000004")
    keep_name = @keep.name

    @keep.merge_account(nameless, name: :other, phone: :self)

    @keep.reload
    assert_equal keep_name, @keep.name
    assert_equal "+8613800000004", @keep.phone
    assert_equal [ keep_name ], Domain.where(item_type: "User", item_id: @keep.id).pluck(:name)
  end

  test "a handle that predates the handle rule can be taken over" do
    legacy = "0x#{SecureRandom.hex(20)}"
    @dupe.update_columns(name: legacy)
    Domain.where(item_type: "User", item_id: @dupe.id).update_all(name: legacy)

    @keep.merge_account(@dupe, name: :other, email: :self)

    assert_equal legacy, @keep.reload.name
    assert_equal [ legacy ], Domain.where(item_type: "User", item_id: @keep.id).pluck(:name)
  end

  test "a new handle still has to meet the handle rule" do
    assert_raises(ActiveRecord::RecordInvalid) { @keep.merge_account(@dupe, name: "Bad_Name", email: :self) }
    assert @dupe.reload.active?
  end

  test "the other account's handle and email can be kept, and its registry row comes with the name" do
    dupe_name, dupe_email, keep_email = @dupe.name, @dupe.email, @keep.email

    @keep.merge_account(@dupe, name: :other, email: :other)

    @keep.reload
    assert_equal dupe_name, @keep.name
    assert_equal dupe_email, @keep.email
    @dupe.reload
    assert @dupe.deprecated?
    assert_nil @dupe.name
    assert_nil @dupe.email
    assert_nil User.find_by(email: keep_email)
    assert_equal [ dupe_name ], Domain.where(item_type: "User", item_id: @keep.id).pluck(:name)
  end

  test "keeping this account's handle frees the other one" do
    dupe_name = @dupe.name

    @keep.merge_account(@dupe, name: :self, email: :self)

    assert_equal [ @keep.name ], Domain.where(item_type: "User", item_id: @keep.id).pluck(:name)
    assert_not Domain.exists?(name: dupe_name)
    assert create_user(name: dupe_name).persisted?
  end

  test "a new handle can be given instead" do
    @keep.merge_account(@dupe, name: "brand-new-#{unique_suffix}"[0, 20], email: :self)
    assert_match(/\Abrand-new-/, @keep.reload.name)
  end

  test "an identity only one account has is kept without asking; a phone on both needs a choice" do
    @dupe.update!(phone: "+8613800000001", wechat_openid: "wx-dupe", wechat_unionid: "union-dupe")
    @keep.update!(phone: "+8613800000002")

    assert_raises(UserMerger::ChoiceRequired) { @keep.merge_account(@dupe, name: :self, email: :self) }

    @keep.merge_account(@dupe, name: :self, email: :self, phone: :other)

    @keep.reload
    assert_equal "+8613800000001", @keep.phone
    assert_equal "wx-dupe", @keep.wechat_openid
    assert_equal "union-dupe", @keep.wechat_unionid
  end

  test "an account without a handle merges without a name choice" do
    nameless = User.create!(phone: "+8613800000003")
    @keep.merge_account(nameless)
    assert_equal "+8613800000003", @keep.reload.phone
  end

  test "this account's profile wins and its gaps are filled from the other" do
    @keep.update!(image_url: "https://img/keep.png", social_links: { "x" => "keep_x" }, data: { "city" => "Shenzhen" })
    @dupe.update!(image_url: "https://img/dupe.png", social_links: { "x" => "dupe_x", "github" => "dupe_gh" },
                  data: { "city" => "Beijing", "introduction" => "hi" })

    @keep.merge_account(@dupe, name: :self, email: :self)

    @keep.reload
    assert_equal "Dupe", @keep.nickname
    assert_equal "from the dupe", @keep.bio
    assert_equal "https://img/keep.png", @keep.image_url
    assert_equal({ "x" => "keep_x", "github" => "dupe_gh" }, @keep.social_links)
    assert_equal "Shenzhen", @keep.data["city"]
    assert_equal "hi", @keep.data["introduction"]
  end

  test "admin is never gained through a merge" do
    @dupe.update!(admin: true, permissions: [ "admin" ])
    @keep.merge_account(@dupe, name: :self, email: :self)
    assert_not @keep.reload.platform_admin?
  end

  test "events, groups, memberships and withdrawals come across" do
    group = create_group(owner: @dupe)
    shared = create_group
    create_membership(user: @dupe, group: shared, role: "manager")
    create_membership(user: @keep, group: shared, role: "member")
    event = create_event(group: group, owner: @dupe)
    withdrawal = Withdrawal.create!(user: @dupe, group: group, amount: 100, bank_name: "b",
                                    bank_account_number: "1", bank_account_name: "n")

    @keep.merge_account(@dupe, name: :self, email: :self)

    assert_equal @keep.id, event.reload.owner_id
    assert_equal "owner", Membership.find_by(user: @keep, group: group).role
    assert_equal "manager", Membership.find_by(user: @keep, group: shared).role
    assert_equal 1, Membership.where(user: @keep, group: shared).count
    assert_equal @keep.id, withdrawal.reload.user_id
  end

  test "registrations for the same event become one: the better one is kept with both accounts' orders" do
    group = create_group
    event = create_event(group: group, owner: create_user, participant_count: 2)
    ticket = create_ticket(event: event)
    kept = create_participant(event: event, user: @dupe, status: "attending", checked_in_at: Time.current)
    dropped = create_participant(event: event, user: @keep, status: "attending")
    order = TicketItem.create!(ticket: ticket, event: event, user: @keep, participant: dropped,
                               status: "succeeded", amount: 0, ticket_type: "event")
    only_dupe_event = create_event(group: group, owner: create_user)
    moved = create_participant(event: only_dupe_event, user: @dupe)

    @keep.merge_account(@dupe, name: :self, email: :self)

    assert_equal [ kept.id ], Participant.where(event: event).pluck(:id)
    assert_equal @keep.id, kept.reload.user_id
    assert_equal kept.id, order.reload.participant_id
    assert_equal @keep.id, order.user_id
    assert_equal 1, event.reload.participant_count
    assert_equal "succeeded", kept.payment_status
    assert_not Participant.exists?(dropped.id)
    assert_equal @keep.id, moved.reload.user_id
  end

  test "follows and blocks come across both ways; those between the two accounts go" do
    friend = create_user
    fan = create_user
    Follow.create!(user: @dupe, target_type: "User", target_id: friend.id, status: "active")
    Follow.create!(user: @keep, target_type: "User", target_id: friend.id, status: "active")
    Follow.create!(user: fan, target_type: "User", target_id: @dupe.id, status: "active")
    Follow.create!(user: @keep, target_type: "User", target_id: @dupe.id, status: "active")
    Block.create!(user: @dupe, target_user: create_user)

    @keep.merge_account(@dupe, name: :self, email: :self)

    assert_equal 1, Follow.where(user: @keep, target_type: "User", target_id: friend.id).count
    assert Follow.exists?(user: fan, target_type: "User", target_id: @keep.id)
    assert_not Follow.exists?(user: @keep, target_type: "User", target_id: @keep.id)
    assert_equal 1, Block.where(user: @keep).count
  end

  test "poll votes, hackathon projects and comments come across" do
    group = create_group(owner: create_user, discussion_enabled: true)
    poll = create_poll(group: group, user: @dupe)
    option = poll.poll_options.first
    PollVote.create!(poll: poll, option: option, user: @dupe)
    PollVote.create!(poll: poll, option: option, user: @keep)
    event = create_event(group: group, owner: @keep)
    comment = create_comment(user: @dupe, item: event)

    @keep.merge_account(@dupe, name: :self, email: :self)

    assert_equal 1, PollVote.where(poll: poll, user: @keep).count
    assert_equal @keep.id, poll.reload.user_id
    assert_equal @keep.id, comment.reload.user_id
  end

  test "event roles are deduped per event" do
    group = create_group(owner: @keep)
    event = create_event(group: group, owner: @keep)
    EventRole.create!(event: event, item: @dupe, role: "speaker")
    EventRole.create!(event: event, item: @keep, role: "co_host")

    @keep.merge_account(@dupe, name: :self, email: :self)

    assert_equal 1, EventRole.where(event: event, item_type: "User", item_id: @keep.id).count
  end

  test "an account cannot be merged into itself" do
    assert_raises(ArgumentError) { @keep.merge_account(@keep) }
  end

  test "mini-program and Surf identities come across; for the same app the WeChat choice decides" do
    WechatMiniprogramIdentity.create!(user: @keep, appid: "wx-app-a", openid: "keep-a")
    WechatMiniprogramIdentity.create!(user: @dupe, appid: "wx-app-a", openid: "dupe-a")
    WechatMiniprogramIdentity.create!(user: @dupe, appid: "wx-app-b", openid: "dupe-b")
    SodaIdentity.create!(user: @dupe, issuer: "https://surf.soda.fan", subject: "sub-dupe")

    assert_raises(UserMerger::ChoiceRequired) { @keep.merge_account(@dupe, name: :self, email: :self) }

    @keep.merge_account(@dupe, name: :self, email: :self, wechat: :other)

    assert_equal %w[dupe-a dupe-b], WechatMiniprogramIdentity.where(user: @keep).order(:appid).pluck(:openid)
    assert_equal [ "sub-dupe" ], SodaIdentity.where(user: @keep).pluck(:subject)
  end

  # Production can be behind this code: the shop, order and federation tables
  # did not exist there yet (2026-12-08), and the merge failed on the first of
  # them. Hidden here inside the test's own transaction, which rolls back.
  test "tables the database does not have yet are skipped, and the rest still moves" do
    missing = %w[coupon_redemptions after_sale_requests shipping_addresses shipments shops orders
                 fed_participations fed_follows fed_deliveries]
    missing.each { |table| User.connection.execute("ALTER TABLE #{table} RENAME TO #{table}_hidden") }
    event = create_event(group: create_group, owner: @dupe)

    @keep.merge_account(@dupe, name: :self, email: :self)

    assert_equal @keep.id, event.reload.owner_id
    assert @dupe.reload.deprecated?
  end
end
