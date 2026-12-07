require "test_helper"

# User#deprecate!: soft account deletion. The row and everything that points
# at it stay; its public face is wiped, its handle freed, the groups it owns
# frozen, and it can never sign in again (see DeactivatedAccountTest).
class UserDeprecateTest < ActiveSupport::TestCase
  def setup
    @user = create_user(nickname: "Alice", image_url: "https://img/a.png", bio: "hi",
                        social_links: { "x" => "alice" }, eth: "0x#{'a' * 40}", phone: "+8613800000009",
                        data: { "city" => "Shenzhen", "cover_image_url" => "https://img/c.png",
                                "public_links" => [ { "url" => "https://a" } ], "locale" => "zh" })
  end

  test "the public profile is wiped and the handle freed; sign-in identities other than wallets stay" do
    handle, email = @user.name, @user.email

    @user.deprecate!

    @user.reload
    assert @user.deprecated?
    assert_nil @user.name
    assert_nil @user.nickname
    assert_nil @user.image_url
    assert_nil @user.bio
    assert_nil @user.eth
    assert_equal({}, @user.social_links)
    assert_equal({ "locale" => "zh" }, @user.data)
    assert_equal email, @user.email
    assert_equal "+8613800000009", @user.phone
    assert_not Domain.exists?(name: handle)
    assert create_user(name: handle).persisted?
  end

  test "groups it owns are frozen; groups it only belongs to are not; nothing else changes" do
    owned = create_group(owner: @user)
    joined = create_group(owner: create_user)
    create_membership(user: @user, group: joined, role: "manager")
    event = create_event(group: joined, owner: @user)

    @user.deprecate!

    assert_not owned.reload.active
    assert joined.reload.active
    assert Membership.exists?(user: @user, group: owned, role: "owner")
    assert_equal @user.id, event.reload.owner_id
  end

  test "a wallet-only account can be deprecated" do
    wallet = User.create!(eth: "0x#{'b' * 40}")
    wallet.deprecate!
    assert wallet.reload.deprecated?
    assert_nil wallet.eth
  end
end
