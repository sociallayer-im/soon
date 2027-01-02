class UserBlueprint < Blueprinter::Base
  identifier :id

  # email is PII and is NOT in the public/default view — it must never leak through
  # member lists, badge owner/creator, participants, etc.
  fields :name, :nickname, :image_url, :created_at

  # Counts only on a single profile, never an N+1 query across user lists.
  field :followers_count, if: ->(_field, _user, options) { options[:profile_counts] } do |user|
    user.incoming_follows.where(status: "active").count
  end
  field :following_count, if: ->(_field, _user, options) { options[:profile_counts] } do |user|
    user.follows.where(status: "active", target_type: "User").count
  end

  # A search result row: who it is and their bio's first line.
  view :card do
    fields :bio
  end

  # Public profile page: bio and public identifiers (wallet, social links).
  view :profile do
    fields :bio, :eth, :social_links
    field(:cover_image_url) { |user| user.data.to_h["cover_image_url"] }
    field(:city) { |user| user.data.to_h["city"] }
    field(:interests) { |user| user.data.to_h["interests"] }
    field(:introduction) { |user| user.data.to_h["introduction"] }
    field(:public_links) { |user| user.data.to_h["public_links"] }
    field(:frequent_space_ids) { |user| user.data.to_h["frequent_space_ids"] }
    field(:share_activity) { |user| ActiveModel::Type::Boolean.new.cast(user.data.to_h["share_activity"]) }
    field(:visibility) { |user| user.data.to_h["visibility"] }
  end

  view :roster_contact do
    field :email
  end

  # Private fields, only rendered for the user viewing their own record.
  view :self do
    field(:has_own_campaigns) { |user| Campaign.exists?(owner_id: user.id) }
    field(:nickname_required) { |user| SurfProfile.nickname(user.nickname).nil? }
    include_view :profile
    # `admin` is read-only everywhere above the database — it is here so the UI
    # can show admin-only affordances, not so it can be changed (see User).
    # phone is PII on the same footing as email — a CN account may have nothing
    # else identifying it, so the settings screen needs it, and no other view
    # may.
    fields :email, :phone, :permissions, :admin
    # Direct-message settings (design/DIRECT_MESSAGES.md).
    fields :dm_policy, :dm_email
    field :locale do |user|
      user.data["locale"]
    end
    field :notification_preferences do |user|
      user.data["notification_preferences"]
    end
    field :onboarded do |user|
      ActiveModel::Type::Boolean.new.cast(user.data["onboarded"])
    end
    field :contact do |user|
      { "wechat" => user.data.dig("contact", "wechat") }
    end

    # Whether this account signed in through WeChat, WITHOUT exposing the
    # openid/unionid themselves — those are credentials for the trusted_signin
    # path and have no business in a response. The frontend needs the fact
    # because binding a phone is required for WeChat accounts and only those:
    # a CN WeChat user certainly has a mobile number, an SG email user need not.
    field :wechat do |user|
      user.wechat_openid.present? || user.wechat_unionid.present? || user.wechat_mini_openid.present? || user.wechat_web_openid.present?
    end
  end

  view :extended do
    association :groups, blueprint: GroupBlueprint
  end
end
